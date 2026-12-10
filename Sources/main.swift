import Cocoa
import WebKit
import UserNotifications

// Hush: Discord's own web app in a plain native window, with the upsells hidden.
// You sign in to discord.com as normal, so this is not a third-party API client.

let home = URL(string: "https://discord.com/app")!
let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.1 Safari/605.1.15"

func isDiscord(_ url: URL?) -> Bool {
    guard let host = url?.host?.lowercased() else { return false }
    return ["discord.com", "discordapp.com"].contains { host == $0 || host.hasSuffix("." + $0) }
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
    var pageScript = ""
    var reloadWhenQuiet = false

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.preferences.isFraudulentWebsiteWarningEnabled = false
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

        let content = NSView()
        web.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: content.topAnchor),
            web.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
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
        guard isQuiet, !unloading else { return }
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
            "reliefAfter": 30, "reliefEvery": 180, "reliefAboveMB": 400,
            "reloadAfter": 180, "reloadAboveMB": 550, "reloadEvery": 1200,
        ]
    }
    func memory(_ key: String) -> Double { pages.current.memory[key] ?? Memory.defaults[key]! }
    static var trimLimitOverride: Double?
    static var trimAfterOverride: TimeInterval?

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if window.occlusionState.contains(.visible) { hiddenSince = nil }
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
        var info = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return ok == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : nil
    }

    // Only this app's page. (WebKit's global low-memory signal frees about 130 MB more, but reaches Safari, Mail
    // and every other WebKit app, so it isn't used.)
    func relieveMemory() {
        lastRelief = Date()
        WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {}
        let pool = web.configuration.processPool
        let gc = NSSelectorFromString("_garbageCollectJavaScriptObjectsForTesting")
        if pool.responds(to: gc) { pool.perform(gc) }
    }

    func trimIfNeeded() {
        guard let since = hiddenSince,
              Date().timeIntervalSince(since) >= (Self.trimAfterOverride ?? memory("reloadAfter")),
              Date().timeIntervalSince(lastReload) >= (Self.trimAfterOverride.map { _ in 0 } ?? memory("reloadEvery")),
              !inCall, let mb = pageMemoryMB(), mb > (Self.trimLimitOverride ?? memory("reloadAboveMB")) else { return }
        lastReload = Date()
        NSLog("Hush: page at %.0f MB, reloading", mb)
        if Test.trim { print("trim: reloading at", Int(mb), "MB") }
        web.reload()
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
        if let id = response.notification.request.content.userInfo["id"] as? Int {
            DispatchQueue.main.async {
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

    @objc func reload(_ sender: Any?) { web.reload() }
    @objc func goHome(_ sender: Any?) { web.load(URLRequest(url: home)) }
    @objc func back(_ sender: Any?) { web.goBack() }
    @objc func forward(_ sender: Any?) { web.goForward() }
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

    @objc func toggleClean(_ sender: NSMenuItem) {
        Prefs.clean.toggle()
        applyClean()
    }

    func applyClean() {
        web.evaluateJavaScript("window.__hushClean && window.__hushClean(\(Prefs.clean))")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if unloading { unloaded?(); return }
        applyClean()
        Test.loaded(self)
    }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleClean(_:)): item.state = Prefs.clean ? .off : .on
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
        if !Test.active && !CommandLine.arguments.contains("--background") { controller.show() }
    }

    // Discord keeps the login token in memory and writes it back only as the page unloads,
    // so the page is unloaded before quitting or the next launch is signed out.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if controller.unloading { return .terminateNow }
        let c = controller!
        c.unloadPage {
            if c.updater.hasUpdate, c.updater.install(), c.relaunching { c.updater.relaunchAfterExit() }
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
    static var active: Bool { snapshot != nil || dump != nil || trim }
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
        // HUSH_EVAL="js": prints the value of an expression 8 s after load, then quits.
        if let js = ProcessInfo.processInfo.environment["HUSH_EVAL"], !done {
            done = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                c.web.evaluateJavaScript(js) { r, e in print("eval:", r ?? e ?? "nil"); NSApp.terminate(nil) }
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
        // HUSH_MEMTEST=1: opens 15 DMs in turn to grow the page, then reports memory before and after relieveMemory().
        if ProcessInfo.processInfo.environment["HUSH_MEMTEST"] != nil, !done {
            done = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                c.web.evaluateJavaScript("""
                  (async () => { const links = [...document.querySelectorAll('nav[aria-label="Private channels"] a[href^="/channels/@me/"]')].slice(0, 15);
                    for (const a of links) { a.click(); await new Promise(r => setTimeout(r, 1500)); } return links.length; })()
                """) { _, _ in }
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                    print("after browsing:", Int(c.pageMemoryMB() ?? -1), "MB")
                    c.relieveMemory()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                        print("after cache clear + GC:", Int(c.pageMemoryMB() ?? -1), "MB")
                        NSApp.terminate(nil)
                    }
                }
            }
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
