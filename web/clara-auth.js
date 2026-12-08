let claraInvitationTarget;

async function renderLogin(){
  setAuthPage('<section class="card" style="max-width:460px;margin:60px auto"><p class="muted" role="status">正在检查实例状态…</p></section>');
  try {
    const instance=await req('/instance',{cache:'no-store'});
    if(typeof instance.initialized!=='boolean')throw Error('无法识别实例状态');
    await renderAuthForm(!instance.initialized);
  } catch {
    setAuthPage('<section class="card" style="max-width:460px;margin:60px auto"><p role="alert">无法读取实例状态，请重试。</p><button class="button" onclick="renderLogin()">重试</button></section>');
  }
}
async function renderAuthForm(needsSetup,account=''){
  setAuthPage(`<section class="card" style="max-width:460px;margin:60px auto">
    <h1>${needsSetup?'初始化 Clara':'登录 Clara'}</h1>
    <form id="authForm">
      <div class="field"><label for="loginInput">用户名</label><input id="loginInput" autocomplete="username" required></div>
      <div class="field"><label for="passwordInput">密码</label><input id="passwordInput" type="password" autocomplete="${needsSetup?'new-password':'current-password'}" required></div>
      ${needsSetup?'<div class="field"><label for="confirmPasswordInput">确认密码</label><input id="confirmPasswordInput" type="password" autocomplete="new-password" required></div>':'<div class="field"><span>滑块验证</span><div id="captchaBox" aria-live="polite">正在加载验证码…</div></div>'}
      <p id="authError" class="muted" role="alert"></p>
      <button class="button" id="authSubmit" type="submit">${needsSetup?'创建管理员':'登录'}</button>
      ${needsSetup?'':'<button class="text-button" type="button" onclick="openInviteRegistration()">使用邀请口令创建账号</button>'}
    </form>
  </section>`);
  document.querySelector('#loginInput').value=account;
  document.querySelector('#authForm').onsubmit=event=>{
    event.preventDefault();
    submitAuth(needsSetup);
  };
  if(!needsSetup)window.claraAuthCaptchaSetup('login');
}

function openInviteRegistration() {
  const dialog = showDialog(`<h2>创建 Clara 账号</h2><form>
    <label class="field">你的称呼<input name="name" required autofocus></label>
    <label class="field">用户名<input name="login" autocomplete="username" required></label>
    <label class="field">密码<input name="password" autocomplete="new-password" type="password" minlength="6" required></label>
    <label class="field">邀请口令<input name="inviteToken" autocomplete="off" required></label>
    <p class="danger-text" role="alert"></p>
    <div class="actions"><button class="button secondary" type="button">取消</button><button class="button" type="submit">创建账号</button></div>
  </form>`, '创建 Clara 账号');
  const form = dialog.querySelector('form');
  const [cancel, submit] = form.querySelectorAll('button');
  cancel.onclick = () => dialog.close();
  dialog.addEventListener('cancel', event => { if (submit.disabled) event.preventDefault(); });
  form.onsubmit = async event => {
    event.preventDefault();
    if (submit.disabled) return;
    const {name, login, password, inviteToken} = Object.fromEntries(new FormData(form));
    const errorText = form.querySelector('[role=alert]');
    if (!name.trim() || !login.trim() || !inviteToken.trim()) {
      errorText.textContent = '请填写称呼、用户名和邀请口令';
      return;
    }
    cancel.disabled = submit.disabled = true;
    errorText.textContent = '';
    try {
      const created = await req('/auth/register', json('POST', {name: name.trim(), login: login.trim(), password, inviteToken: inviteToken.trim()}));
      claraInvitationTarget = created?.id && created.timelineId ? {userId:created.id, timelineId:created.timelineId} : undefined;
      dialog.close();
      await renderAuthForm(false, login.trim());
      document.querySelector('#passwordInput')?.focus();
      showToast('账号已创建，请登录');
    } catch (error) { errorText.textContent = error.message; }
    finally { cancel.disabled = submit.disabled = false; }
  };
}
async function submitAuth(needsSetup){
  const login=document.querySelector('#loginInput').value.trim();
  const password=document.querySelector('#passwordInput').value;
  const error=document.querySelector('#authError');
  const submit=document.querySelector('#authSubmit');
  if(submit.disabled)return;
  error.textContent='';
  if(!login){error.textContent='请输入用户名';return}
  const payload={login,password};
  if(needsSetup){
    if(!/^[A-Za-z0-9_.-]{3,64}$/.test(login)){error.textContent='用户名需为 3–64 位字母、数字、点、下划线或短横线';return}
    if(password.length<8){error.textContent='密码至少需要 8 位';return}
    if(password!==document.querySelector('#confirmPasswordInput').value){error.textContent='两次输入的密码不一致';return}
    payload.name=login;
  }else{
    payload.client='web';
    payload.captchaToken=window.claraAuthCaptchaToken();
    if(!payload.captchaToken){error.textContent='请先完成滑块验证';return}
  }
  submit.disabled=true;
  try{
    if(needsSetup){
      await req('/auth/setup',{method:'POST',body:JSON.stringify(payload)});
      await renderAuthForm(false,login);
      return;
    }
    state.user=(await req('/auth/login',{method:'POST',body:JSON.stringify(payload)})).user;
    if (claraInvitationTarget?.userId === state.user.id) {
      state.currentId = claraInvitationTarget.timelineId;
      history.replaceState(null, '', '#timeline');
    }
    claraInvitationTarget = undefined;
    await openSession();
  }catch(e){
    if(needsSetup&&e.status===409){await renderLogin();return}
    const retryMinutes = Math.ceil(Number(e.retryAfter) / 60);
    if (e.code === 'ip_banned' || e.code === 'ip_not_allowed') {
      error.textContent = '当前网络无法登录，请联系管理员。';
    } else if (e.code === 'rate_limited' && retryMinutes > 0) {
      error.textContent = `登录尝试过多，请在 ${retryMinutes} 分钟后重试。`;
    } else {
      error.textContent = e.message;
    }
    if(!needsSetup)window.claraAuthCaptchaSetup('login');
  }finally{submit.disabled=false}
}
