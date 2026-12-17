// Runs the sync engine on a background thread for the lifetime of the app.
// The web UI and the menu bar talk to this, never to the engine directly:
// the engine isn't thread-safe, so commands are queued to the worker thread
// and the worker publishes a status snapshot after every tick.
//
// Auto mode: the worker runs a dry-run engine until a service time comes on
// (`serviceLeadMinutes` before it starts), swaps in an armed engine for as
// long as one is on, then gives LIVE control back and goes back to dry-run.

import Foundation

public final class SyncService {
    public enum State: String {
        case stopped, starting, running, waiting, needsSetup = "needs_setup", stopping
    }

    public let store: ConfigStore
    public let log: Logger
    let transportFactory: () -> HTTPTransport
    let clock: () -> Double
    let now: () -> Date
    let pcoSleep: (Double) -> Void

    private let cond = NSCondition()
    // Everything below is guarded by `cond`.
    private var generation = 0
    private var stopRequested = false
    private var workerDone: DispatchSemaphore?
    private var pending: [(String, (String) -> Void)] = []
    private var _state: State = .stopped
    private var _detail = ""
    private var _mode: SyncMode = .dryRun
    /// Whether the engine running now moves LIVE (in auto mode it changes).
    private var _armed = false
    private var _snapshot: JSONObject = [:]
    private var _events: [JSONObject] = []
    private var eventSeq = 0

    public init(store: ConfigStore, log: Logger,
                transportFactory: @escaping () -> HTTPTransport = { URLSessionTransport() },
                clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
                now: @escaping () -> Date = Date.init,
                pcoSleep: @escaping (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.store = store
        self.log = log
        self.transportFactory = transportFactory
        self.clock = clock
        self.now = now
        self.pcoSleep = pcoSleep
    }

    // MARK: public control

    public var state: State { cond.lock(); defer { cond.unlock() }; return _state }
    public var isArmed: Bool { cond.lock(); defer { cond.unlock() }; return _armed }
    public var mode: SyncMode { cond.lock(); defer { cond.unlock() }; return _mode }
    public var isRunning: Bool { state != .stopped }

    public func start(armed: Bool) { start(mode: armed ? .armed : .dryRun) }

    /// Start syncing. Restarts if already running in another mode.
    /// `remember`: also make this the mode the app starts in at launch, so a
    /// choice made in the menu or dashboard survives a restart or reboot.
    public func start(mode: SyncMode, remember: Bool = false) {
        if remember { rememberMode(mode) }
        cond.lock()
        let running = _state != .stopped
        let same = _mode == mode
        cond.unlock()
        if running && same { return }
        if running { stop() }

        cond.lock()
        generation += 1
        let gen = generation
        stopRequested = false
        _mode = mode
        _armed = mode == .armed
        _state = .starting
        _detail = ""
        let done = DispatchSemaphore(value: 0)
        workerDone = done
        cond.unlock()

        let t = Thread { [weak self] in
            self?.run(gen: gen, mode: mode)
            done.signal()
        }
        t.name = "pcosync-engine"
        t.start()
    }

    func rememberMode(_ mode: SyncMode) {
        var cfg = store.config
        guard cfg.app.startMode != mode.rawValue || !cfg.app.autoStart || cfg.app.startArmed != (mode == .armed) else { return }
        cfg.app.startMode = mode.rawValue
        cfg.app.startArmed = mode == .armed
        cfg.app.autoStart = true
        do {
            try store.save(cfg)
        } catch {
            log.warning("Could not save the start mode: \(error)")
        }
    }

    /// Stop syncing and give LIVE control back if we hold it. Blocks until done.
    public func stop() {
        cond.lock()
        guard _state != .stopped, let done = workerDone else { cond.unlock(); return }
        stopRequested = true
        _state = .stopping
        cond.broadcast()
        cond.unlock()
        if done.wait(timeout: .now() + 30) == .timedOut {
            log.warning("Sync worker did not stop within 30s")
        }
    }

    /// Restart in the same mode, e.g. after settings change.
    public func restartIfRunning() {
        guard isRunning else { return }
        let m = mode
        stop()
        start(mode: m)
    }

    /// Run an operator command (pause, resume, confirm, next-service, ...).
    public func command(_ line: String) -> String {
        let cmd = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isRunning else { return "Not running. Start syncing first." }
        let done = DispatchSemaphore(value: 0)
        var reply = "Timed out waiting for the sync engine."
        cond.lock()
        pending.append((cmd, { r in reply = r; done.signal() }))
        cond.broadcast()
        cond.unlock()
        _ = done.wait(timeout: .now() + 60)
        return reply
    }

    public func snapshot() -> JSONObject {
        cond.lock()
        defer { cond.unlock() }
        var s = _snapshot
        s["state"] = _state.rawValue
        s["detail"] = _detail
        s["armed"] = _armed
        s["mode"] = _mode.rawValue
        s["running"] = _state != .stopped
        s["events"] = _events
        return s
    }

    // MARK: worker

    private func setState(_ st: State, _ detail: String = "") {
        cond.lock()
        if !stopRequested || st == .stopped { _state = st }
        _detail = detail
        cond.unlock()
    }

    private func shouldStop(_ gen: Int) -> Bool {
        cond.lock(); defer { cond.unlock() }
        return stopRequested || gen != generation
    }

    /// Sleep up to `seconds`, waking early for stop or a queued command.
    private func pause(_ seconds: Double) {
        let until = Date(timeIntervalSinceNow: seconds)
        cond.lock()
        while !stopRequested && pending.isEmpty {
            if !cond.wait(until: until) { break }
        }
        cond.unlock()
    }

    private func takeCommands() -> [(String, (String) -> Void)] {
        cond.lock(); defer { cond.unlock() }
        let p = pending
        pending = []
        return p
    }

    private func addEvent(_ action: String, _ text: String) {
        cond.lock()
        eventSeq += 1
        _events.append(["seq": eventSeq, "time": isoNow(), "action": action, "text": text])
        if _events.count > 50 { _events.removeFirst(_events.count - 50) }
        cond.unlock()
    }

    private struct NeedsSetup: Error, CustomStringConvertible { let description: String }

    private func makeEngine(armed: Bool) throws -> SyncEngine {
        let cfg = store.config
        guard let creds = store.credentials else {
            throw NeedsSetup(description: "Enter your Planning Center Application ID and Secret in Settings.")
        }
        if cfg.pco.serviceTypeId.isEmpty && cfg.pco.plan != "auto" {
            throw NeedsSetup(description: "Choose a Planning Center service type in Settings.")
        }
        log.setSecrets([creds.appId, creds.secret])
        log.level = LogLevel(name: cfg.app.logLevel)
        let pco = try PCOClient(appId: creds.appId, secret: creds.secret,
                                baseURL: store.pcoBaseURLOverride ?? pcoBaseURL, allowWrites: armed,
                                transport: transportFactory(), sleep: pcoSleep, log: log)
        let pp = ProPresenterClient(host: cfg.propresenter.host, port: cfg.propresenter.port,
                                    timeout: cfg.propresenter.timeout, transport: transportFactory())
        let ref = try pco.resolvePlan(cfg.pco, now: now(), windowMinutes: cfg.sync.serviceWindowMinutes,
                                      leadMinutes: cfg.sync.serviceLeadMinutes)
        if !ref.label.isEmpty { log.info("Following \(ref.label) (plan \(ref.planId))") }
        let engine = SyncEngine(pco: pco, pp: pp, serviceTypeId: ref.serviceTypeId, planId: ref.planId,
                                settings: cfg.sync, matchSettings: cfg.match, armed: armed, clock: clock, now: now, log: log)
        try engine.loadPlan()
        return engine
    }

    private static let quietActions: Set<String> = ["debounce", "unchanged", "paused"]

    private func setArmed(_ armed: Bool) {
        cond.lock(); _armed = armed; cond.unlock()
    }

    private func run(gen: Int, mode: SyncMode) {
        var armed = mode == .armed
        // Kept across an auto arm/disarm swap of the same plan.
        var carry: (planId: String, paused: Bool, serviceTime: Int?, ended: Int?)?
        var engine: SyncEngine?
        // What ProPresenter showed when the last engine was swapped out.
        var lastCue: Cue?
        var setupWait = 1.0
        var errorBackoff = 0.0
        var lastShown: [String]?
        var nextResolve = clock() + 300

        while !shouldStop(gen) {
            if engine == nil {
                do {
                    let e = try makeEngine(armed: armed)
                    e.inheritedCue = lastCue
                    lastCue = nil
                    engine = e
                    setArmed(armed)
                    if let c = carry, c.planId == e.planId {
                        if c.paused { _ = e.command("pause") }
                        if let st = c.serviceTime { e.setServiceTime(st + 1) }
                        e.endedRank = c.ended
                    }
                    carry = nil
                    setupWait = 1.0
                    nextResolve = clock() + max(store.config.sync.planRefreshSeconds, 60)
                    if armed {
                        log.warning("ARMED: this will take LIVE control and move LIVE for plan \(e.planId). A human controller will not be displaced unless take-over is on.")
                        if store.config.sync.onlyDuringServices {
                            log.info("LIVE only moves from \(Int(store.config.sync.serviceLeadMinutes)) min before each service time.")
                        } else {
                            log.warning("Reset rehearsal times in LIVE before the real service.")
                        }
                    } else {
                        log.info("DRY-RUN: nothing will be written to Planning Center. Arm to move LIVE.")
                    }
                    log.info(e.status())
                    let modeText = mode == .auto ? (armed ? "auto: ARMED" : "auto: dry-run") : (armed ? "ARMED" : "dry-run")
                    addEvent("start", "Started \(modeText) on plan \(e.planId)")
                    if mode == .auto && !armed {
                        let w = e.serviceWindow()
                        if let next = w.nextChange {
                            log.info("Auto-arm: will arm at \(isoString(next)), \(Int(store.config.sync.autoArmLeadMinutes)) min before the service")
                        } else if e.planTimes.isEmpty {
                            log.warning("Auto-arm: plan \(e.planId) has no service times, so it won't arm. Add service times in PCO or press Arm.")
                        }
                    }
                    setState(.running)
                    publish(e, nil)
                } catch let e as NeedsSetup {
                    setState(.needsSetup, e.description)
                    answerCommandsWhileIdle(e.description)
                    pause(5)
                    continue
                } catch {
                    let msg = "\(error)"
                    if store.credentials != nil { log.warning("Can't start yet: \(msg); retrying in \(Int(setupWait))s") }
                    setState(.waiting, msg)
                    answerCommandsWhileIdle("Not connected yet: \(msg)")
                    pause(setupWait)
                    setupWait = min(setupWait * 2, 30)
                    continue
                }
            }
            guard let e = engine else { continue }
            // Matching rules saved from the Mapping tab apply right away.
            e.updateMatch(store.config.match)

            for (cmd, reply) in takeCommands() {
                let r = e.command(cmd)
                log.info(r)
                addEvent("command", "\(cmd): \(r)")
                reply(r)
                publish(e, nil)
            }
            if shouldStop(gen) { break }

            // Auto mode: arm when a service time comes on, disarm after.
            if mode == .auto {
                let w = e.serviceWindow()
                if w.open != e.armed {
                    if w.open {
                        log.warning("Auto-arm: a service time is on; ARMING plan \(e.planId)" + (w.nextChange.map { " until \(isoString($0))" } ?? ""))
                        addEvent("arm", "Service time coming up: armed automatically")
                    } else {
                        let next = w.nextChange.map { " until \(isoString($0))" } ?? ""
                        if e.allServicesEnded {
                            log.info("Auto-arm: the last service is over; disarming and giving LIVE control back")
                        } else if let r = e.endedRank {
                            log.info("Auto-arm: service \(r + 1) is over; disarming and giving LIVE control back\(next)")
                        } else {
                            log.info("Auto-arm: service times are over; disarming and giving LIVE control back\(next)")
                        }
                        e.release()
                        addEvent("disarm", w.nextChange == nil ? "Services over: back to dry-run, LIVE control released"
                                                               : "Service over: dry-run and LIVE control released until the next one")
                    }
                    carry = (e.planId, e.paused, e.selectedPt, e.endedRank)
                    lastCue = e.cue
                    armed = w.open
                    engine = nil
                    continue
                }
            }

            // "auto"/"next" plan: pick up the next plan without a restart.
            let cfg = store.config
            if (cfg.pco.plan == "next" || cfg.pco.plan == "auto") && clock() >= nextResolve {
                nextResolve = clock() + max(cfg.sync.planRefreshSeconds, 60)
                if let ref = try? e.pco.resolvePlan(cfg.pco, now: now(), windowMinutes: cfg.sync.serviceWindowMinutes,
                                                    leadMinutes: cfg.sync.serviceLeadMinutes),
                   ref != PlanRef(serviceTypeId: e.serviceTypeId, planId: e.planId) {
                    log.info("Next plan is now \(ref.planId) (was \(e.planId)); switching")
                    lastCue = e.cue
                    e.release()
                    engine = nil
                    continue
                }
            }

            let d = e.tick()
            let shown = [d.action, d.reason, d.ppName ?? ""]
            if Self.quietActions.contains(d.action) {
                log.debug(d.describe())
            } else if shown != lastShown || d.action == "moved" || d.action == "dry_run" {
                log.log(d.action == "error" || d.action == "refused" ? .warning : .info, d.describe())
                addEvent(d.action, d.describe())
            }
            if !Self.quietActions.contains(d.action) { lastShown = shown }
            publish(e, d)

            if d.action == "error" {
                // ProPresenter is local and cheap to poll; come back quickly
                // when it restarts. Planning Center gets a longer backoff.
                let cap = d.reason.hasPrefix("ProPresenter") ? 5.0 : 30.0
                errorBackoff = min(max(errorBackoff * 2, 1), cap)
                pause(errorBackoff)
            } else {
                errorBackoff = 0
                pause(cfg.propresenter.pollInterval)
            }
        }

        log.info("Stopping")
        engine?.release()
        if let e = engine { publish(e, nil) }
        // Anyone still waiting on a command gets an answer.
        answerCommandsWhileIdle("Stopped.")
        addEvent("stop", "Stopped")
        cond.lock()
        if gen == generation {
            _state = .stopped
            _detail = ""
        }
        cond.unlock()
    }

    private func answerCommandsWhileIdle(_ msg: String) {
        for (_, reply) in takeCommands() { reply(msg) }
    }

    private var ppError: String?
    private var pcoError: String?
    private var lastDecision: JSONObject?

    /// Build the dashboard snapshot. Runs on the worker thread.
    private func publish(_ e: SyncEngine, _ d: Decision?) {
        if let d = d, d.action != "paused" {
            if d.action == "error" && d.reason.hasPrefix("ProPresenter") {
                ppError = d.reason
            } else {
                ppError = nil
                if d.action == "error" { pcoError = d.reason } else if d.target != nil { pcoError = nil }
            }
            if !Self.quietActions.contains(d.action) {
                lastDecision = ["action": d.action, "text": d.describe(), "time": isoNow()]
            }
        }
        var s: JSONObject = [:]
        s["planId"] = e.planId
        s["serviceTypeId"] = e.serviceTypeId
        s["paused"] = e.paused
        s["takeOver"] = e.settings.takeOver
        s["tookControl"] = e.tookControl
        s["status"] = e.status()
        s["items"] = e.items.map { ["id": $0.id, "title": $0.title, "type": $0.itemType, "sequence": $0.sequence] as JSONObject }
        s["planTimes"] = e.planTimes.map { ["id": $0.id, "startsAt": $0.startsAt ?? "", "name": $0.name ?? ""] as JSONObject }
        s["serviceTime"] = ["selected": e.selectedPt.map { $0 as Any } ?? NSNull(), "effective": e.effectiveServiceTime,
                            "ended": e.endedRank.map { $0 as Any } ?? NSNull()] as JSONObject
        var pp: JSONObject = ["ok": ppError == nil, "error": ppError ?? ""]
        if let a = e.lastActive {
            pp["playlist"] = a.playlist?.name ?? ""
            pp["item"] = a.item?.name ?? ""
        }
        s["propresenter"] = pp
        var live: JSONObject = ["ok": pcoError == nil, "error": pcoError ?? ""]
        if let l = e.lastLive {
            live["itemId"] = l.currentItemId ?? ""
            live["controller"] = e.controlSituation(l)
            if let pos = e.livePosition() {
                live["planTimeRank"] = pos.planTimeRank
                live["serviceStart"] = pos.itemId == nil
            }
        }
        s["live"] = live
        s["lastDecision"] = lastDecision ?? NSNull()
        cond.lock()
        let auto = _mode == .auto
        cond.unlock()
        if auto {
            let w = e.serviceWindow()
            s["autoArm"] = ["open": w.open, "nextChange": w.nextChange.map(isoString) ?? NSNull(),
                            "hasServiceTimes": !e.planTimes.isEmpty] as JSONObject
        }
        cond.lock()
        _snapshot = s
        cond.unlock()
    }
}

func isoNow() -> String { isoString(Date()) }

func isoString(_ d: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: d)
}
