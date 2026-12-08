const state = {user: null, timelines: [], capsules: new Map(), notifications: [], currentId: ''};
const api = '/api/v1';
const page = document.querySelector('#app-page');
const esc = value => String(value ?? '').replace(/[&<>"']/g, char => ({
  '&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;', "'":'&#39;',
}[char]));
const arg = value => esc(JSON.stringify(value));
const endpoint = (root, id) => root + '/' + encodeURIComponent(id);
const json = (method, value) => ({method, body: JSON.stringify(value)});
const iconButton = (icon, label, click, id = '') => `<button type="button"${id ? ` id="${id}"` : ''} class="icon-button" title="${label}" aria-label="${label}" onclick="${click}">${claraIcon(icon)}</button>`;

function csrfToken() {
  return document.cookie.split('; ').find(value => value.startsWith('clara_csrf='))?.slice('clara_csrf='.length) || '';
}

async function req(path, options = {}) {
  const {onlineOnly, ...request} = options;
  const requestUser = state.user;
  const method = (request.method || 'GET').toUpperCase();
  if (claraOffline.disconnected && !onlineOnly) {
    if (method === 'GET') return claraOffline.readOffline(path);
    throw Object.assign(Error('此操作需要连接实例'), {network:true});
  }
  const headers = new Headers(options.headers);
  if (!headers.has('Content-Type') && !(options.body instanceof FormData)) {
    headers.set('Content-Type', 'application/json');
  }
  if (['POST', 'PATCH', 'PUT', 'DELETE'].includes(method) && csrfToken()) {
    headers.set('X-Clara-CSRF', csrfToken());
  }
  let response;
  try {
    response = await fetch(api + path, {...request, headers});
  } catch (error) {
    if (error.name === 'AbortError') throw error;
    if (!onlineOnly && method === 'GET' && claraOffline.availableOffline) {
      claraOffline.setDisconnected(true);
      return claraOffline.readOffline(path);
    }
    throw Object.assign(Error('无法连接实例，请检查网络后重试'), {network:true});
  }
  const result = await response.json().catch(() => ({}));
  if (!response.ok) {
    if (response.status === 401 && requestUser && state.user === requestUser) {
      closeSession();
      void renderLogin();
      showToast('会话已过期，请重新登录');
    }
    throw Object.assign(Error(result?.error || '请求失败'), {
      status: response.status, code: result?.code, data: result, retryAfter: response.headers.get('Retry-After'),
    });
  }
  return result;
}

function showToast(message) {
  const toast = document.createElement('div');
  toast.className = 'clara-toast';
  toast.setAttribute('role', 'status');
  toast.textContent = message;
  const dialogs = document.querySelectorAll('dialog[open]');
  (dialogs[dialogs.length - 1] || document.querySelector('#app-status')).append(toast);
  setTimeout(() => toast.remove(), 3800);
}

function showDialog(content, label, extraClass = '') {
  const dialog = document.createElement('dialog');
  dialog.className = 'clara-sheet ' + extraClass;
  dialog.setAttribute('aria-label', label);
  dialog.innerHTML = content;
  dialog.addEventListener('close', () => {
    for (const video of dialog.querySelectorAll('video')) video.pause();
    dialog.remove();
  }, {once: true});
  document.body.append(dialog);
  dialog.showModal();
  return dialog;
}

async function askConfirm(title, description, actionLabel = '确认', destructive = false) {
  const dialog = showDialog(`<form method="dialog"><h2>${esc(title)}</h2><p>${esc(description)}</p>
    <div class="actions"><button class="button secondary" value="cancel" autofocus>取消</button><button class="button ${destructive ? 'danger' : ''}" value="confirm">${esc(actionLabel)}</button></div></form>`, title);
  await new Promise(resolve => dialog.addEventListener('close', resolve, {once: true}));
  return dialog.returnValue === 'confirm';
}

function setAuthPage(html) {
  document.querySelector('#auth-page').innerHTML = html;
}

function closeSession({dropOfflineMarker = true} = {}) {
  claraOffline.reset(dropOfflineMarker);
  state.user = null;
  state.timelines = [];
  state.capsules.clear();
  capsuleFeeds.clear();
  feedScroll.clear();
  state.notifications = [];
  notificationFilter = 'all';
  state.currentId = '';
  searchQuery = '';
  shareStatusFilter = 'active';
  capsuleDrafts.clear();
  document.querySelectorAll('dialog[open]').forEach(dialog => dialog.close());
  document.querySelector('#workspace').hidden = true;
  document.querySelector('#auth-page').hidden = false;
  document.querySelector('#top-actions').innerHTML = '';
  page.innerHTML = '';
  searchView = null;
  ++renderGeneration;
}

async function openSession({offline = false} = {}) {
  const user = state.user;
  if (!offline) {
    const instance = await req('/instance', {onlineOnly:true, cache:'no-store'}).catch(() => null);
    if (state.user !== user) return;
    if (instance) await claraOffline.activate(user, instance);
    rememberClaraProfile(user);
  }
  document.querySelector('#auth-page').hidden = true;
  setAuthPage('');
  document.querySelector('#workspace').hidden = false;
  try {
    await load();
    if (!offline) void claraOffline.synchronize();
  } catch (error) {
    if (state.user) {
      refreshChrome();
      page.innerHTML = `<p class="notice" role="alert">${esc(error.message)}</p><button class="button" onclick="openSession()">重试</button>`;
    }
  }
}

let loadGeneration = 0;
async function load() {
  if (!state.user) return;
  const generation = ++loadGeneration;
  const userId = state.user.id;
  const timelines = await req('/timelines');
  if (generation !== loadGeneration || state.user?.id !== userId) return;
  if (!claraOffline.disconnected) {
    await claraOffline.reconcile(timelines).catch(() => {});
    if (generation !== loadGeneration || state.user?.id !== userId) return;
  }
  state.timelines = timelines;
  state.capsules.clear();
  capsuleFeeds.clear();
  searchView = null;
  const active = timelines.filter(timeline => !timeline.archived);
  const preferred = state.currentId || localStorage.getItem(timelineKey());
  state.currentId = active.find(timeline => timeline.id === preferred)?.id || active[0]?.id || '';
  if (state.currentId) localStorage.setItem(timelineKey(), state.currentId);
  if (!claraOffline.disconnected) void refreshNotifications();
  await renderRoute();
}

function timelineKey() { return 'clara-timeline:' + state.user.id; }
function currentTimeline() { return state.timelines.find(timeline => timeline.id === state.currentId && !timeline.archived); }
function canRecord(timeline) { return timeline && ['owner', 'editor'].includes(timeline.role) && !timeline.archived; }

function route() {
  const [tab, encodedId, encodedComment] = location.hash.slice(1).split('/');
  let id = '', commentId = '';
  try { id = decodeURIComponent(encodedId || ''); commentId = decodeURIComponent(encodedComment || ''); } catch {}
  const known = ['timeline', 'search', 'messages', 'my', 'shares', 'capsule', 'trash', 'milestones', 'comments', 'profile', 'profile-password', 'about', 'accounts'];
  return {tab: known.includes(tab) ? tab : 'timeline', id, commentId};
}

function navigate(path, replace = false) {
  const target = '#' + path;
  if (location.hash === target) return renderRoute();
  if (replace) {
    history.replaceState(history.state, '', target);
    return renderRoute();
  }
  location.hash = target;
}

function selectTimeline(id) {
  if (!state.timelines.some(timeline => timeline.id === id && !timeline.archived)) return;
  state.currentId = id;
  feedScroll.delete('timeline:' + id);
  localStorage.setItem(timelineKey(), id);
  searchQuery = '';
  return navigate('timeline');
}

function pageBack(fallback) {
  if (history.state?.claraFrom && history.state.claraFrom !== location.hash) history.back();
  else navigate(fallback, true);
}

function openSubpage(path) {
  const source = route().tab;
  if (['timeline', 'milestones'].includes(source)) feedScroll.set(source + ':' + state.currentId, window.scrollY);
  if (source === 'search' && searchView) searchView.scroll = window.scrollY;
  if (location.hash === '#' + path) return renderRoute();
  history.pushState({claraFrom: location.hash || '#timeline'}, '', '#' + path);
  window.scrollTo(0, 0);
  return renderRoute();
}

const navState = Vue.reactive({active: 'timeline', unread: 0});
Vue.createApp({
  setup() {
    const links = [['timeline','时间线','home'], ['search','搜索','search'], ['record','记录','plus'], ['messages','消息','bell'], ['my','我的','user']];
    return () => links.map(([key, label, icon]) => {
      const content = [Vue.h('span', {innerHTML: claraIcon(icon)}), Vue.h('span', label)];
      if (key === 'messages' && navState.unread) {
        content.push(Vue.h('span', {class: 'nav-badge', 'aria-label': navState.unread + ' 条未读'}, navState.unread > 99 ? '99+' : String(navState.unread)));
      }
      if (key === 'record') return Vue.h('button', {class: 'nav-item record', type: 'button', onClick: () => startRecord()}, content);
      return Vue.h('a', {href: '#' + key, class: 'nav-item', 'aria-current': key === navState.active ? 'page' : undefined}, content);
    });
  },
}).mount('#app-nav');

function refreshChrome(tab = route().tab) {
  navState.active = ({shares:'my', profile:'my', 'profile-password':'my', about:'my', accounts:'my', trash:'timeline', milestones:'timeline', capsule:'timeline', comments:'timeline'})[tab] || tab;
  navState.unread = state.notifications.filter(item => !item.read).length;
  document.querySelector('#top-actions').innerHTML = ['timeline', 'milestones'].includes(tab) ?
    iconButton('more', '时间线管理', 'openTimelineManagement()', 'top-timeline-management') : '';
}

let renderGeneration = 0;
async function renderRoute() {
  if (!state.user) return;
  const generation = ++renderGeneration;
  feedObserver?.disconnect();
  const {tab, id, commentId} = route();
  refreshChrome(tab);
  if (tab !== 'search') clearTimeout(searchTimer);
  try {
    if (tab === 'timeline' || tab === 'milestones') renderTimeline(tab);
    if (tab === 'my') renderClaraProfile();
    if (['profile','profile-password','about','accounts'].includes(tab)) await renderClaraProfileRoute(tab);
    if (tab === 'search') renderSearch();
    if (tab === 'messages') {
      renderMessages();
      await refreshNotifications();
    }
    if (tab === 'shares') await renderShares(id, generation);
    if (tab === 'trash') await renderTrash(id, generation);
    if (tab === 'capsule') await renderCapsule(id, generation);
    if (tab === 'comments') await renderCapsule(id, generation, true, commentId);
  } catch (error) {
    if (generation === renderGeneration && state.user) {
      page.innerHTML = `${backButton('timeline')}<p class="notice" role="alert">${esc(error.message)}</p>`;
    }
  }
}

function backButton(fallback) {
  return `<button type="button" class="text-button" onclick="pageBack(${arg(fallback)})">${claraIcon('back')} 返回</button>`;
}

let notificationsGeneration = 0;
async function refreshNotifications() {
  if (!state.user || claraOffline.disconnected) return;
  const generation = ++notificationsGeneration;
  const userId = state.user.id;
  try {
    const items = await req('/notifications');
    if (generation !== notificationsGeneration || state.user?.id !== userId) return;
    state.notifications = items;
    navState.unread = items.filter(item => !item.read).length;
    if (route().tab === 'messages') renderMessages();
  } catch (error) {
    if (state.user && route().tab === 'messages') showToast(error.message);
  }
}

function notificationTime(value) {
  const timestamp = typeof value === 'number' ? value : Number(value);
  if (!Number.isFinite(timestamp)) return '';
  const delta = Math.max(0, Date.now() - timestamp);
  const minutes = Math.floor(delta / 60000);
  if (minutes < 1) return '刚刚';
  if (minutes < 60) return `${minutes} 分钟前`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours} 小时前`;
  const days = Math.floor(hours / 24);
  if (days < 30) return `${days} 天前`;
  return new Date(timestamp).toLocaleDateString('zh-CN', {year: 'numeric', month: 'long', day: 'numeric'});
}

function notificationDateTime(value) {
  const timestamp = Number(value);
  if (!Number.isFinite(timestamp)) return '';
  return new Date(timestamp).toISOString();
}

let notificationFilter = 'all';

function renderMessages() {
  const rows = state.notifications;
  const filters = [['all','全部'], ['comments','评论与提及'], ['like','点赞'], ['activity','动态']];
  const commentKinds = ['comment','mention','reply','comment_reply','comment_mention'];
  const matches = item => notificationFilter === 'all' || (notificationFilter === 'comments' ? commentKinds.includes(item.kind) :
    notificationFilter === 'like' ? item.kind === 'like' : !commentKinds.includes(item.kind) && item.kind !== 'like');
  page.innerHTML = `<div class="page-heading"><h1>消息</h1><button class="text-button" ${rows.every(item => item.read) ? 'disabled' : ''} onclick="markAllNotifications()">全部标为已读</button></div>
    <div class="actions notice-filters" aria-label="消息分类">${filters.map(([id,label]) => `<button type="button" class="text-button" aria-pressed="${notificationFilter === id}" onclick="filterNotifications(${arg(id)})">${label}</button>`).join('')}</div>
    <div class="card inbox-list">${rows.filter(matches).map(item => {
      const target = arg(item.id);
      const path = api + endpoint('/notifications', item.id);
      const cover = item.coverMediaId ? `<img class="notification-cover" src="${api + endpoint('/media', item.coverMediaId)}/thumbnail" alt="" loading="lazy" onerror="this.hidden=true">` : '';
      const brief = item.commentBody || (item.commentHasSticker ? '[贴纸]' : item.commentHasImage ? '[图片]' : '');
      const quote = item.parentDeleted ? '原评论已删除' : item.quotedBody;
      return `<article class="notification-row">
        <button type="button" class="notification-main" onclick="openNotification(${target})">
          <span class="comment-avatar">${claraIcon(item.kind === 'like' ? 'heart' : commentKinds.includes(item.kind) ? 'comment' : 'sparkles')}
            ${item.avatarVersion ? `<img src="${path}/avatar?v=${encodeURIComponent(item.avatarVersion)}" alt="" loading="lazy" onerror="this.hidden=true">` : ''}</span>
          <span class="notification-content"><span>${esc(item.body)} ${item.read ? '' : '<i class="unread-dot" aria-label="未读"></i>'}</span>
            <small class="muted"><time datetime="${esc(notificationDateTime(item.createdAt))}">${esc(notificationTime(item.createdAt))}</time>${item.capsuleTitle ? ' · ' + esc(item.capsuleTitle) : ''}</small>
            ${brief ? `<span class="notification-brief">${esc(brief)}</span>` : ''}${quote ? `<small class="notification-quote muted">${esc(quote)}</small>` : ''}
          </span>${cover}
        </button>
        ${item.commentId && item.capsuleAvailable ? `<div class="actions notification-actions">
          <button type="button" class="text-button" onclick="openNotification(${target},true)">回复</button>
          ${item.actorId !== state.user.id ? `<button type="button" class="text-button capsule-like" aria-pressed="${Boolean(item.commentLikedByMe)}" onclick="likeNotification(${target},this)">${claraIcon('heart')} ${item.commentLikedByMe ? '已点赞' : '点赞'}</button>` : ''}
        </div>` : ''}
      </article>`;
    }).join('') || '<p class="empty">没有此类消息</p>'}</div>`;
}

function filterNotifications(value) {
  notificationFilter = value;
  renderMessages();
}

async function likeNotification(id, button) {
  const item = state.notifications.find(note => note.id === id);
  if (!item) return;
  button.disabled = true;
  try {
    const data = await req(endpoint('/notifications', id) + '/comment-like', {method:item.commentLikedByMe ? 'DELETE' : 'PUT'});
    item.commentLikedByMe = data.likedByMe;
    if (route().tab === 'messages') renderMessages();
  } catch (error) { showToast(error.message); }
  finally { button.disabled = false; }
}

async function markAllNotifications() {
  try { await req('/notifications', json('PATCH', {read:true})); await refreshNotifications(); }
  catch (error) { showToast(error.message); }
}

async function openNotification(id, reply = false) {
  const item = state.notifications.find(note => note.id === id);
  if (!item) return;
  try {
    if (!item.read) {
      await req(endpoint('/notifications', id), {method:'PATCH'});
      item.read = true;
      navState.unread = state.notifications.filter(note => !note.read).length;
      if (route().tab === 'messages') renderMessages();
    }
    if (item.entityType === 'capsule' && item.entityId) {
      if (item.capsuleAvailable === false) { showToast('这条胶囊已不可查看'); return; }
      if (item.commentId) {
        await openSubpage('comments/' + encodeURIComponent(item.entityId) + '/' + encodeURIComponent(item.commentId));
        if (reply && route().id === item.entityId) {
          [...page.querySelectorAll('[data-comment-id]')].find(row => row.dataset.commentId === item.commentId)?.querySelector('[data-reply]')?.click();
        }
      } else openSubpage('capsule/' + encodeURIComponent(item.entityId));
    } else if (item.timelineId) selectTimeline(item.timelineId);
  } catch (error) { showToast(error.message); }
}

function elapsed(start, today = new Date()) {
  const date = new Date(start + 'T00:00:00');
  if (!Number.isFinite(date.getTime())) return '';
  const monthDelta = (today.getFullYear() - date.getFullYear()) * 12 + today.getMonth() - date.getMonth();
  const years = today.getFullYear() - date.getFullYear() - (
    today.getMonth() < date.getMonth() || (today.getMonth() === date.getMonth() && today.getDate() < date.getDate()) ? 1 : 0);
  if (years > 0) return years + ' 年';
  if (monthDelta > 0) return monthDelta + ' 个月';
  return Math.max(0, Math.floor((today - date) / 86400000)) + ' 天';
}

function timelineStart(timeline) {
  const start = String(timeline?.startDate || '').slice(0, 10);
  if (/^\d{4}-\d{2}-\d{2}$/.test(start) && Number.isFinite(Date.parse(start + 'T00:00:00'))) return start;
  if (!(Number(timeline?.createdAt) > 0)) return '';
  const date = new Date(Number(timeline.createdAt));
  if (!Number.isFinite(date.getTime())) return '';
  return [date.getFullYear(), String(date.getMonth() + 1).padStart(2, '0'), String(date.getDate()).padStart(2, '0')].join('-');
}

function timelineElapsed(timeline) {
  const start = timelineStart(timeline);
  return start ? elapsed(start) : '未设置计时起点';
}

function selectTimelineFilter(value) {
  const current = route().tab;
  if (current === value) return;
  feedScroll.set(current + ':' + state.currentId, window.scrollY);
  return navigate(value, true);
}

function dateLabel(value) {
  const date = value ? new Date(value + 'T00:00:00') : null;
  return date && !Number.isNaN(date.getTime()) ? date.toLocaleDateString('zh-CN', {year:'numeric', month:'long', day:'numeric'}) : '今天';
}

const capsuleFeeds = new Map();
const feedScroll = new Map();
let feedObserver;

function milestoneCard(capsule) {
  const href = 'capsule/' + encodeURIComponent(capsule.id);
  const thumbnail = capsule.mediaIds?.[0] && mediaThumbnailURL(capsule.mediaIds[0]);
  const media = thumbnail ? `<img src="${esc(thumbnail)}" alt="" loading="lazy" onerror="this.hidden=true">` : claraIcon('star');
  const excerpt = String(capsule.body || '').replace(/\s+/g, ' ').trim().slice(0, 120);
  return `<a class="milestone-card" href="#${href}" onclick="event.preventDefault();openSubpage(${arg(href)})">
    <span class="milestone-thumb">${media}</span><span class="milestone-copy"><strong>${esc(capsule.title)}</strong>
      <time datetime="${esc(capsule.eventDate || '')}">${esc(dateLabel(capsule.eventDate))}</time>${excerpt ? `<span>${esc(excerpt)}</span>` : ''}</span>${claraIcon('chevron')}
  </a>`;
}

function renderTimeline(tab) {
  feedObserver?.disconnect();
  const milestones = tab === 'milestones';
  const timeline = currentTimeline();
  const key = tab + ':' + state.currentId;
  let feed = capsuleFeeds.get(key);
  if (!feed) {
    feed = {items: [], next: 0, total: null, allTotal: null, summaryPending: false, milestones: null, pending: null, error: ''};
    capsuleFeeds.set(key, feed);
  }
  page.innerHTML = `<div class="page-stack">
    <div class="notice" data-sync-recovery hidden><button type="button" class="text-button" onclick="claraOffline.openSettings({recoveryOnly:true})">查看待同步记录</button></div>
    <section class="timeline-header">
      <div class="timeline-selector">
        <select class="timeline-title-select" aria-label="选择时间线" onchange="selectTimeline(this.value)" ${timeline ? '' : 'disabled'}>
          ${timeline ? state.timelines.filter(item => !item.archived).map(item => `<option value="${esc(item.id)}" ${item.id === timeline.id ? 'selected' : ''}>${esc(item.name)}</option>`).join('') : '<option>选择时间线</option>'}
        </select>
      </div>
      <div class="timeline-summary-row">
        <p class="muted">${timeline ? (timelineStart(timeline) ? `${timelineElapsed(timeline)} · ${dateLabel(timelineStart(timeline))} 开始` : '未设置计时起点') : '创建一条时间线，开始记录共同生活。'}</p>
        ${!claraOffline.disconnected && canRecord(timeline) ? `<button class="text-button" onclick="openTimelineShare()">${claraIcon('share')} 分享时间线</button>` : ''}
      </div>
    </section>
    ${timeline ? '<div class="timeline-counts" data-feed-counts aria-label="胶囊筛选"></div>' : ''}
    <div class="page-stack" data-feed-items></div><div class="feed-more" data-feed-more></div>
  </div>`;
  void claraOffline.refreshRecovery();
  const list = page.querySelector('[data-feed-items]');
  const more = page.querySelector('[data-feed-more]');
  const counts = page.querySelector('[data-feed-counts]');
  let displayed = 0;
  const empty = milestones ? '<p class="empty">还没有里程碑</p>' : `<section class="empty timeline-empty">${claraIcon('sparkles')}
    <h2>${timeline ? '从第一条胶囊开始' : '还没有时间线'}</h2>
    ${!timeline ? '<button class="button" onclick="timelineBasicDialog()">新建时间线</button>' : canRecord(timeline) ? '<button class="button" onclick="startRecord()">新建胶囊</button>' : ''}</section>`;

  function paint() {
    if (!list.isConnected) return;
    feedObserver?.disconnect();
    const allTotal = milestones ? feed.allTotal : feed.total;
    if (counts) {
      const values = [[counts.children[0], 'timeline', '全部胶囊', 'sparkles', allTotal],
        [counts.children[1], 'milestones', '里程碑', 'star', feed.milestones]];
      for (const [existing, filter, label, icon, total] of values) {
        const button = existing || document.createElement('button');
        button.type = 'button';
        button.className = 'pill timeline-filter';
        button.setAttribute('aria-pressed', String(tab === filter));
        button.onclick = () => selectTimelineFilter(filter);
        button.innerHTML = (filter === 'milestones' ? claraIcon(icon) + ' ' : '') + label + (total == null ? '' : ' ' + total);
        if (!existing) counts.append(button);
      }
    }
    if (milestones) {
      const groups = new Map();
      for (const id of feed.items) {
        const capsule = state.capsules.get(id);
        if (!capsule) continue;
        const year = String(capsule.eventDate || '').slice(0, 4) || '未注明日期';
        if (!groups.has(year)) groups.set(year, []);
        groups.get(year).push(capsule);
      }
      list.innerHTML = [...groups].map(([year, items]) => `<section class="milestone-year"><h2>${esc(year)}</h2><div class="milestone-list">${items.map(milestoneCard).join('')}</div></section>`).join('');
    } else {
      list.insertAdjacentHTML('beforeend', feed.items.slice(displayed).map(id => {
        const capsule = state.capsules.get(id);
        return capsule ? capsuleCard(capsule) : '';
      }).join(''));
    }
    displayed = feed.items.length;
    if (feed.next === null) {
      more.innerHTML = displayed ? '' : empty;
      return;
    }
    more.innerHTML = feed.pending ? '<p class="muted" role="status">正在加载…</p>' :
      `${feed.error ? `<p class="notice" role="alert">${esc(feed.error)}</p>` : ''}<button class="button secondary" type="button">${feed.error ? '重试' : '加载更多'}</button>`;
    if (feed.pending) return;
    const button = more.querySelector('button');
    button.onclick = advance;
    if (!feed.error && 'IntersectionObserver' in window) {
      feedObserver = new IntersectionObserver(entries => {
        if (list.isConnected && entries.some(entry => entry.isIntersecting)) void advance();
      }, {rootMargin:'260px'});
      feedObserver.observe(button);
    }
  }

  async function advance() {
    if (!timeline || feed.next === null || !list.isConnected) return;
    const offset = feed.next;
    feedObserver?.disconnect();
    if (!feed.pending) {
      feed.error = '';
      const params = new URLSearchParams({timelineId:timeline.id, limit:'24', offset:String(offset), visible:'true'});
      if (milestones) params.set('milestones', 'true');
      feed.pending = req('/capsules?' + params).then(data => {
        if (capsuleFeeds.get(key) !== feed) return;
        const legacy = Array.isArray(data);
        const all = legacy ? data.filter(item => !item.deleted && item.visibility !== 'hidden' && (!milestones || item.milestone)) : data.items;
        const items = legacy ? all.slice(offset, offset + 24) : all;
        const known = new Set(feed.items);
        for (const item of items) {
          if (item.deleted || item.visibility === 'hidden') continue;
          cacheCapsule(item);
          if (!known.has(item.id)) { known.add(item.id); feed.items.push(item.id); }
        }
        feed.total = legacy ? all.length : data.total;
        feed.milestones = legacy ? all.filter(item => item.milestone).length : data.milestoneTotal;
        const next = legacy ? (offset + items.length < all.length ? offset + items.length : null) : data.nextOffset;
        feed.next = next > offset ? next : null;
      }).catch(error => { feed.error = error.message; }).finally(() => { feed.pending = null; });
    }
    const pending = feed.pending;
    paint();
    await pending;
    paint();
  }

  if (!timeline) feed.next = null;
  if (milestones && timeline && feed.allTotal == null && !feed.summaryPending) {
    feed.summaryPending = true;
    const params = new URLSearchParams({timelineId: timeline.id, limit: '1', offset: '0', visible: 'true'});
    req('/capsules?' + params).then(data => {
      if (capsuleFeeds.get(key) !== feed) return;
      feed.allTotal = Array.isArray(data) ? null : data.total;
      paint();
    }).catch(() => {}).finally(() => { feed.summaryPending = false; });
  }
  paint();
  if (feed.pending || (!displayed && feed.next === 0 && !feed.error)) void advance();
  if (feedScroll.has(key)) {
    const position = feedScroll.get(key);
    feedScroll.delete(key);
    requestAnimationFrame(() => { if (list.isConnected) window.scrollTo(0, position); });
  }
}

function showConnection() {
  const dialog = showDialog(`<div class="page-heading"><h2>连接地址</h2><form method="dialog"><button class="icon-button" aria-label="关闭">${claraIcon('close')}</button></form></div>
    <dl><dt>连接地址</dt><dd>${esc(location.origin)}</dd><dt>实例名称</dt><dd data-instance-name>—</dd><dt>版本</dt><dd data-instance-version>—</dd></dl>
    <div class="actions"><button type="button" class="button secondary">检查连接</button><span role="status"></span></div>`, '连接地址');
  const button = dialog.querySelector('.actions button');
  const status = dialog.querySelector('[role=status]');
  async function checkConnection() {
    button.disabled = true;
    status.textContent = '正在检查…';
    try {
      const instance = await req('/instance', {onlineOnly:true, cache:'no-store'});
      if (!dialog.open) return;
      dialog.querySelector('[data-instance-name]').textContent = instance.name || '—';
      dialog.querySelector('[data-instance-version]').textContent = instance.version || '—';
      status.textContent = '实例连接正常。';
    } catch (error) { status.textContent = '连接失败 · ' + error.message; }
    finally { button.disabled = false; }
  }
  button.onclick = checkConnection;
  void checkConnection();
}

async function signOut() {
  if (!await askConfirm('退出登录？', '退出后，重新访问此账号需要再次登录。', '确认退出', true)) return;
  try {
    await req('/auth/logout', {method:'POST'});
    closeSession();
    history.replaceState(null, '', location.pathname + location.search);
    await renderLogin();
  } catch (error) { showToast(error.message); }
}

let searchTimer, searchQuery = '', searchSequence = 0, searchView;
function renderSearch() {
  if (!page.querySelector('#global-search')) {
    page.innerHTML = `<label class="field search-field">${claraIcon('search')}<input id="global-search" type="search" aria-label="搜索标题或内容" placeholder="搜索标题或内容" value="${esc(searchQuery)}"></label>
      <div id="search-results" class="page-stack"></div>`;
    const input = page.querySelector('#global-search');
    input.addEventListener('input', () => {
      searchQuery = input.value;
      searchView = null;
      scheduleSearch(0, 250);
    });
    requestAnimationFrame(() => input.focus());
  }
  if (searchView?.timelineId === state.currentId && searchView.query === searchQuery) {
    page.querySelector('#search-results').innerHTML = searchView.html;
    requestAnimationFrame(() => { if (route().tab === 'search') window.scrollTo(0, searchView?.scroll || 0); });
    return;
  }
  scheduleSearch();
}

function scheduleSearch(offset = 0, delay = 0) {
  clearTimeout(searchTimer);
  const generation = ++searchSequence;
  const results = page.querySelector('#search-results');
  if (!results) return;
  const q = searchQuery.trim();
  if (!q || !currentTimeline()) {
    results.innerHTML = '<p class="empty">输入关键词搜索当前时间线</p>';
    return;
  }
  const params = new URLSearchParams({q, timelineId: state.currentId, limit:'30', offset:String(offset)});
  if (!offset) results.innerHTML = '<p class="empty" role="status">正在搜索…</p>';
  searchTimer = setTimeout(async () => {
    try {
      const data = await req('/search?' + params);
      if (generation !== searchSequence || !results.isConnected) return;
      const cards = (data.items || []).map(item => { cacheCapsule(item); return capsuleCard(item); }).join('');
      const next = data.nextOffset == null ? '' : `<button class="button secondary" onclick="scheduleSearch(${Number(data.nextOffset)})">加载更多搜索结果</button>`;
      if (offset) {
        const more = results.querySelector('#search-more');
        more.insertAdjacentHTML('beforebegin', cards);
        more.innerHTML = next;
      } else {
        results.innerHTML = `${cards ? `<div class="muted">找到 ${Number(data.total)} 条胶囊</div>${cards}` : '<p class="empty">没有找到相关胶囊</p>'}<div id="search-more">${next}</div>`;
      }
      searchView = {timelineId:state.currentId, query:searchQuery, html:results.innerHTML, scroll:window.scrollY};
    } catch (error) {
      if (generation !== searchSequence || !results.isConnected) return;
      if (offset) showToast(error.message);
      else results.innerHTML = `<p class="notice" role="alert">${esc(error.message)}</p><button class="button secondary" onclick="scheduleSearch()">重试</button>`;
    }
  }, delay);
}

window.addEventListener('hashchange', () => {
  document.querySelector('.comment-composer-sheet[open]')?.close();
  window.scrollTo(0, 0);
  void renderRoute();
});
window.addEventListener('focus', () => { if (state.user) void refreshNotifications(); });
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && state.user) void refreshNotifications();
});
setInterval(() => {
  if (document.visibilityState !== 'visible' || !state.user) return;
  if (claraOffline.disconnected) void claraOffline.reconnect();
  else void refreshNotifications();
}, 30000);
document.addEventListener('DOMContentLoaded', async () => {
  setAuthPage('<section class="card" style="max-width:460px"><p role="status">正在检查实例状态…</p></section>');
  try {
    state.user = await req('/auth/me', {onlineOnly:true, cache:'no-store'});
    await openSession();
  } catch (error) {
    if (error.network && await claraOffline.offerUnlock()) return;
    if (error.status === 401) claraOffline.reset(true);
    await renderLogin();
  }
});
window.addEventListener('online', () => void claraOffline.reconnect());
window.addEventListener('offline', () => {
  if (claraOffline.availableOffline) {
    claraOffline.setDisconnected(true);
    void load();
  }
});
window.addEventListener('focus', () => { if (state.user && claraOffline.hasWork) void claraOffline.reconnect(); });
