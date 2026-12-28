import XCTest
@testable import ProjectWheel

/// Which sessions appear in the list, and with what status.
final class StoreTests: XCTestCase {
    /// Stands in for the user's home, so that no test reads or changes the
    /// real ~/.claude and ~/.project-wheel. Set before AppConfig.dir is read.
    private static let home: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-wheel-tests-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        setenv("CFFIXED_USER_HOME", url.path, 1)
        return url
    }()

    private var store: Store!
    private let now = Date().timeIntervalSince1970

    override class func tearDown() {
        try? FileManager.default.removeItem(at: home)
        super.tearDown()
    }

    override func setUpWithError() throws {
        let home = Self.home
        guard AppConfig.dir.path.hasPrefix(home.path),
              FileManager.default.homeDirectoryForCurrentUser.path.hasPrefix(home.path) else {
            throw NSError(domain: "StoreTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "the home directory is not redirected: refusing to touch the real one"])
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: home.path) {
            try FileManager.default.removeItem(at: home.appendingPathComponent(name))
        }
        SessionInfo.holdFor = 15
        SessionInfo.unregisteredGrace = 30
        Store.dropRemoteAfter = 60
        store = Store()
    }

    // MARK: Helpers

    /// One journal line, `at` seconds from now.
    private func line(_ event: String, _ sid: String = "s", at: Double = 0, entry: String? = "cli",
                      agent: String? = nil, with payload: [String: Any] = [:]) -> String {
        var p: [String: Any] = ["hook_event_name": event, "session_id": sid, "cwd": "/work/app"]
        p.merge(payload) { $1 }
        var o: [String: Any] = ["ts": now + at, "host": "mac", "payload": p]
        o["entry"] = entry
        o["agent"] = agent
        return String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)!
    }

    private func send(_ event: String, _ sid: String = "s", at: Double = 0, entry: String? = "cli",
                      agent: String? = nil, with payload: [String: Any] = [:]) {
        store.apply(line: line(event, sid, at: at, entry: entry, agent: agent, with: payload), isLocal: true)
    }

    private func sendRemote(_ event: String, _ sid: String = "s", host: String = "lab", at: Double = 0) {
        store.applyRemote(line: line(event, sid, at: at), host: host)
    }

    /// One registry entry whose status changed `at` seconds from now.
    private func entry(_ sid: String = "s", status: String = "idle", at: Double = 0,
                       with more: [String: Any] = [:]) -> [String: Any] {
        ["sessionId": sid, "status": status, "statusUpdatedAt": (now + at) * 1000, "cwd": "/work/app",
         "entrypoint": "cli", "kind": "interactive"].merging(more) { $1 }
    }

    private func registry(_ entries: [String: Any]...) {
        store.applyRegistry(entries, host: Store.localHost, isLocal: true)
    }

    private func remoteRegistry(_ entries: [String: Any]..., host: String = "lab") {
        store.applyRegistry(entries, host: host, isLocal: false)
    }

    private var shown: [String] { store.sorted.map(\.id) }
    private var status: SessionStatus? { store.sessions["s"]?.status }

    // MARK: Status from hook events

    func testStatusFollowsATurn() {
        send("SessionStart", with: ["source": "startup"])
        XCTAssertEqual(status, .waiting)
        send("UserPromptSubmit", at: 1, with: ["prompt": "Fix\nthe bug"])
        XCTAssertEqual(status, .running)
        XCTAssertEqual(store.sessions["s"]?.lastPrompt, "Fix the bug")
        send("PermissionRequest", at: 2, with: ["tool_name": "Bash"])
        XCTAssertEqual(status, .needsPermission)
        XCTAssertEqual(store.sessions["s"]?.permissionTool, "Bash")
        send("PostToolUse", at: 3)
        XCTAssertEqual(status, .running)
        send("Stop", at: 4, with: ["last_assistant_message": "Done", "bg": 0])
        XCTAssertEqual(status, .waiting)
        XCTAssertEqual(store.sessions["s"]?.lastMessage, "Done")
    }

    func testStopWithBackgroundTasksIsNotWaitingForYou() {
        send("Stop", with: ["bg": 2])
        XCTAssertEqual(status, .background)
        XCTAssertEqual(store.needsYouCount, 0)
        send("Stop", at: 1, with: ["bg": 0])
        XCTAssertEqual(status, .waiting)
        XCTAssertEqual(store.needsYouCount, 1)
    }

    func testStopFailureAndInterrupt() {
        send("StopFailure")
        XCTAssertEqual(status, .failed)
        send("UserPromptSubmit", at: 1)
        send("Interrupt", at: 2)
        XCTAssertEqual(status, .waiting)
    }

    func testCompactionKeepsTheSessionRunning() {
        send("UserPromptSubmit")
        send("SessionStart", at: 1, with: ["source": "compact"])
        XCTAssertEqual(status, .running)
        send("SessionStart", at: 2, with: ["source": "resume"])
        XCTAssertEqual(status, .waiting)
    }

    func testPermissionNotificationOnlyCountsWithoutPermissionRequests() {
        send("UserPromptSubmit")
        send("Notification", at: 1, with: ["notification_type": "permission_prompt"])
        XCTAssertEqual(status, .needsPermission)
        send("PermissionRequest", at: 2, with: ["tool_name": "Bash"])
        send("PostToolUse", at: 3)
        send("Notification", at: 4, with: ["notification_type": "permission_prompt"])
        XCTAssertEqual(status, .running, "a late notification must not undo the approval")
    }

    func testIdleNotificationOnlyEndsARunningTurn() {
        send("UserPromptSubmit")
        send("Notification", at: 1, with: ["notification_type": "idle_prompt"])
        XCTAssertEqual(status, .waiting)
        send("Stop", at: 2, with: ["bg": 1])
        send("Notification", at: 3, with: ["notification_type": "idle_prompt"])
        XCTAssertEqual(status, .background)
    }

    func testOlderEventsAreIgnored() {
        send("UserPromptSubmit", at: 10)
        send("Stop", at: 5)
        XCTAssertEqual(status, .running)
    }

    func testMalformedLinesAreIgnored() {
        for l in ["", "not json", "[]", "{}", #"{"payload":{}}"#, #"{"payload":{"session_id":"s"}}"#] {
            store.apply(line: l, isLocal: true)
        }
        XCTAssertTrue(store.sessions.isEmpty)
    }

    func testSessionEndRemovesTheSession() {
        send("Stop")
        XCTAssertEqual(shown, ["s"])
        send("SessionEnd", at: 1)
        XCTAssertEqual(shown, [])
    }

    // MARK: Status from the registry

    func testRegistryStatusWithoutHookEvents() {
        for (raw, expected) in [("busy", SessionStatus.running), ("shell", .background),
                                ("waiting", .needsPermission), ("idle", .waiting)] {
            registry(entry(status: raw))
            XCTAssertEqual(status, expected, raw)
        }
    }

    func testRegistryOnlyOverridesHooksWhenItMovedLater() {
        send("UserPromptSubmit")
        registry(entry(status: "idle", at: 1))
        XCTAssertEqual(status, .running, "within the 1.5 s margin the hook event wins")
        registry(entry(status: "idle", at: 5))
        XCTAssertEqual(status, .waiting)
    }

    func testIdleRegistryDoesNotHideAFailure() {
        send("StopFailure")
        registry(entry(status: "idle", at: 5))
        XCTAssertEqual(status, .failed)
        registry(entry(status: "busy", at: 6))
        XCTAssertEqual(status, .running)
    }

    // MARK: Order of the list

    func testSessionsThatNeedYouComeFirstThenTheMostRecent() {
        send("UserPromptSubmit", "running")
        send("Stop", "background", with: ["bg": 1])
        send("StopFailure", "failed")
        send("Stop", "old", at: 1)
        send("Stop", "recent", at: 2)
        send("PermissionRequest", "blocked")
        XCTAssertEqual(shown, ["blocked", "recent", "old", "failed", "running", "background"])
        XCTAssertEqual(store.needsYouCount, 4)
    }

    func testFreeProjectsComeLastAndNeverNeedYou() {
        store.addFreeProject(name: " Notes ")
        store.addFreeProject(name: "  ")
        send("UserPromptSubmit")
        XCTAssertEqual(store.sorted.map(\.projectName), ["app", "Notes"])
        XCTAssertEqual(store.sorted.last?.status, .free)
        XCTAssertEqual(store.needsYouCount, 0)
    }

    // MARK: Sessions held back or left out

    func testFreshUnregisteredSessionIsHeldUntilItsFirstPrompt() {
        send("SessionStart", with: ["source": "startup"])
        XCTAssertEqual(shown, [])
        XCTAssertEqual(store.needsYouCount, 0)
        send("UserPromptSubmit", at: 1)
        XCTAssertEqual(shown, ["s"])
    }

    func testRegisteredTerminalSessionShowsAtOnce() {
        send("SessionStart", with: ["source": "startup"])
        registry(entry())
        XCTAssertEqual(shown, ["s"])
    }

    func testDesktopSessionIsHeldEvenWhenRegistered() {
        registry(entry(with: ["entrypoint": "claude-desktop"]))
        XCTAssertEqual(shown, [])
        SessionInfo.holdFor = -1
        XCTAssertEqual(shown, ["s"], "shown once the hold is over")
    }

    func testScheduledTaskNeverShows() {
        send("SessionStart", entry: "claude-desktop", with: ["source": "startup"])
        send("UserPromptSubmit", at: 1, entry: "claude-desktop", with: ["prompt": "<scheduled-task name=\"x\">"])
        send("Stop", at: 2, entry: "claude-desktop")
        registry(entry(with: ["entrypoint": "claude-desktop"]))
        XCTAssertNil(store.sessions["s"])
    }

    func testScheduledTaskTextInALaterPromptIsAnOrdinaryPrompt() {
        send("UserPromptSubmit", with: ["prompt": "Hello"])
        send("UserPromptSubmit", at: 1, with: ["prompt": "<scheduled-task name=\"x\">"])
        XCTAssertEqual(shown, ["s"])
    }

    func testHeadlessRunsNeverShow() {
        send("UserPromptSubmit", "hook", entry: "sdk-cli")
        registry(entry("registry", with: ["entrypoint": "sdk-py"]))
        send("Stop", "registry", at: 1, entry: nil)
        XCTAssertTrue(store.sessions.isEmpty)
    }

    func testBackgroundJobsNeverShow() {
        send("UserPromptSubmit", "job")
        registry(entry("job", with: ["kind": "background", "jobId": "j"]))
        XCTAssertNil(store.sessions["job"])
        send("Stop", "job", at: 1)
        XCTAssertNil(store.sessions["job"])
    }

    func testConversationParkedInAJobStaysUnderItsSession() {
        send("Stop", "s")
        send("UserPromptSubmit", "job", at: 1, with: ["prompt": "Go on"])
        registry(entry("s", with: ["parkedJobId": "j"]),
                 entry("job", status: "busy", at: 1, with: ["kind": "background", "jobId": "j"]))
        XCTAssertEqual(shown, ["s"])
        XCTAssertEqual(status, .running)
        XCTAssertEqual(store.sessions["s"]?.lastPrompt, "Go on")
        send("Stop", "job", at: 2, entry: "sdk-cli")
        XCTAssertEqual(status, .waiting)
        send("SessionEnd", "job", at: 3)
        XCTAssertEqual(shown, ["s"], "the job ends, the session stays")
    }

    func testReplayedAgySessionShowsOnlyOnceRegistered() {
        send("UserPromptSubmit", entry: nil, agent: "agy")
        XCTAssertEqual(shown, [])
        registry(entry(status: "busy", with: ["agent": "agy"]))
        XCTAssertEqual(shown, ["s"])
    }

    // MARK: Dead sessions (a261539)

    func testSessionGoneFromTheRegistryIsDroppedAtOnce() {
        send("Stop")
        registry(entry())
        XCTAssertEqual(shown, ["s"])
        registry()
        XCTAssertEqual(shown, [])
    }

    func testUnregisteredTerminalSessionIsDroppedAfterTheGracePeriod() {
        send("Stop")
        registry()
        XCTAssertEqual(shown, ["s"], "its registry entry may still be on its way")
        SessionInfo.unregisteredGrace = -1
        registry()
        XCTAssertEqual(shown, [])
    }

    func testUnregisteredDesktopSessionOutlivesTheGracePeriod() {
        SessionInfo.unregisteredGrace = -1
        send("Stop", entry: "claude-desktop")
        send("Stop", "unknown", entry: nil)
        registry()
        XCTAssertEqual(Set(shown), ["s", "unknown"])
    }

    func testUnregisteredSessionIsDroppedAfterTwelveHoursOfSilence() {
        send("Stop", "silent", at: -12 * 3600 - 60, entry: "claude-desktop")
        send("Stop", "recent", at: -12 * 3600 + 60, entry: "claude-desktop")
        registry()
        XCTAssertEqual(shown, ["recent"])
    }

    func testClosedAgyAndCodexSessionsAreDropped() {
        send("Stop", "agy", entry: nil, agent: "agy")
        send("Stop", "codex", agent: "codex")
        registry()
        XCTAssertEqual(store.sessions.count, 2)
        SessionInfo.unregisteredGrace = -1
        registry()
        XCTAssertTrue(store.sessions.isEmpty)
    }

    func testRemoteTerminalSessionIsKeptUntilItsRegistryListsClaude() {
        SessionInfo.unregisteredGrace = -1
        sendRemote("Stop")
        remoteRegistry()
        remoteRegistry(entry("a", with: ["agent": "agy"]), entry("c", with: ["agent": "codex"]))
        XCTAssertNotNil(store.sessions["s"], "nothing shows that this remote registers Claude sessions")
        remoteRegistry(entry("live"))
        XCTAssertEqual(shown, ["live"])
        sendRemote("Stop", at: 1)
        remoteRegistry()
        XCTAssertEqual(shown, [], "the remote has proved it once and for all")
    }

    func testOneRegistryDoesNotDropTheSessionsOfAnother() {
        SessionInfo.unregisteredGrace = -1
        sendRemote("Stop", "lab-session", host: "lab")
        remoteRegistry(entry("other-session"), host: "other")
        registry()
        XCTAssertEqual(Set(shown), ["lab-session", "other-session"])
    }

    func testOnlyTheNewestConversationOfAnAgyProcessIsKept() {
        registry(entry("old", at: 0, with: ["agent": "agy", "pid": 7]),
                 entry("new", at: 1, with: ["agent": "agy", "pid": 7]),
                 entry("other", at: 0, with: ["agent": "agy", "pid": 8]),
                 entry("no-pid-1", at: 0, with: ["agent": "agy", "pid": 0]),
                 entry("no-pid-2", at: 1, with: ["agent": "agy", "pid": 0]),
                 entry("claude", at: 0, with: ["pid": 7]))
        XCTAssertEqual(Set(shown), ["new", "other", "no-pid-1", "no-pid-2", "claude"])
    }

    func testUnreachableRemoteLosesItsSessionsAfterADelay() {
        send("Stop", "here")
        sendRemote("Stop", "lab-session", host: "lab")
        sendRemote("Stop", "other-session", host: "other")
        store.remoteConnected = ["lab": false, "other": true]
        store.dropUnreachableRemotes()
        XCTAssertEqual(store.sessions.count, 3, "a short cut keeps them")
        Store.dropRemoteAfter = -1
        store.dropUnreachableRemotes()
        XCTAssertEqual(Set(shown), ["here", "other-session"])
        store.remoteConnected["lab"] = true
        sendRemote("Stop", "lab-session", host: "lab")
        store.dropUnreachableRemotes()
        XCTAssertEqual(Set(shown), ["here", "other-session", "lab-session"], "back with the connection")
    }

    func testResetForgetsEverySession() {
        send("Stop")
        registry(entry("job", with: ["kind": "background"]))
        store.reset()
        XCTAssertTrue(store.sessions.isEmpty)
        send("Stop", "job")
        XCTAssertEqual(shown, ["job"], "the ignored jobs are forgotten too")
    }

    func testRemoteRegistryAppliesAtTheEndOfTheSnapshot() {
        store.applyRemote(line: #"{"sessionId":"s","agent":"codex","status":"busy","cwd":"/work"}"#, host: "lab")
        XCTAssertNil(store.sessions["s"])
        store.applyRemote(line: "PW_REG_END", host: "lab")
        XCTAssertEqual(status, .running)
        XCTAssertEqual(store.sessions["s"]?.isLocal, false)
        store.applyRemote(line: "PW_REG_END", host: "lab")
        XCTAssertNil(store.sessions["s"])
    }

    // MARK: Local registry files

    func testLocalRegistrySkipsAndCleansUpDeadProcesses() throws {
        // A process that has just been waited for: its pid is free.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try p.run()
        p.waitUntilExit()
        let dead = Int(p.processIdentifier), live = Int(getpid())
        let files: [(String, [String: Any])] = [
            (".claude/sessions/live.json", entry("claude-live", with: ["pid": live])),
            (".claude/sessions/dead.json", entry("claude-dead", with: ["pid": dead])),
            (".project-wheel/agy-sessions/live.json", entry("agy-live", with: ["agent": "agy", "pid": live])),
            (".project-wheel/agy-sessions/dead.json", entry("agy-dead", with: ["agent": "agy", "pid": dead])),
            (".project-wheel/codex-sessions/recent.json", entry("codex-recent", with: ["agent": "codex", "pid": 0])),
            (".project-wheel/codex-sessions/silent.json",
             entry("codex-silent", at: -13 * 3600, with: ["agent": "codex", "pid": 0])),
        ]
        for (path, object) in files {
            let url = Self.home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: url)
        }
        store.refreshLocalRegistry()
        XCTAssertEqual(Set(shown), ["claude-live", "agy-live", "codex-recent"])
        let left = files.map(\.0).filter {
            FileManager.default.fileExists(atPath: Self.home.appendingPathComponent($0).path)
        }
        XCTAssertEqual(left, files.map(\.0).filter {
            !$0.hasSuffix("agy-sessions/dead.json") && !$0.hasSuffix("silent.json")
        }, "only the app's own entries are deleted, never Claude Code's")
    }
}
