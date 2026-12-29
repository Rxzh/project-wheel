import SwiftUI
import XCTest
@testable import ProjectWheel

/// Draws the wheel with made-up projects, so that a change to its look can be
/// reviewed without a Mac. Runs only when WHEEL_PREVIEW_DIR says where to write.
@MainActor
final class WheelPreviewTests: XCTestCase {
    private static let side: CGFloat = 620

    private func session(_ name: String, _ status: SessionStatus, minutes: Double = 4, host: String = "",
                         agent: AgentKind = .claude, prompt: String = "", message: String = "") -> SessionInfo {
        var s = SessionInfo(id: name, host: host.isEmpty ? "mac" : host, isLocal: host.isEmpty)
        s.cwd = "/work/" + name
        s.status = status
        s.statusSince = Date().addingTimeInterval(-60 * minutes)
        s.agent = agent
        s.lastPrompt = prompt
        s.lastMessage = message
        s.permissionTool = status == .needsPermission ? "Bash" : ""
        return s
    }

    private var samples: [SessionInfo] {
        [
            session("atlas-api", .needsPermission, minutes: 2),
            session("site-vitrine", .waiting, minutes: 11,
                    message: "La page d'accueil est prête. Je peux passer à la page contact, ou tu préfères relire d'abord ?"),
            session("notes", .running, prompt: "Ajoute la recherche plein texte"),
            session("ml-pipeline", .background, minutes: 38, host: "lab", message: "L'entraînement continue."),
            session("facturation-clients", .running, agent: .codex, prompt: "Corrige l'arrondi de la TVA"),
        ]
    }

    /// Something to see through the glass.
    private var desktop: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.56, green: 0.81, blue: 1), Color(red: 1, green: 0.7, blue: 0.54),
                                    Color(red: 0.43, green: 0.49, blue: 1)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(alignment: .leading, spacing: 14) {
                ForEach(0..<10, id: \.self) { i in
                    Capsule().fill(i % 3 == 1 ? Color.blue.opacity(0.6) : .gray.opacity(0.4)).frame(width: i % 3 == 1 ? 180 : 290, height: 9)
                }
            }
            .padding(24)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
            .offset(x: -110, y: -80)
            Text(String(repeating: "let session = store.sorted.first\nif session.needsYou { open(session) }\n", count: 7))
                .font(.system(size: 13, design: .monospaced))
                .padding(20)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
                .offset(x: 110, y: 110)
        }
    }

    private func render(_ sessions: [SessionInfo], selected: Int? = nil, dark: Bool = false, overLight: Bool = false, to name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["WHEEL_PREVIEW_DIR"] else {
            throw XCTSkip("WHEEL_PREVIEW_DIR is not set")
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var slots = WheelSlots()
        let state = WheelState()
        state.places = slots.place(sessions)
        state.select(selected)
        state.center = CGPoint(x: Self.side / 2, y: Self.side / 2)

        // Two windows, as in real use: the glass has to show what is behind its own.
        let screen = try XCTUnwrap(NSScreen.main).frame
        let frame = NSRect(x: 60, y: 40, width: Self.side, height: Self.side)
        let back = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        back.contentView = NSHostingView(rootView: desktop)
        let front = WheelPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        front.isOpaque = false
        front.backgroundColor = .clear
        front.hasShadow = false
        front.contentView = NSHostingView(rootView: WheelView(state: state, onClick: {}))
        for w in [back, front] {
            w.isReleasedWhenClosed = false
            w.level = .popUpMenu
            w.appearance = NSAppearance(named: dark && !(overLight && w === back) ? .darkAqua : .aqua)
        }
        back.orderFrontRegardless()
        front.makeKeyAndOrderFront(nil)
        defer { front.orderOut(nil); back.orderOut(nil) }
        if !front.isKeyWindow { print("\(name): not key, so the glass is drawn as a plain blur") }
        RunLoop.main.run(until: Date().addingTimeInterval(1))

        let shot = Process()
        shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        let top = screen.maxY - frame.maxY
        shot.arguments = ["-x", "-R\(Int(frame.minX)),\(Int(top)),\(Int(Self.side)),\(Int(Self.side))", dir + "/\(name).png"]
        try shot.run()
        shot.waitUntilExit()
    }

    func testTrials() throws {
        defer { wheelGlassTrial = 0 }
        print("reduce transparency: \(NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)")
        for i in 1...7 {
            wheelGlassTrial = i
            try render(samples, selected: 1, to: "trial\(i)")
            try render(samples, selected: 1, dark: true, overLight: true, to: "trial\(i)-dark")
        }
    }

    func testIdle() throws { try render(samples, to: "idle") }
    func testSelected() throws { try render(samples, selected: 1, to: "selected") }
    func testDark() throws { try render(samples, selected: 1, dark: true, to: "dark") }

    /// The hardest case for the text: light windows behind the dark wheel.
    func testDarkOverLight() throws { try render(samples, selected: 1, dark: true, overLight: true, to: "dark-over-light") }

    func testTwoPages() throws {
        let more = [session("blog", .running), session("dotfiles", .running), session("cv", .running),
                    session("budget", .failed), session("recettes", .running)]
        try render(samples + more, to: "two-pages")
    }
}
