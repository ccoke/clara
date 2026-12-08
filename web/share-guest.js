const guestMain = document.querySelector('#share-guest');
const sharePath = location.pathname.replace(/\/$/, '');
const guestPreview = new URLSearchParams(location.search).get('preview') === '1';
const shareGuestErrors = {
  expired: ['分享链接已过期', '可以请分享者续期后再打开。'],
  revoked: ['分享链接已撤销', '可以联系分享者获取新链接。'],
  unavailable: ['分享内容已不可查看', '可以联系分享者确认链接和内容。'],
};

const guestEsc = value => String(value ?? '').replace(/[&<>"']/g, char => ({
  '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
}[char]));

const localDate = new Intl.DateTimeFormat('zh-CN', {year: 'numeric', month: 'long', day: 'numeric'});
const eventDateFormat = new Intl.DateTimeFormat('zh-CN', {
  year: 'numeric', month: 'long', day: 'numeric', timeZone: 'UTC',
});
const eventDate = value => {
  const date = new Date(value);
  return value && !Number.isNaN(+date) ? eventDateFormat.format(date) : '';
};
const capsuleTitle = item => item.title?.trim() || '时间胶囊';
const isVideo = asset => asset.contentType?.startsWith('video/');
const assetPath = asset => sharePath + '/media/' + encodeURIComponent(asset.id);
const assetPosterPath = asset => assetPath(asset) + (isVideo(asset) ? '/poster' : '');
const assetLabel = (asset, index) => asset.name?.trim() || ((isVideo(asset) ? '视频 ' : '照片 ') + (index + 1));

function shareHeaders(contentType) {
  const headers = new Headers();
  const csrf = document.cookie.split(/;\s*/).find(value => value.startsWith('clara_csrf='))?.slice(11);
  if (csrf) headers.set('X-Clara-CSRF', csrf);
  if (contentType) headers.set('Content-Type', contentType);
  return headers;
}

function showGuestStatus(title, description) {
  guestMain.innerHTML = `<section class="card share-guest-status" role="status"><h1>${guestEsc(title)}</h1>
    <p class="muted">${guestEsc(description)}</p></section>`;
}

function recordGuestVisit() {
  const eventId = Array.from(crypto.getRandomValues(new Uint8Array(16)),
    byte => byte.toString(16).padStart(2, '0')).join('');
  function recordWhenVisible() {
    if (document.visibilityState !== 'visible') return;
    document.removeEventListener('visibilitychange', recordWhenVisible);
    fetch(sharePath + '/visit', {
      method: 'POST', headers: shareHeaders('application/json'), keepalive: true,
      body: JSON.stringify({eventId}),
    }).catch(() => {});
  }
  document.addEventListener('visibilitychange', recordWhenVisible);
  recordWhenVisible();
}

async function prepareVideo(asset, status, signal) {
  const path = assetPath(asset) + '/playback';
  const request = async method => {
    const response = await fetch(path, {method, headers: shareHeaders(), signal});
    if (!response.ok) throw Error(response.status === 404 ? '这个视频已不可查看' : '视频暂时无法打开，请稍后重试');
    return response.json();
  };
  status.textContent = '正在准备视频…';
  let data = await request('POST');
  for (let attempt = 0; ['queued', 'processing'].includes(data.status) && attempt < 60; attempt++) {
    status.textContent = '正在处理视频…';
    await new Promise(resolve => setTimeout(resolve, 1500));
    signal.throwIfAborted();
    data = await request('GET');
  }
  if (data.status === 'failed') throw Error('视频处理失败，请稍后重试');
  if (data.status !== 'ready') throw Error('视频仍在处理中，请稍后重试');
  return data;
}

function renderTile(asset, capsuleIndex, index, remaining) {
  const name = assetLabel(asset, index);
  const label = remaining ? `查看其余 ${remaining} 项媒体` : `预览${isVideo(asset) ? '视频' : '照片'} ${name}`;
  return `<button class="share-tile" type="button" data-capsule="${capsuleIndex}" data-media="${index}" aria-label="${guestEsc(label)}">
    <img src="${guestEsc(assetPosterPath(asset))}" alt="" loading="lazy" decoding="async"${isVideo(asset) ? ' data-video-poster' : ''}>
    ${isVideo(asset) ? '<span class="share-play">' + claraIcon('play') + '</span>' : ''}
    ${remaining ? '<span class="share-more">+' + remaining + '</span>' : ''}
  </button>`;
}

// Poster generation has a bounded worker pool. Retry tiles that opened while it was busy.
guestMain.addEventListener('error', event => {
  const image = event.target;
  if (!image.matches?.('[data-video-poster]')) return;
  const attempt = Number(image.dataset.retry || 0);
  if (attempt >= 4) return;
  image.dataset.retry = String(attempt + 1);
  setTimeout(() => {
    if (!image.isConnected) return;
    const url = new URL(image.src);
    url.searchParams.set('retry', image.dataset.retry);
    image.src = url.href;
  }, 1000 * 2 ** attempt);
}, true);

function renderCapsule(item, index, showTimeline) {
  const assets = item.media || [];
  const shown = assets.slice(0, assets.length > 6 ? 5 : 6);
  const more = assets.length > 6 ? assets.length - shown.length : 0;
  const date = eventDate(item.eventDate);
  const locationLabel = typeof item.location === 'string' ? item.location : item.location?.label;
  const elapsedDays = item.timelineStartDate && date
    ? Math.floor((Date.parse(item.eventDate) - Date.parse(item.timelineStartDate)) / 86400000)
    : -1;
  const likes = Number(item.likes) || 0;
  return `<section class="share-entry" id="capsule-${index}">
    ${date ? `<time datetime="${guestEsc(item.eventDate)}">${guestEsc(date)}</time>` : ''}
    <article class="card share-card">
      <h2>${guestEsc(capsuleTitle(item))}</h2>
      ${locationLabel || item.milestone || elapsedDays >= 0 || (showTimeline && item.timelineName) ? `<div class="share-capsule-meta">
        ${showTimeline && item.timelineName ? `<span>${claraIcon('timeline')}${guestEsc(item.timelineName)}</span>` : ''}
        ${locationLabel ? `<span>${claraIcon('pin')}${guestEsc(locationLabel)}</span>` : ''}
        ${elapsedDays >= 0 ? `<span>${claraIcon('clock')}${elapsedDays} 天</span>` : ''}
        ${item.milestone ? `<span class="share-milestone">${claraIcon('star')}里程碑</span>` : ''}
      </div>` : ''}
      ${item.body ? `<p class="share-body">${guestEsc(item.body)}</p>` : ''}
      ${assets.length ? `<div class="share-media-grid" data-count="${shown.length + !!more}">
        ${shown.map((asset, assetIndex) => renderTile(asset, index, assetIndex, 0)).join('')}
        ${more ? renderTile(assets[shown.length], index, shown.length, more) : ''}
      </div>` : ''}
      <div class="share-actions">
        <button type="button" class="button secondary share-like" data-like="${index}" aria-pressed="${!guestPreview && item.likedByMe === true}" ${guestPreview ? 'disabled' : ''}>
          ${claraIcon('heart')}<span>点赞</span><span data-likes>${likes}</span>
        </button>
        ${assets.length ? `<button type="button" class="icon-button" data-capsule="${index}" data-media="0">${claraIcon('download')}预览与下载 · ${assets.length} 项</button>` : ''}
        <p class="share-error" data-like-error role="status" hidden></p>
      </div>
    </article>
  </section>`;
}

function renderShare(data, capsules, name) {
  const summary = data.summary;
  const count = summary?.capsuleCount ?? capsules.length;
  const mediaCount = summary?.mediaCount ?? capsules.reduce((total, item) => total + (item.media?.length || 0), 0);
  const firstDate = eventDate(summary?.firstDate ?? capsules.at(-1)?.eventDate);
  const lastDate = eventDate(summary?.lastDate ?? capsules[0]?.eventDate);
  const dateRange = firstDate === lastDate ? firstDate : firstDate + ' — ' + lastDate;
  const coverIndex = capsules.findIndex(item => item.media?.some(asset => !isVideo(asset)));
  const coverMedia = coverIndex < 0 ? -1 : capsules[coverIndex].media.findIndex(asset => !isVideo(asset));
  const cover = coverMedia < 0 ? null : capsules[coverIndex].media[coverMedia];
  const expiry = data.expiresAt ? new Date(data.expiresAt) : null;

  guestMain.innerHTML = `<header class="share-hero">
    <div class="share-hero-text">
      <h1>${guestEsc(name)}</h1>
      <div class="share-facts">
        <span>${claraIcon('timeline')}${count} 个胶囊</span>
        ${mediaCount ? `<span>${claraIcon('image')}${mediaCount} 项媒体</span>` : ''}
        ${firstDate ? `<span>${claraIcon('calendar')}${guestEsc(dateRange)}</span>` : ''}
      </div>
      ${expiry && !Number.isNaN(+expiry) ? `<p class="share-note share-expiry">有效期至 <time datetime="${expiry.toISOString()}">${guestEsc(localDate.format(expiry))}</time></p>` : data.expiresAt === null ? '<p class="share-note share-expiry">永久有效</p>' : ''}
    </div>
    ${cover ? `<button class="share-cover" type="button" data-capsule="${coverIndex}" data-media="${coverMedia}" aria-label="预览封面照片"><img src="${guestEsc(assetPath(cover))}" alt="" decoding="async" fetchpriority="high"></button>` : ''}
  </header>
  ${guestPreview ? `<p class="share-note share-preview-note">打开<a href="${guestEsc(sharePath)}">正式分享链接</a>即可点赞，并在 App 查看访客统计。</p>` : ''}
  <div class="share-layout">
    <div class="share-feed"></div>
    <div class="share-page-loader" hidden>
      <p class="share-note" data-page-status role="status"></p>
      <button type="button" class="button secondary" data-load-more>加载更多</button>
    </div>
  </div>
  <footer class="share-footer">
    ${!guestPreview && data.statsEnabled !== false ? '<p class="share-note">访问统计记录打开次数和独立访客数。</p>' : ''}
  </footer>
  <dialog class="share-viewer" aria-labelledby="share-viewer-title">
    <div class="share-viewer-bar">
      <h2 id="share-viewer-title"></h2><span class="share-counter"></span>
      <button type="button" class="icon-button" data-close aria-label="关闭预览">${claraIcon('close')}</button>
    </div>
    <div class="share-viewer-stage"></div>
    <div class="share-viewer-footer">
      <div class="share-viewer-controls">
        <button type="button" class="icon-button" data-prev aria-label="上一项">${claraIcon('back')}</button>
        <button type="button" class="icon-button" data-next aria-label="下一项">${claraIcon('chevron')}</button>
      </div>
      <button type="button" class="button secondary" data-download>${claraIcon('download')}<span>下载</span></button>
    </div>
    <p class="share-download-status" role="status"></p>
  </dialog>`;
}

function wireViewer(capsules) {
  const viewer = guestMain.querySelector('.share-viewer');
  const stage = viewer.querySelector('.share-viewer-stage');
  const previous = viewer.querySelector('[data-prev]');
  const next = viewer.querySelector('[data-next]');
  const download = viewer.querySelector('[data-download]');
  const downloadStatus = viewer.querySelector('.share-download-status');
  const previews = new Map();
  let album = [];
  let index = 0;
  let controller;
  let hls;
  let touchStart;
  let playingVideo;

  function previewImage(position) {
    const path = assetPosterPath(album[position]);
    let image = previews.get(path);
    if (!image || (image.complete && !image.naturalWidth)) {
      image = new Image();
      image.decoding = 'async';
      image.src = path;
    }
    // Keep recently viewed media and the immediate neighbors in this dialog.
    previews.delete(path);
    previews.set(path, image);
    if (previews.size > 5) previews.delete(previews.keys().next().value);
    return image;
  }

  function stopPlayback() {
    const video = playingVideo;
    playingVideo = null;
    hls?.destroy();
    hls = null;
    if (video) {
      video.pause();
      video.removeAttribute('src');
      video.load();
    }
  }

  function paint() {
    controller?.abort();
    stopPlayback();
    controller = new AbortController();
    const {signal} = controller;
    const asset = album[index];
    const label = assetLabel(asset, index);
    viewer.querySelector('h2').textContent = label;
    viewer.querySelector('.share-counter').textContent = (index + 1) + ' / ' + album.length;
    previous.disabled = index === 0;
    next.disabled = index === album.length - 1;
    download.disabled = false;
    download.querySelector('span').textContent = isVideo(asset) ? '下载原视频' : '下载原图';
    downloadStatus.textContent = '';
    const status = document.createElement('p');
    status.setAttribute('role', 'status');
    const image = previewImage(index);
    image.alt = isVideo(asset) ? '' : label;
    stage.replaceChildren(image, status);
    image.addEventListener('error', () => {
      image.remove();
      if (!isVideo(asset)) status.textContent = '照片暂时无法预览';
    }, {once: true, signal});
    for (const neighbor of [index - 1, index + 1]) {
      if (album[neighbor]) previewImage(neighbor);
    }
    if (isVideo(asset)) {
      const play = document.createElement('button');
      play.className = 'button';
      play.textContent = '播放视频';
      stage.append(play);
      play.onclick = async () => {
        play.disabled = true;
        try {
          const prepared = await prepareVideo(asset, status, signal);
          signal.throwIfAborted();
          const source = new URL(prepared.mediaUrl, location.origin);
          if (source.origin !== location.origin) throw Error('视频暂时无法打开');
          const video = document.createElement('video');
          video.controls = true;
          video.playsInline = true;
          const fail = () => {
            if (signal.aborted || playingVideo !== video) return;
            video.remove();
            stopPlayback();
            play.hidden = play.disabled = false;
            status.textContent = '视频暂时无法播放，请重试';
          };
          playingVideo = video;
          video.addEventListener('error', fail, {once: true, signal});
          if (video.canPlayType('application/vnd.apple.mpegurl')) {
            video.src = source.href;
          } else if (window.Hls?.isSupported()) {
            hls = new Hls({startLevel: 0});
            hls.on(Hls.Events.ERROR, (_, error) => { if (error.fatal) fail(); });
            hls.loadSource(source.href);
            hls.attachMedia(video);
          } else {
            throw Error('当前浏览器不支持此视频格式，可尝试下载');
          }
          if (playingVideo !== video) return;
          status.textContent = '';
          play.hidden = true;
          stage.append(video);
          void video.play().catch(() => {});
        } catch (error) {
          if (!signal.aborted) {
            stopPlayback();
            play.disabled = false;
            status.textContent = error.message;
          }
        }
      };
    }

    download.onclick = async () => {
      download.disabled = true;
      try {
        const path = assetPath(asset) + '/download';
        downloadStatus.textContent = '正在准备下载…';
        const response = await fetch(path, {method: 'HEAD', signal, cache: 'no-store'});
        signal.throwIfAborted();
        if (!response.ok) throw Error('暂时无法下载，请稍后重试');
        const link = document.createElement('a');
        link.href = path;
        link.download = asset.name || '';
        document.body.append(link);
        link.click();
        link.remove();
        downloadStatus.textContent = '';
      } catch (error) {
        if (!signal.aborted) downloadStatus.textContent = error.message;
      } finally {
        if (!signal.aborted) download.disabled = false;
      }
    };
  }

  function move(delta) {
    const target = index + delta;
    if (target < 0 || target >= album.length) return;
    index = target;
    paint();
  }

  guestMain.addEventListener('click', event => {
    const trigger = event.target.closest('[data-capsule][data-media]');
    if (!trigger) return;
    album = capsules[Number(trigger.dataset.capsule)].media;
    index = Number(trigger.dataset.media);
    if (!album?.[index]) return;
    paint();
    viewer.showModal();
    viewer.querySelector('[data-close]').focus();
  });
  viewer.querySelector('[data-close]').onclick = () => viewer.close();
  viewer.addEventListener('close', () => {
    controller?.abort();
    stopPlayback();
    touchStart = null;
    previews.clear();
    stage.replaceChildren();
  });
  previous.onclick = () => move(-1);
  next.onclick = () => move(1);
  viewer.addEventListener('keydown', event => {
    if (event.target.tagName === 'VIDEO') return;
    if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
      event.preventDefault();
      move(event.key === 'ArrowLeft' ? -1 : 1);
    }
  });
  stage.addEventListener('touchstart', event => {
    const touch = event.touches[0];
    touchStart = event.touches.length === 1 && event.target.tagName !== 'VIDEO'
      ? [touch.clientX, touch.clientY] : null;
  }, {passive: true});
  stage.addEventListener('touchend', event => {
    if (!touchStart) return;
    const touch = event.changedTouches[0];
    const dx = touch.clientX - touchStart[0];
    const dy = touch.clientY - touchStart[1];
    touchStart = null;
    if (Math.abs(dx) > 55 && Math.abs(dx) > Math.abs(dy) * 1.5) move(dx < 0 ? 1 : -1);
  }, {passive: true});
}

function wireLikes(capsules) {
  let pending = false;
  guestMain.addEventListener('click', async event => {
    const button = event.target.closest('[data-like]');
    if (!button || guestPreview || pending) return;
    const pressed = button.getAttribute('aria-pressed') === 'true';
    const count = button.querySelector('[data-likes]');
    const item = capsules[Number(button.dataset.like)];
    const status = button.parentElement.querySelector('[data-like-error]');
    pending = button.disabled = true;
    status.hidden = true;
    try {
      const route = sharePath + '/capsules/' + encodeURIComponent(item.id) + '/like';
      const response = await fetch(route, {
        method: pressed ? 'DELETE' : 'PUT',
        headers: shareHeaders(),
      });
      if (!response.ok) throw Error(response.status === 404 || response.status === 410 ? '胶囊已不可查看' : '点赞暂时未更新，请重试');
      const result = await response.json();
      button.setAttribute('aria-pressed', String(result.likedByMe === true));
      count.textContent = result.likes;
    } catch (error) {
      status.textContent = error.message;
      status.hidden = false;
    } finally {
      pending = button.disabled = false;
    }
  });
}

function fetchSharePage(cursor) {
  const query = new URLSearchParams({data: '1', limit: '12'});
  if (guestPreview) query.set('preview', '1');
  if (cursor) query.set('cursor', cursor);
  return fetch(sharePath + '?' + query, {
    headers: {Accept: 'application/json'}, cache: 'no-store',
  });
}

function streamCapsules(data, capsules, name) {
  const feed = guestMain.querySelector('.share-feed');
  const loader = guestMain.querySelector('.share-page-loader');
  const status = loader.querySelector('[data-page-status]');
  const more = loader.querySelector('[data-load-more]');
  const known = new Set();
  let cursor = data.nextCursor;
  let running = false;
  let failed = false;
  let observer;

  function append(items) {
    const html = [];
    for (const item of items || []) {
      if (known.has(item.id)) continue;
      known.add(item.id);
      const showTimeline = data.summary?.timelineCount > 1 || item.timelineName !== name;
      html.push(renderCapsule(item, capsules.length, showTimeline));
      capsules.push(item);
    }
    feed.insertAdjacentHTML('beforeend', html.join(''));
  }

  function loadWhenNear() {
    if (!observer || failed || !cursor || document.visibilityState === 'hidden') return;
    if (loader.getBoundingClientRect().top < window.innerHeight + 320) void loadMore();
  }

  async function loadMore() {
    if (!cursor || running) return;
    running = more.disabled = true;
    failed = false;
    status.textContent = '正在加载更多胶囊…';
    try {
      const response = await fetchSharePage(cursor);
      const page = await response.json().catch(() => ({}));
      if (response.status === 404 || response.status === 410) {
        cursor = null;
        observer?.disconnect();
        showGuestStatus(...(shareGuestErrors[page.status] || shareGuestErrors.unavailable));
        return;
      }
      if (!response.ok || !Array.isArray(page.capsules)) throw Error();
      append(page.capsules);
      cursor = page.nextCursor === cursor ? null : page.nextCursor;
      status.textContent = '';
      loader.hidden = !cursor;
      if (!cursor) observer?.disconnect();
    } catch {
      failed = true;
      status.textContent = '加载失败，点击重试。';
    } finally {
      running = more.disabled = false;
      more.textContent = failed ? '重试' : '加载更多';
      if (!failed) requestAnimationFrame(loadWhenNear);
    }
  }

  append(data.capsules);
  if (!cursor) return;
  more.onclick = () => void loadMore();
  loader.hidden = false;
  if ('IntersectionObserver' in window) {
    observer = new IntersectionObserver(entries => {
      if (entries.some(entry => entry.isIntersecting)) loadWhenNear();
    }, {rootMargin: '320px 0px'});
    observer.observe(loader);
  }
}

async function loadGuestShare() {
  document.querySelector('#share-preview').hidden = !guestPreview;
  try {
    const response = await fetchSharePage();
    const data = await response.json().catch(() => ({}));
    if (!response.ok) {
      const status = shareGuestErrors[data.status] || (response.status === 404 || response.status === 410 ? shareGuestErrors.unavailable : null);
      if (!status) throw Error('暂时无法打开分享');
      showGuestStatus(...status);
      return;
    }
    if (!data.capsules?.length) {
      showGuestStatus(...shareGuestErrors.unavailable);
      return;
    }
    const name = data.name || data.timeline || '分享合集';
    document.title = name + ' · 清来 Clara';
    renderShare(data, data.capsules, name);
    const capsules = [];
    streamCapsules(data, capsules, name);
    wireViewer(capsules);
    wireLikes(capsules);
    if (!guestPreview && data.statsEnabled !== false) recordGuestVisit();
  } catch {
    showGuestStatus('暂时无法打开分享', '请检查网络连接后重试。');
  } finally {
    guestMain.removeAttribute('aria-busy');
  }
}

void loadGuestShare();
