import Foundation
import SwiftUI

enum SessionStatus: Int {
    case needsPermission = 0  // blocked on an approval
    case waiting = 1          // turn finished, your move
    case failed = 2           // turn ended on an API error
    case running = 3          // working on its own
    case background = 4       // turn ended, but its background tasks (workflow, shells) still run
    case free = 5             // free project: windows only, no session behind it

    var needsYou: Bool { self != .running && self != .background && self != .free }

    var label: String {
        switch self {
        case .needsPermission: return "Permission demandée"
        case .waiting: return "À toi"
        case .failed: return "Erreur"
        case .running: return "Tourne"
        case .background: return "Tourne en fond"
        case .free: return "Projet libre"
        }
    }

    var color: Color {
        switch self {
        case .needsPermission: return .red
        case .waiting: return .orange
        case .failed: return .purple
        case .running: return .green
        case .background: return .mint
        case .free: return .gray
        }
    }
}

enum AgentKind: String {
    case claude
    case agy
    case codex
}

struct SessionInfo: Identifiable {
    let id: String
    var host: String
    var isLocal: Bool
    var agent: AgentKind = .claude
    var cwd: String = ""
    var status: SessionStatus = .waiting
    var statusSince: Date = Date()
    var lastEventAt: Date = .distantPast
    var hasHookEvents = false
    var sawPermissionRequest = false
    var lastPrompt: String = ""
    var lastMessage: String = ""
    var permissionTool: String = ""
    var backgroundTasks = 0     // still running when the last turn ended
    var tmuxPane: String = ""   // e.g. "%0"
    var pid: Int32 = 0          // local sessions only (from the registry)
    var registered = false      // present in its machine's session registry
    var registryHost = ""
    var bridgeId = ""           // Claude remote-control session id ("session_…"), if any
    var remoteUrl = ""          // agy remote-control URL ("https://antigravity.google…"), if any
    var title: String = ""
    var isFree = false          // created by hand in the menu; id is "free:<uuid>"
    var customName = ""         // user-chosen display name, if any
    var entrypoint = ""         // registry: "cli", "claude-desktop"…
    var engaged = false         // saw a hook event past a fresh SessionStart
    var firstSeen = Date()      // when this app first heard of the session

    /// A scheduled task is only recognisable by its first prompt, which follows
    /// SessionStart by a couple of seconds. Until then a session Claude Desktop
    /// just started (or one the registry has not described yet) stays hidden,
    /// so that tasks never flash in the list.
    var isHeld: Bool {
        // For agy and Codex only a live registry entry confirms a replayed event.
        if agent != .claude && !registered && !isFree { return true }
        return !isFree && !engaged && (entrypoint == "claude-desktop" || !registered)
            && Date().timeIntervalSince(firstSeen) < SessionInfo.holdFor
    }
    static var holdFor: TimeInterval = 15
    /// How long a session the registry does not list is kept: a new session's
    /// first hook event can arrive before its registry entry is written.
    static var unregisteredGrace: TimeInterval = 30

    var projectName: String {
        if !customName.isEmpty { return customName }
        // Windows hosts report paths with backslashes.
        let name = cwd.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        return name.isEmpty ? "?" : name
    }

    /// What attached windows hang on. Not keyed on the host name: hook events
    /// and the registry spell the same host differently.
    var projectKey: String { isFree ? id : (isLocal ? "local:" : "remote:") + cwd }

    /// Stable per-project hue so a project always has the same colour.
    var projectColor: Color { Color(hue: projectHue, saturation: 0.55, brightness: 0.85) }

    var projectHue: Double {
        var h: UInt32 = 2166136261
        for b in (isFree ? id : host + cwd).utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return Double(h % 360) / 360.0
    }

    /// The one line that best reminds you what is pending.
    var reminder: String {
        switch status {
        case .needsPermission:
            return permissionTool.isEmpty ? "Attend une autorisation" : "Veut utiliser : \(permissionTool)"
        case .running:
            return lastPrompt.isEmpty ? lastMessage : "› " + lastPrompt
        default:
            let text = lastMessage.isEmpty ? (lastPrompt.isEmpty ? "" : "› " + lastPrompt) : lastMessage
            return status == .background ? "⏳ tâches de fond en cours · " + text : text
        }
    }
}

struct AppConfig: Codable {
    var remotes: [String] = []
    var codexHostIds: [String: String]? = nil
    /// Optional per-host Antigravity Remote Control URLs (e.g. {"labdesktop": "https://antigravity.google.com/r/..."}).
    var agyRemoteUrls: [String: String]? = nil

    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".project-wheel")
    static var url: URL { dir.appendingPathComponent("config.json") }

    static func load() -> AppConfig {
        guard let data = try? Data(contentsOf: url),
              let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else { return AppConfig() }
        return cfg
    }
}

final class Store: ObservableObject {
    @Published private(set) var sessions: [String: SessionInfo] = [:]
    @Published var remoteConnected: [String: Bool] = [:] {
        didSet {
            let now = Date()
            for (host, up) in remoteConnected {
                if up { downSince[host] = nil } else if downSince[host] == nil { downSince[host] = now }
            }
        }
    }
    /// Since when each unreachable remote has been so.
    private var downSince: [String: Date] = [:]
    /// A remote that stays unreachable this long loses its sessions: nothing says
    /// what they are doing any more. They come back when the connection does.
    static var dropRemoteAfter: TimeInterval = 60
    /// Remotes whose registry has listed a Claude session: there, a terminal
    /// session without an entry is a closed one.
    private var claudeRegistryHosts = Set<String>()
    /// Set by the app: reconnects the remotes and reads the journals again.
    var onRefresh: (() -> Void)?

    /// Forget every session, so that only what the journals and registries
    /// still vouch for comes back.
    func reset() {
        sessions.removeAll()
        ignoredByHost.removeAll()
        parkedByHost.removeAll()
        pendingRegistry.removeAll()
    }

    /// Called every second: drop the sessions of remotes that stay unreachable.
    func dropUnreachableRemotes() {
        let now = Date()
        let dead = Set(downSince.filter { now.timeIntervalSince($0.value) > Self.dropRemoteAfter }.keys)
        guard !dead.isEmpty, sessions.values.contains(where: { !$0.isLocal && dead.contains($0.registryHost) }) else { return }
        sessions = sessions.filter { $0.value.isLocal || !dead.contains($0.value.registryHost) }
    }

    /// Sessions with no registry entry (remote, Desktop…) are dropped after this much silence.
    private let staleAfter: TimeInterval = 12 * 3600

    /// Everything the list and the wheel show: sessions first (those that need
    /// you on top), then free projects, with user-chosen names applied.
    var sorted: [SessionInfo] {
        let live = sessions.values.filter { !$0.isHeld }.sorted {
            if $0.status != $1.status { return $0.status.rawValue < $1.status.rawValue }
            return $0.statusSince > $1.statusSince
        }.map { s -> SessionInfo in
            var s = s
            s.customName = names[s.projectKey] ?? ""
            return s
        }
        let free = freeProjects.map { p -> SessionInfo in
            var s = SessionInfo(id: p.id, host: "", isLocal: true)
            s.isFree = true
            s.customName = p.name
            s.status = .free
            s.statusSince = .distantPast
            return s
        }
        return live + free
    }

    // MARK: Free projects and custom names (~/.project-wheel/projects.json)

    struct FreeProject: Codable { var id: String; var name: String }
    private struct ProjectsFile: Codable { var free: [FreeProject] = []; var names: [String: String] = [:] }

    @Published private(set) var freeProjects: [FreeProject] = []
    @Published private(set) var names: [String: String] = [:]  // projectKey -> display name
    private static var projectsURL: URL { AppConfig.dir.appendingPathComponent("projects.json") }

    init() {
        if let data = try? Data(contentsOf: Self.projectsURL),
           let f = try? JSONDecoder().decode(ProjectsFile.self, from: data) {
            freeProjects = f.free
            names = f.names
        }
    }

    private func saveProjects() {
        try? FileManager.default.createDirectory(at: AppConfig.dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(ProjectsFile(free: freeProjects, names: names)) {
            try? data.write(to: Self.projectsURL, options: .atomic)
        }
    }

    func addFreeProject(name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        freeProjects.append(FreeProject(id: "free:" + UUID().uuidString, name: name))
        saveProjects()
    }

    /// Free projects stay separate from session projects even when a session
    /// later starts under the same name. An empty name restores a session
    /// project's folder name and leaves a free project unchanged.
    func rename(_ s: SessionInfo, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isFree {
            guard !name.isEmpty, let i = freeProjects.firstIndex(where: { $0.id == s.id }) else { return }
            freeProjects[i].name = name
        } else {
            names[s.projectKey] = name.isEmpty ? nil : name
        }
        saveProjects()
    }

    /// Its windows are detached, not closed.
    func deleteFreeProject(_ s: SessionInfo) {
        freeProjects.removeAll { $0.id == s.id }
        saveProjects()
        WindowManager.shared.detachAll(project: s.projectKey)
    }

    var needsYouCount: Int { sessions.values.filter { $0.status.needsYou && !$0.isHeld }.count }

    // MARK: Hook events

    /// `source` is the registry host the line came from: `localHost`, or the
    /// SSH alias of a remote.
    func apply(line: String, isLocal: Bool, source: String = Store.localHost) {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = obj["payload"] as? [String: Any],
              var sid = payload["session_id"] as? String,
              let event = payload["hook_event_name"] as? String else { return }
        let when = Date(timeIntervalSince1970: (obj["ts"] as? Double) ?? Date().timeIntervalSince1970)
        let host = (obj["host"] as? String) ?? "?"

        // A conversation parked in a background job keeps going there: its
        // events belong to the interactive session that parked it.
        let parked = parkedIn[sid] != nil
        if let parent = parkedIn[sid] {
            if event == "SessionEnd" { return }  // the job ends, the session stays
            sid = parent
        } else if event == "SessionEnd" {
            sessions[sid] = nil
            return
        }
        // Scheduled tasks (routines) run unattended: nobody is waiting on them.
        // Claude Desktop starts them as ordinary interactive sessions, so the
        // only thing that tells them apart is their first prompt.
        if event == "UserPromptSubmit", sessions[sid]?.engaged != true,
           let p = payload["prompt"] as? String, p.hasPrefix("<scheduled-task ") {
            unattendedIds.insert(sid)
        }
        // So do headless runs (claude -p, Agent SDK), which scripts and apps start.
        // Not a job a session parked its conversation in: that one stands for the session.
        if !parked, Self.isHeadless(obj["entry"] as? String) { unattendedIds.insert(sid) }
        if unattendedIds.contains(sid) {
            sessions[sid] = nil
            return
        }
        // Background jobs and spare sessions fire hooks too, but are not projects.
        if ignoredIds.contains(sid) { return }
        var s = sessions[sid] ?? SessionInfo(id: sid, host: host, isLocal: isLocal)
        if s.registryHost.isEmpty { s.registryHost = source }
        guard when >= s.lastEventAt else { return }  // replayed or out-of-order line
        s.lastEventAt = when
        s.hasHookEvents = true
        if event != "SessionStart" || (payload["source"] as? String ?? "startup") != "startup" { s.engaged = true }
        if let ag = obj["agent"] as? String, let kind = AgentKind(rawValue: ag) { s.agent = kind }
        if let u = obj["remoteUrl"] as? String, !u.isEmpty { s.remoteUrl = u }
        if s.entrypoint.isEmpty, let e = obj["entry"] as? String { s.entrypoint = e }
        if let cwd = payload["cwd"] as? String, s.cwd.isEmpty || event == "SessionStart" { s.cwd = cwd }
        if let pane = obj["tmux"] as? String, !pane.isEmpty { s.tmuxPane = pane }
        if let t = payload["session_title"] as? String, !t.isEmpty { s.title = t }

        func set(_ st: SessionStatus) {
            if s.status != st || s.statusSince == .distantPast { s.status = st; s.statusSince = when }
        }
        switch event {
        case "SessionStart":
            // A compaction restarts the session mid-turn: it is still working.
            if (payload["source"] as? String) != "compact" { set(.waiting) }
        case "UserPromptSubmit":
            if let p = payload["prompt"] as? String { s.lastPrompt = Self.oneLine(p) }
            s.backgroundTasks = 0
            set(.running)
        case "PostToolUse":
            set(.running)
        case "PermissionRequest":
            s.permissionTool = (payload["tool_name"] as? String) ?? ""
            s.sawPermissionRequest = true
            set(.needsPermission)
        case "Notification":
            switch payload["notification_type"] as? String {
            // Arrives seconds after PermissionRequest, possibly after the approval:
            // only trust it on versions that never send PermissionRequest.
            case "permission_prompt": if !s.sawPermissionRequest { set(.needsPermission) }
            case "idle_prompt", "agent_needs_input", "elicitation_dialog": if s.status == .running { set(.waiting) }
            default: break
            }
        case "Stop", "Interrupt":
            if let m = payload["last_assistant_message"] as? String { s.lastMessage = Self.oneLine(m) }
            // With background tasks still running, Claude is not waiting for you:
            // it will be woken up when they finish.
            s.backgroundTasks = (payload["bg"] as? Int) ?? 0
            set(s.backgroundTasks > 0 ? .background : .waiting)
        case "StopFailure":
            set(.failed)
        default:
            break
        }
        sessions[sid] = s
    }

    // MARK: Session registry (~/.claude/sessions/<pid>.json, undocumented)

    /// The registry tells us which sessions exist, their launch directory, tmux
    /// pane, remote-control id, and a coarse status that covers the transitions
    /// hooks miss. Local entries are read from disk; remote ones arrive through
    /// the SSH follower as a full snapshot per cycle.
    func refreshLocalRegistry() {
        let claudeDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
        let claudeFiles = (try? FileManager.default.contentsOfDirectory(at: claudeDir, includingPropertiesForKeys: nil)) ?? []
        var entries: [[String: Any]] = claudeFiles.filter { $0.pathExtension == "json" }.compactMap {
            guard let data = try? Data(contentsOf: $0),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = o["pid"] as? Int, kill(Int32(pid), 0) == 0 else { return nil }
            return o
        }
        let now = Date()
        let files = ["agy-sessions", "codex-sessions"].flatMap { name in
            (try? FileManager.default.contentsOfDirectory(
                at: AppConfig.dir.appendingPathComponent(name), includingPropertiesForKeys: nil)) ?? []
        }
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let pid = (o["pid"] as? Int) ?? 0
            if pid > 0 {
                if kill(Int32(pid), 0) != 0 {
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
            } else if let ms = o["statusUpdatedAt"] as? Double,
                      now.timeIntervalSince(Date(timeIntervalSince1970: ms / 1000)) > staleAfter {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            entries.append(o)
        }
        applyRegistry(entries, host: Self.localHost, isLocal: true)
    }

    static let localHost = "local"

    /// Session ids the registry lists with a kind other than "interactive"
    /// (background jobs, spares), per registry host.
    private var ignoredByHost: [String: Set<String>] = [:]
    private var ignoredIds: Set<String> { ignoredByHost.values.reduce(into: Set()) { $0.formUnion($1) } }
    /// Background job session id -> the interactive session that parked its
    /// conversation in it (registry `parkedJobId` matches the job's `jobId`).
    private var parkedByHost: [String: [String: String]] = [:]
    private var parkedIn: [String: String] { parkedByHost.values.reduce(into: [:]) { $0.merge($1) { a, _ in a } } }
    /// Sessions nobody sits in front of: their first prompt was a scheduled
    /// task, or they run headless. Kept after SessionEnd: the registry entry
    /// can outlive it, and a journal replay brings their events back.
    private var unattendedIds = Set<String>()

    /// Entrypoints of sessions started without a terminal: "sdk-cli" (claude -p),
    /// "sdk-ts", "sdk-py".
    static func isHeadless(_ entrypoint: String?) -> Bool { entrypoint?.hasPrefix("sdk-") == true }

    func applyRegistry(_ entries: [[String: Any]], host: String, isLocal: Bool) {
        // One agy process holds one conversation at a time, but a new one
        // (/clear, /resume) leaves the previous entry behind under the same pid:
        // keep the most recent.
        var newest: [Int: Double] = [:]
        for o in entries where o["agent"] as? String == "agy" {
            guard let pid = o["pid"] as? Int, pid > 0 else { continue }
            newest[pid] = max(newest[pid] ?? 0, (o["statusUpdatedAt"] as? Double) ?? 0)
        }
        let entries = entries.filter { o in
            guard o["agent"] as? String == "agy", let pid = o["pid"] as? Int, pid > 0 else { return true }
            return ((o["statusUpdatedAt"] as? Double) ?? 0) >= (newest[pid] ?? 0)
        }
        if !isLocal, entries.contains(where: { ($0["agent"] as? String ?? "claude") == "claude" && $0["sessionId"] != nil }) {
            claudeRegistryHosts.insert(host)
        }
        var alive = Set<String>()
        var ignored = Set<String>()
        // Background jobs by job id, to follow conversations parked in them.
        var jobs: [String: [String: Any]] = [:]
        for o in entries where (o["kind"] as? String ?? "interactive") != "interactive" {
            if let job = o["jobId"] as? String { jobs[job] = o }
        }
        var parked: [String: String] = [:]
        for o in entries {
            guard let sid = o["sessionId"] as? String else { continue }
            guard (o["kind"] as? String ?? "interactive") == "interactive" else {
                ignored.insert(sid)
                continue
            }
            // The registry also knows the entrypoint, for hooks that do not report it.
            if Self.isHeadless(o["entrypoint"] as? String) { unattendedIds.insert(sid) }
            if unattendedIds.contains(sid) {
                sessions[sid] = nil
                continue
            }
            // The job carries the conversation from now on, so its status is the session's.
            var o = o
            if let job = o["parkedJobId"] as? String, let j = jobs[job], let jsid = j["sessionId"] as? String {
                parked[jsid] = sid
                ignored.remove(jsid)
                o["status"] = j["status"]
                o["statusUpdatedAt"] = j["statusUpdatedAt"]
            }
            alive.insert(sid)
            var s = sessions[sid] ?? SessionInfo(id: sid, host: host, isLocal: isLocal)
            s.registered = true
            s.registryHost = host
            s.entrypoint = (o["entrypoint"] as? String) ?? ""
            if let ag = o["agent"] as? String, let kind = AgentKind(rawValue: ag) { s.agent = kind }
            if let u = o["remoteUrl"] as? String, !u.isEmpty { s.remoteUrl = u }
            if isLocal { s.pid = Int32((o["pid"] as? Int) ?? 0) }
            // The launch directory identifies the project; hook cwd can drift with `cd`.
            if let cwd = o["cwd"] as? String, !cwd.isEmpty { s.cwd = cwd }
            if let t = o["tmux"] as? String, let pane = t.split(separator: ".").last { s.tmuxPane = String(pane) }
            if s.title.isEmpty { s.title = (o["name"] as? String) ?? "" }
            s.bridgeId = (o["bridgeSessionId"] as? String) ?? ""
            // Registry status: "busy", "idle", "waiting" (blocked on a permission),
            // or "shell" (turn ended, background tasks still running).
            let regStatus: SessionStatus
            switch o["status"] as? String {
            case "busy": regStatus = .running
            case "shell": regStatus = .background
            case "waiting": regStatus = .needsPermission
            default: regStatus = .waiting
            }
            let since = Date(timeIntervalSince1970: ((o["statusUpdatedAt"] as? Double) ?? 0) / 1000)
            if !s.hasHookEvents {
                if s.status != regStatus || s.statusSince != since { s.status = regStatus; s.statusSince = since }
            } else if since.timeIntervalSince(s.lastEventAt) > 1.5, regStatus != s.status,
                      !(s.status == .failed && regStatus == .waiting) {
                // The registry moved after the last hook event. Hooks miss some
                // transitions: Escape fires no Stop, and nothing fires between an
                // approval and the end of a long tool call.
                s.status = regStatus
                s.statusSince = since
            }
            // Events the job sent before we knew it was parked (journal replay).
            if let jsid = parked.first(where: { $0.value == sid })?.key, let j = sessions[jsid] {
                if j.lastEventAt > s.lastEventAt {
                    s.lastEventAt = j.lastEventAt
                    s.hasHookEvents = true
                    s.status = j.status
                    s.statusSince = j.statusSince
                    if !j.lastPrompt.isEmpty { s.lastPrompt = j.lastPrompt }
                    if !j.lastMessage.isEmpty { s.lastMessage = j.lastMessage }
                    s.permissionTool = j.permissionTool
                    s.sawPermissionRequest = s.sawPermissionRequest || j.sawPermissionRequest
                    s.backgroundTasks = j.backgroundTasks
                }
                sessions[jsid] = nil
            }
            sessions[sid] = s
        }
        for sid in ignored { sessions[sid] = nil }  // may have been created from its hook events
        ignoredByHost[host] = ignored
        parkedByHost[host] = parked
        let now = Date()
        for (sid, s) in sessions {
            if s.registered && s.registryHost == host && !alive.contains(sid) {
                sessions[sid] = nil  // gone without a SessionEnd
            } else if !s.registered && now.timeIntervalSince(s.lastEventAt) > staleAfter {
                sessions[sid] = nil
            } else if !s.registered && s.agent != .claude && now.timeIntervalSince(s.firstSeen) > SessionInfo.unregisteredGrace {
                sessions[sid] = nil  // closed: a replayed journal brought it back
            } else if !s.registered && s.agent == .claude && s.entrypoint == "cli" && s.registryHost == host
                        && (isLocal || claudeRegistryHosts.contains(host))
                        && now.timeIntervalSince(s.firstSeen) > SessionInfo.unregisteredGrace {
                // A terminal session that died without a SessionEnd (killed, crashed):
                // every live one has a registry entry, so a replayed journal brought
                // this one back. On a remote, only once its registry has proved
                // that it lists Claude sessions (older Claude Code has none).
                sessions[sid] = nil
            }
        }
    }

    /// One line from a remote follower: a journal event, a registry entry, or
    /// the marker that ends a registry snapshot.
    private var pendingRegistry: [String: [[String: Any]]] = [:]

    func applyRemote(line: String, host: String) {
        if line == "PW_REG_END" {
            applyRegistry(pendingRegistry[host] ?? [], host: host, isLocal: false)
            pendingRegistry[host] = []
            return
        }
        guard let data = line.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if o["payload"] != nil {
            apply(line: line, isLocal: false, source: host)
        } else if o["sessionId"] != nil {
            pendingRegistry[host, default: []].append(o)
        }
    }

    static func oneLine(_ s: String) -> String {
        let flat = s.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > 400 ? String(flat.prefix(400)) + "…" : flat
    }
}
