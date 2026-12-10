import Foundation

// The page layer: start.js, page.js, clean.css, block.json and manifest.json from the repo's page/ folder.
// Three sources, first match wins:
//   1. a dev folder (defaults write local.hush.app devPageDir /path/to/hush/page), watched and applied on save
//   2. a copy downloaded from GitHub, if it is newer than the one in the app and this app is new enough for it
//   3. the copy built into the app

let repo = "gnehciak/hush"

var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

func versionIsNewer(_ a: String, than b: String) -> Bool {
    let x = a.trimmingCharacters(in: CharacterSet(charactersIn: "v")).split(separator: ".").map { Int($0) ?? 0 }
    let y = b.trimmingCharacters(in: CharacterSet(charactersIn: "v")).split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(x.count, y.count) {
        let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
        if p != q { return p > q }
    }
    return false
}

let supportDir: URL = {
    let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Hush")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}()

struct PageFiles: Equatable {
    var start, page, css, block: String
    var minApp: String
    var memory: [String: Double] = [:]   // manifest.json "memory": tuning for the memory trim, see Controller.Memory
    var sha: String
    var time: Double     // commit time of the page folder, seconds since 1970
    var origin: String

    // start.js and block.json only take effect on a page load; page.js can be run again in an open page.
    var loadKey: String { start + "\u{0}" + block }
}

final class PageStore {
    static let names = ["start.js", "page.js", "clean.css", "block.json", "manifest.json"]
    let cacheDir = supportDir.appendingPathComponent("page")
    let bundledDir = Bundle.main.resourceURL!.appendingPathComponent("page")
    private(set) var current: PageFiles
    var onChange: ((PageFiles) -> Void)?
    private var watcher: DispatchSourceFileSystemObject?
    private var timer: Timer?

    var devDir: URL? {
        guard let p = UserDefaults.standard.string(forKey: "devPageDir"), !p.isEmpty else { return nil }
        return URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
    }

    init() {
        current = PageFiles(start: "", page: "", css: "", block: "[]", minApp: "0", sha: "", time: 0, origin: "none")
        current = load()
    }

    static func read(_ dir: URL, origin: String) -> PageFiles? {
        func text(_ n: String) -> String? { try? String(contentsOf: dir.appendingPathComponent(n), encoding: .utf8) }
        guard let start = text("start.js"), let page = text("page.js"), let css = text("clean.css"),
              let block = text("block.json"), let manifest = text("manifest.json") else { return nil }
        let m = (try? JSONSerialization.jsonObject(with: Data(manifest.utf8))) as? [String: Any] ?? [:]
        let src = text("source.json").flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        return PageFiles(start: start, page: page, css: css, block: block,
                         minApp: m["minApp"] as? String ?? "0",
                         memory: (m["memory"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? NSNumber)?.doubleValue },
                         sha: src["sha"] as? String ?? "", time: (src["time"] as? NSNumber)?.doubleValue ?? 0,
                         origin: origin)
    }

    func load() -> PageFiles {
        if let d = devDir, let f = Self.read(d, origin: "dev") { return f }
        let bundled = Self.read(bundledDir, origin: "app") ?? current
        if let cached = Self.read(cacheDir, origin: "github"), cached.time > bundled.time,
           !versionIsNewer(cached.minApp, than: appVersion) {
            return cached
        }
        return bundled
    }

    func start() {
        if let d = devDir {
            watch(d)
        } else {
            let t = Timer(timeInterval: 10 * 60, repeats: true) { [weak self] _ in self?.checkRemote() }
            t.tolerance = 120
            RunLoop.main.add(t, forMode: .common)
            timer = t
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkRemote() }
        }
    }

    private func update(_ files: PageFiles) {
        guard files != current else { return }
        current = files
        onChange?(files)
    }

    // MARK: Dev folder

    private func watch(_ dir: URL) {
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        var pending: DispatchWorkItem?
        src.setEventHandler { [weak self] in
            // Editors save by replacing the file, which shows up as a change to the folder. Wait for the burst to end.
            pending?.cancel()
            let work = DispatchWorkItem { if let self, let f = Self.read(dir, origin: "dev") { self.update(f) } }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        watcher = src
        // Files edited in place don't touch the folder, so also look every 2 seconds (cheap: five small reads).
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            if let self, let f = Self.read(dir, origin: "dev") { self.update(f) }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: GitHub

    func checkRemote(force: Bool = false) {
        guard devDir == nil else { return }
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/commits?path=page&per_page=1")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Hush", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data, let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  let first = list.first, let sha = first["sha"] as? String,
                  let commit = first["commit"] as? [String: Any], let committer = commit["committer"] as? [String: Any],
                  let dateText = committer["date"] as? String,
                  let date = ISO8601DateFormatter().date(from: dateText) else { return }
            let time = date.timeIntervalSince1970
            DispatchQueue.main.async {
                guard force || (sha != self.current.sha && time > self.current.time) else { return }
                self.download(sha: sha, time: time)
            }
        }.resume()
    }

    private func download(sha: String, time: Double) {
        let group = DispatchGroup()
        var got: [String: Data] = [:]
        let lock = NSLock()
        for name in Self.names {
            group.enter()
            let url = URL(string: "https://raw.githubusercontent.com/\(repo)/\(sha)/page/\(name)")!
            URLSession.shared.dataTask(with: url) { data, resp, _ in
                if let data, (resp as? HTTPURLResponse)?.statusCode == 200 { lock.lock(); got[name] = data; lock.unlock() }
                group.leave()
            }.resume()
        }
        group.notify(queue: .main) {
            guard got.count == Self.names.count,
                  (try? JSONSerialization.jsonObject(with: got["block.json"]!)) != nil,
                  let manifest = try? JSONSerialization.jsonObject(with: got["manifest.json"]!) as? [String: Any] else {
                NSLog("Hush: page update %@ incomplete, skipped", sha)
                return
            }
            if let min = manifest["minApp"] as? String, versionIsNewer(min, than: appVersion) {
                NSLog("Hush: page update %@ needs app %@, waiting for the app update", sha, min)
                return
            }
            let tmp = supportDir.appendingPathComponent("page-new")
            let fm = FileManager.default
            try? fm.removeItem(at: tmp)
            try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            for (name, data) in got { try? data.write(to: tmp.appendingPathComponent(name)) }
            let source = try! JSONSerialization.data(withJSONObject: ["sha": sha, "time": time])
            try? source.write(to: tmp.appendingPathComponent("source.json"))
            try? fm.removeItem(at: self.cacheDir)
            try? fm.moveItem(at: tmp, to: self.cacheDir)
            NSLog("Hush: page updated to %@", sha)
            self.update(self.load())
        }
    }
}
