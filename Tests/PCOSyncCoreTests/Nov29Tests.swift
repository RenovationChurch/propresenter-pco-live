import XCTest
@testable import PCOSyncCore

// Sunday, November 29, 2026 (plan 90700225): services at 9:00 and 10:50
// (14:00Z / 15:50Z). What happened, from the log:
//   7:57-8:42  run-through in dry-run, ending on DISMISSAL
//   8:55       auto-arm: the armed engine acted on the DISMISSAL still up in
//              ProPresenter, stepped LIVE through every 9:00 item to DISMISSAL
//              (each recorded 0:00/0:01) and called service 1 over before it
//              began, so every real 9:00 cue was skipped
//   10:45      re-armed for 10:50 and jumped LIVE to the MESSAGE still up from 9:00
//   11:55      "Closing 16X9" didn't match HOST CLOSING, so it was missed

let NOV29: [FakeItem] = [
    FakeItem("h1", "WALK IN", "header"),
    FakeItem("preroll", "PREROLL SLIDES", "item"),
    FakeItem("count", "5 MIN COUNTDOWN", "item"),
    FakeItem("h2", "WORSHIP", "header"),
    FakeItem("tyaw1", "Take You At Your Word", "song"),
    FakeItem("holy", "Holy Forever", "song"),
    FakeItem("comm", "COMMUNION - Lenny", "item"),
    FakeItem("jbtn", "Jesus Be The Name", "song"),
    FakeItem("h3", "WELCOME", "header"),
    FakeItem("hostw", "HOST WELCOME - Caleb", "item"),
    FakeItem("bumper", "SERMON BUMPER", "item"),
    FakeItem("h4", "MESSAGE", "header"),
    FakeItem("msg", "MESSAGE - Lenny", "item", "Gospel of John Week 8"),
    FakeItem("h5", "CLOSING", "header"),
    FakeItem("hostc", "HOST CLOSING - Lenny", "item"),
    FakeItem("tyaw2", "Take You At Your Word", "song"),
    FakeItem("dismiss", "DISMISSAL", "item"),
]

let NOV29_PLAYLIST = ["5 MIN COUNTDOWN 16x9", "Take You At Your Word", "Holy Forever", "Communion", "Jesus Be The Name",
                      "HOST WELCOME 16X9", "BUMPER VIDEO", "Gospel of John - Week 8 (Message) 16X9", "Closing", "Closing 16X9",
                      "Take You At Your Word", "DISMISSAL"]

func nov29Harness(armed: Bool, wall: String, settings: SyncSettings? = nil) -> Harness {
    let pco = FakePCO(items: NOV29)
    pco.planTimes = [("pt9", "service", "2026-11-29T14:00:00Z"), ("pt1050", "service", "2026-11-29T15:50:00Z")]
    let pp = FakeProPresenter(playlist: NOV29_PLAYLIST.map { FakePPEntry($0, isPCO: false) })
    let s = settings ?? SyncSettings(debounceSeconds: 1.0, planRefreshSeconds: 0, serviceLeadMinutes: 15,
                                     serviceWindowMinutes: 100, autoArmLeadMinutes: 5)
    let h = Harness(armed: armed, settings: s, pco: pco, pp: pp)
    h.clock.wall = iso(wall)
    return h
}

final class Nov29Tests: XCTestCase {
    let countdown = 0, message = 7, closing16x9 = 9, dismissal = 11

    func testArmingBeforeServiceIgnoresLeftoverRunThroughItem() {
        // Run-through left ProPresenter on DISMISSAL; auto-arm builds a new
        // armed engine at 8:55.
        let h = nov29Harness(armed: true, wall: "2026-11-29T13:55:00Z")
        h.ppFake.activeIndex = dismissal
        for _ in 0..<4 {
            let d = h.engine.tick()
            XCTAssertNotEqual(d.action, "moved", d.describe())
            h.clock.advance(1.5)
        }
        XCTAssertTrue(h.pcoFake.writes.isEmpty, "\(h.pcoFake.writes)")
        XCTAssertNil(h.engine.endedRank)

        // The real service: every cue moves LIVE in the 9:00 service.
        h.clock.wall = iso("2026-11-29T13:56:00Z")
        XCTAssertEqual(h.fireAt(countdown).action, "moved")
        XCTAssertEqual(h.liveId, "count")
        XCTAssertEqual(h.livePt, "pt9")
        h.clock.wall = iso("2026-11-29T14:01:00Z")
        XCTAssertEqual(h.fireAt(1).action, "moved")
        XCTAssertEqual(h.liveId, "tyaw1")
        XCTAssertEqual(h.livePt, "pt9")
    }

    func testDismissalBeforeServiceStartNeverEndsIt() {
        // Even if LIVE lands on DISMISSAL in the preroll, the service hasn't
        // started, so it can't be over.
        let h = nov29Harness(armed: true, wall: "2026-11-29T13:50:00Z")
        h.pcoFake.place("tyaw2", "pt9")
        h.pcoFake.controller = ME
        h.ppFake.activeIndex = 10
        _ = h.engine.tick(); h.clock.advance(1.5); _ = h.engine.tick()  // baseline
        XCTAssertEqual(h.fireAt(dismissal).action, "moved")
        XCTAssertNil(h.engine.endedRank)
        XCTAssertEqual(h.fireAt(countdown).action, "moved")
        XCTAssertEqual(h.livePt, "pt9")
    }

    func testRestartMidServiceStillCatchesUp() {
        let h = nov29Harness(armed: true, wall: "2026-11-29T14:20:00Z")
        h.ppFake.activeIndex = 2  // Holy Forever already up when the app starts
        _ = h.engine.tick()
        h.clock.advance(1.5)
        let d = h.engine.tick()
        XCTAssertEqual(d.action, "moved", d.describe())
        XCTAssertEqual(h.liveId, "holy")
    }

    func testSecondServiceArmIgnoresLeftoverMessage() {
        // 9:00 done (LIVE on its DISMISSAL), ProPresenter still on the message.
        let h = nov29Harness(armed: true, wall: "2026-11-29T15:45:00Z")
        h.engine.endedRank = 0
        h.pcoFake.place("dismiss", "pt9")
        h.pcoFake.controller = ME
        h.ppFake.activeIndex = message
        _ = h.engine.tick(); h.clock.advance(1.5)
        XCTAssertNotEqual(h.engine.tick().action, "moved")
        XCTAssertTrue(h.pcoFake.writes.isEmpty)
        let d = h.fireAt(countdown)
        XCTAssertEqual(d.action, "moved", d.describe())
        XCTAssertEqual(h.livePt, "pt1050")
        XCTAssertEqual(h.liveId, "count")
    }

    func testDisarmsBetweenServicesOnceDismissalIsReached() {
        // 9:00 ended at DISMISSAL: off until 10:50 arms at 10:45.
        let h = nov29Harness(armed: true, wall: "2026-11-29T15:10:00Z")
        XCTAssertTrue(h.engine.serviceWindow().open)  // 9:00 not ended yet
        h.engine.endedRank = 0
        var w = h.engine.serviceWindow()
        XCTAssertFalse(w.open)
        XCTAssertEqual(w.nextChange, iso("2026-11-29T15:45:00Z"))
        h.clock.wall = iso("2026-11-29T15:45:00Z")
        w = h.engine.serviceWindow()
        XCTAssertTrue(w.open)
        XCTAssertEqual(w.nextChange, iso("2026-11-29T17:30:00Z"))
    }

    func testClosing16x9MatchesHostClosing() {
        let h = nov29Harness(armed: true, wall: "2026-11-29T16:55:00Z")
        h.engine.endedRank = 0
        h.pcoFake.place("msg", "pt1050")
        h.pcoFake.controller = ME
        let d = h.fireAt(closing16x9)
        XCTAssertEqual(d.action, "moved", d.describe())
        XCTAssertEqual(h.liveId, "hostc")
    }

    func testWholeSundayBothServicesRecorded() {
        // Run-through in dry-run, then arm at 8:55 with DISMISSAL still up.
        let dry = nov29Harness(armed: false, wall: "2026-11-29T12:57:00Z")
        for i in [0, 1, 2, 3, 4, 5, 7, 8, 10, 11] { _ = dry.fireAt(i) }
        XCTAssertNil(dry.engine.endedRank)

        let h = nov29Harness(armed: true, wall: "2026-11-29T13:55:00Z")
        h.ppFake.activeIndex = dismissal
        _ = h.engine.tick(); h.clock.advance(1.5); _ = h.engine.tick()
        XCTAssertTrue(h.pcoFake.writes.isEmpty)

        let service = [(0, "count"), (1, "tyaw1"), (2, "holy"), (3, "comm"), (4, "jbtn"), (5, "hostw"),
                       (7, "msg"), (9, "hostc"), (10, "tyaw2"), (11, "dismiss")]
        h.clock.wall = iso("2026-11-29T13:56:00Z")
        for (i, id) in service {
            let d = h.fireAt(i)
            XCTAssertEqual(d.action, "moved", "9:00 \(d.describe())")
            if id == "dismiss" {
                // Stepped straight past DISMISSAL to the 10:50 service start.
                XCTAssertNil(h.liveId)
                XCTAssertEqual(h.livePt, "pt1050")
            } else {
                XCTAssertEqual(h.liveId, id)
                XCTAssertEqual(h.livePt, "pt9")
            }
            h.clock.wall = h.clock.wall.addingTimeInterval(300)
        }
        XCTAssertEqual(h.engine.endedRank, 0)

        // Between services: ProPresenter run-through doesn't touch LIVE.
        h.clock.wall = iso("2026-11-29T15:20:00Z")
        let writes = h.pcoFake.writes.count
        XCTAssertEqual(h.fireAt(7).action, "skip")
        XCTAssertEqual(h.pcoFake.writes.count, writes)

        h.clock.wall = iso("2026-11-29T15:46:00Z")
        for (i, id) in service {
            let d = h.fireAt(i)
            XCTAssertEqual(d.action, "moved", "10:50 \(d.describe())")
            XCTAssertEqual(h.liveId, id)
            XCTAssertEqual(h.livePt, "pt1050")
            h.clock.wall = h.clock.wall.addingTimeInterval(300)
        }
        XCTAssertTrue(h.engine.allServicesEnded)
    }
}

final class Nov29HandoffTests: XCTestCase {
    func testCountdownCuedJustBeforeArmIsCaughtUp() {
        // Dry-run engine sees the countdown at 8:54; auto-arm swaps in an
        // armed engine at 8:55 and hands over what ProPresenter shows.
        let dry = nov29Harness(armed: false, wall: "2026-11-29T13:30:00Z")
        _ = dry.engine.tick()
        dry.clock.wall = iso("2026-11-29T13:54:00Z")
        _ = dry.fireAt(0)
        let h = nov29Harness(armed: true, wall: "2026-11-29T13:55:00Z")
        h.engine.inheritedCue = dry.engine.cue
        h.ppFake.activeIndex = 0
        _ = h.engine.tick()
        h.clock.advance(1.5)
        let d = h.engine.tick()
        XCTAssertEqual(d.action, "moved", d.describe())
        XCTAssertEqual(h.liveId, "count")
    }

    func testRunThroughItemHandedOverIsStillIgnored() {
        let dry = nov29Harness(armed: false, wall: "2026-11-29T13:30:00Z")
        _ = dry.engine.tick()
        dry.clock.wall = iso("2026-11-29T13:42:00Z")  // 8:42, before the 8:45 preroll
        _ = dry.fireAt(11)
        let h = nov29Harness(armed: true, wall: "2026-11-29T13:55:00Z")
        h.engine.inheritedCue = dry.engine.cue
        h.ppFake.activeIndex = 11
        _ = h.engine.tick()
        h.clock.advance(1.5)
        XCTAssertEqual(h.engine.tick().action, "unchanged")
        XCTAssertTrue(h.pcoFake.writes.isEmpty)
    }
}
