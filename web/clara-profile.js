const claraKnownAccountsKey = 'clara-account-history';
const claraOfficialSite = 'https://clara.itcp.site/';

window.addEventListener('storage', event => {
  if (event.key === 'clara-web-account-switch' && state.user) {
    closeSession();
    void renderLogin();
  }
});

function claraKnownAccounts() {
  try {
    const records = JSON.parse(localStorage.getItem(claraKnownAccountsKey) || '[]');
    return Array.isArray(records) ? records.filter(item =>
      typeof item?.login === 'string' && typeof item.name === 'string'
    ) : [];
  } catch {
    return [];
  }
}

function saveClaraKnownAccounts(records) {
  try {
    localStorage.setItem(claraKnownAccountsKey, JSON.stringify(records.slice(0, 12)));
  } catch {
    // Session controls remain usable if browser storage is unavailable.
  }
}

function rememberClaraProfile(user) {
  if (typeof user?.login !== 'string' || !user.login) return;
  const record = {login: user.login, name: user.name || user.login, origin: location.origin};
  saveClaraKnownAccounts([record, ...claraKnownAccounts().filter(item =>
    item.login !== user.login || (item.origin || location.origin) !== location.origin
  )]);
}

function claraInstanceOrigin(value) {
  try {
    const url = new URL(value);
    if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) return '';
    return url.origin;
  } catch { return ''; }
}

function claraAccountOriginLabel(origin) {
  const address = claraInstanceOrigin(origin);
  return address && address !== location.origin ? ` · ${new URL(address).host}` : '';
}

function claraProfileAvatar(user, custom = true) {
  const initials = Array.from((user.name || user.login || 'C').trim())[0] || 'C';
  const src = api + '/auth/profile/avatar?v=' + encodeURIComponent(user.avatarVersion || '');
  return `<span class="profile-avatar" aria-hidden="true"><span>${esc(initials.toUpperCase())}</span>
    ${custom && user.avatarVersion ? `<img src="${esc(src)}" alt="" onerror="this.hidden=true">` : ''}</span>`;
}

function claraProfileRow(icon, title, action) {
  return `<button type="button" class="list-row" onclick="${action}">
    ${claraIcon(icon)}<span>${title}</span>${claraIcon('chevron')}</button>`;
}

function renderClaraProfile() {
  const modes = [['system','跟随系统','settings'], ['light','浅色','sun'], ['dark','深色','moon']];
  const themeButton = ([mode, label, icon]) => {
    const artwork = icon === 'moon' ?
      '<svg class="clara-icon" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><path d="M20.5 14A8.9 8.9 0 0 1 10 3.5a9 9 0 1 0 10.5 10.5Z"/></svg>' :
      claraIcon(icon);
    return `<button type="button" class="icon-button" data-theme-mode="${mode}" aria-label="${label}" title="${label}"
      aria-pressed="${claraTheme.get() === mode}">${artwork}</button>`;
  };
  const user = state.user;
  page.innerHTML = `<div class="page-stack profile-page">
    <div class="card list-card"><button class="list-row profile-identity" type="button" onclick="openSubpage('profile')">
      ${claraProfileAvatar(user)}<span>${esc(user.name || user.login)}<small>${esc(user.login)}</small></span>${claraIcon('chevron')}
    </button></div>
    <div class="card list-card">
      <div class="profile-appearance"><span>外观</span><div class="profile-modes" role="group" aria-label="外观">${modes.map(themeButton).join('')}</div></div>
      ${claraProfileRow('link', '分享管理', "openSubpage('shares')")}
      ${user.role === 'administrator' ? `<a class="list-row" href="/admin.html">${claraIcon('settings')}<span>实例设置</span>${claraIcon('chevron')}</a>` :
        claraProfileRow('settings', '实例设置', 'showConnection()')}
      ${claraProfileRow('server', '关于清来', "openSubpage('about')")}
      ${claraProfileRow('members', '切换账号', "openSubpage('accounts')")}
      ${claraProfileRow('logout', '退出登录', 'signOut()')}
    </div>
  </div>`;
  const themeButtons = page.querySelectorAll('[data-theme-mode]');
  themeButtons.forEach(button => button.onclick = () => {
    claraTheme.set(button.dataset.themeMode);
    themeButtons.forEach(item => item.setAttribute('aria-pressed', String(item === button)));
  });
}

async function renderClaraProfileRoute(tab) {
  if (tab === 'profile') renderClaraProfileForm();
  if (tab === 'profile-password') renderClaraPasswordForm();
  if (tab === 'accounts') renderClaraAccounts();
  if (tab === 'about') await renderClaraAbout();
}

function renderClaraProfileForm() {
  const user = state.user;
  page.innerHTML = `<div class="profile-page page-stack">${backButton('my')}<h1>个人资料</h1>
    <section class="card profile-photo">
      <div data-current-avatar>${claraProfileAvatar(user)}</div>
      <div class="actions"><label class="button secondary profile-file">${claraIcon('image')} 更换头像
        <input type="file" accept="image/jpeg,image/png" aria-label="更换头像"></label>
        <button type="button" data-remove-avatar class="text-button danger-text" ${user.avatarVersion ? '' : 'hidden'}>移除头像</button></div>
      <p data-avatar-status class="danger-text" role="alert" hidden></p>
    </section>
    <form class="card profile-form">
      <label class="field">登录账号<input value="${esc(user.login)}" autocomplete="username" readonly></label>
      <label class="field">称呼<input name="name" value="${esc(user.name || '')}" autocomplete="nickname" maxlength="80" required></label>
      <p class="danger-text" role="alert" hidden></p>
      <button type="submit" class="button">保存资料</button>
    </form>
    <div class="card list-card">${claraProfileRow('shield', '修改密码', "openSubpage('profile-password')")}</div>
  </div>`;
  const form = page.querySelector('form');
  const photo = page.querySelector('.profile-photo');
  const input = photo.querySelector('input');
  const remove = photo.querySelector('[data-remove-avatar]');
  const status = photo.querySelector('[data-avatar-status]');
  function refreshAvatar(updated) {
    if (state.user?.id !== user.id) return;
    // The avatar request and the name request can complete in either order.
    state.user = {...state.user, avatarVersion: updated.avatarVersion || ''};
    photo.querySelector('[data-current-avatar]').innerHTML = claraProfileAvatar(state.user);
    remove.hidden = !state.user.avatarVersion;
  }
  input.addEventListener('change', () => {
    const file = input.files[0];
    input.value = '';
    if (!file) return;
    status.hidden = true;
    openClaraAvatarCrop(file, refreshAvatar).catch(error => {
      status.textContent = error.message;
      status.hidden = false;
    });
  });
  remove.onclick = async () => {
    if (!await askConfirm('移除头像？', '移除后会显示名字的首字。', '移除头像')) return;
    input.disabled = remove.disabled = true;
    status.hidden = true;
    try {
      refreshAvatar(await req('/auth/profile/avatar', {method:'DELETE'}));
      showToast('头像已移除');
    } catch (error) {
      status.textContent = error.message;
      status.hidden = false;
    } finally {
      input.disabled = remove.disabled = false;
    }
  };
  form.onsubmit = async event => {
    event.preventDefault();
    const button = form.querySelector('button');
    if (button.disabled) return;
    const errorText = form.querySelector('[role=alert]');
    const name = form.elements.name.value.trim();
    if (!name) {
      errorText.textContent = '请填写称呼';
      errorText.hidden = false;
      return;
    }
    errorText.hidden = true;
    button.disabled = true;
    try {
      const updated = await req('/auth/profile', json('PATCH', {name}));
      if (state.user?.id !== user.id) return;
      state.user = {...state.user, name: updated.name};
      rememberClaraProfile(state.user);
      photo.querySelector('[data-current-avatar]').innerHTML = claraProfileAvatar(state.user);
      showToast('资料已保存');
    } catch (error) {
      errorText.textContent = error.message;
      errorText.hidden = false;
    } finally {
      button.disabled = false;
    }
  };
}

async function openClaraAvatarCrop(file, saved) {
  if (file.size > 24 * 1024 * 1024) throw Error('请选择 24 MB 以内的照片');
  const url = URL.createObjectURL(file);
  const image = new Image();
  image.src = url;
  try {
    await image.decode();
    if (!image.naturalWidth || !image.naturalHeight ||
        image.naturalWidth * image.naturalHeight > 70_000_000) throw Error();
  } catch {
    URL.revokeObjectURL(url);
    throw Error('图片无法处理，请选择一张可读取的 JPG 或 PNG');
  }
  const dialog = showDialog(`<form class="profile-crop">
    <h2>调整头像</h2>
    <p class="muted">拖动调整位置，双指缩放，也可以使用下方滑杆。</p>
    <canvas width="512" height="512" role="img" aria-label="头像裁剪预览"></canvas>
    <label>缩放<input type="range" name="zoom" min="1" max="4" step="0.01" value="1"></label>
    <label>左右移动<input type="range" name="x" min="0" max="1" step="0.001" value="0.5"></label>
    <label>上下移动<input type="range" name="y" min="0" max="1" step="0.001" value="0.5"></label>
    <p role="alert" class="danger-text" hidden></p>
    <div class="actions"><button type="button" class="button secondary" data-cancel>取消</button><button type="submit" class="button">保存头像</button></div>
  </form>`, '调整头像');
  const form = dialog.querySelector('form');
  const canvas = form.querySelector('canvas');
  const ctx = canvas.getContext('2d');
  if (!ctx) {
    URL.revokeObjectURL(url);
    dialog.close();
    throw Error('浏览器无法裁剪头像');
  }
  const {zoom, x, y} = form.elements;
  function bounds() {
    const size = Math.min(image.naturalWidth, image.naturalHeight) / Number(zoom.value);
    return {size, maxX:image.naturalWidth - size, maxY:image.naturalHeight - size};
  }
  function draw() {
    const {size, maxX, maxY} = bounds();
    ctx.clearRect(0, 0, canvas.width, canvas.height);
    ctx.drawImage(image, maxX * Number(x.value), maxY * Number(y.value), size, size, 0, 0, canvas.width, canvas.height);
  }
  const pointers = new Map();
  let gesture;
  function measure() {
    const [first, second] = pointers.values();
    if (!first) return null;
    return second ? {x:(first.x + second.x) / 2, y:(first.y + second.y) / 2, distance:Math.hypot(first.x - second.x, first.y - second.y)} : first;
  }
  function startGesture() {
    const point = measure();
    const {size, maxX, maxY} = bounds();
    gesture = point && {...point, zoom:Number(zoom.value), centerX:maxX * Number(x.value) + size / 2, centerY:maxY * Number(y.value) + size / 2};
  }
  canvas.onpointerdown = event => {
    if (pointers.size >= 2 || event.button !== 0) return;
    pointers.set(event.pointerId, {x:event.clientX, y:event.clientY});
    canvas.setPointerCapture(event.pointerId);
    startGesture();
  };
  canvas.onpointermove = event => {
    if (!pointers.has(event.pointerId) || !gesture) return;
    pointers.set(event.pointerId, {x:event.clientX, y:event.clientY});
    const point = measure();
    if (gesture.distance > 0) zoom.value = gesture.zoom * point.distance / gesture.distance;
    const {size, maxX, maxY} = bounds();
    const width = canvas.getBoundingClientRect().width;
    if (maxX) x.value = (gesture.centerX - size / 2 - (point.x - gesture.x) * size / width) / maxX;
    if (maxY) y.value = (gesture.centerY - size / 2 - (point.y - gesture.y) * size / width) / maxY;
    draw();
  };
  canvas.onlostpointercapture = event => {
    pointers.delete(event.pointerId);
    startGesture();
  };
  form.addEventListener('input', draw);
  draw();
  const cancel = form.querySelector('[data-cancel]');
  const submit = form.querySelector('[type=submit]');
  cancel.onclick = () => dialog.close();
  dialog.addEventListener('close', () => URL.revokeObjectURL(url), {once:true});
  dialog.addEventListener('cancel', event => { if (submit.disabled) event.preventDefault(); });
  form.onsubmit = async event => {
    event.preventDefault();
    if (submit.disabled) return;
    const errorText = form.querySelector('[role=alert]');
    errorText.hidden = true;
    submit.disabled = cancel.disabled = true;
    try {
      const blob = await new Promise(resolve => canvas.toBlob(resolve, 'image/png'));
      if (!blob) throw Error('头像导出失败，请重试');
      const updated = await req('/auth/profile/avatar', {method:'PUT', body:blob, headers:{'Content-Type':blob.type}});
      saved(updated);
      dialog.close();
      showToast('头像已更新');
    } catch (error) {
      errorText.textContent = error.message;
      errorText.hidden = false;
    } finally {
      submit.disabled = cancel.disabled = false;
    }
  };
}

function renderClaraPasswordForm() {
  const fields = [['currentPassword', '当前密码'], ['newPassword', '新密码'], ['confirmation', '确认新密码']];
  page.innerHTML = `<div class="profile-page page-stack">${backButton('profile')}<h1>修改密码</h1>
    <form class="card profile-form">
      <input name="username" autocomplete="username" value="${esc(state.user.login)}" hidden>
      ${fields.map(([name, label]) => `<div class="field"><label for="profile-${name}">${label}</label><div class="profile-password-control">
        <input id="profile-${name}" name="${name}" type="password" autocomplete="${name === 'currentPassword' ? 'current-password' : 'new-password'}" ${name === 'newPassword' ? 'minlength="6"' : ''} required>
        <button type="button" class="text-button" aria-label="显示${label}" aria-controls="profile-${name}">显示</button>
      </div></div>`).join('')}
      <p class="muted">修改后，其他设备需要重新登录。</p>
      <p class="danger-text" role="alert" hidden></p>
      <button type="submit" class="button">修改密码</button>
    </form></div>`;
  const form = page.querySelector('form');
  for (const [name, label] of fields) {
    const input = form.elements.namedItem(name);
    const button = input.nextElementSibling;
    button.onclick = () => {
      const visible = input.type === 'password';
      input.type = visible ? 'text' : 'password';
      button.textContent = visible ? '隐藏' : '显示';
      button.setAttribute('aria-label', button.textContent + label);
    };
  }
  form.onsubmit = async event => {
    event.preventDefault();
    const submit = form.querySelector('[type=submit]');
    if (submit.disabled) return;
    const status = form.querySelector('[role=alert]');
    const {currentPassword, newPassword, confirmation} = Object.fromEntries(new FormData(form));
    if (newPassword !== confirmation) {
      status.textContent = '两次输入的新密码不一致';
      status.hidden = false;
      form.elements.confirmation.focus();
      return;
    }
    status.hidden = true;
    submit.disabled = true;
    try {
      await req('/auth/profile/password', json('PATCH', {currentPassword, newPassword}));
      if (form.isConnected) pageBack('profile');
      showToast('密码已修改');
    } catch (error) {
      status.textContent = error.message;
      status.hidden = false;
    } finally {
      submit.disabled = false;
    }
  };
}

function renderClaraAccounts() {
  const user = state.user;
  const others = claraKnownAccounts().filter(item => item.login !== user.login || claraAccountOriginLabel(item.origin));
  page.innerHTML = `<div class="profile-page page-stack">${backButton('my')}<h1>切换账号</h1>
    <section class="card list-card">
      <div class="list-row">${claraProfileAvatar(user)}<span>${esc(user.name || user.login)}<small>${esc(user.login)}</small></span><span class="pill account-current">当前使用</span></div>
      ${others.map((account, index) => `<div class="profile-account-row">
        <button type="button" class="list-row" data-account="${index}">${claraProfileAvatar(account, false)}<span>${esc(account.name)}<small>${esc(account.login)}${esc(claraAccountOriginLabel(account.origin))}</small></span>${claraIcon('chevron')}</button>
        <button class="icon-button" type="button" data-forget="${index}" aria-label="移除 ${esc(account.login)} 的登录记录" title="移除此登录记录">${claraIcon('close')}</button>
      </div>`).join('')}
      <button type="button" data-new-account class="list-row">${claraIcon('add-circle')}<span>登录其他账号</span>${claraIcon('chevron')}</button>
    </section>
    <p class="muted">切换需要重新登录，账号记录保存在此浏览器。</p>
  </div>`;
  page.querySelectorAll('[data-account]').forEach(button => {
    button.onclick = () => switchClaraAccount(others[Number(button.dataset.account)]);
  });
  page.querySelectorAll('[data-forget]').forEach(button => {
    button.onclick = () => {
      const {login} = others[Number(button.dataset.forget)];
      saveClaraKnownAccounts(claraKnownAccounts().filter(item => item.login !== login));
      renderClaraAccounts();
      page.querySelector('[data-new-account]').focus();
    };
  });
  page.querySelector('[data-new-account]').onclick = () => switchClaraAccount({login: '', origin: location.origin});
}

async function switchClaraAccount(account) {
  if (!await askConfirm('切换账号？', '当前浏览器将退出此账号，请保存正在编辑的内容。', '继续登录')) return;
  try {
    await req('/auth/logout', {method:'POST'});
    try {
      localStorage.setItem('clara-web-account-switch', String(Date.now()));
    } catch {
      // The current browser tab can still switch accounts.
    }
    closeSession();
    const origin = claraInstanceOrigin(account.origin);
    if (origin && origin !== location.origin) {
      location.assign(origin + '/');
      return;
    }
    history.replaceState(null, '', location.pathname + location.search);
    await renderAuthForm(false, account.login || '');
  } catch (error) {
    showToast(error.message);
  }
}

async function renderClaraAbout() {
  page.innerHTML = `<div class="profile-page page-stack">${backButton('my')}<h1>关于清来</h1>
    <section class="card profile-about">
      <img src="/brand/clara-mark.png" alt="" width="72" height="72">
      <h2>清来 Clara</h2><p class="muted" role="status" data-instance-version>正在读取实例版本…</p>
    </section>
    <section class="card list-card">
      <a class="list-row" href="${claraOfficialSite}" target="_blank" rel="noopener noreferrer">${claraIcon('link')}<span>官网<small>${new URL(claraOfficialSite).host}</small></span>${claraIcon('chevron')}</a>
    </section>
    <p class="muted profile-copyright">Copyright © 清来 Clara</p></div>`;
  const version = page.querySelector('[data-instance-version]');
  try {
    const instance = await req('/instance', {cache:'no-store'});
    version.textContent = instance.version ? `实例版本 ${instance.version}` : '实例版本未知';
  } catch {
    version.textContent = '暂时无法读取实例版本';
  }
}
