// Routes for the web dashboard.
//
// Safety:
// - By default the server only listens on 127.0.0.1.
// - The Host header must be this machine (blocks DNS-rebinding attacks).
// - Every request that changes something must carry `X-PCOSync: 1`. Browsers
//   won't send a custom header cross-site without a CORS preflight, which we
//   never approve, so another web page can't arm or move LIVE.
// - With remote access on, every request needs the password (HTTP Basic).
// - Credentials are write-only: the API never returns the secret.

import Foundation

public final class WebAPI {
    let service: SyncService
    let store: ConfigStore
    let log: Logger
    let transportFactory: () -> HTTPTransport
    public let version: String
    /// Called after settings that need the web server rebuilt (port, remote access).
    public var onWebSettingsChanged: (() -> Void)?

    public init(service: SyncService, version: String = "1.0",
                transportFactory: @escaping () -> HTTPTransport = { URLSessionTransport() }) {
        self.service = service
        self.store = service.store
        self.log = service.log
        self.version = version
        self.transportFactory = transportFactory
    }

    public func handle(_ req: WebRequest) -> HTTPResponse {
        let web = store.config.web
        if let denied = checkAccess(req, web) { return denied }
        do {
            return try route(req)
        } catch let e as PCOError {
            return error(502, e.message)
        } catch let e as ProPresenterError {
            return error(502, e.message)
        } catch {
            return self.error(400, "\(error)")
        }
    }

    func checkAccess(_ req: WebRequest, _ web: WebSettings) -> HTTPResponse? {
        if web.allowRemote {
            let given = req.headers["authorization"] ?? ""
            // Any username is fine; compare the password part.
            let ok: Bool = {
                guard given.hasPrefix("Basic "), let raw = Data(base64Encoded: String(given.dropFirst(6))),
                      let s = String(data: raw, encoding: .utf8), let colon = s.firstIndex(of: ":") else { return false }
                return constantTimeEquals(String(s[s.index(after: colon)...]), web.password)
            }()
            if !ok {
                return HTTPResponse(status: 401, headers: ["WWW-Authenticate": "Basic realm=\"PCOSync\"", "Content-Type": "text/plain"],
                                    body: Data("password required".utf8))
            }
        } else {
            let host = (req.headers["host"] ?? "").lowercased()
            let name = host.split(separator: ":").first.map(String.init) ?? ""
            if !["127.0.0.1", "localhost", "[::1]"].contains(name) && !host.hasPrefix("[::1]") {
                return error(403, "this dashboard only answers on 127.0.0.1 (turn on remote access in Settings)")
            }
        }
        if req.method != "GET" && req.method != "HEAD" && req.headers["x-pcosync"] != "1" {
            return error(403, "missing X-PCOSync header")
        }
        return nil
    }

    func route(_ req: WebRequest) throws -> HTTPResponse {
        switch (req.method, req.path) {
        case ("GET", "/"), ("GET", "/index.html"):
            return HTTPResponse(status: 200, headers: [
                "Content-Type": "text/html; charset=utf-8",
                "Content-Security-Policy": "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self' data:; frame-ancestors 'none'",
            ], body: Data(dashboardHTML.utf8))
        case ("GET", "/api/status"):
            var s = service.snapshot()
            s["version"] = version
            s["hasCredentials"] = store.credentials != nil
            s["configuredServiceType"] = store.config.pco.serviceTypeId
            s["configuredPlan"] = store.config.pco.plan
            s["logFile"] = log.logFilePath ?? ""
            return .json(s)
        case ("GET", "/api/logs"):
            let after = Int(req.query["after"] ?? "0") ?? 0
            let rows = log.entries(after: after).map { e -> JSONObject in
                ["seq": e.seq, "time": ISO8601DateFormatter().string(from: e.time), "level": e.level.name, "message": e.message]
            }
            return .json(["entries": rows])
        case ("GET", "/api/config"):
            return .json(try configJSON())
        case ("PUT", "/api/config"):
            return try saveConfig(req)
        case ("POST", "/api/credentials"):
            return try saveCredentials(req)
        case ("POST", "/api/start"):
            let body = req.json()
            let mode: SyncMode
            if let m = body?["mode"] as? String {
                guard let parsed = SyncMode(rawValue: m) else { return error(400, "mode must be dry, armed or auto") }
                mode = parsed
            } else {
                mode = body?["armed"] as? Bool == true ? .armed : .dryRun
            }
            service.start(mode: mode, remember: true)
            let msg = [SyncMode.dryRun: "Started dry-run", .armed: "Started ARMED",
                       .auto: "Started auto-arm: arms itself around service times"][mode]!
            return .json(["ok": true, "message": msg])
        case ("POST", "/api/stop"):
            service.stop()
            return .json(["ok": true, "message": "Stopped"])
        case ("POST", "/api/command"):
            guard let cmd = req.json()?["command"] as? String else { return error(400, "command missing") }
            return .json(["ok": true, "message": service.command(cmd)])
        case ("GET", "/api/pco/service-types"):
            let rows = try pcoClient().serviceTypes().map { ["id": $0.id, "name": $0.name] }
            return .json(["serviceTypes": rows])
        case ("GET", "/api/pco/plans"):
            let st = req.query["serviceType"] ?? store.config.pco.serviceTypeId
            if st.isEmpty { return error(400, "choose a service type first") }
            let rows = try pcoClient().futurePlans(st).prefix(20).map { ["id": $0.id, "title": $0.title, "dates": $0.dates] }
            return .json(["plans": Array(rows)])
        case ("GET", "/api/mapping"):
            return .json(try mapping())
        case ("POST", "/api/mapping/rule"):
            return try saveRule(req)
        case ("GET", "/api/test-connection"):
            return .json(testConnection())
        default:
            if req.path.hasPrefix("/api/") { return error(404, "no such endpoint") }
            return error(404, "not found")
        }
    }

    func error(_ status: Int, _ message: String) -> HTTPResponse {
        .json(["ok": false, "error": message], status: status)
    }

    // MARK: settings

    func configJSON() throws -> JSONObject {
        let data = try JSONEncoder().encode(store.config)
        var cfg = try JSONSerialization.jsonObject(with: data) as! JSONObject
        if var web = cfg["web"] as? JSONObject {
            web["password"] = ""
            web["hasPassword"] = !store.config.web.password.isEmpty
            cfg["web"] = web
        }
        let creds = store.credentials
        return [
            "config": cfg,
            "credentials": ["saved": creds != nil, "appIdHint": creds.map { "…" + String($0.appId.suffix(4)) } ?? ""],
            "dataDirectory": store.directory.path,
        ]
    }

    func saveConfig(_ req: WebRequest) throws -> HTTPResponse {
        guard var obj = req.json() else { return error(400, "expected JSON") }
        let old = store.config
        // Matching rules live on the Mapping tab; a settings save without
        // them keeps the current ones.
        if obj["match"] == nil {
            obj["match"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old.match))
        }
        // An empty password field means "keep the current one".
        if var web = obj["web"] as? JSONObject {
            if (web["password"] as? String ?? "").isEmpty { web["password"] = old.web.password }
            web.removeValue(forKey: "hasPassword")
            obj["web"] = web
        }
        let cfg = try AppConfig.decode(JSONSerialization.data(withJSONObject: obj))
        try store.save(cfg)
        log.info("Settings saved")
        var message = "Saved."
        // Matching changes apply on the next tick without a restart.
        if cfg.pco != old.pco || cfg.propresenter != old.propresenter || cfg.sync != old.sync || cfg.app.logLevel != old.app.logLevel {
            if service.isRunning {
                service.restartIfRunning()
                message += " Sync restarted with the new settings."
            }
        }
        if cfg.web != old.web {
            message += " Web settings take effect when the app restarts."
            onWebSettingsChanged?()
        }
        return .json(["ok": true, "message": message])
    }

    func saveCredentials(_ req: WebRequest) throws -> HTTPResponse {
        guard let obj = req.json() else { return error(400, "expected JSON") }
        if obj["clear"] as? Bool == true {
            try store.saveCredentials(nil)
            log.info("Planning Center credentials removed")
            service.stop()
            return .json(["ok": true, "message": "Credentials removed."])
        }
        let appId = (obj["appId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = (obj["secret"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if appId.isEmpty || secret.isEmpty { return error(400, "enter both the Application ID and the Secret") }
        // Check them before saving, read-only.
        let client = try PCOClient(appId: appId, secret: secret, baseURL: store.pcoBaseURLOverride ?? pcoBaseURL,
                                   transport: transportFactory(), maxRetries: 1, log: log)
        log.setSecrets([appId, secret] + [store.credentials?.appId, store.credentials?.secret])
        let types = try client.serviceTypes()
        try store.saveCredentials(Credentials(appId: appId, secret: secret))
        log.info("Planning Center credentials saved (\(types.count) service types visible)")
        service.restartIfRunning()
        return .json(["ok": true, "message": "Credentials work. \(types.count) service type(s) found."])
    }

    // MARK: read-only helpers

    func pcoClient() throws -> PCOClient {
        guard let c = store.credentials else { throw PCOError("Planning Center credentials missing: enter them in Settings") }
        return try PCOClient(appId: c.appId, secret: c.secret, baseURL: store.pcoBaseURLOverride ?? pcoBaseURL,
                             transport: transportFactory(), maxRetries: 1, log: log)
    }

    func ppClient() -> ProPresenterClient {
        let p = store.config.propresenter
        return ProPresenterClient(host: p.host, port: p.port, timeout: p.timeout, transport: transportFactory())
    }

    func testConnection() -> JSONObject {
        var out: JSONObject = [:]
        let pp = ppClient()
        do {
            let v = try pp.version()
            let a = try pp.active()
            out["propresenter"] = [
                "ok": true,
                "address": pp.baseURL,
                "version": v.str("host_description") ?? v.str("name") ?? "",
                "playlist": a.playlist?.name ?? "",
                "item": a.item?.name ?? "",
            ] as JSONObject
        } catch {
            out["propresenter"] = ["ok": false, "address": pp.baseURL, "error": "\(error)"] as JSONObject
        }
        do {
            let c = try pcoClient()
            let me = c.meId()
            let types = try c.serviceTypes()
            out["pco"] = ["ok": true, "personId": me ?? "", "serviceTypes": types.count] as JSONObject
        } catch {
            out["pco"] = ["ok": false, "error": "\(error)"] as JSONObject
        }
        return out
    }

    /// Add or remove a matching rule or ignore entry from the Mapping tab.
    /// Body: {pattern, target} adds a rule; {pattern, ignore: true} adds to
    /// the ignore list; with remove: true either one is taken out instead.
    func saveRule(_ req: WebRequest) throws -> HTTPResponse {
        guard let obj = req.json() else { return error(400, "expected JSON") }
        let pattern = (obj["pattern"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (obj["target"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ignore = obj["ignore"] as? Bool == true
        let remove = obj["remove"] as? Bool == true
        var cfg = store.config
        if let pos = obj["positionalFallback"] as? Bool {
            cfg.match.positionalFallback = pos
            try store.save(cfg)
            return .json(["ok": true, "message": pos ? "Matching PCO-linked entries by position." : "No longer matching by position."])
        }
        if obj["once"] as? Bool == true { return try savePlanMatch(obj, cfg) }
        if pattern.isEmpty { return error(400, "pattern missing") }
        let key = ruleKey(pattern)
        // A saved rule or never-move entry replaces a one-off pick for the same name.
        if !remove { cfg.match.planMatches.removeAll { normalize($0.name) == normalize(pattern) } }
        let message: String
        if ignore {
            cfg.match.ignore.removeAll { ruleKey($0) == key }
            if !remove {
                cfg.match.ignore.append(pattern)
                cfg.match.aliases = cfg.match.aliases.filter { ruleKey($0.key) != key }
            }
            message = remove ? "No longer ignoring “\(pattern)”." : "LIVE will never move for “\(pattern)”."
        } else {
            cfg.match.aliases = cfg.match.aliases.filter { ruleKey($0.key) != key }
            if !remove {
                if target.isEmpty { return error(400, "choose a PCO item") }
                if isWildcardPattern(pattern) && wildcardRegex(pattern) == nil { return error(400, "“\(pattern)” isn't a usable pattern") }
                cfg.match.aliases[pattern] = target
                // A rule does nothing for a name that's also ignored.
                let re = isWildcardPattern(pattern) ? wildcardRegex(pattern) : nil
                cfg.match.ignore.removeAll { entry in
                    if entry.hasPrefix(regexPrefix) { return false }
                    let n = normalize(entry)
                    if let re { return re.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil }
                    return n == normalize(pattern)
                }
            }
            message = remove ? "Removed the rule for “\(pattern)”." : "“\(pattern)” → \(target) saved."
        }
        try store.save(cfg)
        log.info("Mapping: \(message)")
        return .json(["ok": true, "message": message, "match": try JSONSerialization.jsonObject(with: JSONEncoder().encode(cfg.match))])
    }

    /// A pick for the current plan only: no rule is saved. Only the picks of
    /// the last few plans are kept, so they don't pile up.
    func savePlanMatch(_ obj: JSONObject, _ current: AppConfig) throws -> HTTPResponse {
        var cfg = current
        let planId = (obj["planId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (obj["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let itemId = (obj["itemId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (obj["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let remove = obj["remove"] as? Bool == true
        if planId.isEmpty || name.isEmpty { return error(400, "plan or ProPresenter name missing") }
        cfg.match.planMatches.removeAll { $0.planId == planId && normalize($0.name) == normalize(name) }
        let message: String
        if remove {
            message = "Removed the pick for “\(name)” in this plan."
        } else {
            cfg.match.planMatches.append(PlanMatch(planId: planId, name: name, itemId: itemId))
            message = itemId.isEmpty ? "LIVE won't move for “\(name)” in this plan."
                                     : "“\(name)” → \(title.isEmpty ? "that item" : title), for this plan only."
            var recent: [String] = []
            for m in cfg.match.planMatches.reversed() where !recent.contains(m.planId) { recent.append(m.planId) }
            let keep = Set(recent.prefix(Self.planMatchPlansKept))
            cfg.match.planMatches.removeAll { !keep.contains($0.planId) }
        }
        try store.save(cfg)
        log.info("Mapping: \(message)")
        return .json(["ok": true, "message": message])
    }

    static let planMatchPlansKept = 5

    /// Two rule patterns are the same rule if they read the same.
    func ruleKey(_ p: String) -> String {
        p.lowercased().split(whereSeparator: \.isWhitespace).map { w in
            w.split(omittingEmptySubsequences: false, whereSeparator: { "*#".contains($0) }).map { normalize(String($0)) }
                .joined(separator: w.contains("*") ? "*" : "#")
        }.joined(separator: " ")
    }

    func mapping() throws -> JSONObject {
        let cfg = store.config
        let pco = try pcoClient()
        let ref = try pco.resolvePlan(cfg.pco, now: service.now(), windowMinutes: cfg.sync.serviceWindowMinutes,
                                      leadMinutes: cfg.sync.serviceLeadMinutes)
        let items = try pco.planItems(ref.serviceTypeId, ref.planId)
        let matcher = Matcher(items, cfg.match, planId: ref.planId)
        // Plan items to choose from, with the title a rule should use: without
        // " - Person" when that's still unique, so it outlasts this week.
        let targets = items.filter { !$0.isHeader }
        let baseCount = Dictionary(grouping: targets, by: { normalize(titleBase($0.title)) }).mapValues(\.count)
        let choices: [JSONObject] = targets.map { i in
            let base = titleBase(i.title)
            let distinctTitles = Set(targets.filter { normalize(titleBase($0.title)) == normalize(base) }.map { normalize($0.title) }).count
            let ruleTitle = (baseCount[normalize(base)] ?? 0) <= 1 || distinctTitles == 1 ? base : i.title
            return ["id": i.id, "title": i.title, "sequence": i.sequence, "ruleTarget": ruleTitle]
        }
        let rules: [JSONObject] = cfg.match.aliases.sorted { $0.key.lowercased() < $1.key.lowercased() }.map { ["pattern": $0.key, "target": $0.value] }
        let titles = Dictionary(items.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        let picks: [JSONObject] = cfg.match.planMatches.filter { $0.planId == ref.planId }.map {
            ["name": $0.name, "itemId": $0.itemId, "title": $0.itemId.isEmpty ? "" : (titles[$0.itemId] ?? "(no longer in the plan)")]
        }
        var out: JSONObject = ["planId": ref.planId, "planLabel": ref.label, "items": choices, "rules": rules, "planMatches": picks,
                               "ignore": cfg.match.ignore, "positionalFallback": cfg.match.positionalFallback]
        let pp = ppClient()
        let active: PPActive
        do {
            active = try pp.active()
        } catch {
            out["playlist"] = ""; out["rows"] = [JSONObject](); out["unmatchedItems"] = [JSONObject]()
            out["message"] = "\(error)"
            return out
        }
        guard let pl = active.playlist else {
            out["playlist"] = ""; out["rows"] = [JSONObject](); out["unmatchedItems"] = [JSONObject]()
            out["message"] = "ProPresenter has no active playlist. Click an item in the service playlist first."
            return out
        }
        let playlist = try pp.playlistItems(pl)
        var hit = Set<String>()
        let rows = playlist.map { entry -> JSONObject in
            let r = matcher.match(PPRef(uuid: entry.uuid, name: entry.name, index: entry.index), playlist)
            for i in [r.item].compactMap({ $0 }) + r.alternatives { hit.insert(i.id) }
            return [
                "index": entry.index.map { $0 as Any } ?? NSNull(),
                "name": entry.name,
                "type": entry.type,
                "isPCO": entry.isPCO,
                "target": r.item?.title ?? "",
                "itemId": r.item?.id ?? "",
                "sequence": r.item?.sequence ?? 0,
                "pattern": suggestedPattern(entry.name),
                "alternatives": r.alternatives.map(\.sequence),
                "method": r.method,
                "score": (r.score * 100).rounded() / 100,
                "reason": r.reason,
                "warning": r.warning,
            ]
        }
        // Plan items no ProPresenter entry fires: LIVE passes over these.
        let unmatched = items.filter { !$0.isHeader && !hit.contains($0.id) }.map { ["sequence": $0.sequence, "title": $0.title] as JSONObject }
        out["playlist"] = pl.name
        out["rows"] = rows
        out["unmatchedItems"] = unmatched
        return out
    }
}

func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    var diff = x.count ^ y.count
    for i in 0..<max(x.count, y.count) {
        diff |= Int((i < x.count ? x[i] : 0) ^ (i < y.count ? y[i] : 0))
    }
    return diff == 0
}
