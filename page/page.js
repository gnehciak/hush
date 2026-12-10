// Runs when the page has loaded. Hush appends a call to __hushSetCSS with clean.css.
(() => {
  const post = m => window.webkit.messageHandlers.hush.postMessage(m);

  const style = document.createElement('style');
  style.id = 'hush-clean';
  (document.head || document.documentElement).appendChild(style);
  window.__hushSetCSS = css => { style.textContent = css; };
  window.__hushClean = on => { style.disabled = !on; };

  // Discord's top bar stands in for the title bar: drag it to move the window, double-click to zoom.
  const inBar = e => e.clientY < 32 && e.button === 0 &&
    !e.target.closest('button, a, input, textarea, [role=button], [role=tab], [role=switch], [contenteditable=true]');
  addEventListener('mousedown', e => { if (inBar(e) && e.detail === 1) post({ type: 'drag' }); }, true);
  addEventListener('dblclick', e => { if (inBar(e)) post({ type: 'zoom' }); }, true);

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
  addEventListener('mousedown', e => { if (e.detail === 2 && messageAt(e)) e.preventDefault(); }, true);
  addEventListener('dblclick', e => {
    const li = messageAt(e);
    if (!li) return;
    getSelection().removeAllRanges();
    if (!press(li)) {
      // The hover buttons only exist while hovered; ask for them and try once more.
      (li.firstElementChild || li).dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
      requestAnimationFrame(() => press(li));
    }
  }, true);
})();
