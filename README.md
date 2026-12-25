# Hush

Discord's web app in a plain Mac window, with the clutter and telemetry taken out and memory kept down. You sign in at discord.com as normal (QR code, passkey or password). It runs on WebKit (Apple's WKWebView, the engine Safari uses), not Chromium, so the app itself is a few MB.

## What it does

- **Less clutter.** Hides upsells (Nitro, Shop, Quests, gifts, stickers) and closes Nitro promo pop-ups, the top bar's icons, extra chat header buttons (add-to-DM, threads, member list, profile panel, notification settings), GIF, emoji and apps in the message box (type ":" for emoji), status lines, tags and decorations in the DM list, invite and create-channel buttons, add server, discover and download in the server list, and the voice panel's activities and soundboard. GIFs in the chat are 120 pt thumbnails that play only under the pointer (click for full size). View › Show Extras (⇧⌘E) brings them back. The list is `page/clean.css`; the voice panel's activity button has no label, so `page/page.js` finds it by its tooltip text.
- **No telemetry.** Analytics ("science"), metrics, error reports and Cloudflare page-speed beacons are answered inside the page with an empty success (`page/start.js`); `page/block.json` blocks anything that gets past.
- **Double-click** your own message to edit it, someone else's to reply. Names, links, mentions and emoji keep Discord's own double-click.
- **No title bar.** The window buttons sit in Discord's empty top bar, which drags the window; double-click zooms.
- macOS notifications, Dock badge from the unread count, links outside Discord open in the default browser, downloads go to ~/Downloads, microphone and camera for calls, ⌘+ / ⌘- / ⌘0 zoom (remembered).
- ⌘W hides the window and Hush keeps running; the Dock icon brings it back. ⌘Q quits.
- **Open at Login** (Hush menu): a launchd agent inside the app (`SMAppService.agent`, `Contents/Library/LaunchAgents`) starts Hush hidden at login, so notifications arrive without a window. Only one copy runs: a second one quits at launch (launchd starts one straight away when the option is turned on).

## Memory

Measured on 11 Dec 2026 with `tools/memlab.py` (a fixed tour of 12 DMs and a server's channels, scrolling back through history). Discord's page is almost all JavaScript objects and page structure.

| | Discord's page | all of Hush |
| --- | --- | --- |
| After the tour, WebKit defaults | 740–810 MB | 950–1040 MB |
| After the tour, Use Less Memory | 370–490 MB | 455–610 MB |
| Hidden a while (parked, fresh process) | about 290 MB | about 400 MB |
| Hibernated | none | 24–33 MB |

- **Use Less Memory** (View menu, on by default; switching restarts Hush):
  - JavaScript runs without the JIT: about 300 MB less. Switching to a channel already visited takes about 235 ms instead of 150 ms, and idle CPU is about 2–4% of a core instead of 1–2%.
  - The page is drawn on the CPU (accelerated and canvas drawing off): WebKit's GPU process stays at about 12 MB instead of 80–120 MB, about 90 MB less in total. Scrolling a busy channel: average frame 20.5 ms either way, 90th percentile 25 ms vs 20–22 ms.
- **No spare web processes.** WebKit normally keeps a prewarmed web process (50–90 MB) and a process cache; Hush has one page, so both are off.
- **Cache clearing.** In the background (another app in front, or the window hidden or fully covered), after 30 s and every 3 min while the page is over 300 MB: memory cache cleared and JavaScript garbage collected.
- **Parking.** 10 min after the window is fully hidden or covered, with no call on, Discord moves to its Friends page and memory is cleared, freeing the open channel's messages, images and layout (75 MB with the JIT off, 200 MB with it on). Showing the window goes straight back; a notification click goes to its own channel instead.
- **Fresh process.** Hidden 30 min, no call, page over 500 MB, at most every 20 min: the page is unloaded (Discord writes its login token back) and a new web process starts, down to about 290 MB. A reload in the same process keeps more.
- **Swipe right to reply.** Two fingers on any message, yours included; lift past the arrow. `HushWebView.scrollWheel` tells `page/page.js` when the fingers touch and lift. WebKit's swipe to go back is off (Go › Back is ⌘[). Test steps: `swipe`, `swipeShort`, `swipeUp`, `swipeOwn`, after `openDM3`.
- **Notifications.** `page/start.js` gives Discord a Notification API that hands each one to macOS. Discord's web client keeps desktop notifications off per device until asked, so Hush turns them on once; Discord's Settings › Notifications decides after that. macOS hides banners while the screen is shared unless System Settings › Notifications allows them.
- **Hibernate When Hidden** (View menu, Never by default; after 1, 5, 15 or 30 minutes or 1 hour hidden). After that long hidden with no call on, Discord's page is unloaded, the login token is read back from localStorage, the web process is shut down, and `Sources/Watcher.swift` keeps one read-only gateway connection for notifications. It identifies with the web client's own X-Super-Properties, sends nothing but identify/resume and heartbeats, and makes no API calls. Notifications follow the account's own settings: muted servers, channels and categories, per-server and per-channel levels, @everyone and role suppression, blocked users, and Do Not Disturb (including changes made on another device while hibernated). The watcher resumes after drops, replaying what was missed, and reconnects as soon as the Mac wakes. While hibernated the web view is out of the window, and WebKit's networking and GPU processes are stopped whenever they grow past 20 MB (WebKit restarts networking within seconds, so it isn't stopped outright). App updates install during hibernation. Showing the window or clicking a notification loads Discord again, at that conversation (about 2.6 s to drawn messages, with a plain screen and a loading bar until then; the bar speeds up towards the end, timed from recent wakes). It is an API client, which Discord's terms don't allow, hence opt-in with a warning.

The numbers live in `page/manifest.json` "memory", so a push retunes installed copies.

Tried and dropped: WebKit's global low-memory signal (reaches Safari and Mail too, gains inconsistent), `content-visibility: hidden` and `display: none` on the page (30–40 MB at most), WebKit's hidden-page timer throttling and process suppression (no change), blocking avatar decorations, profile effects, nameplates and badges (under 5 MB).

Hidden but awake, the page uses about 3% of a core with the JIT off (1.5% with it on). A sample shows Discord's own work (garbage collection and re-parsing its code while it handles live events), not Hush's cache clearing. Hibernation is the answer for long hides.

## Updates

Two layers, both from this public repo, so installed copies need no setup:

- **Page files** (`page/`): installed copies look at the latest commit touching `page/` every 10 minutes and download it by commit, so the CDN can't serve a stale copy. CSS and `page.js` apply at once in the open page (`page.js` tears down its previous run). `start.js` and `block.json` apply at the next page load, which happens on its own once the window has been hidden a minute with no call on. Pushing to `main` is all it takes. `page/manifest.json` `minApp` holds a page change back from copies older than that app version.
- **App** (Swift): `./release.sh` (or `./release.sh 1.4.0`) bumps `VERSION`, builds for Apple silicon and Intel, signs with the key in `.signing`, tags, pushes and makes a GitHub release with `Hush.zip`. Installed copies check every 6 hours (Hush › Check for Updates… checks now), download it, and check it is signed by the same certificate as themselves. The update goes in when the window has been hidden a minute with no call on (Hush reopens in the background), while hibernated, or at quit. Copies outside /Applications never update themselves.

The signing key lives only in `.signing` on the Mac mini (not in git). Back it up: a release signed with a different key is refused by installed copies.

### Installing on another Mac

```sh
curl -L https://github.com/gnehciak/hush/releases/latest/download/Hush.zip -o /tmp/Hush.zip && ditto -x -k /tmp/Hush.zip /Applications && open /Applications/Hush.app
```

Downloading with curl skips the quarantine flag, so macOS doesn't ask about an unidentified developer. A copy downloaded in a browser needs System Settings › Privacy & Security › Open Anyway once.

## Developing

```sh
defaults write local.hush.app devPageDir ~/Claude/Projects/mac-apps/hush/page
```

Then Hush reads `page/` from the project folder: saving `clean.css` or `page.js` applies at once, saving `start.js` or `block.json` reloads the page, and page files stop coming from GitHub. `defaults delete local.hush.app devPageDir` undoes it.

`./build.sh` builds `build/Hush.app`; `--install` copies it into /Applications. codesign only finds the local key while its keychain is briefly on the search list, so the script adds it for the signing and restores the list.

Sources: `main.swift` (window, page, navigation, notifications), `Memory.swift` (cache clearing, parking, fresh process, hibernation), `Watcher.swift` (gateway watcher and notification rules), `Page.swift` (page files: dev folder, GitHub, built-in), `Updater.swift`, `Menu.swift`, `WebKitOptions.swift` (JIT, spare processes), `Test.swift`.

## Tests

Quit Hush first: Discord keeps the login token out of storage while a copy is running, so a second copy gets the login page. Tests run `build/Hush.app` and use your signed-in account; nothing is sent.

`tools/memlab.py label "HUSH_LAB flags" "steps"` runs the steps and measures every process macOS holds Hush responsible for (`tools/responsible.c`) after each one. Steps (`Test.swift`):

| step | does |
| --- | --- |
| `tour` | 12 DMs and a server's channels, scrolling back through history |
| `switch` | times opening 8 DMs (ms each) |
| `scroll` | 120 frames scrolling a busy channel; frame times |
| `hide`, `show`, `waitN` | window and time |
| `relief`, `park`, `unpark`, `newprocess`, `reload` | memory actions |
| `hibernate`, `wake`, `drop`, `watcher` | hibernation, a dropped gateway connection, watcher state |
| `rememberDM`, `clickFirstDM`, `where` | a notification click into a DM; where Discord is |
| `rules` | 16 made-up events through the watcher's notification rules |
| `dbltest` | real mouse double-clicks on your message and someone else's (`HUSH_DBL_DM=n` picks the DM); Esc after |

`HUSH_LAB=jit|nojit|accel|noaccel` forces those settings; `HUSH_MEMORY='{"parkAfter":5}'` overrides the memory numbers; `HUSH_DEVPAGE=/path` uses another page folder.

Other modes: `HUSH_SNAPSHOT=out.png` (a picture with the window buttons; `HUSH_DUMP_PATH` or `HUSH_CLICKS="sel;;sel"` to go somewhere first), `HUSH_DUMP=dom.txt` (page structure: tags, classes, aria labels, positions, no message text), `HUSH_EVAL="js"` (prints an expression, awaited), `HUSH_TRIMTEST=1`, `HUSH_UPDATETEST=1` with `HUSH_UPDATE_ANYWHERE=1`.

Results from 11 Dec 2026: rules 16/16; double-click 8 of 9 across six DMs (the miss had no Reply button); quiet update 1.3.1 → 1.3.2 swapped in about a minute after hiding and reopened in the background; a copy signed with another key is refused.

## Notes

- Quitting unloads the page before exiting, because Discord only writes the login token back to localStorage as the page unloads. Quit timers are run-loop timers, not DispatchQueue: quitting from inside a main-queue block runs a nested loop that never drains the queue.
- WebKit content rules don't accept `|` alternation; `block.json` has one rule per path.
- Pages in hidden windows pause animation frames, and Discord's settings and layers wait on them, so tests that drive the UI show the window.
