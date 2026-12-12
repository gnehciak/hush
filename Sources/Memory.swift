import Cocoa
import WebKit
import UserNotifications
import notify

extension Controller {
    enum Memory {
        static let defaults: [String: Double] = [
            "reliefAfter": 30, "reliefEvery": 180, "reliefAboveMB": 300,
            "parkAfter": 30, "hibernateAfter": 300,
            "reloadAfter": 300, "reloadAboveMB": 500, "reloadEvery": 1200,
        ]
    }
    func memory(_ key: String) -> Double {
        if let override = Test.memoryOverrides[key] { return override }
        if key == "hibernateAfter", let chosen = Prefs.hibernateAfter { return chosen }
        return pages.current.memory[key] ?? Memory.defaults[key]!
    }
    static var trimLimitOverride: Double?
    static var trimAfterOverride: TimeInterval?

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if window.occlusionState.contains(.visible) { hiddenSince = nil; if hibernating { wake() } else { unpark() } }
        else if hiddenSince == nil { hiddenSince = Date() }
        backgroundChanged()
    }

    func appActiveChanged(_ active: Bool) {
        inactiveSince = active ? nil : (inactiveSince ?? Date())
        backgroundChanged()
    }

    // The 30-second tick only runs while Hush is in the background.
    func backgroundChanged() {
        let background = hiddenSince != nil || inactiveSince != nil
        if background, trimTimer == nil {
            let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.backgroundTick() }
            t.tolerance = 10
            RunLoop.main.add(t, forMode: .common)
            trimTimer = t
        } else if !background {
            trimTimer?.invalidate(); trimTimer = nil
        }
    }

    func backgroundTick() {
        if hibernating {
            // Nothing is open, so an app update can go in now; the new copy starts hidden and hibernates again later.
            if updater.hasUpdate, !unloading { relaunching = true; NSApp.terminate(nil); return }
            stopHelpers()
            return
        }
        if Prefs.hibernate, let hidden = hiddenSince, Date().timeIntervalSince(hidden) >= memory("hibernateAfter"), !inCall {
            hibernate()
            return
        }
        if let hidden = hiddenSince, Date().timeIntervalSince(hidden) >= memory("parkAfter") { park() }
        let since = [hiddenSince, inactiveSince].compactMap { $0 }.min()
        if let since, Date().timeIntervalSince(since) >= memory("reliefAfter"),
           Date().timeIntervalSince(lastRelief) >= memory("reliefEvery"),
           (pageMemoryMB() ?? 0) > memory("reliefAboveMB") {
            relieveMemory()
        }
        quietWork()
    }

    func pageMemoryMB() -> Double? {
        guard let pid = (web.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value, pid > 0 else { return nil }
        return footprintMB(pid)
    }

    func footprintMB(_ pid: Int32) -> Double? {
        var info = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return ok == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : nil
    }

    // Only this app's page. (WebKit's global low-memory signal frees about 130 MB more, but reaches Safari, Mail
    // and every other WebKit app, so it isn't used.)
    func relieveMemory(global: Bool = false) {
        lastRelief = Date()
        if global { notify_post("org.WebKit.lowMemory"); return }
        WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {}
        let pool = web.configuration.processPool
        let gc = NSSelectorFromString("_garbageCollectJavaScriptObjectsForTesting")
        if pool.responds(to: gc) { pool.perform(gc) }
    }

    func hibernate() {
        // Only from a signed-in Discord page, and not again for 30 minutes after an attempt found no token.
        guard !hibernating, !unloading, !inCall, let url = web.url, isDiscord(url), url.path.hasPrefix("/channels/"),
              Date().timeIntervalSince(hibernateFailedAt) > 1800 else { return }
        hibernating = true
        let back = parkedPath ?? pendingPath ?? (url.path.hasPrefix("/channels/") ? url.path : nil)
        parkedPath = nil
        pendingPath = back
        let probe = "[window.__hushSuperProps || '', document.querySelector('section[aria-label=\"User status and settings\"] [role=img][aria-label]')?.getAttribute('aria-label') || '']"
        let go = { self.web.evaluateJavaScript(probe) { r, _ in
            let found = r as? [String] ?? []
            let props = found.first.flatMap { $0.isEmpty ? nil : $0 }
            let dnd = found.count > 1 && found[1].contains("Do Not Disturb")
            // Unloading makes Discord write its token back to localStorage; a blank page on discord.com then reads it.
            self.web.loadHTMLString("", baseURL: nil)
            self.after(1.0) {
                var done = false
                self.hibernateToken = { raw in
                    guard !done else { return }
                    done = true
                    self.hibernateToken = nil
                    let token = (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed) as? String) ?? raw
                    guard token.count > 20 else {
                        NSLog("Hush: no token to hibernate with")
                        if Test.active { print("hibernate: no token") }
                        self.hibernateFailedAt = Date()
                        self.wake()
                        return
                    }
                    self.web.loadHTMLString("", baseURL: nil)
                    self.after(0.5) {
                        guard self.hibernating else { return }
                        let kill = NSSelectorFromString("_killWebContentProcessAndResetState")
                        if self.web.responds(to: kill) { self.web.perform(kill) }
                        self.web.removeFromSuperview()
                        self.stopHelpers(overMB: 0)
                        self.hibernateBadge = 0
                        self.watcher.start(token: token, superProperties: props, dnd: dnd)
                        NSLog("Hush: hibernating")
                        if Test.active { print("hibernated: token", token.count, "chars, super props", props != nil, "dnd", dnd) }
                    }
                }
                self.web.loadHTMLString("<!doctype html><script>webkit.messageHandlers.hush.postMessage({type: 'token', token: localStorage.getItem('token') || ''})</script>",
                                        baseURL: URL(string: "https://discord.com/hush-hibernate")!)
                self.after(6) { self.hibernateToken?("") }
            }
        } }
        go()
    }

    // WebKit's networking and GPU processes aren't needed with no page, but WebKit restarts the networking process
    // within seconds of it stopping, and its housekeeping grows them (to about 40 and 80 MB) over a few minutes.
    // So each one is stopped when it has grown past the limit; a fresh one is about 5 MB.
    func stopHelpers(overMB limit: Double = 20) {
        let store = WKWebsiteDataStore.default()
        let pool = web.configuration.processPool
        func pid(_ obj: NSObject, _ key: String) -> Int32 {
            obj.responds(to: NSSelectorFromString(key)) ? (obj.value(forKey: key) as? NSNumber)?.int32Value ?? 0 : 0
        }
        let net = pid(store, "_networkProcessIdentifier")
        if net > 0, footprintMB(net) ?? 0 > limit, store.responds(to: NSSelectorFromString("_terminateNetworkProcess")) {
            store.perform(NSSelectorFromString("_terminateNetworkProcess"))
        }
        let gpu = pid(pool, "_gpuProcessIdentifier")
        if gpu > 0, footprintMB(gpu) ?? 0 > limit { kill(gpu, SIGTERM) }
        let webPid = pid(web, "_webProcessIdentifier")
        if webPid > 0, footprintMB(webPid) ?? 0 > limit, pool.responds(to: NSSelectorFromString("_terminateAllWebContentProcesses")) {
            pool.perform(NSSelectorFromString("_terminateAllWebContentProcesses"))
        }
    }

    // Back to Discord's page: where the window was, or a notification's channel.
    func wake(to path: String? = nil) {
        guard hibernating else { return }
        hibernating = false
        hibernateToken = nil
        watcher.stop()
        let target = path ?? pendingPath
        pendingPath = nil
        parkedPath = nil
        NSApp.dockTile.badgeLabel = nil
        attachWeb()
        placeButtons()
        if let files = pendingFiles { pendingFiles = nil; installScripts(files) }
        web.load(URLRequest(url: URL(string: "https://discord.com" + (target ?? "/app"))!))
        coverWhileLoading(until: target ?? "/channels/@me")
        NSLog("Hush: awake")
    }

    // A watcher notification was clicked: Discord at that conversation, in front.
    func open(path: String) {
        if hibernating { wake(to: path) }
        else { web.evaluateJavaScript("window.__hushGo && window.__hushGo(\(jsString(path)))") }
        parkedPath = nil
        pendingPath = nil
        show()
    }

    func watcherNotify(_ m: WatchedMessage) {
        let note = UNMutableNotificationContent()
        note.title = m.title
        note.body = m.body
        note.threadIdentifier = m.thread
        note.userInfo = ["path": m.path]
        note.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: note, trigger: nil))
        hibernateBadge += 1
        NSApp.dockTile.badgeLabel = String(hibernateBadge)
        if Test.active { print("notify:", m.title, "|", m.body, "|", m.path) }
    }

    func park() {
        guard parkedPath == nil, pendingPath == nil, !parkSkipped, !inCall, let url = web.url, isDiscord(url) else { return }
        let path = url.path
        guard path.hasPrefix("/channels/"), path != "/channels/@me" else { relieveMemory(); return }
        // Not when scrolled up reading older messages: coming back would land at the newest ones.
        let js = """
          (() => { const s = document.querySelector('[class*="messagesWrapper"] [class*="scroller"]');
            window.__hushParkInfo = s ? [s.scrollHeight, Math.round(s.scrollTop), s.clientHeight].join(' ') : 'no scroller';
            if (s && s.scrollHeight - s.scrollTop - s.clientHeight > 80) return false;
            window.__hushGo && window.__hushGo('/channels/@me'); return true; })()
        """
        parkedPath = path
        web.evaluateJavaScript(js) { r, _ in
            if (r as? Bool) != true { self.parkedPath = nil; self.parkSkipped = true }
            if Test.active {
                self.web.evaluateJavaScript("window.__hushParkInfo") { info, _ in
                    print("park:", (r as? Bool) == true ? "parked" : "skipped (scrolled up)", info ?? "")
                }
            }
            self.after(3) { self.relieveMemory() }
        }
    }

    func unpark() {
        parkSkipped = false
        guard let path = parkedPath ?? pendingPath else { return }
        parkedPath = nil
        pendingPath = nil
        web.evaluateJavaScript("window.__hushGo && window.__hushGo(\(jsString(path)))")
    }

    // A new web process starts from Discord's baseline; a reload in the same process keeps some of what grew.
    // The page is unloaded first so Discord writes its login token back.
    func freshProcess() {
        let path = web.url.flatMap { isDiscord($0) ? $0 : nil } ?? home
        loadingFresh = true
        web.loadHTMLString("", baseURL: nil)
        after(0.6) {
            let kill = NSSelectorFromString("_killWebContentProcessAndResetState")
            if self.web.responds(to: kill) { self.web.perform(kill) }
            self.web.load(URLRequest(url: path))
        }
    }
    func trimIfNeeded() {
        guard let since = hiddenSince,
              Date().timeIntervalSince(since) >= (Self.trimAfterOverride ?? memory("reloadAfter")),
              Date().timeIntervalSince(lastReload) >= (Self.trimAfterOverride.map { _ in 0 } ?? memory("reloadEvery")),
              !inCall, let mb = pageMemoryMB(), mb > (Self.trimLimitOverride ?? memory("reloadAboveMB")) else { return }
        lastReload = Date()
        NSLog("Hush: page at %.0f MB, starting a fresh web process", mb)
        if Test.active { print("trim: fresh process at", Int(mb), "MB") }
        // The fresh page opens where Discord was parked; showing the window goes back to the channel from there.
        let back = parkedPath
        parkedPath = nil
        freshProcess()
        if let back { pendingPath = back }
    }

    // The web view is taken out of the window while hibernating: a WKWebView in a window can start a new web process
    // on its own.
    func attachWeb() {
        guard web.superview == nil, let content = window.contentView else { return }
        web.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: content.topAnchor),
            web.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // ⌘W and the close button hide the window, so messages and notifications keep coming.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    // Discord titles: "(3) Discord | #general | Server" for mentions, "• Discord | …" for unread.
    func titleChanged(_ title: String) {
        guard !hibernating else { return }
        var badge: String?
        if title.hasPrefix("("), let close = title.firstIndex(of: ")") {
            badge = String(title[title.index(after: title.startIndex)..<close])
        } else if title.hasPrefix("•") {
            badge = "•"
        }
        NSApp.dockTile.badgeLabel = badge
        let parts = title.components(separatedBy: " | ").dropFirst()
        window.title = parts.isEmpty ? "Hush" : parts.joined(separator: " – ")
    }

    // MARK: Loading
    // Waking from hibernation takes about 2.6 s to a drawn conversation. Until then the window shows a plain
    // screen in Discord's background colour with a thin bar. The bar starts slow and speeds up, reaching 90% at
    // the expected time (the average of recent wakes), creeps after that, and runs to the end once Discord is
    // drawn: bars that speed up towards the end feel shorter than steady ones.

    func coverWhileLoading(until path: String) {
        guard let content = window.contentView else { return }
        let cover = NSView(frame: content.bounds)
        cover.wantsLayer = true
        cover.layer?.backgroundColor = window.backgroundColor.cgColor
        cover.autoresizingMask = [.width, .height]
        let barWidth: CGFloat = 180, barHeight: CGFloat = 4
        let track = NSView(frame: NSRect(x: (cover.bounds.width - barWidth) / 2, y: (cover.bounds.height - barHeight) / 2,
                                         width: barWidth, height: barHeight))
        track.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        track.wantsLayer = true
        track.layer?.backgroundColor = NSColor(white: 1, alpha: 0.1).cgColor
        track.layer?.cornerRadius = barHeight / 2
        track.layer?.masksToBounds = true
        // The fill is animated by Core Animation, off the main thread, at the display's full frame rate.
        let fill = CALayer()
        fill.backgroundColor = NSColor(srgbRed: 0.345, green: 0.396, blue: 0.949, alpha: 1).cgColor
        fill.cornerRadius = barHeight / 2
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        fill.bounds = CGRect(x: 0, y: 0, width: 0, height: barHeight)
        fill.position = CGPoint(x: 0, y: barHeight / 2)
        track.layer?.addSublayer(fill)
        cover.addSubview(track)
        let label = NSTextField(labelWithString: "Waking up…")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = NSColor(white: 1, alpha: 0.6)
        label.sizeToFit()
        label.frame.origin = NSPoint(x: (cover.bounds.width - label.frame.width) / 2, y: track.frame.maxY + 10)
        label.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        cover.addSubview(label)
        content.addSubview(cover, positioned: .above, relativeTo: web)

        let saved = UserDefaults.standard.double(forKey: "wakeSeconds")
        let expected = min(max(saved > 0 ? saved : 2.6, 1), 8)
        let start = Date()
        func width(_ p: CGFloat) -> NSValue { NSValue(rect: CGRect(x: 0, y: 0, width: barWidth * p, height: barHeight)) }
        // Speeds up to 90% at the expected time, then creeps towards 97%.
        let climb = CAKeyframeAnimation(keyPath: "bounds")
        climb.values = [width(0), width(0.9), width(0.97)]
        climb.keyTimes = [0, NSNumber(value: expected / (expected + 12)), 1]
        climb.timingFunctions = [CAMediaTimingFunction(controlPoints: 0.55, 0, 1, 1),
                                 CAMediaTimingFunction(controlPoints: 0, 0, 0.2, 1)]
        climb.duration = expected + 12
        climb.fillMode = .forwards
        climb.isRemovedOnCompletion = false
        fill.add(climb, forKey: "climb")

        let channel = path.split(separator: "/").count == 3 ? String(path.split(separator: "/").last!) : nil
        let ready = channel.map { "!!document.querySelector('li[id^=\"chat-messages-\($0)-\"]')" }
            ?? "!!document.querySelector('nav[aria-label=\"Private channels\"] a[href^=\"/channels/@me/\"]')"
        func finish(drawn: Bool) {
            let took = Date().timeIntervalSince(start)
            if drawn { UserDefaults.standard.set(saved > 0 ? saved * 0.6 + took * 0.4 : took, forKey: "wakeSeconds") }
            // From wherever the bar is, a quick run to the end, then the screen fades.
            let now = fill.presentation()?.bounds ?? fill.bounds
            fill.removeAnimation(forKey: "climb")
            CATransaction.begin()
            CATransaction.setCompletionBlock {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.18
                    cover.animator().alphaValue = 0
                }, completionHandler: { cover.removeFromSuperview() })
            }
            let run = CABasicAnimation(keyPath: "bounds")
            run.fromValue = NSValue(rect: now)
            run.toValue = width(1)
            run.duration = 0.22
            run.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 1, 1)
            fill.bounds = CGRect(x: 0, y: 0, width: barWidth, height: barHeight)
            fill.add(run, forKey: "run")
            CATransaction.commit()
            if Test.active { print(String(format: "cover: removed after %.2f s (expected %.2f)", took, expected)) }
        }
        func poll() {
            web.evaluateJavaScript(ready) { r, _ in
                if (r as? Bool) == true { finish(drawn: true) }
                else if Date().timeIntervalSince(start) > 10 { finish(drawn: false) }
                else { self.after(0.1, poll) }
            }
        }
        after(0.1, poll)
    }
}
