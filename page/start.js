// Runs before Discord's own code, in the main frame.
(() => {
  const post = m => window.webkit.messageHandlers.hush.postMessage(m);

  // WKWebView has no Notification API, so the page gets one that hands each notification to macOS.
  const live = new Map();
  let next = Date.now();   // unique across reloads, or a new notification would replace an old one
  class HushNotification extends EventTarget {
    constructor(title, opts = {}) {
      super();
      this.title = String(title); this.body = opts.body || ''; this.tag = opts.tag || '';
      this.icon = opts.icon || ''; this.data = opts.data;
      this.onclick = this.onclose = this.onshow = this.onerror = null;
      this.id = next++;
      live.set(this.id, this);
      post({ type: 'notify', id: this.id, title: this.title, body: this.body, tag: this.tag, silent: !!opts.silent });
    }
    close() { live.delete(this.id); post({ type: 'unnotify', id: this.id }); }
    static get permission() { return 'granted'; }
    static requestPermission(cb) { if (cb) cb('granted'); return Promise.resolve('granted'); }
  }
  Object.defineProperty(window, 'Notification', { value: HushNotification, writable: true, configurable: true });
  window.__hushClick = id => {
    const n = live.get(id); if (!n) return;
    const e = new Event('click');
    if (n.onclick) n.onclick(e);
    n.dispatchEvent(e);
  };

  // Discord's web client starts with desktop notifications off, and keeps that setting per device. Hush turns it on
  // once, before Discord reads it; after that Discord's own Settings › Notifications decides.
  try {
    if (/(^|\.)discord\.com$/.test(location.hostname) && !localStorage.getItem('hushNotificationsOn')) {
      const saved = JSON.parse(localStorage.getItem('notifications') || 'null');
      const state = saved && saved._state || { disableAllSounds: false, disabledSounds: [], ttsType: 'NEVER',
        disableUnreadBadge: false, taskbarFlash: true, notifyMessagesInSelectedChannel: false };
      state.desktopType = 'ALL';
      localStorage.setItem('notifications', JSON.stringify({ _state: state, _version: saved && saved._version || 1 }));
      localStorage.setItem('hushNotificationsOn', '1');
    }
  } catch (e) {}

  // Telemetry: analytics ("science"), metrics, error reports and Cloudflare page-speed beacons are answered
  // here with an empty success, so nothing is sent and Discord doesn't retry. block.json stops anything that slips past.
  const tracked = /\/api\/v\d+\/(science|track|metrics)|error-reporting-proxy|sentry\.io|\/cdn-cgi\/rum/;
  let blocked = 0;
  window.__hushBlocked = () => blocked;
  const open = XMLHttpRequest.prototype.open, send = XMLHttpRequest.prototype.send;
  // Discord's web client describes itself in an X-Super-Properties header on its API calls. Hush keeps a copy so its
  // hibernation watcher identifies exactly as this client does.
  const setHeader = XMLHttpRequest.prototype.setRequestHeader;
  XMLHttpRequest.prototype.setRequestHeader = function (name, value) {
    if (String(name).toLowerCase() === 'x-super-properties') window.__hushSuperProps = value;
    return setHeader.call(this, name, value);
  };
  XMLHttpRequest.prototype.open = function (method, url, ...rest) {
    this.__hushTracked = tracked.test(String(url));
    return open.call(this, method, url, ...rest);
  };
  XMLHttpRequest.prototype.send = function (body) {
    if (!this.__hushTracked) return send.call(this, body);
    blocked++;
    for (const [k, v] of [['readyState', 4], ['status', 204], ['statusText', 'No Content'], ['responseText', ''], ['response', '']])
      Object.defineProperty(this, k, { value: v, configurable: true });
    setTimeout(() => ['readystatechange', 'load', 'loadend'].forEach(t => this.dispatchEvent(new ProgressEvent(t))), 0);
  };
  const realFetch = window.fetch;
  window.fetch = function (input, init) {
    const url = typeof input === 'string' ? input : (input && input.url) || '';
    if (tracked.test(String(url))) { blocked++; return Promise.resolve(new Response(null, { status: 204 })); }
    return realFetch.apply(this, arguments);
  };
  const beacon = navigator.sendBeacon && navigator.sendBeacon.bind(navigator);
  if (beacon) navigator.sendBeacon = (url, data) => tracked.test(String(url)) ? (blocked++, true) : beacon(url, data);
})();
