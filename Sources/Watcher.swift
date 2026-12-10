import Cocoa

// Hibernation watcher: while Discord's page is shut down, one read-only gateway connection keeps notifications coming.
// It identifies with the web client's own properties (captured from its X-Super-Properties header), sends nothing but
// identify/resume and heartbeats, and makes no API calls. Notification rules follow the account's own settings:
// muted servers and channels, per-server and per-channel levels (all / mentions / nothing), @everyone and role
// suppression, blocked users, and Do Not Disturb.

struct WatchedMessage {
    let title: String
    let body: String
    let path: String      // Discord path to open, e.g. /channels/@me/123 or /channels/guild/channel
    let thread: String
}

final class Watcher: NSObject, URLSessionWebSocketDelegate {
    var onNotify: (WatchedMessage) -> Void = { _ in }
    var onSignedOut: () -> Void = {}
    var log: (String) -> Void = { NSLog("Hush watcher: %@", $0) }

    private var token = ""
    private var properties: [String: Any] = [:]
    private var dnd = false
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var heartbeat: Timer?
    private var seq: Int?
    private var sessionID: String?
    private var resumeURL: String?
    private var acked = true
    private var running = false
    private var retries = 0
    private var dIsArray: [[String: Any]]?   // the current event's payload when it is a list (SESSIONS_REPLACE)

    // What READY tells us, kept small.
    private(set) var me = ""
    private var myRoles: [String: Set<String>] = [:]          // guild → my role ids
    private var guildNames: [String: String] = [:]
    private var guildDefault: [String: Int] = [:]              // guild → default_message_notifications
    private var channels: [String: (name: String, guild: String?, parent: String?, type: Int)] = [:]
    private var blocked = Set<String>()
    private var quietDMs = Set<String>()                       // message requests and spam: Discord doesn't notify
    private var guildSettings: [String: [String: Any]] = [:]   // guild id or "@me" → settings entry
    private(set) var readyAt: Date?

    var summary: String {
        "guilds \(guildNames.count), channels \(channels.count), settings \(guildSettings.count), blocked \(blocked.count), dnd \(dnd)"
    }

    func start(token: String, superProperties: String?, dnd: Bool) {
        self.token = token
        self.dnd = dnd
        if let b64 = superProperties, let data = Data(base64Encoded: b64),
           let props = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            properties = props
        } else {
            properties = ["os": "Mac OS X", "browser": "Safari", "device": "", "system_locale": Locale.current.identifier.replacingOccurrences(of: "_", with: "-"),
                          "browser_user_agent": safariUA, "browser_version": "26.1", "os_version": "10.15.7",
                          "referrer": "", "referring_domain": "", "release_channel": "stable"]
        }
        running = true
        retries = 0
        connect(resume: false)
    }

    // After the Mac wakes the old socket is usually dead; reconnect (resuming) straight away instead of waiting
    // for a missed heartbeat.
    override init() {
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            self.log("Mac woke, reconnecting")
            self.retries = 0
            self.heartbeat?.invalidate(); self.heartbeat = nil
            self.socket?.cancel(); self.socket = nil
            self.connect(resume: self.sessionID != nil)
        }
    }

    // Tests: drop the connection as a network change would.
    func testDrop() { socket?.cancel(with: .goingAway, reason: nil) }

    func stop() {
        running = false
        heartbeat?.invalidate(); heartbeat = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        token = ""
        seq = nil; sessionID = nil; resumeURL = nil
        me = ""; myRoles = [:]; guildNames = [:]; guildDefault = [:]; channels = [:]; blocked = []; quietDMs = []; guildSettings = [:]
        readyAt = nil
    }

    // MARK: Connection

    private func connect(resume: Bool) {
        guard running else { return }
        let base = (resume ? resumeURL : nil) ?? "wss://gateway.discord.gg"
        var req = URLRequest(url: URL(string: base + "/?encoding=json&v=9")!)
        req.setValue(safariUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://discord.com", forHTTPHeaderField: "Origin")
        if session == nil { session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: .main) }
        let ws = session!.webSocketTask(with: req)
        ws.maximumMessageSize = 64 << 20   // READY can be several MB
        socket = ws
        ws.resume()
        receive(ws, resume: resume)
    }

    private func receive(_ ws: URLSessionWebSocketTask, resume: Bool) {
        ws.receive { [weak self] result in
            guard let self, ws === self.socket else { return }
            switch result {
            case .failure(let e):
                self.dropped("receive: \(e.localizedDescription)")
            case .success(let msg):
                var data: Data?
                switch msg {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: break
                }
                if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    self.handle(obj, resume: resume)
                }
                self.receive(ws, resume: resume)
            }
        }
    }

    private func send(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj), let text = String(data: data, encoding: .utf8) else { return }
        socket?.send(.string(text)) { [weak self] e in if let e { self?.log("send: \(e.localizedDescription)") } }
    }

    private func dropped(_ why: String) {
        guard running else { return }
        heartbeat?.invalidate(); heartbeat = nil
        socket?.cancel(); socket = nil
        retries += 1
        let delay = min(60, pow(2, Double(min(retries, 6))))
        log("connection dropped (\(why)), retrying in \(Int(delay)) s")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.running, self.socket == nil else { return }
            self.connect(resume: self.sessionID != nil)
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard webSocketTask === socket else { return }
        let code = closeCode.rawValue
        if code == 4004 { log("token rejected"); running = false; onSignedOut(); return }
        if [4007, 4009].contains(code) { sessionID = nil; seq = nil }    // bad sequence / session timed out: identify fresh
        dropped("closed \(code)")
    }

    // MARK: Gateway

    private func handle(_ p: [String: Any], resume: Bool) {
        let op = p["op"] as? Int ?? -1
        if let s = p["s"] as? Int { seq = s }
        switch op {
        case 10:   // hello
            let interval = ((p["d"] as? [String: Any])?["heartbeat_interval"] as? Double ?? 41250) / 1000
            startHeartbeat(interval)
            if resume, let sid = sessionID {
                send(["op": 6, "d": ["token": token, "session_id": sid, "seq": seq ?? 0]])
            } else {
                identify()
            }
        case 11: acked = true
        case 1: send(["op": 1, "d": seq as Any])
        case 7: dropped("server asked to reconnect")
        case 9:    // invalid session
            let resumable = p["d"] as? Bool ?? false
            if !resumable { sessionID = nil; seq = nil }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: 1...5)) { [weak self] in self?.identify() }
        case 0:
            dIsArray = p["d"] as? [[String: Any]]
            dispatch(p["t"] as? String ?? "", p["d"] as? [String: Any] ?? [:])
        default: break
        }
    }

    private func identify() {
        guard running else { return }
        send(["op": 2, "d": [
            "token": token,
            "properties": properties,
            "presence": ["status": "unknown", "since": 0, "activities": [], "afk": false],
            "compress": false,
            "client_state": ["guild_versions": [:]],
        ]])
    }

    private func startHeartbeat(_ interval: Double) {
        heartbeat?.invalidate()
        acked = true
        let beat = { [weak self] in
            guard let self else { return }
            if !self.acked { self.dropped("heartbeat not acknowledged"); return }
            self.acked = false
            self.send(["op": 1, "d": self.seq as Any])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + interval * Double.random(in: 0.1...0.9)) { [weak self] in
            guard let self, self.running else { return }
            beat()
            let t = Timer(timeInterval: interval, repeats: true) { _ in beat() }
            t.tolerance = 2
            RunLoop.main.add(t, forMode: .common)
            self.heartbeat = t
        }
    }

    private func dispatch(_ t: String, _ d: [String: Any]) {
        switch t {
        case "READY":
            retries = 0
            readyAt = Date()
            sessionID = d["session_id"] as? String
            resumeURL = d["resume_gateway_url"] as? String
            ready(d)
            log("ready: \(summary)")
        case "RESUMED":
            retries = 0
            log("resumed")
        case "MESSAGE_CREATE": message(d)
        case "CHANNEL_CREATE", "CHANNEL_UPDATE", "THREAD_CREATE": addChannel(d, guild: d["guild_id"] as? String)
        case "CHANNEL_DELETE": if let id = d["id"] as? String { channels[id] = nil; quietDMs.remove(id) }
        case "USER_GUILD_SETTINGS_UPDATE": addSettings(d)
        case "CALL_CREATE": call(d)
        case "SESSIONS_REPLACE":
            // The account's overall status is the session called "all" (or the first one).
            let sessions = (d["sessions"] as? [[String: Any]]) ?? (dIsArray ?? [])
            let all = sessions.first { $0["session_id"] as? String == "all" } ?? sessions.first
            if let status = all?["status"] as? String {
                let now = status == "dnd"
                if now != dnd { dnd = now; log("status \(status)") }
            }
        case "RELATIONSHIP_ADD":
            if d["type"] as? Int == 2, let id = d["id"] as? String { blocked.insert(id) }
        case "RELATIONSHIP_REMOVE":
            if let id = d["id"] as? String { blocked.remove(id) }
        default: break
        }
    }

    // MARK: READY

    func ready(_ d: [String: Any]) {
        me = (d["user"] as? [String: Any])?["id"] as? String ?? ""
        let users = (d["users"] as? [[String: Any]] ?? []).reduce(into: [String: [String: Any]]()) { m, u in
            if let id = u["id"] as? String { m[id] = u }
        }
        for g in d["guilds"] as? [[String: Any]] ?? [] {
            guard let id = g["id"] as? String else { continue }
            let props = g["properties"] as? [String: Any] ?? g
            guildNames[id] = props["name"] as? String ?? "Server"
            guildDefault[id] = props["default_message_notifications"] as? Int ?? 1
            for c in g["channels"] as? [[String: Any]] ?? [] { addChannel(c, guild: id) }
            for c in g["threads"] as? [[String: Any]] ?? [] { addChannel(c, guild: id) }
            if let members = g["members"] as? [[String: Any]],
               let mine = members.first(where: { (($0["user"] as? [String: Any])?["id"] as? String) == me }) {
                myRoles[id] = Set(mine["roles"] as? [String] ?? [])
            }
        }
        // Newer READY shapes: my membership per guild, in guild order.
        if let merged = d["merged_members"] as? [[[String: Any]]], let guilds = d["guilds"] as? [[String: Any]] {
            for (i, list) in merged.enumerated() where i < guilds.count {
                if let gid = guilds[i]["id"] as? String, let mine = list.first(where: { $0["user_id"] as? String == me }) {
                    myRoles[gid] = Set(mine["roles"] as? [String] ?? [])
                }
            }
        }
        for c in d["private_channels"] as? [[String: Any]] ?? [] {
            var c = c
            if c["recipients"] == nil, let ids = c["recipient_ids"] as? [String] {
                c["recipients"] = ids.compactMap { users[$0] }
            }
            addChannel(c, guild: nil)
        }
        for r in d["relationships"] as? [[String: Any]] ?? [] where r["type"] as? Int == 2 {
            if let id = r["id"] as? String { blocked.insert(id) }
        }
        let settings = d["user_guild_settings"]
        let entries = (settings as? [String: Any])?["entries"] as? [[String: Any]] ?? settings as? [[String: Any]] ?? []
        for e in entries { addSettings(e) }
    }

    private func addChannel(_ c: [String: Any], guild: String?) {
        guard let id = c["id"] as? String else { return }
        if c["is_message_request"] as? Bool == true || c["is_spam"] as? Bool == true { quietDMs.insert(id) }
        else if c["is_message_request"] != nil || c["is_spam"] != nil { quietDMs.remove(id) }
        let type = c["type"] as? Int ?? 0
        var name = c["name"] as? String ?? ""
        if name.isEmpty, let rec = c["recipients"] as? [[String: Any]] {
            name = rec.map { displayName($0) }.joined(separator: ", ")
        }
        channels[id] = (name, guild ?? c["guild_id"] as? String, c["parent_id"] as? String, type)
    }

    private func addSettings(_ e: [String: Any]) {
        guildSettings[e["guild_id"] as? String ?? "@me"] = e
    }

    private func displayName(_ u: [String: Any]) -> String {
        u["global_name"] as? String ?? u["username"] as? String ?? "Someone"
    }

    // MARK: Rules

    private func isMuted(_ entry: [String: Any]?) -> Bool {
        guard let e = entry, e["muted"] as? Bool == true else { return false }
        if let cfg = e["mute_config"] as? [String: Any], let end = cfg["end_time"] as? String,
           let date = ISO8601DateFormatter.flexible.date(from: end) ?? ISO8601DateFormatter().date(from: end) {
            return date > Date()
        }
        return true
    }

    private func override(_ entry: [String: Any]?, _ channel: String) -> [String: Any]? {
        (entry?["channel_overrides"] as? [[String: Any]])?.first { $0["channel_id"] as? String == channel }
    }

    // Returns the notification Discord would show for this message, or nil.
    func decide(_ d: [String: Any]) -> WatchedMessage? {
        guard !dnd, let author = d["author"] as? [String: Any], let authorID = author["id"] as? String,
              authorID != me, !blocked.contains(authorID), let channelID = d["channel_id"] as? String else { return nil }
        let type = d["type"] as? Int ?? 0
        guard [0, 19, 20, 23].contains(type) else { return nil }   // default, reply, slash command, context menu command
        if (d["flags"] as? Int ?? 0) & 4096 != 0 { return nil }    // sent with @silent
        let guild = d["guild_id"] as? String
        let chan = channels[channelID]
        let name = displayName(author)
        var text = d["content"] as? String ?? ""
        if text.isEmpty { text = (d["attachments"] as? [Any])?.isEmpty == false ? "Sent an attachment" : ((d["embeds"] as? [Any])?.isEmpty == false ? "Sent an embed" : "Sent a message") }
        text = readable(text, mentions: d["mentions"] as? [[String: Any]] ?? [])

        guard let guild else {
            // DMs and group DMs. Message requests and spam stay quiet, as in Discord.
            if quietDMs.contains(channelID) { return nil }
            let entry = guildSettings["@me"]
            if isMuted(override(entry, channelID)) { return nil }
            let isGroup = chan?.type == 3
            let title = isGroup ? "\(name) (\(chan?.name ?? "Group"))" : name
            return WatchedMessage(title: title, body: text, path: "/channels/@me/\(channelID)", thread: channelID)
        }

        let entry = guildSettings[guild]
        if isMuted(entry) { return nil }
        let chanEntry = override(entry, channelID)
        let parentEntry = chan?.parent.flatMap { override(entry, $0) }
        if isMuted(chanEntry) || isMuted(parentEntry) { return nil }

        func level(_ e: [String: Any]?) -> Int? {
            guard let v = e?["message_notifications"] as? Int, v != 3 else { return nil }   // 3 = inherit
            return v
        }
        let lvl = level(chanEntry) ?? level(parentEntry) ?? level(entry) ?? guildDefault[guild] ?? 1
        if lvl == 2 { return nil }
        if lvl == 1 {
            let mentions = (d["mentions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            var mentioned = mentions.contains(me)
            if !mentioned, d["mention_everyone"] as? Bool == true, entry?["suppress_everyone"] as? Bool != true { mentioned = true }
            if !mentioned, entry?["suppress_roles"] as? Bool != true,
               !Set(d["mention_roles"] as? [String] ?? []).isDisjoint(with: myRoles[guild] ?? []) { mentioned = true }
            if !mentioned, let ref = d["referenced_message"] as? [String: Any],
               (ref["author"] as? [String: Any])?["id"] as? String == me, mentions.contains(me) { mentioned = true }
            guard mentioned else { return nil }
        }
        let where_ = [chan.map { "#" + $0.name }, guildNames[guild]].compactMap { $0 }.joined(separator: ", ")
        return WatchedMessage(title: where_.isEmpty ? name : "\(name) (\(where_))", body: text,
                              path: "/channels/\(guild)/\(channelID)", thread: channelID)
    }

    // Turns <@id>, <#id>, <:emoji:id> and similar into plain text.
    private func readable(_ s: String, mentions: [[String: Any]] = []) -> String {
        var out = s
        for u in mentions {
            guard let id = u["id"] as? String else { continue }
            let name = id == me ? "you" : displayName(u)
            out = out.replacingOccurrences(of: "<@\(id)>", with: "@" + name).replacingOccurrences(of: "<@!\(id)>", with: "@" + name)
        }
        out = out.replacingOccurrences(of: "<a?:([A-Za-z0-9_]+):\\d+>", with: ":$1:", options: .regularExpression)
        out = out.replacingOccurrences(of: "<#(\\d+)>", with: "#channel", options: .regularExpression)
        out = out.replacingOccurrences(of: "<@[!&]?\\d+>", with: "@someone", options: .regularExpression)
        for (id, c) in channels where out.contains("#channel") && s.contains("<#\(id)>") {
            out = out.replacingOccurrences(of: "#channel", with: "#" + c.name)
        }
        return out.count > 300 ? String(out.prefix(300)) + "…" : out
    }

    private func message(_ d: [String: Any]) {
        if let n = decide(d) { onNotify(n) }
    }

    private func call(_ d: [String: Any]) {
        guard !dnd, let channelID = d["channel_id"] as? String,
              (d["ringing"] as? [String] ?? []).contains(me) else { return }
        let name = channels[channelID]?.name ?? "Someone"
        onNotify(WatchedMessage(title: name, body: "Incoming call", path: "/channels/@me/\(channelID)", thread: channelID))
    }

    // Tests feed made-up events through the same rules.
    func testDecide(_ d: [String: Any]) -> WatchedMessage? { decide(d) }
    func testSessions(_ list: [[String: Any]]) { dIsArray = list; dispatch("SESSIONS_REPLACE", [:]) }
    var isDND: Bool { dnd }
    func testReady(_ d: [String: Any], me id: String, dnd: Bool) { self.dnd = dnd; ready(d); if me.isEmpty { me = id } }
}

extension ISO8601DateFormatter {
    static let flexible: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
