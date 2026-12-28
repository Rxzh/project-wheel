import Foundation

@main
struct CodexSmoke {
    static func main() {
        let store = Store()
        func send(_ line: String) { store.applyRemote(line: line, host: "lab") }
        send(#"{"agent":"codex","payload":{"session_id":"abc","hook_event_name":"UserPromptSubmit","prompt":"Hello"}}"#)
        send(#"{"agent":"codex","sessionId":"abc","status":"busy","cwd":"/work"}"#)
        send("PW_REG_END")
        let s = store.sessions["abc"]!
        precondition(s.agent == .codex && !s.isLocal && !s.isHeld && s.registryHost == "lab")
        precondition(s.status == .running && s.lastPrompt == "Hello")
        send(#"{"agent":"codex","payload":{"session_id":"abc","hook_event_name":"PermissionRequest"}}"#)
        precondition(store.sessions["abc"]?.status == .needsPermission)
        send(#"{"agent":"codex","payload":{"session_id":"abc","hook_event_name":"Interrupt"}}"#)
        precondition(store.sessions["abc"]?.status == .waiting)
        send("PW_REG_END")
        precondition(store.sessions["abc"] == nil)
        precondition(Switcher.codexURL("abc", hostID: nil)?.absoluteString == "codex://threads/abc")
        precondition(Switcher.codexURL("abc", hostID: "a&b")?.absoluteString == "codex://threads/abc?hostId=a%26b")
        precondition(Switcher.codexURL("../new", hostID: nil) == nil)
    }
}
