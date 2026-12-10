# Hush

Discord's web app in a plain Mac window, with the clutter and telemetry taken out. You sign in at discord.com as normal (QR code, passkey or password), so it isn't an unofficial API client and doesn't put the account at risk. It runs on WebKit (Apple's WKWebView, the engine Safari uses), not Chromium, so the app itself is a few MB.

## What it does

- Hides upsells (Nitro, Shop, Quests, gifts, stickers), the top bar's icons, extra chat header buttons (pins, add-to-DM, threads, member list, profile panel), GIF, emoji and apps in the message box (type ":" for emoji), status lines, tags and decorations in the DM list, add server, discover and download in the server list, and the voice panel's activities and soundboard. View › Show Extras (⇧⌘E) brings them back. The list is `page/clean.css`.
- Blocks Discord's telemetry: analytics ("science"), metrics, error reports and Cloudflare page-speed beacons are answered inside the page with an empty success (`page/start.js`), and `page/block.json` blocks anything that gets past.
- Double-click your own message to edit it, someone else's to reply (`page/page.js`).
- No title bar: the window buttons sit in Discord's empty top bar, which drags the window; double-click zooms.
- macOS notifications, Dock badge from the unread count, links outside Discord open in the default browser, downloads go to ~/Downloads, microphone and camera for calls, ⌘+ / ⌘- / ⌘0 zoom (remembered).
- ⌘W hides the window and Hush keeps running; the Dock icon brings it back. ⌘Q quits.

## Updates

Two layers, both from this repo (public, so installed copies need no setup):

- **Page files** (`page/`): installed copies look at the latest commit touching `page/` every 10 minutes. A newer one is downloaded by commit, so the CDN can't serve a stale copy. CSS applies at once. Script and block-list changes apply at the next page reload, which happens on its own once the window has been hidden a minute and no call is on. Pushing to `main` is all it takes. `page/manifest.json` `minApp` holds a page change back from copies older than that app version.
- **App** (Swift): `./release.sh` (or `./release.sh 1.2.0`) bumps `VERSION`, builds for Apple silicon and Intel, signs with the key in `.signing`, tags, pushes and makes a GitHub release with `Hush.zip`. Installed copies check every 6 hours (Hush › Check for Updates… checks now), download it, and check it is signed by the same certificate as themselves. The update is swapped in when the window has been hidden a minute with no call on, and Hush reopens in the background. It is also swapped in when you quit. Copies outside /Applications never update themselves.

The signing key lives only in `.signing` on the Mac mini (not in git). Back it up: a release signed with a different key is refused by installed copies.

### Developing on the Mac mini

```sh
defaults write local.hush.app devPageDir ~/Claude/Projects/mac-apps/hush/page
```

Then the Mac mini's Hush reads `page/` from the project folder. Saving `clean.css` restyles at once, and saving a script reloads the page. It also stops downloading page files from GitHub. `defaults delete local.hush.app devPageDir` undoes it.

### Installing on another Mac

```sh
curl -L https://github.com/gnehciak/hush/releases/latest/download/Hush.zip -o /tmp/Hush.zip && ditto -x -k /tmp/Hush.zip /Applications && open /Applications/Hush.app
```

Downloading with curl skips the quarantine flag, so macOS doesn't ask about an unidentified developer. A copy downloaded in a browser needs System Settings › Privacy & Security › Open Anyway once.

## Build

`./build.sh` builds `build/Hush.app`; `--install` copies it into /Applications. codesign only finds the local key while its keychain is briefly on the search list, so the script adds it for the signing and restores the list.

## Tests

Quit Hush first: Discord keeps the login token out of storage while a copy is running, so a second copy gets the login page.

- `HUSH_SNAPSHOT=/path/out.png build/Hush.app/Contents/MacOS/Hush` saves a picture of the page with the window buttons and quits; add `HUSH_DUMP_PATH=/channels/@me/<id>` to click into a DM first.
- `HUSH_DUMP=/path/dom.txt` writes the page structure (tags, classes, aria labels, positions, no message text), for updating the hide list.
- `HUSH_TIMERS=1 HUSH_DUMP=out.json` counts the page's timers over 30 s.
- `HUSH_TRIMTEST=1` runs the memory trim at once with a 100 MB limit.
- `tools/measure.py 30` measures CPU and memory of a running Hush and its WebKit helpers.

Quitting unloads the page before exiting, because Discord only writes the login token back to localStorage as the page unloads. Quit timers are run-loop timers, not DispatchQueue: when quitting from inside a main-queue block, the nested terminate loop never drained the queue.

## Memory

Measured with `tools/memlab.py` (a fixed tour of 12 DMs and a server's channels, scrolling back through history), 11 Dec 2026. Discord's page is almost all JavaScript objects and page structure (WebKit Malloc about 500 MB after the tour; compiled JS code 34 MB).

| After the tour | page | all Hush processes |
| --- | --- | --- |
| JIT on (WebKit default) | 740–810 MB | 950–1040 MB |
| Use Less Memory (JIT off) | 380–490 MB | 540–610 MB |

- **Use Less Memory** (View menu, on by default): JavaScript runs without the JIT. Costs: switching to a channel already visited takes about 235 ms instead of 150 ms; idle CPU is about 2–4% of a core instead of 1–2%. Switching restarts Hush.
- **Software drawing** (part of Use Less Memory): WebKit's accelerated drawing and canvas drawing are off, so the GPU process stays at about 12 MB instead of 80–120 MB. `HUSH_MEMTEST=scroll` (120 frames scrolling a busy channel): average frame 20.5 ms either way, 90th percentile 25 ms vs 20–22 ms; same CPU. Repeated tour runs after settling: 455–459 MB total vs 545–546 MB with accelerated drawing (about 90 MB less), tour CPU 39–40 s vs 38 s.
- **No spare web processes**: WebKit normally keeps a prewarmed web process (50–90 MB) and a process cache; Hush has one page, so both are off.
- **Parking**: 30 s after the window is fully hidden or covered (no call on), Discord is moved to its Friends page and memory is cleared, freeing the open channel's messages, images and layout (75 MB with the JIT off, 200 MB with it on). Showing the window goes straight back. A notification click goes to the notification's channel instead.
- **Fresh process**: hidden 5 min, no call, page over 500 MB, at most every 20 min: the page is unloaded (Discord writes its login token back) and a new web process starts, down to about 290 MB. A reload in the same process keeps more.
- **Hibernate When Hidden** (View menu, off by default): after 5 min hidden with no call on, Discord's page is unloaded (it writes its token back), the token is read from localStorage, the web process is shut down and `Sources/Watcher.swift` keeps one read-only gateway connection for notifications, identifying with the web client's own X-Super-Properties. It applies the account's mute and notification settings, blocks and Do Not Disturb (`HUSH_MEMTEST=rules`: 14/14). Showing the window or clicking a notification loads Discord again, at that conversation. While hibernated the web view is out of the window and WebKit's networking and GPU processes are stopped whenever they grow past 20 MB (WebKit restarts networking within seconds, so it isn't stopped outright). Measured over 8 min: all of Hush 24–33 MB, 0.2 s of CPU in total. The watcher resumes after drops (replaying missed events) and reconnects as soon as the Mac wakes. App updates install during hibernation. It is an API client, which Discord's terms don't allow, hence opt-in.
- **Cache clearing**: in the background, after 30 s and every 3 min while the page is over 300 MB: memory cache cleared and JavaScript garbage collected.
- Tried and dropped: WebKit's global low-memory signal (reaches Safari and Mail too, gains inconsistent), `content-visibility: hidden` and `display: none` on the page (30–40 MB at most).

The numbers above live in `page/manifest.json` "memory", so a push retunes installed copies. `HUSH_MEMORY='{"parkAfter":5}'` overrides them in tests; `HUSH_LAB=jit` or `nojit` forces the JIT setting.

## Resources

Measured 10 Dec 2026, signed in and idle: about 1.1–1.6% CPU and 600–650 MB in all. Hush itself is 0.1% and 22 MB, and Discord's page is about 500–550 MB. Hiding the window doesn't lower it, because the page keeps its connection open for notifications. Its idle timers are light: a few every 10–30 s.


### Hidden CPU

Hidden but awake, the page uses about 3% of a core with the JIT off (1.5% with it on). A 30 s sample shows it is Discord's own work (garbage collection and re-parsing its code while it handles live events), not Hush's cache clearing: with clearing off the CPU is the same. WebKit's hidden-page timer throttling and process suppression switches made no difference. Hibernation is the answer for long hides.

### Double-click edit and reply

`HUSH_MEMTEST=dbltest` (with `HUSH_DBL_DM=n` for the nth DM) sends real mouse events: it double-clicks the text of one of your messages and one of someone else's, checks an edit box or reply bar opened, then presses Esc. 8 of 9 passed across six DMs; the miss was a message with no Reply button. Double-clicking a name, link, mention or emoji keeps Discord's own behaviour.
