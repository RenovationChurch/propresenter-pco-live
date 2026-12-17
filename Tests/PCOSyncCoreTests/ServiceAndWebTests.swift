import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PCOSyncCore

/// Routes requests to the fake PCO or fake ProPresenter by host.
final class FakeWorld {
    let pco = FakePCO()
    let pp = FakeProPresenter()
    let lock = NSLock()
    func transport() -> HTTPTransport {
        ClosureTransport { [self] req in
            lock.lock(); defer { lock.unlock() }
            if req.url.host == "api.planningcenteronline.com" { return try pco.handle(req) }
            return try pp.handle(req)
        }
    }
}

final class ServiceAndWebTests: XCTestCase {
    var dir: URL!
    var world: FakeWorld!
    var store: ConfigStore!
    var log: Logger!
    var service: SyncService!
    var api: WebAPI!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pcosync-test-\(UUID().uuidString)")
        world = FakeWorld()
        store = try ConfigStore(directory: dir)
        log = Logger(level: .debug, echoToStderr: false)
        let w = world!
        service = SyncService(store: store, log: log, transportFactory: { w.transport() },
                              now: { iso("2026-10-18T13:30:00Z") }, pcoSleep: { _ in })
        api = WebAPI(service: service, transportFactory: { w.transport() })
    }

    override func tearDown() {
        service.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    func req(_ method: String, _ path: String, _ body: Any? = nil, host: String = "127.0.0.1:8642", csrf: Bool = true) -> WebRequest {
        var headers = ["Host": host]
        if csrf { headers["X-PCOSync"] = "1" }
        let data = body.map { try! JSONSerialization.data(withJSONObject: $0) } ?? Data()
        let comps = URLComponents(string: path)!
        var q: [String: String] = [:]
        for i in comps.queryItems ?? [] { q[i.name] = i.value }
        return WebRequest(method: method, path: comps.path, query: q, headers: headers, body: data)
    }

    func call(_ r: WebRequest) -> (Int, JSONObject) {
        let resp = api.handle(r)
        return (resp.status, resp.jsonObject() ?? [:])
    }

    func configure(plan: String? = nil) throws {
        try store.saveCredentials(Credentials(appId: FAKE_APP_ID, secret: FAKE_SECRET))
        var cfg = store.config
        cfg.pco.serviceTypeId = ST
        if let p = plan { cfg.pco.plan = p }
        cfg.sync.debounceSeconds = 0
        cfg.sync.serviceEndItem = ""  // the fake plan has no DISMISSAL; don't end at its last item
        cfg.propresenter.pollInterval = 0.1
        try store.save(cfg)
    }

    func waitFor(_ what: String, timeout: Double = 5, _ cond: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTFail("timed out waiting for \(what)")
    }

    // MARK: access control

    func testDashboardServed() {
        let resp = api.handle(req("GET", "/"))
        XCTAssertEqual(resp.status, 200)
        XCTAssertTrue(String(decoding: resp.body, as: UTF8.self).contains("<title>PCOSync</title>"))
    }

    func testRejectsForeignHostHeader() {
        XCTAssertEqual(call(req("GET", "/api/status", host: "evil.example:8642")).0, 403)
        XCTAssertEqual(call(req("GET", "/api/status", host: "localhost:8642")).0, 200)
    }

    func testWritesNeedCSRFHeader() {
        XCTAssertEqual(call(req("POST", "/api/start", ["armed": true], csrf: false)).0, 403)
        XCTAssertFalse(service.isRunning)
    }

    func testRemoteAccessNeedsPassword() throws {
        var cfg = store.config
        cfg.web.allowRemote = true
        cfg.web.password = "hunter22"
        try store.save(cfg)
        XCTAssertEqual(call(req("GET", "/api/status", host: "10.0.0.5:8642")).0, 401)
        var r = req("GET", "/api/status", host: "10.0.0.5:8642")
        r.headers["authorization"] = "Basic " + Data("x:hunter22".utf8).base64EncodedString()
        XCTAssertEqual(call(r).0, 200)
        r.headers["authorization"] = "Basic " + Data("x:wrong".utf8).base64EncodedString()
        XCTAssertEqual(call(r).0, 401)
    }

    func testRemoteAccessWithoutPasswordIsRejected() {
        var cfg = store.config
        cfg.web.allowRemote = true
        XCTAssertThrowsError(try store.save(cfg))
    }

    // MARK: settings

    func testConfigRoundTripNeverReturnsSecret() throws {
        let (status, body) = call(req("POST", "/api/credentials", ["appId": FAKE_APP_ID, "secret": FAKE_SECRET]))
        XCTAssertEqual(status, 200, "\(body)")
        let resp = api.handle(req("GET", "/api/config"))
        let text = String(decoding: resp.body, as: UTF8.self)
        XCTAssertFalse(text.contains(FAKE_SECRET))
        XCTAssertFalse(text.contains(FAKE_APP_ID))
        XCTAssertTrue(text.contains("\"saved\":true"))

        // Saved with mode 600.
        let perms = try FileManager.default.attributesOfItem(atPath: store.credentialsURL.path)[.posixPermissions] as! NSNumber
        XCTAssertEqual(perms.intValue & 0o077, 0)
    }

    func testBadCredentialsAreNotSaved() {
        world.pco.failQueue = [.status(401)]
        let (status, body) = call(req("POST", "/api/credentials", ["appId": "a", "secret": "b"]))
        XCTAssertEqual(status, 502)
        XCTAssertTrue((body["error"] as? String ?? "").contains("401"))
        XCTAssertNil(store.credentials)
    }

    func testSaveConfigAndReload() throws {
        var (_, cfg) = call(req("GET", "/api/config"))
        var c = cfg["config"] as! JSONObject
        var pp = c["propresenter"] as! JSONObject
        pp["port"] = 1025
        c["propresenter"] = pp
        var match = c["match"] as! JSONObject
        match["aliases"] = ["Way Maker (Live)": "Way Maker"]
        c["match"] = match
        let (status, body) = call(req("PUT", "/api/config", c))
        XCTAssertEqual(status, 200, "\(body)")
        let reread = try ConfigStore(directory: dir)
        XCTAssertEqual(reread.config.propresenter.port, 1025)
        XCTAssertEqual(reread.config.match.aliases, ["Way Maker (Live)": "Way Maker"])
        (_, cfg) = call(req("GET", "/api/config"))
        XCTAssertEqual(((cfg["config"] as! JSONObject)["propresenter"] as! JSONObject)["port"] as? Int, 1025)
    }

    func testInvalidConfigRejected() {
        let (status, body) = call(req("PUT", "/api/config", ["propresenter": ["port": 0]]))
        XCTAssertEqual(status, 400)
        XCTAssertTrue((body["error"] as? String ?? "").contains("port"))
    }

    func testStartModeFromOlderSettings() throws {
        XCTAssertEqual(try AppConfig.decode(Data(#"{"app": {"startMode": "armed"}}"#.utf8)).app.launchMode, .armed)
        XCTAssertEqual(try AppConfig.decode(Data(#"{}"#.utf8)).app.launchMode, .auto)
        XCTAssertEqual(try AppConfig.decode(Data(#"{"app": {"startArmed": true, "startMode": "auto"}}"#.utf8)).app.launchMode, .auto)
        var bad = AppConfig()
        bad.app.startMode = "sometimes"
        XCTAssertFalse(bad.validate().isEmpty)
    }

    func testPartialConfigFillsDefaults() throws {
        let cfg = try AppConfig.decode(Data(#"{"pco": {"serviceTypeId": "42"}}"#.utf8))
        XCTAssertEqual(cfg.pco.serviceTypeId, "42")
        XCTAssertEqual(cfg.pco.plan, "auto")
        XCTAssertEqual(cfg.sync.serviceLeadMinutes, 20)
        XCTAssertEqual(cfg.sync.autoArmLeadMinutes, 5)
        XCTAssertEqual(cfg.sync.serviceEndItem, "DISMISSAL")
        XCTAssertTrue(cfg.sync.onlyDuringServices)
        XCTAssertEqual(cfg.match.ignore.count, 3)
    }

    // MARK: running

    func testNeedsSetupWithoutCredentials() {
        service.start(armed: false)
        waitFor("needs_setup") { service.state == .needsSetup }
        XCTAssertTrue((service.snapshot()["detail"] as? String ?? "").contains("Application ID"))
        XCTAssertEqual(service.command("pause"), "Enter your Planning Center Application ID and Secret in Settings.")
    }

    func testDryRunViaAPIThenArmedMoves() throws {
        try configure()
        XCTAssertEqual(call(req("POST", "/api/start", ["armed": false])).0, 200)
        waitFor("running") { service.state == .running }
        world.lock.lock(); world.pp.fire("Countdown"); world.lock.unlock()
        waitFor("dry_run decision") { (service.snapshot()["lastDecision"] as? JSONObject)?["action"] as? String == "dry_run" }
        XCTAssertTrue(world.pco.writes.isEmpty)

        XCTAssertEqual(call(req("POST", "/api/start", ["armed": true])).0, 200)
        waitFor("LIVE on Countdown") {
            world.lock.lock(); defer { world.lock.unlock() }
            return world.pco.current()?.1?.title == "Countdown"
        }
        let s = call(req("GET", "/api/status")).1
        XCTAssertEqual(s["armed"] as? Bool, true)
        XCTAssertEqual((s["propresenter"] as? JSONObject)?["item"] as? String, "Countdown")

        let (_, r) = call(req("POST", "/api/command", ["command": "pause"]))
        XCTAssertEqual(r["message"] as? String, "Paused: LIVE will not be moved until 'resume'.")

        // Stopping gives control back.
        XCTAssertEqual(call(req("POST", "/api/stop")).0, 200)
        XCTAssertEqual(service.state, .stopped)
        world.lock.lock(); defer { world.lock.unlock() }
        XCTAssertNil(world.pco.controller)
    }

    func testWaitsAndRecoversWhenPCODown() throws {
        try configure()
        world.pco.failQueue = Array(repeating: .status(500), count: 5)
        service.start(armed: false)
        waitFor("waiting") { service.state == .waiting }
        waitFor("running after recovery", timeout: 10) { service.state == .running }
    }

    func testMappingEndpoint() throws {
        try configure()
        world.pp.fire("Way Maker")
        let (status, m) = call(req("GET", "/api/mapping"))
        XCTAssertEqual(status, 200, "\(m)")
        let rows = m["rows"] as! [JSONObject]
        XCTAssertEqual(rows.count, 10)
        XCTAssertEqual(rows[5]["target"] as? String, "Goodness of God")
        XCTAssertEqual(rows[2]["method"] as? String, "ignored")
    }

    func testMappingRuleSavedAndAppliedWithoutRestart() throws {
        try configure()
        // "Way Maker" is matched; map "Doxology" to Way Maker by rule instead.
        let (st, r) = call(req("POST", "/api/mapping/rule", ["pattern": "doxolog*", "target": "Way Maker"]))
        XCTAssertEqual(st, 200, "\(r)")
        XCTAssertEqual(store.config.match.aliases["doxolog*"], "Way Maker")
        world.pp.fire("Doxology")
        let (_, m) = call(req("GET", "/api/mapping"))
        let rows = m["rows"] as! [JSONObject]
        XCTAssertEqual(rows[9]["target"] as? String, "Way Maker")
        XCTAssertEqual(rows[9]["method"] as? String, "rule")
        XCTAssertEqual(rows[9]["pattern"] as? String, "doxology")
        XCTAssertEqual((m["rules"] as? [JSONObject])?.first?["pattern"] as? String, "doxolog*")
        XCTAssertEqual((m["items"] as? [JSONObject])?.count, 7)

        // Ignoring a name drops a rule for it, and vice versa.
        XCTAssertEqual(call(req("POST", "/api/mapping/rule", ["pattern": "Doxolog*", "ignore": true])).0, 200)
        XCTAssertNil(store.config.match.aliases["doxolog*"])
        XCTAssertTrue(store.config.match.ignore.contains("Doxolog*"))
        XCTAssertEqual(call(req("POST", "/api/mapping/rule", ["pattern": "doxolog*", "ignore": true, "remove": true])).0, 200)
        XCTAssertFalse(store.config.match.ignore.contains("Doxolog*"))
        XCTAssertEqual(call(req("POST", "/api/mapping/rule", ["pattern": "x", "target": ""])).0, 400)
        XCTAssertEqual(call(req("POST", "/api/mapping/rule", ["positionalFallback": false])).0, 200)
        XCTAssertFalse(store.config.match.positionalFallback)
    }

    func testRuleAppliesToRunningEngine() throws {
        try configure()
        service.start(mode: .armed)
        waitFor("running") { service.state == .running }
        world.lock.lock(); world.pp.fire("Doxology"); world.lock.unlock()
        waitFor("LIVE on Doxology") {
            world.lock.lock(); defer { world.lock.unlock() }
            return world.pco.current()?.1?.title == "Doxology"
        }
        XCTAssertEqual(call(req("POST", "/api/mapping/rule", ["pattern": "Doxology", "target": "Sermon"])).0, 200)
        waitFor("LIVE moved by the new rule") {
            world.lock.lock(); defer { world.lock.unlock() }
            return world.pco.current()?.1?.title == "Sermon"
        }
        XCTAssertEqual(service.mode, .armed)  // no restart
    }

    func testPlanOnlyPickAppliesWithoutARule() throws {
        try configure()
        service.start(mode: .armed)
        waitFor("running") { service.state == .running }
        world.lock.lock(); world.pp.fire("Doxology"); world.lock.unlock()
        waitFor("LIVE on Doxology") {
            world.lock.lock(); defer { world.lock.unlock() }
            return world.pco.current()?.1?.title == "Doxology"
        }
        let (st, r) = call(req("POST", "/api/mapping/rule", ["once": true, "planId": PLAN, "name": "Doxology", "itemId": "i3", "title": "Sermon"]))
        XCTAssertEqual(st, 200, "\(r)")
        waitFor("LIVE moved by the plan-only pick") {
            world.lock.lock(); defer { world.lock.unlock() }
            return world.pco.current()?.1?.title == "Sermon"
        }
        XCTAssertTrue(store.config.match.aliases.isEmpty)  // no rule saved
        XCTAssertEqual(store.config.match.planMatches, [PlanMatch(planId: PLAN, name: "Doxology", itemId: "i3")])
        // Removing it.
        XCTAssertEqual(call(req("POST", "/api/mapping/rule", ["once": true, "remove": true, "planId": PLAN, "name": "Doxology"])).0, 200)
        XCTAssertTrue(store.config.match.planMatches.isEmpty)
    }

    func testPlanOnlyPicksKeepTheLastFewPlans() throws {
        try configure()
        for n in 1...7 {
            _ = call(req("POST", "/api/mapping/rule", ["once": true, "planId": "p\(n)", "name": "Closing", "itemId": "x"]))
        }
        XCTAssertEqual(Set(store.config.match.planMatches.map(\.planId)), ["p3", "p4", "p5", "p6", "p7"])
        // Saving a rule for the name replaces the one-off picks.
        _ = call(req("POST", "/api/mapping/rule", ["pattern": "Closing", "target": "HOST CLOSING"]))
        XCTAssertTrue(store.config.match.planMatches.isEmpty)
    }

    func testSettingsSaveKeepsMappingRules() throws {
        try configure()
        _ = call(req("POST", "/api/mapping/rule", ["pattern": "closing*", "target": "HOST CLOSING"]))
        let (st, r) = call(req("PUT", "/api/config", ["propresenter": ["host": "127.0.0.1", "port": 50001, "timeout": 2, "pollInterval": 0.5]]))
        XCTAssertEqual(st, 200, "\(r)")
        XCTAssertEqual(store.config.match.aliases["closing*"], "HOST CLOSING")
    }

    func testStartingAModeRemembersIt() throws {
        try configure()
        XCTAssertEqual(call(req("POST", "/api/start", ["mode": "dry"])).0, 200)
        XCTAssertEqual(store.config.app.launchMode, .dryRun)
        XCTAssertEqual(call(req("POST", "/api/start", ["mode": "auto"])).0, 200)
        let reloaded = try ConfigStore(directory: dir)
        XCTAssertEqual(reloaded.config.app.launchMode, .auto)
        XCTAssertTrue(reloaded.config.app.autoStart)
    }

    func testOlderSettingsMoveToAutoArmOnce() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("pcosync-mig-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: d) }
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let old = #"{"app": {"autoStart": true, "startMode": "dry", "logLevel": "INFO"}, "sync": {"maxJump": 25}, "match": {"aliases": {"Closing": "HOST CLOSING"}}}"#
        try Data(old.utf8).write(to: d.appendingPathComponent("config.json"))
        let s1 = try ConfigStore(directory: d)
        XCTAssertEqual(s1.config.app.launchMode, .auto)
        XCTAssertEqual(s1.config.app.settingsVersion, AppSettings.currentVersion)
        XCTAssertEqual(s1.config.match.aliases["Closing"], "HOST CLOSING")
        // Once migrated, a later choice of dry-run sticks.
        var c = s1.config
        c.app.startMode = "dry"
        try s1.save(c)
        XCTAssertEqual(try ConfigStore(directory: d).config.app.launchMode, .dryRun)
    }

    func testTestConnectionEndpoint() throws {
        try configure()
        let (_, r) = call(req("GET", "/api/test-connection"))
        XCTAssertEqual((r["propresenter"] as? JSONObject)?["ok"] as? Bool, true)
        XCTAssertEqual((r["pco"] as? JSONObject)?["ok"] as? Bool, true)
    }

    // MARK: real socket

    func testWebServerOverSocket() throws {
        let port = 18642 + Int.random(in: 0..<1000)
        let server = WebServer(port: port, bindAll: false, handler: api.handle)
        try server.start()
        defer { server.stop() }
        let t = URLSessionTransport()
        let r = try t.send(HTTPRequest(method: "GET", url: URL(string: "http://127.0.0.1:\(port)/api/status")!), timeout: 5)
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.jsonObject()?["state"] as? String, "stopped")

        let post = HTTPRequest(method: "POST", url: URL(string: "http://127.0.0.1:\(port)/api/command")!,
                               headers: ["X-PCOSync": "1", "Content-Type": "application/json"], body: Data(#"{"command":"status"}"#.utf8))
        let p = try t.send(post, timeout: 5)
        XCTAssertEqual(p.jsonObject()?["message"] as? String, "Not running. Start syncing first.")

        // Second server on the same port fails with a clear message.
        XCTAssertThrowsError(try WebServer(port: port, bindAll: false, handler: api.handle).start()) {
            XCTAssertTrue("\($0)".contains("already in use"))
        }
    }

    // MARK: auto-arm

    func testAutoArmsForServiceThenDisarms() throws {
        try configure(plan: PLAN)
        let wall = WallClock(iso("2026-10-18T12:00:00Z"))  // an hour before the 13:00 service
        let w = world!
        let svc = SyncService(store: store, log: log, transportFactory: { w.transport() },
                              now: { wall.now }, pcoSleep: { _ in })
        defer { svc.stop() }
        let api = WebAPI(service: svc, transportFactory: { w.transport() })
        XCTAssertEqual(api.handle(req("POST", "/api/start", ["mode": "auto"])).status, 200)
        waitFor("running") { svc.state == .running }
        XCTAssertFalse(svc.isArmed)
        XCTAssertEqual(svc.mode, .auto)
        let auto = svc.snapshot()["autoArm"] as? JSONObject
        XCTAssertEqual(auto?["open"] as? Bool, false)
        XCTAssertEqual(auto?["nextChange"] as? String, "2026-10-18T12:55:00Z")

        // A run-through cue an hour early is left alone at arming...
        world.lock.lock(); world.pp.fire("Doxology"); world.lock.unlock()
        waitFor("dry_run decision") { (svc.snapshot()["lastDecision"] as? JSONObject)?["action"] as? String == "dry_run" }
        world.lock.lock(); XCTAssertTrue(world.pco.writes.isEmpty); world.lock.unlock()

        // ...but the countdown, cued in the preroll just before auto-arm, is
        // caught up as soon as it arms.
        wall.set(iso("2026-10-18T12:50:00Z"))
        world.lock.lock(); world.pp.fire("Countdown"); world.lock.unlock()
        waitFor("dry_run on Countdown") { ((svc.snapshot()["lastDecision"] as? JSONObject)?["text"] as? String ?? "").contains("Countdown") }
        world.lock.lock(); XCTAssertTrue(world.pco.writes.isEmpty); world.lock.unlock()

        // Preroll for the first service: arms by itself and catches LIVE up.
        wall.set(iso("2026-10-18T12:56:00Z"))
        waitFor("armed") { svc.isArmed }
        waitFor("LIVE on Countdown") {
            world.lock.lock(); defer { world.lock.unlock() }
            return world.pco.current()?.1?.title == "Countdown"
        }
        XCTAssertEqual(svc.snapshot()["armed"] as? Bool, true)

        // Between services: still armed.
        wall.set(iso("2026-10-18T14:30:00Z"))
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(svc.isArmed)

        // After the last service's window: disarms and gives control back.
        wall.set(iso("2026-10-18T18:05:00Z"))
        waitFor("disarmed") { !svc.isArmed && svc.state == .running }
        world.lock.lock(); defer { world.lock.unlock() }
        XCTAssertNil(world.pco.controller)
        XCTAssertEqual(svc.mode, .auto)
    }

    func testAutoArmKeepsPauseAcrossArming() throws {
        try configure(plan: PLAN)
        let wall = WallClock(iso("2026-10-18T12:00:00Z"))
        let w = world!
        let svc = SyncService(store: store, log: log, transportFactory: { w.transport() },
                              now: { wall.now }, pcoSleep: { _ in })
        defer { svc.stop() }
        svc.start(mode: .auto)
        waitFor("running") { svc.state == .running }
        _ = svc.command("pause")
        wall.set(iso("2026-10-18T12:56:00Z"))
        waitFor("armed") { svc.isArmed && svc.state == .running }
        waitFor("snapshot") { svc.snapshot()["paused"] as? Bool == true }
        world.lock.lock(); world.pp.fire("Countdown"); world.lock.unlock()
        Thread.sleep(forTimeInterval: 0.5)
        world.lock.lock(); defer { world.lock.unlock() }
        XCTAssertTrue(world.pco.writes.isEmpty)
    }

    func testStartRejectsUnknownMode() {
        XCTAssertEqual(call(req("POST", "/api/start", ["mode": "maybe"])).0, 400)
    }
}

final class WallClock {
    private let lock = NSLock()
    private var t: Date
    init(_ t: Date) { self.t = t }
    var now: Date { lock.lock(); defer { lock.unlock() }; return t }
    func set(_ d: Date) { lock.lock(); t = d; lock.unlock() }
}
