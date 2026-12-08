import { createApp, h } from 'vue';
import { SliderCaptcha } from '@captcha-pro/vue';
import '@captcha-pro/vue/style.css';
import './style.css';

const api = '/api/v1';
const height = 145;
const piece = 42;
let token = '';
let app;

function mountCaptcha() {
  token = '';
  const host = document.querySelector('#captchaBox');
  if (!host) return;
  app?.unmount();
  const width = Math.max(180, Math.min(360, host.clientWidth - 20));
  const backendVerify = {
    getCaptcha: async () => {
      token = '';
      const query = new URLSearchParams({
        type: 'slider', purpose: 'login', width, height,
        sliderWidth: piece, sliderHeight: piece,
      });
      const response = await fetch(`${api}/auth/captcha?${query}`, { cache: 'no-store' });
      if (!response.ok) throw Error('验证码加载失败');
      return response.json();
    },
    verify: async data => {
      const response = await fetch(`${api}/auth/captcha/verify`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ ...data, purpose: 'login' }),
      });
      const result = await response.json();
      token = result.success ? (result.data?.authToken || '') : '';
      return result;
    },
  };
  app = createApp({
    render: () => h(SliderCaptcha, {
      width, height, sliderWidth: piece, sliderHeight: piece,
      locale: 'zh-CN', verifyMode: 'backend', backendVerify,
      onFail: () => { token = ''; },
    }),
  });
  app.mount(host);
}

window.claraAuthCaptchaSetup = mountCaptcha;
window.claraAuthCaptchaToken = () => token;
