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

## Resources

Measured 10 Dec 2026, signed in and idle: about 1.1–1.6% CPU and 600–650 MB in all. Hush itself is 0.1% and 22 MB, and Discord's page is about 500–550 MB. Hiding the window doesn't lower it, because the page keeps its connection open for notifications. Its idle timers are light: a few every 10–30 s.

Memory (tuned by `page/manifest.json` "memory", so a push changes it): in the background (another app in front, or the window hidden or fully covered) Hush clears its memory cache and forces garbage collection after 30 s and every 3 min after that while the page is over 400 MB; this frees about 200 MB without a reload. Hidden or covered for 3 min, with no call on and the page over 550 MB, it reloads the page (a fresh page is 330–550 MB), at most once every 20 min. Calls are never interrupted. Safari's fraudulent-site lookups are off, since only Discord loads here.
