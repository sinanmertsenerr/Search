import Darwin
import Foundation

// All gweb subcommands: fetch, multi, run, tabs, open, close, show, resize,
// snap, do, cap, eval, find, text, console, net, pipe, doctor, install.

struct GlobalOptions {
    var socketPath: String?
    var world: String?
    var timeout: Double?
    var asJSON: Bool = false
    var maxChars: Int = OutputWriter.defaultMaxChars
    var stateFile: String?
    var fromTag: String = BenchSocket.defaultFromTag
}

struct CommandResult {
    var data: Any
    var text: String
    var exitCode: Int32 = 0
}

final class CommandRunner {
    let globals: GlobalOptions
    let resolvedSocket: String
    let resolvedWorld: String?
    let statePath: String
    var state: SessionState

    init(globals: GlobalOptions) {
        self.globals = globals
        let res = BenchSocket.resolvePath(explicitSocket: globals.socketPath, explicitWorld: globals.world)
        self.resolvedSocket = res.path
        self.resolvedWorld = res.world
        self.statePath = globals.stateFile ?? SessionState.defaultPath(world: res.world)
        self.state = SessionState.load(path: statePath)
    }

    func makeConnection(keepAlive: Bool = false) -> BenchConnection {
        BenchConnection(
            socketPath: resolvedSocket,
            world: resolvedWorld,
            fromTag: globals.fromTag,
            keepAlive: keepAlive
        )
    }

    func effectiveTimeout(defaultVal: Double = BenchSocket.defaultTimeout) -> Double {
        globals.timeout ?? defaultVal
    }

    func saveState() {
        state.save(path: statePath)
    }

    func resolveTabId(explicit: String?) -> String? {
        if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explicit
        }
        return state.tabId
    }

    // MARK: - Dispatch

    func run(command: String, args: [String]) throws -> CommandResult {
        switch command {
        case "fetch": return try cmdFetch(args)
        case "multi": return try cmdMulti(args)
        case "run": return try cmdRun(args)
        case "tabs": return try cmdTabs(args)
        case "open": return try cmdOpen(args)
        case "close": return try cmdClose(args)
        case "show": return try cmdShow(args)
        case "resize": return try cmdResize(args)
        case "snap", "read": return try cmdSnap(args)
        case "do", "act": return try cmdDo(args)
        case "cap", "shot": return try cmdCap(args)
        case "eval", "js": return try cmdEval(args)
        case "find": return try cmdFind(args)
        case "text", "reader": return try cmdText(args, forceReader: command == "reader")
        case "console": return try cmdConsole(args)
        case "net", "network": return try cmdNet(args)
        case "pipe": return try cmdPipe(args)
        case "doctor": return try cmdDoctor(args)
        case "install": return try cmdInstall(args)
        default:
            throw GWebError.usage("unknown command '\(command)'. Run 'gweb --help' for usage.")
        }
    }

    // MARK: - Fetch (1-shot open -> wait -> extract -> auto-close)

    struct FetchConfig {
        var mode: String = "read" // read|text|reader|audit|js|shot|som
        var jsCode: String?
        var shotPath: String?
        var selector: String?
        var all: Bool = false
        var coords: Bool = false
        var mobile: Bool = false
        var isPrivate: Bool = false
        var keepOpen: Bool = false
        var waitSpec: [String: Any]?
        var maxItems: Int?
        var scale: Double = 0.5
        var quality: Double = 0.7
        var webp: Bool = false
        var maxDim: Int = 1280
    }

    private func parseFetchArgs(_ args: [String], allowMultipleURLs: Bool) throws -> (urls: [String], cfg: FetchConfig, workers: Int, urlsFile: String?) {
        var cfg = FetchConfig()
        var urls: [String] = []
        var workers = 8
        var urlsFile: String?
        var waitSel: String?
        var waitText: String?
        var waitUrl: String?
        var waitIdle = false
        var waitSec: Double?

        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--read": cfg.mode = "read"
            case "--text": cfg.mode = "text"
            case "--reader": cfg.mode = "reader"
            case "--audit": cfg.mode = "audit"
            case "--js":
                i += 1
                guard i < args.count else { throw GWebError.usage("--js requires an expression") }
                cfg.mode = "js"
                cfg.jsCode = args[i]
            case "--shot":
                i += 1
                guard i < args.count else { throw GWebError.usage("--shot requires an output file path") }
                cfg.mode = "shot"
                cfg.shotPath = (args[i] as NSString).expandingTildeInPath
            case "--som":
                i += 1
                guard i < args.count else { throw GWebError.usage("--som requires an output file path") }
                cfg.mode = "som"
                cfg.shotPath = (args[i] as NSString).expandingTildeInPath
            case "--selector", "--sel":
                i += 1
                guard i < args.count else { throw GWebError.usage("\(a) requires a CSS selector") }
                cfg.selector = args[i]
            case "--all": cfg.all = true
            case "--coords": cfg.coords = true
            case "--mobile": cfg.mobile = true
            case "--private": cfg.isPrivate = true
            case "--keep", "--keep-open": cfg.keepOpen = true
            case "--idle": waitIdle = true
            case "--wait":
                i += 1
                guard i < args.count else { throw GWebError.usage("--wait requires text, sel, or idle") }
                let w = args[i]
                if w.lowercased() == "idle" {
                    waitIdle = true
                } else if w.hasPrefix("sel:") {
                    waitSel = String(w.dropFirst(4))
                } else if w.hasPrefix("selector:") {
                    waitSel = String(w.dropFirst(9))
                } else if w.hasPrefix("text:") {
                    waitText = String(w.dropFirst(5))
                } else if w.hasPrefix("url:") {
                    waitUrl = String(w.dropFirst(4))
                } else if w.hasPrefix(".") || w.hasPrefix("#") || w.hasPrefix("[") {
                    waitSel = w
                } else {
                    waitText = w
                }
            case "--wait-sel":
                i += 1
                guard i < args.count else { throw GWebError.usage("--wait-sel requires a CSS selector") }
                waitSel = args[i]
            case "--wait-text":
                i += 1
                guard i < args.count else { throw GWebError.usage("--wait-text requires text") }
                waitText = args[i]
            case "--wait-url":
                i += 1
                guard i < args.count else { throw GWebError.usage("--wait-url requires URL substring") }
                waitUrl = args[i]
            case "--wait-sec":
                i += 1
                guard i < args.count else { throw GWebError.usage("--wait-sec requires seconds") }
                waitSec = try StepDSL.parseFiniteDouble(args[i], label: "--wait-sec")
            case "--max":
                i += 1
                guard i < args.count else { throw GWebError.usage("--max requires an integer") }
                cfg.maxItems = try StepDSL.parseInt(args[i], label: "--max", min: 1)
            case "--scale":
                i += 1
                guard i < args.count else { throw GWebError.usage("--scale requires a number") }
                cfg.scale = try StepDSL.parseFiniteDouble(args[i], label: "--scale")
            case "--quality":
                i += 1
                guard i < args.count else { throw GWebError.usage("--quality requires a number") }
                cfg.quality = try StepDSL.parseFiniteDouble(args[i], label: "--quality")
            case "--webp": cfg.webp = true
            case "--max-dim":
                i += 1
                guard i < args.count else { throw GWebError.usage("--max-dim requires an integer") }
                cfg.maxDim = try StepDSL.parseInt(args[i], label: "--max-dim", min: 64)
            case "--workers":
                i += 1
                guard i < args.count else { throw GWebError.usage("--workers requires an integer") }
                workers = max(1, min(12, try StepDSL.parseInt(args[i], label: "--workers", min: 1)))
            case "--urls-file":
                i += 1
                guard i < args.count else { throw GWebError.usage("--urls-file requires a path") }
                urlsFile = args[i]
            default:
                if a.hasPrefix("-") {
                    throw GWebError.usage("unknown flag '\(a)'")
                }
                urls.append(a)
            }
            i += 1
        }

        if waitSel != nil || waitText != nil || waitUrl != nil || waitIdle {
            var w: [String: Any] = ["do": "a.wait"]
            if let s = waitSel { w["selector"] = s }
            if let t = waitText { w["text"] = t }
            if let u = waitUrl { w["url"] = u }
            if waitIdle { w["idle"] = true }
            if let sec = waitSec { w["seconds"] = sec }
            cfg.waitSpec = w
        } else if let sec = waitSec {
            cfg.waitSpec = ["do": "a.sleep", "seconds": max(0.0, min(30.0, sec))]
        }

        if !allowMultipleURLs && urls.count > 1 {
            throw GWebError.usage("fetch takes 1 URL (use 'gweb multi' for multiple URLs)")
        }
        return (urls, cfg, workers, urlsFile)
    }

    private func fetchOne(url: String, cfg: FetchConfig) throws -> (data: [String: Any], text: String, tabId: String?) {
        let conn = makeConnection(keepAlive: true)
        defer { conn.closeSocket() }

        var openStep: [String: Any] = ["do": "a.open", "url": url, "wait": true]
        if cfg.isPrivate { openStep["private"] = true }
        if cfg.mobile { openStep["mobile"] = true }

        var steps: [[String: Any]] = [openStep]
        if let waitStep = cfg.waitSpec {
            steps.append(waitStep)
        }

        let extractStartIdx = steps.count
        switch cfg.mode {
        case "read":
            var r: [String: Any] = ["do": "a.read"]
            if cfg.all {
                r["filter"] = "all"
            } else {
                r["viewportOnly"] = true
                if !cfg.coords { r["compact"] = true }
            }
            r["coords"] = cfg.coords
            if let sel = cfg.selector { r["selector"] = sel }
            if let max = cfg.maxItems { r["max"] = max }
            steps.append(r)

        case "text", "reader":
            var t: [String: Any] = ["do": "a.text"]
            if cfg.mode == "reader" { t["mode"] = "reader" }
            if globals.maxChars > 0 { t["max"] = max(globals.maxChars + 512, 60000) }
            steps.append(t)

        case "js":
            guard let code = cfg.jsCode else { throw GWebError.usage("--js requires code") }
            steps.append(["do": "a.js", "code": code])

        case "shot":
            var s: [String: Any] = [
                "do": "a.shot",
                "scale": cfg.scale,
                "quality": cfg.quality,
                "maxDim": cfg.maxDim,
                "format": cfg.webp ? "webp" : "jpeg",
            ]
            if let p = cfg.shotPath { s["path"] = p }
            if let sel = cfg.selector { s["selector"] = sel }
            steps.append(s)

        case "som":
            var c: [String: Any] = [
                "do": "a.capture",
                "annotate": true,
                "scale": cfg.scale,
                "quality": cfg.quality,
                "maxDim": cfg.maxDim,
                "format": cfg.webp ? "webp" : "jpeg",
                "viewportOnly": !cfg.all,
                "coords": cfg.coords,
                "compact": !cfg.all && !cfg.coords,
            ]
            if let p = cfg.shotPath { c["path"] = p }
            if let sel = cfg.selector { c["selector"] = sel }
            steps.append(c)

        case "audit":
            var r: [String: Any] = ["do": "a.read"]
            if cfg.all {
                r["filter"] = "all"
            } else {
                r["viewportOnly"] = true
                if !cfg.coords { r["compact"] = true }
            }
            r["coords"] = cfg.coords
            if let sel = cfg.selector { r["selector"] = sel }
            if let max = cfg.maxItems { r["max"] = max }
            steps.append(r)
            steps.append(["do": "a.console"])
            steps.append(["do": "a.network"])

        default:
            throw GWebError.usage("unknown fetch mode '\(cfg.mode)'")
        }

        if !cfg.keepOpen {
            steps.append(["do": "a.close"])
        }

        let batchReq: [String: Any] = [
            "do": "a.batch",
            "steps": steps,
            "stopOnError": true,
            "keepGoing": false,
        ]

        let timeout = effectiveTimeout(defaultVal: BenchSocket.batchTimeout)
        let reply = try conn.ask(batchReq, timeout: timeout, checkError: false)
        if let topErr = reply["error"] as? String, reply["results"] == nil {
            throw GWebError.refused(topErr)
        }

        let results = reply["results"] as? [[String: Any]] ?? []
        let openedId = results.first?["id"] as? String
        let stopped = reply["stopped"] as? Int

        // Cleanup ephemeral tab if batch stopped mid-way before reaching trailing a.close.
        if !cfg.keepOpen, let tid = openedId, stopped != nil {
            _ = try? conn.ask(["do": "a.close", "id": tid], timeout: 10.0, checkError: false)
        }

        // Handle legacy fallback if server did not recognize `a.capture` for `--som`.
        if cfg.mode == "som", let stopIdx = stopped, stopIdx < results.count,
           let err = results[stopIdx]["error"] as? String, err.contains("a.capture") {
            return try fetchSomLegacyFallback(url: url, cfg: cfg, conn: conn)
        }

        if let stopIdx = stopped {
            let err = (stopIdx < results.count ? results[stopIdx]["error"] as? String : nil) ?? "batch stopped at step \(stopIdx + 1)"
            throw GWebError.refused(err)
        }

        guard extractStartIdx < results.count else {
            throw GWebError.io("incomplete batch response from Search")
        }

        var outData: [String: Any] = [
            "ok": true,
            "url": (results.first?["url"] as? String) ?? url,
            "title": (results.first?["title"] as? String) ?? "",
            "mode": cfg.mode,
        ]
        if cfg.keepOpen, let tid = openedId {
            outData["tab_id"] = tid
        }

        var rendered: String
        switch cfg.mode {
        case "audit":
            let rRead = results[extractStartIdx]
            let rCon = extractStartIdx + 1 < results.count ? results[extractStartIdx + 1] : [:]
            let rNet = extractStartIdx + 2 < results.count ? results[extractStartIdx + 2] : [:]
            let pageTxt = ReplyFormatter.formatAnswer(verb: "read", reply: rRead)
            let conTxt = ReplyFormatter.formatConsole(reply: rCon, onlyErrors: true, pattern: nil, limit: 50)
            let netTxt = ReplyFormatter.formatNetwork(reply: rNet, failedOnly: true, pattern: nil, limit: 50)
            outData["read"] = rRead
            outData["console_errors"] = conTxt
            outData["failed_requests"] = netTxt
            rendered = "\(pageTxt)\n\n--- Console errors ---\n\(conTxt)\n\n--- Failed requests ---\n\(netTxt)"

        case "shot":
            var shotRes = results[extractStartIdx]
            shotRes = try ensureShotSaved(shotRes, desiredPath: cfg.shotPath)
            outData["result"] = shotRes
            rendered = ReplyFormatter.formatAnswer(verb: "shot", reply: shotRes)

        case "som":
            var capRes = results[extractStartIdx]
            capRes = try ensureShotSaved(capRes, desiredPath: cfg.shotPath)
            outData["result"] = capRes
            rendered = ReplyFormatter.formatAnswer(verb: "capture", reply: capRes)

        default:
            let extRes = results[extractStartIdx]
            outData["result"] = extRes
            let verb = (cfg.mode == "reader") ? "text" : cfg.mode
            rendered = ReplyFormatter.formatAnswer(verb: verb, reply: extRes)
        }

        if cfg.keepOpen, let tid = openedId {
            rendered = "tabId: \(tid)\n" + rendered
        }
        return (outData, rendered, cfg.keepOpen ? openedId : nil)
    }

    private func fetchSomLegacyFallback(url: String, cfg: FetchConfig, conn: BenchConnection) throws -> (data: [String: Any], text: String, tabId: String?) {
        var openReq: [String: Any] = ["do": "a.open", "url": url, "wait": true]
        if cfg.isPrivate { openReq["private"] = true }
        if cfg.mobile { openReq["mobile"] = true }
        let opened = try conn.ask(openReq, timeout: effectiveTimeout())
        guard let tid = opened["id"] as? String else { throw GWebError.io("a.open returned no tab id") }
        defer {
            if !cfg.keepOpen {
                _ = try? conn.ask(["do": "a.close", "id": tid], timeout: 10.0, checkError: false)
            }
        }
        let shot = try ensureShotSaved(
            try conn.ask(["do": "a.shot", "id": tid, "scale": cfg.scale, "quality": cfg.quality], timeout: effectiveTimeout()),
            desiredPath: cfg.shotPath
        )
        let read = try conn.ask(["do": "a.read", "id": tid], timeout: effectiveTimeout())
        let merged: [String: Any] = [
            "ok": true,
            "url": (opened["url"] as? String) ?? url,
            "shot": shot,
            "page": read["page"] ?? "",
        ]
        let txt = (cfg.keepOpen ? "tabId: \(tid)\n" : "") + ReplyFormatter.formatAnswer(verb: "capture", reply: merged)
        return (merged, txt, cfg.keepOpen ? tid : nil)
    }

    private func ensureShotSaved(_ reply: [String: Any], desiredPath: String?) throws -> [String: Any] {
        var out = reply
        let b64 = (out["webp"] as? String) ?? (out["jpeg"] as? String) ?? (out["data"] as? String)
        if out["path"] == nil, let desiredPath, let b64,
           let raw = Data(base64Encoded: b64) {
            let saved = try OutputWriter.writePrivateFile(path: desiredPath, data: raw)
            out["path"] = saved
            out["bytes"] = raw.count
            out.removeValue(forKey: "jpeg")
            out.removeValue(forKey: "webp")
            out.removeValue(forKey: "data")
        }
        return out
    }

    private func cmdFetch(_ args: [String]) throws -> CommandResult {
        let (urls, cfg, _, _) = try parseFetchArgs(args, allowMultipleURLs: false)
        guard let url = urls.first else {
            throw GWebError.usage("fetch requires <url>")
        }
        let (data, text, keptId) = try fetchOne(url: url, cfg: cfg)
        if let keptId {
            state.tabId = keptId
            saveState()
        }
        return CommandResult(data: data, text: text)
    }

    // MARK: - Multi (true concurrent multi-socket fan-out)

    private func cmdMulti(_ args: [String]) throws -> CommandResult {
        let (posUrls, cfg, workers, urlsFile) = try parseFetchArgs(args, allowMultipleURLs: true)
        var urls = posUrls
        if let file = urlsFile {
            let content: String
            if file == "-" {
                content = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
            } else {
                let p = (file as NSString).expandingTildeInPath
                guard let s = try? String(contentsOfFile: p, encoding: .utf8) else {
                    throw GWebError.io("cannot read urls file: \(p)")
                }
                content = s
            }
            for line in content.split(whereSeparator: \.isNewline) {
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && !t.hasPrefix("#") { urls.append(t) }
            }
        } else if urls.isEmpty && isatty(STDIN_FILENO) == 0 {
            let content = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
            for line in content.split(whereSeparator: \.isNewline) {
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && !t.hasPrefix("#") { urls.append(t) }
            }
        }
        guard !urls.isEmpty else {
            throw GWebError.usage("multi requires one or more URLs (positional, --urls-file, or stdin)")
        }

        let maxWorkers = max(1, min(workers, urls.count))
        let lock = NSLock()
        let sem = DispatchSemaphore(value: maxWorkers)
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)

        var items = Array<[String: Any]?>(repeating: nil, count: urls.count)
        var sections = Array<String>(repeating: "", count: urls.count)
        var anyFailed = false

        for (idx, u) in urls.enumerated() {
            sem.wait()
            group.enter()
            queue.async {
                defer {
                    sem.signal()
                    group.leave()
                }
                do {
                    let (d, txt, _) = try self.fetchOne(url: u, cfg: cfg)
                    lock.lock()
                    items[idx] = d
                    sections[idx] = "=== [\(idx + 1)/\(urls.count)] \(u) ===\n\(txt)"
                    lock.unlock()
                } catch let err as GWebError {
                    lock.lock()
                    anyFailed = true
                    items[idx] = ["ok": false, "url": u, "error": err.message]
                    sections[idx] = "=== [\(idx + 1)/\(urls.count)] \(u) ===\nERROR: \(err.message)"
                    lock.unlock()
                } catch {
                    lock.lock()
                    anyFailed = true
                    items[idx] = ["ok": false, "url": u, "error": error.localizedDescription]
                    sections[idx] = "=== [\(idx + 1)/\(urls.count)] \(u) ===\nERROR: \(error.localizedDescription)"
                    lock.unlock()
                }
            }
        }
        group.wait()

        let finalItems = items.compactMap { $0 }
        let payload: [String: Any] = [
            "ok": !anyFailed,
            "count": finalItems.count,
            "mode": cfg.mode,
            "results": finalItems,
        ]
        return CommandResult(data: payload, text: sections.joined(separator: "\n\n"), exitCode: anyFailed ? 1 : 0)
    }

    // MARK: - Run (1-shot inline DSL or JSON multi-step pipeline)

    private func cmdRun(_ args: [String]) throws -> CommandResult {
        var openUrl: String?
        var rawSteps: [String] = []
        var jsonSource: String?
        var observeExplicit: String?
        var autoClose = false
        var explicitTab: String?
        var isPrivate = false
        var mobile = false
        var stepTimeout: Double?
        var stopOnError = true
        var settleOpt: Bool?
        var outputMode = "compact"

        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--open":
                i += 1
                guard i < args.count else { throw GWebError.usage("--open requires a URL") }
                openUrl = args[i]
            case "-s", "--step":
                i += 1
                guard i < args.count else { throw GWebError.usage("\(a) requires a step string") }
                rawSteps.append(args[i])
            case "--json-steps", "--file":
                i += 1
                guard i < args.count else { throw GWebError.usage("\(a) requires a file path, '-', or inline JSON") }
                jsonSource = args[i]
            case "--observe", "-o":
                i += 1
                guard i < args.count else { throw GWebError.usage("\(a) requires diff|viewport|all|text|reader|audit|shot|capture|none") }
                observeExplicit = args[i]
            case "--close", "--auto-close": autoClose = true
            case "--tab":
                i += 1
                guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            case "--private": isPrivate = true
            case "--mobile": mobile = true
            case "--step-timeout":
                i += 1
                guard i < args.count else { throw GWebError.usage("--step-timeout requires seconds") }
                stepTimeout = try StepDSL.parseFiniteDouble(args[i], label: "--step-timeout")
            case "--continue-on-error": stopOnError = false
            case "--no-settle": settleOpt = false
            case "--settle": settleOpt = true
            case "--output":
                i += 1
                guard i < args.count else { throw GWebError.usage("--output requires compact|last|all|errors") }
                outputMode = args[i]
            default:
                if a.hasPrefix("-") {
                    throw GWebError.usage("run: unknown flag '\(a)'")
                }
                if openUrl == nil {
                    openUrl = a
                } else {
                    throw GWebError.usage("run: unexpected positional argument '\(a)' (pass steps with -s '...')")
                }
            }
            i += 1
        }

        var steps: [[String: Any]] = []
        var prependedOpen = false
        if let url = openUrl {
            var openStep: [String: Any] = ["do": "a.open", "url": url, "wait": true]
            if isPrivate { openStep["private"] = true }
            if mobile { openStep["mobile"] = true }
            steps.append(openStep)
            prependedOpen = true
        }

        if let src = jsonSource {
            let jsonText: String
            let trimmed = src.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "-" {
                jsonText = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
            } else if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
                jsonText = trimmed
            } else {
                let p = (src as NSString).expandingTildeInPath
                guard let s = try? String(contentsOfFile: p, encoding: .utf8) else {
                    throw GWebError.io("cannot read JSON steps file: \(p)")
                }
                jsonText = s
            }
            guard let data = jsonText.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) else {
                throw GWebError.usage("invalid JSON in \(src)")
            }
            if let arr = parsed as? [[String: Any]] {
                for raw in arr { steps.append(try StepDSL.normalizeJSONStep(raw)) }
            } else if let obj = parsed as? [String: Any], let arr = obj["steps"] as? [[String: Any]] {
                for raw in arr { steps.append(try StepDSL.normalizeJSONStep(raw)) }
                if observeExplicit == nil, let obs = obj["observe"] as? String {
                    observeExplicit = obs
                }
            } else {
                throw GWebError.usage("JSON steps must be an array of step objects or {\"steps\": [...]}")
            }
        }

        for raw in rawSteps {
            steps.append(try StepDSL.parse(raw))
        }

        guard !steps.isEmpty else {
            throw GWebError.usage("run requires a URL and/or at least one -s '<step>' or --file <json>")
        }

        let lastVerb = (steps.last?["do"] as? String) ?? ""
        let observe = observeExplicit ?? (StepDSL.observingVerbs.contains(lastVerb) ? "none" : "diff")

        var req: [String: Any] = [
            "do": "a.batch",
            "steps": steps,
            "stopOnError": stopOnError,
            "keepGoing": !stopOnError,
            "observe": observe,
        ]
        if let tid = resolveTabId(explicit: explicitTab), !prependedOpen {
            req["id"] = tid
        }
        if let s = settleOpt { req["settle"] = s }
        if let st = stepTimeout { req["stepSeconds"] = st }
        if autoClose { req["autoClose"] = true }

        let conn = makeConnection(keepAlive: true)
        defer { conn.closeSocket() }
        let reply = try conn.ask(req, timeout: effectiveTimeout(defaultVal: BenchSocket.batchTimeout), checkError: false)

        if let topErr = reply["error"] as? String, reply["results"] == nil {
            throw GWebError.refused(topErr)
        }

        let results = reply["results"] as? [[String: Any]] ?? []
        let openedId: String? = (reply["tab"] as? String) ?? (prependedOpen ? (results.first?["id"] as? String) : nil)

        // Legacy server compatibility: if server did not implement `autoClose` (older Search.app omits `"ok"`),
        // close the ephemeral tab we opened so zero tabs leak.
        if autoClose, let tid = openedId, reply["ok"] == nil {
            _ = try? conn.ask(["do": "a.close", "id": tid], timeout: 10.0, checkError: false)
        } else if !autoClose, let tid = openedId {
            state.tabId = tid
            saveState()
        }

        let stopped = reply["stopped"] as? Int
        let failed = (reply["ok"] as? Bool == false) || (stopped != nil)

        let text = renderBatchReply(
            steps: steps,
            results: results,
            reply: reply,
            outputMode: outputMode,
            keptTabId: autoClose ? nil : openedId
        )
        return CommandResult(data: reply, text: text, exitCode: failed ? 1 : 0)
    }

    private func renderBatchReply(
        steps: [[String: Any]],
        results: [[String: Any]],
        reply: [String: Any],
        outputMode: String,
        keptTabId: String?
    ) -> String {
        var lines: [String] = []
        if let tid = keptTabId, !tid.isEmpty {
            lines.append("tabId: \(tid)")
        }

        let count = results.count
        if outputMode == "last", let last = results.last {
            let verb = (count - 1 < steps.count ? (steps[count - 1]["do"] as? String) : nil) ?? ""
            lines.append(ReplyFormatter.formatAnswer(verb: verb, reply: last, compact: false))
        } else {
            for (idx, rep) in results.enumerated() {
                let verb = (idx < steps.count ? (steps[idx]["do"] as? String) : nil) ?? ""
                let shortVerb = verb.hasPrefix("a.") ? String(verb.dropFirst(2)) : verb
                let isErr = (rep["error"] != nil) && (rep["skipped"] as? Bool != true)
                if outputMode == "errors" && !isErr { continue }
                let useCompact = (outputMode == "compact" && idx != count - 1 && !isErr)
                let txt = ReplyFormatter.formatAnswer(verb: shortVerb, reply: rep, compact: useCompact)
                lines.append("\(idx + 1). \(shortVerb): \(txt)")
            }
            if outputMode == "errors" && lines.isEmpty {
                lines.append("ok (\(count) steps, 0 errors)")
            }
        }

        if let obs = reply["observation"] as? [String: Any] {
            let obsTxt = ReplyFormatter.formatObservation(obs)
            if !obsTxt.isEmpty {
                lines.append(obsTxt)
            }
        }
        if let stopped = reply["stopped"] as? Int {
            lines.append("stopped at step \(stopped + 1)/\(steps.count)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Stateful Session Commands

    private func cmdTabs(_ args: [String]) throws -> CommandResult {
        if !args.isEmpty { throw GWebError.usage("tabs takes no arguments") }
        let conn = makeConnection()
        let reply = try conn.ask(["do": "a.tabs"], timeout: effectiveTimeout())
        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: "tabs", reply: reply))
    }

    private func cmdOpen(_ args: [String]) throws -> CommandResult {
        var url = "about:blank"
        var hasUrl = false
        var isPrivate = false
        var mobile = false
        var show = false
        var wait = true
        var seconds: Double?
        var width: Double?
        var height: Double?

        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--private": isPrivate = true
            case "--mobile": mobile = true
            case "--show": show = true
            case "--no-wait": wait = false
            case "--seconds":
                i += 1; guard i < args.count else { throw GWebError.usage("--seconds requires a value") }
                seconds = try StepDSL.parseFiniteDouble(args[i], label: "--seconds")
            case "--width":
                i += 1; guard i < args.count else { throw GWebError.usage("--width requires a value") }
                width = try StepDSL.parseFiniteDouble(args[i], label: "--width")
            case "--height":
                i += 1; guard i < args.count else { throw GWebError.usage("--height requires a value") }
                height = try StepDSL.parseFiniteDouble(args[i], label: "--height")
            default:
                if a.hasPrefix("-") { throw GWebError.usage("open: unknown flag '\(a)'") }
                if !hasUrl { url = a; hasUrl = true }
                else { throw GWebError.usage("open: unexpected argument '\(a)'") }
            }
            i += 1
        }

        var req: [String: Any] = ["do": "a.open", "url": url, "wait": wait]
        if isPrivate { req["private"] = true }
        if mobile { req["mobile"] = true }
        if show { req["show"] = true }
        if let s = seconds { req["seconds"] = s }
        if let w = width, let h = height { req["width"] = w; req["height"] = h }

        let conn = makeConnection()
        let reply = try conn.ask(req, timeout: effectiveTimeout(defaultVal: (seconds ?? 20.0) + 15.0))
        if let tid = reply["id"] as? String {
            state.tabId = tid
            state.invalidateSnapshot(tabId: tid)
            saveState()
        }
        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: "open", reply: reply))
    }

    private func cmdClose(_ args: [String]) throws -> CommandResult {
        var explicitTab: String?
        var closeAll = false
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--tab" {
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            } else if a == "all" || a == "--all" {
                closeAll = true
            } else if a.hasPrefix("-") {
                throw GWebError.usage("close: unknown flag '\(a)'")
            } else if explicitTab == nil {
                explicitTab = a
            }
            i += 1
        }

        let conn = makeConnection(keepAlive: closeAll)
        defer { conn.closeSocket() }

        if closeAll {
            let tabsReply = try conn.ask(["do": "a.tabs"], timeout: effectiveTimeout())
            let tabs = tabsReply["tabs"] as? [[String: Any]] ?? []
            var closed: [String] = []
            for t in tabs where t["bench"] as? Bool == true {
                if let id = t["id"] as? String {
                    _ = try? conn.ask(["do": "a.close", "id": id], timeout: 10.0, checkError: false)
                    closed.append(id)
                    state.invalidateSnapshot(tabId: id)
                }
            }
            state.tabId = nil
            saveState()
            let txt = closed.isEmpty ? "no agent tabs to close" : "closed \(closed.count) tab(s): \(closed.joined(separator: ", "))"
            return CommandResult(data: ["closed": closed], text: txt)
        }

        guard let tid = resolveTabId(explicit: explicitTab) else {
            throw GWebError.refused("no active tab to close (pass an ID, 'all', or open a tab first)")
        }
        let reply = try conn.ask(["do": "a.close", "id": tid], timeout: effectiveTimeout())
        state.invalidateSnapshot(tabId: tid)
        if let cur = state.tabId, cur == tid || cur.hasPrefix(tid) || tid.hasPrefix(cur) {
            state.tabId = nil
        }
        saveState()
        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: "close", reply: reply))
    }

    private func cmdShow(_ args: [String]) throws -> CommandResult {
        var explicitTab: String?
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--tab" {
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            } else if a.hasPrefix("-") {
                throw GWebError.usage("show: unknown flag '\(a)'")
            } else if explicitTab == nil {
                explicitTab = a
            }
            i += 1
        }
        var req: [String: Any] = ["do": "a.show"]
        if let tid = resolveTabId(explicit: explicitTab) { req["id"] = tid }
        let conn = makeConnection()
        let reply = try conn.ask(req, timeout: effectiveTimeout())
        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: "show", reply: reply))
    }

    private func cmdResize(_ args: [String]) throws -> CommandResult {
        var explicitTab: String?
        var mobile: Bool?
        var nums: [Double] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--tab":
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            case "--mobile": mobile = true
            case "--desktop": mobile = false
            default:
                if a.hasPrefix("-") { throw GWebError.usage("resize: unknown flag '\(a)'") }
                nums.append(try StepDSL.parseFiniteDouble(a, label: "dimension"))
            }
            i += 1
        }
        guard nums.count == 2, nums[0] >= 1, nums[1] >= 1 else {
            throw GWebError.usage("resize requires <width> <height> (e.g. gweb resize 390 844 --mobile)")
        }
        var req: [String: Any] = ["do": "a.resize", "width": nums[0], "height": nums[1]]
        if let tid = resolveTabId(explicit: explicitTab) { req["id"] = tid }
        if let m = mobile { req["mobile"] = m }
        let conn = makeConnection()
        let reply = try conn.ask(req, timeout: effectiveTimeout())
        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: "resize", reply: reply))
    }

    private func cmdSnap(_ args: [String]) throws -> CommandResult {
        var explicitTab: String?
        var diff = false
        var all = false
        var coords = false
        var selector: String?
        var ref: String?
        var maxItems: Int?

        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--tab":
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            case "--diff": diff = true
            case "--all": all = true
            case "--coords": coords = true
            case "--selector", "--sel":
                i += 1; guard i < args.count else { throw GWebError.usage("\(a) requires a CSS selector") }
                selector = args[i]
            case "--ref":
                i += 1; guard i < args.count else { throw GWebError.usage("--ref requires an element ref") }
                ref = StepDSL.stripRefBrackets(args[i])
            case "--max":
                i += 1; guard i < args.count else { throw GWebError.usage("--max requires an integer") }
                maxItems = try StepDSL.parseInt(args[i], label: "--max", min: 1)
            default:
                throw GWebError.usage("snap: unknown argument '\(a)' (use --tab ID to select a tab)")
            }
            i += 1
        }

        var req: [String: Any] = ["do": "a.read"]
        if let tid = resolveTabId(explicit: explicitTab) { req["id"] = tid }
        if all {
            req["filter"] = "all"
        } else {
            req["viewportOnly"] = true
            if !coords { req["compact"] = true }
        }
        req["coords"] = coords
        if diff { req["diff"] = true }
        if let sel = selector { req["selector"] = sel }
        if let r = ref { req["ref"] = r }
        if let m = maxItems { req["max"] = m }

        let conn = makeConnection()
        var reply = try conn.ask(req, timeout: effectiveTimeout())
        let tabKey = (reply["tab"] as? String) ?? resolveTabId(explicit: explicitTab) ?? "__front__"

        // Fallback client-side diff if connected to an older Search.app that ignored `diff: true`.
        let serverDidDiff = (reply["unchanged"] != nil) || ((reply["page"] as? String)?.contains("\ndiff:") == true)
        if diff && !serverDidDiff && selector == nil && ref == nil, let page = reply["page"] as? String {
            let (_, rendered) = state.computeFallbackDiff(tabId: tabKey, pageText: page)
            reply["page"] = rendered
            saveState()
        } else if !diff && selector == nil && ref == nil, let page = reply["page"] as? String {
            _ = state.computeFallbackDiff(tabId: tabKey, pageText: page)
            saveState()
        }

        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: "read", reply: reply))
    }

    private func cmdDo(_ args: [String]) throws -> CommandResult {
        var explicitTab: String?
        var observe: String?
        var stepTokens: [String] = []

        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--tab" {
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            } else if a == "--observe" || a == "-o" {
                i += 1; guard i < args.count else { throw GWebError.usage("\(a) requires diff|viewport|all|text|reader|audit|shot|capture|none") }
                observe = args[i]
            } else {
                stepTokens.append(a)
            }
            i += 1
        }
        guard !stepTokens.isEmpty else {
            throw GWebError.usage("do requires a verb (click|fill|type|key|hover|focus|scroll|drag|nav|wait|sleep|upload|dialog)")
        }

        var req = try StepDSL.parseTokens(stepTokens)
        if let tid = resolveTabId(explicit: explicitTab) { req["id"] = tid }
        if let obs = observe { req["observe"] = obs }

        let verb = (req["do"] as? String) ?? ""
        if verb == "a.sleep", let secs = req["seconds"] as? Double {
            let clamped = max(0.0, min(30.0, secs))
            Thread.sleep(forTimeInterval: clamped)
            return CommandResult(data: ["ok": true, "slept": clamped], text: "slept \(clamped)s")
        }

        let conn = makeConnection()
        let reply = try conn.ask(req, timeout: effectiveTimeout())
        if verb == "a.navigate" || reply["navigated"] != nil {
            state.invalidateSnapshot(tabId: (reply["id"] as? String) ?? resolveTabId(explicit: explicitTab))
            saveState()
        }
        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: verb, reply: reply))
    }

    private func cmdCap(_ args: [String]) throws -> CommandResult {
        var explicitTab: String?
        var outPath: String?
        var som = false
        var scale = 0.5
        var quality = 0.7
        var webp = false
        var maxDim = 1280
        var ref: String?
        var selector: String?
        var regionNorm: [Double]?

        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--tab":
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            case "--som": som = true
            case "--no-som": som = false
            case "--scale":
                i += 1; guard i < args.count else { throw GWebError.usage("--scale requires a number") }
                scale = try StepDSL.parseFiniteDouble(args[i], label: "--scale")
            case "--quality":
                i += 1; guard i < args.count else { throw GWebError.usage("--quality requires a number") }
                quality = try StepDSL.parseFiniteDouble(args[i], label: "--quality")
            case "--webp": webp = true
            case "--max-dim":
                i += 1; guard i < args.count else { throw GWebError.usage("--max-dim requires an integer") }
                maxDim = try StepDSL.parseInt(args[i], label: "--max-dim", min: 64)
            case "--ref":
                i += 1; guard i < args.count else { throw GWebError.usage("--ref requires an element ref") }
                ref = StepDSL.stripRefBrackets(args[i])
            case "--selector", "--sel":
                i += 1; guard i < args.count else { throw GWebError.usage("\(a) requires a CSS selector") }
                selector = args[i]
            case "--region-norm":
                i += 1; guard i < args.count else { throw GWebError.usage("--region-norm requires x0,y0,x1,y1") }
                regionNorm = try StepDSL.parseQuad(args[i], label: "--region-norm")
            default:
                if a.hasPrefix("-") { throw GWebError.usage("cap: unknown flag '\(a)'") }
                if outPath == nil {
                    outPath = (a as NSString).expandingTildeInPath
                } else {
                    throw GWebError.usage("cap: unexpected argument '\(a)'")
                }
            }
            i += 1
        }

        let ext = webp ? "webp" : "jpg"
        let finalPath = outPath ?? "/tmp/gweb-cap-\(UUID().uuidString.lowercased().prefix(8)).\(ext)"

        var req: [String: Any] = [
            "do": som ? "a.capture" : "a.shot",
            "path": finalPath,
            "scale": scale,
            "quality": quality,
            "format": webp ? "webp" : "jpeg",
            "maxDim": maxDim,
        ]
        if som {
            req["annotate"] = true
            req["compact"] = true
        }
        if let tid = resolveTabId(explicit: explicitTab) { req["id"] = tid }
        if let r = ref { req["ref"] = r }
        if let s = selector { req["selector"] = s }
        if let rn = regionNorm { req["regionNorm"] = rn }

        let conn = makeConnection(keepAlive: true)
        defer { conn.closeSocket() }
        var reply = try conn.ask(req, timeout: effectiveTimeout(), checkError: false)

        // Legacy fallback when server lacks a.capture
        if som, let err = reply["error"] as? String, err.contains("a.capture") {
            var shotReq = req
            shotReq["do"] = "a.shot"
            let shot = try ensureShotSaved(try conn.ask(shotReq, timeout: effectiveTimeout()), desiredPath: finalPath)
            var readReq: [String: Any] = ["do": "a.read"]
            if let tid = resolveTabId(explicit: explicitTab) { readReq["id"] = tid }
            let read = try conn.ask(readReq, timeout: effectiveTimeout())
            reply = ["ok": true, "path": shot["path"] ?? finalPath, "width": shot["width"] ?? 0, "height": shot["height"] ?? 0, "page": read["page"] ?? ""]
        } else if let err = reply["error"] as? String {
            throw GWebError.refused(err)
        } else {
            reply = try ensureShotSaved(reply, desiredPath: finalPath)
        }

        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: som ? "capture" : "shot", reply: reply))
    }

    private func cmdEval(_ args: [String]) throws -> CommandResult {
        var explicitTab: String?
        var parts: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--tab" {
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            } else {
                parts.append(a)
            }
            i += 1
        }
        let code = parts.joined(separator: " ")
        guard !code.isEmpty else { throw GWebError.usage("eval requires JavaScript code") }
        var req: [String: Any] = ["do": "a.js", "code": code]
        if let tid = resolveTabId(explicit: explicitTab) { req["id"] = tid }
        let conn = makeConnection()
        let reply = try conn.ask(req, timeout: effectiveTimeout())
        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: "js", reply: reply))
    }

    private func cmdFind(_ args: [String]) throws -> CommandResult {
        var explicitTab: String?
        var maxItems: Int?
        var parts: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--tab" {
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            } else if a == "--max" {
                i += 1; guard i < args.count else { throw GWebError.usage("--max requires an integer") }
                maxItems = try StepDSL.parseInt(args[i], label: "--max", min: 1)
            } else {
                parts.append(a)
            }
            i += 1
        }
        let query = parts.joined(separator: " ")
        guard !query.isEmpty else { throw GWebError.usage("find requires a search query") }
        var req: [String: Any] = ["do": "a.find", "query": query]
        if let tid = resolveTabId(explicit: explicitTab) { req["id"] = tid }
        if let m = maxItems { req["max"] = m }
        let conn = makeConnection()
        let reply = try conn.ask(req, timeout: effectiveTimeout())
        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: "find", reply: reply))
    }

    private func cmdText(_ args: [String], forceReader: Bool) throws -> CommandResult {
        var explicitTab: String?
        var ref: String?
        var reader = forceReader
        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--tab":
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            case "--ref":
                i += 1; guard i < args.count else { throw GWebError.usage("--ref requires an element ref") }
                ref = StepDSL.stripRefBrackets(args[i])
            case "--reader": reader = true
            default:
                throw GWebError.usage("text: unknown argument '\(a)'")
            }
            i += 1
        }
        var req: [String: Any] = ["do": "a.text"]
        if let tid = resolveTabId(explicit: explicitTab) { req["id"] = tid }
        if let r = ref { req["ref"] = r }
        if reader { req["mode"] = "reader" }
        let conn = makeConnection()
        let reply = try conn.ask(req, timeout: effectiveTimeout())
        return CommandResult(data: reply, text: ReplyFormatter.formatAnswer(verb: "text", reply: reply))
    }

    private func cmdConsole(_ args: [String]) throws -> CommandResult {
        var explicitTab: String?
        var onlyErrors = false
        var pattern: String?
        var limit = 100
        var clear = false
        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--tab":
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            case "--errors": onlyErrors = true
            case "--clear": clear = true
            case "--pattern":
                i += 1; guard i < args.count else { throw GWebError.usage("--pattern requires a regex") }
                pattern = args[i]
            case "--limit":
                i += 1; guard i < args.count else { throw GWebError.usage("--limit requires an integer") }
                limit = try StepDSL.parseInt(args[i], label: "--limit", min: 1)
            default:
                throw GWebError.usage("console: unknown argument '\(a)'")
            }
            i += 1
        }
        var req: [String: Any] = ["do": "a.console", "clear": clear]
        if let tid = resolveTabId(explicit: explicitTab) { req["id"] = tid }
        let conn = makeConnection()
        let reply = try conn.ask(req, timeout: effectiveTimeout())
        let txt = ReplyFormatter.formatConsole(reply: reply, onlyErrors: onlyErrors, pattern: pattern, limit: limit)
        return CommandResult(data: reply, text: txt)
    }

    private func cmdNet(_ args: [String]) throws -> CommandResult {
        var explicitTab: String?
        var failedOnly = false
        var pattern: String?
        var limit = 100
        var clear = false
        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--tab":
                i += 1; guard i < args.count else { throw GWebError.usage("--tab requires a tab ID") }
                explicitTab = args[i]
            case "--failed": failedOnly = true
            case "--clear": clear = true
            case "--pattern":
                i += 1; guard i < args.count else { throw GWebError.usage("--pattern requires a regex") }
                pattern = args[i]
            case "--limit":
                i += 1; guard i < args.count else { throw GWebError.usage("--limit requires an integer") }
                limit = try StepDSL.parseInt(args[i], label: "--limit", min: 1)
            default:
                throw GWebError.usage("net: unknown argument '\(a)'")
            }
            i += 1
        }
        var req: [String: Any] = ["do": "a.network", "clear": clear]
        if let tid = resolveTabId(explicit: explicitTab) { req["id"] = tid }
        let conn = makeConnection()
        let reply = try conn.ask(req, timeout: effectiveTimeout())
        let txt = ReplyFormatter.formatNetwork(reply: reply, failedOnly: failedOnly, pattern: pattern, limit: limit)
        return CommandResult(data: reply, text: txt)
    }

    // MARK: - Pipe (persistent NDJSON stdin -> stdout bridge over 1 keepalive socket)

    private func cmdPipe(_ args: [String]) throws -> CommandResult {
        if !args.isEmpty { throw GWebError.usage("pipe takes no positional arguments (send NDJSON on stdin)") }
        let conn = makeConnection(keepAlive: true)
        defer { conn.closeSocket() }
        let timeout = effectiveTimeout(defaultVal: BenchSocket.batchTimeout)

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)

        func writeStdoutLine(_ obj: [String: Any]) {
            if let line = try? BenchConnection.encodeJSONLine(obj) {
                line.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var off = 0
                    while off < raw.count {
                        let n = Darwin.write(STDOUT_FILENO, base.advanced(by: off), raw.count - off)
                        if n > 0 { off += n }
                        else if n < 0 && errno == EINTR { continue }
                        else { break }
                    }
                }
            }
        }

        func handleLine(_ lineData: Data) {
            guard !lineData.isEmpty else { return }
            let trimmed = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { return }
            guard let rawObj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] else {
                writeStdoutLine(["error": "invalid JSON object on stdin"])
                return
            }
            do {
                let rep = try conn.ask(rawObj, timeout: timeout, checkError: false, injectKeepAlive: true)
                writeStdoutLine(rep)
            } catch let err as GWebError {
                writeStdoutLine(["error": err.message])
            } catch {
                writeStdoutLine(["error": error.localizedDescription])
            }
        }

        while true {
            let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[..<nl])
                    buffer.removeSubrange(...nl)
                    handleLine(line)
                }
            } else if n == 0 {
                if !buffer.isEmpty { handleLine(buffer) }
                break
            } else {
                if errno == EINTR { continue }
                throw GWebError.io("stdin read failed: \(BenchConnection.errnoString(errno))")
            }
        }
        return CommandResult(data: [:], text: "")
    }

    // MARK: - Doctor (instant diagnostics & latency check)

    private func cmdDoctor(_ args: [String]) throws -> CommandResult {
        if !args.isEmpty { throw GWebError.usage("doctor takes no arguments") }
        let exePath = Self.currentExecutablePath()
        let localBin = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/gweb")
        let installed = FileManager.default.fileExists(atPath: localBin)
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let localBinDir = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")
        let onPath = pathEnv.split(separator: ":").contains { String($0) == localBinDir }
        let sockExists = FileManager.default.fileExists(atPath: resolvedSocket)

        var report: [String: Any] = [
            "version": GWebInfo.version,
            "binary": exePath,
            "world": resolvedWorld ?? "default",
            "socket": resolvedSocket,
            "socket_exists": sockExists,
            "from": globals.fromTag,
            "installed_symlink": installed ? localBin : NSNull(),
            "local_bin_on_path": onPath,
        ]

        var lines: [String] = [
            "gweb \(GWebInfo.version)",
            "binary:  \(exePath)",
            "world:   \(resolvedWorld ?? "default (installed Search.app)")",
            "socket:  \(resolvedSocket) (\(sockExists ? "present" : "missing"))",
            "install: \(installed ? localBin : "not installed (run 'gweb install')")\(onPath ? "" : " [~/.local/bin not in PATH]")",
        ]

        var exitCode: Int32 = 0
        do {
            let connMs = try BenchConnection.probeConnectMs(path: resolvedSocket, world: resolvedWorld)
            let conn = makeConnection(keepAlive: true)
            defer { conn.closeSocket() }
            let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let tabsReply = try conn.ask(["do": "a.tabs"], timeout: 5.0)
            let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let rttMs = Double(t1 - t0) / 1_000_000.0
            let tabs = tabsReply["tabs"] as? [[String: Any]] ?? []
            let level = tabsReply["level"] as? String ?? "unknown"
            let keepAliveSupported = (tabsReply["req_id"] != nil)

            report["connected"] = true
            report["connect_ms"] = (connMs * 100).rounded() / 100
            report["tabs_rtt_ms"] = (rttMs * 100).rounded() / 100
            report["access_level"] = level
            report["visible_tabs"] = tabs.count
            report["keepalive_req_id"] = keepAliveSupported

            lines.append(String(format: "status:  OK (connect %.2f ms, a.tabs %.2f ms)", connMs, rttMs))
            lines.append("access:  \(level) (\(tabs.count) visible tab\(tabs.count == 1 ? "" : "s"))")
            lines.append("proto:   \(keepAliveSupported ? "v2 (keepalive + req_id)" : "v1 (legacy one-shot; upgrade Search.app for v2)")")
        } catch let err as GWebError {
            exitCode = 1
            report["connected"] = false
            report["error"] = err.message
            lines.append("status:  FAIL")
            lines.append("detail:  \(err.message)")
            switch err {
            case .sandboxBlocked:
                lines.append("fix:     Inside sandboxed hosts (Antigravity default shell), use the 'search' MCP tools (web_browse/web_run/web_inspect) or run outside sandbox.")
            case .socketUnavailable:
                lines.append("fix:     Open Search.app and enable Settings › General › Let AI agents use Search.")
            default:
                break
            }
        }

        return CommandResult(data: report, text: lines.joined(separator: "\n"), exitCode: exitCode)
    }

    // MARK: - Install (~/.local/bin/gweb symlink)

    private func cmdInstall(_ args: [String]) throws -> CommandResult {
        var targetDir = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")
        var force = false
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--dir" {
                i += 1; guard i < args.count else { throw GWebError.usage("--dir requires a directory path") }
                targetDir = (args[i] as NSString).expandingTildeInPath
            } else if a == "--force" || a == "-f" {
                force = true
            } else {
                throw GWebError.usage("install: unknown argument '\(a)'")
            }
            i += 1
        }

        let exePath = Self.currentExecutablePath()
        try FileManager.default.createDirectory(atPath: targetDir, withIntermediateDirectories: true)
        let linkPath = (targetDir as NSString).appendingPathComponent("gweb")

        var st = stat()
        if lstat(linkPath, &st) == 0 {
            let isLink = (st.st_mode & S_IFMT) == S_IFLNK
            if !isLink && !force {
                throw GWebError.io("\(linkPath) exists and is not a symlink (pass --force to replace)")
            }
            if Darwin.unlink(linkPath) != 0 {
                throw GWebError.io("cannot remove existing \(linkPath): \(BenchConnection.errnoString(errno))")
            }
        }
        guard Darwin.symlink(exePath, linkPath) == 0 else {
            throw GWebError.io("failed creating symlink \(linkPath) -> \(exePath): \(BenchConnection.errnoString(errno))")
        }

        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let onPath = pathEnv.split(separator: ":").contains { String($0) == targetDir }
        var text = "installed: \(linkPath) -> \(exePath)"
        if !onPath {
            text += "\nnote: add \(targetDir) to your PATH (e.g. export PATH=\"\(targetDir):$PATH\")"
        }
        return CommandResult(
            data: ["installed": linkPath, "target": exePath, "on_path": onPath],
            text: text
        )
    }

    static func currentExecutablePath() -> String {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buf = [CChar](repeating: 0, count: Int(size) + 1)
        if _NSGetExecutablePath(&buf, &size) == 0 {
            let raw = String(cString: buf)
            if let resolved = Darwin.realpath(raw, nil) {
                defer { free(resolved) }
                return String(cString: resolved)
            }
            return raw
        }
        let arg0 = CommandLine.arguments.first ?? "gweb"
        if let resolved = Darwin.realpath(arg0, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return arg0
    }
}
