function createLoginSecurity(request, notify) {
  const path = '/admin/security';
  const labels = {
    success: '登录成功',
    invalid_credentials: '凭证校验失败',
    captcha_failed: '滑块未通过',
    ip_banned: 'IP 已封禁',
    ip_not_allowed: '来源不在允许列表',
    rate_limited: '尝试过多',
    mfa_failed: '二次验证失败',
  };
  const clients = { app: 'App', web: 'Web' };
  const modes = { direct: '直连', trusted_proxy: '可信反代', unverified: '来源未确认' };
  const element = id => document.getElementById('security-' + id);
  const make = (tag, content, className) => {
    const node = document.createElement(tag);
    node.textContent = content;
    if (className) node.className = className;
    return node;
  };
  const action = (label, handler) => {
    const button = make('button', label, 'button secondary');
    button.type = 'button';
    button.addEventListener('click', handler);
    return button;
  };
  const api = (route, method = 'GET', data) => request(path + route, {
    method, cache: 'no-store', body: data === undefined ? undefined : JSON.stringify(data),
  });
  const filters = element('filters');
  const form = element('policy');
  const dialog = element('dialog');
  const dialogForm = element('dialog-form');
  const tabs = [element('records-tab'), element('rules-tab')];
  const list = element('record-list');
  const dateLabel = new Intl.DateTimeFormat('zh-CN', { dateStyle: 'medium', timeStyle: 'short' });
  const detailDate = new Intl.DateTimeFormat('zh-CN', {
    year: 'numeric', month: 'short', day: 'numeric', hour: 'numeric', minute: 'numeric',
    second: 'numeric', timeZoneName: 'short',
  });
  let active = false;
  let scope = 0;
  let recordRequest = 0;
  let recordQuery = null;
  let cursor = '';
  let source = null;
  let policy = null;
  let dialogOperation = null;
  let saving = false;

  for (const [value, label] of Object.entries(labels)) {
    filters.elements.result.add(new Option(label, value));
  }

  function localDate(date) {
    return [date.getFullYear(), date.getMonth() + 1, date.getDate()]
      .map(value => String(value).padStart(2, '0')).join('-');
  }

  function resetDates() {
    const today = new Date();
    const start = new Date(today);
    start.setDate(start.getDate() - 6);
    filters.elements.start.value = localDate(start);
    filters.elements.end.value = localDate(today);
  }

  function filterQuery() {
    const query = new URLSearchParams();
    for (const [key, input] of new FormData(filters)) {
      const value = input.trim();
      if (!value) continue;
      if (key === 'start' || key === 'end') {
        const date = new Date(value + 'T00:00:00');
        if (key === 'end') date.setDate(date.getDate() + 1);
        query.set(key, date.toISOString());
      } else {
        query.set(key, value);
      }
    }
    if (query.has('start') && query.has('end') && query.get('start') >= query.get('end')) {
      throw new Error('结束日期须晚于或等于开始日期。');
    }
    return query;
  }

  function formatDate(value, formatter = dateLabel) {
    const date = new Date(value);
    return value && Number.isFinite(date.getTime()) ? formatter.format(date) : '—';
  }

  function definitionList(fields) {
    const details = make('dl', '', 'connection-details');
    for (const [name, value] of fields) {
      const row = document.createElement('div');
      row.append(make('dt', name), make('dd', value));
      details.append(row);
    }
    return details;
  }

  function renderEvent(record) {
    const entry = make('details', '', 'security-event');
    const row = make('summary', '', 'security-event-row');
    const result = make('span', labels[record.result] || '未知结果', record.result === 'success' ? 'ok' : '');
    row.append(make('span', formatDate(record.at), 'security-event-time'),
      make('span', record.account || '—', 'security-event-account'), make('span', record.ip || '—', 'security-event-ip'),
      make('span', clients[record.client] || '未知', 'security-event-client'), result);
    const details = definitionList([
      ['时间', formatDate(record.at, detailDate)], ['账号', record.account || '—'],
      ['来源 IP', record.ip || '—'], ['客户端', clients[record.client] || '未知'],
      ['结果', result.textContent], ['原因', labels[record.reason] || record.reason || result.textContent],
      ['次数', String(record.count || 1)],
    ]);
    entry.append(row, details);
    if (record.ip) {
      const buttons = make('div', '', 'actions');
      if (navigator.clipboard?.writeText) {
        buttons.append(action('复制 IP', async () => {
          try {
            await navigator.clipboard.writeText(record.ip);
            notify('已复制来源 IP。');
          } catch {
            notify('无法复制，请在详情中选中 IP 后复制。', true);
          }
        }));
      }
      buttons.append(action('封禁此 IP', () => openBan(record.ip)));
      entry.append(buttons);
    }
    return entry;
  }

  async function loadRecords(append = false, reuseQuery = false) {
    const status = element('record-status');
    const more = element('record-more');
    if (!reuseQuery && !append) {
      try {
        recordQuery = filterQuery();
      } catch (error) {
        status.textContent = error.message;
        return;
      }
    }
    const query = new URLSearchParams(recordQuery);
    if (append) query.set('cursor', cursor);
    const currentScope = scope;
    const currentRequest = ++recordRequest;
    more.disabled = true;
    more.hidden = true;
    status.textContent = '正在读取登录记录…';
    try {
      const data = await api('/login-events?' + query);
      if (scope !== currentScope || recordRequest !== currentRequest) return;
      if (!append) list.replaceChildren();
      if (!append && data.items?.length) {
        const headings = make('div', '', 'security-event-head');
        headings.setAttribute('aria-hidden', 'true');
        headings.append(...['时间', '账号', '来源 IP', '客户端', '结果'].map(name => make('span', name)));
        list.append(headings);
      }
      list.append(...(data.items || []).map(renderEvent));
      cursor = data.nextCursor || '';
      more.hidden = !cursor;
      const filtered = ['account', 'ip', 'result', 'client'].some(key => query.has(key));
      status.textContent = list.childElementCount ? '' :
        filtered ? '没有符合筛选条件的登录记录。' : '所选日期内暂无登录记录。';
    } catch (error) {
      if (scope === currentScope && recordRequest === currentRequest) {
        status.replaceChildren(document.createTextNode(error.message + ' '),
          action('重试', () => loadRecords(append, true)));
      }
    } finally {
      if (scope === currentScope && recordRequest === currentRequest) more.disabled = false;
    }
  }

  function addRule(cidr = '', note = '') {
    const row = make('div', '', 'security-rule-row');
    const addressLabel = make('label', 'IP 或 CIDR', 'field');
    const address = document.createElement('input');
    address.name = 'cidr';
    address.required = true;
    address.maxLength = 50;
    address.spellcheck = false;
    address.autocapitalize = 'off';
    address.placeholder = '192.0.2.12 或 2001:db8::/48';
    address.value = cidr;
    addressLabel.append(address);
    const noteLabel = make('label', '备注', 'field');
    const noteInput = document.createElement('input');
    noteInput.name = 'note';
    noteInput.maxLength = 120;
    noteInput.value = note;
    noteLabel.append(noteInput);
    const remove = action('移除', () => {
      const nextAddress = row.nextElementSibling?.querySelector('input');
      row.remove();
      (nextAddress || element('policy-add')).focus();
    });
    row.append(addressLabel, noteLabel, remove);
    element('policy-rules').append(row);
    return address;
  }

  function setPolicyConflict(conflict) {
    element('policy-review').hidden = !conflict;
    form.querySelector('[type=submit]').disabled = conflict;
  }

  function renderPolicy(value) {
    policy = value;
    setPolicyConflict(false);
    for (const field of ['allowlistEnabled', 'autoBanEnabled']) form.elements[field].checked = Boolean(value[field]);
    for (const field of ['threshold', 'windowMinutes', 'banMinutes']) form.elements[field].value = value[field];
    element('policy-rules').replaceChildren();
    for (const rule of value.allowlist || []) addRule(rule.cidr, rule.note);
    form.hidden = false;
  }

  function readPolicy() {
    return {
      version: policy.version,
      allowlistEnabled: form.elements.allowlistEnabled.checked,
      autoBanEnabled: form.elements.autoBanEnabled.checked,
      threshold: form.elements.threshold.valueAsNumber,
      windowMinutes: form.elements.windowMinutes.valueAsNumber,
      banMinutes: form.elements.banMinutes.valueAsNumber,
      allowlist: [...element('policy-rules').children].map(row => ({
        cidr: row.querySelector('[name=cidr]').value.trim(),
        note: row.querySelector('[name=note]').value.trim(),
      })),
    };
  }

  async function refreshSource() {
    const currentScope = scope;
    const status = element('source');
    const button = element('source-check');
    source = null;
    element('policy-current').disabled = true;
    status.textContent = '正在检测来源 IP…';
    button.disabled = true;
    try {
      const result = await api('/source');
      if (scope !== currentScope) return;
      source = result;
      status.textContent = [source.ip, modes[source.mode] || modes.unverified].filter(Boolean).join(' · ');
      if (!source.verified) status.textContent += '。使用反向代理时，请先核对可信代理配置。';
      element('policy-current').disabled = !source.verified || !source.ip;
    } catch (error) {
      if (scope === currentScope) status.textContent = error.message;
    } finally {
      if (scope === currentScope) button.disabled = false;
    }
  }

  async function loadPolicy() {
    const currentScope = scope;
    const status = element('rule-status');
    const retry = element('policy-retry');
    retry.hidden = true;
    status.textContent = '正在读取登录规则…';
    try {
      const value = await api('/ip-policy');
      if (scope !== currentScope) return;
      renderPolicy(value);
      status.textContent = '';
    } catch (error) {
      if (scope !== currentScope) return;
      status.textContent = error.message;
      retry.hidden = false;
    }
  }

  async function refreshBans() {
    const currentScope = scope;
    const status = element('ban-status');
    const button = element('ban-refresh');
    status.textContent = '正在读取封禁列表…';
    button.disabled = true;
    try {
      const data = await api('/ip-bans');
      if (scope !== currentScope) return;
      element('ban-list').replaceChildren(...(data.items || []).map(item => {
        const card = make('article', '', 'item');
        card.append(make('h3', item.ip), definitionList([
          ['原因', labels[item.reason] || ({ manual: '手动封禁', automatic: '自动封禁' })[item.reason] || item.reason || '—'],
          ['开始时间', formatDate(item.createdAt)], ['到期时间', formatDate(item.expiresAt)],
        ]), action('解封', () => openDialog({
          title: '解除 IP 封禁', impact: '解除后，' + item.ip + ' 可以按当前登录规则尝试登录。',
          submit: () => api('/ip-bans/' + encodeURIComponent(item.id), 'DELETE'),
          done: async () => {
            notify('IP 封禁已解除。');
            await refreshBans();
          },
        })));
        return card;
      }));
      status.textContent = data.items?.length ? '' : '当前没有已封禁的 IP。';
    } catch (error) {
      if (scope === currentScope) status.textContent = error.message;
    } finally {
      if (scope === currentScope) button.disabled = false;
    }
  }

  function openDialog(operation) {
    if (dialog.open || saving) return;
    dialogOperation = operation;
    dialogForm.reset();
    element('dialog-title').textContent = operation.title;
    element('dialog-impact').textContent = operation.impact;
    element('dialog-error').textContent = '';
    element('ban-fields').hidden = !operation.ban;
    dialogForm.elements.ip.disabled = !operation.ban;
    dialogForm.elements.ip.required = Boolean(operation.ban);
    dialogForm.elements.ip.value = operation.ip || '';
    dialog.showModal();
    (operation.ban && !operation.ip ? dialogForm.elements.ip : dialogForm.elements.password).focus();
  }

  function openBan(ip = '') {
    openDialog({
      ban: true, ip,
      title: '封禁来源 IP',
      impact: '封禁期间，该 IP 无法新登录当前实例。已经登录的会话继续有效。',
      submit: () => api('/ip-bans', 'POST', {
        ip: dialogForm.elements.ip.value.trim(),
        durationMinutes: Number(dialogForm.elements.durationMinutes.value),
      }),
      done: async () => {
        notify('IP 已封禁。');
        if (!element('rules').hidden) await refreshBans();
      },
    });
  }

  function selectTab(index, focus = false) {
    for (const [i, tab] of tabs.entries()) {
      tab.setAttribute('aria-selected', String(i === index));
      tab.tabIndex = i === index ? 0 : -1;
      document.getElementById(tab.getAttribute('aria-controls')).hidden = i !== index;
    }
    if (focus) tabs[index].focus();
    if (index === 1 && !policy) {
      void refreshSource();
      void loadPolicy();
    }
    if (index === 1) void refreshBans();
  }

  for (const [index, tab] of tabs.entries()) {
    tab.addEventListener('click', () => selectTab(index));
    tab.addEventListener('keydown', event => {
      const destination = { ArrowLeft: 1 - index, ArrowRight: 1 - index, Home: 0, End: 1 }[event.key];
      if (destination === undefined) return;
      event.preventDefault();
      selectTab(destination, true);
    });
  }
  filters.addEventListener('submit', event => {
    event.preventDefault();
    void loadRecords();
  });
  filters.addEventListener('reset', event => {
    event.preventDefault();
    for (const field of ['account', 'ip', 'client', 'result']) filters.elements[field].value = '';
    resetDates();
    void loadRecords();
  });
  element('record-more').addEventListener('click', () => loadRecords(true));
  element('source-check').addEventListener('click', refreshSource);
  element('ban-refresh').addEventListener('click', refreshBans);
  element('ban-add').addEventListener('click', () => openBan());
  element('policy-add').addEventListener('click', () => addRule().focus());
  element('policy-current').addEventListener('click', () => {
    if (!source?.verified || !source.ip) return;
    const found = [...element('policy-rules').querySelectorAll('[name=cidr]')].find(input => input.value === source.ip);
    (found || addRule(source.ip, '当前来源')).focus();
  });
  element('policy-retry').addEventListener('click', () => {
    if (policy && !window.confirm('重新读取会替换尚未保存的规则。继续吗？')) return;
    void loadPolicy();
  });
  element('policy-review').addEventListener('click', async () => {
    const currentScope = scope;
    const button = element('policy-review');
    const review = element('policy-review-dialog');
    button.disabled = true;
    try {
      const published = await api('/ip-policy');
      if (scope !== currentScope || !policy) return;
      const content = element('policy-review-content');
      content.replaceChildren(
        make('p', '允许列表：' + (published.allowlistEnabled ? '开启' : '关闭')),
        ...(published.allowlist || []).map(rule => make('p', [rule.cidr, rule.note].filter(Boolean).join(' · '))),
        make('p', '自动封禁：' + (published.autoBanEnabled ? '开启' : '关闭')),
        make('p', `${published.windowMinutes} 分钟内失败 ${published.threshold} 次，封禁 ${published.banMinutes} 分钟。`),
      );
      review.returnValue = '';
      review.addEventListener('close', () => {
        if (scope !== currentScope || !policy) return;
        if (review.returnValue === 'load') renderPolicy(published);
        else if (review.returnValue === 'keep') {
          policy = {...policy, version:published.version};
          setPolicyConflict(false);
        } else return;
        element('rule-status').textContent = review.returnValue === 'load' ? '' : '草稿已保留，可继续保存。';
      }, {once:true});
      review.showModal();
    } catch (error) {
      if (scope === currentScope) element('rule-status').textContent = error.message;
    } finally { button.disabled = false; }
  });
  form.addEventListener('submit', event => {
    event.preventDefault();
    if (!policy || !element('policy-review').hidden) return;
    const update = readPolicy();
    const status = element('rule-status');
    if ((update.allowlistEnabled || update.autoBanEnabled) && !source?.verified) {
      status.textContent = '请先确认当前来源 IP。';
      element('source-check').focus();
      return;
    }
    if (update.allowlistEnabled && !update.allowlist.length) {
      status.textContent = '请至少添加一个允许登录的 IP 或网段。';
      element('policy-add').focus();
      return;
    }
    openDialog({
      title: '保存登录规则',
      impact: update.allowlistEnabled
        ? '当前来源 ' + source.ip + '。规则将用于 App 和 Web 的新登录。网络切换后可能需要从允许的网络重新登录。'
        : '规则将用于 App 和 Web 的新登录。已登录会话继续有效。',
      policyChange: true,
      submit: () => api('/ip-policy', 'PUT', update),
      done: saved => {
        renderPolicy(saved);
        status.textContent = '登录规则已保存 · ' + formatDate(new Date().toISOString());
        element('policy-retry').hidden = true;
      },
    });
  });
  element('dialog-cancel').addEventListener('click', () => dialog.close());
  dialog.addEventListener('cancel', event => {
    if (saving) event.preventDefault();
  });
  dialog.addEventListener('close', () => {
    if (!dialog.open) {
      dialogForm.reset();
      dialogOperation = null;
    }
  });
  dialogForm.addEventListener('submit', async event => {
    event.preventDefault();
    if (saving || !dialogOperation) return;
    const operation = dialogOperation;
    const currentScope = scope;
    const password = dialogForm.elements.password;
    const errorLabel = element('dialog-error');
    saving = true;
    element('dialog-submit').disabled = true;
    element('dialog-cancel').disabled = true;
    errorLabel.textContent = '';
    try {
      await api('/reauth', 'POST', { password: password.value });
      password.value = '';
      if (scope !== currentScope) return;
      const result = await operation.submit();
      if (scope !== currentScope) return;
      dialog.close();
      await operation.done(result);
    } catch (error) {
      if (scope !== currentScope) return;
      password.value = '';
      errorLabel.textContent = error.message;
      if (operation.policyChange && error.code === 'policy_conflict') {
        dialog.close();
        element('rule-status').textContent = '其他设备已更新规则。请先查看已生效的规则。';
        setPolicyConflict(true);
        element('policy-review').focus();
      } else password.focus();
    } finally {
      saving = false;
      element('dialog-submit').disabled = false;
      element('dialog-cancel').disabled = false;
    }
  });

  return {
    open(instance) {
      if (active) return;
      active = true;
      element('instance').textContent = (instance.name || 'Clara') + ' · ' + location.origin;
      selectTab(0);
      filters.reset();
    },
    close() {
      active = false;
      scope++;
      if (element('policy-review-dialog').open) element('policy-review-dialog').close();
      setPolicyConflict(false);
      policy = null;
      source = null;
      list.replaceChildren();
      element('ban-list').replaceChildren();
      element('record-status').textContent = '';
      form.hidden = true;
      element('source-check').disabled = false;
      element('ban-refresh').disabled = false;
      if (dialog.open) dialog.close();
    },
  };
}
