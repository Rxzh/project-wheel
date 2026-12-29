import XCTest
@testable import ProjectWheel

/// Where projects sit on the wheel.
final class WheelSlotsTests: XCTestCase {
    private func session(_ name: String, id: String? = nil, _ status: SessionStatus = .running) -> SessionInfo {
        var s = SessionInfo(id: id ?? name, host: "mac", isLocal: true)
        s.cwd = "/work/" + name
        s.status = status
        return s
    }

    private func sessions(_ range: ClosedRange<Int>) -> [SessionInfo] { range.map { session("p\($0)") } }

    private func ids(_ places: [SessionInfo?]) -> [String?] { places.map { $0?.id } }

    func testOrderAndStatusDoNotMoveAProject() {
        var w = WheelSlots()
        let before = ids(w.place([session("a"), session("b"), session("c")]))
        XCTAssertEqual(Array(before.prefix(4)), ["a", "b", "c", nil])
        XCTAssertEqual(ids(w.place([session("c", .needsPermission), session("a"), session("b")])), before)
    }

    func testClosingAProjectLeavesTheOthersInPlace() {
        var w = WheelSlots()
        _ = w.place([session("a"), session("b"), session("c")])
        XCTAssertEqual(Array(ids(w.place([session("b"), session("c")])).prefix(3)), [nil, "b", "c"])
    }

    func testAProjectComesBackToItsPlace() {
        var w = WheelSlots()
        _ = w.place([session("a"), session("b")])
        _ = w.place([session("a")])
        let places = w.place([session("new"), session("a"), session("b", id: "b2")])
        XCTAssertEqual(Array(ids(places).prefix(3)), ["a", "b2", "new"])
    }

    func testTwoSessionsOfOneProjectKeepTheirOwnPlaces() {
        var w = WheelSlots()
        _ = w.place([session("a", id: "1"), session("a", id: "2")])
        XCTAssertEqual(Array(ids(w.place([session("a", id: "2")])).prefix(2)), [nil, "2"])
    }

    func testProjectsPastEightGoToASecondPage() {
        var w = WheelSlots()
        let places = w.place(sessions(1...11))
        XCTAssertEqual(places.count, 16)
        XCTAssertEqual(places.compactMap { $0 }.count, 11)
        XCTAssertEqual(places[8]?.id, "p9")
    }

    func testAPlaceFreedOnTheFirstPageGoesToTheSecondPage() {
        var w = WheelSlots()
        _ = w.place(sessions(1...9))
        let places = w.place(sessions(1...9).filter { $0.id != "p3" })
        XCTAssertEqual(places.count, 8)
        XCTAssertEqual(ids(places), ["p1", "p2", "p9", "p4", "p5", "p6", "p7", "p8"])
    }

    func testTheProjectClosedLongestAgoGivesUpItsPlace() {
        var w = WheelSlots()
        let t = Date(timeIntervalSince1970: 1_000_000)
        _ = w.place(sessions(1...8), now: t)
        _ = w.place(sessions(1...8).filter { $0.id != "p5" }, now: t + 10)
        let places = w.place(sessions(1...8).filter { $0.id != "p5" && $0.id != "p2" } + [session("new")], now: t + 20)
        XCTAssertEqual(places[4]?.id, "new")
        XCTAssertNil(places[1])
    }

    func testPlacesSurviveARestart() throws {
        var w = WheelSlots()
        let before = ids(w.place([session("a"), session("b")]))
        var again = try JSONDecoder().decode(WheelSlots.self, from: JSONEncoder().encode(w))
        XCTAssertEqual(ids(again.place([session("b"), session("a")])), before)
    }

    func testTheSelectionTakesTheShortWayRound() {
        let state = WheelState()
        state.select(7)
        XCTAssertEqual(state.lensPlace, -1)
        state.select(0)
        XCTAssertEqual(state.lensPlace, 0)
        state.select(3)
        state.select(6)
        XCTAssertEqual(state.lensPlace, 6)
        state.select(1)
        XCTAssertEqual(state.lensPlace, 9)
    }

    func testAiming() {
        XCTAssertNil(WheelController.place(dx: 10, dy: 10))
        XCTAssertEqual(WheelController.place(dx: 0, dy: 100), 0)
        XCTAssertEqual(WheelController.place(dx: -20, dy: 100), 0)
        XCTAssertEqual(WheelController.place(dx: 100, dy: 100), 1)
        XCTAssertEqual(WheelController.place(dx: 100, dy: 0), 2)
        XCTAssertEqual(WheelController.place(dx: 0, dy: -100), 4)
        XCTAssertEqual(WheelController.place(dx: -100, dy: 0), 6)
    }
}
