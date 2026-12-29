import AppKit
import Carbon.HIToolbox
import SwiftUI

/// System-wide hotkeys with press and release callbacks (Carbon: needs no permission).
/// One application-wide handler dispatches on EventHotKeyID.id.
final class HotKey {
    private static var callbacks: [UInt32: (down: () -> Void, up: () -> Void)] = [:]
    private static var nextID: UInt32 = 1
    private static var installed = false
    private var ref: EventHotKeyRef?
    private let id: UInt32

    init(keyCode: Int, modifiers: Int, onDown: @escaping () -> Void, onUp: @escaping () -> Void) {
        Self.installHandler()
        let n = Self.nextID
        Self.nextID += 1
        id = n
        Self.callbacks[n] = (onDown, onUp)
        let hk = EventHotKeyID(signature: 0x5057_484C, id: n)
        RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hk, GetApplicationEventTarget(), 0, &ref)
    }

    /// Gives the key back to the other apps.
    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        Self.callbacks[id] = nil
    }

    /// Carbon hotkeys take a physical key position: find the key that types `char`
    /// on the current layout (on AZERTY, "a" sits where QWERTY has Q).
    static func keyCode(for char: Character, fallback: Int) -> Int {
        guard let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return fallback }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buf -> Int in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return fallback }
            for code in 0..<128 {
                var dead: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var len = 0
                let err = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                         OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
                if err == noErr, len == 1, String(utf16CodeUnits: chars, count: 1) == String(char) { return code }
            }
            return fallback
        }
    }

    /// Installed once: a handler per hotkey would fire every callback for each key.
    private static func installHandler() {
        guard !installed else { return }
        installed = true
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            let err = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard err == noErr else { return OSStatus(eventNotHandledErr) }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            DispatchQueue.main.async {
                guard let cb = HotKey.callbacks[hk.id] else { return }
                pressed ? cb.down() : cb.up()
            }
            return noErr
        }, 2, &specs, nil, nil)
    }
}

final class WheelState: ObservableObject {
    /// Every place on the wheel, page after page; nil where no project sits.
    @Published var places: [SessionInfo?] = []
    @Published var page = 0
    @Published var selected: Int?  // place on the current page
    @Published var center: CGPoint = .zero  // in view coordinates (y down)
    /// Set in attach mode: the window that choosing a sector attaches.
    @Published var attaching: CapturedWindow?

    var sessions: [SessionInfo] { places.compactMap { $0 } }
    var pageCount: Int { max(1, (places.count + WheelSlots.perPage - 1) / WheelSlots.perPage) }
    var selectedSession: SessionInfo? { selected.flatMap { session(at: $0) } }

    func session(at place: Int, page: Int? = nil) -> SessionInfo? {
        let i = (page ?? self.page) * WheelSlots.perPage + place
        return places.indices.contains(i) ? places[i] : nil
    }

    func sessions(onPage page: Int) -> [SessionInfo] {
        (0..<WheelSlots.perPage).compactMap { session(at: $0, page: page) }
    }
}

/// Covers the screen while the wheel is open; scrolling turns its pages.
final class WheelPanel: NSPanel {
    var onScroll: ((Int) -> Void)?
    private var travel: CGFloat = 0
    private var turned = false
    private var lastStep = Date.distantPast

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .scrollWheel else { return super.sendEvent(event) }
        let d = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) ? event.scrollingDeltaY : event.scrollingDeltaX
        if event.hasPreciseScrollingDeltas {
            // Trackpad: one page per swipe, whatever its length or momentum.
            if event.phase == .began { travel = 0; turned = false }
            guard event.momentumPhase.isEmpty, !turned else { return }
            travel += d
            if abs(travel) > 24 { turned = true; onScroll?(travel < 0 ? 1 : -1) }
        } else if d != 0, Date().timeIntervalSince(lastStep) > 0.15 {
            lastStep = Date()
            onScroll?(d < 0 ? 1 : -1)
        }
    }
}

/// Shows the wheel around the cursor while the hotkey is held; releasing over a
/// sector switches to that project. A quick tap keeps it open until a click.
final class WheelController {
    static let outerRadius: CGFloat = 270
    static let innerRadius: CGFloat = 128

    private let store: Store
    private let state = WheelState()
    private var slots = WheelSlots.load()
    private var panel: NSPanel?
    private var tracker: Timer?
    private var hotKeys: [HotKey] = []
    private var openKeys: [HotKey] = []  // only while the wheel is open
    private var origin: CGPoint = .zero  // wheel centre in screen coordinates (y up)
    private var shownAt = Date()
    private var sticky = false

    init(store: Store) {
        self.store = store
        // ⌃⌥Space switches; ⌃⌥A attaches the frontmost window to the chosen project.
        // Both share the hold / aim / release state machine.
        hotKeys.append(HotKey(keyCode: kVK_Space, modifiers: controlKey | optionKey,
                              onDown: { [weak self] in self?.keyDown() },
                              onUp: { [weak self] in self?.keyUp() }))
        hotKeys.append(HotKey(keyCode: HotKey.keyCode(for: "a", fallback: kVK_ANSI_A), modifiers: controlKey | optionKey,
                              onDown: { [weak self] in self?.attachKeyDown() },
                              onUp: { [weak self] in self?.keyUp() }))
    }

    private func keyDown() {
        if panel != nil { hide(); return }
        show(sticky: false)
    }

    private func attachKeyDown() {
        if panel != nil { hide(); return }
        // Capture first: whatever is frontmost now is the window the user means.
        guard WindowManager.shared.ensureTrusted() else { return }  // the system dialog explains
        guard !store.sorted.isEmpty, let w = WindowManager.shared.frontmostWindow() else { NSSound.beep(); return }
        show(sticky: false, attaching: w)
    }

    private func keyUp() {
        guard panel != nil, !sticky else { return }
        if state.selected == nil && Date().timeIntervalSince(shownAt) < 0.3 {
            sticky = true  // quick tap: stay open, choose with a click
        } else {
            commit()
        }
    }

    func show(sticky: Bool, attaching: CapturedWindow? = nil) {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let f = screen.frame
        let r = Self.outerRadius + 16
        origin = CGPoint(x: min(max(mouse.x, f.minX + r), f.maxX - r), y: min(max(mouse.y, f.minY + r), f.maxY - r))
        state.places = slots.place(store.sorted)
        slots.save()
        state.page = 0
        state.selected = nil
        state.attaching = attaching
        state.center = CGPoint(x: origin.x - f.minX, y: f.maxY - origin.y)
        self.sticky = sticky
        shownAt = Date()

        let p = WheelPanel(contentRect: f, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.contentView = NSHostingView(rootView: WheelView(state: state, onClick: { [weak self] in self?.commit() }))
        p.onScroll = { [weak self] step in self?.turnPage(step, wrap: false) }
        p.setFrame(f, display: true)
        p.orderFrontRegardless()
        panel = p

        // With and without the modifiers: they are down while the wheel is held
        // open, and up once a quick tap has left it open.
        for modifiers in [0, controlKey | optionKey] {
            openKeys.append(HotKey(keyCode: kVK_Escape, modifiers: modifiers,
                                   onDown: { [weak self] in self?.hide() }, onUp: {}))
            if state.pageCount > 1 {
                openKeys.append(HotKey(keyCode: kVK_Tab, modifiers: modifiers,
                                       onDown: { [weak self] in self?.turnPage(1, wrap: true) }, onUp: {}))
            }
        }
        tracker = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.track() }
    }

    private func turnPage(_ step: Int, wrap: Bool) {
        let n = state.pageCount
        let next = wrap ? (state.page + step + n) % n : min(max(state.page + step, 0), n - 1)
        guard panel != nil, next != state.page else { return }
        state.page = next
        track()
    }

    private func track() {
        let m = NSEvent.mouseLocation
        let place = Self.place(dx: m.x - origin.x, dy: m.y - origin.y)
        let sel = place.flatMap { state.session(at: $0) == nil ? nil : $0 }
        if sel != state.selected { state.selected = sel }
    }

    /// The place aimed at, from the offset to the wheel's centre (y up). Place 0
    /// is centred on 12 o'clock and the others follow clockwise.
    static func place(dx: CGFloat, dy: CGFloat) -> Int? {
        guard hypot(dx, dy) > 36 else { return nil }
        let turn = atan2(dx, dy) / (2 * .pi) + 1  // clockwise from 12 o'clock
        return Int((turn * CGFloat(WheelSlots.perPage)).rounded()) % WheelSlots.perPage
    }

    private func commit() {
        if let s = state.selectedSession {
            if let w = state.attaching {
                // Attaching again is a no-op, never a detach: a retry after a
                // doubt must not silently undo the attachment.
                let wm = WindowManager.shared
                wm.attach(w, to: s.projectKey)
            } else {
                Switcher.focus(s)
            }
        }
        hide()
    }

    private func hide() {
        openKeys.forEach { $0.unregister() }
        openKeys = []
        tracker?.invalidate()
        tracker = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

struct WheelView: View {
    @ObservedObject var state: WheelState
    @ObservedObject var windows = WindowManager.shared
    let onClick: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.3)
            ZStack {
                ForEach(0..<WheelSlots.perPage, id: \.self) { i in
                    if let s = state.session(at: i) {
                        SectorView(session: s, place: i, selected: state.selected == i, dimmed: state.selected != nil && state.selected != i)
                    } else {
                        SectorShape(place: i, inner: WheelController.innerRadius + 6, outer: WheelController.outerRadius)
                            .fill(.black.opacity(0.28))
                    }
                }
                WheelHub {
                    if let w = state.attaching {
                        AttachCard(window: w, current: windows.project(of: w), target: state.selectedSession)
                    } else if let s = state.selectedSession {
                        ReminderCard(session: s, attached: windows.count(for: s.projectKey))
                    } else {
                        SummaryCard(sessions: state.sessions)
                    }
                }
                if state.pageCount > 1 {
                    PageDots(state: state).offset(y: WheelController.innerRadius - 24)
                }
            }
            .frame(width: 2 * WheelController.outerRadius, height: 2 * WheelController.outerRadius)
            .position(state.center)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onClick)
        .environment(\.colorScheme, .dark)
    }
}

struct SectorShape: Shape {
    let start: Double, end: Double  // radians, clockwise from 12 o'clock
    let inner: CGFloat, outer: CGFloat

    /// The sector of a place on the wheel, centred on its compass direction.
    init(place: Int, inner: CGFloat, outer: CGFloat) {
        let width = 2 * Double.pi / Double(WheelSlots.perPage)
        start = (Double(place) - 0.5) * width
        end = start + width
        self.inner = inner
        self.outer = outer
    }

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        // Half the gap as a distance, so that it is as wide at the rim as at the hub.
        let gap = 2.5
        let gi = gap / inner, go = gap / outer
        func angle(_ a: Double) -> Angle { Angle(radians: a - .pi / 2) }
        var p = Path()
        p.addArc(center: c, radius: outer, startAngle: angle(start + go), endAngle: angle(end - go), clockwise: false)
        p.addArc(center: c, radius: inner, startAngle: angle(end - gi), endAngle: angle(start + gi), clockwise: true)
        p.closeSubpath()
        return p
    }
}

/// Colour is kept for what matters: the status. The project's own colour only
/// fills its disc, so that a green project never reads as a running one.
struct SectorView: View {
    let session: SessionInfo
    let place: Int
    let selected: Bool
    let dimmed: Bool

    var body: some View {
        let status = session.status
        let inner = WheelController.innerRadius + 6
        let outer = WheelController.outerRadius + (selected ? 12 : 0)
        let shape = SectorShape(place: place, inner: inner, outer: outer)
        let mid = Double(place) * 2 * .pi / Double(WheelSlots.perPage)
        let labelR = (inner + WheelController.outerRadius) / 2 - 1
        ZStack {
            shape.fill(.ultraThinMaterial)
            shape.fill(.black.opacity(0.5))
            if status.needsYou { shape.fill(status.color.opacity(0.2)) }
            if selected { shape.fill(.white.opacity(0.2)) }
            // Status rim: the thing to read at a glance.
            SectorShape(place: place, inner: outer - (status.needsYou ? 7 : 3), outer: outer)
                .fill(status.color.opacity(status.needsYou ? 1 : 0.6))
            VStack(spacing: 4) {
                Text(String(session.projectName.prefix(1)).uppercased())
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .frame(width: 38, height: 38)
                    .background(session.projectColor, in: Circle())
                    .foregroundStyle(.black.opacity(0.75))
                Text(session.projectName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.85)
                    .foregroundStyle(.white)
                HStack(spacing: 4) {
                    Image(systemName: status.symbol).font(.system(size: 9, weight: .bold))
                    Text(status.shortLabel).font(.system(size: 11, weight: status.needsYou ? .semibold : .regular))
                }
                .foregroundStyle(status.needsYou ? status.color : Color.white.opacity(0.65))
                .lineLimit(1)
            }
            .frame(width: 108)
            .offset(x: labelR * sin(mid), y: -labelR * cos(mid))
            .opacity(dimmed ? 0.7 : 1)
        }
        .animation(.easeOut(duration: 0.1), value: selected)
    }
}

extension SessionStatus {
    /// Says the status without relying on its colour.
    var symbol: String {
        switch self {
        case .needsPermission: return "hand.raised.fill"
        case .waiting: return "arrowshape.turn.up.left.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .running: return "play.fill"
        case .background: return "hourglass"
        case .free: return "macwindow"
        }
    }

    /// Fits in a sector.
    var shortLabel: String { self == .needsPermission ? "Permission" : label }
}

/// The disc in the middle of the wheel.
struct WheelHub<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let side = 2 * WheelController.innerRadius - 4
        content
            .foregroundStyle(.white)
            .padding(.horizontal, 26)
            .padding(.vertical, 34)
            .frame(width: side, height: side)
            .background(.black.opacity(0.55), in: Circle())
            .background(.ultraThinMaterial, in: Circle())
    }
}

/// Nothing aimed at yet: how many projects are waiting.
struct SummaryCard: View {
    let sessions: [SessionInfo]

    var body: some View {
        let waiting = sessions.filter { $0.status.needsYou }.count
        let running = sessions.filter { $0.status == .running || $0.status == .background }.count
        VStack(spacing: 4) {
            if sessions.isEmpty {
                Text("Aucun projet actif").foregroundStyle(.white.opacity(0.7))
            } else if waiting > 0 {
                Text("\(waiting)").font(.system(size: 48, weight: .bold, design: .rounded))
                Text(waiting == 1 ? "projet t'attend" : "projets t'attendent").font(.system(size: 14, weight: .medium))
            } else {
                Image(systemName: "checkmark").font(.system(size: 30, weight: .bold)).padding(.bottom, 4)
                Text("Rien ne t'attend").font(.system(size: 14, weight: .medium))
            }
            if running > 0 {
                Text("\(running) en cours").font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
            }
        }
    }
}

/// One dot per page, in the colour of the most urgent project waiting there.
struct PageDots: View {
    @ObservedObject var state: WheelState

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<state.pageCount, id: \.self) { page in
                let urgent = state.sessions(onPage: page).map(\.status).filter(\.needsYou).min { $0.rawValue < $1.rawValue }
                Capsule()
                    .fill((urgent?.color ?? .white).opacity(page == state.page || urgent != nil ? 1 : 0.4))
                    .frame(width: page == state.page ? 16 : 7, height: 7)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Page \(state.page + 1) sur \(state.pageCount)")
    }
}

/// Centre of the wheel: what this project was doing and what it wants from you.
struct ReminderCard: View {
    let session: SessionInfo
    let attached: Int

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                if !session.isFree { AgentBadge(agent: session.agent) }
                Text(session.projectName).font(.system(size: 17, weight: .bold)).lineLimit(1).minimumScaleFactor(0.75)
            }
            .padding(.horizontal, 10)
            HStack(spacing: 5) {
                Image(systemName: session.status.symbol).font(.system(size: 10, weight: .bold))
                Text(session.isFree ? session.status.label
                     : "\(session.status.label) · \(SessionRow.elapsed(since: session.statusSince, now: Date()))")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(session.status.color)
            if !session.reminder.isEmpty {
                Text(session.reminder)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
            }
            HStack(spacing: 10) {
                if !session.isLocal { Label(session.host, systemImage: "network").lineLimit(1) }
                if attached > 0 {
                    Label("\(attached)", systemImage: "macwindow.on.rectangle")
                        .accessibilityLabel(attached == 1 ? "1 fenêtre rattachée" : "\(attached) fenêtres rattachées")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(0.65))
        }
    }
}

/// Centre of the wheel in attach mode: which window is being attached, where it
/// is now, and what releasing over the selected sector will do.
struct AttachCard: View {
    let window: CapturedWindow
    let current: String?  // project key the window belongs to, if any
    let target: SessionInfo?

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "macwindow.badge.plus").font(.system(size: 22))
            Text(window.app).font(.system(size: 16, weight: .bold)).lineLimit(1)
            if !window.title.isEmpty {
                Text(window.title)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            Text(current.map { "Rattachée à " + Self.name(ofKey: $0) } ?? "Rattachée à aucun projet")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.65))
            Group {
                if let t = target {
                    Text(t.projectKey == current ? "Déjà rattachée à \(t.projectName)" : "→ \(t.projectName)")
                } else {
                    Text("Choisis un projet")
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
        }
    }

    /// "local:/Users/x/proj" -> "proj" (same rule as SessionInfo.projectName).
    static func name(ofKey key: String) -> String {
        let path = key.drop(while: { $0 != ":" }).dropFirst()
        return path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? "?"
    }
}
