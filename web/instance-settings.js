const api = '/api/v1';
const $ = id => document.getElementById(id);
const esc = value => String(value ?? '').replace(/[&<>"']/g, char => ({
  '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
}[char]));

let sources = [];
let instance;

const categories = [
  { items: [
    ['connection', '连接地址', '', 'server', checkConnectionDetails],
    ['login-security', '登录安全', '登录记录与 IP 限制', 'shield', () => loginSecurity.open(instance)],
    ['webdav', 'WebDAV', '配置多个服务器地址与账号', 'storage', loadDAV],
    ['album', 'AI 相册', '飞牛 NAS · 配置后开启', 'sparkles', loadAlbum],
    ['copy', 'AI 文案', 'OpenAI 兼容接口或 Anthropic', 'edit', loadAI],
  ] },
  { title: '通知与分享', items: [
    ['feishu', '飞书通知', '', 'bell', loadFeishu],
    ['public-origin', '分享链接域名', '', 'link', loadOrigin],
    ['statistics', '分享访客统计', '', 'clock', loadAnalytics],
  ] },
  { title: '运维', items: [
    ['system', '存储与 GPU', '', 'storage', loadSystem],
    ['stickers', '表情包', '', 'sparkles', loadStickers],
  ] },
];

const settings = new Map(categories.flatMap(group => group.items).map(item => [item[0], item]));
settings.set('webdav-hls', ['webdav-hls', 'HLS 转码记录']);
const loaded = new Set();
const pending = new Set();
let selected = null;
let selectedHash = '';
let toastTimeout;

function csrfToken() {
  return document.cookie.split('; ').find(value => value.startsWith('clara_csrf='))?.slice('clara_csrf='.length) || '';
}

async function req(path, { method = 'GET', body, ...options } = {}) {
  const headers = {};
  if (body != null && !(body instanceof FormData)) headers['Content-Type'] = 'application/json';
  if (['POST', 'PUT', 'PATCH', 'DELETE'].includes(method)) {
    const csrf = csrfToken();
    if (csrf) headers['X-Clara-CSRF'] = csrf;
  }
  const res = await fetch(api + path, { ...options, method, body, headers });
  const data = await res.json().catch(() => ({}));
  if (res.status === 401) location.replace('/');
  if (!res.ok) {
    throw Object.assign(new Error(data.error || `请求失败 (${res.status})`), { status: res.status, code: data.code });
  }
  return data;
}

function toast(text, error = false) {
  const el = $('toast');
  el.textContent = text;
  el.dataset.error = error ? 'true' : 'false';
  el.hidden = false;
  clearTimeout(toastTimeout);
  toastTimeout = setTimeout(() => { el.hidden = true; }, 3800);
}

function checkConnectionDetails() {
  $('connection-url').textContent = location.origin + api;
  $('connection-name').textContent = instance.name || 'Clara';
  $('connection-version').textContent = instance.version || '未知';
}

async function checkConnection() {
  const status = $('connection-state');
  status.hidden = false;
  status.textContent = '正在检查连接…';
  try {
    instance = await req('/instance', { cache: 'no-store' });
    checkConnectionDetails();
    status.textContent = '实例连接正常。';
  } catch (error) {
    status.textContent = `实例连接失败：${error.message}`;
  }
}

function renderOverview() {
  $('settings-overview').innerHTML = categories.map(({ title, items }) => `
    <section class="settings-group" aria-label="${title || '实例配置'}">
      ${title ? `<h2>${title}</h2>` : ''}
      <ul class="card settings-list">
        ${items.map(([key, name, description, icon]) => `
          <li><a class="settings-item" href="#${key}">
            <span class="settings-icon" aria-hidden="true">${claraIcon(icon)}</span>
            <span class="settings-label">${name}
              ${description || key === 'connection' ? `<small class="muted">${esc(description || location.origin)}</small>` : ''}
            </span>
            <span class="settings-chevron" aria-hidden="true">${claraIcon('chevron')}</span>
          </a></li>`).join('')}
      </ul>
    </section>`).join('');
}

async function renderSettingsRoute(focus = false) {
  const hash = location.hash.slice(1);
  const recordsMatch = /^webdav-hls\/([^/]+)$/.exec(hash);
  const key = recordsMatch ? 'webdav-hls' : hash === 'webdav-hls' ? '' : hash;
  const item = settings.get(key);
  const previous = selected;
  if (focus && selectedHash === hash) return;
  const changed = selectedHash !== hash;
  selectedHash = hash;
  selected = item ? key : null;
  if (changed) clearTimeout(davRecordTimer);
  if (previous === 'login-security' && selected !== previous) loginSecurity.close();

  $('message').hidden = true;
  $('settings-overview').hidden = Boolean(item);
  $('settings-panels').hidden = !item;
  for (const section of document.querySelectorAll('[data-page]')) {
    section.hidden = section.dataset.page !== selected;
  }
  const back = $('settings-back');
  back.href = recordsMatch ? '#webdav' : item ? '#' : '/#my';
  back.setAttribute('aria-label', recordsMatch ? '返回 WebDAV 来源' : item ? '返回实例设置' : '返回我的');
  const title = $('page-title');
  title.textContent = item ? item[1] : '实例设置';
  document.title = `Clara · ${title.textContent}`;

  if (focus) {
    window.scrollTo(0, 0);
    if (item || !previous) title.focus({ preventScroll: true });
    else [...$('settings-overview').querySelectorAll('a')].find(link => link.hash === '#' + previous)?.focus();
  }

  if (recordsMatch) {
    try {
      if (changed) {
        davRecordSource = decodeURIComponent(recordsMatch[1]);
        davRecordItems = [];
        davRecordLimits.clear();
        $('dav-record-search').value = '';
        $('dav-record-source').textContent = '';
        $('dav-record-list').replaceChildren();
        $('dav-batch-panel').replaceChildren();
        $('dav-batch-panel').hidden = true;
        davRecordSourceInfo = undefined;
        davBatchRequest = null;
      }
      await loadDAVRecords();
    } catch (error) {
      if (selectedHash === hash) $('dav-record-status').textContent = error.message;
    }
    return;
  }
  if (!item || !item[4] || (key !== 'login-security' && loaded.has(key)) || pending.has(key)) return;
  pending.add(key);
  const section = document.querySelector(`[data-page="${key}"]`);
  section.setAttribute('aria-busy', 'true');
  section.inert = true;
  try {
    await item[4]();
    loaded.add(key);
    section.inert = false;
  } catch (error) {
    if (selected === key) showSettingsError(error.message, () => renderSettingsRoute());
  } finally {
    pending.delete(key);
    section.removeAttribute('aria-busy');
  }
}

function showSettingsError(message, retry) {
  const banner = $('message');
  banner.hidden = false;
  banner.textContent = message;
  if (!retry) return;
  const button = document.createElement('button');
  button.type = 'button';
  button.className = 'button secondary';
  button.textContent = '重试';
  button.addEventListener('click', retry);
  banner.append(' ', button);
}

async function openAdmin() {
  $('settings-back').innerHTML = claraIcon('back');
  try {
    instance = await req('/instance', { cache: 'no-store' });
    if (instance.initialized === false) {
      location.replace('/');
      return;
    }
    const account = await req('/auth/me', { cache: 'no-store' });
    if (account.role !== 'administrator') {
      showSettingsError('请使用实例管理员账号访问实例设置。');
      return;
    }
  } catch (error) {
    if (error.status !== 401) showSettingsError(error.message, openAdmin);
    return;
  }

  renderOverview();
  $('settings-overview').addEventListener('click', event => {
    const link = event.target.closest('a[href^="#"]');
    if (!link || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    history.pushState({ fromSettingsOverview: true }, '', link.hash);
    renderSettingsRoute(true);
  });
  $('settings-back').addEventListener('click', event => {
    if (!selected || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    if (selected === 'webdav-hls') {
      if (history.state?.fromWebDAV) history.back();
      else {
        history.replaceState(null, '', '#webdav');
        renderSettingsRoute(true);
      }
    } else if (history.state?.fromSettingsOverview) history.back();
    else {
      history.replaceState(null, '', location.pathname + location.search);
      renderSettingsRoute(true);
    }
  });
  window.addEventListener('popstate', () => renderSettingsRoute(true));
  window.addEventListener('hashchange', () => renderSettingsRoute(true));
  await renderSettingsRoute();
}

function nextDAVScan(source) {
  if (!source.enabled) return '来源已停用';
  if (!Number.isFinite(source.nextScanAt)) return '暂无排程信息';
  return source.nextScanAt <= Date.now() ? '等待扫描' : new Date(source.nextScanAt).toLocaleString('zh-CN');
}

async function loadDAV() {
  const data = await req('/admin/integrations');
  sources = data.webdav || [];
  $('webdav-list').innerHTML = sources.length ? sources.map(source => `
    <article class="item">
      <div class="item-title">${esc(source.name)} ${source.enabled ? '<span class="ok">已启用</span>' : '<span class="muted">已停用</span>'}</div>
      <div class="muted">${esc(source.baseUrl)}${esc(source.rootPath)} · 账号 ${esc(source.username)} · 密码 ${source.passwordSet ? '已加密保存' : '未设置'}</div>
      <div class="muted">缩略图和 HLS ${source.previewEnabled ? `每 ${esc(source.scanHours ?? 6)} 小时扫描` : '已关闭'}</div>
      ${source.previewEnabled ? `<div class="muted">下一次扫描时间 · ${esc(nextDAVScan(source))}</div>` : ''}
      <div class="actions">
        <a class="button secondary" data-dav-record-link href="#webdav-hls/${encodeURIComponent(source.id)}">HLS 转码记录</a>
        <button class="button secondary" data-command="toggle-webdav" data-id="${esc(source.id)}">${source.enabled ? '停用' : '启用'}</button>
        <button class="button danger" data-command="remove-webdav" data-id="${esc(source.id)}">删除</button>
      </div>
    </article>`).join('') : '<div class="status">尚未配置 WebDAV 来源。</div>';
  loaded.delete('album');
}

let davRecordSource = '';
let davRecordSourceInfo;
let davRecordItems = [];
let davRecordRequest;
let davRecordTimer;
const davRecordLimits = new Map();
const davRecordLabels = {queued:'等待转码', processing:'转码中', failed:'转码失败', ready:'已生成 HLS'};
const davRecordPhases = {checking:'检查原片', downloading:'读取原片', transcoding:'生成分片'};

function davRecordGroup(record) {
  return ['queued', 'processing'].includes(record.status) ? 'active' :
    record.status === 'failed' ? 'failed' : record.status === 'ready' ? 'ready' : 'other';
}

function renderDAVRecordItem(record) {
  const progress = typeof record.progress === 'number' ? Math.max(0, Math.min(1, record.progress)) : null;
  const active = davRecordGroup(record) === 'active';
  const name = String(record.path || '').split('/').pop();
  const time = Number(record.updatedAt);
  return `<li class="dav-record-item">
    <div class="item-title">${esc(name || '视频')}</div>
    <div class="muted">${esc(record.path)}</div>
    <div>${esc(davRecordPhases[record.phase] || davRecordLabels[record.status] || '原片')}
    ${Number(record.segmentCount) > 0 ? ` · ${Number(record.segmentCount)} 个分片` : ''}
    ${active && progress != null ? ` · ${Math.floor(progress * 100)}%` : ''}</div>
    ${active ? `<progress aria-label="转换进度"${progress == null ? '' : ` value="${progress}"`}></progress>` : ''}
    ${record.error ? `<small class="danger-text">${esc(record.error)}</small>` : ''}
    ${time > 0 ? `<small class="muted">${esc(new Date(time).toLocaleString('zh-CN'))}</small>` : ''}
  </li>`;
}

function renderDAVRecords() {
  const list = $('dav-record-list');
  const open = new Map([...list.querySelectorAll('[data-dav-record-group]')].map(details => [details.dataset.davRecordGroup, details.open]));
  const active = document.activeElement;
  const focusGroup = list.contains(active) && active.closest('[data-dav-record-group]')?.dataset.davRecordGroup;
  const focusMore = active?.hasAttribute('data-dav-record-more');
  const query = $('dav-record-search').value.trim().toLocaleLowerCase();
  const groups = [
    ['active', '正在处理'],
    ['failed', '失败'],
    ['ready', '已完成'],
    ['other', '其他'],
  ].map(([key,label]) => ({
    key, label,
    items: davRecordItems.filter(record => davRecordGroup(record) === key && String(record.path).toLocaleLowerCase().includes(query)),
  })).filter(group => group.items.length);
  list.innerHTML = groups.map(({key,label,items}) => {
    const limit = davRecordLimits.get(key) || 20;
    return `<details class="dav-record-group" data-dav-record-group="${key}" ${(open.get(key) ?? (key === 'active' || Boolean(query))) ? 'open' : ''}>
      <summary>${label} <span class="muted">${items.length} 项</span></summary>
      <ul>${items.slice(0, limit).map(renderDAVRecordItem).join('')}</ul>
      ${items.length > limit ? `<button type="button" class="button secondary" data-dav-record-more="${key}">显示更多</button>` : ''}
    </details>`;
  }).join('') || `<div class="empty">${query ? '没有匹配的转码记录。' : '暂无转码记录。'}</div>`;
  if (focusGroup) {
    const details = list.querySelector(`[data-dav-record-group="${focusGroup}"]`);
    const target = details && (focusMore && details.querySelector('[data-dav-record-more]') || details.querySelector('summary'));
    (target || $('dav-record-search')).focus({preventScroll:true});
  }
}

async function loadDAVRecords({silent = false} = {}) {
  clearTimeout(davRecordTimer);
  const id = davRecordSource;
  const hash = selectedHash;
  const request = Symbol();
  davRecordRequest = request;
  const status = $('dav-record-status');
  if (!silent) status.textContent = '正在读取转码记录…';
  let source = sources.find(item => item.id === id);
  const isCurrent = () => selectedHash === hash && davRecordRequest === request;
  try {
    if (!source) {
      const data = await req('/admin/integrations');
      if (!isCurrent()) return;
      source = data.webdav?.find(item => item.id === id);
    }
    if (!source) throw Error('WebDAV 来源不存在。');
    davRecordSourceInfo = source;
    $('dav-record-source').textContent = source.name;
    if (!silent) void loadDAVBatch(source);
    const {items} = await req('/admin/integrations/webdav-hls/' + encodeURIComponent(id), {cache:'no-store'});
    if (!isCurrent()) return;
    davRecordItems = items || [];
    const count = `共 ${davRecordItems.length} 条记录`;
    if (status.textContent !== count) status.textContent = count;
    renderDAVRecords();
    if (davRecordItems.some(item => davRecordGroup(item) === 'active')) {
      davRecordTimer = setTimeout(() => {
        if (isCurrent()) void loadDAVRecords({silent:true});
      }, 3800);
    }
  } catch (error) {
    if (isCurrent()) status.textContent = error.message;
  }
}

$('webdav-list').addEventListener('click', event => {
  const link = event.target.closest('[data-dav-record-link]');
  if (!link || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
  event.preventDefault();
  history.pushState({fromWebDAV:true}, '', link.hash);
  void renderSettingsRoute(true);
});

$('dav-record-search').addEventListener('input', () => {
  davRecordLimits.clear();
  $('dav-record-list').replaceChildren();
  renderDAVRecords();
});
$('dav-record-list').addEventListener('click', event => {
  const button = event.target.closest('[data-dav-record-more]');
  if (!button) return;
  const key = button.dataset.davRecordMore;
  const previous = davRecordLimits.get(key) || 20;
  davRecordLimits.set(key, previous + 20);
  renderDAVRecords();
  const entry = $('dav-record-list').querySelector(`[data-dav-record-group="${key}"] li:nth-child(${previous + 1})`);
  if (entry) {
    entry.tabIndex = -1;
    entry.focus();
  }
});

const davBatchStates = {
  scanning: '正在扫描', ready: '扫描完成', running: '正在转换',
  pausing: '暂停中 · 当前视频处理完后暂停', paused: '已暂停',
  completed: '转换完成', cancelled: '已终止', failed: '任务失败',
};

function davBatchPath(id) {
  return '/admin/integrations/webdav-hls/' + encodeURIComponent(id) + '/batch';
}

function renderDAVBatch(panel, source, batch) {
  const id = source.id;
  const state = batch?.status;
  const actions = [];
  const button = (action, label, style = 'secondary', disabled = false) =>
    `<button class="button ${style}" data-command="dav-hls-batch" data-id="${esc(id)}" data-action="${action}"
      data-batch-id="${esc(batch?.id)}"${disabled ? ' disabled' : ''}>${label}</button>`;
  if (!state || ['completed', 'cancelled', 'failed'].includes(state)) {
    actions.push(button('scan', '全量扫描', '', !source.enabled));
  } else {
    if (state === 'ready') actions.push(button('start', '开始转码', '', batch.total === 0));
    if (state === 'running') actions.push(button('pause', '暂停'));
    if (state === 'pausing' || state === 'paused') actions.push(button('resume', '继续', ''));
    actions.push(button('cancel', '终止任务', 'danger'));
  }
  const processed = (batch?.succeeded || 0) + (batch?.failed || 0);
  const missing = (batch?.total || 0) + (batch?.skipped || 0);
  const current = batch?.current;
  const progress = (value, max = 1) =>
    `<progress aria-label="转换进度" max="${esc(max)}"${value == null ? '' : ` value="${esc(value)}"`}></progress>`;
  panel.innerHTML = `
    ${batch ? `<div class="item-title">${esc(state === 'completed' && batch.total === 0 ? '扫描完成' : davBatchStates[state])}</div>
      ${state === 'scanning'
        ? `${progress(null)}<p>已检查 ${esc(batch.directories)} 个目录 · ${esc(batch.videos)} 个视频 · 发现 ${missing} 个缺少 HLS</p>`
        : `<p>${esc(batch.videos)} 个视频 · ${esc(batch.reused)} 个已有 HLS</p>
          <p>${missing} 个缺少有效 HLS · ${esc(batch.total)} 个可转换 · 跳过 ${esc(batch.skipped)} 个</p>
          ${state !== 'ready' && batch.total > 0 ? `${progress(processed, batch.total)}
            <p>已处理 ${processed} / ${esc(batch.total)} · 成功 ${esc(batch.succeeded)} · 失败 ${esc(batch.failed)}
            ${batch.cancelled ? ` · 已取消 ${esc(batch.cancelled)}` : ''}</p>` : ''}`}
      ${current ? `<p>${esc(current.path)}</p>
        <p>${esc({ checking: '检查原片', downloading: '读取原片', transcoding: '生成分片' }[current.phase])}
        ${current.progress == null ? '' : ` · ${Math.floor(current.progress * 100)}%`} · ${esc(current.segmentCount)} 个分片</p>
        ${progress(current.progress)}` : ''}
      ${(batch.skipReasons || []).map(reason => `<div class="muted">${esc(reason.message)} · ${esc(reason.count)} 个</div>`).join('')}
      ${batch.error ? `<div class="status">${esc(batch.error)}</div>` : ''}
      ${batch.failures?.length ? `<details><summary>查看失败原因</summary>${batch.failures.map(item =>
        `<p>${esc(item.path)} · ${esc(item.message)}</p>`).join('')}</details>` : ''}` : ''}
    <div class="actions">${actions.join('')}</div>`;
}

let davBatchRequest;

async function loadDAVBatch(source, action, batchId) {
  const request = Symbol();
  davBatchRequest = request;
  const panel = $('dav-batch-panel');
  const isCurrent = () => selected === 'webdav-hls' && davRecordSource === source.id && davBatchRequest === request;
  try {
    const response = await req(davBatchPath(source.id), action
      ? {method:'POST', body:JSON.stringify({action, batchId})}
      : {cache:'no-store'});
    if (!isCurrent()) return;
    renderDAVBatch(panel, source, response.batch);
    panel.hidden = false;
    if (action) void loadDAVRecords({silent:true});
    if (['scanning', 'running', 'pausing'].includes(response.batch?.status)) {
      const poll = () => {
        if (!isCurrent()) return;
        if (busyPanels.has('webdav-hls')) setTimeout(poll, 2000);
        else void loadDAVBatch(source);
      };
      setTimeout(poll, 2000);
    }
  } catch (error) {
    if (!isCurrent()) return;
    if (action) {
      void loadDAVBatch(source);
      throw error;
    }
    if (error.status === 404 || error.status === 405) {
      panel.hidden = true;
      return;
    }
    panel.textContent = error.message;
    panel.hidden = false;
  }
}

async function davBatchCommand({ id, action, batchId }) {
  if (action === 'cancel') {
    const dialog = $('dav-batch-cancel-dialog');
    const confirmed = await new Promise(resolve => {
      dialog.returnValue = '';
      dialog.addEventListener('close', () => resolve(dialog.returnValue === 'cancel-batch'), { once: true });
      dialog.showModal();
    });
    if (!confirmed) return;
  }
  if (selected === 'webdav-hls' && davRecordSourceInfo?.id === id) {
    await loadDAVBatch(davRecordSourceInfo, action, batchId);
  }
}

let savedAlbum = null;

async function loadAlbum() {
  const { webdav = [], aiAlbum = {} } = await req('/admin/integrations');
  const config = aiAlbum.config || {};
  const enabledSources = webdav.filter(item => item.enabled);
  savedAlbum = aiAlbum.configured ? {...config, provider:'fnnas', enabled:aiAlbum.enabled === true} : null;
  $('album-db').value = config.databasePath || '/fnnas/photo.db';
  $('album-uid').value = config.nasUid || '';
  $('album-root').value = config.mediaRoot || '';
  $('album-enabled').checked = aiAlbum.enabled === true;
  $('album-dav').replaceChildren(new Option('选择已启用的 WebDAV 来源', ''));
  for (const source of enabledSources) {
    $('album-dav').add(new Option(`${source.name} · ${source.baseUrl}${source.rootPath}`, source.id));
  }
  $('album-dav').value = config.webdavSourceId || '';
  const source = webdav.find(item => item.id === config.webdavSourceId);
  $('album-state').textContent = aiAlbum.enabled
    ? `飞牛 AI 相册已启用${source ? ' · ' + source.name : ''}。可在时间线中关联相册人物。`
    : aiAlbum.configured ? '配置已保存，来源未启用。' : '尚未配置 AI 相册。';
  $('album-primary').textContent = !savedAlbum ? '检测并启用' : savedAlbum.enabled ? '停用 AI 相册' : '启用 AI 相册';
  $('album-primary').disabled = !enabledSources.length && !savedAlbum?.enabled;
  $('album-dav-needed').hidden = Boolean(enabledSources.length);
}

async function loadAI() {
  const { aiCopy = {} } = await req('/admin/integrations');
  const config = aiCopy.config || {};
  $('ai-provider').value = config.provider === 'anthropic' ? 'anthropic' : 'openai';
  $('ai-endpoint').value = config.endpoint || (config.provider === 'anthropic'
    ? 'https://api.anthropic.com/v1' : 'https://api.openai.com/v1');
  $('ai-model').value = config.model || '';
  $('ai-enabled').checked = aiCopy.enabled === true;
  $('ai-state').textContent = aiCopy.secretSet
    ? '密钥已加密保存；启用后可在胶囊编辑器中生成文案。'
    : aiCopy.configured ? '已配置，未启用。' : '未配置';
}

async function loadFeishu() {
  const { url, events = [], enabled } = await req('/admin/integrations/feishu-webhook', { cache: 'no-store' });
  $('feishu-url').value = url || '';
  $('feishu-enabled').checked = enabled === true;
  $('feishu-capsule').checked = events?.includes('new_capsule') === true;
  $('feishu-comment').checked = events?.includes('comment') === true;
  $('feishu-like').checked = events?.includes('like') === true;
  updateFeishuTestButton();
}

function updateFeishuTestButton() {
  document.querySelector('[data-command="test-feishu"]').disabled = !$('feishu-url').value.trim();
}

async function loadOrigin() {
  const origin = await req('/admin/settings/public-origin');
  $('public-origin').value = origin.publicOrigin || '';
  $('origin-save').disabled = origin.locked;
  $('origin-state').textContent = origin.locked
    ? `当前生效地址：${origin.effectiveOrigin || '未设置'} · 由部署环境变量锁定。`
    : origin.publicOrigin ? `当前生效地址：${origin.effectiveOrigin} · 可在此修改。`
      : '未设置分享域名；链接将使用容器默认地址。';
}

const stickerPackLimit = 30;
let stickerPacks = [];
let activeStickerPack = '';
let stickerLocalReplacement;

function stickerPackPath(id) {
  return '/admin/sticker-packs/' + encodeURIComponent(id);
}

function stickerPath(id) {
  return '/admin/stickers/' + encodeURIComponent(id);
}

async function loadStickers() {
  const result = await req('/admin/stickers', {cache:'no-store'});
  stickerPacks = result.items || [];
  renderStickers();
}

function renderStickers() {
  const list = $('sticker-list');
  const pack = stickerPacks.find(item => item.id === activeStickerPack);
  const image = sticker => sticker?.imageUrl?.startsWith('/stickers/')
    ? `<img src="${esc(api + sticker.imageUrl)}" alt="" loading="lazy">`
    : claraIcon('image');
  const state = enabled => enabled ? '已启用' : '已停用';
  if (!pack) {
    activeStickerPack = '';
    $('stickers-title').textContent = '表情集合';
    list.innerHTML = `<div class="sticker-settings-toolbar">
      <button class="button" data-command="create-sticker-pack">新建集合</button></div>
      ${stickerPacks.length ? `<div class="sticker-pack-list">${stickerPacks.map(item => `
        <button type="button" class="sticker-pack-row" data-command="open-sticker-pack" data-id="${esc(item.id)}">
          <span class="sticker-thumb">${image(item.stickers?.find(sticker => sticker.enabled) || item.stickers?.[0])}</span>
          <span class="sticker-pack-copy"><strong>${esc(item.name)}</strong><span class="muted">${item.stickers?.length || 0} 张表情 · ${state(item.enabled)}</span></span>
          ${claraIcon('chevron')}
        </button>`).join('')}</div>` : '<p class="status">还没有集合。新建集合后即可添加表情。</p>'}`;
    return;
  }
  const stickers = pack.stickers || [];
  $('stickers-title').textContent = pack.name;
  list.innerHTML = `<div class="sticker-settings-toolbar">
      <button class="button secondary" data-command="open-sticker-pack">全部集合</button>
      <button class="button" data-command="pick-stickers" ${stickers.length >= stickerPackLimit ? 'disabled' : ''}>添加表情</button>
    </div>
    <p class="muted">${stickers.length} / ${stickerPackLimit} 张 · ${state(pack.enabled)}</p>
    <div class="actions">
      <button class="button secondary" data-command="rename-sticker-pack">重命名</button>
      <button class="button secondary" data-command="toggle-sticker-pack">${pack.enabled ? '停用集合' : '启用集合'}</button>
      <button class="button danger" data-command="remove-sticker-pack">删除集合</button>
    </div>
    ${stickers.length ? `<div class="sticker-admin-grid">${stickers.map(sticker => `
      <article class="sticker-admin-card">
        <span class="sticker-thumb">${image(sticker)}</span>
        <strong>${esc(sticker.name)}</strong>
        <small class="muted">${state(sticker.enabled)}</small>
        <button class="button secondary" data-command="edit-sticker" data-id="${esc(sticker.id)}" aria-label="管理 ${esc(sticker.name)}">管理</button>
      </article>`).join('')}</div>` : '<p class="status">集合里还没有表情，可以从本机、WebDAV 或 AI 相册添加。</p>'}`;
}

function stickerSettingsDialog({title, name, altText, message = '', submit = '保存', danger = false, canToggle = false, enabled}) {
  const dialog = $('sticker-settings-dialog');
  const nameInput = $('sticker-settings-name');
  const altInput = $('sticker-settings-alt');
  $('sticker-settings-title').textContent = title;
  $('sticker-settings-message').textContent = message;
  $('sticker-settings-message').hidden = !message;
  $('sticker-settings-name-field').hidden = name === undefined;
  $('sticker-settings-alt-field').hidden = altText === undefined;
  nameInput.required = name !== undefined;
  nameInput.value = name ?? '';
  altInput.value = altText ?? '';
  $('sticker-settings-submit').textContent = submit;
  $('sticker-settings-submit').classList.toggle('danger', danger);
  const toggle = $('sticker-settings-toggle');
  toggle.hidden = !canToggle;
  toggle.textContent = enabled ? '停用' : '启用';
  const remove = $('sticker-settings-remove');
  remove.hidden = !canToggle;
  const replace = $('sticker-settings-replace');
  replace.hidden = !canToggle;
  const cancel = $('sticker-settings-cancel');
  for (const button of [remove, toggle, replace, cancel]) button.onclick = () => dialog.close(button.value);
  dialog.returnValue = '';
  return new Promise(resolve => {
    dialog.addEventListener('close', () => {
      resolve({action:dialog.returnValue, name:nameInput.value.trim(), altText:altInput.value.trim()});
    }, {once:true});
    dialog.showModal();
    if (name !== undefined) {
      nameInput.focus();
      nameInput.select();
    } else {
      cancel.focus();
    }
  });
}

async function manageStickerPack(action) {
  const pack = stickerPacks.find(item => item.id === activeStickerPack);
  if (action === 'create' || action === 'rename') {
    const result = await stickerSettingsDialog({title:action === 'create' ? '新建集合' : '重命名集合', name:pack?.name || ''});
    if (result.action !== 'confirm') return;
    if (!result.name) throw Error('请输入集合名称。');
    const created = await req(pack ? stickerPackPath(pack.id) : '/admin/sticker-packs', {
      method:pack ? 'PATCH' : 'POST', body:JSON.stringify({name:result.name}),
    });
    activeStickerPack = created.id;
  } else if (action === 'toggle') {
    await req(stickerPackPath(pack.id), {method:'PATCH', body:JSON.stringify({enabled:!pack.enabled})});
  } else {
    const {action:confirm} = await stickerSettingsDialog({
      title:'删除集合？', message:`「${pack.name}」将从表情选择器移除，已发送的评论仍会保留表情。`,
      danger:true, submit:'删除集合',
    });
    if (confirm !== 'confirm') return;
    await req(stickerPackPath(pack.id), {method:'DELETE'});
    activeStickerPack = '';
  }
  await loadStickers();
  toast({create:'已新建集合', rename:'已更新集合名称', toggle:pack?.enabled ? '集合已停用' : '集合已启用', remove:'集合已删除'}[action]);
}

async function editSticker(id) {
  const sticker = stickerPacks.find(item => item.id === activeStickerPack)?.stickers.find(item => item.id === id);
  if (!sticker) return;
  const result = await stickerSettingsDialog({
    title:'管理表情', name:sticker.name, altText:sticker.altText || '', canToggle:true, enabled:sticker.enabled,
  });
  if (result.action === 'confirm') {
    if (!result.name) throw Error('请输入表情名称。');
    await req(stickerPath(id), {
      method:'PATCH', body:JSON.stringify({name:result.name, altText:result.altText || result.name}),
    });
  } else if (result.action === 'toggle') {
    await req(stickerPath(id), {method:'PATCH', body:JSON.stringify({enabled:!sticker.enabled})});
  } else if (result.action === 'replace') {
    await pickStickers(sticker);
    return;
  } else if (result.action === 'remove') {
    const {action} = await stickerSettingsDialog({
      title:'删除表情？', message:`「${sticker.name}」将从表情选择器移除，已发送的评论仍会保留它。`,
      danger:true, submit:'删除表情',
    });
    if (action !== 'confirm') return;
    await req(stickerPath(id), {method:'DELETE'});
  } else {
    return;
  }
  await loadStickers();
  toast('表情已更新');
}

async function pickStickers(replacement) {
  const pack = stickerPacks.find(item => item.id === activeStickerPack);
  const capacity = replacement ? 1 : stickerPackLimit - pack.stickers.length;
  if (capacity < 1) return;
  const local = $('sticker-files');
  local.dataset.packId = pack.id;
  local.multiple = !replacement;
  stickerLocalReplacement = replacement;
  let photos;
  await pickCapsuleSource({
    request:req, localInput:local, photosOnly:true, albumTimelines:true,
    maxItems:capacity, onImport:items => { photos = items; },
  });
  if (photos?.length) await reviewStickerImport(pack, photos, replacement);
}

async function downloadStickerPhoto(url, signal) {
  const response = await fetch(url, {signal});
  if (!response.ok) throw Error('无法读取照片');
  return response.blob();
}

async function compressStickerPhoto(photo, signal) {
  let image;
  try {
    image = await createImageBitmap(photo.file || await downloadStickerPhoto(photo.originalUrl, signal));
  } catch (error) {
    const fallback = photo.previewUrl || photo.fallbackUrl;
    if (!fallback || signal.aborted) throw error;
    image = await createImageBitmap(await downloadStickerPhoto(fallback, signal));
  }
  try {
    const canvas = document.createElement('canvas');
    const scale = Math.min(1, 480 / Math.max(image.width, image.height));
    canvas.width = Math.max(1, Math.round(image.width * scale));
    canvas.height = Math.max(1, Math.round(image.height * scale));
    canvas.getContext('2d').drawImage(image, 0, 0, canvas.width, canvas.height);
    const blob = await new Promise(resolve => canvas.toBlob(resolve, 'image/png'));
    if (!blob || blob.size > 1024 ** 2) throw Error('无法压缩照片');
    return blob;
  } finally {
    image.close();
  }
}

async function reviewStickerImport(pack, photos, replacement) {
  const dialog = $('sticker-import-dialog');
  if (dialog.open) return;
  const capacity = replacement ? 1 : stickerPackLimit - pack.stickers.length;
  if (photos.length > capacity) {
    toast(`这个集合还可添加 ${capacity} 张表情，请重新选择。`, true);
    return;
  }
  const form = dialog.querySelector('form');
  const list = $('sticker-import-files');
  const status = $('sticker-import-status');
  const cancel = $('sticker-import-cancel');
  const save = $('sticker-import-save');
  const controller = new AbortController();
  const {signal} = controller;
  const prepared = new Map();
  const existingNames = new Set(pack.stickers.map(sticker => sticker.name));
  const names = new Set(existingNames);
  const urls = [];
  let processing = true;
  let saving = false;
  $('sticker-import-title').textContent = replacement ? '替换表情图片' : '制作表情';
  $('sticker-import-description').textContent = replacement
    ? `替换「${replacement.name}」的图片。已发送的评论会保留原来的图片。`
    : '启用集合后，实例成员可在评论中使用这些表情。';
  list.replaceChildren();
  save.disabled = true;
  save.textContent = replacement ? '替换图片' : '上传表情';
  cancel.disabled = false;
  status.textContent = '正在准备图片…';
  cancel.onclick = () => dialog.close();
  dialog.oncancel = event => { if (saving) event.preventDefault(); };
  const closed = new Promise(resolve => {
    dialog.addEventListener('close', () => {
      controller.abort();
      urls.forEach(url => URL.revokeObjectURL(url));
      form.onsubmit = null;
      resolve();
    }, {once:true});
  });
  const update = () => {
    save.disabled = processing || saving || !prepared.size;
    save.textContent = replacement ? '替换图片' : prepared.size ? `上传 ${prepared.size} 张表情` : '上传表情';
  };
  form.onsubmit = async event => {
    event.preventDefault();
    if (save.disabled) return;
    const payload = new FormData();
    const usedNames = new Set(existingNames);
    if (replacement) {
      payload.append('replaceId', replacement.id);
      payload.append('replaceVersion', String(replacement.version));
    }
    for (const {blob, nameInput, altInput} of prepared.values()) {
      if (replacement) {
        payload.append('file', blob, 'sticker.png');
        continue;
      }
      const name = nameInput.value.trim();
      if (!name || usedNames.has(name)) {
        status.textContent = !name ? '每张表情都需要名称' : `集合中已有同名表情「${name}」，请更换名称`;
        nameInput.focus();
        return;
      }
      usedNames.add(name);
      payload.append('file', blob, name + '.png');
      payload.append('name', name);
      payload.append('altText', altInput.value.trim() || name);
    }
    saving = true;
    update();
    cancel.disabled = true;
    for (const field of list.querySelectorAll('input,button')) field.disabled = true;
    status.textContent = '正在上传…';
    try {
      await req(stickerPackPath(pack.id) + '/stickers', {method:'POST', body:payload});
      dialog.close();
      toast(replacement ? '表情图片已替换' : `已上传 ${prepared.size} 张表情`);
      await loadStickers();
    } catch (error) {
      if (dialog.open) status.textContent = error.message;
      else toast(error.message, true);
    } finally {
      saving = false;
      cancel.disabled = false;
      for (const field of list.querySelectorAll('input,button')) field.disabled = false;
      update();
    }
  };
  dialog.showModal();
  const count = photos.length;
  let failed = 0;
  for (let index = 0; index < count; index++) {
    if (signal.aborted) return;
    const photo = photos[index];
    status.textContent = `正在压缩 ${index + 1} / ${count} 张照片…`;
    const row = document.createElement('article');
    row.className = 'sticker-import-row';
    try {
      const blob = await compressStickerPhoto(photo, signal);
      if (signal.aborted) return;
      const defaultName = photo.name.replace(/\.[^.]+$/, '').trim() || '表情';
      let name = defaultName.slice(0, 60);
      let suffix = 2;
      while (names.has(name)) name = defaultName.slice(0, 54) + ' ' + suffix++;
      names.add(name);
      const url = URL.createObjectURL(blob);
      urls.push(url);
      row.innerHTML = `<img class="sticker-thumb" src="${esc(url)}" alt="">
        ${replacement ? `<p>${esc(replacement.name)}</p>` :
          `<div><label class="field">名称<input maxlength="60" required value="${esc(name)}"></label>
          <label class="field">朗读说明<input maxlength="120" placeholder="默认使用表情名称"></label></div>`}`;
      const [nameInput, altInput] = row.querySelectorAll('input');
      prepared.set(row, {blob, nameInput, altInput});
    } catch {
      if (signal.aborted) return;
      failed++;
      row.innerHTML = `<p class="muted">${esc(photo.name)} · 无法制作表情</p>`;
    }
    const remove = document.createElement('button');
    remove.className = 'button secondary';
    remove.type = 'button';
    remove.textContent = '移除';
    remove.setAttribute('aria-label', '移除 ' + photo.name);
    remove.onclick = () => {
      row.remove();
      prepared.delete(row);
      update();
    };
    row.append(remove);
    list.append(row);
  }
  processing = false;
  update();
  status.textContent = failed ? `${failed} 张照片无法读取或压缩`
    : replacement ? '' : `这个集合还可添加 ${capacity} 张表情`;
  await closed;
}

$('sticker-files').addEventListener('change', event => {
  const input = event.target;
  const pack = stickerPacks.find(item => item.id === input.dataset.packId);
  const replacement = stickerLocalReplacement;
  stickerLocalReplacement = undefined;
  const photos = [...input.files].map(file => ({name:file.name, file}));
  input.value = '';
  if (pack && photos.length) reviewStickerImport(pack, photos, replacement).catch(error => toast(error.message, true));
});

async function loadSystem() {
  const { storage = {}, gpu = {}, checkedAt } = await req('/admin/system');
  const asGiB = bytes => (bytes / 1073741824).toFixed(1);
  const percent = storage.totalBytes ? Math.round((storage.usedBytes || 0) * 100 / storage.totalBytes) : 0;
  const usage = storage.available
    ? `${asGiB(storage.usedBytes)} / ${asGiB(storage.totalBytes)} GiB (${percent}%)`
    : '不可读取';
  const device = gpu.available ? `可见设备：${(gpu.devices || []).join(', ')}` : '容器内未发现 GPU 设备';
  $('system-state').innerHTML = `存储 ${esc(usage)} · GPU ${esc(device)}<br>
    ${gpu.message ? '<span>' + esc(gpu.message) + '</span><br>' : ''}
    <span class="muted">检查时间 ${esc(new Date(checkedAt).toLocaleString())}</span>`;
}

async function loadAnalytics() {
  const data = await req('/admin/settings/share-statistics');
  $('stats-enabled').checked = data.enabled === true;
  $('stats-retention').value = data.retentionDays || 90;
  renderAnalyticsStatus(data);
}

function renderAnalyticsStatus(data) {
  $('stats-state').textContent = data.enabled ? `统计已启用 · 保留 ${data.retentionDays} 天` : '统计已关闭';
}

async function saveAnalytics() {
  const data = await req('/admin/settings/share-statistics', {
    method: 'PUT',
    body: JSON.stringify({ enabled: $('stats-enabled').checked, retentionDays: Number($('stats-retention').value) }),
  });
  renderAnalyticsStatus(data);
  toast('分享统计设置已保存。');
}

function davInput() {
  return {
    name: $('dav-name').value.trim(),
    baseUrl: $('dav-url').value.trim(),
    rootPath: $('dav-root').value.trim() || '/',
    username: $('dav-user').value.trim(),
    password: $('dav-pass').value,
    previewEnabled: $('dav-preview').checked,
    scanHours: Number($('dav-scan').value),
  };
}

async function testDAV() {
  await req('/admin/integrations/webdav/test', { method: 'POST', body: JSON.stringify(davInput()) });
  toast('WebDAV 返回可读目录响应。');
}

async function saveDAV() {
  await req('/admin/integrations/webdav', { method: 'POST', body: JSON.stringify(davInput()) });
  for (const id of ['dav-name', 'dav-url', 'dav-user', 'dav-pass']) $(id).value = '';
  await loadDAV();
  toast('WebDAV 来源已加密保存。');
}

async function toggleDAV(source) {
  const { name, baseUrl, rootPath, username, previewEnabled, scanHours } = source;
  await req('/admin/integrations/webdav/' + encodeURIComponent(source.id), {
    method: 'PUT',
    body: JSON.stringify({ name, baseUrl, rootPath, username, enabled: !source.enabled, previewEnabled, scanHours }),
  });
  await loadDAV();
  toast('来源状态已更新。');
}

async function removeDAV(source) {
  const dialog = $('dav-remove-dialog');
  $('dav-remove-name').textContent = source.name;
  const confirmed = await new Promise(resolve => {
    dialog.returnValue = '';
    dialog.addEventListener('close', () => resolve(dialog.returnValue === 'remove'), { once: true });
    dialog.showModal();
  });
  if (!confirmed) return;
  await req('/admin/integrations/webdav/' + encodeURIComponent(source.id), { method: 'DELETE' });
  await loadDAV();
  toast('来源已删除。');
}

function albumInput() {
  return {
    provider: 'fnnas',
    enabled: $('album-enabled').checked,
    databasePath: $('album-db').value.trim(),
    nasUid: $('album-uid').value.trim(),
    mediaRoot: $('album-root').value.trim(),
    webdavSourceId: $('album-dav').value,
  };
}

async function testAlbum() {
  try {
    const { result } = await req('/admin/integrations/ai-album/test', {
      method: 'POST', body: JSON.stringify(albumInput()),
    });
    $('album-state').textContent = `数据库可读 · schema ${result.schemaVersion} · ${result.people} 人 · ${result.media} 项媒体`;
    toast('飞牛相册数据库和只读索引检测通过。');
  } catch (error) {
    $('album-state').textContent = error.message;
    throw error;
  }
}

async function saveAlbum() {
  await req('/admin/integrations/ai-album', { method: 'PUT', body: JSON.stringify(albumInput()) });
  await loadAlbum();
  toast('AI 相册配置已保存。');
}

async function setupAlbum() {
  if (savedAlbum) {
    await persistAlbum({...savedAlbum, enabled:!savedAlbum.enabled});
    return;
  }
  const {provider, enabled, ...fields} = albumInput();
  const hints = Object.fromEntries(Object.entries(fields).filter(([,value]) => value));
  let result;
  try {
    result = await req('/admin/integrations/ai-album/discover', {method:'POST', body:JSON.stringify(hints)});
  } catch (error) {
    throw error.status === 404 || error.status === 405
      ? Error('此实例暂不支持自动检测，请打开高级设置手动配置。') : error;
  }
  const candidates = result.candidates || [];
  if (!candidates.length) throw Error('未找到可用的相册与 WebDAV 配对，请打开高级设置检查。');
  if (selected !== 'album') return;
  const {webdavSourceName, ...config} = candidates.length === 1 ? candidates[0] : (await chooseAlbumCandidate(candidates) || {});
  if (config.webdavSourceId) await persistAlbum({...config, provider:'fnnas', enabled:true});
}

function chooseAlbumCandidate(candidates) {
  const dialog = $('album-candidate-dialog');
  $('album-candidates').innerHTML = candidates.map((candidate, index) => `<button class="button secondary album-candidate"
    value="${index}"><span>${esc(candidate.webdavSourceName)} · UID ${esc(candidate.nasUid)}</span>
    <small>${esc(candidate.mediaRoot)}</small></button>`).join('');
  dialog.returnValue = '';
  return new Promise(resolve => {
    dialog.addEventListener('close', () => resolve(dialog.returnValue === '' ? null : candidates[Number(dialog.returnValue)]), {once:true});
    dialog.showModal();
  });
}

async function persistAlbum(config) {
  await req('/admin/integrations/ai-album', {method:'PUT', body:JSON.stringify(config)});
  await loadAlbum();
  toast(config.enabled ? 'AI 相册已启用。' : 'AI 相册已停用。');
}

function aiInput() {
  return {
    provider: $('ai-provider').value,
    endpoint: $('ai-endpoint').value.trim(),
    model: $('ai-model').value.trim(),
    apiKey: $('ai-key').value,
  };
}

async function testAI(vision = false) {
  const result = $('ai-test-result');
  const fields = ['ai-provider', 'ai-endpoint', 'ai-model', 'ai-key'].map($);
  const body = JSON.stringify({ ...aiInput(), vision });
  result.hidden = false;
  result.textContent = vision ? '正在测试视觉能力…' : '正在测试 API…';
  fields.forEach(field => { field.disabled = true; });
  try {
    const data = await req('/admin/integrations/ai-copy/test', { method: 'POST', body });
    result.textContent = `${vision ? '视觉' : 'API'} 测试通过 · ${data.elapsedMs} 毫秒`;
  } catch (error) {
    result.textContent = error.message;
  } finally {
    fields.forEach(field => { field.disabled = false; });
  }
}

async function saveAI() {
  await req('/admin/integrations/ai-copy', {
    method: 'PUT',
    body: JSON.stringify({ ...aiInput(), enabled: $('ai-enabled').checked }),
  });
  $('ai-key').value = '';
  await loadAI();
  toast('AI 文案配置已保存。');
}

async function testFeishu() {
  const input = $('feishu-url');
  const url = input.value.trim();
  if (!url) return;
  const feedback = $('feishu-test-result');
  const button = document.querySelector('[data-command="test-feishu"]');
  input.disabled = true;
  button.disabled = true;
  feedback.hidden = false;
  feedback.classList.remove('err');
  feedback.textContent = '正在发送…';
  try {
    await req('/admin/integrations/feishu-webhook/test', { method: 'POST', body: JSON.stringify({ url }) });
    feedback.textContent = '测试消息已发送，请在飞书群里查看。';
  } catch (error) {
    feedback.textContent = error.message;
    feedback.classList.add('err');
  } finally {
    input.disabled = false;
    updateFeishuTestButton();
  }
}

async function saveFeishu() {
  const events = [
    ['feishu-capsule', 'new_capsule'], ['feishu-comment', 'comment'], ['feishu-like', 'like'],
  ].filter(([id]) => $(id).checked).map(([, event]) => event);
  await req('/admin/integrations/feishu-webhook', {
    method: 'PUT',
    body: JSON.stringify({ enabled: $('feishu-enabled').checked, url: $('feishu-url').value.trim(), events }),
  });
  await loadFeishu();
  toast('飞书事件订阅已保存。');
}

async function saveOrigin() {
  await req('/admin/settings/public-origin', {
    method: 'PUT', body: JSON.stringify({ publicOrigin: $('public-origin').value.trim() }),
  });
  await loadOrigin();
  toast('分享域名已保存。');
}

function selectedSource(id) {
  const source = sources.find(source => source.id === id);
  if (!source) throw new Error('WebDAV 来源不存在。');
  return source;
}

const commands = {
  'check-connection': checkConnection,
  'test-webdav': testDAV,
  'save-webdav': saveDAV,
  'toggle-webdav': ({ id }) => toggleDAV(selectedSource(id)),
  'remove-webdav': ({ id }) => removeDAV(selectedSource(id)),
  'dav-hls-batch': davBatchCommand,
  'refresh-dav-records': () => loadDAVRecords(),
  'setup-album': setupAlbum,
  'test-album': testAlbum,
  'save-album': saveAlbum,
  'test-ai': () => testAI(),
  'test-ai-vision': () => testAI(true),
  'save-ai': saveAI,
  'test-feishu': testFeishu,
  'save-feishu': saveFeishu,
  'save-origin': saveOrigin,
  system: loadSystem,
  'create-sticker-pack': () => manageStickerPack('create'),
  'rename-sticker-pack': () => manageStickerPack('rename'),
  'toggle-sticker-pack': () => manageStickerPack('toggle'),
  'remove-sticker-pack': () => manageStickerPack('remove'),
  'open-sticker-pack': ({id = ''}) => { activeStickerPack = id; renderStickers(); },
  'edit-sticker': ({id}) => editSticker(id),
  'pick-stickers': () => pickStickers(),
  'save-analytics': saveAnalytics,
};

const busyPanels = new Set();
$('settings-panels').addEventListener('click', async event => {
  const button = event.target.closest('button[data-command]');
  if (!button) return;
  const panel = button.closest('[data-page]').dataset.page;
  if (busyPanels.has(panel)) return;
  busyPanels.add(panel);
  button.setAttribute('aria-busy', 'true');
  try {
    await commands[button.dataset.command](button.dataset);
  } catch (error) {
    toast(error.message, true);
  } finally {
    busyPanels.delete(panel);
    button.removeAttribute('aria-busy');
  }
});

for (const id of ['ai-provider', 'ai-endpoint', 'ai-model', 'ai-key']) {
  $(id).addEventListener('input', () => { $('ai-test-result').hidden = true; });
}

$('ai-provider').addEventListener('change', () => {
  const endpoint = $('ai-endpoint');
  if (['', 'https://api.openai.com/v1', 'https://api.anthropic.com', 'https://api.anthropic.com/v1'].includes(endpoint.value.trim())) {
    endpoint.value = $('ai-provider').value === 'anthropic'
      ? 'https://api.anthropic.com/v1' : 'https://api.openai.com/v1';
  }
});

$('feishu-url').addEventListener('input', () => {
  $('feishu-test-result').hidden = true;
  updateFeishuTestButton();
});

window.addEventListener('storage', event => {
  if (event.key === 'clara-web-account-switch') location.replace('/');
});

const loginSecurity = createLoginSecurity(req, toast);
openAdmin();
