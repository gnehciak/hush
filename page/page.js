// Runs when the page has loaded. Hush appends a call to __hushSetCSS with clean.css.
// It can run again in the same page (Hush 1.1.1+ applies a new page.js live): the previous run is torn down first.
(() => {
  if (window.__hushTeardown) window.__hushTeardown();
  const post = m => window.webkit.messageHandlers.hush.postMessage(m);
  const ac = new AbortController();
  const on = (type, f) => addEventListener(type, f, { capture: true, signal: ac.signal });

  // GIFs (silent looping videos in embeds) never start by themselves, only under the pointer.
  on('play', e => {
    const v = e.target;
    const gif = v instanceof HTMLVideoElement && v.closest('[class*="inlineMediaEmbed_"]');
    if (gif && !gif.matches(':hover')) v.pause();
  });

  let style = document.getElementById('hush-clean');
  if (!style) {
    style = document.createElement('style');
    style.id = 'hush-clean';
    (document.head || document.documentElement).appendChild(style);
  }
  window.__hushSetCSS = css => { style.textContent = css; };
  window.__hushClean = on => { style.disabled = !on; };

  // Discord's top bar stands in for the title bar: drag it to move the window, double-click to zoom.
  const inBar = e => e.clientY < 32 && e.button === 0 &&
    !e.target.closest('button, a, input, textarea, [role=button], [role=tab], [role=switch], [contenteditable=true]');
  on('mousedown', e => { if (inBar(e) && e.detail === 1) post({ type: 'drag' }); });
  on('dblclick', e => { if (inBar(e)) post({ type: 'zoom' }); });

  // Double-click a message: edit it if it's yours, reply to it if not. Uses the message's own hover buttons.
  // Links, media, code, embeds, reactions and the edit box keep their usual double-click.
  const skip = 'a, button, img, video, pre, code, input, textarea, [role=button], [contenteditable=true], ' +
    '[class*="embed"], [class*="reactions"], [class*="attachment"]';
  const messageAt = e => (e.button !== 0 || e.target.closest(skip)) ? null : e.target.closest('li[id^="chat-messages-"]');
  const press = li => {
    const b = li.querySelector('[aria-label="Edit"]') || li.querySelector('[aria-label="Reply"]');
    if (b) b.click();
    return !!b;
  };
  on('mousedown', e => { if (e.detail === 2 && messageAt(e)) e.preventDefault(); });
  on('dblclick', e => {
    const li = messageAt(e);
    if (!li) return;
    getSelection().removeAllRanges();
    if (!press(li)) {
      // The hover buttons only exist while hovered; ask for them and try once more.
      (li.firstElementChild || li).dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
      requestAnimationFrame(() => press(li));
    }
  });

  // Voice panel: the activity button has no aria label, so CSS can't pick it. Each button's tooltip text is read from
  // Discord's component data instead; activities, soundboard and empty slots get data-hush-hide (hidden by clean.css).
  const fiberOf = el => { for (const k in el) if (k.startsWith('__reactFiber$')) return el[k]; };
  const tipsOf = el => {
    const out = [];
    for (let f = fiberOf(el), i = 0; f && i < 7; i++, f = f.return) {
      const p = f.memoizedProps || {};
      for (const k of ['text', 'tooltipText', 'aria-label', 'label']) if (typeof p[k] === 'string') out.push(p[k]);
    }
    return out.join(' ');
  };
  const unwanted = /activit|soundboard/i;
  // Tells Hush when a voice connection is up, so it never parks, restarts or hibernates the page during a call
  // (the microphone alone isn't enough: Discord can release it while you're self-muted).
  let voice = null;
  const reportVoice = panel => {
    const on = !!panel && !!panel.querySelector('[class*="rtcConnectionStatus"], [aria-label="Disconnect"]');
    if (on !== voice) { voice = on; post({ type: 'voice', on }); }
  };
  const tidyVoice = () => {
    reportVoice(document.querySelector('section[aria-label="User status and settings"]'));
    for (const row of document.querySelectorAll('section[aria-label="User status and settings"] [class*="actionButtons_"]')) {
      for (const child of row.children) {
        const btn = child.matches('button, [role=button]') ? child : child.querySelector('button, [role=button]');
        child.toggleAttribute('data-hush-hide', !btn || unwanted.test(tipsOf(btn)));
      }
    }
  };
  // Watch only the account panel, which holds the voice panel. It can be replaced, so look for it again now and then.
  let watched = null, pending = false;
  const observer = new MutationObserver(() => {
    if (pending) return;
    pending = true;
    requestAnimationFrame(() => { pending = false; tidyVoice(); });
  });
  const panelTimer = setInterval(() => {
    const panel = document.querySelector('section[aria-label="User status and settings"]');
    if (panel && panel !== watched) {
      observer.disconnect();
      observer.observe(panel, { childList: true, subtree: true });
      watched = panel;
      tidyVoice();
    }
  }, 3000);

  // Navigation inside Discord without a page load, for parking while hidden.
  window.__hushGo = path => {
    if (location.pathname === path) return;
    history.pushState(history.state, '', path);
    dispatchEvent(new PopStateEvent('popstate', { state: history.state }));
  };

  window.__hushTeardown = () => {
    ac.abort();
    observer.disconnect();
    clearInterval(panelTimer);
    document.querySelectorAll('[data-hush-hide]').forEach(el => el.removeAttribute('data-hush-hide'));
  };
})();
