import Foundation

/// Where each project sits on the wheel (~/.project-wheel/wheel.json). A place
/// is a compass direction, so a project can be reached without looking: it must
/// not depend on statuses, nor on how many other projects are open.
///
/// Rules: a running session on the first page never moves. A closed project's
/// place is remembered, and given away only when no other is free. A session on
/// a later page moves up as soon as an earlier page has room.
struct WheelSlots: Codable {
    static let perPage = 8

    struct Slot: Codable {
        var key: String      // SessionInfo.projectKey
        var session: String  // SessionInfo.id: two sessions can share a project
        var seen: Date
    }

    /// Always a whole number of pages.
    private(set) var slots: [Slot?] = Array(repeating: nil, count: perPage)

    /// Places the live sessions and returns them by position, nil where empty.
    mutating func place(_ live: [SessionInfo], now: Date = Date()) -> [SessionInfo?] {
        let ids = Set(live.map(\.id))
        pad()
        var at: [String: Int] = [:]
        for (i, slot) in slots.enumerated() {
            if let slot, ids.contains(slot.session), at[slot.session] == nil { at[slot.session] = i }
        }
        func isTaken(_ i: Int) -> Bool { slots[i].map { ids.contains($0.session) } ?? false }

        // A project that comes back finds its old place.
        for s in live where at[s.id] == nil {
            guard let i = slots.indices.first(where: { slots[$0]?.key == s.projectKey && !isTaken($0) }) else { continue }
            slots[i]?.session = s.id
            at[s.id] = i
        }

        // The rest, and whatever sits on a later page, take the first page with room.
        let later = live.filter { (at[$0.id] ?? 0) >= Self.perPage }.sorted { at[$0.id]! < at[$1.id]! }
        for s in later + live.filter({ at[$0.id] == nil }) {
            let from = at[s.id]
            let pages = from.map { $0 / Self.perPage } ?? slots.count / Self.perPage
            var spot: Int?
            for page in 0..<pages where spot == nil {
                let free = (page * Self.perPage..<(page + 1) * Self.perPage).filter { !isTaken($0) }
                spot = free.first { slots[$0] == nil } ?? free.min { slots[$0]!.seen < slots[$1]!.seen }
            }
            if spot == nil, from == nil {
                spot = slots.count
                slots += Array(repeating: nil, count: Self.perPage)
            }
            guard let spot else { continue }
            if let from { slots[from] = nil }
            slots[spot] = Slot(key: s.projectKey, session: s.id, seen: now)
            at[s.id] = spot
        }

        while slots.count > Self.perPage, !slots.indices.suffix(Self.perPage).contains(where: isTaken) {
            slots.removeLast(Self.perPage)
        }
        var placed = [SessionInfo?](repeating: nil, count: slots.count)
        for s in live {
            guard let i = at[s.id] else { continue }
            slots[i] = Slot(key: s.projectKey, session: s.id, seen: now)
            placed[i] = s
        }
        return placed
    }

    private mutating func pad() {
        let missing = max(Self.perPage - slots.count, (Self.perPage - slots.count % Self.perPage) % Self.perPage)
        slots += Array(repeating: nil, count: missing)
    }

    // MARK: File

    private static var url: URL { AppConfig.dir.appendingPathComponent("wheel.json") }

    static func load() -> WheelSlots {
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(WheelSlots.self, from: data) else { return WheelSlots() }
        return s
    }

    func save() {
        try? FileManager.default.createDirectory(at: AppConfig.dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: Self.url, options: .atomic) }
    }
}
