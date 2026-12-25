import Cocoa
import WebKit
import UserNotifications
import notify

// MARK: Test mode
// HUSH_SNAPSHOT=/path.png loads the page, saves a picture of the window's web view and quits.

enum Test {
    static let snapshot = ProcessInfo.processInfo.environment["HUSH_SNAPSHOT"]
    static let dump = ProcessInfo.processInfo.environment["HUSH_DUMP"]
    static let timers = ProcessInfo.processInfo.environment["HUSH_TIMERS"] != nil
    static let trim = ProcessInfo.processInfo.environment["HUSH_TRIMTEST"] != nil
    static let memtest = ProcessInfo.processInfo.environment["HUSH_MEMTEST"] != nil
    static var nativeGaps: [Int] = []
    static var nativeTimer: Timer?
    static var firstDMPath: String?

    // A picture of the page with the window buttons drawn where they sit.
    static func shot(_ c: Controller, to path: String, done: @escaping () -> Void) {
        c.web.takeSnapshot(with: nil) { image, _ in
            guard let image else { print("shot: no picture"); done(); return }
            let size = c.web.bounds.size
            let out = NSImage(size: size, flipped: false) { _ in
                image.draw(in: NSRect(origin: .zero, size: size))
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    guard let b = c.window.standardWindowButton(kind), let rep = b.bitmapImageRepForCachingDisplay(in: b.bounds) else { continue }
                    b.cacheDisplay(in: b.bounds, to: rep)
                    NSImage(size: b.bounds.size).then { $0.addRepresentation(rep) }.draw(in: b.convert(b.bounds, to: nil))
                }
                return true
            }
            if let tiff = out.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                print("shot: saved", path)
            }
            done()
        }
    }

    // Real mouse events into the web view: hover messages to find one of mine and one of someone else's,
    // double-click each and check that an edit box or a reply bar opens. Esc closes it again; nothing is sent.
    static func doubleClickTest(_ c: Controller, done: @escaping () -> Void) {
        c.window.acceptsMouseMovedEvents = true
        NSApp.activate(ignoringOtherApps: true)
        c.window.makeKeyAndOrderFront(nil)
        func point(_ r: [String: Double]) -> NSPoint {
            let z = c.web.pageZoom
            let x = (r["x"]! + 12) * z, y = (r["y"]! + r["h"]! / 2) * z
            return c.web.convert(NSPoint(x: x, y: c.web.isFlipped ? y : c.web.bounds.height - y), to: nil)
        }
        func mouse(_ type: NSEvent.EventType, _ p: NSPoint, clicks: Int = 1) {
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: c.window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) {
                c.window.sendEvent(e)
            }
        }
        func key(_ code: UInt16, _ chars: String) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: c.window.windowNumber, context: nil, characters: chars,
                                            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) { c.window.sendEvent(e) }
            }
        }
        let list = """
          document.querySelectorAll('nav[aria-label="Private channels"] a[href^="/channels/@me/"]')[\(ProcessInfo.processInfo.environment["HUSH_DBL_DM"] ?? "0")].click();
          await new Promise(r => setTimeout(r, 3000));
          const me = document.querySelector('section[aria-label="User status and settings"] [class*="panelTitleContainer"]')?.textContent?.trim();
          let author = '';
          const rows = [...document.querySelectorAll('li[id^="chat-messages-"]')].map(li => {
            const h = li.querySelector('[id^="message-username-"]'); if (h) author = h.textContent.trim();
            const c = li.querySelector('[id^="message-content-"]'); if (!c || !c.textContent.trim()) return null;
            // A plain text node in the message (not a link, mention or emoji), and the box around its first few letters.
            const walker = document.createTreeWalker(c, NodeFilter.SHOW_TEXT, { acceptNode: n => n.textContent.trim().length > 2 && !n.parentElement.closest('a, [role=button], code, pre') ? 1 : 3 });
            const t = walker.nextNode(); if (!t) return null;
            const range = document.createRange(); range.setStart(t, 0); range.setEnd(t, Math.min(3, t.textContent.length));
            const r = range.getBoundingClientRect();
            return { id: li.id, x: r.x - 10, y: r.y, h: r.height, own: author.startsWith(me || '?') };
          }).filter(Boolean).filter(r => r.y > 60 && r.y < innerHeight - 80);
          return rows.reverse();
        """
        c.web.callAsyncJavaScript(list, arguments: [:], in: nil, in: .page) { r in
            let rects = ((try? r.get()) as? [[String: Any]] ?? []).map { d -> (String, [String: Double]) in
                (d["id"] as! String, ["x": (d["x"] as! NSNumber).doubleValue, "y": (d["y"] as! NSNumber).doubleValue, "h": (d["h"] as! NSNumber).doubleValue])
            }
            print("dbl: candidates", rects.count)
            let raw = (try? r.get()) as? [[String: Any]] ?? []
            let own = zip(rects, raw).first { ($0.1["own"] as? Bool) == true }?.0
            let other = zip(rects, raw).first { ($0.1["own"] as? Bool) == false }?.0
            print("dbl: own found", own != nil, "other found", other != nil)
            func check(_ label: String, _ target: (String, [String: Double])?, then: @escaping () -> Void) {
                guard let (id, rect) = target else { print("dbl:", label, "no message found"); then(); return }
                let p = point(rect)
                mouse(.mouseMoved, p)
                let cx = rect["x"]! + 12, cy = rect["y"]! + rect["h"]! / 2
                c.web.evaluateJavaScript("""
                  (() => { const el = document.elementFromPoint(\(cx), \(cy)); const li = document.getElementById('\(id)');
                    const skip = el && el.closest('a, button, img, video, pre, code, input, textarea, [role=button], [contenteditable=true], [class*="embed"], [class*="reactions"], [class*="attachment"]');
                    return [el ? el.tagName + '.' + String(el.className).slice(0, 40) : 'none', skip ? skip.tagName + '.' + String(skip.className).slice(0, 40) + '[' + (skip.getAttribute('role')||'') + ']' : '-',
                      !!li?.querySelector('[aria-label="Edit"]'), !!li?.querySelector('[aria-label="Reply"]'), li?.contains(el)].join(' ; '); })()
                """) { r, _ in print("dbl: under pointer", label, "→", r ?? "nil") }
                c.after(0.3) {
                    mouse(.leftMouseDown, p, clicks: 1); mouse(.leftMouseUp, p, clicks: 1)
                    mouse(.leftMouseDown, p, clicks: 2); mouse(.leftMouseUp, p, clicks: 2)
                    c.after(1.0) {
                        c.web.evaluateJavaScript("[!!document.getElementById('\(id)')?.querySelector('[role=\"textbox\"]'), /Replying to/.test(document.querySelector('form')?.textContent || ''), getSelection().toString().length]") { r, _ in
                            let v = r as? [Any] ?? []
                            print("dbl:", label, "editing", v.first ?? "?", "replying", v.count > 1 ? v[1] : "?", "selected chars", v.count > 2 ? v[2] : "?")
                            key(53, "\u{1b}")
                            c.after(0.6) {
                                key(53, "\u{1b}")
                                c.after(0.6) {
                                    c.web.evaluateJavaScript("[document.querySelectorAll('li[id^=\"chat-messages-\"] [role=\"textbox\"]').length, /Replying to/.test(document.querySelector('form')?.textContent || '')]") { r, _ in
                                        print("dbl: after Esc", r ?? "nil")
                                        then()
                                    }
                                }
                            }
                        }
                    }
                }
            }
            check("own message", own) { check("other's message", other) { done() } }
        }
    }

    // Made-up events through the watcher's notification rules (19), against a made-up READY.
    static func rules(_ c: Controller) {
        let w = Watcher()
        let ready: [String: Any] = [
            "user": ["id": "1"],
            "guilds": [
                ["id": "100", "name": "All Server", "default_message_notifications": 0,
                 "channels": [["id": "101", "name": "general", "type": 0], ["id": "102", "name": "muted-chan", "type": 0]],
                 "members": [["user": ["id": "1"], "roles": ["900"]]]],
                ["id": "200", "name": "Mentions Server", "default_message_notifications": 1,
                 "channels": [["id": "201", "name": "chat", "type": 0]],
                 "members": [["user": ["id": "1"], "roles": ["901"]]]],
                ["id": "300", "name": "Muted Server", "default_message_notifications": 0, "channels": [["id": "301", "name": "x", "type": 0]]],
            ],
            "private_channels": [
                ["id": "501", "type": 1, "recipients": [["id": "2", "username": "alice", "global_name": "Alice"]]],
                ["id": "502", "type": 3, "name": "Pals", "recipients": [["id": "2", "username": "alice"], ["id": "3", "username": "bob"]]],
                ["id": "503", "type": 1, "recipients": [["id": "4", "username": "quiet"]]],
                ["id": "504", "type": 1, "is_message_request": true, "recipients": [["id": "5", "username": "stranger"]]],
                ["id": "505", "type": 1, "is_spam": true, "recipients": [["id": "6", "username": "spammer"]]],
            ],
            "relationships": [["id": "66", "type": 2]],
            "user_guild_settings": ["entries": [
                ["guild_id": "100", "message_notifications": 3, "muted": false, "channel_overrides": [["channel_id": "102", "muted": true, "message_notifications": 3]]],
                ["guild_id": "300", "message_notifications": 0, "muted": true],
                ["guild_id": NSNull(), "message_notifications": 3, "channel_overrides": [["channel_id": "503", "muted": true, "message_notifications": 3]]],
            ]],
        ]
        w.testReady(ready, me: "1", dnd: false)
        let alice: [String: Any] = ["id": "2", "username": "alice", "global_name": "Alice"]
        let cases: [(String, [String: Any], Bool)] = [
            ("DM from Alice", ["author": alice, "channel_id": "501", "content": "hi <@1>"], true),
            ("group DM", ["author": alice, "channel_id": "502", "content": "yo"], true),
            ("muted DM", ["author": ["id": "4", "username": "quiet"], "channel_id": "503", "content": "x"], false),
            ("message request", ["author": ["id": "5", "username": "stranger"], "channel_id": "504", "content": "hey"], false),
            ("spam DM", ["author": ["id": "6", "username": "spammer"], "channel_id": "505", "content": "free nitro"], false),
            ("@silent DM", ["author": alice, "channel_id": "501", "content": "shh", "flags": 4096], false),
            ("own message", ["author": ["id": "1"], "channel_id": "501", "content": "me"], false),
            ("blocked user", ["author": ["id": "66"], "channel_id": "501", "content": "spam"], false),
            ("all-messages server", ["author": alice, "channel_id": "101", "guild_id": "100", "content": "hello"], true),
            ("muted channel", ["author": alice, "channel_id": "102", "guild_id": "100", "content": "hello"], false),
            ("mentions server, no mention", ["author": alice, "channel_id": "201", "guild_id": "200", "content": "hello"], false),
            ("mentions server, @me", ["author": alice, "channel_id": "201", "guild_id": "200", "content": "<@1> look", "mentions": [["id": "1"]]], true),
            ("mentions server, my role", ["author": alice, "channel_id": "201", "guild_id": "200", "content": "<@&901>", "mention_roles": ["901"]], true),
            ("mentions server, @everyone", ["author": alice, "channel_id": "201", "guild_id": "200", "content": "@everyone", "mention_everyone": true], true),
            ("muted server", ["author": alice, "channel_id": "301", "guild_id": "300", "content": "hi", "mentions": [["id": "1"]]], false),
            ("join message", ["author": alice, "channel_id": "101", "guild_id": "100", "type": 7], false),
        ]
        var pass = 0
        for (name, msg, want) in cases {
            let got = w.testDecide(msg)
            let ok = (got != nil) == want
            if ok { pass += 1 }
            print(ok ? "rule ok:  " : "rule FAIL:", name, got.map { "→ \($0.title) | \($0.body) | \($0.path)" } ?? "→ nothing")
        }
        let dndWatcher = Watcher()
        dndWatcher.testReady(ready, me: "1", dnd: true)
        let dndOK = dndWatcher.testDecide(cases[0].1) == nil
        print(dndOK ? "rule ok:  " : "rule FAIL:", "Do Not Disturb silences DMs")
        // Status change while hibernated: SESSIONS_REPLACE with the "all" session.
        let live = Watcher()
        live.testReady(ready, me: "1", dnd: false)
        live.testSessions([["session_id": "abc", "status": "online"], ["session_id": "all", "status": "dnd"]])
        let toDND = live.isDND && live.testDecide(cases[0].1) == nil
        live.testSessions([["session_id": "all", "status": "online"]])
        let back = !live.isDND && live.testDecide(cases[0].1) != nil
        print(toDND ? "rule ok:  " : "rule FAIL:", "status changed to Do Not Disturb")
        print(back ? "rule ok:  " : "rule FAIL:", "status changed back to online")
        print("rules:", pass + (dndOK ? 1 : 0) + (toDND ? 1 : 0) + (back ? 1 : 0), "of", cases.count + 3, "passed")
    }
    // HUSH_MEMORY='{"parkAfter":5}' overrides the memory tuning in tests.
    static let memoryOverrides: [String: Double] = {
        guard let text = ProcessInfo.processInfo.environment["HUSH_MEMORY"],
              let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return [:] }
        return obj.compactMapValues { ($0 as? NSNumber)?.doubleValue }
    }()
    static var active: Bool { snapshot != nil || dump != nil || trim || memtest }
    static var done = false

    static func loaded(_ c: Controller) {
        if !done {
            // HUSH_CLICKS="sel1;;sel2": clicks each selector's first match, 2 s apart, starting at 3 s.
            for (i, sel) in (ProcessInfo.processInfo.environment["HUSH_CLICKS"] ?? "").components(separatedBy: ";;").enumerated() where !sel.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(i) * 2) {
                    c.web.evaluateJavaScript("document.querySelector(\(jsString(sel)))?.click()")
                }
            }
            }
        // HUSH_EVAL="js": prints the value of an expression (awaited if it is a promise) 8 s after load, then quits.
        if let js = ProcessInfo.processInfo.environment["HUSH_EVAL"], !done {
            done = true
            c.window.orderFrontRegardless()   // hidden pages pause animation frames, and Discord's layers wait on them
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                // callAsyncJavaScript waits for a promise, so async expressions work too.
                c.web.callAsyncJavaScript("return await (\(js));", arguments: [:], in: nil, in: .page) { result in
                    switch result {
                    case .success(let v): print("eval:", v)
                    case .failure(let e): print("eval error:", e)
                    }
                    // What macOS has in Notification Center for Hush.
                    UNUserNotificationCenter.current().getDeliveredNotifications { list in
                        print("delivered:", list.count, "Hush active:", NSApp.isActive)
                        DispatchQueue.main.async { NSApp.terminate(nil) }
                    }
                }
            }
            return
        }
        // HUSH_UPDATETEST=1 (with HUSH_UPDATE_ANYWHERE=1): checks GitHub, installs what it finds over this copy, quits.
        if ProcessInfo.processInfo.environment["HUSH_UPDATETEST"] != nil, !done {
            done = true
            print("running", appVersion)
            c.updater.check { msg in
                print("check:", msg, "staged:", c.updater.stagedVersion ?? "none")
                print("install:", c.updater.install(), "now on disk:", Updater.version(of: Bundle.main.bundleURL) ?? "?")
                NSApp.terminate(nil)
            }
            return
        }
        // HUSH_MEMTEST="tour,hide,wait30,relief,park,show,..." runs the steps in order, printing
        // "MEM-PHASE <step> <page pid>" after each for tools/memlab.py to measure. Steps:
        //   tour (12 DMs and a server's channels, scrolling back), hide, show, relief, global (WebKit low-memory signal),
        //   park / unpark (Hush's own hidden-state handling), newprocess, reload, waitN (N seconds)
        if Test.memtest, !done {
            done = true
            c.window.orderFrontRegardless()
            let steps = (ProcessInfo.processInfo.environment["HUSH_MEMTEST"] ?? "").split(separator: ",").map(String.init)
            let phase = { (name: String) in
                let pid = (c.web.value(forKey: "_webProcessIdentifier") as? NSNumber)?.intValue ?? 0
                print("MEM-PHASE", name, pid)
            }
            let tour = """
              const wait = ms => new Promise(r => setTimeout(r, ms));
              const scrollBack = async () => { for (let i = 0; i < 4; i++) { const s = document.querySelector('[class*="messagesWrapper"] [class*="scroller"]'); if (s) s.scrollTop = 0; await wait(900); } };
              const dms = [...document.querySelectorAll('nav[aria-label="Private channels"] a[href^="/channels/@me/"]')].slice(0, 12);
              for (const a of dms) { a.click(); await wait(1200); await scrollBack(); }
              document.querySelector('[aria-label="Servers"] [data-list-item-id^="guildsnav___"]:not([class*="folderButton"])')?.click();
              await wait(2500);
              const chans = [...document.querySelectorAll('ul[aria-label="Channels"] a[href^="/channels/"]')].slice(0, 6);
              for (const a of chans) { a.click(); await wait(1200); await scrollBack(); }
              return dms.length + chans.length;
            """
            let t0 = Date()
            c.web.callAsyncJavaScript("for (let i = 0; i < 600 && !document.querySelector('nav[aria-label=\"Private channels\"] a[href^=\"/channels/@me/\"]'); i++) await new Promise(r => setTimeout(r, 50)); return 1;", arguments: [:], in: nil, in: .page) { _ in
                print("load: DM list ready", String(format: "%.1f", Date().timeIntervalSince(t0)), "s after page load")
            }
            func run(_ i: Int) {
                guard i < steps.count else { NSApp.terminate(nil); return }
                let step = steps[i]
                let next = { (delay: Double) in DispatchQueue.main.asyncAfter(deadline: .now() + delay) { phase(step); run(i + 1) } }
                switch step {
                case "tour":
                    c.web.callAsyncJavaScript(tour, arguments: [:], in: nil, in: .page) { r in print("tour:", (try? r.get()) ?? "failed"); next(5) }
                case "switch":
                    // Time from clicking a DM to its messages being on screen, for 8 DMs (each visited before, as in real use).
                    let js = """
                      const wait = ms => new Promise(r => setTimeout(r, ms));
                      const frame = () => new Promise(r => requestAnimationFrame(() => r()));
                      const links = [...document.querySelectorAll('nav[aria-label="Private channels"] a[href^="/channels/@me/"]')].slice(0, 8);
                      const times = [];
                      for (const a of links) {
                        const id = a.getAttribute('href').split('/').pop();
                        const t = performance.now();
                        a.click();
                        for (let i = 0; i < 400 && !document.querySelector('li[id^="chat-messages-' + id + '-"]'); i++) await new Promise(r => setTimeout(r, 5));
                        await frame(); await frame();
                        times.push(Math.round(performance.now() - t));
                        await wait(700);
                      }
                      return times.join(' ');
                    """
                    c.web.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { r in print("switch ms:", (try? r.get()) ?? "failed"); next(1) }
                case "rememberDM":
                    c.web.evaluateJavaScript("document.querySelector('nav[aria-label=\"Private channels\"] a[href^=\"/channels/@me/\"]')?.getAttribute('href')") { r, _ in
                        Test.firstDMPath = r as? String; print("first DM:", r != nil); next(0)
                    }
                case "where":
                    c.web.evaluateJavaScript("location.pathname + ' | ' + document.title") { r, _ in print("where:", r ?? "nil", "parked:", c.parkedPath ?? "-", "pending:", c.pendingPath ?? "-"); next(0) }
                case "hibernate": c.hibernate(); next(15)
                case "wake": c.wake(); next(10)
                case "wakeToFirstDM":
                    c.wake(to: Test.firstDMPath)
                    next(10)
                case "wakeTimed":
                    // Notification click while hibernated → the DM's messages on screen.
                    let path = Test.firstDMPath ?? "/channels/@me"
                    let id = path.split(separator: "/").last.map(String.init) ?? ""
                    let t0 = Date()
                    c.open(path: path)
                    func poll() {
                        c.web.evaluateJavaScript("!!document.querySelector('li[id^=\"chat-messages-\(id)-\"]')") { r, _ in
                            if (r as? Bool) == true { print(String(format: "wake: messages on screen after %.2f s", Date().timeIntervalSince(t0))); next(2) }
                            else if Date().timeIntervalSince(t0) > 20 { print("wake: not ready after 20 s"); next(0) }
                            else { c.after(0.05, poll) }
                        }
                    }
                    c.after(0.05, poll)
                case "clickFirstDM":
                    c.open(path: Test.firstDMPath ?? "/channels/@me")
                    next(10)
                case "fakenotify":
                    c.watcherNotify(WatchedMessage(title: "Test", body: "made-up notification", path: "/channels/@me", thread: "test"))
                    next(10)
                case "fakebadge":
                    NSApp.dockTile.badgeLabel = "3"
                    next(10)
                case "fakepost":
                    let note = UNMutableNotificationContent(); note.title = "Test"; note.body = "post only"
                    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: note, trigger: nil))
                    next(10)
                case "drop": c.watcher.testDrop(); next(15)
                case "scroll":
                    // Scrolls a busy channel up 150 px a frame for 120 frames; reports frame times.
                    let js = """
                      const wait = ms => new Promise(r => setTimeout(r, ms));
                      document.querySelector('[aria-label="Servers"] [data-list-item-id^="guildsnav___"]:not([class*="folderButton"])')?.click();
                      await wait(2500);
                      const chans = [...document.querySelectorAll('ul[aria-label="Channels"] a[href^="/channels/"]')];
                      chans[Math.min(2, chans.length - 1)]?.click();
                      await wait(2500);
                      const s = document.querySelector('[class*="messagesWrapper"] [class*="scroller"]');
                      if (!s) return 'no scroller';
                      const times = []; let last = performance.now();
                      for (let i = 0; i < 120; i++) {
                        s.scrollTop -= 150;
                        await new Promise(r => requestAnimationFrame(() => r()));
                        const now = performance.now(); times.push(now - last); last = now;
                      }
                      times.sort((a, b) => a - b);
                      const avg = times.reduce((a, b) => a + b, 0) / times.length;
                      return 'avg ' + avg.toFixed(1) + ' ms, p90 ' + times[Math.floor(times.length * 0.9)].toFixed(1) + ' ms, worst ' + times[times.length - 1].toFixed(1) + ' ms';
                    """
                    c.web.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { r in print("scroll:", (try? r.get()) ?? "failed"); next(1) }
                case let w where w.hasPrefix("swipe"): Test.swipeTest(c, own: w.hasSuffix("Own"), dx: w.hasPrefix("swipeShort") ? 4 : 10, dy: w.hasPrefix("swipeUp") ? 10 : 0) { next(1) }
                case "dbltest": Test.doubleClickTest(c) { next(1) }
                case "watchprocs":
                    let pool = c.web.configuration.processPool
                    let store = WKWebsiteDataStore.default()
                    var n = 0
                    let t0 = Date()
                    let t = Timer(timeInterval: 2, repeats: true) { timer in
                        let web = (pool.value(forKey: "_webProcessCount") as? NSNumber)?.intValue ?? -1
                        let net = (store.value(forKey: "_networkProcessIdentifier") as? NSNumber)?.intValue ?? -1
                        let gpu = (pool.value(forKey: "_gpuProcessIdentifier") as? NSNumber)?.intValue ?? -1
                        print(String(format: "procs t=%2.0f web %d net %d gpu %d", Date().timeIntervalSince(t0), web, net, gpu))
                        n += 1
                        if n >= 45 { timer.invalidate() }
                    }
                    RunLoop.main.add(t, forMode: .common)
                    next(92)
                case "watcher": print("watcher:", c.watcher.summary, "ready", c.watcher.readyAt != nil); next(0)
                case "rules": Test.rules(c); next(0)
                case let sname where sname.hasPrefix("shot"):
                    let dir = ProcessInfo.processInfo.environment["HUSH_SHOT_DIR"] ?? NSTemporaryDirectory()
                    shot(c, to: (dir as NSString).appendingPathComponent(sname + ".png")) { next(0) }
                case "fakevoice", "unfakevoice":
                    let add = step == "fakevoice"
                    c.web.evaluateJavaScript(add
                        ? "const d = document.createElement('div'); d.className = 'rtcConnectionStatus_test'; d.id = 'hush-fake-voice'; document.querySelector('section[aria-label=\"User status and settings\"]').prepend(d)"
                        : "document.getElementById('hush-fake-voice')?.remove()")
                    c.after(1) { print("voice:", c.voiceConnected, "inCall", c.inCall); next(0) }
                case "history": print("history: back", c.web.backForwardList.backList.count, "forward", c.web.backForwardList.forwardList.count); next(0)
                case "scrollup":
                    c.web.evaluateJavaScript("const s = document.querySelector('[class*=\"messagesWrapper\"] [class*=\"scroller\"]'); if (s) s.scrollTop = 0; !!s") { r, _ in print("scrollup:", r ?? "nil"); next(2) }
                case "scrolldown":
                    c.web.evaluateJavaScript("const s = document.querySelector('[class*=\"messagesWrapper\"] [class*=\"scroller\"]'); if (s) s.scrollTop = s.scrollHeight; !!s") { _, _ in next(2) }
                case "openServer":
                    c.web.evaluateJavaScript("document.querySelector('[aria-label=\"Servers\"] [data-list-item-id^=\"guildsnav___\"]:not([class*=\"folderButton\"])')?.click()"); next(3)
                case "openSettings":
                    c.web.evaluateJavaScript("document.querySelector('[aria-label=\"User Settings\"]')?.click()"); next(3)
                case "closeLayer":
                    c.web.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true}))"); next(2)
                case "hoverLast":
                    NSApp.activate(ignoringOtherApps: true)
                    c.window.acceptsMouseMovedEvents = true
                    c.window.makeKeyAndOrderFront(nil)
                    c.web.evaluateJavaScript("(() => { const li = [...document.querySelectorAll('li[id^=\"chat-messages-\"]')].pop(); const r = li.getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]; })()") { r, _ in
                        let v = (r as? [NSNumber]) ?? [0, 0]
                        let z = c.web.pageZoom
                        let y = v[1].doubleValue * z
                        let p = c.web.convert(NSPoint(x: v[0].doubleValue * z, y: c.web.isFlipped ? y : c.web.bounds.height - y), to: nil)
                        for dx in [0.0, 5.0] {
                            if let e = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: p.x + dx, y: p.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: c.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) { c.window.sendEvent(e) }
                        }
                        c.after(1) {
                            c.web.evaluateJavaScript("[...document.querySelectorAll('li[id^=\"chat-messages-\"]')].pop().querySelectorAll('[aria-label][role=button]').length + ' buttons: ' + [...[...document.querySelectorAll('li[id^=\"chat-messages-\"]')].pop().querySelectorAll('[aria-label][role=button]')].map(b => b.getAttribute('aria-label')).join(', ')") { r, _ in
                                print("hover:", r ?? "nil"); next(0)
                            }
                        }
                    }
                case "lagOn":
                    // Starts counting stalls: the page's main thread (timer gaps over 50 ms) and Hush's own (over 50 ms).
                    c.web.evaluateJavaScript("window.__lag = []; window.__lagT0 = performance.now(); window.__ready = 0; (() => { const r = () => { if (/^\\/channels\\/@me\\/\\d/.test(location.pathname) && document.querySelectorAll('li[id^=\"chat-messages-\"]').length > 5) __ready = Math.round(performance.now() - __lagT0); else setTimeout(r, 20); }; r(); })(); (() => { let last = performance.now(); const tick = () => { const n = performance.now(); if (n - last > 50) __lag.push(Math.round(n - last)); last = n; setTimeout(tick, 10); }; tick(); })(); 1")
                    Test.nativeGaps = []
                    var last = Date()
                    Test.nativeTimer?.invalidate()
                    Test.nativeTimer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
                        let gap = Date().timeIntervalSince(last) * 1000; if gap > 50 { Test.nativeGaps.append(Int(gap)) }; last = Date()
                    }
                    next(0)
                case "lagReport":
                    Test.nativeTimer?.invalidate()
                    c.web.evaluateJavaScript("'worst ' + Math.max(0, ...__lag) + ' ms, blocked ' + __lag.reduce((a, b) => a + b, 0) + ' ms in ' + __lag.length + ' stalls: ' + __lag.slice(0, 12).join(' ') + ' | chat ready after ' + __ready + ' ms'") { r, _ in
                        print("lag page:", r ?? "nil", "| app:", Test.nativeGaps.max() ?? 0, "ms worst,", Test.nativeGaps.count, "stalls", "| parked:", c.parkedPath ?? "no")
                        next(0)
                    }
                case "hoverGif":
                    // Points at the first GIF in view, then away from it: prints whether it plays and pauses.
                    NSApp.activate(ignoringOtherApps: true)
                    c.window.acceptsMouseMovedEvents = true
                    c.window.makeKeyAndOrderFront(nil)
                    let state = "(() => { const v = document.querySelector('li[id^=\"chat-messages\"] [class*=\"inlineMediaEmbed_\"] video'); return v ? 'paused ' + v.paused + ' rs ' + v.readyState + ' t ' + v.currentTime.toFixed(2) : 'no gif'; })()"
                    c.web.evaluateJavaScript("(() => { const v = document.querySelector('li[id^=\"chat-messages\"] [class*=\"inlineMediaEmbed_\"] video'); if (!v) return [0, 0]; v.scrollIntoView({block: 'center'}); const r = v.getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]; })()") { r, _ in
                        let v = (r as? [NSNumber]) ?? [0, 0]
                        let z = c.web.pageZoom
                        let y = v[1].doubleValue * z
                        let p = c.web.convert(NSPoint(x: v[0].doubleValue * z, y: c.web.isFlipped ? y : c.web.bounds.height - y), to: nil)
                        let move = { (x: CGFloat, y: CGFloat) in
                            if let e = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: c.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) { c.window.sendEvent(e) }
                        }
                        c.after(1) {
                            c.web.evaluateJavaScript(state) { before, _ in
                                let t0 = Date()
                                move(p.x, p.y); move(p.x + 3, p.y)
                                c.after(0.6) {
                                    c.web.evaluateJavaScript(state) { during, _ in
                                        move(p.x + 400, p.y + 200)
                                        c.after(0.6) {
                                            c.web.evaluateJavaScript(state) { after, _ in
                                                print("gif before:", before ?? "nil", "| hovered 0.6 s:", during ?? "nil", "| away:", after ?? "nil", String(format: "(%.1f s)", Date().timeIntervalSince(t0)))
                                                next(0)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                case "openFirstDM":
                    c.web.evaluateJavaScript("document.querySelector('nav[aria-label=\"Private channels\"] a[href^=\"/channels/@me/\"]').click()"); next(3)
                case let o where o.hasPrefix("openDM"):   // openDM3: the third conversation in the list
                    let n = (Int(o.dropFirst(6)) ?? 1) - 1
                    c.web.evaluateJavaScript("document.querySelectorAll('nav[aria-label=\"Private channels\"] a[href^=\"/channels/@me/\"]')[\(n)]?.click()"); next(4)
                case "logintest":
                    let agent = Controller.loginAgent
                    print("login: before", agent.status.rawValue)
                    do { try agent.register(); print("login: registered", agent.status.rawValue) } catch { print("login: register failed", error.localizedDescription) }
                    do { try agent.unregister(); print("login: unregistered", agent.status.rawValue) } catch { print("login: unregister failed", error.localizedDescription) }
                    next(0)
                case "toggleLowMemory": c.toggleLowMemory(NSMenuItem()); next(30)
                case "hibernated?": print("hibernating:", c.hibernating); next(0)
                case "hide": c.window.orderOut(nil); next(3)
                case "show": c.window.orderFrontRegardless(); next(3)
                case "showquick": c.window.orderFrontRegardless(); next(0.3)
                case "relief": c.relieveMemory(); next(8)
                case "global": c.relieveMemory(global: true); next(8)
                case "park": c.park(); next(8)
                case "unpark": c.unpark(); next(5)
                case "reload": c.web.reload(); next(15)
                case "newprocess": c.freshProcess(); next(20)
                case let w where w.hasPrefix("wait"): next(Double(w.dropFirst(4)) ?? 10)
                default: print("unknown step", step); next(0)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { phase("fresh"); run(0) }
            return
        }
        // HUSH_TRIMTEST=1: pretends the window has been hidden long enough and the limit is low.
        if trim, !done {
            done = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                print("page memory before:", Int(c.pageMemoryMB() ?? -1), "MB")
                c.hiddenSince = Date(timeIntervalSinceNow: -3600)
                Controller.trimAfterOverride = 0
                Controller.trimLimitOverride = 100
                c.trimIfNeeded()
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                    print("page memory after:", Int(c.pageMemoryMB() ?? -1), "MB", c.web.url?.absoluteString ?? "")
                    NSApp.terminate(nil)
                }
            }
            return
        }
        if let out = dump, !done {
            done = true
            if let path = ProcessInfo.processInfo.environment["HUSH_DUMP_PATH"] {
                c.web.evaluateJavaScript("history.pushState({}, '', '\(path)'); dispatchEvent(new PopStateEvent('popstate'))")
            }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                c.web.evaluateJavaScript(Test.timers ? "window.__hushTimers = Object.assign(window.__hushTimers, {raf: 0, timeouts: {}, intervalFires: {}})" : "1") { _, _ in }
                DispatchQueue.main.asyncAfter(deadline: .now() + (Test.timers ? 30 : 0)) {
                c.web.evaluateJavaScript(Test.timers ? "JSON.stringify(window.__hushTimers)" : dumpScript) { r, e in
                    try? ((r as? String) ?? "\(String(describing: e))").write(toFile: out, atomically: true, encoding: .utf8)
                    NSApp.terminate(nil)
                }
                }
            }
            return
        }
        guard let path = snapshot, !done else { return }
        done = true
        c.window.orderFrontRegardless()
        c.placeButtons()
        if let p = ProcessInfo.processInfo.environment["HUSH_DUMP_PATH"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                c.web.evaluateJavaScript("document.querySelector('a[href=\"\(p)\"]')?.click()")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
            c.web.evaluateJavaScript("[document.title, typeof Notification, Notification.permission, !!document.getElementById('hush-clean'), (document.getElementById('hush-clean')||{}).textContent?.length, 'blocked=' + (window.__hushBlocked && window.__hushBlocked()), location.href].join(' | ')") { r, _ in
                print("page:", r ?? "nil")
                shot(c, to: path) { NSApp.terminate(nil) }
            }
        }
    }
}

extension NSImage {
    func then(_ f: (NSImage) -> Void) -> NSImage { f(self); return self }
}

// HUSH_TIMERS=1 with HUSH_DUMP: counts timer and animation-frame callbacks by delay, from page start.
let timerCensus = """
(() => {
  const c = window.__hushTimers = { raf: 0, timeouts: {}, intervals: {}, intervalFires: {} };
  const st = window.setTimeout, si = window.setInterval, raf = window.requestAnimationFrame;
  const bucket = d => String(Math.round((+d || 0) / 50) * 50);
  window.setTimeout = function (f, d, ...a) { const b = bucket(d); c.timeouts[b] = (c.timeouts[b] || 0) + 1; return st.call(this, f, d, ...a); };
  window.setInterval = function (f, d, ...a) {
    const b = bucket(d); c.intervals[b] = (c.intervals[b] || 0) + 1;
    return si.call(this, function () { c.intervalFires[b] = (c.intervalFires[b] || 0) + 1; return typeof f === 'function' ? f.apply(this, arguments) : undefined; }, d, ...a);
  };
  window.requestAnimationFrame = function (f) { c.raf++; return raf.call(this, f); };
})();
"""

// Structure only: tags, hash-free class names, aria labels, ids and positions. No text content.
let dumpScript = """
(() => {
  const out = [];
  const cls = el => [...el.classList].join('.');
  const walk = (el, depth) => {
    if (depth > 60) return;
    const r = el.getBoundingClientRect();
    if (r.width === 0 && r.height === 0) return;
    const bits = [el.tagName.toLowerCase()];
    const c = cls(el); if (c) bits.push('.' + c);
    for (const a of ['aria-label','role','data-list-item-id','href','id']) { const v = el.getAttribute(a); if (v) bits.push(`[${a}=${v.slice(0,60)}]`); }
    bits.push(`@${Math.round(r.x)},${Math.round(r.y)} ${Math.round(r.width)}x${Math.round(r.height)}`);
    out.push(' '.repeat(depth) + bits.join(' '));
    for (const ch of el.children) if (!['svg','path','style','script'].includes(ch.tagName.toLowerCase())) walk(ch, depth + 1);
  };
  walk(document.body, 0);
  return out.join('\\n');
})();
"""

// Two-finger swipe right over a message, as real scroll events with phases. Prints how far the message moved and
// whether Discord's reply bar opened. Steps: swipe, swipeShort (under the threshold), swipeUp (diagonal), swipeOwn.
extension Test {
    static func swipeTest(_ c: Controller, own: Bool, dx: Int32, dy: Int32, done: @escaping () -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        c.window.makeKeyAndOrderFront(nil)
        let pick = """
          (() => { const me = (document.querySelector('section[aria-label="User status and settings"]')?.innerText || '').trim().split('\\n')[0];
            const list = [...document.querySelectorAll('li[id^="chat-messages-"]')].filter(l => { const n = l.querySelector('[class*="username"]')?.textContent;
              return n && l.querySelector('[id^="message-content"]')?.textContent && (me.startsWith(n) === \(own)); });
            const li = list.pop(); if (!li) return null; li.scrollIntoView({ block: 'center' }); window.__li = li; window.__max = 0;
            window.__wheels = []; addEventListener('wheel', e => window.__wheels.push([e.deltaX, e.deltaY, e.webkitDirectionInvertedFromDevice, li.contains(e.target)].join(',')), { capture: true, passive: true, once: false }); window.__w = setInterval(() => { const m = new DOMMatrix(getComputedStyle(li.firstElementChild).transform); window.__max = Math.max(window.__max, m.m41); }, 8);
            return true; })()
        """
        let place = "window.__li ? (r => [r.x + r.width / 2, r.y + r.height / 2])(window.__li.getBoundingClientRect()) : null"
        c.web.evaluateJavaScript("window.__li = null;" + pick) { _, _ in c.after(1) { c.web.evaluateJavaScript(place) { r, e in
            guard let v = r as? [NSNumber] else { print("swipe: no message", e.map { ($0 as NSError).userInfo["WKJavaScriptExceptionMessage"] ?? $0 } ?? ""); done(); return }
            let z = c.web.pageZoom, y = v[1].doubleValue * z
            let p = c.web.convert(NSPoint(x: v[0].doubleValue * z, y: c.web.isFlipped ? y : c.web.bounds.height - y), to: nil)
            if let e = NSEvent.mouseEvent(with: .mouseMoved, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: c.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) { c.window.sendEvent(e) }
            func send(_ phase: Int64, _ momentum: Int64, _ x: Int32, _ y: Int32) {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0) else { return }
                cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
                if let inverted = CGEventField(rawValue: 137) { cg.setIntegerValueField(inverted, value: 1) }   // natural scrolling
                cg.location = CGPoint(x: p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - p.y)
                if let e = NSEvent(cgEvent: cg) { c.web.scrollWheel(with: e) }
            }
            c.after(0.6) {
                send(1, 0, dx, dy)
                for i in 1...8 { c.after(Double(i) * 0.016) { send(2, 0, dx, dy) } }
                c.after(0.16) { send(4, 0, 0, 0) }
                for i in 0..<8 { c.after(0.18 + Double(i) * 0.016) { send(0, i == 0 ? 1 : 2, dx, dy) } }
                c.after(0.34) { send(0, 3, 0, 0) }
                c.after(1.4) {
                    c.web.evaluateJavaScript("clearInterval(window.__w); [Math.round(window.__max), !!document.querySelector('[class*=\"replyBar\"]'), window.__li.firstElementChild.style.transform || 'reset', document.querySelector('[role=menu]') ? 'MENU OPEN' : 'no menu', window.__wheels.length + ' wheels, first ' + window.__wheels[0]].join(' | ')") { r, e in
                        print("\(own ? "own" : "other") dx \(dx) dy \(dy): moved | reply bar | after:", r ?? e.map(String.init(describing:)) ?? "nil")
                        c.web.evaluateJavaScript("document.querySelector('[class*=\"replyBar\"] [aria-label*=\"Cancel\" i], [class*=\"replyBar\"] [class*=\"closeButton\"]')?.click()") { _, _ in done() }
                    }
                }
            }
        } } }
    }
}
