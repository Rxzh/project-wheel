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

    private func render(_ state: WheelState, to name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["WHEEL_PREVIEW_DIR"] else {
            throw XCTSkip("WHEEL_PREVIEW_DIR is not set")
        }
        state.center = CGPoint(x: Self.side / 2, y: Self.side / 2)
        let view = ZStack {
            LinearGradient(colors: [Color(red: 0.36, green: 0.47, blue: 0.62), Color(red: 0.75, green: 0.62, blue: 0.55)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            WheelView(state: state, onClick: {})
        }.frame(width: Self.side, height: Self.side)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // On screen, for the real materials.
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: Self.side, height: Self.side),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .popUpMenu
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let shot = Process()
        shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        shot.arguments = ["-x", "-o", "-l\(window.windowNumber)", dir + "/\(name)-screen.png"]
        try shot.run()
        shot.waitUntilExit()
        window.orderOut(nil)

        // Off screen, in case the screen cannot be captured.
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir + "/\(name).png"))
    }

    private func state(_ sessions: [SessionInfo], selected: Int? = nil) -> WheelState {
        var slots = WheelSlots()
        let state = WheelState()
        state.places = slots.place(sessions)
        state.selected = selected
        return state
    }

    func testIdle() throws { try render(state(samples), to: "idle") }

    func testSelected() throws { try render(state(samples, selected: 1), to: "selected") }

    func testTwoPages() throws {
        let more = [session("blog", .running), session("dotfiles", .running), session("cv", .running),
                    session("budget", .failed), session("recettes", .running)]
        try render(state(samples + more), to: "two-pages")
    }
}
