(() => {
  const davBase = '/media-sources/webdav';
  const hlsBase = '/media-sources/webdav-hls';
  const albumBase = '/media-sources/ai-album';
  const apiPrefix = '/api/v1';
  const pageSize = 60;
  const importLimit = 30;
  const videoExtension = /\.(mp4|m4v|mov|webm|mkv|avi|mpeg|mpg|3gp|mts|m2ts)$/i;
  const imageExtension = /\.(jpe?g|png|webp|gif|bmp|tiff?|avif|heic|heif)$/i;
  const hlsLabels = {ready: 'HLS', original: '原片', queued: '等待转码', processing: '转码中', failed: '转码失败'};

  function element(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text) node.textContent = text;
    return node;
  }

  function button(text, className, action) {
    const node = element('button', className, text);
    node.type = 'button';
    node.addEventListener('click', action);
    return node;
  }

  function iconButton(name, label, action) {
    const node = button('', 'icon-button', action);
    node.innerHTML = claraIcon(name);
    node.setAttribute('aria-label', label);
    node.title = label;
    return node;
  }

  function option(label, subtitle, action, icon) {
    const row = button('', 'capsule-source-option', action);
    const copy = element('span', '', label);
    if (subtitle) copy.append(element('small', 'muted', subtitle));
    row.innerHTML = claraIcon(icon);
    row.append(copy);
    return row;
  }

  function mediaKind(item) {
    if (item.mediaType === 'video' || item.contentType?.startsWith('video/') || videoExtension.test(item.name)) return 'video';
    if (item.mediaType === 'image' || item.contentType?.startsWith('image/') || imageExtension.test(item.name)) return 'image';
    return '';
  }

  function mediaUrl(route, sourceId, path, params = {}) {
    return apiPrefix + '/media-sources/' + route + '/' + encodeURIComponent(sourceId) + '?' + new URLSearchParams({path, ...params});
  }

  function thumbnailUrl(item) {
    const prefix = apiPrefix + '/media-sources/webdav-preview/' + encodeURIComponent(item.sourceId) + '?';
    return item.previewUrl?.startsWith(prefix) ? item.previewUrl : '';
  }

  function mediaSize(bytes) {
    if (bytes < 1024) return bytes + ' B';
    if (bytes < 1024 ** 2) return (bytes / 1024).toFixed(1) + ' KB';
    return (bytes / 1024 ** 2).toFixed(1) + ' MB';
  }

  // Feed the same progress events to the capsule draft for WebDAV and AI album.
  window.importCapsuleSource = async function (item, signal, onProgress) {
    const headers = new Headers({'Content-Type': 'application/json', Accept: 'application/x-ndjson, application/json'});
    const csrf = csrfToken();
    if (csrf) headers.set('X-Clara-CSRF', csrf);
    const response = await fetch(apiPrefix + item.importPath, {
      method: 'POST', headers, signal, body: JSON.stringify(item.importPayload),
    });
    if (!response.ok || !response.body || !response.headers.get('Content-Type')?.includes('application/x-ndjson')) {
      const data = await response.json().catch(() => ({}));
      if (!response.ok || !data.items?.[0]?.id) throw Error(data.error || '素材未导入');
      return data.items[0];
    }

    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let pending = '';
    try {
      while (true) {
        const {value, done} = await reader.read();
        if (done) throw Error('导入连接已中断，请重试');
        pending += decoder.decode(value, {stream: true});
        const lines = pending.split('\n');
        pending = lines.pop();
        for (const line of lines) {
          if (!line.trim()) continue;
          const event = JSON.parse(line);
          if (event.phase === 'finished') {
            if (event.status < 200 || event.status >= 300 || !event.items?.[0]?.id) {
              throw Error(event.error || '素材未导入');
            }
            return event.items[0];
          }
          onProgress?.(event);
        }
      }
    } finally {
      await reader.cancel().catch(() => {});
      reader.releaseLock();
    }
  };

  window.pickCapsuleSource = async function ({
    timelineId,
    localInput,
    request = req,
    initialDate = '',
    maxItems = importLimit,
    onImport,
    photosOnly = false,
    albumTimelines,
  }) {
    if (document.querySelector('.capsule-source-dialog[open]')) return;
    const limit = Math.min(importLimit, maxItems);
    if ((!timelineId && !photosOnly) || limit < 1) return;

    const trigger = document.activeElement;
    const dialog = element('dialog', 'capsule-source-dialog');
    const header = element('header', 'capsule-source-header');
    const title = element('h2');
    title.id = 'capsule-source-title';
    title.tabIndex = -1;
    dialog.setAttribute('aria-labelledby', title.id);

    const filters = element('div', 'capsule-source-filters');
    const body = element('div', 'capsule-source-body');
    const status = element('p', 'capsule-source-status');
    status.setAttribute('role', 'status');
    const footer = element('footer', 'capsule-source-footer');
    dialog.append(header, filters, body, status, footer);

    const selected = new Map();
    const paths = new Map();
    const hls = new Map();
    const generated = new Map();
    const thumbnailQueue = new Map();
    const thumbnailJobs = new Map();
    const thumbnailRetries = new Map();
    const thumbnailController = new AbortController();
    let sources = [];
    let generation = 0;
    let listRequest;
    let searchTimer;

    const thumbnailObserver = typeof IntersectionObserver === 'function' ? new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        const image = entry.target;
        thumbnailObserver.unobserve(image);
        thumbnailQueue.set(image, image.dataset.thumbnail);
      }
      loadThumbnails();
    }, {root: body, rootMargin: '120px'}) : null;

    function loadThumbnails() {
      for (const [image, url] of thumbnailQueue) {
        if (!image.isConnected) {
          thumbnailQueue.delete(image);
          continue;
        }
        if (generated.has(url)) {
          thumbnailQueue.delete(image);
          if (generated.get(url)) image.src = url;
          continue;
        }
        if (thumbnailJobs.has(url)) continue;
        if (thumbnailJobs.size >= 2) break;
        thumbnailQueue.delete(image);
        const job = fetch(url + '&generate=1', {signal: thumbnailController.signal});
        thumbnailJobs.set(url, job);
        job.then(async response => {
          const available = response.ok && response.headers.get('Content-Type')?.startsWith('image/');
          await response.body?.cancel();
          const attempts = thumbnailRetries.get(url) || 0;
          if ([429, 503].includes(response.status) && attempts < 3) {
            thumbnailRetries.set(url, attempts + 1);
            await new Promise(resolve => setTimeout(resolve, 1000 * (attempts + 1)));
            if (image.isConnected && !thumbnailController.signal.aborted) thumbnailQueue.set(image, url);
            return;
          }
          if (!available || thumbnailController.signal.aborted) return;
          generated.set(url, true);
          if (image.isConnected) image.src = url;
        }).catch(() => {}).finally(() => {
          if (!generated.has(url) && !thumbnailQueue.has(image)) generated.set(url, false);
          thumbnailJobs.delete(url);
          loadThumbnails();
        });
      }
    }

    const bookmarksKey = 'clara-dav-bookmarks:' + (typeof state !== 'undefined' ? state.user?.id || '' : '');
    let bookmarks = [];
    try {
      const stored = JSON.parse(localStorage.getItem(bookmarksKey) || '[]');
      if (Array.isArray(stored)) bookmarks = stored.filter(item => typeof item?.sourceId === 'string' && typeof item.path === 'string');
    } catch {}

    function saveBookmarks() {
      try { localStorage.setItem(bookmarksKey, JSON.stringify(bookmarks)); }
      catch { status.textContent = '未能保存收藏目录'; }
    }

    function invalidate() {
      clearTimeout(searchTimer);
      listRequest?.abort();
      return ++generation;
    }

    function renderFooter(confirmSelection = false) {
      const close = button('取消', 'button secondary', () => dialog.close());
      footer.replaceChildren(close);
      if (!confirmSelection) return;
      const preview = button('预览已选', 'button secondary capsule-source-selected', () => {
        openPreview([...selected.values()], 0);
      });
      preview.disabled = !selected.size;
      const action = photosOnly ? '选取' : '导入';
      const confirm = button(selected.size ? action + ' ' + selected.size + ' 项' : action, 'button', () => {
        const items = [...selected.values()].map(item => ({
          name: item.name, kind: item.kind,
          previewUrl: thumbnailUrl(item) || (generated.get(mediaUrl('webdav-preview', item.sourceId, item.path)) ?
            mediaUrl('webdav-preview', item.sourceId, item.path) : undefined),
          ...(photosOnly && {
            originalUrl: mediaUrl('webdav-original', item.sourceId, item.path),
            fallbackUrl: item.previewEnabled && mediaUrl('webdav-preview', item.sourceId, item.path, {generate: 1}),
          }),
          importPath: item.importPath, importPayload: item.importPayload,
        }));
        dialog.close();
        onImport(items);
      });
      confirm.disabled = !selected.size;
      footer.replaceChildren(preview, close, confirm);
    }

    function screen(heading, back, gallery = false) {
      invalidate();
      thumbnailObserver?.disconnect();
      thumbnailQueue.clear();
      dialog.classList.toggle('is-gallery', gallery);
      title.textContent = heading;
      header.replaceChildren(
        back ? iconButton('back', '返回', back) : iconButton('close', '关闭', () => dialog.close()),
        title,
      );
      filters.replaceChildren();
      body.replaceChildren();
      body.scrollTop = 0;
      status.textContent = '';
      renderFooter(gallery || selected.size > 0);
      title.focus({preventScroll: true});
    }

    async function menu(heading, path, render, back, retry, configuredSection, getItems = data => data.items || []) {
      screen(heading, back);
      const attempt = generation;
      listRequest = new AbortController();
      status.textContent = '正在加载…';
      try {
        const data = await request(path, {signal: listRequest.signal});
        if (!dialog.open || attempt !== generation) return;
        status.textContent = '';
        render(getItems(data));
      } catch (error) {
        if (!dialog.open || attempt !== generation) return;
        status.textContent = error.message;
        body.append(button('重试', 'button secondary', retry));
        if (configuredSection && [404, 409, 503].includes(error.status)) showConfigure(configuredSection);
      }
    }

    function showConfigure(section) {
      if (typeof state === 'undefined' || state.user?.role !== 'administrator') return;
      const link = element('a', 'button secondary', '去实例设置');
      link.href = '/admin.html#' + section;
      link.target = '_blank';
      link.rel = 'noopener';
      body.append(link);
    }

    function showSources() {
      screen(photosOnly ? '选择表情图片' : '添加素材');
      if (localInput) {
        body.append(option('本地上传', photosOnly ? '从设备选择照片' : '从设备选择照片或视频', () => {
          if (selected.size) {
            status.textContent = '请先导入或清除已选素材，再添加本地文件。';
            return;
          }
          dialog.close();
          localInput.click();
        }, 'image'));
      }
      body.append(
        option('WebDAV', '从已配置的目录选择素材', showDAVSources, 'storage'),
        option('AI 相册', '从时间线关联的人物相册选择素材', showPeople, 'sparkles'),
      );
    }

    function showDAVSources() {
      return menu('WebDAV 来源', davBase, items => {
        sources = items;
        if (sources.length === 1) {
          openBrowser({source: sources[0], path: paths.get(sources[0].id) || '', date: initialDate}, showSources);
          return;
        }
        if (!sources.length) {
          body.append(element('p', 'empty', '尚未启用 WebDAV 来源'));
          showConfigure('webdav');
        }
        for (const source of sources) {
          body.append(option(source.name, '', () => {
            openBrowser({source, path: paths.get(source.id) || '', date: initialDate}, showSources);
          }, 'storage'));
        }
      }, showSources, showDAVSources, 'webdav');
    }

    function showPeople() {
      if (!timelineId && albumTimelines) {
        return menu('选择时间线', '/timelines', items => {
          if (!items.length) body.append(element('p', 'empty', '没有可访问的时间线'));
          for (const timeline of items) {
            body.append(option(timeline.name, '', () => showAlbumPeople(timeline.id, showPeople), 'archive'));
          }
        }, showSources, showPeople, null, data => data.filter(timeline => !timeline.archived));
      }
      return showAlbumPeople(timelineId, showSources);
    }

    function showAlbumPeople(albumTimeline, back) {
      const query = new URLSearchParams({timelineId: albumTimeline});
      return menu('选择相册人物', albumBase + '/people?' + query, people => {
        if (!people.length) body.append(element('p', 'empty', '请让时间线所有者先在时间线设置中关联相册人物。'));
        for (const person of people) {
          body.append(option(person.name, person.mediaCount + ' 项素材', () => {
            openBrowser({person, timelineId: albumTimeline, date: initialDate}, () => showAlbumPeople(albumTimeline, back));
          }, 'user'));
        }
      }, back, () => showAlbumPeople(albumTimeline, back), 'album');
    }

    function openBrowser(view, back) {
      screen(view.person?.name || view.source.name, back, true);
      const browser = {view, back, entries: [], offset: null, query: view.query || '', date: view.date || '', kind: photosOnly ? 'image' : view.kind || 'all'};

      if (view.source && sources.length > 1) {
        const sourceMenu = element('select', 'clara-input capsule-source-switch');
        sourceMenu.setAttribute('aria-label', '切换 WebDAV 来源');
        for (const source of sources) {
          const choice = element('option', '', source.name);
          choice.value = source.id;
          sourceMenu.append(choice);
        }
        sourceMenu.value = view.source.id;
        sourceMenu.onchange = () => {
          const source = sources.find(item => item.id === sourceMenu.value);
          if (source) openBrowser({
            source, path: paths.get(source.id) || '', date: browser.date, query: browser.query, kind: browser.kind,
          }, back);
        };
        header.append(sourceMenu);
      }

      const tools = element('div', 'capsule-source-tools');
      if (view.source) {
        const query = element('input', 'clara-input');
        query.type = 'search';
        query.placeholder = '搜索文件名或路径';
        query.setAttribute('aria-label', '搜索文件名或路径');
        query.value = browser.query;
        query.oninput = () => {
          browser.query = query.value.trim();
          invalidate();
          browser.entries = [];
          browser.offset = null;
          browser.indexStatus = '';
          browser.failure = '';
          browser.loading = true;
          renderResults(browser);
          searchTimer = setTimeout(() => loadBrowser(browser), 300);
        };
        tools.append(query);
      }
      const date = element('input', 'clara-input');
      date.type = 'date';
      date.value = browser.date;
      date.setAttribute('aria-label', '按日期筛选');
      date.onchange = () => {
        browser.date = date.value;
        clear.disabled = !browser.date;
        void loadBrowser(browser);
      };
      const clear = button('清除日期', 'text-button', () => {
        date.value = '';
        date.onchange();
      });
      clear.disabled = !browser.date;
      const kind = element('select', 'clara-input');
      kind.setAttribute('aria-label', '素材类型');
      for (const [value, label] of [['all', '全部素材'], ['image', '照片'], ['video', '视频']]) {
        const choice = element('option', '', label);
        choice.value = value;
        kind.append(choice);
      }
      kind.value = browser.kind;
      kind.onchange = () => {
        browser.kind = kind.value;
        if (view.person || browser.loading) void loadBrowser(browser);
        else renderResults(browser);
      };
      tools.append(date, clear);
      if (!photosOnly) tools.append(kind);
      if (view.source) {
        tools.append(button('收藏目录', 'text-button', () => showBookmarks(browser)));
      }
      filters.append(tools);
      void loadBrowser(browser);
    }

    function openDirectory(browser, path) {
      const {view, back, kind} = browser;
      paths.set(view.source.id, path);
      openBrowser({source: view.source, path, kind}, back);
    }

    function showBookmarks(browser) {
      const {view, back, query, date, kind} = browser;
      const restore = () => openBrowser({...view, query, date, kind}, back);
      screen('收藏目录', restore);
      const available = bookmarks.filter(item => sources.some(source => source.id === item.sourceId));
      if (!available.length) body.append(element('p', 'empty', '进入目录后，点击星标即可收藏。'));
      for (const item of available) {
        const source = sources.find(entry => entry.id === item.sourceId);
        const row = element('div', 'capsule-source-bookmark');
        row.append(option(item.path || '根目录', source.name, () => {
          paths.set(source.id, item.path);
          openBrowser({source, path: item.path, kind}, back);
        }, 'star'));
        row.append(iconButton('trash', '移除收藏：' + (item.path || '根目录'), () => {
          bookmarks = bookmarks.filter(entry => entry !== item);
          showBookmarks(browser);
          saveBookmarks();
        }));
        body.append(row);
      }
    }

    function directoryControls(browser) {
      const {view} = browser;
      const bar = element('div', 'capsule-source-directory');
      if (browser.query || browser.date) {
        bar.append(element('p', 'muted', '搜索范围：' + view.source.name));
        return bar;
      }
      const parts = view.path.split('/').filter(Boolean);
      const crumb = element('span', '', '根目录' + (parts.length ? ' / ' + parts.join(' / ') : ''));
      if (parts.length) {
        bar.append(iconButton('back', '返回上一级目录', () => openDirectory(browser, parts.slice(0, -1).join('/'))));
      }
      bar.append(crumb);
      const mark = iconButton('star', '收藏当前目录', () => {
        const index = bookmarks.findIndex(item => item.sourceId === view.source.id && item.path === view.path);
        if (index < 0) bookmarks.push({sourceId: view.source.id, path: view.path});
        else bookmarks.splice(index, 1);
        refreshMark();
        saveBookmarks();
      });
      function refreshMark() {
        const saved = bookmarks.some(item => item.sourceId === view.source.id && item.path === view.path);
        mark.setAttribute('aria-pressed', String(saved));
        mark.title = saved ? '取消收藏当前目录' : '收藏当前目录';
        mark.setAttribute('aria-label', mark.title);
      }
      refreshMark();
      bar.append(mark);
      return bar;
    }

    async function loadBrowser(browser, append = false) {
      const {view, query, date, kind} = browser;
      const offset = append ? browser.offset : 0;
      if (offset == null || (append && browser.loading)) return;
      const attempt = invalidate();
      listRequest = new AbortController();
      const {signal} = listRequest;
      if (!append) {
        browser.entries = [];
        browser.offset = null;
        browser.indexStatus = '';
      }
      browser.loading = true;
      browser.failure = '';
      renderResults(browser);
      let path;
      const params = new URLSearchParams({limit: String(pageSize), offset: String(offset)});
      if (date) params.set('date', date);
      if (view.person) {
        params.set('timelineId', view.timelineId);
        params.set('personId', view.person.id);
        params.set('kind', kind);
        path = albumBase + '/media?' + params;
      } else {
        const sourcePath = davBase + '/' + encodeURIComponent(view.source.id);
        if (query || date) {
          params.set('q', query);
          if (date) params.set('tzOffset', String(-new Date(date + 'T00:00:00').getTimezoneOffset()));
          path = sourcePath + '/search?' + params;
        } else {
          const encoded = view.path.split('/').map(encodeURIComponent).join('/');
          path = sourcePath + '/browse' + (encoded ? '/' + encoded : '');
        }
      }

      try {
        const data = await request(path, {signal});
        if (!dialog.open || generation !== attempt) return;
        const source = view.source || data.source;
        const entries = [];
        for (const raw of data.items || []) {
          if (raw.directory) {
            entries.push(raw);
            continue;
          }
          const name = raw.name || raw.path?.split('/').at(-1);
          const kind = mediaKind({...raw, name});
          if (!source?.id || !raw.path || !kind) continue;
          const importPath = view.person ? albumBase + '/import' : davBase + '/' + encodeURIComponent(source.id) + '/import';
          const importPayload = view.person ?
            {timelineId: view.timelineId, personId: view.person.id, mediaIds: [String(raw.id)]} : {timelineId, paths: [raw.path]};
          entries.push({...raw, name, kind, sourceId: source.id, previewEnabled: source.previewEnabled,
            key: JSON.stringify([source.id, raw.path]), importPath, importPayload});
        }
        browser.entries.push(...entries);
        browser.offset = Number.isInteger(data.nextOffset) && data.nextOffset > offset ? data.nextOffset : null;
        browser.indexStatus = data.indexError ? '搜索索引暂不可用，请稍后重试。' : data.indexing ? '搜索索引正在建立，请稍后刷新。' : '';
        if (!view.person && !query && !date) browser.entries.sort((a, b) => a.name.localeCompare(b.name, 'zh-CN', {numeric: true}));
      } catch (error) {
        if (!dialog.open || generation !== attempt) return;
        browser.failure = error.message;
      }
      browser.loading = false;
      renderResults(browser, append);
    }

    function selectedInput(item) {
      const input = element('input', 'capsule-source-check');
      input.type = 'checkbox';
      input.checked = selected.has(item.key);
      input.setAttribute('aria-label', '选择 ' + item.name);
      input.onchange = () => {
        if (!input.checked) {
          selected.delete(item.key);
          status.textContent = '';
        } else if (selected.size < limit) {
          selected.set(item.key, item);
          status.textContent = '';
        } else {
          input.checked = false;
          status.textContent = '本次最多选择 ' + limit + ' 项素材';
        }
        for (const matching of body.querySelectorAll('.capsule-source-check')) {
          if (matching.dataset.asset === item.key) matching.checked = input.checked;
        }
        renderFooter(true);
      };
      input.dataset.asset = item.key;
      return input;
    }

    function renderResults(browser, keepScroll = false) {
      const top = keepScroll ? body.scrollTop : 0;
      thumbnailObserver?.disconnect();
      thumbnailQueue.clear();
      body.replaceChildren();
      status.textContent = browser.failure || browser.indexStatus || (browser.loading ? '正在加载…' : '');
      if (browser.view.source) body.append(directoryControls(browser));
      const folders = browser.entries.filter(item => item.directory);
      if (folders.length) {
        const group = element('div', 'capsule-source-folders');
        for (const folder of folders) {
          group.append(option(folder.name, '', () => openDirectory(browser, folder.path), 'archive'));
        }
        body.append(group);
      }
      const items = browser.entries.filter(item => item.kind && (browser.kind === 'all' || browser.kind === item.kind));
      if (items.length) {
        const grid = element('div', 'capsule-source-grid');
        items.forEach((item, index) => grid.append(tile(item, () => openPreview(items, index))));
        body.append(grid);
        void refreshBadges(items);
      } else if (!folders.length && !browser.loading && !browser.failure) {
        body.append(element('p', 'empty', '没有符合条件的素材'));
      }
      if (browser.failure || browser.offset != null || browser.indexStatus) {
        const append = browser.offset != null && (!browser.indexStatus || browser.entries.length > 0);
        const more = button(browser.failure ? '重试' : append ? '加载更多' : '刷新索引结果',
          'button secondary capsule-source-more', () => loadBrowser(browser, append));
        more.disabled = browser.loading;
        body.append(more);
      }
      body.scrollTop = top;
    }

    function tile(item, open) {
      const tile = element('div', 'capsule-source-tile');
      const preview = button('', 'capsule-source-thumb-button', open);
      preview.setAttribute('aria-label', '预览 ' + item.name);
      preview.innerHTML = claraIcon(item.kind === 'video' ? 'play' : 'image');
      const cachedUrl = thumbnailUrl(item);
      const baseUrl = mediaUrl('webdav-preview', item.sourceId, item.path);
      if (cachedUrl || item.previewEnabled) {
        const image = element('img');
        image.alt = '';
        image.loading = 'lazy';
        image.onerror = () => image.remove();
        preview.append(image);
        if (cachedUrl || generated.get(baseUrl)) image.src = cachedUrl || baseUrl;
        else if (thumbnailObserver) {
          image.dataset.thumbnail = baseUrl;
          thumbnailObserver.observe(image);
        }
      }
      if (item.kind === 'video') {
        const badge = element('span', 'capsule-source-video', '视频');
        badge.dataset.asset = item.key;
        preview.append(badge);
        updateBadge(item.key, hls.get(item.key), badge);
      }
      const name = element('div', 'capsule-source-name', item.name);
      name.title = item.name;
      tile.append(preview, selectedInput(item), name);
      return tile;
    }

    function updateBadge(key, record, target) {
      for (const badge of target ? [target] : body.querySelectorAll('.capsule-source-video')) {
        if (badge.dataset.asset !== key) continue;
        badge.textContent = hlsLabels[record?.status] || '视频';
        badge.classList.toggle('is-hls', record?.status === 'ready');
      }
    }

    async function refreshBadges(items) {
      const attempt = generation;
      const signal = listRequest?.signal;
      const groups = new Map();
      for (const item of items) {
        if (item.kind !== 'video' || hls.has(item.key)) continue;
        if (!groups.has(item.sourceId)) groups.set(item.sourceId, []);
        groups.get(item.sourceId).push(item);
      }
      for (const [id, videos] of groups) {
        for (let start = 0; start < videos.length; start += 120) {
          if (!dialog.open || attempt !== generation) return;
          try {
            const paths = videos.slice(start, start + 120).map(item => item.path);
            const data = await request(hlsBase + '/' + encodeURIComponent(id) + '/status', {
              method: 'POST', signal, body: JSON.stringify({paths}),
            });
            if (!dialog.open || attempt !== generation) return;
            for (const record of data.items || []) {
              const key = JSON.stringify([id, record.path]);
              if (hls.has(key)) continue;
              hls.set(key, record);
              updateBadge(key, record);
            }
          } catch { return; }
        }
      }
    }

    function openPreview(items, index) {
      const opener = document.activeElement;
      const viewer = element('dialog', 'capsule-source-preview');
      const heading = element('header', 'capsule-source-preview-header');
      const name = element('h2');
      name.id = 'external-media-title';
      viewer.setAttribute('aria-labelledby', name.id);
      const stage = element('div', 'capsule-source-preview-stage');
      const message = element('div', 'capsule-source-preview-message');
      message.setAttribute('role', 'status');
      const actions = element('footer', 'capsule-source-preview-actions');
      const previous = button('上一项', 'button secondary', () => move(-1));
      const next = button('下一项', 'button secondary', () => move(1));
      const counter = element('span', 'muted');
      actions.append(previous, counter, next);
      viewer.append(heading, stage, message, actions);
      const close = iconButton('close', '关闭预览', () => viewer.close());
      let playback;
      let controller;
      let poll;
      let startX;

      function clearPlayback() {
        playback?.destroy();
        playback = undefined;
        const current = stage.querySelector('video');
        if (current) {
          current.pause();
          current.removeAttribute('src');
          current.load();
        }
        stage.replaceChildren();
      }

      function render() {
        controller?.abort();
        controller = new AbortController();
        const {signal} = controller;
        clearTimeout(poll);
        clearPlayback();
        const item = items[index];
        name.textContent = item.name;
        name.title = item.name;
        counter.textContent = (index + 1) + ' / ' + items.length;
        previous.disabled = index === 0;
        next.disabled = index + 1 === items.length;
        heading.replaceChildren(close, name, selectedInput(item));
        message.replaceChildren();
        const original = mediaUrl('webdav-original', item.sourceId, item.path);

        if (item.kind === 'image') {
          const image = element('img');
          image.alt = item.name;
          image.onerror = () => {
            if (signal.aborted) return;
            const cached = thumbnailUrl(item) || mediaUrl('webdav-preview', item.sourceId, item.path, {generate: 1});
            image.onerror = () => { if (!signal.aborted) message.textContent = '无法打开这张照片'; };
            image.onload = () => { if (!signal.aborted) message.textContent = '正在显示预览图'; };
            image.src = cached;
          };
          image.src = original;
          stage.append(image);
          return;
        }

        const convert = button('转 HLS', 'button secondary', () => void readStatus(true));
        heading.append(convert);
        const playbackStatus = element('p', '', '正在检查视频…');
        const conversionStatus = element('p');
        message.append(playbackStatus, conversionStatus);
        let requestedPlayback = false;

        function play(playlist) {
          clearPlayback();
          const video = element('video');
          video.controls = true;
          video.playsInline = true;
          video.preload = 'metadata';
          let format = playlist ? 'hls' : 'original';
          video.onerror = fallback;
          video.onloadedmetadata = () => {
            playbackStatus.textContent = format === 'compatibility' ? '兼容预览 · 最长 30 秒' : '';
          };
          function fallback() {
            if (signal.aborted || stage.firstElementChild !== video) return;
            if (format === 'hls') {
              playback?.destroy();
              playback = undefined;
              format = 'original';
              video.src = original;
            } else if (format === 'original') {
              format = 'compatibility';
              playbackStatus.textContent = '正在生成兼容预览…';
              video.src = mediaUrl('webdav-video-preview', item.sourceId, item.path);
            } else {
              playbackStatus.textContent = '视频暂时无法播放';
            }
          }
          stage.append(video);
          if (playlist && video.canPlayType('application/vnd.apple.mpegurl')) {
            video.src = playlist;
          } else if (playlist && window.Hls?.isSupported()) {
            playback = new window.Hls({startLevel: 0});
            playback.on(window.Hls.Events.ERROR, (_, data) => { if (data.fatal && format === 'hls') fallback(); });
            playback.loadSource(playlist);
            playback.attachMedia(video);
          } else {
            format = 'original';
            video.src = original;
          }
        }

        async function readStatus(start = false) {
          convert.disabled = true;
          try {
            const prefix = hlsBase + '/' + encodeURIComponent(item.sourceId);
            const record = await request(prefix + '?' + new URLSearchParams({path: item.path}), {
              method: start ? 'POST' : 'GET', signal,
            });
            if (signal.aborted) return;
            hls.set(item.key, record);
            updateBadge(item.key, record);
            const active = ['queued', 'processing'].includes(record.status);
            const percentage = Number.isFinite(record.progress) ? ' ' + Math.round(record.progress * 100) + '%' : '';
            conversionStatus.textContent = active ? hlsLabels[record.status] + percentage :
              record.status === 'failed' ? record.error || '转码失败' : '';
            convert.hidden = record.status === 'ready';
            convert.disabled = active;
            convert.textContent = record.status === 'failed' ? '重试 HLS' : '转 HLS';
            const match = typeof record.version === 'string' && /^[a-z0-9]{32}$/.test(record.version);
            const url = match ? apiPrefix + prefix + '/assets/' + record.version + '/master.m3u8' : '';
            const playlist = record.status === 'ready' && record.playlistUrl === url ? url : '';
            if (!requestedPlayback) {
              requestedPlayback = true;
              play(playlist);
              playbackStatus.textContent = '正在加载视频…';
            } else if (playlist) {
              const switchPlayback = button('播放 HLS', 'text-button', () => {
                switchPlayback.remove();
                play(playlist);
              });
              conversionStatus.replaceChildren(switchPlayback);
            }
            if (active) poll = setTimeout(() => readStatus(), 2000);
          } catch (error) {
            if (signal.aborted) return;
            if (!requestedPlayback) {
              requestedPlayback = true;
              convert.hidden = error.status === 415 || error.status === 404;
              play('');
              playbackStatus.textContent = '正在加载视频…';
            } else {
              conversionStatus.textContent = error.message || '无法获取转码状态';
            }
            convert.disabled = false;
          }
        }
        void readStatus();
      }

      function move(direction) {
        const target = index + direction;
        if (target < 0 || target >= items.length) return;
        index = target;
        render();
      }

      viewer.addEventListener('keydown', event => {
        if (event.target instanceof HTMLVideoElement) return;
        if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
          event.preventDefault();
          move(event.key === 'ArrowLeft' ? -1 : 1);
        }
      });
      stage.addEventListener('touchstart', event => {
        startX = event.target instanceof HTMLVideoElement ? undefined : event.changedTouches[0]?.screenX;
      }, {passive: true});
      stage.addEventListener('touchend', event => {
        if (startX == null) return;
        const difference = event.changedTouches[0]?.screenX - startX;
        startX = undefined;
        if (Math.abs(difference) > 44) move(difference < 0 ? 1 : -1);
      }, {passive: true});
      viewer.addEventListener('close', () => {
        controller?.abort();
        clearTimeout(poll);
        clearPlayback();
        viewer.remove();
        if (opener?.isConnected) opener.focus({preventScroll: true});
      }, {once: true});
      dialog.append(viewer);
      viewer.showModal();
      render();
      close.focus();
    }

    const closed = new Promise(resolve => dialog.addEventListener('close', resolve, {once: true}));
    document.body.append(dialog);
    dialog.showModal();
    showSources();
    await closed;
    invalidate();
    thumbnailObserver?.disconnect();
    thumbnailQueue.clear();
    thumbnailController.abort();
    for (const viewer of dialog.querySelectorAll('.capsule-source-preview[open]')) viewer.close();
    dialog.remove();
    if (trigger?.isConnected) trigger.focus({preventScroll: true});
  };
})();
