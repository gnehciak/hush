import Cocoa
import CryptoKit
import Security

// App updates from GitHub releases (made with release.sh on the Mac mini).
// A newer release's Hush.zip is downloaded, unpacked and checked: it must be signed by the same certificate as
// this copy. It is then kept ready and swapped in when the window has been hidden a minute with no call on
// (Hush reopens in the background), or when you quit.

final class Updater {
    let stagedApp = supportDir.appendingPathComponent("update/Hush.app")
    var stagedVersion: String? { Self.version(of: stagedApp) }

    // Read straight from Info.plist: Bundle(url:) caches by path and would report an old copy.
    static func version(of app: URL) -> String? {
        let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        return plist?["CFBundleShortVersionString"] as? String
    }
    var log: (String) -> Void = { NSLog("Hush: %@", $0) }
    private var timer: Timer?
    private var busy = false

    // Updates only replace an installed copy, never a build in the project folder.
    var canUpdate: Bool {
        Bundle.main.bundlePath.hasPrefix("/Applications/") || ProcessInfo.processInfo.environment["HUSH_UPDATE_ANYWHERE"] != nil
    }

    var hasUpdate: Bool {
        guard let v = stagedVersion else { return false }
        return versionIsNewer(v, than: appVersion)
    }

    func start() {
        // Drop a staged copy that is no newer than this one (it was installed, or this copy came from elsewhere).
        if !hasUpdate { try? FileManager.default.removeItem(at: stagedApp.deletingLastPathComponent()) }
        guard canUpdate else { return }
        let t = Timer(timeInterval: 6 * 3600, repeats: true) { [weak self] _ in self?.check() }
        t.tolerance = 600
        RunLoop.main.add(t, forMode: .common)
        timer = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.check() }
    }

    func check(done: ((String) -> Void)? = nil) {
        guard canUpdate, !busy else { done?(busy ? "Already checking." : "Updates are off for this copy."); return }
        busy = true
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Hush", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let finish = { (msg: String) in DispatchQueue.main.async { self.busy = false; self.log(msg); done?(msg) } }
            guard let data, let rel = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = rel["tag_name"] as? String,
                  let assets = rel["assets"] as? [[String: Any]],
                  let zip = assets.first(where: { $0["name"] as? String == "Hush.zip" })?["browser_download_url"] as? String,
                  let zipURL = URL(string: zip) else { return finish("No release found.") }
            let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "v"))
            guard versionIsNewer(version, than: appVersion) else { return finish("Hush \(appVersion) is the latest.") }
            if self.stagedVersion == version { return finish("Hush \(version) is ready.") }
            URLSession.shared.downloadTask(with: zipURL) { file, resp, _ in
                guard let file, (resp as? HTTPURLResponse)?.statusCode == 200 else { return finish("Download failed.") }
                let result = self.stage(zip: file, version: version)
                finish(result)
            }.resume()
        }.resume()
    }

    // Runs on a background queue.
    private func stage(zip: URL, version: String) -> String {
        let fm = FileManager.default
        let work = supportDir.appendingPathComponent("update-work")
        try? fm.removeItem(at: work)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, work.path]
        try? ditto.run()
        ditto.waitUntilExit()
        let app = work.appendingPathComponent("Hush.app")
        guard ditto.terminationStatus == 0, fm.fileExists(atPath: app.path) else { return "Couldn't unpack Hush \(version)." }
        guard Self.version(of: app) == version else {
            return "Hush \(version) download has the wrong version."
        }
        guard Self.signedLikeMe(app) else { return "Hush \(version) isn't signed with the same key, ignored." }
        let dest = stagedApp.deletingLastPathComponent()
        try? fm.removeItem(at: dest)
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        do { try fm.moveItem(at: app, to: stagedApp) } catch { return "Couldn't keep Hush \(version): \(error.localizedDescription)" }
        try? fm.removeItem(at: work)
        return "Hush \(version) is ready."
    }

    // The new copy must pass a full signature check and be signed by the same leaf certificate as this one.
    static func signedLikeMe(_ app: URL) -> Bool {
        var me: SecCode?
        var myStatic: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &myStatic) == errSecSuccess, let myStatic,
              SecCodeCopySigningInformation(myStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certs = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certs.first else { return false }
        let hash = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02X", $0) }.joined()
        let text = "identifier \"local.hush.app\" and certificate leaf = H\"\(hash)\""
        var req: SecRequirement?
        var other: SecStaticCode?
        guard SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req,
              SecStaticCodeCreateWithPath(app as CFURL, [], &other) == errSecSuccess, let other else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidity(other, flags, req) == errSecSuccess
    }

    // Swaps the staged copy into place. The running copy keeps working until it quits.
    func install() -> Bool {
        guard hasUpdate, canUpdate, Self.signedLikeMe(stagedApp) else { return false }
        let here = Bundle.main.bundleURL
        do {
            _ = try FileManager.default.replaceItemAt(here, withItemAt: stagedApp, backupItemName: nil, options: [])
            try? FileManager.default.removeItem(at: stagedApp.deletingLastPathComponent())
            log("installed the update at \(here.path)")
            return true
        } catch {
            log("couldn't install the update: \(error.localizedDescription)")
            return false
        }
    }

    var relaunchForeground = false

    // Opens the new copy once this process has exited: in the background after a quiet update, in front after "Restart Now".
    func relaunchAfterExit() {
        let open = relaunchForeground ? "/usr/bin/open \"$0\"" : "/usr/bin/open -g \"$0\" --args --background"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; \(open)", Bundle.main.bundlePath]
        try? p.run()
    }
}
