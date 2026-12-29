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
    @Published private(set) var selected: Int?  // place on the current page
    /// Where the selection sits, in places from 12 o'clock. Runs past a full
    /// turn, so that going from the last place to the first takes the short way.
    @Published private(set) var lensPlace = 0
    private(set) var lensSlides = false
    @Published var shown = true
    @Published var center: CGPoint = .zero  // in view coordinates (y down)
    /// Set in attach mode: the window that choosing a sector attaches.
    @Published var attaching: CapturedWindow?

    var sessions: [SessionInfo] { places.compactMap { $0 } }
    var pageCount: Int { max(1, (places.count + WheelSlots.perPage - 1) / WheelSlots.perPage) }
    var selectedSession: SessionInfo? { selected.flatMap { session(at: $0) } }

    func select(_ place: Int?) {
        guard place != selected else { return }
        if let place {
            lensSlides = selected != nil  // otherwise it appears in place
            let n = WheelSlots.perPage
            var step = (place - lensPlace) % n
            if step > n / 2 { step -= n } else if step < -n / 2 { step += n }
            lensPlace += step
        }
        selected = place
    }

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

    // Glass turns into a plain blur in a window that is not key. Being
    // non-activating, the panel takes the keyboard without changing the active app.
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {}  // no beep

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
    static let radius: CGFloat = 236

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
        let r = Self.radius + 24
        origin = CGPoint(x: min(max(mouse.x, f.minX + r), f.maxX - r), y: min(max(mouse.y, f.minY + r), f.maxY - r))
        state.places = slots.place(store.sorted)
        slots.save()
        state.page = 0
        state.select(nil)
        state.shown = false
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
        p.ignoresMouseEvents = false  // else clicks go through the clear parts
        p.alphaValue = 0
        p.makeKeyAndOrderFront(nil)
        panel = p
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; p.animator().alphaValue = 1 }
        DispatchQueue.main.async { [state] in state.shown = true }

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
        withAnimation(.easeOut(duration: 0.15)) { state.page = next }
        track()
    }

    private func track() {
        let m = NSEvent.mouseLocation
        let place = Self.place(dx: m.x - origin.x, dy: m.y - origin.y)
        let sel = place.flatMap { state.session(at: $0) == nil ? nil : $0 }
        state.select(sel)
    }

    /// The place aimed at, from the offset to the wheel's centre (y up). Place 0
    /// is centred on 12 o'clock and the others follow clockwise.
    static func place(dx: CGFloat, dy: CGFloat) -> Int? {
        guard hypot(dx, dy) > 36 else { return nil }
        let turn = atan2(dx, dy) / (2 * .pi) + 1  // clockwise from 12 o'clock
        return Int((turn * CGFloat(WheelSlots.perPage)).rounded()) % WheelSlots.perPage
    }

    private func commit() {
        let chosen = state.selectedSession
        hide()  // first, so that the keyboard is free for the window brought forward
        if let s = chosen {
            if let w = state.attaching {
                // Attaching again is a no-op, never a detach: a retry after a
                // doubt must not silently undo the attachment.
                let wm = WindowManager.shared
                wm.attach(w, to: s.projectKey)
            } else {
                Switcher.focus(s)
            }
        }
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

/// One disc of glass: the projects around it, what they want in the middle.
/// Follows the system appearance; only badges and project icons are coloured.
struct WheelView: View {
    @ObservedObject var state: WheelState
    @ObservedObject var windows = WindowManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let onClick: () -> Void

    static let orbit: CGFloat = 172

    var body: some View {
        ZStack {
            Color.black.opacity(0.01)
            // Text goes in the glass, which keeps it legible over any background.
            // Colours go on top: in the glass they blend with what they cover.
            ZStack {
                places { s, _ in ProjectName(session: s) }
                centre.frame(width: 196)
            }
            .frame(width: 2 * WheelController.radius, height: 2 * WheelController.radius)
            .modifier(WheelGlass())
            .overlay {
                ZStack {
                    lens
                    places { s, i in ProjectIcon(session: s, selected: state.selected == i) }
                    if state.pageCount > 1 { PageDots(state: state).offset(y: 108) }
                }
            }
            .scaleEffect(state.shown || reduceMotion ? 1 : 0.9)
            .animation(.spring(duration: 0.28, bounce: 0.2), value: state.shown)
            .position(state.center)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onClick)
    }

    private func places<Item: View>(@ViewBuilder _ item: @escaping (SessionInfo, Int) -> Item) -> some View {
        ForEach(0..<WheelSlots.perPage, id: \.self) { i in
            if let s = state.session(at: i) {
                let a = Self.angle(ofTurn: Double(i)).radians
                item(s, i)
                    .offset(x: Self.orbit * sin(a), y: -Self.orbit * cos(a))
                    .id(s.id)
                    .transition(.opacity)
            }
        }
    }

    /// Slides around the wheel to the project aimed at.
    private var lens: some View {
        let a = Self.angle(ofTurn: Double(state.lensPlace))
        return RoundedRectangle(cornerRadius: 28, style: .continuous)
            .fill(Color.primary.opacity(0.1))
            .frame(width: 112, height: 96)
            .rotationEffect(-a)
            .offset(y: -Self.orbit)
            .rotationEffect(a)
            .animation(state.lensSlides && !reduceMotion ? .spring(duration: 0.25, bounce: 0.15) : nil, value: state.lensPlace)
            .opacity(state.selected == nil ? 0 : 1)
            .animation(.easeOut(duration: 0.12), value: state.selected == nil)
    }

    @ViewBuilder private var centre: some View {
        if let w = state.attaching {
            AttachCard(window: w, current: windows.project(of: w), target: state.selectedSession)
        } else if let s = state.selectedSession {
            ReminderCard(session: s, attached: windows.count(for: s.projectKey))
        } else {
            SummaryCard(sessions: state.sessions)
        }
    }

    private static func angle(ofTurn place: Double) -> Angle { .degrees(place * 360 / Double(WheelSlots.perPage)) }
}

var wheelGlassTrial = 0
struct TrialBlur: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        let d = 2 * WheelController.radius
        v.maskImage = NSImage(size: NSSize(width: d, height: d), flipped: false) { NSBezierPath(ovalIn: $0).fill(); return true }
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Liquid Glass from macOS 26, a standard material before.
struct WheelGlass: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            // At this size regular glass turns almost black in the dark: tinted
            // clear glass lets the desktop through and stays legible.
            let base = Color(nsColor: .textBackgroundColor)
            switch wheelGlassTrial {
            case 1: content.glassEffect(.clear.tint(base.opacity(0.45)), in: .circle)
            case 2: content.glassEffect(.clear.tint(base.opacity(0.75)), in: .circle)
            case 3: content.background(base.opacity(0.35), in: Circle()).glassEffect(.clear, in: .circle)
            case 4: content.background(base.opacity(0.5), in: Circle()).glassEffect(.clear, in: .circle)
            case 5: content.background(TrialBlur(material: .hudWindow))
            case 6: content.background(TrialBlur(material: .fullScreenUI))
            case 7: content.background(TrialBlur(material: .popover))
            default: content.glassEffect(colorScheme == .dark ? .clear.tint(Color(nsColor: .textBackgroundColor).opacity(0.6)) : .regular,
                                in: .circle)
            }
        } else {
            material(content)
        }
        #else
        material(content)
        #endif
    }

    private func material(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.25), radius: 28, y: 12)
    }
}

/// A project's name, under its icon.
struct ProjectName: View {
    let session: SessionInfo

    var body: some View {
        Text(session.projectName)
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(width: 104)
            .offset(y: 30)
            .accessibilityHidden(true)  // read with the icon
    }
}

/// A project drawn like an app, with a badge only when it needs you.
struct ProjectIcon: View {
    let session: SessionInfo
    let selected: Bool

    var body: some View {
        icon
            .overlay(alignment: .topTrailing) {
                if session.status.needsYou { badge.offset(x: 7, y: -7) }
            }
            .scaleEffect(selected ? 1.08 : 1)
            .animation(.spring(duration: 0.2), value: selected)
            .offset(y: -10)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(session.projectName), \(session.status.label)")
    }

    private var icon: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return Group {
            if session.isFree {
                Image(systemName: "macwindow").font(.system(size: 22, weight: .medium))
            } else {
                Text(String(session.projectName.prefix(1)).uppercased()).font(.system(size: 23, weight: .semibold))
            }
        }
        .foregroundStyle(.white)
        .frame(width: 52, height: 52)
        .background(session.iconGradient, in: shape)
        .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.45), .clear], startPoint: .top, endPoint: .center),
                                    lineWidth: 0.8))
        .shadow(color: .black.opacity(0.18), radius: 3, y: 2)
    }

    /// The symbol says the status without relying on its colour.
    private var badge: some View {
        Image(systemName: session.status.symbol)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(session.status.color, in: Circle())
            .shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
    }
}

extension SessionInfo {
    /// The project's hue, deep enough for a white letter: greens and yellows
    /// look brighter than the others at the same brightness.
    var iconGradient: LinearGradient {
        if isFree { return LinearGradient(colors: [Color(white: 0.62), Color(white: 0.44)], startPoint: .top, endPoint: .bottom) }
        let dim = (0.11...0.55).contains(projectHue) ? 0.84 : 1
        return LinearGradient(colors: [Color(hue: projectHue, saturation: 0.52, brightness: 0.98 * dim),
                                       Color(hue: projectHue, saturation: 0.74, brightness: 0.8 * dim)],
                              startPoint: .top, endPoint: .bottom)
    }
}

extension SessionStatus {
    var symbol: String {
        switch self {
        case .needsPermission: return "hand.raised.fill"
        case .waiting: return "arrowshape.turn.up.left.fill"
        case .failed: return "exclamationmark"
        case .running: return "play.fill"
        case .background: return "hourglass"
        case .free: return "macwindow"
        }
    }
}

/// Nothing aimed at yet: how many projects are waiting.
struct SummaryCard: View {
    let sessions: [SessionInfo]

    var body: some View {
        let waiting = sessions.filter { $0.status.needsYou }.count
        let running = sessions.filter { $0.status == .running || $0.status == .background }.count
        VStack(spacing: 5) {
            Group {
                if sessions.isEmpty {
                    Text("Aucun projet actif")
                } else if waiting == 0 {
                    Text("Rien ne t'attend")
                } else {
                    Text(waiting == 1 ? "1 projet t'attend" : "\(waiting) projets t'attendent")
                }
            }
            .font(.system(size: 17, weight: .semibold))
            if running > 0 {
                Text("\(running) en cours").font(.system(size: 13)).foregroundStyle(.secondary)
            }
        }
    }
}

/// One dot per page. Another page's dot takes the colour of the most urgent
/// project waiting there.
struct PageDots: View {
    @ObservedObject var state: WheelState

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<state.pageCount, id: \.self) { page in
                let urgent = state.sessions(onPage: page).map(\.status).filter(\.needsYou).min { $0.rawValue < $1.rawValue }
                Circle()
                    .fill(page == state.page ? Color.primary : urgent?.color ?? Color.primary.opacity(0.25))
                    .frame(width: 7, height: 7)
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
        VStack(spacing: 5) {
            Text(session.projectName)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 6) {
                Circle().fill(session.status.color).frame(width: 8, height: 8)
                Text(session.isFree ? session.status.label
                     : "\(session.status.label), \(SessionRow.elapsed(since: session.statusSince, now: Date()))")
                    .font(.system(size: 13))
            }
            if !session.reminder.isEmpty {
                Text(session.reminder)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .padding(.top, 4)
            }
            if !session.isLocal || attached > 0 {
                HStack(spacing: 10) {
                    if !session.isLocal { Label(session.host, systemImage: "network").lineLimit(1) }
                    if attached > 0 {
                        Label("\(attached)", systemImage: "macwindow.on.rectangle")
                            .accessibilityLabel(attached == 1 ? "1 fenêtre rattachée" : "\(attached) fenêtres rattachées")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.top, 3)
            }
        }
    }
}

/// Centre of the wheel in attach mode: which window is being attached, where it
/// is now, and what releasing over the selected project will do.
struct AttachCard: View {
    let window: CapturedWindow
    let current: String?  // project key the window belongs to, if any
    let target: SessionInfo?

    var body: some View {
        VStack(spacing: 5) {
            Group {
                if let t = target {
                    Text(t.projectKey == current ? "Déjà rattachée à \(t.projectName)" : "Rattacher à \(t.projectName)")
                } else {
                    Text("Choisis un projet")
                }
            }
            .font(.system(size: 17, weight: .semibold))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            Label(window.app, systemImage: "macwindow").font(.system(size: 13)).lineLimit(1)
            if !window.title.isEmpty {
                Text(window.title)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            Text(current.map { "Rattachée à " + Self.name(ofKey: $0) } ?? "Rattachée à aucun projet")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.top, 3)
        }
    }

    /// "local:/Users/x/proj" -> "proj" (same rule as SessionInfo.projectName).
    static func name(ofKey key: String) -> String {
        let path = key.drop(while: { $0 != ":" }).dropFirst()
        return path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? "?"
    }
}
