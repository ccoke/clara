const claraTheme = (() => {
  const key = 'clara-theme';
  const system = matchMedia('(prefers-color-scheme: dark)');
  const get = () => localStorage.getItem(key) || 'system';
  const apply = () => {
    const dark = get() === 'dark' || (get() === 'system' && system.matches);
    document.documentElement.dataset.theme = dark ? 'dark' : 'light';
    document.querySelector('meta[name="theme-color"]')?.setAttribute('content', dark ? '#1b1714' : '#fbf6ef');
  };
  system.addEventListener('change', apply);
  window.addEventListener('storage', event => { if (event.key === key) apply(); });
  apply();
  return {get, set(mode) { localStorage.setItem(key, mode); apply(); }};
})();

const claraIconPaths = {
  home:'<path d="m3 10 9-7 9 7v10a1 1 0 0 1-1 1h-5v-7H9v7H4a1 1 0 0 1-1-1z"/>',
  search:'<circle cx="10.5" cy="10.5" r="6.5"/><path d="m16 16 4.5 4.5"/>',
  plus:'<path d="M12 5v14M5 12h14"/>',
  'add-circle':'<circle cx="12" cy="12" r="9"/><path d="M12 7v10m-5-5h10"/>',
  bell:'<path d="M18 8a6 6 0 0 0-12 0c0 7-3 7-3 9h18c0-2-3-2-3-9m-8 12a2 2 0 0 0 4 0"/>',
  user:'<circle cx="12" cy="7" r="4"/><path d="M4 21v-2a5 5 0 0 1 5-5h6a5 5 0 0 1 5 5v2z"/>',
  back:'<path d="m12 19-7-7 7-7M5 12h14"/>',
  chevron:'<path d="m9 5 7 7-7 7"/>',
  link:'<path d="M10 13a4 4 0 0 0 6 .5l4-4a4 4 0 0 0-5.5-5.8l-2 2m1.5 5.3a4 4 0 0 0-6-.5l-4 4a4 4 0 0 0 5.5 5.8l2-2"/>',
  copy:'<rect x="8" y="7" width="12" height="14" rx="1"/><path d="M16 3H4v14"/>',
  external:'<path d="M13 4h7v7m0-7-9 9m7 0v7H4V6h7"/>',
  settings:'<path d="m10 3-.6 2.6-2 .9L5 5.6 3 9l2 1.8v2.4L3 15l2 3.4 2.4-.9 2 .9L10 21h4l.6-2.6 2-.9 2.4.9 2-3.4-2-1.8v-2.4L21 9l-2-3.4-2.4.9-2-.9L14 3z"/><circle cx="12" cy="12" r="3"/>',
  logout:'<path d="M10 17l5-5-5-5m5 5H3m10-8h7v16h-7"/>',
  sun:'<circle cx="12" cy="12" r="4"/><path d="M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1 1m12 12 1 1M5 19l1-1M18 6l1-1"/>',
  more:'<circle cx="5" cy="12" r="1"/><circle cx="12" cy="12" r="1"/><circle cx="19" cy="12" r="1"/>',
  'more-vertical':'<circle cx="12" cy="5" r="1"/><circle cx="12" cy="12" r="1"/><circle cx="12" cy="19" r="1"/>',
  server:'<rect x="3" y="4" width="18" height="7" rx="2"/><rect x="3" y="13" width="18" height="7" rx="2"/><path d="M7 7.5h1m-1 9h1"/>',
  storage:'<ellipse cx="12" cy="5" rx="8" ry="3"/><path d="M4 5v14c0 4 16 4 16 0V5M4 12c0 4 16 4 16 0"/>',
  sparkles:'<path d="m11 3 2.2 6.8L20 12l-6.8 2.2L11 21l-2.2-6.8L2 12l6.8-2.2zM19 2v5m-2.5-2.5h5"/>',
  edit:'<path d="m15 5 4 4M4 20l4-1 12-12-4-4L4 15z"/>',
  clock:'<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>',
  shield:'<path d="M12 22s8-4 8-11V5l-8-3-8 3v6c0 7 8 11 8 11zM9 12l2 2 4-4"/>',
  trash:'<path d="M3 6h18M9 6V3h6v3M5 6l1 15h12l1-15M10 10v7m4-7v7"/>',
  members:'<circle cx="9" cy="7" r="3"/><path d="M2 20v-2a5 5 0 0 1 5-5h4a5 5 0 0 1 5 5v2zM16 4a3 3 0 1 1 0 6m2 3a5 5 0 0 1 4 5v2h-3"/>',
  archive:'<path d="M4 9v12h16V9M9 13h6"/><rect x="2" y="3" width="20" height="6" rx="1"/>',
  timeline:'<path d="m3 17 6-6 4 3 8-8"/><circle cx="3" cy="17" r="1"/><circle cx="9" cy="11" r="1"/><circle cx="13" cy="14" r="1"/><circle cx="21" cy="6" r="1"/>',
  calendar:'<rect x="3" y="5" width="18" height="16" rx="2"/><path d="M7 3v4m10-4v4M3 10h18"/>',
  close:'<path d="m6 6 12 12M18 6 6 18"/>',
  check:'<path d="m5 12 4 4L19 6"/>',
  share:'<path d="M12 15V3m-4 4 4-4 4 4M7 11H4v10h16V11h-3"/>',
  star:'<path d="m12 3 2.7 5.5 6.1.9-4.4 4.3 1 6.1-5.4-2.9-5.4 2.9 1-6.1-4.4-4.3 6.1-.9z"/>',
  heart:'<path d="M12 20C3 14 1 8 5 5c2-2 5-1 7 1 2-2 5-3 7-1 4 3 2 9-7 15z"/>',
  comment:'<path d="M21 11a9 8 0 0 1-9 8H3l2-4a8 8 0 1 1 16-4z"/>',
  pin:'<path d="M20 10c0 5-8 11-8 11s-8-6-8-11a8 8 0 1 1 16 0z"/><circle cx="12" cy="10" r="2.5"/>',
  play:'<path d="m8 5 12 7-12 7z"/>',
  download:'<path d="M12 3v12m-5-5 5 5 5-5M4 16v4h16v-4"/>',
  image:'<rect x="3" y="3" width="18" height="18" rx="2"/><circle cx="8" cy="8" r="1.5"/><path d="m3 17 5-5 4 4 3-3 6 6"/>',
};
function claraIcon(name) {
  return '<svg class="clara-icon" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
    (claraIconPaths[name] || claraIconPaths.chevron) + '</svg>';
}
