import Cocoa
import WebKit
import UserNotifications
import ServiceManagement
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
    // Seconds hidden before hibernating, as chosen in View › Hibernate When Hidden; nil = the default.
    static var hibernateAfter: Double? {
        get { let v = UserDefaults.standard.double(forKey: "hibernateAfter"); return v > 0 ? v : nil }
        set { UserDefaults.standard.set(newValue, forKey: "hibernateAfter") }
    }
    static var hibernate: Bool {
        get { ProcessInfo.processInfo.environment["HUSH_HIBERNATE"] != nil || UserDefaults.standard.bool(forKey: "hibernate") }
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

    // page.js's swipe to reply needs to know when the fingers touch and lift; wheel events don't say.
    override func scrollWheel(with event: NSEvent) {
        if event.phase.contains(.began) { fingers("true") }
        super.scrollWheel(with: event)
        if event.phase.contains(.ended) { fingers("false") }
        if event.phase.contains(.cancelled) { fingers("false, true") }
    }
    private func fingers(_ args: String) {
        evaluateJavaScript("window.__hushFingers && window.__hushFingers(\(args))")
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
        web.allowsBackForwardNavigationGestures = false   // swiping right replies (page.js)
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

    // A call is on when the microphone or camera is in use, or Discord's voice panel says it's connected
    // (page.js reports that; Discord can release the microphone while you're self-muted).
    var voiceConnected = false
    var inCall: Bool { voiceConnected || web.microphoneCaptureState != .none || web.cameraCaptureState != .none }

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

    // MARK: Memory and hibernation state (the logic is in Memory.swift)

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

    // MARK: Hibernation

    let watcher = Watcher()
    var hibernating = false
    var hibernateToken: ((String) -> Void)?
    var hibernateBadge = 0

    var hibernateFailedAt = Date.distantPast

    // Parking: while hidden, Discord is moved to its light Friends page so the open channel's messages, images and
    // layout can be freed (about 200 MB); showing the window goes back to where you were.
    var parkedPath: String?
    var parkSkipped = false    // scrolled up when parking was due: not retried until the window is shown again
    var pendingPath: String?   // where to go back to after a fresh process, once the window is shown

    var loadingFresh = false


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
        case "voice":
            voiceConnected = body["on"] as? Bool ?? false
            NSLog("Hush: voice %@", voiceConnected ? "connected" : "disconnected")
        case "token":
            hibernateToken?(body["token"] as? String ?? "")
        case "drag":
            if let down = web.lastMouseDown, NSEvent.pressedMouseButtons & 1 == 1,
               ProcessInfo.processInfo.systemUptime - down.timestamp < 1 {
                window.performDrag(with: down)
            }
        case "tap":
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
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

    // Open at Login starts Hush hidden (--background), so it's there for notifications without a window.
    static let loginAgent = SMAppService.agent(plistName: "local.hush.app.login.plist")

    @objc func toggleLogin(_ sender: NSMenuItem) {
        let agent = Self.loginAgent
        do {
            if agent.status == .enabled { try agent.unregister() } else { try agent.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Open at Login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        if agent.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    // View › Hibernate When Hidden: Never (tag 0) or a number of seconds hidden.
    @objc func toggleHibernate(_ sender: NSMenuItem) {
        if sender.tag == 0 {
            Prefs.hibernate = false
            wake()
            return
        }
        if !Prefs.hibernate {
            let alert = NSAlert()
            alert.messageText = "Hibernate When Hidden"
            alert.informativeText = "After the window has been hidden \(sender.title.lowercased().replacingOccurrences(of: "after ", with: "")), Discord's page is shut down and Hush keeps a small read-only connection for notifications. Discord's terms don't allow third-party clients, so this carries some risk to the account."
            alert.addButton(withTitle: "Turn On")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Prefs.hibernateAfter = Double(sender.tag)
        Prefs.hibernate = true
        backgroundChanged()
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
        case #selector(toggleHibernate(_:)):
            item.state = (Prefs.hibernate ? Int(memory("hibernateAfter")) : 0) == item.tag ? .on : .off
        case #selector(toggleLogin(_:)): item.state = Self.loginAgent.status == .enabled ? .on : .off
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
        // One copy only (a second would find Discord signed out). Turning on Open at Login makes launchd start one
        // straight away; it just leaves.
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.hush.app")
            .filter { $0.processIdentifier != me }
        if !others.isEmpty && !Test.active {
            if !CommandLine.arguments.contains("--background") { others.first?.activate() }
            exit(0)
        }
        controller = Controller()
        // Earlier versions kept a picture of the last view here.
        try? FileManager.default.removeItem(at: supportDir.appendingPathComponent("last-view.png"))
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

setlinebuf(stdout)
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
