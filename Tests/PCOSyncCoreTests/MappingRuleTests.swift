import XCTest
@testable import PCOSyncCore

func nov29Items() -> [PlanItem] {
    NOV29.enumerated().map { PlanItem(id: $1.id, title: $1.title, itemType: $1.itemType, sequence: $0 + 1, description: $1.description) }
}

final class MappingRuleTests: XCTestCase {
    func ids(_ m: Matcher, _ names: [String]) -> [String] {
        let pl = handBuilt(names)
        return pl.map { m.match(PPRef(uuid: $0.uuid, name: $0.name, index: $0.index), pl).item?.id ?? "-" }
    }

    func testAspectTagsIgnored() {
        XCTAssertEqual(stripNoise("Closing 16X9").trimmingCharacters(in: .whitespaces), "Closing")
        XCTAssertEqual(normalize(stripNoise("HOST WELCOME 4:3")), "host welcome")
        XCTAssertEqual(stripNoise("16x9"), "16x9")  // nothing else left: keep it
        XCTAssertEqual(normalize(stripNoise("Psalm 23")), "psalm 23")
    }

    func testBothClosingEntriesMatchHostClosing() {
        let got = ids(Matcher(nov29Items()), NOV29_PLAYLIST)
        // BUMPER VIDEO ~ SERMON BUMPER is too loose to guess; that one takes a rule.
        XCTAssertEqual(got, ["count", "tyaw1", "holy", "comm", "jbtn", "hostw", "-", "msg", "hostc", "hostc", "tyaw2", "dismiss"])
    }

    func testDuplicateEntryOutOfOrderStaysUnmatched() {
        // A second "Holy Forever" after the message can't be the 2nd song.
        let got = ids(Matcher(nov29Items()), ["Take You At Your Word", "Holy Forever", "Gospel of John - Week 8 (Message)", "Holy Forever"])
        XCTAssertEqual(got[3], "-")
    }

    func testSuggestedPattern() {
        XCTAssertEqual(suggestedPattern("Gospel of John - Week 8 (Message) 16X9"), "gospel of john week # message")
        XCTAssertEqual(suggestedPattern("Closing 16X9"), "closing")
        XCTAssertEqual(suggestedPattern("BUMPER VIDEO"), "bumper video")
    }

    func testWildcardRuleMatchesNextWeek() {
        let m = Matcher(nov29Items(), MatchSettings(aliases: ["gospel of john week # message": "MESSAGE", "bumper*": "SERMON BUMPER"]))
        XCTAssertEqual(m.match(ref("Gospel of John - Week 9 (Message) 16X9")).item?.id, "msg")
        XCTAssertEqual(m.match(ref("Gospel of John - Week 9 (Message) 16X9")).method, "rule")
        XCTAssertEqual(m.match(ref("BUMPER VIDEO")).item?.id, "bumper")
        XCTAssertNil(m.ruleTarget("Gospel of Mark - Week 1 (Message)"))
    }

    func testExactRuleBeatsWildcard() {
        let m = Matcher(nov29Items(), MatchSettings(aliases: ["closing*": "HOST CLOSING", "Closing Song": "Take You At Your Word"]))
        XCTAssertEqual(m.match(ref("Closing Song")).item?.title, "Take You At Your Word")
        XCTAssertEqual(m.match(ref("Closing 16X9")).item?.id, "hostc")
    }

    func testRuleTitleWithoutPersonKeepsWorking() {
        // Next week the host changes; the rule names "HOST CLOSING" only.
        var items = nov29Items()
        items[14] = PlanItem(id: "hostc", title: "HOST CLOSING - Jon", itemType: "item", sequence: 15, description: "")
        let m = Matcher(items, MatchSettings(aliases: ["the end": "HOST CLOSING"]))
        XCTAssertEqual(m.match(ref("The End")).item?.id, "hostc")
    }

    func testWildcardIgnore() {
        let m = Matcher(nov29Items(), MatchSettings(ignore: ["test pattern*"]))
        XCTAssertTrue(m.isIgnored("Test Pattern 2"))
        XCTAssertFalse(m.isIgnored("Holy Forever"))
    }
}
