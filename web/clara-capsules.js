const capsuleDrafts = new Map();

function isEditable(capsule) {
  const timeline = state.timelines.find(item => item.id === capsule.timelineId);
  return canRecord(timeline) && (timeline.role === 'owner' || capsule.authorId === state.user.id);
}

function capsuleAge(item) {
  const start = timelineStart(state.timelines.find(timeline => timeline.id === item.timelineId));
  if (!start || !item.eventDate) return '';
  const delta = (Date.parse(item.eventDate + 'T00:00:00Z') - Date.parse(start + 'T00:00:00Z')) / 86400000;
  if (!Number.isFinite(delta)) return '';
  const days = Math.abs(delta);
  const years = Math.floor(days / 365), months = Math.floor(days % 365 / 30), remainder = days % 365 % 30;
  return [years && years + ' 年', months && months + ' 个月', (remainder || days === 0) && remainder + ' 天'].filter(Boolean).join(' ') + (delta < 0 ? ' 前' : '');
}

function capsuleAddress(location) {
  const label = location?.label?.trim() || '';
  return /^[-+]?\d+(?:\.\d+)?\s*[,，]\s*[-+]?\d+(?:\.\d+)?$/.test(label) ? '' : label;
}

function capsuleLocationLabel(location) {
  return capsuleAddress(location) || (location ? '地点地址待补充' : '');
}

function mediaThumbnailURL(id) {
  return claraOffline.disconnected ? claraOffline.previewURL(id) : api + endpoint('/media', id) + '/thumbnail';
}

function mediaTiles(ids, {strip = false, label = '素材'} = {}) {
  if (!ids?.length) return '';
  return `<div class="capsule-media ${strip ? 'media-strip' : 'media-grid'}">${ids.map((id, index) => {
    const thumbnail = mediaThumbnailURL(id);
    const original = claraOffline.disconnected ? '' : api + endpoint('/media', id);
    return `<button type="button" data-media-id="${esc(id)}" aria-label="查看${esc(label)} ${index + 1}" onclick="showMedia(${arg(ids)},${index},${arg(label)})">
      <span class="media-placeholder">${claraIcon('image')}</span>${thumbnail ? `<img src="${esc(thumbnail)}" data-original-url="${esc(original)}" alt="" loading="lazy" decoding="async" onload="this.hidden=false;this.previousElementSibling.hidden=true;markCapsuleVideo(this)" onerror="fallbackCapsuleThumbnail(this)">` : ''}</button>`;
  }).join('')}</div>`;
}

async function markCapsuleVideo(image) {
  const tile = image.closest('button[data-media-id]');
  const url = image.dataset.originalUrl;
  if (!url || !tile?.isConnected) return false;
  if (tile.dataset.mediaTypeChecked) return Boolean(tile.querySelector('.capsule-video-marker'));
  tile.dataset.mediaTypeChecked = 'true';
  try {
    const response = await fetch(url, {method:'HEAD'});
    if (!tile.isConnected || !response.ok || !response.headers.get('content-type')?.startsWith('video/')) return false;
    tile.querySelector('.media-placeholder').hidden = true;
    tile.insertAdjacentHTML('beforeend', '<span class="capsule-video-marker" aria-hidden="true">' + claraIcon('play') + '</span>');
    tile.setAttribute('aria-label', tile.getAttribute('aria-label').replace(/^查看/, '播放视频 · '));
    return true;
  } catch {
    delete tile.dataset.mediaTypeChecked;
    return false;
  }
}

async function fallbackCapsuleThumbnail(image) {
  image.hidden = true;
  if (await markCapsuleVideo(image)) return;
  if (!image.isConnected || !image.dataset.originalUrl || image.dataset.originalFallback === 'true') return;
  image.dataset.originalFallback = 'true';
  image.src = image.dataset.originalUrl;
}

function capsuleCard(item, detail = false) {
  const id = arg(item.id);
  const href = 'capsule/' + encodeURIComponent(item.id);
  const open = `openSubpage(${arg(href)})`;
  const edit = isEditable(item);
  const online = !claraOffline.disconnected;
  const age = capsuleAge(item);
  const visibility = ({private:'仅自己', hidden:'已隐藏'})[item.visibility] || '';
  const location = capsuleLocationLabel(item.location);
  return `<article class="card capsule${detail ? ' capsule-detail' : ' capsule-clickable'}" id="capsule-${esc(item.id)}"
    ${detail ? '' : `onclick="if (!event.target.closest('button,a,input,select,textarea,label') &amp;&amp; !getSelection()?.toString()) ${open}"`}>
    <div class="page-heading">
      <div class="capsule-date">${age ? `<span class="capsule-age">${esc(age)}</span>` : ''}<span class="muted">${esc(dateLabel(item.eventDate))}</span></div>
      <div class="actions">${item.milestone ? `<span class="milestone-icon" aria-label="里程碑" title="里程碑">${claraIcon('star')}</span>` : ''}${visibility ? `<span class="pill">${visibility}</span>` : ''}${item.syncPending ? '<span class="pill">待同步</span>' : ''}
        ${edit ? iconButton('more-vertical', '胶囊操作', `capsuleActions(${id})`) : ''}</div>
    </div>
    <h2>${detail ? esc(item.title) : `<a class="unstyled-title" href="#${href}" onclick="event.preventDefault();${open}">${esc(item.title)}</a>`}</h2>
    ${item.body ? `<p class="capsule-text">${esc(item.body)}</p>` : ''}
    ${mediaTiles(item.mediaIds, {strip:!detail})}
    ${location ? `<p class="capsule-location muted">${claraIcon('pin')}<span>${esc(location)}</span></p>` : ''}
    <div class="actions capsule-engagement">
      <button type="button" class="text-button capsule-like" ${online ? '' : 'disabled'} onclick="likeCapsule(${id},this)" aria-pressed="${Boolean(item.likedByMe)}" aria-label="${item.likedByMe ? '取消点赞' : '点赞'}，${Number(item.likes || 0)} 个赞">${claraIcon('heart')} <span>${Number(item.likes || 0)}</span></button>
      ${detail && online ? '<button type="button" class="text-button capsule-write-comment" onclick="focusCapsuleComment(this)">写评论</button>' : ''}
      <button type="button" class="text-button capsule-comment-count" onclick="${detail ? 'scrollToCapsuleComments()' : `openSubpage(${arg('comments/' + encodeURIComponent(item.id))})`}">${claraIcon('comment')} <span>${Number(item.comments || 0)}</span><span class="visually-hidden">条评论</span></button>
      ${online && edit && item.visibility !== 'private' ? `<button type="button" class="text-button capsule-share-action" onclick="openCapsuleShare(${id})">${claraIcon('share')} 分享</button>` : ''}
    </div>
  </article>`;
}

async function renderCapsule(id, generation, showComments = false, commentId = '') {
  page.innerHTML = `${backButton('timeline')}<p class="empty" role="status">正在加载胶囊…</p>`;
  const capsule = await req(endpoint('/capsules', id));
  if (generation !== renderGeneration) return;
  if (capsule.deleted || !state.timelines.some(item => item.id === capsule.timelineId && !item.archived)) {
    page.innerHTML = `${backButton('timeline')}<p class="empty">这条胶囊已不可查看</p>`;
    return;
  }
  cacheCapsule(capsule);
  const detailActions = isEditable(capsule)
    ? `<div class="actions capsule-detail-actions">${iconButton('edit', '编辑胶囊', `openEditor(${arg(capsule.timelineId)},${arg(capsule)})`)}${!claraOffline.disconnected && capsule.visibility !== 'private' ? iconButton('share', '分享胶囊', `openCapsuleShare(${arg(capsule.id)})`) : ''}</div>`
    : '';
  page.innerHTML = `<div class="page-stack capsule-detail-page">${backButton('timeline')}<div class="capsule-detail-header"><h1>胶囊详情</h1>${detailActions}</div>${capsuleCard(capsule, true)}<section class="card capsule-discussion" data-discussion></section></div>`;
  if (claraOffline.disconnected) {
    page.querySelector('[data-discussion]').innerHTML = '<p class="muted">联网后可查看或发送评论。</p>';
    return;
  }
  void renderCapsuleSharedMedia(id, page.querySelector('.capsule-detail'));
  await mountCapsuleComments(capsule, page.querySelector('[data-discussion]'), {showComments, commentId});
}

function cacheCapsule(capsule) {
  state.capsules.set(capsule.id, capsule);
}

async function likeCapsule(id, button) {
  button.disabled = true;
  const path = endpoint('/capsules', id);
  const liked = button.getAttribute('aria-pressed') === 'true';
  try {
    const result = await req(path + '/like', {method: liked ? 'DELETE' : 'POST'});
    button.setAttribute('aria-pressed', String(result.likedByMe));
    const capsule = await req(path);
    cacheCapsule(capsule);
    button.querySelector('span').textContent = capsule.likes;
    button.setAttribute('aria-label', `${capsule.likedByMe ? '取消点赞' : '点赞'}，${capsule.likes} 个赞`);
  } catch (error) { showToast(error.message); }
  finally { button.disabled = false; }
}

function capsuleActions(id) {
  const capsule = state.capsules.get(id);
  if (!capsule || !isEditable(capsule)) return;
  const dialog = showDialog(`<h2>${esc(capsule.title)}</h2><form method="dialog" class="card list-card">
    <button class="list-row" value="edit">${claraIcon('edit')}<span>编辑</span></button>
    <button class="list-row" value="delete">${claraIcon('trash')}<span class="danger-text">移入回收站</span></button>
  </form><form method="dialog"><button class="text-button" autofocus>取消</button></form>`, '胶囊操作');
  dialog.addEventListener('close', () => {
    if (dialog.returnValue === 'edit') void openEditor(capsule.timelineId, capsule);
    if (dialog.returnValue === 'delete') void deleteCapsule(id);
  }, {once:true});
}

async function renderTrash(timelineId, generation) {
  const timeline = state.timelines.find(item => item.id === timelineId);
  if (!canRecord(timeline)) throw Error('当前账号无法管理回收站');
  page.innerHTML = `${backButton('timeline')}<div class="page-heading"><h1>回收站</h1><p class="muted">${esc(timeline.name)}</p></div><div class="page-stack" data-trash-items></div><div class="feed-more" data-trash-more></div>`;
  const list = page.querySelector('[data-trash-items]');
  const more = page.querySelector('[data-trash-more]');
  async function loadPage(offset) {
    more.innerHTML = '<p class="muted" role="status">正在加载…</p>';
    try {
      const data = await req('/capsules?' + new URLSearchParams({timelineId, trash:'true', limit:'24', offset:String(offset)}));
      if (generation !== renderGeneration) return;
      const items = (Array.isArray(data) ? data : data.items).filter(item => item.deleted && isEditable(item));
      for (const item of items) {
        cacheCapsule(item);
        const id = arg(item.id);
        list.insertAdjacentHTML('beforeend', `<article class="card trash-card">
          <div class="page-heading"><h2>${esc(item.title)}</h2><span class="muted">${dateLabel(item.eventDate)}</span></div>
          ${item.body ? `<p class="capsule-text trash-excerpt">${esc(item.body)}</p>` : ''}
          ${item.location ? `<p class="capsule-location muted">${claraIcon('pin')} ${esc(capsuleLocationLabel(item.location))}</p>` : ''}
          ${mediaTiles(item.mediaIds, {strip:true})}
          <div class="actions"><button class="text-button" onclick="previewTrash(${id})">查看胶囊</button><button class="text-button" onclick="editTrash(${id})">编辑</button>
            <button class="text-button danger-text" onclick="purgeTrash(${id},this)">彻底删除</button><button class="button secondary" onclick="restoreCapsule(${id},this)">恢复</button></div></article>`);
      }
      more.replaceChildren();
      if (data.nextOffset > offset) addMore(data.nextOffset, '加载更多');
      else if (!list.children.length) more.innerHTML = '<p class="empty">回收站是空的</p>';
    } catch (error) {
      if (generation !== renderGeneration) return;
      const errorText = document.createElement('p');
      errorText.setAttribute('role', 'alert');
      errorText.textContent = error.message;
      more.replaceChildren(errorText);
      addMore(offset, '重试');
    }
  }
  function addMore(offset, label) {
    const button = document.createElement('button');
    button.className = 'button secondary';
    button.textContent = label;
    button.onclick = () => loadPage(offset);
    more.append(button);
  }
  await loadPage(0);
}

async function previewTrash(id) {
  try {
    const item = await req(endpoint('/capsules', id));
    if (!item.deleted) { await renderRoute(); return; }
    showDialog(`<div class="page-heading"><h2>${esc(item.title)}</h2><form method="dialog"><button class="icon-button" aria-label="关闭">${claraIcon('close')}</button></form></div>
      <p class="muted">${dateLabel(item.eventDate)}</p><p class="capsule-text">${esc(item.body)}</p>${mediaTiles(item.mediaIds)}
      ${item.location ? `<p class="capsule-location muted">${claraIcon('pin')} ${esc(capsuleLocationLabel(item.location))}</p>` : ''}`, '查看已删除的胶囊', 'editor-sheet');
  } catch (error) { showToast(error.message); }
}

function editTrash(id) {
  const item = state.capsules.get(id);
  if (item?.deleted && isEditable(item)) openEditor(item.timelineId, item);
}

async function purgeTrash(id, button) {
  const item = state.capsules.get(id);
  if (!item?.deleted || !isEditable(item)) return;
  if (!await askConfirm('彻底删除胶囊？', '胶囊及其评论会永久删除，无法恢复。', '彻底删除', true)) return;
  button.disabled = true;
  try {
    await req('/sync/operations', json('POST', {operationId:'web-' + clientID(), kind:'purge_capsule',
      capsuleId:id, timelineId:item.timelineId, baseVersion:item.version}));
    capsuleDrafts.delete(id);
    await claraOffline.removeDraft(id);
    showToast('胶囊已彻底删除');
    await load();
  } catch (error) { showToast(error.message); }
  finally { button.disabled = false; }
}

async function deleteCapsule(id) {
  if (!await askConfirm('移入回收站？', '胶囊和素材会保留，可稍后恢复。与它关联的分享访问会立即停止。', '移入回收站')) return;
  try {
    if (claraOffline.disconnected) {
      const item = state.capsules.get(id);
      if (!item) throw Error('胶囊已不可查看');
      await claraOffline.queue({operationId:'web-' + clientID(), kind:'delete_capsule', capsuleId:id,
        timelineId:item.timelineId, baseVersion:item.version}, {base:item});
    } else await req(endpoint('/capsules', id), {method:'DELETE'});
    showToast(claraOffline.disconnected ? '变更已保存在此设备，联网后移入回收站' : '已移入回收站');
    if (route().tab === 'capsule') navigate('timeline', true);
    await load();
  } catch (error) { showToast(error.message); }
}

async function restoreCapsule(id, button) {
  button.disabled = true;
  try {
    if (claraOffline.disconnected) {
      const item = state.capsules.get(id);
      if (!item) throw Error('胶囊已不可查看');
      await claraOffline.queue({operationId:'web-' + clientID(), kind:'restore_capsule', capsuleId:id,
        timelineId:item.timelineId, baseVersion:item.version}, {base:item});
    } else await req(endpoint('/capsules', id) + '/restore', {method:'POST'});
    showToast(claraOffline.disconnected ? '恢复操作已保存在此设备' : '胶囊已恢复');
    await load();
  } catch (error) { showToast(error.message); button.disabled = false; }
}

function startRecord() {
  const timeline = currentTimeline();
  if (!timeline) {
    timelineBasicDialog();
    return;
  }
  if (!canRecord(timeline)) {
    showToast('当前时间线仅可查看');
    return;
  }
  openEditor(timeline.id);
}

function showAppendRetry(capsuleId, collectionId, message, actor = claraOffline.headers) {
  const dialog = showDialog(`<h2>胶囊已保存</h2><p>加入分享合集失败：${esc(message || '请求失败')}</p>
    <div class="actions"><button type="button" class="button secondary" data-dismiss>稍后处理</button><button type="button" class="button" data-retry>重试加入</button></div>`, '加入分享合集失败');
  dialog.querySelector('[data-dismiss]').onclick = () => dialog.close();
  dialog.querySelector('[data-retry]').onclick = async event => {
    const button = event.currentTarget;
    button.disabled = true;
    try {
      await req(endpoint('/shares', collectionId), {...json('PATCH', {addCapsuleIds: [capsuleId], requireActive:true}), headers:actor});
      dialog.close();
      showToast('已加入分享合集');
    } catch (error) {
      button.disabled = false;
      dialog.querySelector('p').textContent = '加入分享合集失败：' + error.message;
    }
  };
}

function localDate() {
  const today = new Date();
  return [today.getFullYear(), String(today.getMonth() + 1).padStart(2, '0'), String(today.getDate()).padStart(2, '0')].join('-');
}

function parseCapsuleDate(value) {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value || '');
  if (!match) return null;
  const year = Number(match[1]), month = Number(match[2]), day = Number(match[3]);
  if (year < 1900) return null;
  const date = new Date(Date.UTC(year, month - 1, day));
  return date.getUTCFullYear() === year && date.getUTCMonth() === month - 1 && date.getUTCDate() === day
    ? {year, month, day}
    : null;
}

function capsuleDateLabel(value) {
  const date = parseCapsuleDate(value);
  return date ? `${date.year}年${date.month}月${date.day}日` : '选择日期';
}

function validCapsuleDate(value) {
  return Boolean(parseCapsuleDate(value));
}

function mountCapsuleDatePicker(form, initialValue, onChange) {
  const input = form.elements.namedItem('eventDate');
  const button = form.querySelector('[data-date-open]');
  const label = form.querySelector('[data-date-label]');
  const panel = form.querySelector('[data-date-panel]');
  const monthSelect = form.querySelector('[data-date-month]');
  const yearSelect = form.querySelector('[data-date-year]');
  const days = form.querySelector('[data-date-days]');
  const previousMonth = form.querySelector('[data-date-prev]');
  const selected = parseCapsuleDate(initialValue) || parseCapsuleDate(localDate());
  let visible = {year:selected.year, month:selected.month};
  const monthNames = ['1 月','2 月','3 月','4 月','5 月','6 月','7 月','8 月','9 月','10 月','11 月','12 月'];
  const today = parseCapsuleDate(localDate());

  function dateValue(year, month, day) {
    return [year, String(month).padStart(2, '0'), String(day).padStart(2, '0')].join('-');
  }

  function render() {
    monthSelect.replaceChildren(...monthNames.map((name, index) => {
      const option = document.createElement('option');
      option.value = String(index + 1);
      option.textContent = name;
      option.selected = index + 1 === visible.month;
      return option;
    }));
    const maxYear = Math.max(today.year + 5, visible.year);
    yearSelect.replaceChildren(...Array.from({length:maxYear - 1899}, (_, index) => {
      const year = maxYear - index;
      const option = document.createElement('option');
      option.value = String(year);
      option.textContent = `${year} 年`;
      option.selected = year === visible.year;
      return option;
    }));
    const firstWeekday = (new Date(Date.UTC(visible.year, visible.month - 1, 1)).getUTCDay() + 6) % 7;
    const daysInMonth = new Date(Date.UTC(visible.year, visible.month, 0)).getUTCDate();
    const cells = Array.from({length:firstWeekday}, () => {
      const blank = document.createElement('span');
      blank.className = 'capsule-date-blank';
      blank.setAttribute('aria-hidden', 'true');
      return blank;
    });
    for (let day = 1; day <= daysInMonth; day++) {
      const value = dateValue(visible.year, visible.month, day);
      const cell = document.createElement('button');
      cell.type = 'button';
      cell.className = 'capsule-date-day';
      cell.textContent = String(day);
      cell.dataset.date = value;
      cell.setAttribute('aria-label', `${visible.year}年${visible.month}月${day}日`);
      cell.setAttribute('aria-pressed', String(value === input.value));
      if (value === input.value) cell.classList.add('is-selected');
      if (value === dateValue(today.year, today.month, today.day)) cell.classList.add('is-today');
      cell.onclick = () => {
        input.value = value;
        label.textContent = capsuleDateLabel(value);
        panel.hidden = true;
        button.setAttribute('aria-expanded', 'false');
        button.focus();
        onChange();
      };
      cells.push(cell);
    }
    days.replaceChildren(...cells);
    monthSelect.value = String(visible.month);
    yearSelect.value = String(visible.year);
    previousMonth.disabled = visible.year === 1900 && visible.month === 1;
  }

  input.value = dateValue(selected.year, selected.month, selected.day);
  label.textContent = capsuleDateLabel(input.value);
  monthSelect.onchange = () => { visible.month = Number(monthSelect.value); render(); };
  yearSelect.onchange = () => { visible.year = Number(yearSelect.value); render(); };
  previousMonth.onclick = () => {
    const previous = new Date(Date.UTC(visible.year, visible.month - 2, 1));
    visible = {year:previous.getUTCFullYear(), month:previous.getUTCMonth() + 1};
    render();
  };
  form.querySelector('[data-date-next]').onclick = () => {
    const next = new Date(Date.UTC(visible.year, visible.month, 1));
    visible = {year:next.getUTCFullYear(), month:next.getUTCMonth() + 1};
    render();
  };
  button.onclick = () => {
    panel.hidden = !panel.hidden;
    button.setAttribute('aria-expanded', String(!panel.hidden));
    if (!panel.hidden) {
      const current = parseCapsuleDate(input.value);
      if (current) visible = {year:current.year, month:current.month};
      render();
      days.querySelector('.is-selected')?.focus();
    }
  };
  form.addEventListener('keydown', event => {
    if (event.key !== 'Escape' || panel.hidden) return;
    event.preventDefault();
    panel.hidden = true;
    button.setAttribute('aria-expanded', 'false');
    button.focus();
  });
  render();
}

function clientID() {
  return Array.from(crypto.getRandomValues(new Uint8Array(16)), value => value.toString(16).padStart(2, '0')).join('');
}

async function uploadCapsuleAttachment(item, signal, onProgress, headers = claraOffline.headers) {
  const {file, uploadId} = item;
  const path = endpoint('/media/uploads', uploadId);
  const chunkSize = 4 * 1024 * 1024;
  let session = await req('/media/uploads', {
    ...json('POST', {uploadId, name: file.name, size: file.size}), signal, headers, onlineOnly:true,
  });
  if (session.status !== 'stored') session = await req(path, {signal, headers, onlineOnly:true});
  let offset = session.offset;
  if (session.size !== file.size || !Number.isSafeInteger(offset) || offset < 0 || offset > file.size) {
    throw Error('服务端返回的上传进度无效');
  }
  onProgress(offset);
  while (offset < file.size) {
    const end = Math.min(offset + chunkSize, file.size);
    session = await req(path, {
      method: 'PUT', signal, body: file.slice(offset, end), onlineOnly:true,
      headers: {
        ...headers,
        'Content-Type': 'application/octet-stream',
        'Content-Range': `bytes ${offset}-${end - 1}/${file.size}`,
      },
    });
    if (session.offset !== end) throw Error('服务端返回的上传进度无效');
    offset = end;
    onProgress(offset);
  }
  if (session.status !== 'stored') session = await req(path, {signal, headers, onlineOnly:true});
  if (session.status !== 'stored' || !session.id) throw Error('服务端尚未确认素材已保存');
  return session;
}

function capsuleAttachmentPreview(item, previews) {
  const isVideo = item.kind === 'video' || item.file?.type.startsWith('video/');
  const fallback = isVideo ? '视频' : claraIcon('image');
  let source = item.previewUrl;
  if (item.file) {
    source = URL.createObjectURL(item.file);
    previews.set(item, source);
  } else if (item.id) {
    source = mediaThumbnailURL(item.id);
  }
  if (!source) return fallback;
  const media = isVideo && item.file
    ? `<video src="${esc(source)}" preload="metadata" muted playsinline aria-hidden="true"></video>`
    : `<img src="${esc(source)}" loading="lazy" alt="">`;
  return `<span class="attachment-placeholder">${fallback}</span>${media}`;
}

async function openEditor(timelineId, capsule = null) {
  const user = state.user;
  const pageGeneration = renderGeneration;
  if (!user || document.querySelector('.editor-sheet:has(.capsule-editor)[open]')) return;
  const key = capsule?.id || timelineId;
  const stored = capsuleDrafts.get(key) || await claraOffline.readDraft(key);
  const queuedAttachments = !stored && capsule?.syncOperationId ? await claraOffline.attachmentsFor(capsule.syncOperationId) : null;
  if (state.user !== user || pageGeneration !== renderGeneration || document.querySelector('.editor-sheet:has(.capsule-editor)[open]')) return;
  const draft = stored || {
    title: capsule?.title || '', body: capsule?.body || '', eventDate: capsule?.eventDate || localDate(),
    milestone: Boolean(capsule?.milestone), visibility: capsule?.visibility || 'timeline',
    location: capsule?.location || null,
    shareCollectionId: '',
    base: capsule,
    timelineId,
    attachments: queuedAttachments || (capsule?.mediaIds || []).map((id, index) => ({id, name: '素材 ' + (index + 1)})),
    id: capsule?.id || 'cap_web_' + clientID(),
  };
  const label = capsule ? '编辑胶囊' : '记录一个胶囊';
  const dialog = showDialog(`<div class="page-heading"><h2>${label}</h2><button type="button" class="icon-button" aria-label="关闭并保留草稿">${claraIcon('close')}</button></div>
    <form class="capsule-editor">
      <label class="field">标题<input name="title" maxlength="100" value="${esc(draft.title)}" required autofocus></label>
      <label class="field">写下这一刻<textarea name="body" maxlength="3000" rows="4">${esc(draft.body)}</textarea></label>
      <button type="button" class="text-button" data-copy>${claraIcon('sparkles')} AI 生成文案</button>
      <p class="danger-text" data-copy-feedback role="status" hidden></p>
      <section class="copy-preview notice" data-copy-preview hidden>
        <strong>AI 文案预览</strong><p class="capsule-text" data-copy-text></p>
        <div class="actions">
          <button type="button" class="button" data-copy-adopt>采用文案</button>
          <button type="button" class="button secondary" data-copy-again>重新生成</button>
          <button type="button" class="button secondary" data-copy-adjust>调整素材</button>
          <button type="button" class="text-button" data-copy-dismiss>关闭预览</button>
        </div>
      </section>
      <div class="field capsule-date-field"><span>发生日期</span>
        <input type="hidden" name="eventDate" value="${esc(draft.eventDate)}">
        <button type="button" class="capsule-date-open" data-date-open aria-expanded="false">
          ${claraIcon('calendar')}<span data-date-label>${esc(capsuleDateLabel(draft.eventDate))}</span>
        </button>
        <div class="capsule-date-calendar" data-date-panel hidden>
          <div class="capsule-date-calendar-header">
            <button type="button" class="icon-button" data-date-prev aria-label="上个月"><span class="capsule-date-prev-icon">${claraIcon('chevron')}</span></button>
            <label><span class="visually-hidden">月份</span><select data-date-month aria-label="月份"></select></label>
            <label><span class="visually-hidden">年份</span><select data-date-year aria-label="年份"></select></label>
            <button type="button" class="icon-button" data-date-next aria-label="下个月">${claraIcon('chevron')}</button>
          </div>
          <div class="capsule-date-weekdays" aria-hidden="true"><span>一</span><span>二</span><span>三</span><span>四</span><span>五</span><span>六</span><span>日</span></div>
          <div class="capsule-date-days" data-date-days role="group" aria-label="选择发生日期"></div>
        </div>
      </div>
      <label><input name="milestone" type="checkbox" ${draft.milestone ? 'checked' : ''}> 标记为里程碑</label>
      <p class="muted" data-sort-hint hidden>素材 · 长按拖动排序</p>
      <h3 data-copy-heading tabindex="-1" hidden>选择参考素材</h3>
      <div data-attachments class="attachment-grid" aria-label="胶囊素材"></div>
      <input type="file" accept="image/*,video/*" multiple hidden>
      <button type="button" class="button secondary" data-pick>${claraIcon('image')} 添加素材</button>
      <section class="capsule-location-editor">
        <label class="field"><span>${claraIcon('pin')} 地点</span><input name="locationName" maxlength="120" value="${esc(capsuleAddress(draft.location))}" placeholder="输入地址或地点名称"></label>
        <div class="actions">
          <button type="button" class="text-button" data-location-recent aria-expanded="false">选用最近地点</button>
          <button type="button" class="text-button" data-location-clear ${draft.location ? '' : 'hidden'}>清除地点</button>
        </div>
        <div data-location-panel hidden>
          <p data-location-status role="status" class="muted" hidden></p>
          <div class="capsule-recent-addresses" data-location-items></div>
        </div>
      </section>
      <label class="field capsule-note">保存后加入分享合集<select name="shareCollection" data-share-collection><option value="">不加入</option></select><small class="muted" data-share-status></small></label>
      <p class="danger-text" role="alert"></p>
      <p class="muted" data-draft-feedback role="status" hidden></p>
      <div class="copy-selection-footer" data-copy-footer hidden>
        <p class="danger-text" data-copy-selection-feedback role="status" hidden></p>
        <small class="muted">选中的照片和视频画面会发给 AI 服务。</small>
        <div class="actions">
          <button type="button" class="button" data-copy-generate>生成文案</button>
          <button type="button" class="button secondary" data-copy-only-text>仅用文字</button>
          <button type="button" class="text-button" data-copy-back>返回</button>
        </div>
      </div>
      <div class="actions" data-editor-actions><button type="button" class="button secondary" data-cancel>取消</button><button class="button" type="submit">${capsule ? '保存修改' : '发布胶囊'}</button></div>
    </form>`, label, 'editor-sheet');
  const form = dialog.querySelector('form');
  const field = name => form.elements.namedItem(name);
  const errorText = form.querySelector('[role=alert]');
  const upload = form.querySelector('input[type=file]');
  const attachmentGrid = form.querySelector('[data-attachments]');
  const submit = form.querySelector('[type=submit]');
  const shareCollection = form.querySelector('[data-share-collection]');
  const shareStatus = form.querySelector('[data-share-status]');
  const control = name => form.querySelector(`[data-${name}]`);
  const locationName = field('locationName');
  const locationStatus = control('location-status');
  const showLocationStatus = text => {
    locationStatus.textContent = text;
    locationStatus.hidden = !text;
  };
  if (!validCapsuleDate(draft.eventDate)) draft.eventDate = localDate();
  mountCapsuleDatePicker(form, draft.eventDate, storeDraft);
  let shareOptions = [];
  async function loadShareOptions() {
    if (claraOffline.disconnected) return;
    try {
      const shares = await req('/shares');
      if (!dialog.open) return;
      shareOptions = shares.filter(share => share.status === 'active');
      shareCollection.options.length = 1;
      shareCollection.insertAdjacentHTML('beforeend', shareOptions.map(share =>
        `<option value="${esc(share.id)}">${esc(share.name)} · ${esc(shareSummary(share))}</option>`).join(''));
      const prior = draft.shareCollectionId || '';
      if (prior && shareOptions.some(share => share.id === prior)) shareCollection.value = prior;
      shareStatus.textContent = shareOptions.length ? '保存成功后将把胶囊加入所选合集。' : '暂无可加入的有效合集。';
    } catch (error) {
      shareStatus.textContent = '分享合集加载失败，可稍后从胶囊详情加入。';
    }
  }
  void loadShareOptions();
  shareCollection.onchange = () => { draft.shareCollectionId = shareCollection.value; storeDraft(); };
  const recentButton = control('location-recent');
  const recentPanel = control('location-panel');
  const recentItems = control('location-items');
  const clearLocation = control('location-clear');
  function showRecentLocations(show) {
    recentPanel.hidden = !show;
    recentButton.setAttribute('aria-expanded', String(show));
  }
  function setLocation(location) {
    draft.location = location;
    locationName.value = capsuleAddress(location);
    clearLocation.hidden = !location;
    showRecentLocations(false);
    storeDraft();
  }
  locationName.oninput = () => {
    const label = locationName.value.trim();
    draft.location = label ? {label} : null;
    clearLocation.hidden = !draft.location;
    showRecentLocations(false);
  };
  clearLocation.onclick = () => {
    setLocation(null);
    locationName.focus();
  };
  recentButton.onclick = async () => {
    if (!recentPanel.hidden) {
      showRecentLocations(false);
      return;
    }
    showRecentLocations(true);
    recentButton.disabled = true;
    recentItems.replaceChildren();
    showLocationStatus('正在读取最近地点…');
    try {
      const query = new URLSearchParams({addressesOnly:'1', excludeCapsuleId:capsule?.id || ''});
      const {items = []} = await req(endpoint('/timelines', timelineId) + '/recent-locations?' + query);
      if (!dialog.open || saving || recentPanel.hidden) return;
      const addresses = items.map(capsuleAddress).filter(Boolean);
      recentItems.replaceChildren(...addresses.map(label => {
        const option = document.createElement('button');
        option.className = 'text-button';
        option.type = 'button';
        option.textContent = label;
        option.onclick = () => {
          setLocation({label});
          recentButton.focus();
        };
        return option;
      }));
      showLocationStatus(addresses.length ? '' : '其他胶囊还没有可用的地址，可以直接填写。');
    } catch {
      if (dialog.open && !recentPanel.hidden) showLocationStatus(claraOffline.disconnected
        ? '离线时可直接填写地点。' : '最近地点加载失败，收起后可重新打开。');
    } finally {
      recentButton.disabled = false;
    }
  };
  const selectedForCopy = new Set();
  let copySelecting = false, copyPreview = '', lastCopyMedia = [];
  const cards = new Map();
  let dragTarget;
  function highlightAttachment(target) {
    if (dragTarget === target) return;
    dragTarget?.classList.remove('is-drop-target');
    dragTarget = target;
    dragTarget?.classList.add('is-drop-target');
  }
  const previews = new Map();
  const active = new Map();
  let saving = false, picking = false, generating = false, saved = false, draftTimer;
  const actor = claraOffline.headers;

  function persistDraft() {
    clearTimeout(draftTimer);
    if (saved || state.user !== user) return Promise.resolve(false);
    return claraOffline.writeDraft(key, draft).then(written => {
      const feedback = control('draft-feedback');
      if (written && !saving && dialog.open && (draft.title || draft.body || draft.attachments.length)) {
        feedback.textContent = '草稿已保存在此浏览器';
        feedback.hidden = false;
      }
      return written;
    }).catch(error => {
      const feedback = control('draft-feedback');
      feedback.textContent = claraOffline.errorText(error);
      feedback.hidden = false;
      return false;
    });
  }

  function storeDraft() {
    Object.assign(draft, {title: field('title').value, body: field('body').value,
      eventDate: field('eventDate').value, milestone: field('milestone').checked, timelineId});
    if (state.user !== user) return;
    capsuleDrafts.set(key, draft);
    clearTimeout(draftTimer);
    draftTimer = setTimeout(() => void persistDraft(), 180);
  }
  function canClose() { return !saving && !picking; }
  function updateSubmit() {
    const offline = claraOffline.disconnected;
    submit.disabled = saving || picking || generating || copySelecting || draft.attachments.some(item => !item.id && !(offline && item.file && !item.invalid));
    if (!saving) submit.textContent = offline ? '保存并等待同步' : capsule ? '保存修改' : '发布胶囊';
    const canShare = !offline && draft.visibility !== 'private' && !capsule?.deleted;
    shareCollection.disabled = !canShare;
    shareCollection.closest('label').hidden = !canShare;
    updateCopyControls();
  }
  const copyText = () => [field('title').value.trim(), field('body').value.trim()].filter(Boolean).join('\n');
  const selectedCopyIds = () => [...new Set(draft.attachments.map(item => item.id).filter(id => id && selectedForCopy.has(id)))];
  function updateCopyControls() {
    const count = selectedCopyIds().length;
    control('copy-heading').hidden = !copySelecting;
    control('sort-hint').hidden = copySelecting || draft.attachments.length < 2;
    control('copy-footer').hidden = !copySelecting;
    control('editor-actions').hidden = copySelecting;
    control('pick').hidden = copySelecting;
    control('copy').hidden = claraOffline.disconnected || copySelecting || Boolean(copyPreview);
    control('copy').disabled = generating;
    control('copy').lastChild.textContent = generating ? ' 生成中…' : ' AI 生成文案';
    control('copy-preview').hidden = copySelecting || !copyPreview;
    control('copy-text').textContent = copyPreview;
    control('copy-again').textContent = generating ? '生成中…' : '重新生成';
    control('copy-generate').textContent = generating ? '生成中…' : `生成文案 · 已选 ${count}/4`;
    control('copy-generate').disabled = generating || count === 0;
    control('copy-only-text').hidden = !copyText();
    control('copy-only-text').disabled = generating;
    control('copy-adjust').hidden = !draft.attachments.some(item => item.id);
    for (const action of ['copy-back', 'copy-adopt', 'copy-again', 'copy-adjust', 'copy-dismiss']) {
      control(action).disabled = generating;
    }
    for (const [item, card] of cards) {
      const toggle = card.querySelector('[data-copy-toggle]');
      const checked = selectedForCopy.has(item.id);
      toggle.hidden = !copySelecting || !item.id;
      toggle.disabled = generating || (!checked && count >= 4);
      toggle.setAttribute('aria-pressed', String(checked));
      toggle.querySelector('span').textContent = checked ? '✓' : '';
      card.querySelector('.attachment-remove').hidden = copySelecting;
      card.querySelector('.attachment-preview-button').hidden = copySelecting;
      card.querySelector('.attachment-cover').hidden = copySelecting || item !== draft.attachments[0];
    }
  }

  function showCopyFeedback(message) {
    const feedback = control('copy-feedback');
    const selectionFeedback = control('copy-selection-feedback');
    feedback.textContent = copySelecting ? '' : message;
    selectionFeedback.textContent = copySelecting ? message : '';
    feedback.hidden = !feedback.textContent;
    selectionFeedback.hidden = !selectionFeedback.textContent;
  }

  function showCopySelection(selecting) {
    copySelecting = selecting;
    showCopyFeedback('');
    updateSubmit();
    const target = selecting ? control('copy-heading') : copyPreview ? control('copy-preview') : control('copy');
    target.scrollIntoView({block:'start', behavior:matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth'});
    if (selecting) target.focus({preventScroll: true});
  }

  function updateAttachment(item) {
    const card = cards.get(item);
    if (!card) return;
    const overlay = card.querySelector('.attachment-overlay');
    const status = card.querySelector('.attachment-status');
    const progress = card.querySelector('progress');
    const retry = card.querySelector('[data-retry]');
    overlay.hidden = Boolean(item.id);
    if (item.id) return;
    const error = item.error;
    overlay.classList.toggle('is-failed', Boolean(error));
    const running = active.has(item);
    const offset = item.offset;
    const total = item.file?.size || item.transferTotal;
    const percent = offset == null || !total ? null : Math.min(100, Math.floor(offset * 100 / total));
    const speed = item.transferSpeed > 0 ? ` · ${item.transferSpeed >= 1048576 ? (item.transferSpeed / 1048576).toFixed(1) + ' MB/s' : Math.max(1, Math.round(item.transferSpeed / 1024)) + ' KB/s'}` : '';
    const finalizing = item.file && offset === item.file.size;
    let label = claraOffline.disconnected && item.file ? '联网后上传' : '等待处理';
    if (error && !claraOffline.disconnected) label = error;
    else if (running && !item.file) label = item.transferPhase === 'saving' ? '正在保存素材…' : percent == null ? `导入中${speed}` : `导入中 ${percent}%${speed}`;
    else if (running && finalizing) label = '正在保存素材…';
    else if (running) label = percent == null ? '准备中…' : `上传中 ${percent}%${speed}`;
    status.textContent = label;
    status.title = label;
    progress.hidden = Boolean(error) || !running;
    if (percent == null || finalizing) progress.removeAttribute('value');
    else progress.value = percent;
    retry.hidden = !error || item.invalid;
  }
  function buildAttachment(item) {
    const card = document.createElement('div');
    card.className = 'attachment';
    card.setAttribute('role', 'group');
    card.setAttribute('aria-label', item.name);
    card.innerHTML = `<div class="attachment-preview">
      ${capsuleAttachmentPreview(item, previews)}
      <span class="attachment-video-mark" aria-label="视频"${item.kind === 'video' || item.file?.type.startsWith('video/') ? '' : ' hidden'}>▶</span>
      <button type="button" data-copy-toggle aria-label="选择 ${esc(item.name)}" aria-pressed="false" hidden><span aria-hidden="true"></span></button>
      <button type="button" class="attachment-preview-button" title="${esc(item.name)}" aria-label="预览 ${esc(item.name)}">${esc(item.name)}</button>
      <span class="attachment-cover" hidden>封面</span>
      <div class="attachment-overlay" hidden>
        <span class="attachment-status"></span><progress max="100" aria-label="素材进度"></progress>
        <button type="button" class="button" data-retry hidden>重试</button>
      </div>
      <button type="button" class="icon-button attachment-remove" aria-label="移除素材">${claraIcon('close')}</button>
    </div>
    <span class="attachment-drag-placeholder" aria-hidden="true">✥</span>`;
    const moveTo = target => {
      const from = draft.attachments.indexOf(item);
      const to = draft.attachments.indexOf(target);
      if (from < 0 || to < 0 || from === to) return;
      draft.attachments.splice(from, 1);
      draft.attachments.splice(to, 0, item);
      drawAttachments();
    };
    const tile = card.querySelector('.attachment-preview');
    if (item.id && !item.kind && !claraOffline.disconnected) {
      void fetch(api + endpoint('/media', item.id), {method:'HEAD'}).then(response => {
        if (response.ok && response.headers.get('content-type')?.startsWith('video/')) {
          card.querySelector('.attachment-video-mark').hidden = false;
        }
      }).catch(() => {});
    }
    let press, start, ghost, latestTouch, dragFrame, suppressPreview;
    function resetPress() {
      clearTimeout(press);
      if (dragFrame != null) cancelAnimationFrame(dragFrame);
      dragFrame = null;
      start = null;
      latestTouch = null;
      ghost?.remove();
      ghost = null;
      highlightAttachment(null);
      card.classList.remove('is-dragging');
    }
    function attachmentAt(touch) {
      const target = document.elementFromPoint(touch.clientX, touch.clientY)?.closest('.attachment');
      return target !== card && target?.parentElement === attachmentGrid ? target : null;
    }
    function paintDrag() {
      dragFrame = null;
      const touch = latestTouch;
      // Hit-test before changing styles so input events don't force a layout flush.
      const target = attachmentAt(touch);
      ghost.style.transform = `translate3d(${touch.clientX - start.clientX}px, ${touch.clientY - start.clientY}px, 0)`;
      highlightAttachment(target);
    }
    tile.addEventListener('touchstart', event => {
      resetPress();
      suppressPreview = false;
      if (event.touches.length !== 1 || event.target.closest('.attachment-remove, [data-retry], [data-copy-toggle]') ||
          copySelecting || saving || draft.attachments.length < 2) return;
      start = event.touches[0];
      press = setTimeout(() => {
        if (!card.isConnected || copySelecting || saving) return;
        const origin = tile.getBoundingClientRect();
        ghost = tile.cloneNode(true);
        ghost.classList.add('attachment-drag-preview');
        ghost.inert = true;
        ghost.setAttribute('aria-hidden', 'true');
        ghost.style.width = origin.width + 'px';
        ghost.style.height = origin.height + 'px';
        ghost.style.left = origin.left + 'px';
        ghost.style.top = origin.top + 'px';
        const originalVideo = tile.querySelector('video');
        if (originalVideo?.readyState >= 2) {
          const frame = document.createElement('canvas');
          frame.width = Math.round(origin.width);
          frame.height = Math.round(origin.height);
          const scale = Math.max(frame.width / originalVideo.videoWidth, frame.height / originalVideo.videoHeight);
          const width = originalVideo.videoWidth * scale;
          const height = originalVideo.videoHeight * scale;
          frame.getContext('2d')?.drawImage(originalVideo, (frame.width - width) / 2, (frame.height - height) / 2, width, height);
          ghost.querySelector('video').replaceWith(frame);
        }
        dialog.append(ghost);
        suppressPreview = true;
        card.classList.add('is-dragging');
      }, 400);
    }, {passive:true});
    tile.addEventListener('touchmove', event => {
      if (!start) return;
      const touch = event.touches[0];
      if (event.touches.length !== 1 || !event.cancelable) { resetPress(); return; }
      if (ghost) {
        event.preventDefault();
        latestTouch = touch;
        if (dragFrame == null) dragFrame = requestAnimationFrame(paintDrag);
      }
      else if (Math.hypot(touch.clientX - start.clientX, touch.clientY - start.clientY) > 8) resetPress();
    }, {passive:false});
    tile.addEventListener('touchend', event => {
      let target;
      if (ghost && !copySelecting && !saving) {
        if (event.cancelable) event.preventDefault();
        const touch = event.changedTouches[0];
        const node = attachmentAt(touch);
        target = [...cards].find(([, element]) => element === node)?.[0];
      }
      resetPress();
      if (target) moveTo(target);
    });
    tile.addEventListener('touchcancel', resetPress);
    tile.addEventListener('contextmenu', event => { if (start) event.preventDefault(); });
    const previewButton = card.querySelector('.attachment-preview-button');
    previewButton.onclick = event => {
      if (event.detail && suppressPreview) { suppressPreview = false; return; }
      if (item.id && !item.file) { showMedia(item.id, 0, item.name); return; }
      const src = previews.get(item) || item.previewUrl;
      if (!src) { showToast('此素材暂时无法预览'); return; }
      const viewer = showDialog(`<div class="page-heading"><h2>${esc(item.name)}</h2><form method="dialog"><button class="icon-button" aria-label="关闭">×</button></form></div><div class="media-view"></div>`, item.name, 'media-sheet capsule-viewer');
      const media = document.createElement(item.kind === 'video' ? 'video' : 'img');
      if (item.kind === 'video') {
        media.controls = true;
        media.playsInline = true;
        media.preload = 'metadata';
      } else media.alt = item.name;
      media.src = src;
      viewer.querySelector('.media-view').append(media);
    };
    card.draggable = true;
    card.addEventListener('dragstart', event => {
      if (copySelecting || saving || start) { event.preventDefault(); return; }
      event.dataTransfer.effectAllowed = 'move';
      event.dataTransfer.setData('text/plain', item.uploadId || item.id || 'attachment');
      card.classList.add('is-dragging');
    });
    card.addEventListener('dragend', resetPress);
    card.addEventListener('dragover', event => {
      const source = attachmentGrid.querySelector('.is-dragging');
      if (!source || source === card) return;
      event.preventDefault();
      event.dataTransfer.dropEffect = 'move';
      highlightAttachment(card);
    });
    card.addEventListener('dragleave', event => {
      if (!card.contains(event.relatedTarget) && dragTarget === card) highlightAttachment(null);
    });
    card.addEventListener('drop', event => {
      event.preventDefault();
      const dragged = [...cards.entries()].find(([, node]) => node.classList.contains('is-dragging'))?.[0];
      if (!dragged || dragged === item) return;
      const from = draft.attachments.indexOf(dragged);
      const to = draft.attachments.indexOf(item);
      if (from < 0 || to < 0) return;
      draft.attachments.splice(from, 1);
      draft.attachments.splice(to, 0, dragged);
      drawAttachments();
    });
    card.querySelector('[data-copy-toggle]').onclick = () => {
      if (!copySelecting || generating || !item.id) return;
      if (!selectedForCopy.delete(item.id) && selectedCopyIds().length < 4) selectedForCopy.add(item.id);
      updateCopyControls();
    };
    card.querySelector('img,video')?.addEventListener('error', event => {
      const preview = event.target;
      if (item.id && !item.file && !claraOffline.disconnected) {
        preview.onerror = () => { preview.hidden = true; };
        preview.src = api + endpoint('/media', item.id);
      } else {
        preview.hidden = true;
      }
    }, {once:true});
    card.querySelector('[data-retry]').onclick = () => {
      delete item.error;
      updateAttachment(item);
      processAttachments();
    };
    previewButton.setAttribute('aria-keyshortcuts', 'Alt+ArrowLeft Alt+ArrowRight');
    previewButton.onkeydown = event => {
      if (copySelecting || saving || !event.altKey || !['ArrowLeft','ArrowRight'].includes(event.key)) return;
      event.preventDefault();
      const index = draft.attachments.indexOf(item) + (event.key === 'ArrowLeft' ? -1 : 1);
      moveTo(draft.attachments[index]);
      previewButton.focus({preventScroll:true});
    };
    card.querySelector('.attachment-remove').onclick = () => {
      draft.attachments.splice(draft.attachments.indexOf(item), 1);
      selectedForCopy.delete(item.id);
      active.get(item)?.abort();
      card.remove();
      cards.delete(item);
      if (previews.has(item)) URL.revokeObjectURL(previews.get(item));
      previews.delete(item);
      drawAttachments();
      processAttachments();
    };
    return card;
  }
  function drawAttachments() {
    draft.attachments.forEach((item, index) => {
      let card = cards.get(item);
      if (!card) {
        card = buildAttachment(item);
        cards.set(item, card);
      }
      card.querySelector('.attachment-remove').setAttribute('aria-label', '移除素材 ' + (index + 1));
      const next = attachmentGrid.children[index] || null;
      if (next !== card) attachmentGrid.insertBefore(card, next);
      updateAttachment(item);
    });
    updateSubmit();
    storeDraft();
  }
  async function processAttachment(item, controller) {
    const {signal} = controller;
    try {
      let result;
      if (item.file) {
        result = await uploadCapsuleAttachment(item, signal, offset => {
          if (signal.aborted || !dialog.open) return;
          const now = performance.now();
          if (item.lastProgressAt != null && offset > item.offset) item.transferSpeed = (offset - item.offset) * 1000 / Math.max(1, now - item.lastProgressAt);
          item.lastProgressAt = now;
          item.offset = offset;
          updateAttachment(item);
        }, actor);
      } else {
        result = await importCapsuleSource(item, signal, progress => {
          item.offset = progress.receivedBytes;
          item.transferTotal = progress.totalBytes;
          item.transferSpeed = progress.bytesPerSecond;
          item.transferPhase = progress.phase;
          if (!signal.aborted && dialog.open) updateAttachment(item);
        });
        if (!result?.id) throw Error('素材未导入');
      }
      if (signal.aborted || !dialog.open) return;
      item.id = result.id;
      storeDraft();
      const preview = cards.get(item)?.querySelector('.attachment-preview');
      if (preview && !item.file && !item.previewUrl && item.kind !== 'video') {
        const image = document.createElement('img');
        image.alt = '';
        image.loading = 'lazy';
        image.onerror = () => { image.hidden = true; };
        image.src = api + endpoint('/media', item.id);
        preview.insertBefore(image, preview.querySelector('.attachment-overlay'));
      }
    } catch (error) {
      if (!signal.aborted && dialog.open) item.error = error.message || '素材处理失败';
    } finally {
      active.delete(item);
      if (dialog.open) {
        updateAttachment(item);
        processAttachments();
        updateSubmit();
      }
    }
  }
  function processAttachments() {
    if (!dialog.open || claraOffline.disconnected) return;
    while (active.size < 2) {
      const item = draft.attachments.find(candidate => !candidate.id && !candidate.error && !active.has(candidate));
      if (!item) return;
      const controller = new AbortController();
      active.set(item, controller);
      updateAttachment(item);
      void processAttachment(item, controller);
    }
  }
  drawAttachments();
  processAttachments();
  async function closeWithDraft() {
    if (!canClose()) return;
    storeDraft();
    const persisted = await persistDraft();
    if (dialog.open) {
      dialog.close();
      if (!persisted && (draft.title || draft.body || draft.attachments.length)) {
        showToast(control('draft-feedback').textContent || '草稿仅保留在当前页面，请在刷新前保存。');
      }
    }
  }
  dialog.querySelector('.page-heading button').onclick = form.querySelector('[data-cancel]').onclick = closeWithDraft;
  dialog.addEventListener('cancel', event => {
    event.preventDefault();
    void closeWithDraft();
  });
  dialog.addEventListener('close', () => {
    for (const controller of active.values()) controller.abort();
    for (const preview of previews.values()) URL.revokeObjectURL(preview);
    previews.clear();
    window.removeEventListener('clara-connectivity', reflectConnection);
    clearTimeout(draftTimer);
    if (!saved && state.user === user) { storeDraft(); void persistDraft(); }
  }, {once:true});
  function reflectConnection() {
    if (claraOffline.disconnected) {
      for (const controller of active.values()) controller.abort();
    } else {
      for (const item of draft.attachments) {
        if (!item.id && item.file && !item.invalid) delete item.error;
      }
      processAttachments();
      void loadShareOptions();
    }
    drawAttachments();
  }
  window.addEventListener('clara-connectivity', reflectConnection);
  function addLocalAttachments(files) {
    if (saving || copySelecting) return;
    const free = 30 - draft.attachments.length;
    for (const file of files.slice(0, free)) {
      const error = !file.size ? '空文件无法上传' : file.size > 256 * 1024 ** 2 ? '文件超过 256 MiB' : '';
      const kind = file.type.startsWith('video/') || /\.(mp4|mov|webm|mkv|m4v|avi|3gp|mpeg|mpg|mts|m2ts)$/i.test(file.name)
        ? 'video' : 'image';
      draft.attachments.push({file, kind, name: file.name, uploadId: 'web-' + clientID(), error, invalid: Boolean(error)});
    }
    if (files.length > free) showToast('每个胶囊最多添加 30 个素材');
    drawAttachments();
    storeDraft();
    processAttachments();
  }
  upload.onchange = () => {
    addLocalAttachments([...upload.files]);
    upload.value = '';
  };
  dialog.addEventListener('dragover', event => {
    if (event.dataTransfer.types.includes('Files')) event.preventDefault();
  });
  dialog.addEventListener('drop', event => {
    if (!event.dataTransfer.files.length) return;
    event.preventDefault();
    addLocalAttachments([...event.dataTransfer.files]);
  });
  form.querySelector('[data-pick]').onclick = async event => {
    const remaining = 30 - draft.attachments.length;
    if (!remaining) { showToast('每个胶囊最多添加 30 个素材'); return; }
    if (claraOffline.disconnected) { upload.click(); return; }
    const button = event.currentTarget;
    button.disabled = true;
    picking = true;
    updateSubmit();
    try {
      await pickCapsuleSource({
        timelineId, localInput: upload, request: req, maxItems: remaining, initialDate: field('eventDate').value,
        onImport(items) {
          if (!dialog.open) return;
          draft.attachments.push(...items);
          drawAttachments();
          storeDraft();
          processAttachments();
        },
      });
    } catch (error) { errorText.textContent = error.message; }
    finally { picking = false; button.disabled = false; updateSubmit(); }
  };
  control('copy').onclick = () => {
    if (draft.attachments.some(item => item.id)) showCopySelection(true);
    else requestCopy([]);
  };
  control('copy-back').onclick = () => showCopySelection(false);
  control('copy-generate').onclick = () => requestCopy(selectedCopyIds());
  control('copy-only-text').onclick = () => requestCopy([]);
  control('copy-again').onclick = () => requestCopy(lastCopyMedia.filter(id => draft.attachments.some(item => item.id === id)));
  control('copy-adjust').onclick = () => showCopySelection(true);
  control('copy-dismiss').onclick = () => {
    copyPreview = '';
    updateCopyControls();
    control('copy').focus({preventScroll: true});
  };
  control('copy-adopt').onclick = () => {
    field('body').value = copyPreview.slice(0, 3000);
    copyPreview = '';
    selectedForCopy.clear();
    storeDraft();
    updateCopyControls();
    field('body').focus({preventScroll: true});
  };
  form.addEventListener('input', () => {
    storeDraft();
    if (draft.attachments.every(item => !item.file)) void persistDraft();
    updateSubmit();
  });

  async function requestCopy(mediaIds) {
    if (generating) return;
    if (claraOffline.disconnected) { showCopyFeedback('联网后可生成文案。'); return; }
    const context = copyText();
    if (!context && !mediaIds.length) {
      showCopyFeedback('请填写标题、正文或等待附件添加完成。');
      return;
    }
    generating = true;
    updateSubmit();
    showCopyFeedback('');
    try {
      const task = await req('/ai/copy/tasks', json('POST', {context, mediaIds}));
      if (!task.id) throw Error('AI 任务未返回编号');
      for (let attempt = 0; attempt < 120 && dialog.open; attempt++) {
        await new Promise(resolve => setTimeout(resolve, 1000));
        if (!dialog.open) return;
        const status = await req(endpoint('/ai/copy/tasks', task.id));
        if (status.status === 'succeeded') {
          if (!status.result?.text?.trim()) throw Error('AI 任务未返回文案');
          if (!dialog.open) return;
          copyPreview = status.result.text;
          lastCopyMedia = mediaIds;
          showCopySelection(false);
          return;
        }
        if (['failed','cancelled'].includes(status.status)) throw Error(status.error || 'AI 文案任务未完成');
      }
      if (dialog.open) throw Error('AI 文案仍在处理中，可稍后重试');
    } catch (error) { showCopyFeedback(error.message); }
    finally { generating = false; updateSubmit(); }
  }
  form.onsubmit = async event => {
    event.preventDefault();
    if (submit.disabled) return;
    storeDraft();
    if (!draft.title.trim()) { errorText.textContent = '请输入标题'; return; }
    if (!validCapsuleDate(draft.eventDate)) { errorText.textContent = '请选择有效的发生日期'; return; }
    saving = true;
    showRecentLocations(false);
    errorText.textContent = '';
    const editable = [...form.querySelectorAll('input,textarea,select,button')].filter(node => !node.disabled);
    editable.forEach(node => { node.disabled = true; });
    submit.textContent = '正在保存…';
    try {
      const base = draft.base ?? capsule;
      const payload = JSON.stringify({id: draft.id, timelineId, title: draft.title.trim(), body: draft.body,
        eventDate: draft.eventDate, milestone: draft.milestone, visibility: draft.visibility, location:draft.location,
        mediaIds: draft.attachments.map(item => item.id).filter(Boolean)});
      if (payload !== draft.lastPayload || !draft.operationKey) {
        draft.operationKey = 'web-' + clientID();
        draft.lastPayload = payload;
      }
      const op = {operationId: draft.operationKey, kind:base?.deleted ? 'edit_deleted_capsule' : 'save_capsule',
        timelineId, capsuleId:draft.id, baseVersion:base?.version || 0, clearLocation:Boolean(base?.location && !draft.location), capsule:JSON.parse(payload)};
      const collectionId = !claraOffline.disconnected && op.capsule.visibility !== 'private' && !base?.deleted ? shareCollection.value : '';
      await persistDraft();
      let savedResult;
      let queued = false;
      try {
        if (claraOffline.disconnected) throw Object.assign(Error('当前离线'), {network:true});
        savedResult = await req('/sync/operations', {...json('POST', op), headers:actor});
      } catch (error) {
        if ((!error.network && !error.data?.current) || !claraOffline.canQueue(timelineId, Boolean(error.data?.current)) || state.user !== user) throw error;
        if (error.network) claraOffline.setDisconnected(true);
        await claraOffline.queue(op, {base, attachments:draft.attachments, draftKey:key, shareId:collectionId,
          conflict:error.data?.current ? {remote:error.data.current, message:error.message} : undefined});
        queued = true;
      }
      saved = true;
      clearTimeout(draftTimer);
      if (state.user !== user) return;
      capsuleDrafts.delete(key);
      if (!queued) await claraOffline.removeDraft(key);
      dialog.close();
      if (queued) {
        showToast(collectionId ? '修改已保存在此设备，联网保存后将加入所选合集' : '修改已保存在此设备，可在离线与同步中查看进度');
        await load();
        return;
      }
      if (collectionId) {
        try {
          await req(endpoint('/shares', collectionId), {...json('PATCH', {addCapsuleIds: [savedResult.capsuleId || draft.id], requireActive:true}), headers:actor});
          showToast((capsule ? '已保存' : '胶囊已发布') + '，已加入分享合集');
        } catch (appendError) {
          showAppendRetry(savedResult.capsuleId || draft.id, collectionId, appendError.message, actor);
        }
      } else {
        showToast(capsule ? '已保存' : '胶囊已发布');
      }
      try { await load(); } catch (error) { showToast(error.message); }
    } catch (error) { errorText.textContent = error.message; }
    finally {
      saving = false;
      editable.forEach(node => { node.disabled = false; });
      submit.textContent = capsule ? '保存修改' : '发布胶囊';
      updateSubmit();
    }
  };
}

function scrollToCapsuleComments(commentId = '') {
  const section = page.querySelector('[data-discussion]');
  if (!section) return;
  const comment = commentId && [...section.querySelectorAll('[data-comment-id]')]
    .find(node => node.dataset.commentId === commentId);
  const heading = section.querySelector('[data-comment-heading]');
  (comment || heading)?.focus({preventScroll:true});
  (comment || section).scrollIntoView({block:'start'});
}

function focusCapsuleComment(trigger) {
  const section = page.querySelector('[data-discussion]');
  const form = section?.querySelector('.comment-compose');
  if (!form) { section?.scrollIntoView({block:'start'}); return; }
  if (!matchMedia('(max-width: 767px)').matches) {
    form.querySelector('[data-comment-body]').focus();
    return;
  }
  if (document.querySelector('.comment-composer-sheet[open]')) return;
  const modal = showDialog('<div class="page-heading"><h2>写评论</h2><form method="dialog"><button class="icon-button" aria-label="关闭">×</button></form></div>', '写评论', 'comment-composer-sheet');
  const anchor = document.createComment('comment composer');
  form.before(anchor);
  modal.append(form);
  const viewport = window.visualViewport;
  function positionComposer() {
    if (!viewport || !modal.open) return;
    // Mobile keyboards can shrink the visible viewport without moving fixed elements.
    const coveredBottom = document.documentElement.clientHeight - viewport.offsetTop - viewport.height;
    modal.style.bottom = `${Math.max(0, coveredBottom)}px`;
    modal.style.maxHeight = `min(90dvh, ${viewport.height}px)`;
  }
  viewport?.addEventListener('resize', positionComposer);
  viewport?.addEventListener('scroll', positionComposer);
  positionComposer();
  modal.addEventListener('close', () => {
    viewport?.removeEventListener('resize', positionComposer);
    viewport?.removeEventListener('scroll', positionComposer);
    if (anchor.isConnected && form.isConnected === false) anchor.replaceWith(form);
    if (trigger?.isConnected) trigger.focus({preventScroll:true});
  }, {once:true});
  form.querySelector('[data-comment-body]').focus({preventScroll:true});
}

function stickerImageURL(id, version) {
  return api + endpoint('/stickers', id) + '/' + Number(version) + '/image';
}

function stickerImage(id, version, alt) {
  return `<img src="${stickerImageURL(id, version)}" alt="${esc(alt || '贴纸')}" loading="lazy">`;
}

async function mountCapsuleComments(capsule, section, {showComments, commentId}) {
  const path = endpoint('/capsules', capsule.id);
  section.innerHTML = `<h2 data-comment-heading tabindex="-1">评论</h2><p role="status">正在加载评论…</p>`;
  let data;
  try { data = await req(path + '/comments'); }
  catch (error) {
    if (!section.isConnected) return;
    section.innerHTML = `<h2>评论</h2><p role="alert">${esc(error.message)}</p><button type="button" class="button secondary">重试</button>`;
    section.querySelector('button').onclick = () => mountCapsuleComments(capsule, section, {showComments, commentId});
    return;
  }
  if (!section.isConnected) return;
  const comments = data.items || [];
  section.innerHTML = `<h2 data-comment-heading tabindex="-1">评论 <span class="muted">${comments.length}</span></h2>
    <form class="comment-compose">
      <div data-reply-target hidden><span></span><button type="button" class="text-button" data-reply-clear>取消回复</button></div>
      <textarea data-comment-body name="body" aria-label="写评论" rows="2" maxlength="1000" placeholder="写下你的回应…"></textarea>
      <div data-comment-selection class="comment-selection"></div><div data-comment-tools hidden></div>
      <div class="actions">
        <button type="button" class="text-button" data-comment-mention ${capsule.visibility === 'private' ? 'hidden' : ''}>@ 成员</button>
        <label class="text-button comment-file">${claraIcon('image')} 图片<input type="file" accept="image/*" multiple aria-label="添加评论图片"></label>
        <button type="button" class="text-button" data-comment-stickers aria-expanded="false">表情</button>
        <button class="button" type="submit">发送</button>
      </div><p class="muted" role="status" hidden></p>
    </form><div data-comment-items></div>`;
  const form = section.querySelector('form');
  const input = form.elements.namedItem('body');
  const tools = form.querySelector('[data-comment-tools]');
  const selection = form.querySelector('[data-comment-selection]');
  const replyTarget = form.querySelector('[data-reply-target]');
  const status = form.querySelector('[role=status]');
  const attachments = [];
  const mentions = new Map();
  const draftController = new AbortController();
  const stickerTool = form.querySelector('[data-comment-stickers]');
  let parentId = '', sticker, openTool, sending = false;
  let stickerLoad = 0;
  let selectedStickerCollection;
  const showStatus = message => { status.textContent = message; status.hidden = !message; };
  const button = (label, action) => {
    const el = document.createElement('button');
    el.type = 'button'; el.className = 'text-button'; el.textContent = label; el.onclick = action;
    return el;
  };

  function drawSelection() {
    selection.replaceChildren();
    if (sticker) {
      const remove = button('', () => { sticker = null; drawSelection(); });
      remove.setAttribute('aria-label', '移除贴纸');
      remove.innerHTML = stickerImage(sticker.id, sticker.version, sticker.name) + ' ×';
      selection.append(remove);
    }
    for (const attachment of attachments) {
      selection.append(button(attachment.file.name + ' ×', () => {
        attachments.splice(attachments.indexOf(attachment), 1);
        drawSelection();
      }));
    }
  }

  form.querySelector('input[type=file]').onchange = event => {
    const files = [...event.target.files];
    for (const file of files.slice(0, 9 - attachments.length)) {
      if (file.size > 0 && file.size <= 256 * 1024 ** 2) attachments.push({file, uploadId:'web-' + clientID()});
    }
    showStatus(files.length && !attachments.length ? '请选择可上传的图片' : '');
    event.target.value = '';
    drawSelection();
  };
  form.querySelector('[data-reply-clear]').onclick = () => { parentId = ''; replyTarget.hidden = true; };

  function toggleTool(kind) {
    tools.hidden = openTool === kind;
    openTool = tools.hidden ? null : kind;
    tools.replaceChildren();
    stickerTool.setAttribute('aria-expanded', String(openTool === 'stickers'));
    return !tools.hidden;
  }

  form.querySelector('[data-comment-mention]').onclick = async () => {
    if (!toggleTool('mention')) return;
    tools.textContent = '正在加载成员…';
    try {
      const response = await req(path + '/mention-members');
      if (openTool !== 'mention' || !section.isConnected) return;
      tools.replaceChildren();
      const members = Array.isArray(response) ? response : response.items || [];
      for (const member of members) {
        tools.append(button(member.name, () => {
          if (!mentions.has(member.id) && mentions.size >= 30) { showStatus('最多可提及 30 位成员'); return; }
          const mention = '@' + member.name;
          const start = input.selectionStart;
          const text = (start && !/\s/.test(input.value[start - 1]) ? ' ' : '') + mention + ' ';
          if (input.value.length - (input.selectionEnd - start) + text.length > input.maxLength) { showStatus('评论最多 1000 字'); return; }
          input.setRangeText(text, start, input.selectionEnd, 'end');
          mentions.set(member.id, mention);
          toggleTool('mention');
          input.focus();
        }));
      }
      if (!members.length) tools.textContent = '没有可提及的成员';
    } catch (error) { if (openTool === 'mention') tools.textContent = error.message; }
  };

  stickerTool.onclick = async () => {
    if (!toggleTool('stickers')) return;
    const load = ++stickerLoad;
    const stillOpen = () => load === stickerLoad && openTool === 'stickers' && form.isConnected;
    tools.textContent = '正在加载表情…';
    try {
      const {packs = [], recent: recentItems = []} = await req('/stickers', {cache:'no-store'});
      if (!stillOpen()) return;
      tools.replaceChildren();
      const collections = packs.filter(pack => pack.enabled && pack.stickers.length);
      const available = new Map(collections.flatMap(pack => pack.stickers).map(item => [item.id, item]));
      if (sticker && !available.has(sticker.id)) {
        sticker = null;
        drawSelection();
      }
      const recent = recentItems.map(item => available.get(item.id)).filter(Boolean);
      const groups = document.createElement('div');
      groups.className = 'comment-sticker-packs';
      groups.setAttribute('role', 'group');
      groups.setAttribute('aria-label', '表情集合');
      const tiles = document.createElement('div');
      tiles.className = 'comment-sticker-grid';
      const showPack = (selected, stickers, emptyLabel) => {
        selectedStickerCollection = selected.dataset.collection;
        for (const entry of groups.children) entry.setAttribute('aria-pressed', String(entry === selected));
        tiles.replaceChildren(...stickers.map(item => {
          const tile = button('', () => {
            sticker = item;
            toggleTool('stickers');
            drawSelection();
            stickerTool.focus();
          });
          const label = item.altText || item.name;
          tile.setAttribute('aria-label', label);
          tile.title = item.name;
          tile.innerHTML = stickerImage(item.id, item.version, label);
          return tile;
        }));
        if (!stickers.length) {
          const empty = document.createElement('p');
          empty.className = 'muted';
          empty.textContent = emptyLabel;
          tiles.append(empty);
        }
      };
      const recentTab = button('最近使用', () => showPack(recentTab, recent, '发送过的表情会出现在这里'));
      recentTab.dataset.collection = '';
      groups.append(recentTab);
      for (const {id, name, stickers} of collections) {
        const tab = button(name, () => showPack(tab, stickers, '这个集合还没有可用表情'));
        tab.dataset.collection = id;
        groups.append(tab);
      }
      tools.append(groups, tiles);
      const previous = [...groups.children].find(tab => tab.dataset.collection === selectedStickerCollection);
      const initial = previous || (recent.length ? recentTab : groups.children[1] || recentTab);
      if (!collections.length) showPack(recentTab, [], '暂无可用表情');
      else initial.click();
    } catch (error) {
      if (stillOpen()) tools.replaceChildren(document.createTextNode(error.message), button('重试', () => {
        toggleTool('stickers');
        stickerTool.click();
      }));
    }
  };

  const byId = new Map(comments.map(comment => [comment.id, comment]));
  function threadRoot(comment) {
    let root = comment;
    for (let hops = 0; root.parentId && byId.has(root.parentId) && hops < comments.length; hops++) {
      root = byId.get(root.parentId);
    }
    return root.id;
  }
  const threads = new Map();
  for (const comment of comments) {
    const root = threadRoot(comment);
    if (!threads.has(root)) threads.set(root, []);
    threads.get(root).push(comment);
  }
  const row = comment => `<article class="comment-row" data-comment-id="${esc(comment.id)}" tabindex="-1">
    <span class="comment-avatar">${claraIcon('user')}${comment.avatarVersion ? `<img src="${api + path + endpoint('/comment-avatars', comment.userId)}?v=${encodeURIComponent(comment.avatarVersion)}" alt="" loading="lazy" onerror="this.hidden=true">` : ''}</span>
    <div class="comment-content"><strong>${esc(comment.userName)}</strong>${comment.parentId && byId.has(comment.parentId) ? ` <small class="muted">回复 ${esc(byId.get(comment.parentId).userName)}</small>` : ''}
      ${comment.body ? `<p class="capsule-text">${esc(comment.body)}</p>` : ''}
      ${comment.stickerId ? `<button type="button" class="comment-sticker" aria-label="查看表情 ${esc(comment.stickerAlt || '')}">${stickerImage(comment.stickerId, comment.stickerVersion, '')}</button>` : ''}
      ${mediaTiles(comment.mediaIds, {label:'评论图片'})}
      <div class="actions"><time class="muted">${esc(new Date(comment.createdAt).toLocaleString('zh-CN'))}</time>
        <button type="button" class="text-button" data-reply>回复</button>${comment.canDelete ? '<button type="button" class="text-button danger-text" data-delete>删除</button>' : ''}</div>
    </div></article>`;
  section.querySelector('[data-comment-items]').innerHTML = [...threads].map(([root, thread]) => {
    const main = byId.get(root);
    const replies = thread.filter(comment => comment.id !== root);
    return `<div class="comment-thread">${row(main)}${replies.length ? `<details class="comment-replies" ${replies.some(comment => comment.id === commentId) ? 'open' : ''}><summary>查看 ${replies.length} 条回复</summary>${replies.map(row).join('')}</details>` : ''}</div>`;
  }).join('') || '<p class="empty">还没有评论</p>';
  for (const article of section.querySelectorAll('[data-comment-id]')) {
    const comment = byId.get(article.dataset.commentId);
    const stickerButton = article.querySelector('.comment-sticker');
    if (stickerButton) stickerButton.onclick = () => showMedia({
      stickerId:comment.stickerId, version:comment.stickerVersion, alt:comment.stickerAlt,
    }, 0, '评论表情');
    article.querySelector('[data-reply]').onclick = () => {
      parentId = comment.id;
      replyTarget.querySelector('span').textContent = '回复 ' + comment.userName;
      replyTarget.hidden = false;
      focusCapsuleComment(article.querySelector('[data-reply]'));
    };
    const remove = article.querySelector('[data-delete]');
    if (remove) remove.onclick = async () => {
      if (!await askConfirm('删除这条评论？', '删除后无法恢复。', '删除评论', true)) return;
      remove.disabled = true;
      try { await req(path + endpoint('/comments', comment.id), {method:'DELETE'}); await refresh(); }
      catch (error) { showToast(error.message); }
      finally { remove.disabled = false; }
    };
  }

  async function refresh() {
    if (!section.isConnected) return;
    await mountCapsuleComments(capsule, section, {});
    if (!section.isConnected) return;
    const latest = await req(path);
    cacheCapsule(latest);
    page.querySelector('.capsule-comment-count span').textContent = latest.comments;
  }

  form.onsubmit = async event => {
    event.preventDefault();
    if (sending) return;
    const body = input.value.trim();
    if (!body && !sticker && !attachments.length) { showStatus('请输入评论，或添加图片、贴纸'); return; }
    const payload = {
      body, parentId, stickerId:sticker?.id || '', stickerVersion:sticker?.version || 0,
      mentionIds:[...mentions].filter(([, label]) => (body + ' ').includes(label + ' ')).map(([id]) => id),
      mediaIds:[],
    };
    const controls = [...form.querySelectorAll('button,input,textarea')].filter(element => !element.disabled);
    controls.forEach(control => { control.disabled = true; });
    sending = true;
    try {
      for (const [index, item] of attachments.entries()) {
        showStatus(`正在上传第 ${index + 1} / ${attachments.length} 张图片…`);
        // Keep completed IDs for retrying a failed send.
        item.result ??= await uploadCapsuleAttachment(item, draftController.signal, () => {
          if (!section.isConnected) draftController.abort();
        });
        payload.mediaIds.push(item.result.id);
      }
      if (!section.isConnected) return;
      showStatus('正在发送…');
      const posted = await req(path + '/comments', json('POST', payload));
      form.closest('dialog')?.close();
      await refresh();
      const target = [...section.querySelectorAll('[data-comment-id]')].find(node => node.dataset.commentId === posted?.id);
      if (target) {
        if (target.closest('details')) target.closest('details').open = true;
        target.focus({preventScroll:true});
        target.scrollIntoView({block:'nearest'});
      }
    } catch (error) { if (form.isConnected) showStatus(error.message); }
    finally {
      sending = false;
      controls.forEach(control => { control.disabled = false; });
    }
  };
  if (showComments) scrollToCapsuleComments(commentId);
}

function showMedia(media, initialIndex = 0, label = '素材') {
  const items = Array.isArray(media) ? media : [media];
  if (!items.length) return;
  let index = initialIndex;
  const title = '查看' + label;
  const dialog = showDialog(`<div class="page-heading"><h2 data-media-count>${esc(title)}</h2>
    <form method="dialog"><button class="icon-button" aria-label="关闭">${claraIcon('close')}</button></form></div>
    <div class="media-view"></div><p role="status" class="muted"></p><div class="actions media-actions"><a class="button secondary" data-download download hidden>下载原件</a><button class="button secondary" type="button" data-media-retry hidden>重试</button></div>
    ${items.length > 1 ? `<div class="actions gallery-controls"><button type="button" class="button secondary" data-prev>上一项</button><button type="button" class="button secondary" data-next>下一项</button></div>` : ''}`, title, 'media-sheet capsule-viewer');
  const status = dialog.querySelector('[role=status]');
  const download = dialog.querySelector('[data-download]');
  const retry = dialog.querySelector('[data-media-retry]');
  retry.onclick = () => void render();
  const content = dialog.querySelector('.media-view');
  const previous = dialog.querySelector('[data-prev]');
  const next = dialog.querySelector('[data-next]');
  let abort, hls, touch;

  function move(delta) {
    if (index + delta < 0 || index + delta >= items.length) return;
    index += delta;
    void render();
  }

  function stop() {
    abort?.abort();
    hls?.destroy();
    hls = null;
    const video = content.querySelector('video');
    if (video) {
      video.pause();
      video.removeAttribute('src');
      video.load();
    }
  }

  if (previous) previous.onclick = () => move(-1);
  if (next) next.onclick = () => move(1);
  dialog.addEventListener('keydown', event => {
    if (event.target.closest('video') || !['ArrowLeft','ArrowRight'].includes(event.key)) return;
    event.preventDefault();
    move(event.key === 'ArrowLeft' ? -1 : 1);
  });
  content.addEventListener('touchstart', event => {
    const point = event.touches[0];
    const video = event.target.closest('video');
    const overControls = video && point.clientY >= video.getBoundingClientRect().bottom - 54;
    touch = event.touches.length === 1 && !overControls ? point : null;
  }, {passive:true});
  content.addEventListener('touchcancel', () => { touch = null; }, {passive:true});
  content.addEventListener('touchend', event => {
    if (!touch) return;
    const end = event.changedTouches[0];
    const dx = end.clientX - touch.clientX;
    if (Math.abs(dx) > 45 && Math.abs(dx) > Math.abs(end.clientY - touch.clientY)) move(dx < 0 ? 1 : -1);
    touch = null;
  }, {passive:true});
  dialog.addEventListener('close', stop, {once:true});

  function fail(message) {
    status.textContent = message;
    retry.hidden = false;
  }

  function renderImage(src, alt, signal, placeholder) {
    const image = document.createElement('img');
    image.alt = alt;
    if (placeholder) image.hidden = true;
    image.onload = () => {
      if (signal.aborted) return;
      placeholder?.remove();
      image.hidden = false;
      status.textContent = '';
    };
    image.onerror = () => { if (!signal.aborted) fail('图片加载失败'); };
    image.src = src;
    content.append(image);
  }

  async function render() {
    stop();
    abort = new AbortController();
    const {signal} = abort;
    const item = items[index];
    dialog.querySelector('[data-media-count]').textContent = items.length > 1 ? `${index + 1} / ${items.length}` : title;
    if (previous) previous.disabled = index === 0;
    if (next) next.disabled = index === items.length - 1;
    content.replaceChildren();
    download.hidden = true;
    retry.hidden = true;
    status.textContent = '正在加载' + label + '…';
    if (item?.stickerId) {
      renderImage(stickerImageURL(item.stickerId, item.version), item.alt || '评论表情', signal);
      return;
    }
    const path = endpoint('/media', item);
    const thumbnail = mediaThumbnailURL(item);
    let placeholder;
    if (thumbnail) {
      placeholder = document.createElement('img');
      placeholder.alt = '素材缩略图';
      placeholder.src = thumbnail;
      placeholder.onerror = () => { placeholder.hidden = true; };
      content.append(placeholder);
    }
    if (claraOffline.disconnected) {
      status.textContent = thumbnail ? '当前仅显示已下载的缩略图，联网后可查看原件。' : '此素材尚未下载，联网后可查看。';
      return;
    }
    try {
      const response = await fetch(api + path, {method:'HEAD', signal});
      if (signal.aborted) return;
      if (!response.ok) throw Error('无法查看该素材');
      const type = response.headers.get('content-type') || '';
      download.href = api + path + '?download=1';
      download.hidden = false;
      if (type.startsWith('image/')) {
        renderImage(api + path, label === '素材' ? '胶囊图片' : label, signal, placeholder);
        return;
      }
      if (!type.startsWith('video/') && type !== 'application/octet-stream') throw Error('当前浏览器无法预览此素材');
      const video = document.createElement('video');
      video.controls = true;
      video.playsInline = true;
      video.preload = 'metadata';
      status.textContent = '正在准备视频…';
      video.poster = api + path + '/poster';
      placeholder?.remove();
      content.append(video);
      let usingOriginal = false;
      function playOriginal() {
        if (signal.aborted || usingOriginal) return;
        usingOriginal = true;
        video.onerror = null;
        hls?.destroy();
        hls = null;
        video.onerror = () => {
          if (!signal.aborted) fail('当前浏览器无法播放此视频，可下载原件或重试');
        };
        video.src = api + path;
        status.textContent = '正在尝试播放原视频…';
        void video.play().catch(() => {});
      }
      video.oncanplay = () => { if (!signal.aborted) status.textContent = ''; };
      const nativeHls = video.canPlayType('application/vnd.apple.mpegurl');
      if (!nativeHls && !window.Hls?.isSupported()) {
        playOriginal();
        return;
      }
      try {
        let playback = await req(path + '/playback', {method:'POST', signal});
        for (let attempt = 0; attempt < 30 && playback.status !== 'ready' && playback.status !== 'failed'; attempt++) {
          status.textContent = '正在生成视频预览…';
          await new Promise(resolve => setTimeout(resolve, 2000));
          if (signal.aborted) return;
          playback = await req(path + '/playback', {signal});
        }
        if (signal.aborted) return;
        if (playback.status !== 'ready' || !playback.mediaUrl) {
          playOriginal();
          return;
        }
        video.onerror = playOriginal;
        if (nativeHls) video.src = playback.mediaUrl;
        else {
          hls = new Hls({startLevel:0});
          hls.on(Hls.Events.ERROR, (_type, data) => { if (data.fatal) playOriginal(); });
          hls.loadSource(playback.mediaUrl);
          hls.attachMedia(video);
        }
        void video.play().catch(() => {});
      } catch {
        playOriginal();
      }
    } catch (error) { if (!signal.aborted) fail(error.message); }
  }
  void render();
}
