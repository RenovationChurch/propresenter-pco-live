import XCTest
@testable import PCOSyncCore

// Topsail Family Christmas 2026 (Other Events, plan 93140061): one plan with
// five services over two days. Dec 23 5:00 and 7:00 pm, Dec 24 1:00, 3:00 and
// 5:00 pm Eastern (22:00Z, 00:00Z, 18:00Z, 20:00Z, 22:00Z). Rehearsal and
// "other" times are not services.

let XMAS: [FakeItem] = [
    FakeItem("h1", "WALK-IN", "header"),
    FakeItem("doors", "Doors Open", "item"),
    FakeItem("count", "RENO COUNTDOWN - VIDEO", "item"),
    FakeItem("carol", "Carol Of The Bells", "song"),
    FakeItem("h2", "OPENING", "header"),
    FakeItem("welcome", "WELCOME - Chris", "item"),
    FakeItem("angels", "Angels Medley (Hope Has Come)", "song"),
    FakeItem("h3", "MESSAGE", "header"),
    FakeItem("msg", "MESSAGE - Jon", "item"),
    FakeItem("ocome", "O Come All Ye Faithful", "song"),
    FakeItem("dismiss", "DISMISSAL - Chris", "item"),
]

let XMAS_PLAYLIST = ["RENO COUNTDOWN - VIDEO", "Carol Of The Bells", "WELCOME", "Angels Medley (Hope Has Come)",
                     "MESSAGE", "O Come All Ye Faithful", "DISMISSAL"]

final class ChristmasTests: XCTestCase {
    func harness(armed: Bool = true, wall: String) -> Harness {
        let pco = FakePCO(items: XMAS)
        pco.planTimes = [
            ("rh1", "rehearsal", "2026-12-23T18:30:00Z"),
            ("pt23a", "service", "2026-12-23T22:00:00Z"),
            ("pt23b", "service", "2026-12-24T00:00:00Z"),
            ("call", "other", "2026-12-24T16:30:00Z"),
            ("pt24a", "service", "2026-12-24T18:00:00Z"),
            ("pt24b", "service", "2026-12-24T20:00:00Z"),
            ("pt24c", "service", "2026-12-24T22:00:00Z"),
        ]
        pco.finishPastLast = true
        let pp = FakeProPresenter(playlist: XMAS_PLAYLIST.map { FakePPEntry($0, isPCO: false) })
        let h = Harness(armed: armed, settings: SyncSettings(debounceSeconds: 1.0, planRefreshSeconds: 0), pco: pco, pp: pp)
        h.clock.wall = iso(wall)
        return h
    }

    /// Run one service from the countdown to DISMISSAL, starting at `start`.
    func runService(_ h: Harness, _ pt: String, _ start: String, _ label: String) {
        h.clock.wall = iso(start)
        let ids = ["count", "carol", "welcome", "angels", "msg", "ocome"]
        for (i, id) in ids.enumerated() {
            let d = h.fireAt(i)
            XCTAssertEqual(d.action, "moved", "\(label) \(d.describe())")
            XCTAssertEqual(h.liveId, id, label)
            XCTAssertEqual(h.livePt, pt, label)
            h.clock.wall = h.clock.wall.addingTimeInterval(600)
        }
        let end = h.fireAt(6)
        XCTAssertEqual(end.action, "moved", "\(label) \(end.describe())")
        XCTAssertNotEqual(h.liveId, "dismiss", "\(label): LIVE should step past DISMISSAL")
    }

    func testAllFiveServices() {
        XCTAssertEqual(harness(wall: "2026-12-23T21:00:00Z").engine.planTimes.map(\.id),
                       ["pt23a", "pt23b", "pt24a", "pt24b", "pt24c"])

        // Dec 23: auto-arm at 4:55 pm, one window through both services.
        let h = harness(wall: "2026-12-23T21:56:00Z")
        XCTAssertTrue(h.engine.serviceWindow().open)
        _ = h.engine.tick()  // ProPresenter idle when it arms
        runService(h, "pt23a", "2026-12-23T21:56:00Z", "5pm")
        XCTAssertEqual(h.engine.endedRank, 0)
        XCTAssertEqual(h.livePt, "pt23b")  // waiting at the 7 pm start
        XCTAssertNil(h.liveId)
        // Auto-arm disarms now and arms again at 6:55 pm.
        var w = h.engine.serviceWindow()
        XCTAssertFalse(w.open)
        XCTAssertEqual(w.nextChange, iso("2026-12-23T23:55:00Z"))

        h.clock.wall = iso("2026-12-23T23:20:00Z")  // 6:20 pm: run-through doesn't touch LIVE
        let writes = h.pcoFake.writes.count
        XCTAssertEqual(h.fireAt(4).action, "skip")
        XCTAssertEqual(h.pcoFake.writes.count, writes)

        runService(h, "pt23b", "2026-12-23T23:56:00Z", "7pm")
        XCTAssertEqual(h.engine.endedRank, 1)
        XCTAssertFalse(h.engine.allServicesEnded)
        XCTAssertEqual(h.livePt, "pt24a")  // overnight at the Dec 24 1 pm start, not on DISMISSAL

        // Off right after the 7 pm service; Dec 24 arms at 12:55 pm.
        w = h.engine.serviceWindow()
        XCTAssertFalse(w.open)
        XCTAssertEqual(w.nextChange, iso("2026-12-24T17:55:00Z"))

        // Dec 24: a new armed engine (auto-arm), carrying endedRank, with DISMISSAL still up.
        let h2 = harness(wall: "2026-12-24T17:55:00Z")
        h2.pcoFake.cursor = h.pcoFake.cursor
        h2.pcoFake.controller = ME
        h2.engine.endedRank = 1
        h2.ppFake.activeIndex = 6
        _ = h2.engine.tick(); h2.clock.advance(1.5); _ = h2.engine.tick()
        XCTAssertTrue(h2.pcoFake.writes.isEmpty)
        runService(h2, "pt24a", "2026-12-24T17:56:00Z", "1pm")
        XCTAssertEqual(h2.engine.serviceWindow().nextChange, iso("2026-12-24T19:55:00Z"))
        runService(h2, "pt24b", "2026-12-24T19:56:00Z", "3pm")
        XCTAssertEqual(h2.engine.serviceWindow().nextChange, iso("2026-12-24T21:55:00Z"))
        runService(h2, "pt24c", "2026-12-24T21:56:00Z", "5pm")
        XCTAssertNil(h2.pcoFake.cursor)
        XCTAssertTrue(h2.engine.allServicesEnded)
        XCTAssertFalse(h2.engine.serviceWindow().open)  // auto-arm disarms right away
    }
}
