import Cocoa
import WebKit
import UserNotifications
import notify

// Hush: Discord's own web app in a plain native window, with the upsells hidden.
// You sign in to discord.com as normal, so this is not a third-party API client.

let home = URL(string: "https://discord.com/app")!
let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.1 Safari/605.1.15"

func isDiscord(_ url: URL?) -> Bool {
    guard let host = url?.host?.lowercased() else { return false }
    return ["discord.com", "discordapp.com"].contains { host == $0 || host.hasSuffix("." + $0) }
}

// Calls a private Objective-C setter that takes a BOOL, if the object has it.
func setPrivateBool(_ obj: NSObject, _ selector: String, _ value: Bool) {
    let sel = NSSelectorFromString(selector)
    guard obj.responds(to: sel), let m = class_getInstanceMethod(type(of: obj), sel) else { return }
    typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
    unsafeBitCast(method_getImplementation(m), to: Setter.self)(obj, sel, value)
}

func jsString(_ s: String) -> String {
    let data = try! JSONSerialization.data(withJSONObject: [s])
    let json = String(data: data, encoding: .utf8)!
    return String(json.dropFirst().dropLast())
}

// MARK: Prefs

enum Prefs {
    static var clean: Bool {
        get { UserDefaults.standard.object(forKey: "clean") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "clean") }
    }
    // Use Less Memory: JavaScript without the JIT (about 300 MB less after an hour of use; channels open ~0.1 s
    // slower and idle CPU is about 2–4% instead of 1–2%). Takes effect at launch.
    static var lowMemory: Bool {
        get { UserDefaults.standard.object(forKey: "lowMemory") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "lowMemory") }
    }
    // Hibernate When Hidden: after a long hide, Discord's page is shut down and a small read-only gateway watcher
    // keeps notifications coming. Off by default: it is an API client, which Discord's terms don't allow.
    static var hibernate: Bool {
        get { UserDefaults.standard.bool(forKey: "hibernate") }
        set { UserDefaults.standard.set(newValue, forKey: "hibernate") }
    }
    static var zoom: Double {
        get { UserDefaults.standard.object(forKey: "zoom") as? Double ?? 1 }
        set { UserDefaults.standard.set(newValue, forKey: "zoom") }
    }
}

// MARK: Window

// Remembers the last click so a drag that starts in Discord's top bar can move the window.
final class HushWebView: WKWebView {
    var lastMouseDown: NSEvent?
    override func mouseDown(with event: NSEvent) {
        lastMouseDown = event
        super.mouseDown(with: event)
    }
}

final class Controller: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate,
                        WKScriptMessageHandler, WKDownloadDelegate, UNUserNotificationCenterDelegate {
    let window: NSWindow
    let web: HushWebView
    var titleWatch: NSKeyValueObservation?
    let pages = PageStore()
    let updater = Updater()
    var loadKey = ""
    var pendingFiles: PageFiles?
    var pageScript = ""
    var reloadWhenQuiet = false

    override init() {
        let config = WKWebViewConfiguration()
        if let pool = Lab.processPool() { config.processPool = pool }
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.preferences.isFraudulentWebsiteWarningEnabled = false
        // Use Less Memory also draws the page on the CPU instead of in WebKit's GPU process: the GPU process stays
        // at about 12 MB instead of 80–120 MB; scrolling measured the same on average (90th percentile 25 ms vs 20–22 ms).
        if Lab.flags.contains("noaccel") || (Prefs.lowMemory && !Lab.flags.contains("accel")) {
            setPrivateBool(config.preferences, "_setAcceleratedDrawingEnabled:", false)
            setPrivateBool(config.preferences, "_setCanvasUsesAcceleratedDrawing:", false)
        }
        if Lab.flags.contains("throttle") {
            for sel in ["_setHiddenPageDOMTimerThrottlingEnabled:", "_setHiddenPageDOMTimerThrottlingAutoIncreases:",
                        "_setPageVisibilityBasedProcessSuppressionEnabled:"] {
                setPrivateBool(config.preferences, sel, true)
            }
        }
        let ucc = config.userContentController

        web = HushWebView(frame: .zero, configuration: config)
        web.customUserAgent = safariUA
        web.allowsBackForwardNavigationGestures = true
        web.allowsMagnification = true
        web.pageZoom = Prefs.zoom
        web.setValue(false, forKey: "drawsBackground")

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 780),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 480, height: 360)
        window.backgroundColor = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)

        super.init()

        window.contentView = NSView()
        attachWeb()
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("Main")

        ucc.add(self, name: "hush")
        web.navigationDelegate = self
        web.uiDelegate = self
        titleWatch = web.observe(\.title, options: [.new]) { [weak self] web, _ in
            self?.titleChanged(web.title ?? "")
        }
        pages.onChange = { [weak self] files in self?.pageChanged(files) }
        watcher.onNotify = { [weak self] m in self?.watcherNotify(m) }
        watcher.onSignedOut = { [weak self] in self?.wake() }
        if Test.active { watcher.log = { print("watcher log:", $0) } }
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.appActiveChanged(false) }
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.appActiveChanged(true) }
        installScripts(pages.current) { [weak self] in self?.web.load(URLRequest(url: home)) }
        pages.start()
        updater.start()

        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let b = window.standardWindowButton(kind) else { continue }
            b.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: b, queue: .main) { [weak self] _ in
                DispatchQueue.main.async { self?.placeButtons() }
            }
        }
    }

    // MARK: Page layer

    func installScripts(_ files: PageFiles, then done: (() -> Void)? = nil) {
        let ucc = web.configuration.userContentController
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: files.start, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: files.page + "\n;window.__hushSetCSS(\(jsString(files.css)));",
                                       injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        if Test.timers { ucc.addUserScript(WKUserScript(source: timerCensus, injectionTime: .atDocumentStart, forMainFrameOnly: true)) }
        loadKey = files.loadKey
        pageScript = files.page
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "hush-block", encodedContentRuleList: files.block) { list, error in
            ucc.removeAllContentRuleLists()
            if let list { ucc.add(list) } else { NSLog("Hush: block.json: %@", String(describing: error)) }
            done?()
        }
    }

    // CSS and page.js apply at once in the open page (page.js tears down its previous run).
    // start.js and block.json need a reload: straight away from the dev folder, otherwise the next time the window is
    // hidden and no call is on.
    func pageChanged(_ files: PageFiles) {
        // While hibernating there is no page, and touching the scripts would start an empty web process: wait.
        if hibernating { pendingFiles = files; return }
        let needsLoad = files.loadKey != loadKey
        let pageChanged = files.page != pageScript
        installScripts(files)
        if pageChanged && !needsLoad {
            web.evaluateJavaScript(files.page + "\n;window.__hushSetCSS(\(jsString(files.css)));window.__hushClean(\(Prefs.clean));") { _, error in
                if let error { NSLog("Hush: page.js live update failed: %@", String(describing: error)) }
            }
        } else {
            web.evaluateJavaScript("window.__hushSetCSS && window.__hushSetCSS(\(jsString(files.css)))")
        }
        NSLog("Hush: page files from %@ %@", files.origin, String(files.sha.prefix(7)))
        guard needsLoad else { return }
        if files.origin == "dev" { web.reload() } else { reloadWhenQuiet = true; quietWork() }
    }

    var inCall: Bool { web.microphoneCaptureState != .none || web.cameraCaptureState != .none }

    // Hidden for a minute and no call on: the moment for reloads and app updates.
    var isQuiet: Bool {
        guard let since = hiddenSince else { return false }
        return Date().timeIntervalSince(since) >= 60 && !inCall
    }

    func quietWork() {
        guard isQuiet, !unloading, !hibernating else { return }
        if updater.hasUpdate {
            relaunching = true
            NSApp.terminate(nil)
            return
        }
        if reloadWhenQuiet {
            reloadWhenQuiet = false
            web.reload()
            return
        }
        trimIfNeeded()
    }

    var relaunching = false
    var unloading = false
    var unloaded: (() -> Void)?

    func unloadPage(_ done: @escaping () -> Void) {
        unloading = true
        var finished = false
        let finish = {
            guard !finished else { return }
            finished = true
            // Give WebKit's storage process a moment to write localStorage to disk.
            self.after(0.4, done)
        }
        unloaded = finish
        web.loadHTMLString("", baseURL: nil)
        after(2, finish)
    }

    // Run-loop timers, not the main dispatch queue: quitting runs a nested loop that may sit inside a main-queue block.
    func after(_ seconds: TimeInterval, _ f: @escaping () -> Void) {
        let t = Timer(timeInterval: seconds, repeats: false) { _ in f() }
        RunLoop.main.add(t, forMode: .common)
    }

    // Centres the window buttons in Discord's 32 pt top bar. AppKit puts them back on resize.
    func placeButtons() {
        let bar = 32 * web.pageZoom
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let b = window.standardWindowButton(kind), let parent = b.superview else { continue }
            // Measure in window coordinates: the titlebar view doesn't start at the window's top edge.
            let top = window.contentView?.bounds.height ?? window.frame.height
            let delta = b.convert(b.bounds, to: nil).midY - (top - bar / 2)
            guard abs(delta) > 0.5 else { continue }
            b.setFrameOrigin(NSPoint(x: b.frame.origin.x, y: b.frame.origin.y + (parent.isFlipped ? delta : -delta)))
        }
    }

    func windowDidResize(_ notification: Notification) { placeButtons() }
    func windowDidBecomeKey(_ notification: Notification) { placeButtons() }
    func windowDidExitFullScreen(_ notification: Notification) { placeButtons() }

    // MARK: Memory
    // Discord's page grows as you move around. In the background (another app in front, or the window hidden or
    // fully covered) Hush clears its memory cache and collects garbage, which frees about 200 MB without reloading.
    // Hidden with no call on, a page still over the limit is reloaded, back to about 350–550 MB.
    // The numbers come from page/manifest.json "memory", so they can be tuned by a push.

    var hiddenSince: Date?
    var inactiveSince: Date?
    var lastRelief = Date.distantPast
    var lastReload = Date()
    var trimTimer: Timer?

    enum Memory {
        static let defaults: [String: Double] = [
            "reliefAfter": 30, "reliefEvery": 180, "reliefAboveMB": 300,
            "parkAfter": 30, "hibernateAfter": 300,
            "reloadAfter": 300, "reloadAboveMB": 500, "reloadEvery": 1200,
        ]
    }
    func memory(_ key: String) -> Double {
        if let override = Test.memoryOverrides[key] { return override }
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

    // MARK: Hibernation

    let watcher = Watcher()
    var hibernating = false
    var hibernateToken: ((String) -> Void)?
    var hibernateBadge = 0

    var hibernateFailedAt = Date.distantPast

    func hibernate() {
        // Only from a signed-in Discord page, and not again for 30 minutes after an attempt found no token.
        guard !hibernating, !unloading, !inCall, let url = web.url, isDiscord(url), url.path.hasPrefix("/channels/"),
              Date().timeIntervalSince(hibernateFailedAt) > 1800 else { return }
        hibernating = true
        let back = parkedPath ?? pendingPath ?? (url.path.hasPrefix("/channels/") ? url.path : nil)
        parkedPath = nil
        pendingPath = back
        let probe = "[window.__hushSuperProps || '', document.querySelector('section[aria-label=\"User status and settings\"] [role=img][aria-label]')?.getAttribute('aria-label') || '']"
        web.evaluateJavaScript(probe) { r, _ in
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
        }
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

    // Parking: while hidden, Discord is moved to its light Friends page so the open channel's messages, images and
    // layout can be freed (about 200 MB); showing the window goes back to where you were.
    var parkedPath: String?
    var pendingPath: String?   // where to go back to after a fresh process, once the window is shown

    func park() {
        guard parkedPath == nil, pendingPath == nil, !inCall, let url = web.url, isDiscord(url) else { return }
        let path = url.path
        guard path.hasPrefix("/channels/"), path != "/channels/@me" else { relieveMemory(); return }
        parkedPath = path
        web.evaluateJavaScript("window.__hushGo && window.__hushGo('/channels/@me')") { _, _ in
            self.after(3) { self.relieveMemory() }
        }
    }

    func unpark() {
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
    var loadingFresh = false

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

    // MARK: Messages from the page

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "notify":
            guard let id = body["id"] as? Int else { return }
            let note = UNMutableNotificationContent()
            note.title = body["title"] as? String ?? ""
            note.body = body["body"] as? String ?? ""
            note.userInfo = ["id": id]
            if let tag = body["tag"] as? String, !tag.isEmpty { note.threadIdentifier = tag }
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "n\(id)", content: note, trigger: nil))
        case "unnotify":
            guard let id = body["id"] as? Int else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["n\(id)"])
        case "token":
            hibernateToken?(body["token"] as? String ?? "")
        case "drag":
            if let down = web.lastMouseDown, NSEvent.pressedMouseButtons & 1 == 1,
               ProcessInfo.processInfo.systemUptime - down.timestamp < 1 {
                window.performDrag(with: down)
            }
        case "zoom":
            window.performZoom(nil)
        default: break
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done(window.isKeyWindow && NSApp.isActive ? [] : [.banner, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["path"] as? String {
            DispatchQueue.main.async { self.open(path: path) }
        } else if let id = response.notification.request.content.userInfo["id"] as? Int {
            DispatchQueue.main.async {
                self.parkedPath = nil   // the notification's channel wins over the one Discord was parked away from
                self.pendingPath = nil
                self.show()
                self.web.evaluateJavaScript("window.__hushClick && window.__hushClick(\(id))")
            }
        }
        done()
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.shouldPerformDownload { return decisionHandler(.download) }
        guard action.targetFrame?.isMainFrame ?? true, let url = action.request.url else {
            return decisionHandler(.allow)
        }
        if url.scheme == "about" || url.scheme == "blob" || url.scheme == "data" || isDiscord(url) {
            return decisionHandler(.allow)
        }
        if url.scheme == "http" || url.scheme == "https" || url.scheme == "mailto" {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.canShowMIMEType ? .allow : .download)
    }

    // Links that open a new window go to the default browser, or stay here if they are Discord pages.
    func webView(_ webView: WKWebView, createWebViewWith config: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url {
            if isDiscord(url) && !url.path.hasPrefix("/attachments") { web.load(URLRequest(url: url)) }
            else { NSWorkspace.shared.open(url) }
        }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if Test.active { print("WEB PROCESS ENDED", loadingFresh ? "(fresh start)" : "") }
        guard !loadingFresh, !hibernating else { return }
        NSLog("Hush: web process ended, reloading")
        webView.reload()
    }

    // MARK: Files, downloads, microphone

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.beginSheetModal(for: window) { completionHandler($0 == .OK ? panel.urls : nil) }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(origin.host.hasSuffix("discord.com") ? .grant : .deny)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let name = suggestedFilename as NSString
        var url = folder.appendingPathComponent(suggestedFilename)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            let base = name.deletingPathExtension, ext = name.pathExtension
            url = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        completionHandler(url)
    }

    func downloadDidFinish(_ download: WKDownload) {
        // Bounces the Downloads stack in the Dock, as Safari does.
        if let path = download.progress.fileURL?.path {
            DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: path)
        }
    }

    // MARK: Page dialogs

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    // MARK: Menu actions

    // Page commands wake a hibernating Discord first.
    @objc func reload(_ sender: Any?) { if hibernating { wake() } else { web.reload() } }
    @objc func goHome(_ sender: Any?) { if hibernating { wake(to: "/channels/@me") } else { web.load(URLRequest(url: home)) } }
    @objc func back(_ sender: Any?) { if hibernating { wake() } else { web.goBack() } }
    @objc func forward(_ sender: Any?) { if hibernating { wake() } else { web.goForward() } }
    @objc func zoomIn(_ sender: Any?) { setZoom(web.pageZoom + 0.1) }
    @objc func zoomOut(_ sender: Any?) { setZoom(web.pageZoom - 0.1) }
    @objc func actualSize(_ sender: Any?) { setZoom(1) }
    @objc func showMain(_ sender: Any?) { show() }

    @objc func checkForUpdates(_ sender: Any?) {
        pages.checkRemote()
        updater.check { [weak self] msg in
            guard let self else { return }
            let alert = NSAlert()
            alert.messageText = msg
            if self.updater.hasUpdate {
                alert.addButton(withTitle: "Restart Now")
                alert.addButton(withTitle: "Later")
            }
            alert.beginSheetModal(for: self.window) { r in
                if self.updater.hasUpdate && r == .alertFirstButtonReturn {
                    self.relaunching = true
                    self.updater.relaunchForeground = true
                    NSApp.terminate(nil)
                }
            }
        }
    }

    func setZoom(_ z: Double) {
        let z = min(2, max(0.5, (z * 10).rounded() / 10))
        web.pageZoom = z
        Prefs.zoom = z
        placeButtons()
    }

    // Restarts Hush, as the JIT can only be switched when the web process starts.
    @objc func toggleLowMemory(_ sender: NSMenuItem) {
        Prefs.lowMemory.toggle()
        relaunching = true
        updater.relaunchForeground = true
        NSApp.terminate(nil)
    }

    @objc func toggleHibernate(_ sender: NSMenuItem) {
        if !Prefs.hibernate {
            let alert = NSAlert()
            alert.messageText = "Hibernate When Hidden"
            alert.informativeText = "After the window has been hidden 5 minutes, Discord's page is shut down and Hush keeps a small read-only connection for notifications. Discord's terms don't allow third-party clients, so this carries some risk to the account."
            alert.addButton(withTitle: "Turn On")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Prefs.hibernate.toggle()
        if !Prefs.hibernate { wake() }
    }

    @objc func toggleClean(_ sender: NSMenuItem) {
        Prefs.clean.toggle()
        applyClean()
    }

    func applyClean() {
        guard !hibernating else { return }   // applied when Discord loads again
        web.evaluateJavaScript("window.__hushClean && window.__hushClean(\(Prefs.clean))")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if unloading { unloaded?(); return }
        if loadingFresh, isDiscord(webView.url) { loadingFresh = false }
        applyClean()
        Test.loaded(self)
    }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleClean(_:)): item.state = Prefs.clean ? .off : .on
        case #selector(toggleLowMemory(_:)): item.state = Prefs.lowMemory ? .on : .off
        case #selector(toggleHibernate(_:)): item.state = Prefs.hibernate ? .on : .off
        case #selector(back(_:)): return web.canGoBack
        case #selector(forward(_:)): return web.canGoForward
        default: break
        }
        return true
    }
}

// MARK: App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: Controller!

    func applicationDidFinishLaunching(_ note: Notification) {
        controller = Controller()
        NSApp.mainMenu = buildMenu(controller)
        UNUserNotificationCenter.current().delegate = controller
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
        if !Test.active && !CommandLine.arguments.contains("--background") {
            controller.show()
        } else if !Test.active {
            // Started hidden (after a background update): no occlusion change will arrive to say so.
            controller.hiddenSince = Date()
            controller.backgroundChanged()
        }
    }

    // Discord keeps the login token in memory and writes it back only as the page unloads,
    // so the page is unloaded before quitting or the next launch is signed out.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if controller.unloading { return .terminateNow }
        let c = controller!
        c.unloadPage {
            if c.updater.hasUpdate { _ = c.updater.install() }
            if c.relaunching { c.updater.relaunchAfterExit() }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        controller.show()
        return true
    }
}

func buildMenu(_ c: Controller) -> NSMenu {
    let main = NSMenu()
    func submenu(_ title: String, _ items: [NSMenuItem]) {
        let holder = NSMenuItem()
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        holder.submenu = menu
        main.addItem(holder)
    }
    func item(_ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command,
              target: AnyObject? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.target = target
        return i
    }

    submenu("Hush", [
        item("About Hush", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp),
        item("Check for Updates…", #selector(Controller.checkForUpdates(_:)), target: c),
        .separator(),
        item("Hide Hush", #selector(NSApplication.hide(_:)), "h", target: NSApp),
        item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], target: NSApp),
        item("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp),
        .separator(),
        item("Quit Hush", #selector(NSApplication.terminate(_:)), "q", target: NSApp),
    ])
    submenu("Edit", [
        item("Undo", Selector(("undo:")), "z"),
        item("Redo", Selector(("redo:")), "z", [.command, .shift]),
        .separator(),
        item("Cut", #selector(NSText.cut(_:)), "x"),
        item("Copy", #selector(NSText.copy(_:)), "c"),
        item("Paste", #selector(NSText.paste(_:)), "v"),
        item("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift]),
        item("Select All", #selector(NSText.selectAll(_:)), "a"),
        .separator(),
        item("Find…", #selector(NSResponder.performTextFinderAction(_:)), "f"),
    ])
    submenu("View", [
        item("Reload", #selector(Controller.reload(_:)), "r", target: c),
        .separator(),
        item("Actual Size", #selector(Controller.actualSize(_:)), "0", target: c),
        item("Zoom In", #selector(Controller.zoomIn(_:)), "=", target: c),
        item("Zoom Out", #selector(Controller.zoomOut(_:)), "-", target: c),
        .separator(),
        item("Show Extras", #selector(Controller.toggleClean(_:)), "e", [.command, .shift], target: c),
        item("Use Less Memory", #selector(Controller.toggleLowMemory(_:)), target: c),
        item("Hibernate When Hidden", #selector(Controller.toggleHibernate(_:)), target: c),
        .separator(),
        item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
    ])
    submenu("Go", [
        item("Back", #selector(Controller.back(_:)), "[", target: c),
        item("Forward", #selector(Controller.forward(_:)), "]", target: c),
        item("Home", #selector(Controller.goHome(_:)), "h", [.command, .shift], target: c),
    ])
    submenu("Window", [
        item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
        item("Zoom", #selector(NSWindow.performZoom(_:))),
        item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        .separator(),
        item("Hush", #selector(Controller.showMain(_:)), "1", target: c),
    ])
    if let find = main.items[1].submenu?.items.last {
        find.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
    }
    NSApp.windowsMenu = main.items[4].submenu
    return main
}

// MARK: Test mode
// HUSH_SNAPSHOT=/path.png loads the page, saves a picture of the window's web view and quits.

enum Test {
    static let snapshot = ProcessInfo.processInfo.environment["HUSH_SNAPSHOT"]
    static let dump = ProcessInfo.processInfo.environment["HUSH_DUMP"]
    static let timers = ProcessInfo.processInfo.environment["HUSH_TIMERS"] != nil
    static let trim = ProcessInfo.processInfo.environment["HUSH_TRIMTEST"] != nil
    static let memtest = ProcessInfo.processInfo.environment["HUSH_MEMTEST"] != nil
    static var firstDMPath: String?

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

    // Made-up events through the watcher's notification rules, against a made-up READY.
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
                    NSApp.terminate(nil)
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
                case "hide": c.window.orderOut(nil); next(3)
                case "show": c.window.orderFrontRegardless(); next(3)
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
                c.web.takeSnapshot(with: nil) { image, _ in
                    guard let image else { NSApp.terminate(nil); return }
                    // The page, with the window buttons drawn where they sit.
                    let size = c.web.bounds.size
                    let out = NSImage(size: size, flipped: false) { _ in
                        image.draw(in: NSRect(origin: .zero, size: size))
                        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                            guard let b = c.window.standardWindowButton(kind), let rep = b.bitmapImageRepForCachingDisplay(in: b.bounds) else { continue }
                            b.cacheDisplay(in: b.bounds, to: rep)
                            let r = b.convert(b.bounds, to: nil)
                            NSImage(size: b.bounds.size).then { $0.addRepresentation(rep) }.draw(in: r)
                            print("button", kind.rawValue, r)
                        }
                        return true
                    }
                    if let tiff = out.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                        print("saved", path)
                    }
                    NSApp.terminate(nil)
                }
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

setlinebuf(stdout)
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

// MARK: WebKit process options
// JIT on or off (Use Less Memory), and no spare web processes or back/forward page cache.

enum Lab {
    static let flags = Set((ProcessInfo.processInfo.environment["HUSH_LAB"] ?? "").split(separator: ",").map(String.init))

    // Tests can force either way with HUSH_LAB=jit or nojit; otherwise the Use Less Memory setting decides.
    // WebKit's spare (prewarmed and cached) web processes are always off: Hush only ever has one page.
    static func processPool(jit: Bool = flags.contains("jit") || (!flags.contains("nojit") && !Prefs.lowMemory),
                            lean: Bool = true) -> WKProcessPool? {
        guard !jit || lean, let cls = NSClassFromString("_WKProcessPoolConfiguration") as? NSObject.Type else { return nil }
        let cfg = cls.init()
        if !jit { cfg.setValue(false, forKey: "JITEnabled") }
        if lean {
            cfg.setValue(false, forKey: "prewarmsProcessesAutomatically")
            cfg.setValue(false, forKey: "usesWebProcessCache")
            cfg.setValue(false, forKey: "pageCacheEnabled")
        }
        let initSel = NSSelectorFromString("_initWithConfiguration:")
        guard let raw = (WKProcessPool.self as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
              raw.responds(to: initSel),
              let pool = raw.perform(initSel, with: cfg)?.takeRetainedValue() as? WKProcessPool else { return nil }
        return pool
    }
}
