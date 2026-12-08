(() => {
  const roleNames = { owner: '所有者', editor: '编辑者', viewer: '查看者' };
  const date = new Intl.DateTimeFormat('zh-CN', { dateStyle: 'long' });
  let activeDialog;

  function row(action, title, { icon, subtitle, danger = false, arrow = true } = {}) {
    return `<button type="button" class="timeline-row${danger ? ' danger-text' : ''}" data-action="${esc(action)}">
      ${icon ? claraIcon(icon) : ''}
      <span class="timeline-row-label"><span>${esc(title)}</span>${subtitle ? `<small>${esc(subtitle)}</small>` : ''}</span>
      ${arrow ? claraIcon('chevron') : ''}
    </button>`;
  }

  function button(action, title, className = 'button secondary') {
    return `<button class="${className}" type="button" data-action="${esc(action)}">${esc(title)}</button>`;
  }

  function iconButton(action, name, label) {
    return `<button class="timeline-icon-button" type="button" data-action="${esc(action)}" aria-label="${esc(label)}" title="${esc(label)}">${claraIcon(name)}</button>`;
  }

  async function copy(text) {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
      return;
    }
    const input = document.createElement('textarea');
    input.className = 'timeline-copy-buffer';
    input.value = text;
    activeDialog.append(input);
    input.select();
    try {
      if (!document.execCommand('copy')) throw Error('无法自动复制，请选中口令后手动复制。');
    } finally {
      input.remove();
    }
  }

  function openDialog(firstPage, id) {
    if (activeDialog?.open) return;
    const trigger = document.activeElement;
    const triggerId = trigger?.id;
    const dialog = document.createElement('dialog');
    activeDialog = dialog;
    dialog.className = 'clara-sheet timeline-management';
    dialog.setAttribute('aria-labelledby', 'timeline-sheet-title');
    const pages = [{ type: firstPage, id }];
    let busy = false;
    let error = '';
    let focusedAction;
    const page = () => pages.at(-1);
    const findTimeline = id => state.timelines.find(item => item.id === id);
    const displayRole = role => roleNames[role] || '成员';
    const owner = () => findTimeline(page().id)?.role === 'owner';
    const path = () => `/timelines/${encodeURIComponent(page().id)}`;
    const write = (url, method, body) => req(url, {
      method,
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    const invitationsPath = () => `/invitations?timelineId=${encodeURIComponent(page().id)}`;
    const memberPath = member => `${path()}/members/${encodeURIComponent(member.id)}`;

    function timelineList() {
      const rows = state.timelines.map(item => {
        const start = new Date(`${item.startDate}T00:00:00`);
        const when = Number.isNaN(start.getTime()) ? item.startDate || '今天' : date.format(start);
        const days = Number.isNaN(start.getTime()) ? '0 天' : elapsed(item.startDate);
        const subtitle = item.archived ? '已归档' : `从 ${when} 开始 · ${days}`;
        const icon = item.archived ? 'archive' : 'timeline';
        const label = `<span class="timeline-row-label"><span>${esc(item.name)}</span><small>${esc(subtitle)}</small></span>`;
        const entry = item.archived
          ? `<div class="timeline-row">${claraIcon(icon)}${label}</div>`
          : row(`select:${item.id}`, item.name, { icon, subtitle, arrow: false });
        return `<li class="timeline-list-item${item.id === state.currentId ? ' timeline-current' : ''}">${entry}${item.role === 'owner'
          ? iconButton(`settings:${item.id}`, 'more', `${item.name}的设置`)
          : canRecord(item) ? iconButton(`trash-for:${item.id}`, 'trash', `${item.name}的回收站`) : `<small class="muted">${displayRole(item.role)}</small>`}</li>`;
      });
      return rows.length ? `<ul class="timeline-list">${rows.join('')}</ul>` : '<p class="muted">还没有时间线</p>';
    }

    function timelineSettings(timeline) {
      return `${timeline.archived ? row('restore', '恢复时间线', { icon: 'archive', subtitle: '将这条时间线放回常用列表' }) : ''}
        ${row('edit', '基本信息', { icon: 'edit', subtitle: '修改名称和开始日期' })}
        ${row('people', '成员与邀请', { icon: 'members', subtitle: '管理成员和邀请口令' })}
        ${row('album', 'AI 相册', { icon: 'sparkles', subtitle: '关联相册人物' })}
        ${canRecord(timeline) ? row('trash', '回收站', { icon: 'trash', subtitle: '查看、编辑或恢复已删除的胶囊' }) : ''}
        <hr>${row('delete-options', '删除时间线', { icon: 'trash', danger: true, arrow: false })}`;
    }

    function timelineForm(timeline) {
      return `<form data-form="timeline">
        <div class="field"><label for="sheet-timeline-name">名称</label><input id="sheet-timeline-name" name="name" placeholder="例如：我们的家" required value="${esc(timeline?.name || '')}"></div>
        <div class="field"><label for="sheet-timeline-date">开始日期</label><input id="sheet-timeline-date" name="startDate" type="date" value="${esc(timeline?.startDate || '')}"></div>
        <div class="actions">${button('back', '取消')}<button class="button" type="submit">${timeline ? '保存' : '创建'}</button></div>
      </form>`;
    }

    function memberList(items) {
      const rows = items.map((member, index) => {
        const name = member.name || member.login;
        const isSelf = member.id === state.user.id;
        return isSelf
          ? `<div class="timeline-row">${claraIcon('user')}<span class="timeline-row-label">${esc(name)}<small>${displayRole(member.role)} · 你</small></span></div>`
          : row(`member:${index}`, name, { icon: 'user', subtitle: displayRole(member.role) });
      });
      return rows.join('') || '<p class="muted">还没有其他成员。</p>';
    }

    function invitationList(items) {
      const rows = items.map((item, index) => {
        const valid = !item.used && item.expiresAt > Date.now();
        const status = item.used ? '已接受' : valid ? `待接受 · 有效至 ${date.format(item.expiresAt)}` : '已失效';
        return `<li class="timeline-list-item"><div class="timeline-row"><span class="timeline-row-label">
          ${displayRole(item.role)}邀请 · ${esc(item.token.slice(0, 8))}…<small>${esc(status)}</small>
        </span></div>${iconButton(`copy-invite:${index}`, 'link', '查看邀请口令')}
        ${valid ? iconButton(`revoke-invite:${index}`, 'trash', '撤销邀请') : ''}</li>`;
      });
      return rows.length ? `<ul class="timeline-list">${rows.join('')}</ul>` : '<p class="muted">还没有邀请记录。</p>';
    }

    function albumForm(items, boundPersonIds) {
      items = items.filter(person => person.name?.trim()).sort((a, b) => b.mediaCount - a.mediaCount || a.name.localeCompare(b.name, 'zh-CN'));
      if (!items.length) return '<p class="muted">相册中还没有已识别的人物。</p>';
      const bound = new Set(boundPersonIds);
      return `<form data-form="album"><p class="muted">仅此时间线可从已关联人物中选择相册素材。</p>
        ${items.map(person => `<label class="timeline-row"><input type="checkbox" name="person" value="${esc(person.id)}" ${bound.has(person.id) ? 'checked' : ''}>
          <span class="timeline-row-label">${esc(person.name)}<small>${esc(person.mediaCount)} 项素材</small></span></label>`).join('')}
        <div class="actions">${button('back', '取消')}<button class="button" type="submit">保存关联</button></div></form>`;
    }

    function content(current, timeline) {
      switch (current.type) {
        case 'list': return ['时间线管理', timelineList()];
        case 'settings': return [timeline.name, timelineSettings(timeline)];
        case 'create': return ['新建时间线', timelineForm()];
        case 'edit': return ['基本信息', timelineForm(timeline)];
        case 'people': return ['成员与邀请', `
          ${row('members', '成员管理', { icon: 'members', subtitle: '查看成员、调整权限' })}
          ${row('invitations', '邀请记录', { icon: 'link', subtitle: '查看或撤销邀请' })}
          ${timeline.archived ? '' : row('invite', '邀请家人', { icon: 'plus', subtitle: '创建新的邀请口令' })}`];
        case 'members': return ['成员管理', memberList(current.items)];
        case 'member': return [current.member.name || current.member.login, `
          ${current.member.role === 'editor' ? '' : row('role:editor', '设为编辑者')}
          ${current.member.role === 'viewer' ? '' : row('role:viewer', '设为查看者')}
          ${current.member.role === 'owner' ? '' : row('transfer', '移交所有权')}
          <hr>${row('remove', '移除成员', { danger: true, arrow: false })}`];
        case 'member-confirm': return [current.title, `<p>${esc(current.description)}</p><div class="actions">
          ${button('back', '取消')}${button('confirm-member', current.label, current.operation === 'remove' ? 'button danger' : 'button')}
        </div>`];
        case 'invitations': return ['邀请记录', invitationList(current.items)];
        case 'invite': return ['选择加入权限', `
          ${row('invite:editor', '编辑者', { subtitle: '可以发布胶囊并参与互动' })}
          ${row('invite:viewer', '查看者', { subtitle: '可以查看内容并参与互动' })}`];
        case 'token': return ['邀请口令', `<div class="field"><label for="sheet-invite-token">口令</label>
          <input readonly id="sheet-invite-token" value="${esc(current.token)}"></div>
          <p class="muted">家人创建账号时可使用有效口令加入「${esc(timeline.name)}」。口令 7 天内有效，只能使用一次。</p>
          <div class="actions">${button('copy-token', '复制口令', 'button')}${button('back', '完成')}</div>`];
        case 'revoke-confirm': return ['撤销邀请？', `<p>家人将无法使用此口令加入「${esc(timeline.name)}」。</p><div class="actions">
          ${button('back', '取消')}${button('confirm-revoke', '撤销邀请', 'button danger')}
        </div>`];
        case 'album': return [`关联「${timeline.name}」的人物`, albumForm(current.items, current.boundPersonIds)];
        case 'delete-options': return [`删除「${timeline.name}」`, `
          ${timeline.archived ? '' : row('archive', '归档', { subtitle: '保留内容，可从时间线管理恢复。本时间线的胶囊会从分享合集移除，其他时间线的胶囊仍可查看。待接受的邀请会失效。', arrow: false })}
          ${row('delete', '彻底删除', { subtitle: '永久删除时间线、胶囊和评论，无法恢复。', danger: true, arrow: false })}
          <div class="actions">${button('back', '取消')}</div>`];
        case 'delete-confirm': return ['确认彻底删除', `<form data-form="delete">
          <div class="field"><label for="sheet-delete-name">输入「${esc(timeline.name)}」确认删除</label>
          <input id="sheet-delete-name" name="confirmName" autocomplete="off" autocapitalize="off" spellcheck="false" required></div>
          <div class="actions">${button('cancel-delete', '取消')}<button class="button danger" type="submit" disabled>彻底删除</button></div>
        </form>`];
      }
    }

    function render(action) {
      let current = page();
      let timeline = findTimeline(current.id);
      if (current.id != null && timeline?.role !== 'owner') {
        pages.splice(0, pages.length, { type: 'list' });
        current = page();
        timeline = undefined;
      }
      const [title, markup] = content(current, timeline);
      dialog.classList.toggle('timeline-full-panel', ['people', 'members', 'invite', 'invitations', 'album'].includes(current.type));
      dialog.classList.toggle('timeline-confirm-dialog', ['delete-options', 'delete-confirm', 'member-confirm', 'revoke-confirm'].includes(current.type));
      dialog.innerHTML = `<div class="timeline-sheet-header">
        ${pages.length > 1 ? iconButton('back', 'back', '返回') : ''}
        <h2 tabindex="-1" id="timeline-sheet-title">${esc(title)}</h2>
        ${current.type === 'list' ? iconButton('create', 'plus', '新建时间线') : ''}${iconButton('close', 'close', '关闭')}
        </div><div class="timeline-sheet-body">${markup}<p class="timeline-sheet-error" role="alert" ${error ? '' : 'hidden'}>${esc(error)}</p></div>`;
      if (!dialog.open) dialog.showModal();
      dialog.scrollTop = action ? current.scrollTop || 0 : 0;
      const target = action && [...dialog.querySelectorAll('[data-action]')].find(element => element.dataset.action === action);
      (target || dialog.querySelector(current.type === 'delete-confirm' ? '#sheet-delete-name' : '#timeline-sheet-title')).focus({ preventScroll: true });
    }

    function push(type, extra = {}) {
      page().focusedAction = focusedAction;
      page().scrollTop = dialog.scrollTop;
      pages.push({ type, id: page().id, ...extra });
      error = '';
      render();
    }

    function removeDialog() {
      if (!dialog.isConnected) return;
      if (activeDialog === dialog) activeDialog = undefined;
      dialog.remove();
      const returnTarget = trigger?.isConnected ? trigger : triggerId && document.getElementById(triggerId);
      returnTarget?.focus({ preventScroll: true });
    }

    function dismiss() {
      dialog.close();
      removeDialog();
    }

    function pop(levels = 1) {
      error = '';
      if (pages.length <= levels) dismiss();
      else {
        pages.splice(-levels);
        render(page().focusedAction);
      }
    }

    async function run(callback, action) {
      if (busy) return;
      busy = true;
      error = '';
      const alert = dialog.querySelector('[role="alert"]');
      alert.hidden = true;
      const focused = document.activeElement;
      focusedAction = action || focused?.dataset.action;
      const controls = [...dialog.querySelectorAll('input:not(:disabled), button:not(:disabled)')];
      controls.forEach(control => control.disabled = true);
      dialog.setAttribute('aria-busy', 'true');
      try {
        await callback();
      } catch (problem) {
        if (!dialog.open) return;
        error = problem.message || '操作失败，请重试。';
        const currentAlert = dialog.querySelector('[role="alert"]');
        currentAlert.textContent = error;
        currentAlert.hidden = false;
      } finally {
        controls.forEach(control => control.disabled = false);
        if (document.activeElement === document.body && focused?.isConnected) focused.focus();
        dialog.removeAttribute('aria-busy');
        busy = false;
      }
    }

    async function updateMember(operation, member, role) {
      if (operation === 'transfer') {
        await write(`${memberPath(member)}/owner`, 'POST');
        findTimeline(page().id).role = 'editor';
        pages.splice(0, pages.length, { type: 'list' });
        render();
        return load();
      }
      if (operation === 'remove') await write(memberPath(member), 'DELETE');
      else await write(memberPath(member), 'PATCH', { role });
      const members = pages.find(entry => entry.type === 'members');
      members.items = operation === 'remove'
        ? members.items.filter(item => item.id !== member.id)
        : members.items.map(item => item.id === member.id ? { ...item, role } : item);
      pop(operation === 'remove' ? 2 : 1);
    }

    async function handleAction(action) {
      const colon = action.indexOf(':');
      const key = colon === -1 ? action : action.slice(0, colon);
      const value = colon === -1 ? '' : action.slice(colon + 1);
      const current = page();
      const timeline = findTimeline(current.id);
      if (current.id != null && !owner()) { render(); return; }
      switch (key) {
        case 'back': return pop();
        case 'close': return dismiss();
        case 'create': return push('create');
        case 'select': {
          const selected = findTimeline(value);
          if (!selected || selected.archived) return;
          await selectTimeline(selected.id);
          return dismiss();
        }
        case 'trash-for': {
          const selected = findTimeline(value);
          if (!canRecord(selected)) return;
          dismiss();
          return openSubpage('trash/' + encodeURIComponent(selected.id));
        }
        case 'settings': {
          const selected = findTimeline(value);
          if (selected?.role === 'owner') push('settings', { id: selected.id });
          return;
        }
        case 'restore':
          await write(path(), 'PATCH', { archived: false });
          timeline.archived = false;
          render();
          return load();
        case 'edit': return push('edit');
        case 'trash': {
          dismiss();
          return openSubpage('trash/' + encodeURIComponent(timeline.id));
        }
        case 'people': return push('people');
        case 'members': return push('members', { items: (await req(`${path()}/members`)).items || [] });
        case 'member': return push('member', { member: current.items[Number(value)] });
        case 'role': return updateMember('role', current.member, value);
        case 'transfer': return push('member-confirm', { member: current.member, operation: 'transfer', title: '移交时间线所有权？', description: '移交后你将成为编辑者，需要由新所有者重新授予管理权限。', label: '确认移交' });
        case 'remove': return push('member-confirm', { member: current.member, operation: 'remove', title: '移除成员？', description: '该成员将失去访问这条时间线的权限。', label: '移除成员' });
        case 'confirm-member': return updateMember(current.operation, current.member);
        case 'invitations': return push('invitations', { items: (await req(invitationsPath())).items || [] });
        case 'invite': {
          if (!value) return push('invite');
          const result = await write('/invitations', 'POST', { timelineId: timeline.id, role: value });
          pages.pop();
          return push('token', { id: timeline.id, token: result.token });
        }
        case 'copy-invite': return push('token', { token: current.items[Number(value)].token });
        case 'copy-token':
          await copy(current.token);
          dialog.querySelector('[data-action="copy-token"]').textContent = '已复制';
          return;
        case 'revoke-invite': return push('revoke-confirm', { token: current.items[Number(value)].token });
        case 'confirm-revoke':
          await write(`/invitations/${encodeURIComponent(current.token)}`, 'DELETE');
          pages.at(-2).items.find(item => item.token === current.token).expiresAt = Date.now();
          return pop();
        case 'album': {
          const result = await req(`${path()}/ai-people`);
          return push('album', { items: result.items || [], boundPersonIds: result.boundPersonIds || [] });
        }
        case 'delete-options': return push('delete-options');
        case 'archive':
          await write(path(), 'PATCH', { archived: true });
          timeline.archived = true;
          pop();
          return load();
        case 'delete':
          if (!timeline.name) throw Error('请先为这条时间线设置名称，再彻底删除。');
          return push('delete-confirm');
        case 'cancel-delete': return pop(2);
      }
    }

    async function handleSubmit(form, values) {
      if (page().id != null && !owner()) { render(); return; }
      switch (form.dataset.form) {
        case 'timeline': {
          const name = String(values.get('name')).trim();
          if (!name) throw Error('请输入时间线名称。');
          const startDate = String(values.get('startDate'));
          const creating = page().type === 'create';
          const result = await write(creating ? '/timelines' : path(), creating ? 'POST' : 'PATCH', { name, startDate });
          if (creating) {
            dismiss();
            try {
              await load();
              await selectTimeline(result.id);
            } catch (problem) {
              showToast(problem.message);
            }
          } else {
            Object.assign(findTimeline(page().id), { name, startDate });
            pop();
            await load();
          }
          break;
        }
        case 'delete': {
          const confirmName = values.get('confirmName');
          const id = page().id;
          if (!confirmName || confirmName !== findTimeline(id)?.name) return;
          await write(path(), 'DELETE', { confirmName });
          state.timelines = state.timelines.filter(item => item.id !== id);
          pages.splice(0, pages.length, { type: 'list' });
          render();
          await load();
          break;
        }
        case 'album':
          await write(`${path()}/ai-people`, 'PUT', { personIds: values.getAll('person').map(Number) });
          pop();
          break;
      }
    }

    dialog.addEventListener('click', event => {
      const element = event.target.closest('[data-action]');
      if (busy) return;
      if (element) {
        run(() => handleAction(element.dataset.action), element.dataset.action);
      } else if (event.target === dialog) {
        const { left, right, top, bottom } = dialog.getBoundingClientRect();
        if (event.clientX < left || event.clientX > right || event.clientY < top || event.clientY > bottom) pop();
      }
    });
    dialog.addEventListener('input', event => {
      if (event.target.id !== 'sheet-delete-name') return;
      const input = event.target;
      input.form.querySelector('[type="submit"]').disabled = input.value !== findTimeline(page().id)?.name;
    });
    dialog.addEventListener('submit', event => {
      event.preventDefault();
      if (!busy) {
        const form = event.target;
        const values = new FormData(form);
        run(() => handleSubmit(form, values));
      }
    });
    dialog.addEventListener('cancel', event => {
      event.preventDefault();
      if (!busy) pop();
    });
    dialog.addEventListener('close', removeDialog, { once: true });
    document.body.append(dialog);
    render();
  }

  window.openTimelineManagement = function (id) {
    if (id == null) openDialog('list');
    else openDialog('settings', id);
  };
  window.timelineBasicDialog = function () {
    openDialog('create');
  };
})();
