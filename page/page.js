// Runs when the page has loaded. Hush appends a call to __hushSetCSS with clean.css.
// It can run again in the same page (Hush 1.1.1+ applies a new page.js live): the previous run is torn down first.
(() => {
  if (window.__hushTeardown) window.__hushTeardown();
  const post = m => window.webkit.messageHandlers.hush.postMessage(m);
  const ac = new AbortController();
  const on = (type, f) => addEventListener(type, f, { capture: true, signal: ac.signal });

  // GIFs (silent looping videos in embeds) never start by themselves, only under the pointer. Discord leaves them
  // unloaded until they play, so each one would wait seconds on hover: they load as soon as they appear instead.
  const gifOf = v => v instanceof HTMLVideoElement && v.closest('[class*="inlineMediaEmbed_"]');
  on('play', e => { const gif = gifOf(e.target); if (gif && !gif.matches(':hover')) e.target.pause(); });
  const preload = v => { if (v.preload !== 'auto') { v.preload = 'auto'; v.load(); } };
  on('loadstart', e => { if (gifOf(e.target)) preload(e.target); });
  document.querySelectorAll('[class*="inlineMediaEmbed_"] video').forEach(preload);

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

  // Two-finger swipe right on a message: reply to it. The message follows the fingers, and lifting them past the
  // threshold replies. Hush reports when fingers touch and lift (__hushFingers), so momentum doesn't count; an app
  // too old to do that ends a swipe when the events stop. The wheel listener is passive, so scrolling stays fast.
  const far = 56;
  let swipe = null, fingers = null, stopTimer = 0, arrow = null;
  const sideways = el => {
    for (; el && el !== document.body; el = el.parentElement)
      if (el.scrollWidth > el.clientWidth + 1 && /auto|scroll/.test(getComputedStyle(el).overflowX)) return true;
    return false;
  };
  const frames = (n, f) => requestAnimationFrame(() => { if (!f() && n > 1) frames(n - 1, f); });
  const reply = li => {
    (li.firstElementChild || li).dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
    frames(10, () => {
      const b = li.querySelector('[aria-label="Reply"]');
      if (b) { b.click(); return true; }
      // Your own messages only have Reply inside the More menu: use it there, with the menu kept out of sight.
      const more = li.querySelector('[aria-label="Edit"]') && li.querySelector('[aria-label="More"]');
      if (!more) return false;
      const hide = document.createElement('style');
      hide.textContent = '[role=menu] { opacity: 0 !important; }';
      document.head.appendChild(hide);
      setTimeout(() => hide.remove(), 600);
      more.click();
      frames(30, () => { const r = document.getElementById('message-actions-reply'); if (r) r.click(); return !!r; });
      return true;
    });
  };
  const drawSwipe = () => {
    const { li, x } = swipe, body = li.firstElementChild;
    if (!body) return;
    if (!arrow) {
      arrow = document.createElement('div');
      arrow.style.cssText = 'position:fixed;z-index:99;width:24px;height:24px;pointer-events:none;color:var(--text-default,#888)';
      arrow.innerHTML = '<svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
        'stroke-linecap="round" stroke-linejoin="round"><path d="M9 6 4 11l5 5"/><path d="M4 11h9a7 7 0 0 1 7 7"/></svg>';
      document.body.appendChild(arrow);
    }
    const d = x < far ? Math.max(x, 0) : far + Math.min((x - far) * 0.2, 16);
    const r = li.getBoundingClientRect(), p = Math.min(d / far, 1);
    body.style.transition = 'none';
    body.style.transform = `translateX(${d}px)`;
    arrow.style.left = r.left + 16 + 'px';
    arrow.style.top = r.top + r.height / 2 - 12 + 'px';
    arrow.style.opacity = p * p;
    arrow.style.transform = `scale(${0.6 + 0.4 * p})`;
    const ready = x >= far;
    if (ready && !swipe.ready) post({ type: 'tap' });
    swipe.ready = ready;
  };
  const endSwipe = cancelled => {
    clearTimeout(stopTimer);
    const s = swipe;
    swipe = null;
    if (arrow) { arrow.remove(); arrow = null; }
    if (!s || s.axis !== 'x') return;
    const body = s.li.firstElementChild;
    if (body) {
      body.style.transition = 'transform .2s cubic-bezier(.2,.8,.2,1)';
      body.style.transform = 'translateX(0)';
      setTimeout(() => { if (!swipe || swipe.li !== s.li) { body.style.transition = ''; body.style.transform = ''; } }, 220);
    }
    if (s.ready && !cancelled) reply(s.li);
  };
  window.__hushFingers = (down, cancelled) => {
    if (fingers === null) clearTimeout(stopTimer);
    fingers = down;
    if (!down) endSwipe(cancelled);
  };
  addEventListener('wheel', e => {
    if (fingers === false) return;
    if (!swipe) swipe = { li: e.target.closest && e.target.closest('li[id^="chat-messages-"]'), from: e.target, x: 0, y: 0, axis: null };
    swipe.x += e.webkitDirectionInvertedFromDevice ? -e.deltaX : e.deltaX;
    swipe.y += Math.abs(e.deltaY);
    if (!swipe.axis && Math.abs(swipe.x) + swipe.y > 8)
      swipe.axis = swipe.li && swipe.x > 2 * swipe.y && !sideways(swipe.from) ? 'x' : 'none';
    if (swipe.axis === 'x') drawSwipe();
    if (fingers === null) { clearTimeout(stopTimer); stopTimer = setTimeout(endSwipe, 140); }
  }, { capture: true, passive: true, signal: ac.signal });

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

  // Nitro promos that pop up on their own (holiday gifting and the like) are closed as they appear, with their own Close
  // button, so Discord counts them as seen. clean.css hides them meanwhile.
  const closePromos = () => {
    for (const d of document.querySelectorAll('[role=dialog]')) {
      if (!d.querySelector('img[src*="/promotions/"], h1[data-text-variant^="nitro"]')) continue;
      const close = d.querySelector('[aria-label="Close"]');
      if (close) close.click();
      else d.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true }));
    }
  };
  let layers = [], layersPending = false;
  const layerObserver = new MutationObserver(() => {
    if (layersPending) return;
    layersPending = true;
    requestAnimationFrame(() => { layersPending = false; closePromos(); });
  });
  const watchLayers = () => {
    const now = [...document.querySelectorAll('[class*="layerContainer_"]')];
    if (now.length === layers.length && now.every((l, i) => l === layers[i])) return;
    layerObserver.disconnect();
    for (const l of now) layerObserver.observe(l, { childList: true, subtree: true });
    layers = now;
    closePromos();
  };
  watchLayers();
  const layerTimer = setInterval(watchLayers, 3000);

  // Navigation inside Discord without a page load, for parking while hidden.
  window.__hushGo = path => {
    if (location.pathname === path) return;
    history.pushState(history.state, '', path);
    dispatchEvent(new PopStateEvent('popstate', { state: history.state }));
  };

  window.__hushTeardown = () => {
    ac.abort();
    endSwipe(true);
    observer.disconnect();
    clearInterval(panelTimer);
    layerObserver.disconnect();
    clearInterval(layerTimer);
    document.querySelectorAll('[data-hush-hide]').forEach(el => el.removeAttribute('data-hush-hide'));
  };
})();
