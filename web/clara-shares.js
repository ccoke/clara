let shareStatusFilter = 'active';
const shareNameLimit = 80;
const shareStatuses = {active: '生效中', expired: '已过期', revoked: '已撤销'};
function shareExpiryOptions(permanent) {
  return (permanent ? [7, 30, 90, 365, 0] : [7, 30, 90, 365]).map(days =>
    `<option value="${days}" ${days === 30 ? 'selected' : ''}>${days ? days + ' 天' : '永久'}</option>`).join('');
}

async function shareLinkOptions() {
  try { return await req('/shares/options'); }
  catch (error) {
    if (error.status === 404) return {};
    throw error;
  }
}

function shareExpiryLabel(share) {
  return share.expiresAt ? `${new Date(share.expiresAt).toLocaleDateString('zh-CN')} 到期` : '永久有效';
}

function shareSummary(share) {
  return `${Number(share.capsuleCount || 0)} 个胶囊 · ${shareExpiryLabel(share)}`;
}

function shareSources(share) {
  return (share.sourceTimelines || []).map(timeline => timeline.name).join('、');
}

function shareScopeMessage(share) {
  if (share.originScope === 'lan') return '该链接仅局域网可访问。对外分享前，请在实例设置中配置访客可访问的地址。';
  if (share.originScope === 'unconfigured') return '尚未配置公开地址，请确认访客能够访问此实例。';
  return '';
}

function shareDetailRoute(id) {
  return 'shares/' + encodeURIComponent(id);
}

function groupShareCapsules(capsules) {
  const groups = new Map();
  for (const item of capsules) {
    const group = groups.get(item.timelineId) || {name: item.timelineName, items: []};
    group.items.push(item);
    groups.set(item.timelineId, group);
  }
  return [...groups.values()];
}

function shareCapsulePicker(capsules, checked = [], {management = false} = {}) {
  const selection = new Set(checked);
  return `<div class="share-picker">${groupShareCapsules(capsules).map(group =>
    `<fieldset class="share-group"><legend>${esc(group.name)}</legend>
      ${group.items.map(item => `<div class="share-pick-row${management ? ' card' : ''}">
        <label class="share-checkbox">
          <input type="checkbox" name="capsule" value="${esc(item.id)}" ${selection.has(item.id) ? 'checked' : ''}>
          ${management && item.mediaIds?.length ? shareCover(item.mediaIds[0]) : ''}
          <span>${esc(item.title)}<small>${item.eventDate ? esc(dateLabel(item.eventDate)) : ''} ${management ? '' : '<span data-already-shared hidden> · 已在合集</span>'}</small></span>
        </label>
        <button type="button" class="button secondary share-media-count" data-select-share-media="${esc(item.id)}"></button>
      </div>`).join('')}</fieldset>`).join('')}</div>`;
}

function shareAvailableMedia(item, selection = item.mediaIds) {
  const available = item.mediaIds || [];
  return (selection || []).filter(id => available.includes(id));
}

function shareSelectionEditor(form, capsules, {canSelect = () => true, onChange, getDestination = () => null, management = false} = {}) {
  const items = new Map(capsules.map(item => [item.id, item]));
  const edits = new Map();
  function activeEdits() {
    const id = getDestination()?.id || '';
    if (!edits.has(id)) edits.set(id, new Map());
    return edits.get(id);
  }
  const controls = [...form.querySelectorAll('[data-select-share-media]')];
  const picked = () => new FormData(form).getAll('capsule').map(id => items.get(id)).filter(Boolean);
  const selectionFor = item => shareAvailableMedia(item, activeEdits().get(item.id) ?? getDestination()?.mediaSelections?.[item.id]);

  function refresh(busy = false) {
    const included = new Set(picked().map(item => item.id));
    const existing = new Set(getDestination()?.capsuleIds || []);
    for (const button of controls) {
      const item = items.get(button.dataset.selectShareMedia);
      const media = selectionFor(item).length;
      const total = item.mediaIds?.length;
      if (management) button.hidden = !included.has(item.id) || !total;
      button.disabled = busy || !included.has(item.id) || !canSelect(item) || !total;
      const label = total === undefined ? '素材不可用' : media === 0 ? '仅文字' : `素材 ${media}/${total}`;
      button.textContent = label;
      button.setAttribute('aria-label', `选择「${item.title}」的分享素材，${label}`);
      const inCollection = button.closest('.share-pick-row')?.querySelector('[data-already-shared]');
      if (inCollection) inCollection.hidden = !existing.has(item.id);
    }
    const totalText = form.querySelector('[data-share-total]');
    if (totalText) {
      const selected = picked();
      const mediaCount = selected.reduce((total, item) => total + selectionFor(item).length, 0);
      totalText.textContent = `已选 ${selected.length} 个胶囊 · ${mediaCount} 项素材`;
    }
  }

  for (const button of controls) {
    button.onclick = () => {
      const item = items.get(button.dataset.selectShareMedia);
      const draft = activeEdits();
      selectShareMedia(item, selectionFor(item), selection => {
        if (!form.isConnected) return;
        draft.set(item.id, selection);
        onChange?.();
      });
    };
  }
  return {
    refresh,
    picked,
    hasEdits: id => activeEdits().has(id),
    selections: include => Object.fromEntries(picked()
      .filter(item => include(item) && canSelect(item))
      .map(item => [item.id, selectionFor(item)])),
  };
}

function selectShareMedia(item, initial, apply) {
  const dialog = showDialog(`<div class="share-media-header">
    <h2>选择分享素材</h2><p class="muted">${esc(item.title)}</p>
  </div>
  <form class="share-media-form">
    <p class="muted">持有链接的人只能查看所选素材。取消全选可仅分享文字。</p>
    <div class="actions share-media-toolbar"><button class="text-button" type="button" data-select>全选</button>
      <button class="text-button" type="button" data-clear>清空</button></div>
    <div class="share-media-picker">${item.mediaIds.map((id, index) => `<div class="share-media-tile">
      <button type="button" data-preview-media="${esc(id)}" aria-label="预览素材 ${index + 1}">
        ${claraIcon('image')}<img alt="" decoding="async" hidden>
      </button>
      <input type="checkbox" name="media" value="${esc(id)}" aria-label="分享素材 ${index + 1}" ${initial.includes(id) ? 'checked' : ''}>
    </div>`).join('')}</div>
    <div class="actions share-media-footer"><span class="muted" role="status"></span>
      <button class="button secondary" type="button" data-cancel>取消</button><button class="button" type="submit">应用选择</button></div>
  </form>`, '选择分享素材', 'share-flow-sheet share-material-sheet');
  const form = dialog.querySelector('form');
  const inputs = [...form.querySelectorAll('input')];
  const selected = () => new Set(new FormData(form).getAll('media'));
  const refresh = () => {
    const size = selected().size;
    form.querySelector('[role=status]').textContent = size ? `已选 ${size} / ${item.mediaIds.length}` : '仅分享文字';
  };
  const setAll = value => { inputs.forEach(input => { input.checked = value; }); refresh(); };
  form.onchange = refresh;
  form.querySelector('[data-select]').onclick = () => setAll(true);
  form.querySelector('[data-clear]').onclick = () => setAll(false);
  form.querySelector('[data-cancel]').onclick = () => dialog.close();
  form.onsubmit = event => {
    event.preventDefault();
    const selection = selected();
    const existingOrder = initial.filter(id => selection.has(id));
    const earlier = new Set(existingOrder);
    apply([...existingOrder, ...item.mediaIds.filter(id => selection.has(id) && !earlier.has(id))]);
    dialog.close();
  };
  const request = new AbortController();
  let pending = null;
  function loadThumbnail(tile) {
    const url = api + endpoint('/media', tile.dataset.previewMedia);
    fetch(url, {method: 'HEAD', signal: request.signal}).then(response => {
      if (!response.ok || request.signal.aborted) return;
      const type = (response.headers.get('content-type') || '').split(';')[0];
      const video = type.startsWith('video/') || type === 'application/octet-stream';
      if (!video && !type.startsWith('image/')) return;
      if (video) {
        tile.classList.add('share-video-tile');
        tile.querySelector('.clara-icon').outerHTML = claraIcon('play');
      }
      const img = tile.querySelector('img');
      img.onload = () => { img.hidden = false; };
      img.src = video ? url + '/poster' : url;
    }).catch(() => {});
  }
  if ('IntersectionObserver' in window) {
    pending = new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        pending.unobserve(entry.target);
        loadThumbnail(entry.target);
      }
    }, {root: dialog, rootMargin: '120px'});
  }
  dialog.addEventListener('close', () => {
    pending?.disconnect();
    request.abort();
  }, {once: true});
  for (const tile of form.querySelectorAll('[data-preview-media]')) {
    tile.onclick = () => showMedia(item.mediaIds, item.mediaIds.indexOf(tile.dataset.previewMedia));
    if (pending) pending.observe(tile);
    else loadThumbnail(tile);
  }
  refresh();
}

const shareMediaRequests = new WeakMap();
async function renderCapsuleSharedMedia(id, article) {
  if (!article?.isConnected) return;
  const request = Symbol();
  shareMediaRequests.set(article, request);
  try {
    const result = await req(endpoint('/capsules', id) + '/shared-media');
    if (!article.isConnected || shareMediaRequests.get(article) !== request) return;
    article.querySelectorAll('.share-media-indicator, .share-memberships').forEach(node => node.remove());
    const tiles = [...article.querySelectorAll('.capsule-media [data-media-id]')];
    const ids = tiles.map(tile => tile.dataset.mediaId);
    const collections = (result.collections || []).filter(item => item.mediaIds?.some(id => ids.includes(id)));
    const sharedIDs = new Set(ids.filter(id => collections.some(item => item.mediaIds.includes(id))));
    if (!sharedIDs.size) return;
    for (const tile of tiles) {
      if (!sharedIDs.has(tile.dataset.mediaId)) continue;
      const badge = document.createElement('span');
      badge.className = 'share-media-indicator';
      badge.title = '正在分享';
      badge.setAttribute('role', 'img');
      badge.setAttribute('aria-label', '正在分享');
      badge.innerHTML = claraIcon('link');
      tile.append(badge);
    }
    const summary = document.createElement('button');
    summary.type = 'button';
    summary.className = 'text-button share-memberships';
    summary.innerHTML = `${claraIcon('link')} ${sharedIDs.size} 项正在分享`;
    summary.onclick = () => {
      const sheet = showDialog(`<div class="page-heading"><h2>正在分享的素材</h2>
        <form method="dialog"><button class="icon-button" aria-label="关闭">${claraIcon('close')}</button></form></div>
        <div class="list-card">${collections.map((item, index) => {
          const positions = ids.flatMap((id, position) => item.mediaIds.includes(id) ? [position + 1] : []);
          return `<button type="button" class="list-row" data-collection-index="${index}">${claraIcon('link')}
            <span><strong>${esc(item.name)}</strong><br><small>素材 ${positions.join('、')}</small></span>${claraIcon('chevron')}</button>`;
        }).join('')}</div>`, '正在分享的素材');
      for (const button of sheet.querySelectorAll('[data-collection-index]')) {
        button.onclick = () => {
          sheet.close();
          void openSubpage(shareDetailRoute(collections[Number(button.dataset.collectionIndex)].id));
        };
      }
    };
    article.querySelector('.capsule-media').before(summary);
  } catch {
    // This optional metadata must not prevent the capsule from opening.
  }
}

function refreshVisibleSharedMedia() {
  const {tab, id} = route();
  if (tab === 'capsule' || tab === 'comments') void renderCapsuleSharedMedia(id, document.getElementById('capsule-' + id));
}

function openTimelineShare() {
  const timeline = currentTimeline();
  if (timeline) void openShareComposer({timeline});
}

function openCapsuleShare(id) {
  return openShareComposer({capsuleId: id});
}

async function openShareComposer({timeline, capsuleId} = {}) {
  const account = state.user;
  const generation = renderGeneration;
  try {
    const [shares, eligible, options] = await Promise.all([req('/shares'), req('/shares/eligible'), shareLinkOptions()]);
    if (state.user !== account || generation !== renderGeneration) return;
    const capsules = eligible.filter(item => (!timeline || item.timelineId === timeline.id) && (!capsuleId || item.id === capsuleId));
    if (!capsules.length) {
      showToast('没有可分享的胶囊');
      return;
    }
    const containing = capsuleId ? shares.filter(share => (share.capsuleIds || []).includes(capsuleId)) : [];
    const destinations = shares.filter(share => share.status === 'active');
    const title = timeline ? '分享时间线' : capsuleId ? '分享胶囊' : '新建分享合集';
    const initialName = [...(timeline?.name || (capsuleId ? capsules[0].title : ''))].slice(0, shareNameLimit).join('');
    const dialog = showDialog(`<h2>${title}</h2>${timeline ? `<p class="muted">已勾选「${esc(timeline.name)}」现有的可分享胶囊。以后新建的胶囊需要手动加入。</p>` : ''}
      ${containing.length ? `<div class="card list-card share-containing" aria-label="已加入的合集">
        <p>已加入的合集</p>${containing.map(share => `<button type="button" class="list-row" data-collection="${esc(share.id)}">
          ${claraIcon('link')}<span>${esc(share.name)}<small>${esc(shareStatuses[share.status])}</small></span>${claraIcon('chevron')}</button>`).join('')}
      </div>` : ''}
      <form>
        ${destinations.length && (timeline || capsuleId) ? `<label class="field">分享方式<select name="mode"><option value="create">新建合集</option><option value="append">加入已有合集</option></select></label>` : ''}
        <div data-create>
          <label class="field">合集名称<input name="name" value="${esc(initialName)}" required></label>
          <label class="field">链接有效期<select name="days">${shareExpiryOptions(options.permanent === true)}</select></label>
          ${options.generatePassword === true ? `<label class="share-checkbox"><input type="checkbox" name="generatePassword">
            <span>生成随机密码<small>密码会包含在分享链接中</small></span></label>` : ''}
        </div>
        <div data-append hidden>
          <label class="field">选择合集<select name="collection"><option value="">请选择</option>
            ${destinations.map(share => `<option value="${esc(share.id)}">${esc(share.name)} · ${esc(shareSummary(share))}</option>`).join('')}
          </select></label>
          <p class="notice">保存后，持有原链接的人可以看到本次新增的胶囊和修改后的素材。</p>
        </div>
        <h3>选择分享内容</h3>
        ${capsuleId ? `<div class="share-pick-row share-single-capsule">
          <span><strong>${esc(capsules[0].title)}</strong><small class="muted" data-already-shared hidden>已在合集</small></span>
          <input type="hidden" name="capsule" value="${esc(capsuleId)}">
          <button type="button" class="button secondary share-media-count" data-select-share-media="${esc(capsuleId)}"></button>
        </div>` : shareCapsulePicker(capsules, timeline ? capsules.map(item => item.id) : [])}
        <p class="muted" data-visibility>持有链接的人无需登录即可查看所选胶囊和素材。</p>
        <p class="muted" data-share-total role="status"></p>
        <p class="danger-text" role="alert"></p>
        <div class="actions"><button type="button" class="button secondary" data-cancel>取消</button><button type="submit" class="button">创建合集</button></div>
      </form>`, title, 'share-flow-sheet');
    const form = dialog.querySelector('form');
    const submit = form.querySelector('[type=submit]');
    const name = form.elements.namedItem('name');
    const destination = form.elements.namedItem('collection');
    const mode = form.elements.namedItem('mode');
    const errorText = form.querySelector('[role=alert]');
    const appending = () => mode?.value === 'append';
    let busy = false;
    let destinationShare = null;
    let destinationRequest;
    const editor = shareSelectionEditor(form, capsules, {
      getDestination: () => appending() ? destinationShare : null,
      onChange: () => {
        errorText.textContent = '';
        refresh();
      },
    });
    function refresh() {
      const append = appending();
      const included = editor.picked();
      const hasSelectionSupport = included.every(item => Array.isArray(item.mediaIds));
      const destinationReady = !!destinationShare && destinationShare.id === destination?.value;
      const changesDestination = included.some(item =>
        !destinationShare?.capsuleIds?.includes(item.id) || editor.hasEdits(item.id));
      name.disabled = append;
      if (destination) destination.disabled = !append;
      form.querySelector('[data-create]').hidden = append;
      form.querySelector('[data-append]').hidden = !append;
      form.querySelector('[data-visibility]').hidden = append;
      submit.textContent = append ? '加入合集' : '创建合集';
      submit.disabled = busy || included.length === 0 || !hasSelectionSupport ||
        (append ? !destinationReady || !changesDestination : !name.value.trim());
      editor.refresh(busy || append && !destinationReady);
      if (!hasSelectionSupport) {
        errorText.textContent = '当前实例没有返回素材范围，请升级实例后重试。';
      } else if (append && destinationReady && included.length && !changesDestination) {
        errorText.textContent = '所选胶囊已在此合集，可调整素材后保存。';
      }
    }
    form.addEventListener('input', () => {
      errorText.textContent = '';
      refresh();
    });
    if (mode && destination) {
      const loadDestination = async () => {
        destinationRequest?.abort();
        destinationShare = null;
        const id = appending() ? destination.value : '';
        refresh();
        if (!id) return;
        const request = new AbortController();
        destinationRequest = request;
        errorText.textContent = '正在载入已有分享范围…';
        try {
          const detail = await req(endpoint('/shares', id), {signal: request.signal});
          if (request.signal.aborted || !dialog.open) return;
          if (detail.status !== 'active' || !detail.mediaSelections) throw Error('无法读取该合集的分享范围。');
          destinationShare = detail;
          errorText.textContent = '';
        } catch (error) {
          if (!request.signal.aborted) errorText.textContent = error.message;
        } finally {
          if (!request.signal.aborted && dialog.open) refresh();
        }
      };
      destination.onchange = loadDestination;
      mode.onchange = loadDestination;
    }
    dialog.addEventListener('close', () => destinationRequest?.abort(), {once: true});
    refresh();
    dialog.addEventListener('cancel', event => { if (busy) event.preventDefault(); });
    form.querySelector('[data-cancel]').onclick = () => { if (!busy) dialog.close(); };
    for (const button of dialog.querySelectorAll('[data-collection]')) {
      button.onclick = () => {
        if (busy) return;
        dialog.close();
        openSubpage(shareDetailRoute(button.dataset.collection));
      };
    }

    form.onsubmit = async event => {
      event.preventDefault();
      if (submit.disabled) return;
      const append = appending();
      const capsuleIds = editor.picked().map(item => item.id);
      if (!append && [...name.value.trim()].length > shareNameLimit) {
        errorText.textContent = `合集名称最多 ${shareNameLimit} 个字符。`;
        return;
      }
      busy = true;
      refresh();
      errorText.textContent = '';
      const inputs = [...form.querySelectorAll('input:not(:disabled), select:not(:disabled), [data-cancel]')];
      try {
        const existing = new Set(append ? destinationShare.capsuleIds : []);
        const mediaSelections = editor.selections(item => !existing.has(item.id) || editor.hasEdits(item.id));
        inputs.forEach(input => { input.disabled = true; });
        const result = append
          ? await req(endpoint('/shares', destinationShare.id), json('PATCH', {
            addCapsuleIds: capsuleIds.filter(id => !existing.has(id)), mediaSelections,
          }))
          : await req('/shares', json('POST', {
            name: name.value.trim(), capsuleIds, mediaSelections, expiresInDays: Number(form.elements.namedItem('days').value),
            generatePassword: form.elements.namedItem('generatePassword')?.checked === true,
          }));
        if (!dialog.open) return;
        dialog.close();
        refreshVisibleSharedMedia();
        showShareResult(result, append);
      } catch (error) {
        errorText.textContent = error.message;
      } finally {
        inputs.forEach(input => { input.disabled = false; });
        busy = false;
        refresh();
      }
    };
  } catch (error) {
    showToast(error.message);
  }
}

function shareLinkControls(share, collection = false) {
  if (!share.url || share.status !== 'active') return '';
  const preview = new URL(share.url, location.origin);
  if (!['http:', 'https:'].includes(preview.protocol)) return '';
  preview.searchParams.set('preview', '1');
  return `<div class="actions${collection ? ' share-collection-links' : ''}">
    ${share.capsuleCount ? `<button type="button" class="button secondary" onclick="copyShareLink(${arg(share.url)})">${collection ? claraIcon('copy') : ''}复制链接</button>` : ''}
    <a class="text-button" href="${esc(preview.href)}" target="_blank" rel="noopener noreferrer">${collection ? claraIcon('external') : ''}预览访客页</a>
  </div>`;
}

function showShareResult(share, appended) {
  const title = appended ? '已加入合集' : '分享合集已创建';
  const scopeMessage = shareScopeMessage(share);
  const dialog = showDialog(`<h2>${title}</h2><p>${esc(share.name)} · ${esc(shareSummary(share))}</p>
    ${scopeMessage ? `<p class="notice">${scopeMessage}</p>` : ''}
    ${share.url ? `<label class="field">分享链接<input readonly value="${esc(share.url)}"></label>` : ''}
    ${shareLinkControls(share)}
    <button type="button" class="text-button" data-detail>查看合集${claraIcon('chevron')}</button>`, title);
  dialog.querySelector('[data-detail]').onclick = () => {
    dialog.close();
    openSubpage(shareDetailRoute(share.id));
  };
}


function sharePageHeading(title, fallback, action = '', extraClass = '') {
  return `<header class="share-page-heading ${extraClass}">
    <button type="button" class="icon-button" aria-label="返回" onclick="pageBack(${arg(fallback)})">${claraIcon('back')}</button>
    <h1>${title}</h1>${action}
  </header>`;
}

function sharedCapsuleMonth(item) {
  const month = /^(\d{4})-(\d{2})/.exec(item.eventDate || '');
  return month ? `${month[1]}年${Number(month[2])}月` : '未设日期';
}

function shareCompactDate(value) {
  const parts = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value || '');
  return parts ? `${parts[1]}/${Number(parts[2])}/${Number(parts[3])}` : '';
}

function shareMatches(item, query) {
  return [item.title, item.timelineName, item.eventDate, shareCompactDate(item.eventDate), item.eventDate && dateLabel(item.eventDate), sharedCapsuleMonth(item)]
    .some(value => String(value || '').toLocaleLowerCase().includes(query));
}

function shareCover(id) {
  const thumbnail = id && mediaThumbnailURL(id);
  const original = thumbnail && !claraOffline.disconnected ? api + endpoint('/media', id) : '';
  return `<span class="share-cover">${claraIcon(id ? 'image' : 'archive')}${thumbnail ?
    `<img src="${esc(thumbnail)}" data-original-url="${esc(original)}" alt="" loading="lazy" decoding="async"
      onload="this.hidden=false" onerror="fallbackCapsuleThumbnail(this)">` : ''}</span>`;
}

async function renderShares(id, generation) {
  const subpage = route().commentId;
  const detailRoute = id ? shareDetailRoute(id) : 'shares';
  const fallback = !id ? 'my' : subpage ? detailRoute : 'shares';
  const title = !id ? '分享管理' : subpage === 'edit' ? '编辑分享内容' : subpage === 'stats' ? '访客统计' :
    subpage.startsWith('capsule:') ? '已分享胶囊' : '分享合集';
  const heading = sharePageHeading(title, fallback, '', id && !subpage ? 'share-collection-heading' : '');
  const retry = error => {
    if (generation !== renderGeneration) return;
    page.innerHTML = `${heading}<p class="notice" role="alert">${esc(error.message)}</p>
      <button type="button" class="text-button" onclick="renderRoute()">重试</button>`;
  };
  page.innerHTML = `${heading}<p class="empty" role="status">正在加载…</p>`;
  try {
    if (subpage === 'stats' && id) {
      await renderShareStats(id, generation);
      return;
    }
    if (id) {
      const share = await req(endpoint('/shares', id));
      if (generation !== renderGeneration) return;
      if (subpage === 'edit' && share.status !== 'revoked') await editShareCollection(share, generation);
      else if (subpage.startsWith('capsule:')) {
        const item = share.capsules?.find(capsule => capsule.id === subpage.slice(8));
        if (!item) throw Error('暂无可见胶囊');
        await renderSharedCapsule(item, share.mediaSelections?.[item.id], detailRoute, generation);
      } else renderShareDetail(share);
      return;
    }
    const shares = await req('/shares');
    if (generation !== renderGeneration) return;
    page.innerHTML = `${heading}<div class="share-filters" role="group" aria-label="链接状态">${Object.entries(shareStatuses).map(([key, label]) =>
      `<button type="button" data-status="${key}">${label}</button>`).join('')}</div>
      <div class="share-card-list" id="share-list"></div>`;
    const filters = [...page.querySelectorAll('[data-status]')];
    const list = page.querySelector('#share-list');
    function refresh() {
      for (const filter of filters) filter.setAttribute('aria-pressed', String(filter.dataset.status === shareStatusFilter));
      list.innerHTML = shares.filter(share => share.status === shareStatusFilter).map(share => {
        const path = shareDetailRoute(share.id);
        const sources = shareSources(share);
        return `<a class="card list-row" href="#${path}" onclick="event.preventDefault();openSubpage(${arg(path)})">
          ${claraIcon('archive')}<span>${esc(share.name)}<small>${esc(shareSummary(share))}</small>
          ${sources ? `<small>${esc(sources)}</small>` : ''}</span>${claraIcon('chevron')}</a>`;
      }).join('') || `<div class="card"><p>没有${shareStatuses[shareStatusFilter]}的分享合集</p>
        ${shareStatusFilter === 'active' ? '<p class="muted">从时间线或胶囊的分享入口创建合集。</p>' : ''}</div>`;
    }
    for (const filter of filters) filter.onclick = () => { shareStatusFilter = filter.dataset.status; refresh(); };
    refresh();
  } catch (error) { retry(error); }
}

function renderShareDetail(share) {
  const detail = shareDetailRoute(share.id);
  const sources = share.sourceTimelines || [];
  const scope = share.originScope === 'lan' ? '仅局域网可访问。' :
    share.originScope === 'unconfigured' ? '可在实例设置中配置外网分享地址。' : '';
  const entries = [...(share.capsules || [])]
    .sort((a, b) => (b.eventDate || '').localeCompare(a.eventDate || '') || a.id.localeCompare(b.id))
    .map(item => ({item, media: Array.isArray(item.mediaIds) ? shareAvailableMedia(item, share.mediaSelections?.[item.id]) : null}));
  const totalMedia = entries.every(entry => entry.media) ? entries.reduce((total, entry) => total + entry.media.length, 0) : null;
  const actions = share.status === 'revoked' ? '' : `<details class="share-actions-menu">
    <summary class="icon-button" aria-label="合集操作">${claraIcon('more')}</summary>
    <div class="card list-card">
      <button type="button" class="list-row" data-rename-share>修改合集名称</button>
      <button type="button" class="list-row" onclick="openSubpage(${arg(detail + '/stats')})">访客统计</button>
      <button type="button" class="list-row" onclick="renewShare(${arg(share.id)})">续期</button>
      <button type="button" class="list-row danger-text" onclick="revokeShare(${arg(share.id)})">撤销链接</button>
    </div></details>`;
  page.innerHTML = `${sharePageHeading('分享合集', 'shares', actions, 'share-collection-heading')}<div class="page-stack share-collection-detail">
    <section class="share-detail-intro">
      <h2>${esc(share.name)}</h2>
      <p class="muted">${[shareStatuses[share.status], sources.length === 1 && sources[0].name, shareExpiryLabel(share)].filter(Boolean).map(esc).join(' · ')}</p>
      ${scope && share.status === 'active' ? `<p class="muted">${scope}</p>` : ''}
      ${shareLinkControls(share, true)}
    </section>
    <section>
      <div class="share-content-heading"><div><h3>分享内容</h3>
        <p>${Number(share.capsuleCount || 0)} 个胶囊${totalMedia === null ? '' : ` · ${totalMedia} 项素材`}</p></div>
        ${share.status !== 'revoked' ? `<button type="button" class="text-button" onclick="openSubpage(${arg(detail + '/edit')})">${claraIcon('edit')}编辑分享内容</button>` : ''}</div>
      ${entries.length > 1 ? `<label class="search-field share-collection-search">${claraIcon('search')}
        <input class="clara-input" type="search" data-shared-search aria-label="按标题、日期或时间线搜索" placeholder="按标题、日期或时间线搜索">
      </label>` : ''}
      <div data-shared-capsules></div>
    </section>
  </div>`;
  const menu = page.querySelector('.share-actions-menu');
  if (menu) {
    menu.addEventListener('click', event => { if (event.target.closest('button')) menu.open = false; });
    menu.addEventListener('focusout', event => { if (event.relatedTarget && !menu.contains(event.relatedTarget)) menu.open = false; });
    menu.addEventListener('keydown', event => {
      if (event.key !== 'Escape' || !menu.open) return;
      menu.open = false;
      menu.querySelector('summary').focus();
    });
    menu.querySelector('[data-rename-share]').onclick = () => renameShare(share);
  }
  const search = page.querySelector('[data-shared-search]');
  const list = page.querySelector('[data-shared-capsules]');
  function draw() {
    const query = search?.value.trim().toLocaleLowerCase() || '';
    const visible = entries.filter(({item}) => shareMatches(item, query));
    let lastMonth;
    list.innerHTML = (visible.length && query ? `<p class="muted">找到 ${visible.length} 个胶囊</p>` : '') +
      visible.map(({item, media}) => {
        const month = sharedCapsuleMonth(item);
        const group = month !== lastMonth ? `<h4 class="share-month">${month}</h4>` : '';
        lastMonth = month;
        const path = detail + '/' + encodeURIComponent('capsule:' + item.id);
        const meta = [shareCompactDate(item.eventDate), sources.length > 1 && item.timelineName,
          media && (media.length ? `${media.length} 项素材` : '仅文字和地点')].filter(Boolean).map(esc).join(' · ');
        return `${group}<a class="card list-row share-capsule-row" href="#${path}" onclick="event.preventDefault();openSubpage(${arg(path)})">
          ${shareCover(media?.[0])}<span>${esc(item.title)}<small>${meta}</small></span>${claraIcon('chevron')}</a>`;
      }).join('') || `<p class="empty">${query ? '没有符合条件的胶囊' : '暂无可见胶囊'}</p>`;
  }
  search?.addEventListener('input', draw);
  draw();
}

async function renderSharedCapsule(item, selected, fallback, generation) {
  const media = Array.isArray(item.mediaIds) ? shareAvailableMedia(item, selected) : null;
  page.innerHTML = `${sharePageHeading('已分享胶囊', fallback)}<div class="page-stack">
    <div><h2>${esc(item.title)}</h2><p class="muted">${[item.timelineName, item.eventDate && dateLabel(item.eventDate)].filter(Boolean).map(esc).join(' · ')}</p></div>
    <div data-shared-content role="status">正在读取正文…</div>
    ${media?.length ? `<section><h3>已分享素材 · ${media.length} 项</h3>${mediaTiles(media)}</section>` :
      media === null ? '<p class="muted">此实例未提供素材清单，可在访客页查看。</p>' : ''}
  </div>`;
  const content = page.querySelector('[data-shared-content]');
  try {
    const capsule = await req(endpoint('/capsules', item.id));
    if (generation !== renderGeneration) return;
    const address = capsuleAddress(capsule.location);
    content.innerHTML = [
      capsule.body?.trim() && `<p class="capsule-text">${esc(capsule.body)}</p>`,
      address && `<p>地点 · ${esc(address)}</p>`,
      !capsule.body?.trim() && !address && media?.length === 0 && '<p class="muted">此胶囊暂无正文、地点或素材。</p>',
    ].filter(Boolean).join('');
  } catch {
    if (generation === renderGeneration) content.innerHTML = '<button type="button" class="text-button" onclick="renderRoute()">正文加载失败，点击重试</button>';
  }
}

async function renameShare(share) {
  const generation = renderGeneration;
  const dialog = showDialog(`<form><h2>修改合集名称</h2>
    <label class="field">合集名称<input name="name" maxlength="${shareNameLimit}" required value="${esc(share.name)}"></label>
    <p class="danger-text" role="alert"></p>
    <div class="actions"><button type="button" class="button secondary" data-cancel>取消</button><button type="submit" class="button">保存</button></div>
  </form>`, '修改合集名称', 'share-flow-sheet');
  const form = dialog.querySelector('form');
  const input = form.elements.name;
  const submit = form.querySelector('[type=submit]');
  const cancel = form.querySelector('[data-cancel]');
  cancel.onclick = () => dialog.close();
  dialog.addEventListener('cancel', event => { if (submit.disabled) event.preventDefault(); });
  form.onsubmit = async event => {
    event.preventDefault();
    if (submit.disabled) return;
    const name = input.value.trim();
    if (name === share.name) { dialog.close(); return; }
    if (!name) { form.querySelector('[role=alert]').textContent = '请输入合集名称'; return; }
    submit.disabled = cancel.disabled = input.disabled = true;
    try {
      await req(endpoint('/shares', share.id), json('PATCH', {name}));
      dialog.close();
      if (generation === renderGeneration) await renderRoute();
    } catch (error) {
      form.querySelector('[role=alert]').textContent = error.message;
    } finally { submit.disabled = cancel.disabled = input.disabled = false; }
  };
}

async function editShareCollection(share, generation) {
  const eligible = await req('/shares/eligible');
  if (generation !== renderGeneration) return;
  const initial = share.capsules || [];
  const all = new Map(eligible.map(item => [item.id, item]));
  const eligibleIds = new Set(all.keys());
  for (const item of initial) if (!all.has(item.id)) all.set(item.id, item);
  const items = [...all.values()];
  const initialIds = new Set(share.capsuleIds || initial.map(item => item.id));
  const supported = eligible.every(item => Array.isArray(item.mediaIds));
  const detail = shareDetailRoute(share.id);
  page.innerHTML = `${sharePageHeading('编辑分享内容', detail)}
    <form class="share-content-editor page-stack">
      <input class="clara-input" type="search" data-edit-search aria-label="搜索胶囊" placeholder="搜索胶囊">
      <p class="muted">可从多条时间线选择。保存后，原链接中的内容会立即更新。</p>
      ${shareCapsulePicker(items, initialIds, {management:true})}
      <p class="empty" data-no-choices hidden>没有符合条件的胶囊</p>
      <div class="share-editor-footer">
        <p class="muted" data-share-total role="status"></p>
        <p class="danger-text" role="alert">${supported ? '' : '请先更新实例服务，再编辑分享素材。'}</p>
        <button type="submit" class="button">保存分享内容</button>
      </div>
    </form>`;
  const form = page.querySelector('form');
  const submit = form.querySelector('[type=submit]');
  const search = form.querySelector('[data-edit-search]');
  const error = form.querySelector('[role=alert]');
  const rows = [...form.querySelectorAll('.share-pick-row')];
  const checkboxes = [...form.querySelectorAll('[name=capsule]')];
  let busy = false;
  const editor = shareSelectionEditor(form, items, {
    canSelect: item => eligibleIds.has(item.id),
    onChange: refresh,
    getDestination: () => share,
    management: true,
  });
  function selection() {
    return {
      addCapsuleIds: checkboxes.filter(input => input.checked && !initialIds.has(input.value)).map(input => input.value),
      removeCapsuleIds: checkboxes.filter(input => !input.checked && initialIds.has(input.value)).map(input => input.value),
      mediaSelections: editor.selections(item => !initialIds.has(item.id) || editor.hasEdits(item.id)),
    };
  }
  function refresh() {
    editor.refresh(busy || !supported);
    const {addCapsuleIds, removeCapsuleIds, mediaSelections} = selection();
    const count = initialIds.size + addCapsuleIds.length - removeCapsuleIds.length;
    const changed = addCapsuleIds.length || removeCapsuleIds.length || Object.keys(mediaSelections).length;
    form.querySelector('[data-share-total]').textContent = !count && changed
      ? '保存后，访客将看不到该合集中的任何胶囊。' : `已选 ${count} 个胶囊`;
    submit.disabled = busy || !changed || !supported;
    submit.textContent = busy ? '正在保存…' : '保存分享内容';
  }
  search.oninput = () => {
    const query = search.value.trim().toLocaleLowerCase();
    for (const row of rows) row.hidden = !shareMatches(all.get(row.querySelector('input').value), query);
    for (const group of form.querySelectorAll('.share-group')) group.hidden = !group.querySelector('.share-pick-row:not([hidden])');
    form.querySelector('[data-no-choices]').hidden = rows.some(row => !row.hidden);
  };
  for (const input of checkboxes) input.disabled = !supported;
  form.addEventListener('change', refresh);
  search.oninput();
  refresh();
  form.onsubmit = async event => {
    event.preventDefault();
    if (submit.disabled) return;
    const payload = selection();
    busy = true;
    error.textContent = '';
    refresh();
    search.disabled = true;
    for (const input of checkboxes) input.disabled = true;
    try {
      await req(endpoint('/shares', share.id), json('PATCH', payload));
      if (generation === renderGeneration) pageBack(detail);
    } catch (failure) {
      error.textContent = failure.message;
    } finally {
      busy = false;
      search.disabled = false;
      for (const input of checkboxes) input.disabled = !supported;
      if (generation === renderGeneration) refresh();
    }
  };
}

async function copyShareLink(url) {
  try {
    if (navigator.clipboard) await navigator.clipboard.writeText(url);
    else {
      const field = document.createElement('textarea');
      field.value = url;
      (document.querySelector('dialog[open]') || document.body).append(field);
      field.select();
      const copied = document.execCommand('copy');
      field.remove();
      if (!copied) throw Error('复制失败');
    }
    showToast('已复制链接');
  } catch {
    const dialog = showDialog(`<form method="dialog"><h2>分享链接</h2><label class="field">复制此地址
      <input readonly value="${esc(url)}"></label><button class="text-button">关闭</button></form>`, '分享链接');
    dialog.querySelector('input').select();
  }
}

async function renewShare(id) {
  const generation = renderGeneration;
  let options;
  try { options = await shareLinkOptions(); }
  catch (error) { showToast(error.message); return; }
  if (generation !== renderGeneration) return;
  const dialog = showDialog(`<form method="dialog"><h2>续期分享链接</h2>
    <label class="field">从今天起的有效期<select name="days">${shareExpiryOptions(options.permanent === true)}</select></label>
    <div class="actions"><button class="button secondary" value="cancel">取消</button><button class="button" value="renew">续期</button></div></form>`, '续期分享链接');
  await new Promise(resolve => dialog.addEventListener('close', resolve, {once: true}));
  if (dialog.returnValue !== 'renew') return;
  try {
    const expiresInDays = Number(dialog.querySelector('select').value);
    await req(endpoint('/shares', id) + '/renew', json('POST', {expiresInDays}));
    if (route().tab === 'shares') await renderRoute();
    showToast('链接已续期');
  } catch (error) {
    showToast(error.message);
  }
}

async function revokeShare(id) {
  if (!await askConfirm('撤销分享链接？', '撤销后访客无法继续查看此地址。', '撤销链接')) return;
  try {
    await req(endpoint('/shares', id), {method: 'DELETE'});
    if (route().tab === 'shares') await renderRoute();
    showToast('链接已撤销');
  } catch (error) {
    showToast(error.message);
  }
}
async function renderShareStats(id, generation) {
  const path = endpoint('/shares', id) + '/stats';
  const data = await req(path + '?days=30');
  if (generation !== renderGeneration) return;
  const heading = sharePageHeading('访客统计', shareDetailRoute(id),
    '<button type="button" class="text-button" data-refresh-stats>刷新</button>');
  page.innerHTML = `${heading}<div class="page-stack">
    <section class="card"><p>累计 ${Number(data.total || 0)} 次访问 · ${Number(data.uniqueVisitors || 0)} 位访客</p>
      <p class="muted">近 ${Number(data.rangeDays || 30)} 天 ${Number(data.periodTotal || 0)} 次访问 · ${Number(data.periodUniqueVisitors || 0)} 位访客<br>
        最近访问：${data.lastVisitAt ? esc(new Date(data.lastVisitAt).toLocaleDateString('zh-CN')) : '暂无'}</p></section>
    <section class="card share-stat-row">${claraIcon('heart')}<span>访客点赞</span><span>${Number(data.likes || 0)} 个</span></section>
    ${data.legacyViewsWithoutVisitor ? '<p class="muted">访客人数从启用去重统计时开始计算。</p>' : ''}
    <label class="card share-stat-row"><span>统计此链接的访问和访客<small>保留 ${Number(data.retentionDays ?? 90)} 天。</small></span>
      <input type="checkbox" role="switch" ${data.enabled === true ? 'checked' : ''}></label>
    <p class="danger-text" data-stats-error role="alert" hidden></p>
    <ul class="share-stats-days">${(data.days || []).map(day => `<li><time>${esc(day.day)}</time><span>${Number(day.views || 0)} 次 · ${Number(day.uniqueVisitors || 0)} 人</span></li>`).join('')}</ul>
  </div>`;
  const toggle = page.querySelector('[role=switch]');
  const refresh = page.querySelector('[data-refresh-stats]');
  const error = page.querySelector('[data-stats-error]');
  refresh.onclick = () => renderRoute();
  toggle.onchange = async () => {
    toggle.disabled = refresh.disabled = true;
    try {
      await req(path, json('PATCH', {enabled:toggle.checked}));
      if (generation === renderGeneration) await renderRoute();
    } catch (failure) {
      toggle.checked = data.enabled === true;
      error.hidden = false;
      error.textContent = failure.message;
    } finally { toggle.disabled = refresh.disabled = false; }
  };
}
