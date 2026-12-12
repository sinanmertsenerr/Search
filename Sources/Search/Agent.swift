import AppKit
import Combine
import CoreText
import ImageIO
import UniformTypeIdentifiers
import WebKit

// Claude, in Search: what an assistant needs to use the browser the way a
// person does — read a page, point at what is on it, click, type, press keys,
// look — spoken over the bench's socket (see Bench.swift) by the MCP server
// in mcp/search_mcp.py. The verbs all start with "a.".
//
// Built for an assistant that pays for every round trip: a page is read once
// into a short list of what can be used on it, each thing with a ref that
// stays the same for the same element across reads; an action names a ref,
// not a selector that has to be guessed; a click or a key is a real event
// handed to the page's view, which a page can't tell from a hand's, where
// element.click() is ignored by half the sign-in forms around; a screenshot
// is a JPEG the size of the page's own CSS pixels, so a point on it is a
// point on the page; a click that loads a page answers once it has; and
// `a.batch` runs several steps in one request.
//
// And for building web pages with it: Claude's own tabs, and any page served
// from this Mac (localhost, *.local, *.test), keep their console, their
// errors and their requests from the first line of the page; a tab of
// Claude's can be any size, a phone's included; and nothing a page does can
// stop it — an alert, a confirm, a login prompt or a file chooser in a tab of
// Claude's is answered here instead of on a window nobody sees, where it
// would hold the page for good, and a pop-up it opens is Claude's too.
//
// The refs and the reading live in Search's own world (Web.world): the page
// sees none of it. Only what has to happen in the page's world does — its
// own JavaScript, and the console and requests, listened to there.
//
// How far it reaches is one setting, Settings › General › "Let Claude use
// Search" (see ClaudeAccess): off, and the socket is closed; "Its own tabs",
// the ones Claude opened (with the flask), in a store of their own signed in
// to nothing of yours and with no extension in them; "Signed in as you", the
// same tabs sharing your sign-ins; "Your tabs too", yours as well — the one
// in front by default — and the clipboard, but never a private tab, nor an
// extension's page (a password manager's vault is one), nor a file. Claude
// opens and goes to web pages only. What it is told on a page is a page's to
// say: nothing here lets a page reach Search's own world, where its handlers
// are.

@MainActor
extension Bench {
    /// How long a verb may take before the bench answers for it.
    static func agentPatience(_ verb: String, _ request: [String: Any]) -> Double? {
        switch verb {
        case "a.wait", "a.navigate", "a.open":
            return max(5, (request["seconds"] as? Double ?? 20)) + 5
        case "a.sleep":
            let s = max(0, min(30, request["seconds"] as? Double ?? 0))
            return s + 5
        case "a.gif":
            return 120
        case "a.batch":
            if let explicit = request["seconds"] as? Double, explicit > 0 {
                return max(30, min(600, explicit))
            }
            let stepCount = (request["steps"] as? [[String: Any]])?.count ?? 0
            let perStep = max(5, min(120, request["stepSeconds"] as? Double ?? 30))
            return max(170, min(600, Double(stepCount) * perStep + 20))
        default:
            guard verb.hasPrefix("a.") else { return nil }
            let waitMs = (request["waitMs"] as? Double) ?? Double(request["waitMs"] as? Int ?? 0)
            if waitMs > 0 { return max(30, waitMs / 1000.0 + 25) }
            return 30
        }
    }

    /// Normalizes a step verb inside `a.batch`: accepts `"cmd"` or `"do"`,
    /// with or without the `"a."` prefix (e.g. `"click"` -> `"a.click"`).
    static func batchStepVerb(_ step: [String: Any]) -> String {
        let raw = ((step["cmd"] as? String) ?? (step["do"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return "" }
        return raw.hasPrefix("a.") ? raw : "a.\(raw)"
    }

    /// Whether the AI agent may see and use a tab at all: one of its own, or at
    /// "Your tabs too" one of yours that isn't private — and only while it
    /// shows a web page.
    func visible(_ tab: Tab, in browser: Browser) -> Bool {
        guard tab.bench || (browser.prefs.claude >= .yours && !tab.shy) else { return false }
        return tab.address.map(Bench.web) ?? true
    }

    /// Only web pages: never an extension's page or a file.
    static func web(_ url: URL) -> Bool {
        ["http", "https", "about", "data", "blob"].contains(url.scheme?.lowercased() ?? "")
    }

    /// The tab a request is for. Named by the first characters of its id;
    /// unnamed, the one in front.
    private func agentTab(_ request: [String: Any], in browser: Browser) -> Tab? {
        guard let ref = (request["id"] as? String)?.lowercased(), !ref.isEmpty else {
            return browser.active.flatMap { visible($0, in: browser) ? $0 : nil }
        }
        return browser.tabs.first { $0.id.uuidString.lowercased().hasPrefix(ref) && visible($0, in: browser) }
    }

    /// Ready to be read or used: housed in a window BEFORE waking a sleeping
    /// tab (so `Tab.continueLoadAndVerify` sees `view.window != nil` immediately
    /// instead of deferring 20 ms), then engaged so WebKit runs at full speed.
    /// Returns true if a sleeping tab just began waking up.
    @discardableResult
    private func ready(_ tab: Tab) -> Bool {
        if tab.asleep { _ = tab.web }
        if tab.web.window == nil || Backstage.holds(tab.web) { house(tab, any: true) }
        let woke = tab.wake()
        engage(tab)
        return woke
    }

    /// Ensures `tab` is ready and, if it was asleep and just woke up, waits
    /// for its restored document to finish loading before running `then`.
    private func prepareReady(_ tab: Tab, ticket: Ticket, _ then: @escaping @MainActor () -> Void) {
        let woke = ready(tab)
        guard woke else { then(); return }
        wait(for: tab, until: Date().addingTimeInterval(15), ticket: ticket) { _ in
            guard !ticket.cancelled else { return }
            then()
        }
    }

    /// A page Claude works in, behaving as the one in front of you does.
    /// Off every screen, WebKit took it for covered and for unused: it ran
    /// no animation frame at all, its timers at most once a second, it had
    /// no focus, and a pointer moving over it set no hover — a menu that
    /// opens under the pointer never opened, a search box that waits for
    /// typing to pause answered a second late (measured: 0 frames and 1
    /// tick of a 10 ms timer a second, where a page on screen has 61 and 84).
    /// So WebKit is told not to go by what covers the window, and the room
    /// says it is key. A minute after Claude's last word the page is left to
    /// be throttled again, as every page nobody is looking at is.
    private func engage(_ tab: Tab) {
        let web = tab.web
        let alreadyEngaged = Agent.resting[tab.id] != nil
            && Agent.engaged[tab.id]?.web === web
            && Agent.engaged[tab.id]?.window === web.window
            && web.window != nil
        if !alreadyEngaged {
            Agent.visible(web, true)
            Agent.engaged[tab.id] = Agent.Engagement(web: web, window: web.window)
        }
        if let room = web.window as? Room, rooms[tab.id] === room {
            if room.firstResponder !== web { room.makeFirstResponder(web) }
            if !room.claimsKey {
                room.claimsKey = true
                // WebKit asks the window again on its word that it became key.
                NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: room)
            }
        }
        Agent.resting[tab.id]?.cancel()
        let rest = DispatchWorkItem { [weak self, weak tab] in
            guard let tab else { return }
            self?.disengage(tab)
        }
        Agent.resting[tab.id] = rest
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: rest)
    }

    private func disengage(_ tab: Tab) {
        Agent.resting[tab.id] = nil
        Agent.engaged[tab.id] = nil
        guard let web = tab.built else { return }
        if let room = rooms[tab.id], room.claimsKey {
            room.claimsKey = false
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: room)
        }
        // A page back on the stage is judged by what covers the window again.
        Agent.visible(web, false)
    }

    /// In the page's world or Search's, with what comes back as a dictionary.
    private func run(_ body: String, _ arguments: [String: Any], on tab: Tab, in world: WKContentWorld, _ then: @escaping (Result<[String: Any], Agent.Failure>) -> Void) {
        tab.web.callAsyncJavaScript(body, arguments: arguments, in: nil, in: world) { result in
            MainActor.assumeIsolated {
                switch result {
                case .success(let value): then(.success((value as? [String: Any]) ?? ["value": Bench.plain(value)]))
                case .failure(let error): then(.failure(Agent.Failure(said: Agent.said(error))))
                }
            }
        }
    }

    /// Executes an `Agent.page` operation in `Web.world` on either the main
    /// frame (`frame == nil`) or a cross-origin subframe. Warm frames invoke a
    /// tiny stub calling `window.__claude.run(op, args)`; cold frames (or a
    /// frame whose document reloaded silently) bootstrap `window.__claude` and
    /// invoke `run` in a single evaluation.
    private func runPage(_ verb: String, _ arguments: [String: Any], on tab: Tab, in frame: WKFrameInfo? = nil, _ then: @escaping (Result<[String: Any], Agent.Failure>) -> Void) {
        let web = tab.web
        let payload: [String: Any] = ["op": verb, "args": arguments]
        func bootstrap() {
            web.callAsyncJavaScript(Agent.page, arguments: payload, in: frame, in: Web.world) { result in
                MainActor.assumeIsolated {
                    switch result {
                    case .success(let value):
                        Agent.markWarm(tab: tab, frame: frame, web: web)
                        then(.success((value as? [String: Any]) ?? ["value": Bench.plain(value)]))
                    case .failure(let error):
                        then(.failure(Agent.Failure(said: Agent.said(error))))
                    }
                }
            }
        }
        guard Agent.isWarm(tab: tab, frame: frame, web: web) else {
            bootstrap()
            return
        }
        web.callAsyncJavaScript(Agent.pageFast, arguments: payload, in: frame, in: Web.world) { result in
            MainActor.assumeIsolated {
                switch result {
                case .success(let value):
                    if let dict = value as? [String: Any], dict[Agent.pageCold] as? Bool == true {
                        Agent.clearWarm(tab.id, frame: frame)
                        bootstrap()
                        return
                    }
                    then(.success((value as? [String: Any]) ?? ["value": Bench.plain(value)]))
                case .failure(let error):
                    then(.failure(Agent.Failure(said: Agent.said(error))))
                }
            }
        }
    }

    /// Search's side of the page (Agent.page) asked one thing.
    private func page(_ verb: String, _ request: [String: Any], on tab: Tab, _ then: @escaping (Result<[String: Any], Agent.Failure>) -> Void) {
        var arguments: [String: Any] = ["verb": verb]
        for key in [
            "filter", "ref", "query", "value", "dx", "dy", "x", "y", "max", "selector", "files",
            "toRef", "toX", "toY", "match", "role", "nth", "exact", "waitMs", "norm", "toNorm",
            "viewportOnly", "coords", "compact", "includeRects", "mode",
        ] {
            if let value = request[key] { arguments[key] = value }
        }
        // A ref from a frame of another site — f2.r7 — is that frame's r7:
        // the verb runs in the frame, and a place it answers with is turned
        // into the page's own coordinates, where the pointer goes.
        guard let ref = arguments["ref"] as? String, let far = Agent.far(ref) else {
            runPage(verb, arguments, on: tab, in: nil, then)
            return
        }
        arguments["ref"] = far.ref
        if let to = arguments["toRef"] as? String, let farTo = Agent.far(to), farTo.alias == far.alias { arguments["toRef"] = farTo.ref }
        Agent.frame(far.alias, of: tab) { [weak self] info in
            guard let self else { return }
            guard let info else { then(.failure(Agent.Failure(said: "frame \(far.alias) is gone — read the page again"))); return }
            self.runPage(verb, arguments, on: tab, in: info) { result in
                switch result {
                case .failure(let error): then(.failure(error))
                case .success(var out):
                    guard let x = out["x"] as? Double, let y = out["y"] as? Double else { then(.success(out)); return }
                    let size = CGSize(width: out["width"] as? Double ?? 0, height: out["height"] as? Double ?? 0)
                    Agent.onPage(CGRect(origin: CGPoint(x: x, y: y), size: size), from: info, in: tab.web) { place in
                        out["x"] = Double(place.minX)
                        out["y"] = Double(place.minY)
                        if size.width > 0 || size.height > 0 { out["width"] = Double(place.width); out["height"] = Double(place.height) }
                        then(.success(out))
                    }
                }
            }
        }
    }

    /// read and find, over the page and every frame from another site in
    /// it: each frame's lines follow the page's, their refs named after the
    /// frame (f2.r7) and their places in the page's coordinates.
    private func everywhere(_ verb: String, _ request: [String: Any], on tab: Tab, _ then: @escaping (Result<[String: Any], Agent.Failure>) -> Void) {
        page(verb, request, on: tab) { [weak self] main in
            guard let self else { return }
            guard case .success(var out) = main else { then(main); return }
            let hasFrames = (out.removeValue(forKey: "hasFrames") as? Bool) ?? true
            let hasRef = (request["ref"] as? String).map { !$0.isEmpty } ?? false
            let hasSelector = (request["selector"] as? String).map { !$0.isEmpty } ?? false
            guard out["error"] == nil, !hasRef, !hasSelector, hasFrames else { then(.success(out)); return }
            Agent.farFrames(of: tab) { frames in
                guard !frames.isEmpty else { then(.success(out)); return }
                var arguments: [String: Any] = ["verb": verb]
                for key in ["filter", "query", "max", "viewportOnly", "coords", "compact", "includeRects"] {
                    if let value = request[key] { arguments[key] = value }
                }
                var parts = Array(repeating: [String](), count: frames.count)
                var extraRects = Array(repeating: [[String: Any]](), count: frames.count)
                var left = frames.count
                @MainActor func finishFrame() {
                    left -= 1
                    guard left == 0 else { return }
                    if verb == "a.find" {
                        let found = (out["found"] as? [String] ?? []) + parts.flatMap { $0 }
                        out["found"] = Array(found.prefix(request["max"] as? Int ?? 20))
                    } else {
                        var text = out["page"] as? String ?? ""
                        for (n, frame) in frames.enumerated() where !parts[n].isEmpty {
                            text += "\n— in frame \(frame.alias) (\(frame.info.request.url?.absoluteString.prefix(80) ?? "")):\n" + parts[n].joined(separator: "\n")
                        }
                        out["page"] = text
                        let appendedRects = extraRects.flatMap { $0 }
                        if !appendedRects.isEmpty {
                            let existing = out["rects"] as? [[String: Any]] ?? []
                            out["rects"] = existing + appendedRects
                        }
                    }
                    then(.success(out))
                }
                for (index, frame) in frames.enumerated() {
                    self.runPage(verb, arguments, on: tab, in: frame.info) { result in
                        let got: [String: Any] = (try? result.get()) ?? [:]
                        let lines: [String] = {
                            if verb == "a.find" { return got["found"] as? [String] ?? [] }
                            return (got["page"] as? String ?? "").split(separator: "\n").dropFirst(2).map(String.init)
                        }()
                        let rawRects = got["rects"] as? [[String: Any]] ?? []
                        // Skip `_convertRect` IPC completely for empty/hidden cross-origin iframes.
                        guard !lines.isEmpty || !rawRects.isEmpty else {
                            finishFrame()
                            return
                        }
                        Agent.onPage(.zero, from: frame.info, in: tab.web) { origin in
                            let viewport = tab.web.bounds.size
                            parts[index] = lines.map { Agent.moved($0, to: frame.alias, by: origin.origin, within: viewport) }
                            if !rawRects.isEmpty {
                                extraRects[index] = rawRects.compactMap { item in
                                    guard let ref = item["ref"] as? String,
                                          let x = (item["x"] as? Double) ?? (item["x"] as? NSNumber)?.doubleValue,
                                          let y = (item["y"] as? Double) ?? (item["y"] as? NSNumber)?.doubleValue,
                                          let w = (item["w"] as? Double) ?? (item["w"] as? NSNumber)?.doubleValue,
                                          let h = (item["h"] as? Double) ?? (item["h"] as? NSNumber)?.doubleValue else { return nil }
                                    return [
                                        "ref": "\(frame.alias).\(ref)",
                                        "x": x + Double(origin.origin.x),
                                        "y": y + Double(origin.origin.y),
                                        "w": w,
                                        "h": h,
                                    ]
                                }
                            }
                            finishFrame()
                        }
                    }
                }
            }
        }
    }

    /// Reads the page (with optional `viewportOnly`, `coords`, `compact`,
    /// `diff`, `includeRects`) while fetching console/network error counts &
    /// WebMCP tools in parallel from `.page` world.
    private func readPage(_ request: [String: Any], on tab: Tab, ticket: Ticket, _ then: @escaping ([String: Any]) -> Void) {
        let compact = request["compact"] as? Bool == true
        let viewportOnly = (request["viewportOnly"] as? Bool) ?? (compact ? true : false)
        let coords = (request["coords"] as? Bool) ?? (compact ? false : true)
        let diff = request["diff"] as? Bool == true
        let filter = (request["filter"] as? String) ?? "interactive"
        let selector = (request["selector"] as? String) ?? ""
        var normReq = request
        normReq["viewportOnly"] = viewportOnly
        normReq["coords"] = coords

        var readResult: Result<[String: Any], Agent.Failure>?
        var statusResult: [String: Any]?
        var finished = false

        func combine() {
            guard !finished, !ticket.cancelled, let readResult, let statusResult else { return }
            finished = true
            switch readResult {
            case .failure(let error):
                then(["error": error.said])
            case .success(var out):
                if out["error"] != nil {
                    then(out)
                    return
                }
                out["tab"] = Bench.short(tab)
                out["errors"] = (statusResult["errors"] as? Int) ?? (statusResult["errors"] as? NSNumber)?.intValue ?? 0
                out["netFailed"] = (statusResult["netFailed"] as? Int) ?? (statusResult["netFailed"] as? NSNumber)?.intValue ?? 0
                out["dialogs"] = Agent.asked[tab.id]?.count ?? 0
                if let webmcp = statusResult["webmcp"] as? [String], !webmcp.isEmpty {
                    out["webmcp"] = webmcp
                }
                // A subtree is not a baseline for a full-page read.
                if let ref = request["ref"] as? String, !ref.isEmpty {
                    then(out)
                    return
                }
                Agent.applyDiff(
                    to: &out,
                    tab: tab,
                    filter: filter,
                    viewportOnly: viewportOnly,
                    selector: selector,
                    coords: coords,
                    maxItems: request["max"] as? Int,
                    diff: diff
                )
                then(out)
            }
        }

        everywhere("a.read", normReq, on: tab) { result in
            readResult = result
            combine()
        }
        run(Agent.pageStatus, [:], on: tab, in: .page) { result in
            switch result {
            case .success(let dict): statusResult = dict
            case .failure: statusResult = [:]
            }
            combine()
        }
    }

    func agent(_ verb: String, _ request: [String: Any], browser: Browser, ticket: Ticket, _ answer: @escaping ([String: Any]) -> Void) {
        let yours = browser.prefs.claude >= .yours
        let noTab: [String: Any] = ["error": yours
            ? "no tab “\(request["id"] as? String ?? "")” available to AI agents — see a.tabs (private tabs and extensions' pages are never exposed)"
            : "no tab — AI agents can use only tabs they opened; Settings › General › “Let AI agents use Search” set to “Your tabs too” enables your tabs"]
        let reply: (Result<[String: Any], Agent.Failure>) -> Void = { result in
            guard !ticket.cancelled else { return }
            switch result {
            case .success(let out): answer(out)
            case .failure(let error): answer(["error": error.said])
            }
        }

        switch verb {
        case "a.tabs":
            // Only what AI agents may use: below “Your tabs too”, your tabs'
            // addresses and titles are not exposed either.
            let seen = browser.tabs.filter { visible($0, in: browser) }
            answer(["tabs": seen.map(describe), "yours": yours, "level": browser.prefs.claude.title,
                    "others": browser.tabs.count - seen.count, "keysStopped": Agent.stopped])

        case "a.open":
            guard let url = (request["url"] as? String).flatMap(Address.url(from:)), Bench.web(url) else {
                answer(["error": "a.open needs a web address"])
                return
            }
            // As a phone from the first request: a site picks its markup by
            // the user agent it is sent. Private, in a store of its own that
            // starts empty and goes with the tab (see benchOpen).
            let tab = browser.benchOpen(url, userAgent: request["mobile"] as? Bool == true ? Agent.phone : nil,
                                        privately: request["private"] as? Bool == true)
            if let size = Agent.size(request) { Agent.sizes[tab.id] = size }
            if request["show"] as? Bool == true, yours { browser.select(tab) } else { house(tab) }
            engage(tab)
            if request["wait"] as? Bool == false {
                answer(describe(tab))
                return
            }
            // While a temporary browse tab is loading, the client has no ID
            // to close it with. Ticket.cancel also runs on successful replies.
            var handedOff = false
            if request["closeOnCancel"] as? Bool == true {
                ticket.onCancel { [weak self, weak browser, weak tab] in
                    guard !handedOff, let browser, let tab, tab.bench,
                          browser.tabs.contains(where: { $0 === tab }) else { return }
                    browser.close(tab)
                    self?.forget(tab)
                }
            }
            wait(for: tab, until: Date().addingTimeInterval(Agent.double(request["seconds"]) ?? 20), ticket: ticket) { [weak self] out in
                guard let self, !ticket.cancelled else { return }
                self.withObserve(request, tab: tab, browser: browser, ticket: ticket, self.decorated(out, tab)) { reply in
                    handedOff = true
                    answer(reply)
                }
            }

        case "a.show":
            guard yours else {
                answer(["error": "showing a tab takes your window — only with “Let AI agents use Search” set to “Your tabs too”"])
                return
            }
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            browser.select(tab)
            answer(describe(tab))

        case "a.close":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard tab.bench else { answer(["error": "AI agents can close only tabs they opened"]); return }
            browser.close(tab)
            forget(tab)
            answer(["closed": Bench.short(tab)])

        case "a.resize":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard tab.bench else {
                answer(["error": "only agent-opened tabs can be resized — yours follow your window; a.open creates a resizable tab (with mobile: true for phone UA)"])
                return
            }
            guard let size = Agent.size(request) else { answer(["error": "a.resize needs width and height, 200 to 4000"]); return }
            Agent.sizes[tab.id] = size
            var reload = false
            let asPhone = !(tab.web.customUserAgent ?? "").isEmpty
            if let mobile = request["mobile"] as? Bool, mobile != asPhone {
                tab.web.customUserAgent = mobile ? Agent.phone : nil
                reload = tab.address != nil && !tab.isBlank
            }
            if tab.id == browser.activeID, let stage = tab.web.superview {
                stage.needsLayout = true
                stage.layoutSubtreeIfNeeded()
            } else {
                tab.web.removeFromSuperview()
                Agent.engaged[tab.id] = nil
            }
            ready(tab)
            let front = tab.id == browser.activeID
            let told: () -> Void = {
                guard !ticket.cancelled else { return }
                tab.web.callAsyncJavaScript(Agent.laidOut, arguments: [:], in: nil, in: Web.world) { result in
                    MainActor.assumeIsolated {
                        guard !ticket.cancelled else { return }
                        let seen = ((try? result.get()) as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
                        var out: [String: Any] = ["ok": true, "width": Int(size.width), "height": Int(size.height),
                                                  "mobile": !(tab.web.customUserAgent ?? "").isEmpty, "front": front, "reloaded": reload]
                        if seen.count == 2 { out["page"] = seen }
                        answer(out)
                    }
                }
            }
            guard reload else { return told() }
            let limit = Date().addingTimeInterval(Agent.double(request["seconds"]) ?? 20)
            let mark = UUID().uuidString
            tab.web.evaluateJavaScript("window.__claudeOld = '\(mark)'", in: nil, in: Web.world) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !ticket.cancelled else { return }
                    Agent.clearWarm(tab.id)
                    Agent.clearDiffCache(tab.id)
                    tab.reload()
                    self.arrived(tab, unmarked: mark, within: 1.5, ticket: ticket) { [weak self] in
                        self?.wait(for: tab, until: limit, ticket: ticket) { _ in told() }
                    }
                }
            }

        case "a.navigate":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            ready(tab)
            let to = request["url"] as? String ?? ""
            var url: URL?
            if !["back", "forward", "reload", "hard", "empty"].contains(to) {
                guard let web = Address.url(from: to), Bench.web(web) else { answer(["error": "a.navigate needs a web address, back, forward, reload, hard or empty"]); return }
                url = web
            }
            // No-op history moves return promptly instead of spinning `arrived()`.
            if (to == "back" && !tab.web.canGoBack) || (to == "forward" && !tab.web.canGoForward) {
                withObserve(request, tab: tab, browser: browser, ticket: ticket, decorated(describe(tab), tab), answer)
                return
            }
            let shouldWait = request["wait"] as? Bool ?? true
            let currentURL = tab.web.url
            let isHashOnly: Bool = {
                guard let target = url, let current = currentURL,
                      !tab.loading, !tab.hollow, !tab.isBlank,
                      target.absoluteString.contains("#") else { return false }
                return Agent.sameDocument(current, target)
            }()
            if !shouldWait {
                if isHashOnly, let target = url {
                    tab.web.callAsyncJavaScript("location.href = target;", arguments: ["target": target.absoluteString], in: nil, in: Web.world) { _ in }
                    var out = describe(tab)
                    out["url"] = target.absoluteString
                    withObserve(request, tab: tab, browser: browser, ticket: ticket, decorated(out, tab), answer)
                    return
                }
                Agent.clearWarm(tab.id)
                Agent.clearDiffCache(tab.id)
                switch to {
                case "back": tab.back()
                case "forward": tab.forward()
                case "reload": tab.reload()
                case "hard": tab.hardReload()
                case "empty": tab.reloadEmptied()
                default: if let url { tab.go(to: url) }
                }
                answer(decorated(describe(tab), tab))
                return
            }
            let limit = Date().addingTimeInterval(Agent.double(request["seconds"]) ?? 20)
            let finishNav: ([String: Any]) -> Void = { [weak self] out in
                guard let self, !ticket.cancelled else { return }
                self.withObserve(request, tab: tab, browser: browser, ticket: ticket, self.decorated(out, tab), answer)
            }
            if isHashOnly, let target = url {
                tab.web.callAsyncJavaScript(Agent.hashNavigate, arguments: ["target": target.absoluteString], in: nil, in: Web.world) { [weak self] result in
                    MainActor.assumeIsolated {
                        guard let self, !ticket.cancelled else { return }
                        switch result {
                        case .success(let value):
                            if tab.loading || (tab.built?.isLoading ?? false) {
                                self.wait(for: tab, until: limit, ticket: ticket, finishNav)
                                return
                            }
                            var out = self.describe(tab)
                            if let resolved = (value as? [String: Any])?["url"] as? String, !resolved.isEmpty {
                                out["url"] = resolved
                            }
                            finishNav(out)
                        case .failure:
                            tab.go(to: target)
                            self.wait(for: tab, until: limit, ticket: ticket, finishNav)
                        }
                    }
                }
                return
            }
            let mark = UUID().uuidString
            let beforeURL = currentURL
            tab.web.evaluateJavaScript("window.__claudeOld = '\(mark)'", in: nil, in: Web.world) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !ticket.cancelled else { return }
                    let wasLoading = tab.loading || (tab.built?.isLoading ?? false)
                    Agent.clearWarm(tab.id)
                    Agent.clearDiffCache(tab.id)
                    switch to {
                    case "back": tab.back()
                    case "forward": tab.forward()
                    case "reload": tab.reload()
                    case "hard": tab.hardReload()
                    case "empty": tab.reloadEmptied()
                    default: if let url { tab.go(to: url) }
                    }
                    if !wasLoading && to != "hard" && to != "empty" && (tab.loading || (tab.built?.isLoading ?? false)) {
                        self.wait(for: tab, until: limit, ticket: ticket, finishNav)
                        return
                    }
                    self.arrived(tab, unmarked: mark, within: to == "empty" ? 5 : to == "hard" ? 3 : 1.5,
                                 movedFrom: (to == "back" || to == "forward") ? beforeURL : nil,
                                 ticket: ticket) { [weak self] in
                        self?.wait(for: tab, until: limit, ticket: ticket, finishNav)
                    }
                }
            }

        case "a.wait":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                let limit = Date().addingTimeInterval(Agent.double(request["seconds"]) ?? 10)
                let selector = request["selector"] as? String
                let text = request["text"] as? String
                let urlPattern = request["url"] as? String
                let gone = request["gone"] as? Bool == true
                let idle = request["idle"] as? Bool == true
                guard selector != nil || text != nil || urlPattern != nil || idle else {
                    self.wait(for: tab, until: limit, ticket: ticket) { [weak self] out in
                        guard let self, !ticket.cancelled else { return }
                        answer(self.decorated(out, tab))
                    }
                    return
                }
                if idle {
                    // Lazily install Agent.hook on user tabs so idle checks track real fetch/XHR activity.
                    var quiet: Date?
                    @MainActor func pollIdle() {
                        guard !ticket.cancelled else { return }
                        guard let web = tab.built else { answer(["error": "tab is gone"]); return }
                        web.callAsyncJavaScript(Agent.idle, arguments: [:], in: nil, in: .page) { result in
                            MainActor.assumeIsolated {
                                guard !ticket.cancelled else { return }
                                switch result {
                                case .success(let value) where (value as? [String: Any])?["idle"] as? Bool == true:
                                    // Idle is idle for half a second, not between two requests.
                                    if let since = quiet, Date().timeIntervalSince(since) >= 0.5 {
                                        var out: [String: Any] = ["ok": true, "idle": true]
                                        if let long = (value as? [String: Any])?["long"] as? Int, long > 0 { out["longRequests"] = long }
                                        answer(out)
                                        return
                                    }
                                    if quiet == nil { quiet = Date() }
                                default: quiet = nil
                                }
                                guard Date() < limit else { answer(["error": "the page kept loading or fetching for the whole wait", "timeout": true]); return }
                                let work = DispatchWorkItem { pollIdle() }
                                ticket.onCancel { work.cancel() }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
                            }
                        }
                    }
                    if let web = tab.built {
                        web.callAsyncJavaScript(Agent.ensureHook, arguments: [:], in: nil, in: .page) { _ in
                            MainActor.assumeIsolated { pollIdle() }
                        }
                    } else {
                        answer(["error": "tab is gone"])
                    }
                    return
                }
                let waitId = UUID().uuidString
                ticket.onCancel { [weak tab] in
                    guard let web = tab?.built else { return }
                    web.callAsyncJavaScript("if (window.__claudeCancelWait) window.__claudeCancelWait(id);", arguments: ["id": waitId], in: nil, in: Web.world) { _ in }
                }
                var checkedOnce = false
                @MainActor func watch() {
                    guard !ticket.cancelled else { return }
                    let remaining = limit.timeIntervalSinceNow
                    if checkedOnce && remaining <= 0 {
                        let msg = gone ? "still present after the wait" : (urlPattern != nil ? "URL did not match after the wait" : "not there after the wait")
                        answer(["error": msg, "timeout": true])
                        return
                    }
                    checkedOnce = true
                    // Fast Swift-side check for URL substring when no DOM predicate is combined.
                    if let urlPattern, selector == nil, text == nil, !gone,
                       let current = (tab.built?.url ?? tab.address)?.absoluteString,
                       current.contains(urlPattern) {
                        answer(["ok": true, "url": current])
                        return
                    }
                    guard let web = tab.built else {
                        answer(["error": "tab is gone"])
                        return
                    }
                    let sliceMs = remaining > 0 ? max(1, Int(min(remaining, 5.0) * 1000)) : 0
                    web.callAsyncJavaScript(
                        Agent.watchPresent,
                        arguments: [
                            "selector": selector ?? "",
                            "text": text ?? "",
                            "urlPattern": urlPattern ?? "",
                            "gone": gone,
                            "waitId": waitId,
                            "timeoutMs": sliceMs,
                        ],
                        in: nil,
                        in: Web.world
                    ) { result in
                        MainActor.assumeIsolated {
                            guard !ticket.cancelled else { return }
                            switch result {
                            case .success(let value):
                                if let dict = value as? [String: Any] {
                                    if dict["found"] as? Bool == true {
                                        var out: [String: Any] = ["ok": true]
                                        if let u = dict["url"] as? String { out["url"] = u }
                                        answer(out)
                                        return
                                    }
                                    if let err = dict["syntaxError"] as? String { answer(["error": err]); return }
                                } else if value as? Bool == true {
                                    answer(["ok": true])
                                    return
                                }
                                guard Date() < limit else {
                                    let msg = gone ? "still present after the wait" : (urlPattern != nil ? "URL did not match after the wait" : "not there after the wait")
                                    answer(["error": msg, "timeout": true])
                                    return
                                }
                                watch()
                            case .failure(let error):
                                let msg = Agent.said(error)
                                if msg.contains("SyntaxError") { answer(["error": msg]); return }
                                guard Date() < limit else {
                                    answer(["error": "not there after the wait", "timeout": true])
                                    return
                                }
                                let retry = DispatchWorkItem { watch() }
                                ticket.onCancel { retry.cancel() }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: retry)
                            }
                        }
                    }
                }
                watch()
            }

        case "a.sleep":
            let seconds = max(0, min(30, Agent.double(request["seconds"]) ?? 0))
            if seconds <= 0 {
                answer(["ok": true, "slept": 0.0])
                return
            }
            let work = DispatchWorkItem {
                guard !ticket.cancelled else { return }
                answer(["ok": true, "slept": seconds])
            }
            ticket.onCancel { work.cancel() }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)

        case "a.read":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                self.readPage(request, on: tab, ticket: ticket, answer)
            }

        case "a.find", "a.text", "a.fill", "a.scroll", "a.focus", "a.upload":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                (verb == "a.find" ? self.everywhere : self.page)(verb, request, tab) { result in
                    guard !ticket.cancelled else { return }
                    switch result {
                    case .failure(let error):
                        answer(["error": error.said])
                    case .success(var out):
                        if out["error"] == nil, verb == "a.text" {
                            out["tab"] = Bench.short(tab)
                            answer(out)
                            return
                        }
                        if out["error"] == nil, verb == "a.fill" || verb == "a.scroll" {
                            self.withObserve(request, tab: tab, browser: browser, ticket: ticket, out, answer)
                            return
                        }
                        answer(out)
                    }
                }
            }

        case "a.click", "a.hover":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                self.point(on: tab, request) { [weak self] spot, found in
                    guard let self, !ticket.cancelled else { return }
                    guard let spot else { answer(["error": found["error"] as? String ?? "nowhere to click"]); return }
                    if verb == "a.hover" {
                        self.mouse(tab.web, at: spot, kinds: [.mouseMoved], clicks: 1, mods: [])
                        Agent.afterMouse(tab.web) {
                            guard !ticket.cancelled else { return }
                            self.run(Agent.hoverCheck, ["x": found["x"] ?? 0, "y": found["y"] ?? 0], on: tab, in: .page) { result in
                                guard !ticket.cancelled else { return }
                                var out: [String: Any] = ["ok": true, "at": found["at"] ?? []]
                                if case .success(let seen) = result, seen["hovered"] as? Bool == false {
                                    out["note"] = "Search's window isn't in front, so this user tab can't be given CSS :hover — it heard the pointer's events; a menu that opens with CSS alone may stay shut (an agent-opened tab has no such limit)"
                                }
                                answer(out)
                            }
                        }
                        return
                    }
                    if let options = found["select"] as? [String] {
                        answer(["error": "that is a select — choose with a.fill (ref \(found["selectRef"] ?? "?")) and one of: " + options.joined(separator: " | ")])
                        return
                    }
                    let button = request["button"] as? String ?? "left"
                    let mods = Agent.flags(request["mods"])
                    if button == "right" {
                        self.run(Agent.contextMenu, ["x": found["x"] ?? 0, "y": found["y"] ?? 0], on: tab, in: .page) { _ in
                            guard !ticket.cancelled else { return }
                            self.withObserve(request, tab: tab, browser: browser, ticket: ticket, ["ok": true, "at": found["at"] ?? []], answer)
                        }
                        return
                    }
                    let count = button == "double" ? 2 : button == "triple" ? 3 : 1
                    let shouldSettle = request["settle"] as? Bool ?? true
                    let press = { (at: NSPoint, found: [String: Any]) in
                        guard !ticket.cancelled else { return }
                        for n in 1...count {
                            self.mouse(tab.web, at: at, kinds: [.leftMouseDown, .leftMouseUp], clicks: n, mods: mods)
                        }
                        var out: [String: Any] = ["ok": true, "at": found["at"] ?? []]
                        if let ref = found["ref"] as? String { out["ref"] = ref }
                        if let note = found["note"] as? String { out["note"] = note }
                        self.settled(tab, out, wait: shouldSettle, flushMouse: true, ticket: ticket) { [weak self] settledOut in
                            guard let self, !ticket.cancelled else { return }
                            self.withObserve(request, tab: tab, browser: browser, ticket: ticket, settledOut, answer)
                        }
                    }
                    self.mouse(tab.web, at: spot, kinds: [.mouseMoved], clicks: 1, mods: mods)
                    // Skip the expensive 2nd `a.point` + `afterMouse` round-trip unless `recheck: true` is explicitly requested.
                    let recheck = request["recheck"] as? Bool == true
                    guard recheck, (request["ref"] != nil || request["selector"] != nil || request["match"] != nil || request["role"] != nil) else {
                        press(spot, found)
                        return
                    }
                    Agent.afterMouse(tab.web) {
                        guard !ticket.cancelled else { return }
                        var recheckReq = request
                        recheckReq["waitMs"] = 0
                        self.point(on: tab, recheckReq) { again, refound in
                            guard !ticket.cancelled else { return }
                            guard let again else { press(spot, found); return }
                            if hypot(again.x - spot.x, again.y - spot.y) > 1 {
                                self.mouse(tab.web, at: again, kinds: [.mouseMoved], clicks: 1, mods: mods)
                            }
                            press(again, refound)
                        }
                    }
                }
            }

        case "a.drag":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                var to: [String: Any] = [:]
                if let ref = request["toRef"] { to["ref"] = ref }
                if let x = request["toX"], let y = request["toY"] { to["x"] = x; to["y"] = y }
                if let toNorm = request["toNorm"] { to["norm"] = toNorm }
                guard !to.isEmpty else { answer(["error": "a.drag needs where to: toRef, toNorm, or toX and toY"]); return }
                self.point(on: tab, request) { [weak self] start, from in
                    guard let self, !ticket.cancelled else { return }
                    guard let start else { answer(["error": from["error"] as? String ?? "nowhere to start"]); return }
                    self.point(on: tab, to) { end, onto in
                        guard !ticket.cancelled else { return }
                        guard let end else { answer(["error": onto["error"] as? String ?? "nowhere to drop"]); return }
                        let shouldSettle = request["settle"] as? Bool ?? true
                        if from["draggable"] as? Bool == true {
                            let arguments: [String: Any] = ["x": from["x"] ?? 0, "y": from["y"] ?? 0, "toX": onto["x"] ?? 0, "toY": onto["y"] ?? 0]
                            self.page("a.dnd", arguments, on: tab) { result in
                                guard !ticket.cancelled else { return }
                                if case .success(let out) = result { self.settled(tab, out, wait: shouldSettle, ticket: ticket, answer) } else { reply(result) }
                            }
                            return
                        }
                        let steps = 12
                        self.mouse(tab.web, at: start, kinds: [.mouseMoved, .leftMouseDown], clicks: 1, mods: [])
                        for n in 1...steps {
                            let t = CGFloat(n) / CGFloat(steps)
                            let spot = NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                            self.mouse(tab.web, at: spot, kinds: [.leftMouseDragged], clicks: 1, mods: [])
                        }
                        self.mouse(tab.web, at: end, kinds: [.leftMouseUp], clicks: 1, mods: [])
                        self.settled(tab, ["ok": true, "from": from["at"] ?? [], "to": onto["at"] ?? []], wait: shouldSettle, flushMouse: true, ticket: ticket, answer)
                    }
                }
            }

        case "a.type":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard let text = request["text"] as? String else { answer(["error": "a.type needs text"]); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                let keys = request["keys"] as? Bool == true
                let shouldSettle = request["settle"] as? Bool ?? true
                let go = { [weak self] (note: Any?) in
                    guard let self, !ticket.cancelled else { return }
                    self.typeText(text, into: tab.web, keys: keys, ticket: ticket) {
                        guard !ticket.cancelled else { return }
                        var out: [String: Any] = ["ok": true, "typed": text.count]
                        if let note { out["note"] = note }
                        self.settled(tab, out, wait: shouldSettle, ticket: ticket) { [weak self] settledOut in
                            guard let self, !ticket.cancelled else { return }
                            self.withObserve(request, tab: tab, browser: browser, ticket: ticket, settledOut, answer)
                        }
                    }
                }
                let hasTarget = request["ref"] != nil || request["selector"] != nil || request["match"] != nil
                    || request["role"] != nil || request["x"] != nil || request["norm"] != nil
                guard hasTarget else { go(nil); return }
                // Into a field: click first, then flush pending mouse events so focus lands before insertText.
                self.point(on: tab, request) { [weak self] spot, found in
                    guard let self, !ticket.cancelled else { return }
                    guard let spot else { answer(["error": found["error"] as? String ?? "no field"]); return }
                    if found["select"] != nil { answer(["error": "that is a select — choose with a.fill"]); return }
                    self.mouse(tab.web, at: spot, kinds: [.leftMouseDown, .leftMouseUp], clicks: 1, mods: [])
                    Agent.afterMouse(tab.web) {
                        guard !ticket.cancelled else { return }
                        go(found["note"] as? String)
                    }
                }
            }

        case "a.key":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard let keys = request["keys"] as? String, !keys.isEmpty else { answer(["error": "a.key needs keys, like “Enter” or “cmd+a Backspace”"]); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                let chords = keys.split(separator: " ").map(String.init).filter { !$0.isEmpty }
                let unknown = chords.filter { Agent.chord($0) == nil }
                guard unknown.isEmpty else { answer(["error": "unknown keys: " + unknown.joined(separator: ", ")]); return }
                let clipboard = chords.compactMap(Agent.chord).filter { $0.mods.contains(.command) && Agent.clipboard($0.ignoring) }
                guard clipboard.isEmpty || yours else {
                    answer(["error": "⌘C, ⌘X and ⌘V use your clipboard — only with “Let AI agents use Search” set to “Your tabs too”; type text with a.type instead"])
                    return
                }
                let times = max(1, min(100, request["repeat"] as? Int ?? 1))
                let shouldSettle = request["settle"] as? Bool ?? true
                let expanded = Array(repeating: chords, count: times).flatMap { $0 }
                let runKeys: () -> Void = {
                    guard !ticket.cancelled else { return }
                    self.pressAll(expanded, on: tab.web, ticket: ticket) {
                        guard !ticket.cancelled else { return }
                        self.settled(tab, ["ok": true], wait: shouldSettle, ticket: ticket) { [weak self] settledOut in
                            guard let self, !ticket.cancelled else { return }
                            self.withObserve(request, tab: tab, browser: browser, ticket: ticket, settledOut, answer)
                        }
                    }
                }
                // Only check for focused <select> if one of the chords could actually open its AppKit popup menu.
                let selectTriggers: Set<String> = ["space", "enter", "return", "arrowup", "arrowdown", "up", "down"]
                guard chords.contains(where: { selectTriggers.contains($0.lowercased()) }) else {
                    runKeys()
                    return
                }
                self.page("a.active", [:], on: tab) { focused in
                    guard !ticket.cancelled else { return }
                    if case .success(let out) = focused, out["select"] as? Bool == true {
                        answer(["error": "a select has the focus — choose with a.fill (ref \(out["ref"] ?? "?"))"])
                        return
                    }
                    runKeys()
                }
            }

        case "a.shot":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                let quality = Agent.double(request["quality"]) ?? 0.6
                let scale = max(0.1, min(1, Agent.double(request["scale"]) ?? 1))
                let format = (request["format"] as? String)?.lowercased() ?? "jpeg"
                let maxDim = (request["maxDim"] as? Int) ?? (request["maxDim"] as? NSNumber)?.intValue
                let path = request["path"] as? String
                let annotate = request["annotate"] as? Bool == true

                let captureRect: (CGRect?, Double) -> Void = { rect, density in
                    guard !ticket.cancelled else { return }
                    guard annotate else {
                        self.picture(tab.web, of: rect, quality: quality, density: density, format: format, maxDim: maxDim, path: path, marks: [], ticket: ticket, answer)
                        return
                    }
                    self.everywhere("a.read", ["viewportOnly": true, "coords": false, "includeRects": true], on: tab) { result in
                        guard !ticket.cancelled else { return }
                        let marks = (try? result.get()).map { Agent.parseMarks($0["rects"]) } ?? []
                        self.picture(tab.web, of: rect, quality: quality, density: density, format: format, maxDim: maxDim, path: path, marks: marks, ticket: ticket, answer)
                    }
                }

                if let rn = Agent.doubles(request["regionNorm"]), rn.count == 4 {
                    let web = tab.web
                    let zoom = Double(web.pageZoom * web.magnification)
                    let vw = Double(web.bounds.width) / max(0.01, zoom)
                    let vh = Double(web.bounds.height) / max(0.01, zoom)
                    let x0 = max(0, min(1000, rn[0])) / 1000.0 * vw
                    let y0 = max(0, min(1000, rn[1])) / 1000.0 * vh
                    let x1 = max(0, min(1000, rn[2])) / 1000.0 * vw
                    let y1 = max(0, min(1000, rn[3])) / 1000.0 * vh
                    let rect = CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
                    captureRect(rect, 2 * scale)
                    return
                }
                if let x = Agent.double(request["x"]), let y = Agent.double(request["y"]),
                   let w = Agent.double(request["w"]), let h = Agent.double(request["h"]) {
                    captureRect(CGRect(x: x, y: y, width: w, height: h), 2 * scale)
                    return
                }
                let hasElement = request["ref"] != nil || request["selector"] != nil || request["match"] != nil || request["role"] != nil
                guard hasElement else {
                    captureRect(nil, scale)
                    return
                }
                self.page("a.rect", request, on: tab) { result in
                    guard !ticket.cancelled else { return }
                    switch result {
                    case .success(let out):
                        guard let x = Agent.double(out["x"]), let y = Agent.double(out["y"]),
                              let w = Agent.double(out["width"]), let h = Agent.double(out["height"])
                        else { answer(["error": "no picture of that"]); return }
                        captureRect(CGRect(x: x, y: y, width: w, height: h), scale)
                    case .failure(let error): answer(["error": error.said])
                    }
                }
            }

        case "a.capture":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                let annotate = request["annotate"] as? Bool ?? true
                let scale = max(0.1, min(1, Agent.double(request["scale"]) ?? 0.5))
                let quality = Agent.double(request["quality"]) ?? 0.7
                let maxDim = (request["maxDim"] as? Int) ?? (request["maxDim"] as? NSNumber)?.intValue ?? 1280
                let viewportOnly = request["viewportOnly"] as? Bool ?? true
                let coords = request["coords"] as? Bool ?? false
                let format = (request["format"] as? String)?.lowercased() ?? "jpeg"
                let path = request["path"] as? String

                var readReq: [String: Any] = [
                    "viewportOnly": viewportOnly,
                    "coords": coords,
                    "includeRects": annotate,
                ]
                for key in ["filter", "selector", "max", "diff"] {
                    if let v = request[key] { readReq[key] = v }
                }
                self.readPage(readReq, on: tab, ticket: ticket) { [weak self] readOut in
                    guard let self, !ticket.cancelled else { return }
                    if readOut["error"] != nil { answer(readOut); return }
                    var merged = readOut
                    let rawRects = merged.removeValue(forKey: "rects")
                    let marks = annotate ? Agent.parseMarks(rawRects) : []
                    self.picture(tab.web, of: nil, quality: quality, density: scale, format: format, maxDim: maxDim, path: path, marks: marks, ticket: ticket) { shotOut in
                        guard !ticket.cancelled else { return }
                        if shotOut["error"] != nil { answer(shotOut); return }
                        for (k, v) in shotOut { merged[k] = v }
                        answer(merged)
                    }
                }
            }

        case "a.js":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard let code = request["code"] as? String else { answer(["error": "a.js needs code"]); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                let caught = "} catch (e) { return { \(Agent.threw): String(e && e.stack ? e.name + ': ' + e.message : e) }; }"
                var ways: [String] = []
                if request["raw"] as? Bool == true {
                    ways = ["try {\n" + code + "\n" + caught, code]
                } else {
                    let exprWay = "try { return await (\n" + code + "\n);\n" + caught
                    let bodyWay = "try {\n" + code + "\n" + caught
                    let stmtWays = Agent.lastStatements(of: code).map { head, last in
                        "try {\n" + head + "\nreturn await (\n" + last + "\n);\n" + caught
                    }
                    let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                    let firstWord = String(trimmed.prefix { $0.isLetter })
                    let statementStarts: Set<String> = ["const", "let", "var", "if", "for", "while", "do", "switch", "try", "return", "throw", "function", "class"]
                    let hasExplicitReturn = code.range(of: #"\breturn\b"#, options: .regularExpression) != nil
                    if hasExplicitReturn && stmtWays.isEmpty {
                        ways.append(bodyWay)
                        ways.append(exprWay)
                        ways.append(code)
                    } else if statementStarts.contains(firstWord) {
                        ways.append(contentsOf: stmtWays)
                        ways.append(bodyWay)
                        ways.append(exprWay)
                        ways.append(code)
                    } else {
                        ways.append(exprWay)
                        ways.append(contentsOf: stmtWays)
                        ways.append(bodyWay)
                        ways.append(code)
                    }
                }
                @MainActor func attempt(_ index: Int) {
                    guard !ticket.cancelled else { return }
                    tab.web.callAsyncJavaScript(ways[index], arguments: [:], in: nil, in: .page) { [weak self] result in
                        MainActor.assumeIsolated {
                            guard !ticket.cancelled else { return }
                            switch result {
                            case .success(let value):
                                if let thrown = (value as? [String: Any])?[Agent.threw] { answer(["error": thrown]); return }
                                answer(self?.decorated(["value": Bench.plain(value)], tab) ?? [:])
                            case .failure(let error):
                                guard index + 1 < ways.count else { answer(["error": Agent.said(error)]); return }
                                if (error as? WKError)?.code == .javaScriptResultTypeIsUnsupported {
                                    answer(["error": "the code ran, but its value can't be returned (a DOM node, a function, a window…) — return something plain, e.g. el.outerHTML or el.textContent"])
                                    return
                                }
                                // Only retry alternate wrapper when WebKit rejected the syntax before execution.
                                let msg = Agent.said(error)
                                let isSyntax = msg.contains("SyntaxError") || msg.contains("Unexpected") || msg.contains("Invalid")
                                guard isSyntax else { answer(["error": msg]); return }
                                attempt(index + 1)
                            }
                        }
                    }
                }
                attempt(0)
            }

        case "a.gif":
            guard let rawFrames = request["frames"] as? [[String: Any]], !rawFrames.isEmpty else { answer(["error": "a.gif needs frames"]); return }
            let rawOptions = request["options"] as? [String: Any] ?? [:]
            let parsedFrames: [Agent.GIFFrame] = rawFrames.compactMap { frame in
                guard let jpeg = frame["jpeg"] as? String else { return nil }
                return Agent.GIFFrame(
                    jpegBase64: jpeg,
                    pageWidth: Agent.double(frame["pageWidth"]),
                    click: Agent.doubles(frame["click"]),
                    drag: Agent.doubles(frame["drag"]),
                    label: frame["label"] as? String
                )
            }
            guard !parsedFrames.isEmpty else { answer(["error": "the GIF couldn't be written: no frame could be read"]); return }
            let parsedOptions = Agent.GIFOptions(
                showClickIndicators: rawOptions["showClickIndicators"] as? Bool ?? true,
                showDragPaths: rawOptions["showDragPaths"] as? Bool ?? true,
                showActionLabels: rawOptions["showActionLabels"] as? Bool ?? true,
                showProgressBar: rawOptions["showProgressBar"] as? Bool ?? true
            )
            var name = ((request["name"] as? String).map { ($0 as NSString).lastPathComponent } ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || name.hasPrefix(".") { name = "recording-\(Int(Date().timeIntervalSince1970)).gif" }
            if !name.lowercased().hasSuffix(".gif") { name += ".gif" }
            let folder = browser.prefs.downloads
            var file = folder.appendingPathComponent(name)
            let stem = (name as NSString).deletingPathExtension
            var n = 2
            while FileManager.default.fileExists(atPath: file.path) || Agent.pendingGIFPaths.contains(file.path) {
                file = folder.appendingPathComponent("\(stem) \(n).gif")
                n += 1
            }
            let targetFile = file
            let frameCount = rawFrames.count
            Agent.pendingGIFPaths.insert(targetFile.path)
            Task { @MainActor in
                defer { Agent.pendingGIFPaths.remove(targetFile.path) }
                let encodeTask = Task.detached(priority: .userInitiated) { () -> Result<Int, Error> in
                    do {
                        return .success(try Agent.encodeGIF(parsedFrames, options: parsedOptions, to: targetFile))
                    } catch {
                        return .failure(error)
                    }
                }
                ticket.onCancel { encodeTask.cancel() }
                let outcome = await encodeTask.value
                guard !ticket.cancelled else { return }
                switch outcome {
                case .success(let size):
                    answer(["path": targetFile.path, "frames": frameCount, "bytes": size])
                case .failure(let error):
                    answer(["error": "the GIF couldn't be written: \(error.localizedDescription)"])
                }
            }

        case "a.console":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                self.run(Agent.console, ["clear": request["clear"] as? Bool ?? false], on: tab, in: .page, reply)
            }

        case "a.network":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            prepareReady(tab, ticket: ticket) { [weak self] in
                guard let self, !ticket.cancelled else { return }
                self.run(Agent.network, ["clear": request["clear"] as? Bool ?? false], on: tab, in: .page, reply)
            }

        case "a.dialog":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard tab.bench else { answer(["error": "a dialog in your tab is yours to answer, on your screen"]); return }
            Agent.next[tab.id] = Agent.Answer(accept: request["accept"] as? Bool ?? true, text: request["text"] as? String)
            answer(["ok": true])

        case "a.dialogs":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            answer(["dialogs": Agent.asked.removeValue(forKey: tab.id) ?? []])

        case "a.batch":
            guard let steps = request["steps"] as? [[String: Any]], !steps.isEmpty else { answer(["error": "a.batch needs steps"]); return }
            var results: [[String: Any]] = []
            var defaultId: String? = (request["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            var closedExplicitly = false
            var openedBenchIds: [String] = []
            let batchSettle = request["settle"] as? Bool
            let stepSeconds = max(1, min(120, Agent.double(request["stepSeconds"]) ?? 30))
            let stopOnError: Bool = {
                if let s = request["stopOnError"] as? Bool { return s }
                return request["keepGoing"] as? Bool != true
            }()
            let autoClose = request["autoClose"] as? Bool == true
            let observeMode = (request["observe"] as? String)?.lowercased() ?? "none"
            let actionVerbs: Set<String> = ["a.click", "a.fill", "a.type", "a.hover", "a.focus", "a.scroll", "a.upload"]
            let settleVerbs: Set<String> = ["a.click", "a.drag", "a.type", "a.key"]

            func closeOpenedBenchTabs() {
                guard autoClose else { return }
                for id in openedBenchIds {
                    let lowered = id.lowercased()
                    if let t = browser.tabs.first(where: { $0.bench && $0.id.uuidString.lowercased().hasPrefix(lowered) }) {
                        browser.close(t)
                        forget(t)
                    }
                }
                openedBenchIds.removeAll()
            }

            func finishBatch(ok: Bool, stopped: Int?, error: String?) {
                guard !ticket.cancelled else { closeOpenedBenchTabs(); return }
                var replyOut: [String: Any] = ["ok": ok, "results": results]
                if let defaultId { replyOut["tab"] = defaultId }
                if let stopped { replyOut["stopped"] = stopped }
                if let error { replyOut["error"] = error }

                let shouldObserve = ok && !closedExplicitly && !observeMode.isEmpty && observeMode != "none"
                if shouldObserve, let tab = agentTab(["id": defaultId ?? ""], in: browser) {
                    withObserve(request, tab: tab, browser: browser, ticket: ticket, replyOut) { finalOut in
                        closeOpenedBenchTabs()
                        answer(finalOut)
                    }
                } else {
                    closeOpenedBenchTabs()
                    answer(replyOut)
                }
            }

            func next(_ index: Int, anyFailed: Bool, firstError: String?) {
                guard !ticket.cancelled else { closeOpenedBenchTabs(); return }
                guard index < steps.count else {
                    finishBatch(ok: !anyFailed, stopped: nil, error: firstError)
                    return
                }
                var step = steps[index]
                if step["id"] == nil, let id = defaultId { step["id"] = id }
                let name = Bench.batchStepVerb(step)
                let optional = step["optional"] as? Bool == true
                guard name.hasPrefix("a."), name != "a.batch" else {
                    let err = "not a step: \(name)"
                    if optional {
                        results.append(["ok": false, "skipped": true, "error": err])
                        next(index + 1, anyFailed: anyFailed, firstError: firstError)
                        return
                    }
                    results.append(["error": err])
                    finishBatch(ok: false, stopped: index, error: err)
                    return
                }
                // Actionability auto-wait defaults inside a.batch: 1000 ms for selector/match unless optional: true (0 ms).
                if step["waitMs"] == nil, actionVerbs.contains(name) {
                    let usesLocator = step["selector"] != nil || step["match"] != nil || step["role"] != nil
                    if usesLocator { step["waitMs"] = optional ? 0 : 1000 }
                }
                // Smart settle default inside a.batch: false for intermediate steps, true for the final action step
                // (including the last action immediately before trailing `a.close` step(s)).
                if step["settle"] == nil, settleVerbs.contains(name) {
                    if let batchSettle {
                        step["settle"] = batchSettle
                    } else {
                        let onlyCloseFollows = (index + 1..<steps.count).allSatisfy { Bench.batchStepVerb(steps[$0]) == "a.close" }
                        step["settle"] = (index == steps.count - 1) || onlyCloseFollows
                    }
                }

                // Per-step child ticket with bounded stepSeconds timeout so one hung step cannot stall 170s.
                let stepTicket = Ticket()
                ticket.onCancel { stepTicket.cancel() }
                var stepDone = false
                let perStepLimit = max(stepSeconds, (Bench.agentPatience(name, step) ?? stepSeconds))
                let effectiveTimeout = (name == "a.wait" || name == "a.navigate" || name == "a.open" || name == "a.sleep")
                    ? min(perStepLimit, max(stepSeconds, (Agent.double(step["seconds"]) ?? 20) + 5))
                    : stepSeconds
                let stepTimer = DispatchWorkItem {
                    guard !stepDone, !ticket.cancelled else { return }
                    stepDone = true
                    stepTicket.cancel()
                    let err = "step \(index) (\(name)) timed out after \(Int(effectiveTimeout)) s"
                    if optional {
                        results.append(["ok": false, "skipped": true, "error": err])
                        next(index + 1, anyFailed: anyFailed, firstError: firstError)
                        return
                    }
                    results.append(["error": err, "timeout": true])
                    if stopOnError {
                        finishBatch(ok: false, stopped: index, error: err)
                    } else {
                        next(index + 1, anyFailed: true, firstError: firstError ?? err)
                    }
                }
                stepTicket.onCancel { stepTimer.cancel() }
                DispatchQueue.main.asyncAfter(deadline: .now() + effectiveTimeout, execute: stepTimer)

                agent(name, step, browser: browser, ticket: stepTicket) { out in
                    guard !stepDone else { return }
                    stepDone = true
                    stepTicket.cancel()
                    guard !ticket.cancelled else { closeOpenedBenchTabs(); return }

                    if let err = out["error"] as? String {
                        if optional {
                            results.append(["ok": false, "skipped": true, "error": err])
                            next(index + 1, anyFailed: anyFailed, firstError: firstError)
                            return
                        }
                        results.append(out)
                        if stopOnError {
                            finishBatch(ok: false, stopped: index, error: err)
                            return
                        }
                        next(index + 1, anyFailed: true, firstError: firstError ?? err)
                        return
                    }

                    results.append(out)
                    if name == "a.open", let openedId = out["id"] as? String, !openedId.isEmpty {
                        defaultId = openedId
                        closedExplicitly = false
                        openedBenchIds.append(openedId)
                    } else if name == "a.close", let closed = (out["closed"] as? String)?.lowercased() {
                        if let current = defaultId?.lowercased() {
                            if closed.hasPrefix(current) || current.hasPrefix(closed) {
                                defaultId = nil
                                closedExplicitly = true
                            }
                        } else {
                            closedExplicitly = true
                        }
                    } else if let popups = out["opened"] as? [String], let firstPopup = popups.first, !firstPopup.isEmpty {
                        if step["followPopup"] as? Bool == true {
                            defaultId = firstPopup
                            closedExplicitly = false
                        }
                        openedBenchIds.append(contentsOf: popups)
                    }
                    next(index + 1, anyFailed: anyFailed, firstError: firstError)
                }
            }
            next(0, anyFailed: false, firstError: nil)

        default:
            answer(["error": "unknown command “\(verb)”", "commands": [
                "a.tabs", "a.open", "a.show", "a.close", "a.resize", "a.navigate", "a.wait", "a.sleep", "a.read", "a.find",
                "a.text", "a.click", "a.hover", "a.drag", "a.type", "a.key", "a.fill", "a.upload", "a.scroll", "a.focus",
                "a.shot", "a.capture", "a.js", "a.gif", "a.console", "a.network", "a.dialog", "a.dialogs", "a.batch",
            ]])
        }
    }

    /// Fuses a post-action observation (`diff`, `viewport`, `all`, `text`,
    /// `reader`, `audit`, `shot`, `capture`) into `out["observation"]` so an
    /// LLM does not spend a second thinking turn just to inspect the result.
    private func withObserve(
        _ request: [String: Any],
        tab: Tab,
        browser: Browser,
        ticket: Ticket,
        _ out: [String: Any],
        _ answer: @escaping ([String: Any]) -> Void
    ) {
        guard out["error"] == nil, !ticket.cancelled else { answer(out); return }
        let mode = (request["observe"] as? String)?.trimmingCharacters(in: .whitespaces).lowercased() ?? "none"
        guard !mode.isEmpty, mode != "none" else { answer(out); return }
        let attach: ([String: Any]) -> Void = { obs in
            guard !ticket.cancelled else { return }
            var merged = out
            merged["observation"] = obs
            answer(merged)
        }
        let id = Bench.short(tab)
        switch mode {
        case "diff":
            readPage(["id": id, "compact": true, "diff": true], on: tab, ticket: ticket, attach)
        case "viewport":
            readPage(["id": id, "viewportOnly": true, "coords": false], on: tab, ticket: ticket, attach)
        case "all":
            readPage(["id": id, "filter": "all"], on: tab, ticket: ticket, attach)
        case "text":
            agent("a.text", ["id": id, "mode": "text"], browser: browser, ticket: ticket, attach)
        case "reader":
            agent("a.text", ["id": id, "mode": "reader"], browser: browser, ticket: ticket, attach)
        case "shot":
            var req: [String: Any] = ["id": id, "scale": 0.5, "quality": 0.7, "maxDim": 1280]
            if let path = request["observePath"] as? String { req["path"] = path }
            if let fmt = request["format"] as? String { req["format"] = fmt }
            agent("a.shot", req, browser: browser, ticket: ticket, attach)
        case "capture":
            var req: [String: Any] = ["id": id, "annotate": true, "scale": 0.5, "quality": 0.7, "maxDim": 1280, "viewportOnly": true, "coords": false]
            if let path = request["observePath"] as? String { req["path"] = path }
            if let fmt = request["format"] as? String { req["format"] = fmt }
            agent("a.capture", req, browser: browser, ticket: ticket, attach)
        case "audit":
            runAudit(on: tab, ticket: ticket, attach)
        default:
            answer(out)
        }
    }

    /// Combines compact `a.read`, console messages, and network requests in parallel.
    private func runAudit(on tab: Tab, ticket: Ticket, _ then: @escaping ([String: Any]) -> Void) {
        var readOut: [String: Any]?
        var consoleOut: [String: Any]?
        var networkOut: [String: Any]?
        var done = false
        func finish() {
            guard !done, !ticket.cancelled, let r = readOut, let c = consoleOut, let n = networkOut else { return }
            done = true
            var out = r
            if let msgs = c["messages"] { out["console"] = msgs }
            if let reqs = n["requests"] { out["network"] = reqs }
            then(out)
        }
        readPage(["compact": true], on: tab, ticket: ticket) { readOut = $0; finish() }
        run(Agent.console, ["clear": false], on: tab, in: .page) {
            consoleOut = (try? $0.get()) ?? [:]
            finish()
        }
        run(Agent.network, ["clear": false], on: tab, in: .page) {
            networkOut = (try? $0.get()) ?? [:]
            finish()
        }
    }

    /// What happened in the tab meanwhile, told with the answer: a dialog a
    /// page put up, a tab it opened.
    private func decorated(_ out: [String: Any], _ tab: Tab) -> [String: Any] {
        var out = out
        if let asked = Agent.asked.removeValue(forKey: tab.id), !asked.isEmpty { out["dialogs"] = asked }
        let opened = Agent.popups.filter { $0.from == tab.id }
        if !opened.isEmpty {
            Agent.popups.removeAll { $0.from == tab.id }
            out["opened"] = opened.map { String($0.to.uuidString.prefix(8)).lowercased() }
        }
        return out
    }

    /// After a click or a key: a fast event-driven micro-settle (~25 ms, or
    /// immediate transition to `wait(for:)` the moment `tab.$loading` flips
    /// true) instead of an unconditional 120 ms sleep. Pass `wait: false`
    /// (`settle: false`) to return immediately after mouse flush.
    private func settled(_ tab: Tab, _ out: [String: Any], wait shouldSettle: Bool = true, flushMouse: Bool = false, ticket: Ticket? = nil, _ answer: @escaping ([String: Any]) -> Void) {
        let complete = { [weak self] (finalOut: [String: Any]) in
            guard let self, ticket?.cancelled != true else { return }
            answer(self.decorated(finalOut, tab))
        }
        guard shouldSettle else {
            if flushMouse, let web = tab.built {
                Agent.afterMouse(web) { complete(out) }
            } else {
                complete(out)
            }
            return
        }
        let before = tab.address
        let startWatch = { [weak self] in
            guard let self, ticket?.cancelled != true else { return }
            if tab.loading || (tab.built?.isLoading ?? false) {
                self.wait(for: tab, until: Date().addingTimeInterval(15), ticket: ticket) { page in
                    var navOut = out
                    navOut["navigated"] = ["url": page["url"] ?? "", "title": page["title"] ?? "", "timeout": page["timeout"] ?? false]
                    complete(navOut)
                }
                return
            }
            var finished = false
            var loadingWatch: AnyCancellable?
            let timer = DispatchWorkItem { [weak self] in
                guard !finished, let self, ticket?.cancelled != true else { return }
                finished = true
                loadingWatch?.cancel()
                loadingWatch = nil
                if tab.loading || (tab.built?.isLoading ?? false) {
                    self.wait(for: tab, until: Date().addingTimeInterval(15), ticket: ticket) { page in
                        var navOut = out
                        navOut["navigated"] = ["url": page["url"] ?? "", "title": page["title"] ?? "", "timeout": page["timeout"] ?? false]
                        complete(navOut)
                    }
                    return
                }
                var finalOut = out
                if tab.address != before { finalOut["url"] = tab.address?.absoluteString ?? "" }
                complete(finalOut)
            }
            loadingWatch = tab.$loading.dropFirst().sink { [weak self] isLoading in
                guard isLoading, !finished, let self, ticket?.cancelled != true else { return }
                finished = true
                timer.cancel()
                loadingWatch?.cancel()
                loadingWatch = nil
                DispatchQueue.main.async { [weak self] in
                    guard let self, ticket?.cancelled != true else { return }
                    self.wait(for: tab, until: Date().addingTimeInterval(15), ticket: ticket) { page in
                        var navOut = out
                        navOut["navigated"] = ["url": page["url"] ?? "", "title": page["title"] ?? "", "timeout": page["timeout"] ?? false]
                        complete(navOut)
                    }
                }
            }
            ticket?.onCancel {
                finished = true
                timer.cancel()
                loadingWatch?.cancel()
                loadingWatch = nil
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025, execute: timer)
        }
        if flushMouse, let web = tab.built {
            Agent.afterMouse(web) { startWatch() }
        } else {
            startWatch()
        }
    }

    /// Once a new page has begun in the tab — it is loading, or it is a
    /// document without the mark a.navigate left, or (for history moves) its
    /// URL moved — or the time is up.
    private func arrived(_ tab: Tab, unmarked mark: String, within seconds: Double, movedFrom: URL? = nil, ticket: Ticket? = nil, _ then: @escaping () -> Void) {
        let started = Date()
        func look() {
            guard ticket?.cancelled != true else { return }
            guard !tab.loading, !(tab.built?.isLoading ?? false), Date().timeIntervalSince(started) < seconds else { then(); return }
            if let movedFrom, let current = tab.built?.url, current != movedFrom {
                then()
                return
            }
            guard let web = tab.built else { then(); return }
            web.evaluateJavaScript("window.__claudeOld !== '\(mark)'", in: nil, in: Web.world) { result in
                MainActor.assumeIsolated {
                    guard ticket?.cancelled != true else { return }
                    if case .success(let fresh) = result, fresh as? Bool == true { then(); return }
                    let retry = DispatchWorkItem { look() }
                    ticket?.onCancel { retry.cancel() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: retry)
                }
            }
        }
        let first = DispatchWorkItem { look() }
        ticket?.onCancel { first.cancel() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: first)
    }

    func forget(_ tab: Tab) {
        Agent.resting.removeValue(forKey: tab.id)?.cancel()
        Agent.engaged[tab.id] = nil
        Agent.clearWarm(tab.id)
        Agent.clearDiffCache(tab.id)
        Agent.aliases[tab.id] = nil
        Agent.sizes[tab.id] = nil
        Agent.next[tab.id] = nil
        Agent.asked[tab.id] = nil
        Agent.popups.removeAll { $0.from == tab.id || $0.to == tab.id }
        rooms.removeValue(forKey: tab.id)?.close()
    }

    // MARK: - pointing

    /// Where to act, in the view's own points: a ref, selector, or semantic
    /// match's middle (scrolled into view first), or CSS x/y or 0–1000 norm
    /// coordinates — with what is there, as the page's side found it.
    private func point(on tab: Tab, _ request: [String: Any], _ then: @escaping (NSPoint?, [String: Any]) -> Void) {
        let web = tab.web
        let scale = web.pageZoom * web.magnification
        let hasElement = request["ref"] != nil || request["selector"] != nil || request["match"] != nil || request["role"] != nil
        let hasCoord = (request["x"] != nil && request["y"] != nil) || request["norm"] != nil
        guard hasElement || hasCoord else {
            then(nil, ["error": "needs a ref, selector, match, norm, or x and y"])
            return
        }
        page(hasElement ? "a.point" : "a.at", request, on: tab) { result in
            switch result {
            case .success(var out):
                guard let x = Agent.double(out["x"]), let y = Agent.double(out["y"]) else { then(nil, ["error": "no place"]); return }
                out["at"] = [Int(x.rounded()), Int(y.rounded())]
                let local = NSPoint(x: x * scale, y: y * scale)
                then(web.isFlipped ? local : NSPoint(x: local.x, y: web.bounds.height - local.y), out)
            case .failure(let error): then(nil, ["error": error.said])
            }
        }
    }

    private func mouse(_ web: WKWebView, at spot: NSPoint, kinds: [NSEvent.EventType], clicks: Int, mods: NSEvent.ModifierFlags) {
        guard let window = web.window else { return }
        let location = web.convert(spot, to: nil)
        for type in kinds {
            guard let event = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseUp || type == .mouseMoved ? 0 : 1
            ) else { continue }
            switch type {
            case .leftMouseDown:
                window.makeFirstResponder(web)
                web.mouseDown(with: event)
            case .leftMouseUp: web.mouseUp(with: event)
            case .leftMouseDragged: web.mouseDragged(with: event)
            default: (Agent.tracker(of: web) ?? web).perform(#selector(NSResponder.mouseMoved(with:)), with: event)
            }
        }
    }

    // MARK: - keys

    /// Text into the focused field, as Chrome's Input.insertText puts it:
    /// one edit, beforeinput and input fired, any character — ş and emoji
    /// included — and in order with whatever comes after it. With `keys`,
    /// batches consecutive real NSEvent key presses without per-character JS
    /// round-trips, followed by a single trailing sync.
    private func typeText(_ text: String, into web: WKWebView, keys: Bool, ticket: Ticket? = nil, _ done: @escaping () -> Void) {
        web.window?.makeFirstResponder(web)
        guard keys else {
            let lines = text.components(separatedBy: "\n")
            var steps: [Step] = []
            for (n, line) in lines.enumerated() {
                if n > 0 { steps.append { next in self.send(Agent.chord("Enter")!, to: web, next) } }
                if !line.isEmpty { steps.append { next in web.insertText(line); next() } }
            }
            settle(steps, on: web, ticket: ticket, done)
            return
        }
        let chords: [Agent.Chord] = text.map { character in
            if character == "\n" { return Agent.chord("Enter")! }
            if character == "\t" { return Agent.chord("Tab")! }
            let chars = String(character)
            return Agent.Chord(name: chars, code: Agent.code(for: character), chars: chars, ignoring: chars.lowercased(), mods: character.isUppercase ? [.shift] : [])
        }
        sendBatched(chords, on: web, ticket: ticket, done)
    }

    /// Chords — "Enter", "cmd+a", "shift+Tab" — pressed one after another.
    private func pressAll(_ chords: [String], on web: WKWebView, ticket: Ticket? = nil, _ done: @escaping () -> Void) {
        web.window?.makeFirstResponder(web)
        sendBatched(chords.compactMap(Agent.chord), on: web, ticket: ticket, done)
    }

    /// Posts runs of consecutive non-command key events directly (WebKit queues
    /// them in order internally) and only synchronizes via `evaluateJavaScript("0")`
    /// at command-chord boundaries or at the end of the burst.
    private func sendBatched(_ chords: [Agent.Chord], on web: WKWebView, ticket: Ticket? = nil, _ done: @escaping () -> Void) {
        var steps: [Step] = []
        var burst: [Agent.Chord] = []
        func flushBurst() {
            guard !burst.isEmpty else { return }
            let run = burst
            burst.removeAll()
            steps.append { next in
                for chord in run {
                    guard ticket?.cancelled != true else { return }
                    self.postNativeKey(chord, to: web)
                }
                next()
            }
        }
        for chord in chords {
            if chord.mods.contains(.command) {
                flushBurst()
                steps.append { next in self.send(chord, to: web, next) }
            } else {
                burst.append(chord)
            }
        }
        flushBurst()
        settle(steps, on: web, ticket: ticket, done)
    }

    typealias Step = (@escaping () -> Void) -> Void

    /// Steps run sequentially by index (O(N), no slice copies) and aborted
    /// immediately if `ticket` is cancelled.
    private func settle(_ steps: [Step], from index: Int = 0, on web: WKWebView, ticket: Ticket? = nil, _ done: @escaping () -> Void) {
        guard ticket?.cancelled != true else { return }
        guard index < steps.count else { done(); return }
        let step = steps[index]
        step { [weak self] in
            guard self != nil, ticket?.cancelled != true else { return }
            web.evaluateJavaScript("0") { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard ticket?.cancelled != true else { return }
                    self?.settle(steps, from: index + 1, on: web, ticket: ticket, done)
                }
            }
        }
    }

    private func postNativeKey(_ chord: Agent.Chord, to web: WKWebView) {
        let number = web.window?.windowNumber ?? 0
        Agent.guardKeys()
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: chord.mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: number, context: nil,
                characters: chord.chars, charactersIgnoringModifiers: chord.ignoring,
                isARepeat: false, keyCode: chord.code
            ) else { continue }
            Agent.sent.append(event)
            if Agent.sent.count > 64 { Agent.sent.removeFirst(Agent.sent.count - 64) }
            if type == .keyDown { web.keyDown(with: event) } else { web.keyUp(with: event) }
        }
    }

    /// One chord, pressed on the page.
    private func send(_ chord: Agent.Chord, to web: WKWebView, _ done: @escaping () -> Void) {
        if chord.mods.contains(.command) {
            let dom = Agent.dom(chord)
            web.callAsyncJavaScript(Agent.synthetic, arguments: dom, in: nil, in: .page) { result in
                MainActor.assumeIsolated {
                    let taken = (try? result.get()) as? Bool == false
                    if !taken, let command = Agent.editing(chord.ignoring, shift: chord.mods.contains(.shift)),
                       !Agent.clipboard(chord.ignoring) || (self.browser?.prefs.claude ?? .off) >= .yours {
                        web.tryToPerform(command, with: nil)
                    }
                    done()
                }
            }
            return
        }
        postNativeKey(chord, to: web)
        done()
    }

    // MARK: - looking

    /// Captures the page (or a CSS-pixel `rect`), optionally draws Set-of-Mark
    /// `[rN]` badges and encodes JPEG/WebP off `@MainActor`, writing directly
    /// to `path` when given or returning base64 otherwise.
    private func picture(
        _ web: WKWebView,
        of rect: CGRect?,
        quality: Double,
        density: Double = 1,
        format: String = "jpeg",
        maxDim: Int? = nil,
        path: String? = nil,
        marks: [Agent.Mark] = [],
        ticket: Ticket,
        _ answer: @escaping ([String: Any]) -> Void
    ) {
        let scale = web.pageZoom * web.magnification
        let whole = CGRect(x: 0, y: 0, width: web.bounds.width / scale, height: web.bounds.height / scale)
        let area = (rect ?? whole).intersection(whole)
        guard !area.isNull, area.width >= 1, area.height >= 1 else { answer(["error": "that is not on screen — scroll to it first"]); return }
        let ceiling = Double(max(64, min(2400, maxDim ?? 2400)))
        let effectiveDensity = min(density, ceiling / max(area.width, area.height))
        let size = NSSize(width: max(1, (area.width * effectiveDensity).rounded()), height: max(1, (area.height * effectiveDensity).rounded()))
        let shot = WKSnapshotConfiguration()
        shot.afterScreenUpdates = true
        if rect != nil {
            let y = web.isFlipped ? area.minY * scale : web.bounds.height - area.maxY * scale
            shot.rect = CGRect(x: area.minX * scale, y: y, width: area.width * scale, height: area.height * scale)
        }
        shot.snapshotWidth = NSNumber(value: Double(size.width))
        web.takeSnapshot(with: shot) { image, error in
            MainActor.assumeIsolated {
                guard !ticket.cancelled else { return }
                let targetWidth = Int(size.width)
                let targetHeight = Int(size.height)
                var imageRect = NSRect(origin: .zero, size: image?.size ?? .zero)
                guard let image, targetWidth > 0, targetHeight > 0,
                      let cgImage = image.cgImage(forProposedRect: &imageRect, context: nil, hints: nil)
                else {
                    answer(["error": error?.localizedDescription ?? "no picture"])
                    return
                }
                let clampedQuality = max(0.1, min(1.0, quality))
                let left = Int(area.minX)
                let top = Int(area.minY)
                let pageWidth = Int(area.width.rounded())
                let pageHeight = Int(area.height.rounded())
                let cropOrigin = area.origin
                let wantedFormat = format == "webp" ? "webp" : "jpeg"
                let outPath = path
                let capturedMarks = marks
                Task { @MainActor in
                    let encodeTask = Task.detached(priority: .userInitiated) {
                        Agent.encodeSnapshot(
                            cgImage,
                            width: targetWidth,
                            height: targetHeight,
                            quality: clampedQuality,
                            format: wantedFormat,
                            marks: capturedMarks,
                            cropOrigin: cropOrigin,
                            density: effectiveDensity,
                            path: outPath
                        )
                    }
                    ticket.onCancel { encodeTask.cancel() }
                    let encoded = await encodeTask.value
                    guard !ticket.cancelled else { return }
                    guard let encoded else {
                        answer(["error": "no picture"])
                        return
                    }
                    var out: [String: Any] = [
                        "width": targetWidth,
                        "height": targetHeight,
                        "bytes": encoded.bytes,
                        "format": encoded.format,
                        "left": left,
                        "top": top,
                        "pageWidth": pageWidth,
                        "pageHeight": pageHeight,
                        "density": effectiveDensity,
                    ]
                    if !capturedMarks.isEmpty { out["annotated"] = true }
                    if let saved = encoded.path {
                        out["path"] = saved
                    } else if let b64 = encoded.base64 {
                        if encoded.format == "webp" {
                            out["webp"] = b64
                        } else {
                            out["jpeg"] = b64
                        }
                    }
                    answer(out)
                }
            }
        }
    }
}

// MARK: - the level changing

extension Bench {
    /// Claude's access set to another level while it is on. Its tabs that
    /// don't fit the new one close: down to "Its own tabs", every tab it had
    /// signed in as you; up from it, the ones in its own store, which would
    /// say signed in as nobody under a setting that says otherwise. A private
    /// one is signed in to nothing at every level, and stays. Your tabs it
    /// worked in are let go to rest at once, so a page is judged by what
    /// covers it again.
    func access(changed level: ClaudeAccess, browser: Browser) {
        for tab in browser.tabs where tab.bench && !tab.shy && Agent.inOwnStore(tab) != (level == .own) {
            browser.close(tab)
            forget(tab)
        }
        guard level < .yours else { return }
        for tab in browser.tabs where !tab.bench {
            guard let rest = Agent.resting[tab.id] else { continue }
            rest.perform()
            rest.cancel()
        }
    }

    /// Everything Claude signed in to in its own store, gone — its tabs
    /// there closed first.
    func forgetClaudeSignIns(browser: Browser) {
        for tab in browser.tabs where tab.bench && Agent.inOwnStore(tab) {
            browser.close(tab)
            forget(tab)
        }
        let store = Agent.ownStore
        let everything = WKWebsiteDataStore.allWebsiteDataTypes()
        store.removeData(ofTypes: everything, modifiedSince: .distantPast) {}
        // And again, for what its closing tabs were still writing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            store.removeData(ofTypes: everything, modifiedSince: .distantPast) {}
        }
    }
}

extension Agent {
    /// The store Claude's tabs use at "Its own tabs": cookies, sign-ins and
    /// storage of its own, kept between launches, nothing of yours in it. A
    /// fixed name, and a test world's own (see Store.probeStore).
    static let ownStore: WKWebsiteDataStore = {
        let id = Store.testing ? Store.probeStore(3) : UUID(uuidString: "C1A0DE00-5EA2-4C40-8000-000000000001")!
        return WKWebsiteDataStore(forIdentifier: id)
    }()

    /// Whether a tab's pages keep their cookies in Claude's own store.
    static func inOwnStore(_ tab: Tab) -> Bool {
        tab.configuration.websiteDataStore.identifier == ownStore.identifier
    }
}

// MARK: - what a page in Claude's tab asks

extension Browser {
    /// A page in one of Claude's tabs asked something — an alert, a confirm,
    /// a prompt, a login, a file. Answered here, and told to Claude with its
    /// next answer: a sheet on a window nobody sees would hold the page for
    /// good. Nil for your own tabs, which ask you as they always did.
    func claudeAnswers(_ webView: WKWebView, _ kind: String, _ message: String) -> Agent.Answer? {
        guard let tab = tab(for: webView), tab.bench else { return nil }
        let answer = Agent.next.removeValue(forKey: tab.id) ?? Agent.Answer(accept: kind != "login" && kind != "certificate", text: nil)
        var entry: [String: Any] = ["kind": kind, "message": message, "accepted": answer.accept]
        if let text = answer.text, kind == "prompt" { entry["answered"] = text }
        Agent.asked[tab.id, default: []].append(entry)
        return answer
    }
}

/// The page-side half, and the names of keys.
@MainActor
enum Agent {
    struct Answer {
        let accept: Bool
        let text: String?
    }

    struct Failure: Error {
        let said: String
    }

    /// How the next dialog in a tab of Claude's is answered, when told.
    static var next: [Tab.ID: Answer] = [:]
    /// What pages in Claude's tabs asked, until Claude has been told.
    static var asked: [Tab.ID: [[String: Any]]] = [:]
    /// Tabs Claude's tabs opened, until Claude has been told.
    static var popups: [(from: Tab.ID, to: Tab.ID)] = []
    /// The size a tab of Claude's was given, when not the usual.
    static var sizes: [Tab.ID: NSSize] = [:]

    /// The size Claude gave the tab a page belongs to, wherever the page is
    /// laid out: in its room, waiting backstage, and in front of you, where
    /// the stage shows it at that size (see StageView). Found by the page:
    /// the stage and the backstage hold pages, not tabs.
    static func fixedSize(of page: NSView) -> NSSize? {
        guard !sizes.isEmpty, let tab = Bench.shared.browser?.tabs.first(where: { $0.built === page }) else { return nil }
        return sizes[tab.id]
    }

    /// Two frames at the page's new size — its resize handlers, its media
    /// query listeners and whatever they set off have run by then — or a
    /// second, for a page that draws none. The size the page itself says
    /// it has, which a site's zoom can make other than the one it was given.
    static let laidOut = """
    await new Promise(function (done) {
      var over = false, end = function () { if (!over) { over = true; done(); } };
      requestAnimationFrame(function () { requestAnimationFrame(end); });
      setTimeout(end, 1000);
    });
    return [innerWidth, innerHeight];
    """

    /// The keys Claude pressed, lately. A key a page doesn't use, WebKit
    /// sends on through the app — NSApp.sendEvent — which hands it to the
    /// window in front, whatever window the page is in: a key Claude pressed
    /// in a tab of its own was typed into your address field, and ⌘W would
    /// have closed your tab. So none of them goes past the page: seen coming
    /// back through the app, it stops there.
    static var sent: [NSEvent] = []
    /// How many were stopped on their way back, for the bench.
    static var stopped = 0
    private static var watching: Any?

    static func guardKeys() {
        guard watching == nil else { return }
        watching = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            // A local monitor runs on the main thread, as the app's events do.
            nonisolated(unsafe) let seen = event
            let ours = MainActor.assumeIsolated { () -> Bool in
                guard let at = sent.firstIndex(where: { PageView.same($0, seen) }) else { return false }
                sent.remove(at: at)
                stopped += 1
                return true
            }
            return ours ? nil : event
        }
    }

    static let phone = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    static func size(_ request: [String: Any]) -> NSSize? {
        guard let w = request["width"] as? Double, let h = request["height"] as? Double,
              (200...4000).contains(w), (200...4000).contains(h) else { return nil }
        return NSSize(width: w.rounded(), height: h.rounded())
    }

    /// The key an expression's error comes back under.
    static let threw = "__searchThrew"

    static func said(_ error: Error) -> String {
        let info = (error as NSError).userInfo
        return (info["WKJavaScriptExceptionMessage"] as? String) ?? error.localizedDescription
    }

    static func flags(_ value: Any?) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        for name in value as? [String] ?? (value as? String).map({ $0.split(separator: "+").map(String.init) }) ?? [] {
            switch name.lowercased() {
            case "cmd", "command", "meta": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "ctrl", "control": flags.insert(.control)
            case "alt", "opt", "option": flags.insert(.option)
            default: break
            }
        }
        return flags
    }

    /// Whether a ⌘ key's command goes through the clipboard.
    static func clipboard(_ key: String) -> Bool {
        ["c", "x", "v"].contains(key.lowercased())
    }

    /// The edit menu's command a ⌘ key stands for.
    static func editing(_ key: String, shift: Bool) -> Selector? {
        switch key.lowercased() {
        case "a": return #selector(NSResponder.selectAll(_:))
        case "c": return #selector(NSText.copy(_:))
        case "v": return #selector(NSText.paste(_:))
        case "x": return #selector(NSText.cut(_:))
        case "z": return shift ? Selector(("redo:")) : Selector(("undo:"))
        default: return nil
        }
    }

    struct Chord {
        let name: String
        let code: UInt16
        let chars: String
        let ignoring: String
        let mods: NSEvent.ModifierFlags
    }

    /// "cmd+shift+z", "Enter", "a" as a key and the keys held with it.
    static func chord(_ text: String) -> Chord? {
        var parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "+" and "cmd++": the plus is the key.
        if parts.count >= 2, parts[parts.count - 1].isEmpty, parts[parts.count - 2].isEmpty {
            parts.removeLast(2)
            parts.append("+")
        }
        guard let name = parts.last, !name.isEmpty else { return nil }
        var mods: NSEvent.ModifierFlags = []
        for part in parts.dropLast() {
            switch part.lowercased() {
            case "cmd", "command", "meta", "super": mods.insert(.command)
            case "shift": mods.insert(.shift)
            case "ctrl", "control": mods.insert(.control)
            case "alt", "opt", "option": mods.insert(.option)
            default: return nil
            }
        }
        guard let (code, chars) = key(name) else { return nil }
        // A character typed with shift on a US keyboard says so, as a hand's does.
        if chars.count == 1, let c = chars.first, c.isUppercase || "!@#$%^&*()_+{}|:\"<>?~".contains(c) { mods.insert(.shift) }
        return Chord(name: name, code: code, chars: chars, ignoring: mods.contains(.shift) ? chars.uppercased() : chars.lowercased(), mods: mods)
    }

    /// A key's code on a US keyboard and the characters it sends.
    static func key(_ name: String) -> (UInt16, String)? {
        func fn(_ value: Int) -> String { String(UnicodeScalar(UInt32(value)).map(Character.init) ?? " ") }
        switch name.lowercased() {
        case "enter", "return": return (36, "\r")
        case "tab": return (48, "\t")
        case "space": return (49, " ")
        case "backspace": return (51, "\u{7F}")
        case "escape", "esc": return (53, "\u{1B}")
        case "delete": return (117, fn(NSDeleteFunctionKey))
        case "arrowleft", "left": return (123, fn(NSLeftArrowFunctionKey))
        case "arrowright", "right": return (124, fn(NSRightArrowFunctionKey))
        case "arrowdown", "down": return (125, fn(NSDownArrowFunctionKey))
        case "arrowup", "up": return (126, fn(NSUpArrowFunctionKey))
        case "home": return (115, fn(NSHomeFunctionKey))
        case "end": return (119, fn(NSEndFunctionKey))
        case "pageup": return (116, fn(NSPageUpFunctionKey))
        case "pagedown": return (121, fn(NSPageDownFunctionKey))
        case "f1": return (122, fn(NSF1FunctionKey))
        case "f2": return (120, fn(NSF2FunctionKey))
        case "f3": return (99, fn(NSF3FunctionKey))
        case "f4": return (118, fn(NSF4FunctionKey))
        case "f5": return (96, fn(NSF5FunctionKey))
        case "f6": return (97, fn(NSF6FunctionKey))
        case "f7": return (98, fn(NSF7FunctionKey))
        case "f8": return (100, fn(NSF8FunctionKey))
        case "f9": return (101, fn(NSF9FunctionKey))
        case "f10": return (109, fn(NSF10FunctionKey))
        case "f11": return (103, fn(NSF11FunctionKey))
        case "f12": return (111, fn(NSF12FunctionKey))
        case "+": return (24, "+")
        default:
            guard name.count == 1, let character = name.first else { return nil }
            return (code(for: character), name)
        }
    }

    /// The key that types a character on a US keyboard, shifted or not —
    /// letters, digits and punctuation; any other character goes as a key
    /// no keyboard has, so a page never takes ş for the space bar.
    static func code(for character: Character) -> UInt16 {
        let row = "asdfhgzxcv\u{0}bqweryt123465=97-80]ou[ip\u{0}lj'k;\\,/nm."
        let lower = Character(character.lowercased())
        let shifted: [Character: Character] = ["!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
                                               "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`"]
        let key = shifted[lower] ?? lower
        if key == "`" { return 50 }
        if key == " " { return 49 }
        if let at = row.firstIndex(of: key), key != "\u{0}" { return UInt16(row.distance(from: row.startIndex, to: at)) }
        return 0xFF
    }

    /// A chord as the page's KeyboardEvent names it.
    static func dom(_ chord: Chord) -> [String: Any] {
        let named: [String: String] = ["enter": "Enter", "return": "Enter", "tab": "Tab", "space": " ", "backspace": "Backspace",
                                       "escape": "Escape", "esc": "Escape", "delete": "Delete", "arrowleft": "ArrowLeft", "left": "ArrowLeft",
                                       "arrowright": "ArrowRight", "right": "ArrowRight", "arrowdown": "ArrowDown", "down": "ArrowDown",
                                       "arrowup": "ArrowUp", "up": "ArrowUp", "home": "Home", "end": "End", "pageup": "PageUp", "pagedown": "PageDown"]
        let lower = chord.name.lowercased()
        var key = named[lower] ?? (lower.hasPrefix("f") && lower.count > 1 && Int(lower.dropFirst()) != nil ? lower.uppercased() : chord.name)
        var code = key == " " ? "Space" : key
        if chord.name.count == 1, let c = chord.name.first {
            key = chord.mods.contains(.shift) ? chord.name.uppercased() : chord.name.lowercased()
            if c.isLetter, c.isASCII { code = "Key" + chord.name.uppercased() }
            else if c.isNumber, c.isASCII { code = "Digit" + chord.name }
            else { code = "" }
        }
        return ["key": key, "code": code, "meta": chord.mods.contains(.command), "ctrl": chord.mods.contains(.control),
                "alt": chord.mods.contains(.option), "shift": chord.mods.contains(.shift)]
    }

    /// A key told to the page as its own events, on what has the focus —
    /// through frames from the same site. False when the page took it.
    static let synthetic = #"""
    var t = document.activeElement;
    while (t && (t.tagName === 'IFRAME' || t.tagName === 'FRAME')) { try { t = t.contentDocument.activeElement; } catch (e) { break; } }
    t = t || document.body || document.documentElement;
    var o = { key: key, code: code, bubbles: true, cancelable: true, composed: true, metaKey: meta, ctrlKey: ctrl, altKey: alt, shiftKey: shift };
    var kept = t.dispatchEvent(new KeyboardEvent('keydown', o));
    t.dispatchEvent(new KeyboardEvent('keyup', o));
    return kept;
    """#

    /// True once the selector matches, or the text is on the page.
    static let present = #"""
    if (selector) return !!document.querySelector(selector);
    return !!(document.body && document.body.innerText.indexOf(text) >= 0);
    """#

    /// Event-driven wait for selector, visible text, or URL substring (with
    /// optional `gone: true` inversion). Throttled to 32 ms to avoid reflow
    /// storms on busy SPAs, uses `textContent` as a fast negative filter before
    /// `innerText`, and exposes `window.__claudeCancelWait(id)` for clean
    /// observer teardown on cancellation.
    static let watchPresent = #"""
    return await new Promise(function (resolve) {
      function queryDeep(sel) {
        var direct = document.querySelector(sel);
        if (direct) return direct;
        var stack = [document.documentElement];
        while (stack.length) {
          var n = stack.pop();
          if (!n) continue;
          if (n.shadowRoot) {
            var hit = n.shadowRoot.querySelector(sel);
            if (hit) return hit;
            var sk = n.shadowRoot.children;
            if (sk) for (var i = sk.length - 1; i >= 0; i--) stack.push(sk[i]);
          }
          var kids = n.children;
          if (kids) for (var j = kids.length - 1; j >= 0; j--) stack.push(kids[j]);
        }
        return null;
      }
      function check() {
        var matched = true;
        if (urlPattern) {
          var urlOk = location.href.indexOf(urlPattern) >= 0;
          if (gone && !selector && !text) return !urlOk;
          if (!urlOk) return false;
        }
        if (selector) {
          var hasSel = !!queryDeep(selector);
          matched = matched && (gone ? !hasSel : hasSel);
        }
        if (text) {
          var body = document.body;
          var hasText = false;
          if (body) {
            var raw = body.textContent || '';
            if (raw.indexOf(text) >= 0 || text.indexOf('\n') >= 0) {
              hasText = (body.innerText || '').indexOf(text) >= 0;
            }
          }
          matched = matched && (gone ? !hasText : hasText);
        }
        return matched;
      }
      try {
        if (check()) { resolve({ found: true, url: location.href }); return; }
      } catch (e) {
        resolve({ syntaxError: String(e && e.message ? (e.name || 'SyntaxError') + ': ' + e.message : e) });
        return;
      }
      var ms = Number(timeoutMs) || 0;
      if (ms <= 0) { resolve({ found: false }); return; }
      var done = false, observer = null, timer = null, tick = null, defer = null, last = -100;
      window.__claudeWaits = window.__claudeWaits || {};
      window.__claudeCancelWait = window.__claudeCancelWait || function (id) {
        var fn = window.__claudeWaits && window.__claudeWaits[id];
        if (fn) { delete window.__claudeWaits[id]; try { fn(); } catch (e) {} }
      };
      function finish(result) {
        if (done) return;
        done = true;
        if (waitId && window.__claudeWaits) delete window.__claudeWaits[waitId];
        if (observer) { try { observer.disconnect(); } catch (e) {} observer = null; }
        if (timer) { clearTimeout(timer); timer = null; }
        if (tick) { clearInterval(tick); tick = null; }
        if (defer) { clearTimeout(defer); defer = null; }
        window.removeEventListener('load', probe);
        window.removeEventListener('popstate', probe);
        window.removeEventListener('hashchange', probe);
        resolve(result);
      }
      if (waitId) window.__claudeWaits[waitId] = function () { finish({ found: false, cancelled: true }); };
      function probe() {
        if (done) return;
        last = performance.now();
        try {
          if (check()) finish({ found: true, url: location.href });
        } catch (e) {
          finish({ syntaxError: String(e && e.message ? (e.name || 'SyntaxError') + ': ' + e.message : e) });
        }
      }
      function onMutation() {
        if (done) return;
        var elapsed = performance.now() - last;
        if (elapsed >= 32) {
          if (defer) { clearTimeout(defer); defer = null; }
          probe();
        } else if (!defer) {
          defer = setTimeout(function () { defer = null; probe(); }, Math.max(1, 32 - elapsed));
        }
      }
      if (selector || text) {
        try {
          observer = new MutationObserver(onMutation);
          observer.observe(document.documentElement || document, {
            childList: true,
            subtree: true,
            characterData: !!text,
            attributes: !!selector
          });
        } catch (e) {}
      }
      window.addEventListener('load', probe);
      window.addEventListener('popstate', probe);
      window.addEventListener('hashchange', probe);
      tick = setInterval(probe, urlPattern ? 100 : 250);
      timer = setTimeout(function () { finish({ found: false }); }, ms);
    });
    """#

    /// Same-document hash navigation: updates `location.href` so `hashchange`
    /// and anchor scrolling fire, then yields one frame (capped at 50 ms).
    static let hashNavigate = #"""
    location.href = target;
    await new Promise(function (done) {
      var over = false, end = function () { if (!over) { over = true; done(); } };
      requestAnimationFrame(end);
      setTimeout(end, 50);
    });
    return { url: location.href };
    """#

    /// Idle once the page has loaded and has no request of its own open —
    /// leaving out the ones open for ten seconds or more, a stream or a long
    /// poll that may never end, which are counted instead.
    static let idle = #"""
    var box = window[Symbol.for('search.claude')];
    if (document.readyState !== 'complete') return { idle: false };
    if (!box || typeof box.open !== 'function') return { idle: true };
    var open = box.open(10000);
    return { idle: open.recent <= 0, long: open.long };
    """#

    /// After a hover: whether what is under the point took it. If not, the
    /// pointer's events are told to it and every element it is inside, as
    /// they would have been.
    static let hoverCheck = #"""
    var el = document.elementFromPoint(x, y);
    if (!el) return { hovered: false };
    if (el.matches(':hover')) return { hovered: true };
    var o = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view: window, pointerType: 'mouse', isPrimary: true };
    el.dispatchEvent(new PointerEvent('pointerover', o));
    el.dispatchEvent(new MouseEvent('mouseover', o));
    for (var n = el; n && n.nodeType === 1; n = n.parentElement) {
      n.dispatchEvent(new PointerEvent('pointerenter', Object.assign({}, o, { bubbles: false })));
      n.dispatchEvent(new MouseEvent('mouseenter', Object.assign({}, o, { bubbles: false })));
    }
    el.dispatchEvent(new PointerEvent('pointermove', o));
    el.dispatchEvent(new MouseEvent('mousemove', o));
    return { hovered: false };
    """#

    /// A right-click, told to the page as its events.
    static let contextMenu = #"""
    var el = document.elementFromPoint(x, y);
    if (!el) return false;
    var o = { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 2, buttons: 2, view: window };
    el.dispatchEvent(new PointerEvent('pointerdown', o));
    el.dispatchEvent(new MouseEvent('mousedown', o));
    el.dispatchEvent(new PointerEvent('pointerup', o));
    el.dispatchEvent(new MouseEvent('mouseup', o));
    el.dispatchEvent(new MouseEvent('contextmenu', o));
    return true;
    """#

    /// What listens, in the page's own world, to what a page says and asks
    /// for: the console, uncaught errors and rejections, files that fail to
    /// load, blocked content, and every fetch and XMLHttpRequest with its
    /// status and time. Put in at the start of each page in Claude's tabs,
    /// and of each page from this Mac (`always` false: it checks the host);
    /// in any other page the first time it is asked for. Under a symbol
    /// nothing of the page's names, once per page.
    static let hook = #"""
    function (always, since) {
      var K = Symbol.for('search.claude');
      if (window[K]) return window[K];
      if (!always) {
        var h = location.hostname;
        if (!(h === 'localhost' || h === '0.0.0.0' || h === '[::1]' || /^127\./.test(h) || /\.(localhost|local|test)$/.test(h))) return null;
      }
      // What is heard stays in here: the page can ask for a copy, as it
      // could read its own console anyway, but can't change what was heard
      // or what is open — a.wait's idle and a.console go by these.
      var log = [], net = [], open = new Map(), serial = 0, errCount = 0, netFailCount = 0;
      function keep(list, item, max) {
        list.push(item);
        if (list.length > max) list.shift();
        if (list === net && (item.failed || (item.status && item.status >= 400))) netFailCount++;
      }
      function show(x) {
        if (typeof x === 'string') return x;
        if (x instanceof Error) return x.stack && x.stack.indexOf(x.message) >= 0 ? x.name + ': ' + x.message + '\n' + x.stack : x.name + ': ' + x.message + (x.stack ? '\n' + x.stack : '');
        try { var s = JSON.stringify(x); return s === undefined ? String(x) : s; } catch (e) { return String(x); }
      }
      function say(level, parts) {
        if (level === 'error' || level === 'exception') errCount++;
        keep(log, { level: level, time: Date.now(), text: Array.prototype.map.call(parts, show).join(' ').slice(0, 4000) }, 1000);
      }
      function copy(list) { return list.map(function (e) { return Object.assign({}, e); }); }
      var box = Object.freeze({
        since: since,
        read: function (which, clear) {
          var list = which === 'net' ? net : log;
          var out = copy(list);
          if (clear) {
            list.length = 0;
            if (which === 'net') netFailCount = 0; else errCount = 0;
          }
          return out;
        },
        stats: function () { return { errors: errCount, netFailed: netFailCount }; },
        // How many requests are open, split by whether they have been for
        // `longer` milliseconds or more.
        open: function (longer) {
          var now = performance.now(), recent = 0, long = 0;
          open.forEach(function (t0) { if (now - t0 >= longer) long++; else recent++; });
          return { recent: recent, long: long };
        }
      });
      Object.defineProperty(window, K, { value: box });
      ['log', 'info', 'warn', 'error', 'debug', 'trace'].forEach(function (level) {
        var original = console[level];
        if (typeof original !== 'function') return;
        console[level] = function () { try { say(level, arguments); } catch (e) {} return original.apply(this, arguments); };
      });
      addEventListener('error', function (e) {
        var t = e.target;
        if (t && t !== window && t.tagName) {
          var src = t.currentSrc || t.src || t.href || '';
          keep(net, { method: 'GET', url: String(src), type: t.tagName.toLowerCase(), failed: 'did not load', time: Date.now() }, 500);
          say('error', ['Failed to load ' + t.tagName.toLowerCase() + ': ' + src]);
          return;
        }
        say('exception', [e.error ? show(e.error) : (e.message || 'error') + ' @ ' + (e.filename || '') + ':' + (e.lineno || 0) + ':' + (e.colno || 0)]);
      }, true);
      addEventListener('unhandledrejection', function (e) { say('exception', ['Unhandled rejection: ' + show(e.reason)]); });
      addEventListener('securitypolicyviolation', function (e) { say('error', ['Content Security Policy blocked ' + (e.blockedURI || 'inline') + ' (' + e.violatedDirective + ')']); });
      function where(url) { try { return new URL(url, location.href).href; } catch (e) { return String(url); } }
      var fetch0 = window.fetch;
      if (typeof fetch0 === 'function') {
        window.fetch = function (input, init) {
          var entry = { method: String((init && init.method) || (input && input.method) || 'GET').toUpperCase(),
                        url: where(typeof input === 'string' || input instanceof URL ? input : input && input.url), type: 'fetch', time: Date.now() };
          var t0 = performance.now();
          var p;
          try { p = fetch0.apply(this, arguments); } catch (e) { entry.failed = String(e); keep(net, entry, 500); throw e; }
          var id = ++serial;
          open.set(id, t0);
          return p.then(function (r) {
            entry.status = r.status; entry.ms = Math.round(performance.now() - t0); open.delete(id); keep(net, entry, 500); return r;
          }, function (err) {
            entry.failed = String(err && err.message || err); entry.ms = Math.round(performance.now() - t0); open.delete(id); keep(net, entry, 500); throw err;
          });
        };
      }
      var X = window.XMLHttpRequest && XMLHttpRequest.prototype;
      if (X) {
        var open0 = X.open, send0 = X.send, calls = new WeakMap();
        X.open = function (method, url) { calls.set(this, { method: String(method).toUpperCase(), url: where(url), type: 'xhr' }); return open0.apply(this, arguments); };
        X.send = function () {
          var entry = calls.get(this), xhr = this;
          if (entry) {
            entry.time = Date.now();
            var t0 = performance.now(), id = ++serial;
            open.set(id, t0);
            xhr.addEventListener('loadend', function () {
              entry.status = xhr.status;
              if (!xhr.status) entry.failed = 'network error, blocked or aborted';
              entry.ms = Math.round(performance.now() - t0);
              open.delete(id);
              keep(net, entry, 500);
            });
          }
          return send0.apply(this, arguments);
        };
      }
      return box;
    }
    """#

    /// The hook put in at the start of a page.
    static func hookAtStart(always: Bool) -> String { "(" + hook + ")(\(always), 'start');" }

    /// Lazily installs the console/network hook in `.page` world (used before
    /// `a.wait idle:true` on non-localhost user tabs).
    static let ensureHook = "(" + hook + ")(true, 'now'); return { ok: true };"

    /// Lightweight page-world status probe run concurrently with `a.read` to
    /// collect console errors, failed network requests, and WebMCP tools.
    static let pageStatus = #"""
    var b = window[Symbol.for('search.claude')];
    var st = b && typeof b.stats === 'function' ? b.stats() : null;
    if (!st && b && typeof b.read === 'function') {
      var logs = b.read('log', false), nets = b.read('net', false);
      st = {
        errors: logs.filter(function (e) { return e.level === 'error' || e.level === 'exception'; }).length,
        netFailed: nets.filter(function (e) { return e.failed || (e.status && e.status >= 400); }).length
      };
    }
    var wm = [];
    try {
      var mc = navigator && navigator.modelContext;
      if (mc && typeof mc.getTools === 'function') {
        wm = Array.from(mc.getTools() || []).map(function (t) { return t && t.name ? String(t.name) : ''; }).filter(Boolean);
      } else if (mc && Array.isArray(mc.tools)) {
        wm = mc.tools.map(function (t) { return t && t.name ? String(t.name) : ''; }).filter(Boolean);
      }
    } catch (e) {}
    return { errors: st ? (st.errors || 0) : 0, netFailed: st ? (st.netFailed || 0) : 0, webmcp: wm };
    """#

    /// The console, as `hook` heard it.
    static let console = "var box = (" + hook + ")(true, 'now');\n" + #"""
    if (!box || typeof box.read !== 'function') return { since: 'now', messages: [] };
    return { since: box.since, messages: box.read('log', clear) };
    """#

    /// What the page asked for, as `hook` heard it, and what it loaded, as
    /// its own timing records it.
    static let network = "var box = (" + hook + ")(true, 'now');\n" + #"""
    var seen = {};
    var out = (box && typeof box.read === 'function' ? box.read('net', clear) : []).map(function (e) { seen[e.url] = true; return e; });
    performance.getEntriesByType('navigation').concat(performance.getEntriesByType('resource')).forEach(function (e) {
      if (seen[e.name] && (e.initiatorType === 'fetch' || e.initiatorType === 'xmlhttprequest')) return;
      var r = { method: 'GET', url: e.name, type: e.initiatorType || e.entryType, ms: Math.round(e.duration), time: Math.round(performance.timeOrigin + e.startTime) };
      if (e.responseStatus) r.status = e.responseStatus;
      if (e.transferSize) r.bytes = e.transferSize;
      out.push(r);
    });
    out.sort(function (a, b) { return (a.time || 0) - (b.time || 0); });
    if (clear) performance.clearResourceTimings();
    return { since: box ? box.since : 'now', requests: out.slice(-400) };
    """#

    /// Sentinel key returned by `pageFast` when a frame has not yet been
    /// bootstrapped with `window.__claude` (e.g. after a silent same-URL reload).
    static let pageCold = "__searchClaudeCold"

    /// Fast-path stub for frames where `window.__claude` v2 is already cached.
    static let pageFast = #"""
    if (typeof window.__claude === 'object' && window.__claude && window.__claude.v === 2 && typeof window.__claude.run === 'function') {
      return window.__claude.run(op, args);
    }
    return { __searchClaudeCold: true };
    """#

    /// Reading, finding, semantic matching, auto-waiting, filling, scrolling,
    /// reader extraction, and pointing, in Search's isolated `Web.world`.
    static let page = #"""
    if (!(typeof window.__claude === 'object' && window.__claude && window.__claude.v === 2 && typeof window.__claude.run === 'function')) {
      window.__claude = (function () {
        var S = { byId: new Map(), ids: new WeakMap(), next: 1 };
        function refOf(el) {
          var id = S.ids.get(el);
          if (!id) { id = 'r' + (S.next++); S.ids.set(el, id); S.byId.set(id, new WeakRef(el)); }
          return id;
        }
        function byRef(ref) {
          var w = S.byId.get(String(ref).replace(/^\[|\]$/g, ''));
          var el = w && w.deref();
          if (!el || !el.isConnected) throw new Error('ref ' + ref + ' is gone — read the page again');
          return el;
        }
        function clean(s, n) { s = (s || '').replace(/\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n - 1) + '…' : s; }
        function win(el) { return (el.ownerDocument && el.ownerDocument.defaultView) || window; }
        function frameDoc(f) { try { var d = f.contentDocument; return d && d.documentElement ? d : null; } catch (e) { return null; } }
        function hasCrossOriginFrames(w, d, depth) {
          if (depth > 8) return true;
          try {
            if (w.length > 0) {
              for (var i = 0; i < w.length; i++) {
                try {
                  var cw = w[i];
                  var cd = cw.document;
                  if (!cd || !cd.documentElement) return true;
                  if (!cw.origin || cw.origin === 'null' || cw.origin !== w.origin) return true;
                  var p = cw.location && cw.location.protocol;
                  if (p !== 'http:' && p !== 'https:') return true;
                  if (hasCrossOriginFrames(cw, cd, depth + 1)) return true;
                } catch (e) {
                  return true;
                }
              }
              return false;
            }
            return !!(d && d.querySelector && d.querySelector('iframe,frame'));
          } catch (e) {
            return true;
          }
        }
        function box(el) {
          var r = el.getBoundingClientRect(), x = 0, y = 0, w = win(el);
          try {
            while (w && w !== window && w.frameElement) {
              var f = w.frameElement, fr = f.getBoundingClientRect();
              x += fr.left + f.clientLeft; y += fr.top + f.clientTop;
              w = win(f);
            }
          } catch (e) {}
          return { left: r.left + x, top: r.top + y, right: r.right + x, bottom: r.bottom + y, width: r.width, height: r.height };
        }
        function visible(el, r) {
          if (!r.width && !r.height) return false;
          var st = win(el).getComputedStyle(el);
          return st.visibility !== 'hidden' && st.display !== 'none' && st.opacity !== '0';
        }
        function inView(r) {
          return r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth;
        }
        function isHiddenContainer(el) {
          if (el.hidden || el.hasAttribute('inert') || el.getAttribute('aria-hidden') === 'true') return true;
          if (el.style && (el.style.display === 'none' || el.style.visibility === 'hidden')) return true;
          var t = el.tagName;
          if (t !== 'HTML' && t !== 'BODY' && el.offsetParent === null) {
            try {
              var st = win(el).getComputedStyle(el);
              if (st.display === 'none') return true;
            } catch (e) {}
          }
          return false;
        }
        function normToCss(norm) {
          var nx = Math.max(0, Math.min(1000, Number(norm[0])));
          var ny = Math.max(0, Math.min(1000, Number(norm[1])));
          return {
            x: Math.min(Math.max(0, innerWidth - 0.5), (nx / 1000) * innerWidth),
            y: Math.min(Math.max(0, innerHeight - 0.5), (ny / 1000) * innerHeight)
          };
        }
        // Hit-test piercing both open Shadow DOM and same-origin iframes.
        function hitAt(x, y) {
          var h = document.elementFromPoint(x, y), ox = 0, oy = 0;
          for (var guard = 0; guard < 16 && h; guard++) {
            if (h.shadowRoot && typeof h.shadowRoot.elementFromPoint === 'function') {
              var sh = h.shadowRoot.elementFromPoint(x - ox, y - oy);
              if (sh && sh !== h) { h = sh; continue; }
            }
            if (h.tagName === 'IFRAME' || h.tagName === 'FRAME') {
              var d = frameDoc(h);
              if (!d) break;
              var r = h.getBoundingClientRect();
              ox += r.left + h.clientLeft; oy += r.top + h.clientTop;
              var inner = d.elementFromPoint(x - ox, y - oy);
              if (!inner) break;
              h = inner;
              continue;
            }
            break;
          }
          return h;
        }
        // Active element piercing both open Shadow DOM and same-origin iframes.
        function deepActive() {
          var a = document.activeElement;
          for (var guard = 0; guard < 16 && a; guard++) {
            if (a.shadowRoot && a.shadowRoot.activeElement) { a = a.shadowRoot.activeElement; continue; }
            if (a.tagName === 'IFRAME' || a.tagName === 'FRAME') {
              var d = frameDoc(a);
              if (!d || !d.activeElement) break;
              a = d.activeElement;
              continue;
            }
            break;
          }
          return a;
        }
        function queryDeep(sel) {
          var direct = document.querySelector(sel);
          if (direct) return direct;
          var stack = [document.documentElement];
          while (stack.length) {
            var n = stack.pop();
            if (!n) continue;
            if (n.shadowRoot) {
              var sh = n.shadowRoot.querySelector(sel);
              if (sh) return sh;
              var sk = n.shadowRoot.children;
              if (sk) for (var i = sk.length - 1; i >= 0; i--) stack.push(sk[i]);
            }
            if (n.tagName === 'IFRAME' || n.tagName === 'FRAME') {
              var d = frameDoc(n);
              if (d) {
                var fh = d.querySelector(sel);
                if (fh) return fh;
                stack.push(d.documentElement);
              }
              continue;
            }
            var kids = n.children;
            if (kids) for (var j = kids.length - 1; j >= 0; j--) stack.push(kids[j]);
          }
          return null;
        }
        function selectOf(el) { return el ? (el.tagName === 'SELECT' ? el : (el.closest && el.closest('select'))) : null; }
        function draggableOf(el) {
          for (var n = el; n && n.nodeType === 1; n = n.parentElement) {
            var d = n.getAttribute('draggable');
            if (d === 'true') return n;
            if (d === 'false') return null;
            if ((n.tagName === 'A' && n.hasAttribute('href')) || n.tagName === 'IMG') return n;
          }
          return null;
        }
        var INPUT_ROLE = { checkbox: 'checkbox', radio: 'radio', range: 'slider', button: 'button', submit: 'button', reset: 'button', image: 'button', file: 'file', color: 'button' };
        function role(el) {
          var r = el.getAttribute('role');
          if (r) return r.split(' ')[0];
          var t = el.tagName;
          if (t === 'A') return el.hasAttribute('href') ? 'link' : null;
          if (t === 'BUTTON' || t === 'SUMMARY') return 'button';
          if (t === 'INPUT') { var ty = (el.type || 'text').toLowerCase(); return ty === 'hidden' ? null : (INPUT_ROLE[ty] || (ty === 'search' ? 'searchbox' : 'textbox')); }
          if (t === 'SELECT') return 'combobox';
          if (t === 'TEXTAREA') return 'textbox';
          if (/^H[1-6]$/.test(t)) return 'heading';
          if (t === 'IMG') return el.alt ? 'img' : null;
          if (t === 'DIALOG') return 'dialog';
          if (el.isContentEditable && (!el.parentElement || !el.parentElement.isContentEditable)) return 'textbox';
          if (el.hasAttribute('onclick') || (el.hasAttribute('tabindex') && el.getAttribute('tabindex') !== '-1')) return 'clickable';
          return null;
        }
        var ACTIVE = { link: 1, button: 1, textbox: 1, searchbox: 1, checkbox: 1, radio: 1, slider: 1, combobox: 1, clickable: 1, tab: 1, menuitem: 1, option: 1, switch: 1, menuitemcheckbox: 1, menuitemradio: 1, spinbutton: 1, treeitem: 1, listbox: 1, file: 1 };
        var SKIP = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, SVG: 1, svg: 1, HEAD: 1 };
        // Fast text extraction without forcing WebKit `innerText` full layout flush.
        function fastText(el, maxLen) {
          if (!el) return '';
          if (!el.childElementCount) return clean(el.textContent, maxLen);
          var parts = [], total = 0, cap = maxLen + 40;
          var stack = [];
          for (var i = el.childNodes.length - 1; i >= 0; i--) stack.push(el.childNodes[i]);
          while (stack.length && total < cap) {
            var n = stack.pop();
            if (n.nodeType === 3) {
              var s = n.nodeValue;
              if (s && /\S/.test(s)) { parts.push(s); total += s.length; }
            } else if (n.nodeType === 1) {
              if (SKIP[n.tagName]) continue;
              if (n.hidden || n.getAttribute('aria-hidden') === 'true') continue;
              if (n.style && (n.style.display === 'none' || n.style.visibility === 'hidden')) continue;
              for (var j = n.childNodes.length - 1; j >= 0; j--) stack.push(n.childNodes[j]);
            }
          }
          return clean(parts.join(' '), maxLen);
        }
        function name(el) {
          var l = el.getAttribute('aria-label');
          if (l) return clean(l, 100);
          var by = el.getAttribute('aria-labelledby');
          if (by) { var t = by.split(' ').map(function (i) { var n = el.ownerDocument.getElementById(i); return n ? fastText(n, 100) : ''; }).join(' '); if (t.trim()) return clean(t, 100); }
          if (el.labels && el.labels.length) return clean(Array.prototype.map.call(el.labels, function (x) { return fastText(x, 100); }).join(' '), 100);
          if (el.tagName === 'IMG') return clean(el.alt, 100);
          if (el.tagName === 'INPUT' && /^(submit|button|reset)$/i.test(el.type)) return clean(el.value, 100);
          var text = fastText(el, 100);
          if (text) return text;
          var img = el.querySelector && el.querySelector('img[alt]');
          return clean(el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('name') || (img ? img.alt : ''), 100);
        }
        function place(r, showCoords) {
          if (!inView(r)) return ' (offscreen)';
          return showCoords === false ? '' : ' @' + Math.round(r.left + r.width / 2) + ',' + Math.round(r.top + r.height / 2);
        }
        function line(el, r, rl, showCoords) {
          var s = '[' + refOf(el) + '] ' + rl;
          if (rl === 'heading') s += ' h' + el.tagName.slice(1);
          var n = name(el);
          if (n) s += ' "' + n.replace(/"/g, '\\"') + '"';
          if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA' || el.tagName === 'SELECT') {
            var ty = el.type;
            if (ty === 'password') s += el.value ? ' value=•••' : '';
            else if (ty === 'checkbox' || ty === 'radio') s += el.checked ? ' checked' : '';
            else if (ty === 'file') s += el.files && el.files.length ? ' files=' + Array.prototype.map.call(el.files, function (f) { return f.name; }).join(',') : '';
            else if (el.tagName === 'SELECT') s += ' value="' + clean(el.options[el.selectedIndex] ? el.options[el.selectedIndex].text : '', 60) + '"';
            else if (el.value && clean(el.value, 100) !== n) s += ' value="' + clean(el.value, 80) + '"';
            if (el.placeholder && n !== clean(el.placeholder, 100)) s += ' placeholder="' + clean(el.placeholder, 60) + '"';
            if (ty && el.tagName === 'INPUT' && ['text', 'checkbox', 'radio', 'file'].indexOf(ty) < 0) s += ' type=' + ty;
            if (el.required) s += ' required';
            if (el.validity && !el.validity.valid && (el.value || el.checked)) s += ' invalid';
          }
          if (el.getAttribute('aria-expanded')) s += ' expanded=' + el.getAttribute('aria-expanded');
          if (el.getAttribute('aria-selected') === 'true' || el.getAttribute('aria-current')) s += ' current';
          if (el.getAttribute('aria-invalid') === 'true') s += ' invalid';
          if (el.disabled || el.getAttribute('aria-disabled') === 'true') s += ' disabled';
          if (el.ownerDocument.activeElement === el) s += ' focused';
          if (rl === 'link') { var h = el.getAttribute('href') || ''; if (h && h.indexOf('javascript:') !== 0) s += ' → ' + clean(h, 80); }
          if (win(el) !== window) s += ' (in a frame)';
          return s + place(r, showCoords);
        }
        function hiddenFile(el, r) {
          return line(el, r, 'file', false).replace(/ \(offscreen\)$/, '') + ' (hidden: a.upload still puts files in it)';
        }
        function walk(root, each, includeRoot) {
          if (!root) return;
          var stack = [root];
          while (stack.length) {
            var node = stack.pop();
            if ((includeRoot || node !== root) && each(node) === false) continue;
            if (node.tagName === 'IFRAME' || node.tagName === 'FRAME') {
              var d = frameDoc(node);
              if (d) stack.push(d.documentElement);
              continue;
            }
            var kids = node.children;
            if (kids) for (var j = kids.length - 1; j >= 0; j--) stack.push(kids[j]);
            if (node.shadowRoot) for (var i = node.shadowRoot.children.length - 1; i >= 0; i--) stack.push(node.shadowRoot.children[i]);
          }
        }
        function roleMatches(rl, wantRole) {
          if (!wantRole) return true;
          if (!rl) return false;
          var w = String(wantRole).toLowerCase(), r = String(rl).toLowerCase();
          if (w === r) return true;
          if (w === 'input') return r === 'textbox' || r === 'searchbox' || r === 'combobox' || r === 'checkbox' || r === 'radio' || r === 'slider' || r === 'spinbutton';
          if (w === 'field') return r === 'textbox' || r === 'searchbox' || r === 'combobox';
          return false;
        }
        var FILLABLE = { textbox: 1, searchbox: 1, combobox: 1, checkbox: 1, radio: 1, slider: 1, spinbutton: 1 };
        function findMatch(args, allowHiddenFile, verb) {
          var want = clean(String(args.match || ''), 200).toLowerCase();
          var wantRole = args.role ? String(args.role).toLowerCase() : '';
          var exact = args.exact === true;
          var tokens = want ? want.split(/\s+/).filter(Boolean) : [];
          var hits = [];
          walk(document.documentElement, function (el) {
            var t = el.tagName;
            if (SKIP[t]) return false;
            var isFile = t === 'INPUT' && el.type === 'file';
            if (!isFile && isHiddenContainer(el)) return false;
            // Skip `<label>` elements bound to a form control — the control already carries the label as its accessible name.
            // Return undefined (not false) so `walk` still visits any `<input>` nested inside `<label>`.
            if (t === 'LABEL' && el.control) return;
            var rl = role(el);
            if (wantRole && !roleMatches(rl, wantRole)) return;
            var r = box(el);
            var shown = visible(el, r);
            if (!shown && !(allowHiddenFile && isFile)) return;
            var elName = rl ? name(el) : '';
            var ph = el.getAttribute('placeholder') || '';
            var ti = el.getAttribute('title') || '';
            var al = el.getAttribute('aria-label') || '';
            var directText = '';
            if (!rl) {
              directText = Array.prototype.filter.call(el.childNodes, function (n) { return n.nodeType === 3; }).map(function (n) { return n.textContent; }).join(' ').trim();
              if (!directText) return;
              rl = 'text';
            }
            var score = 0;
            if (want) {
              var nLow = elName.toLowerCase(), phLow = ph.toLowerCase(), tiLow = ti.toLowerCase(), alLow = al.toLowerCase(), dLow = directText.toLowerCase();
              if (nLow === want || alLow === want || phLow === want || tiLow === want || (rl === 'text' && dLow === want)) {
                score = 100;
              } else if (exact) {
                return;
              } else if ((nLow && nLow.indexOf(want) === 0) || (alLow && alLow.indexOf(want) === 0) || (phLow && phLow.indexOf(want) === 0)) {
                score = 60;
              } else {
                var hay = (nLow + ' ' + alLow + ' ' + phLow + ' ' + tiLow + ' ' + dLow + ' ' + (el.id || '').toLowerCase() + ' ' + (el.getAttribute('name') || '').toLowerCase() + ' ' + rl).trim();
                if (hay.indexOf(want) >= 0) {
                  score = 40;
                } else if (tokens.length > 1) {
                  var matched = 0;
                  for (var i = 0; i < tokens.length; i++) if (hay.indexOf(tokens[i]) >= 0) matched++;
                  if (matched === tokens.length) score = 25 + matched;
                }
              }
              if (!score) return;
            } else {
              score = 50;
            }
            // Decisive bonus for interactive elements over bare text/headings.
            if (ACTIVE[rl]) score += 25;
            if (shown && inView(r)) score += 3;
            hits.push({ el: el, r: r, rl: rl, score: score });
          });
          if (verb === 'a.fill' && !wantRole) {
            var fillable = hits.filter(function (h) { return FILLABLE[h.rl] || h.el.isContentEditable; });
            if (fillable.length) hits = fillable;
          }
          hits.sort(function (a, b) { return b.score - a.score; });
          if (!hits.length) {
            var err = new Error('no element matches "' + (args.match || args.role) + '"');
            err.notFound = true;
            throw err;
          }
          if (args.nth != null) {
            var idx = Number(args.nth);
            if (idx < 0) idx = hits.length + idx;
            if (isNaN(idx) || idx < 0 || idx >= hits.length) {
              throw new Error('nth ' + args.nth + ' out of range (' + hits.length + ' matches for "' + (args.match || args.role) + '")');
            }
            return hits[idx].el;
          }
          if (hits.length === 1) return hits[0].el;
          if (hits[0].score - hits[1].score >= 20) return hits[0].el;
          var cands = hits.slice(0, 5).map(function (h) { return line(h.el, h.r, h.rl, false); }).join(' | ');
          var amb = new Error('ambiguous match "' + (args.match || args.role) + '" (' + hits.length + ' matches, pass ref or nth): ' + cands);
          amb.ambiguous = true;
          throw amb;
        }
        function targetOnce(args, allowHiddenFile, verb) {
          if (args.ref) return byRef(args.ref);
          if (args.selector) {
            var el = queryDeep(args.selector);
            if (!el) {
              var e = new Error('nothing matches ' + args.selector);
              e.notFound = true;
              throw e;
            }
            return el;
          }
          if (args.match != null || args.role != null) {
            return findMatch(args, allowHiddenFile, verb);
          }
          throw new Error('needs a ref, selector, or match');
        }
        function resolveTarget(args, allowHiddenFile, verb) {
          try {
            return targetOnce(args, allowHiddenFile, verb);
          } catch (e) {
            var ms = Number(args.waitMs) || 0;
            if (!e.notFound || ms <= 0 || (!args.selector && args.match == null && args.role == null)) throw e;
            return new Promise(function (resolve, reject) {
              var done = false, obs = null, timer = null, tick = null, defer = null, last = -100, lastErr = e;
              function finish(ok, val) {
                if (done) return;
                done = true;
                if (obs) { try { obs.disconnect(); } catch (x) {} obs = null; }
                if (timer) { clearTimeout(timer); timer = null; }
                if (tick) { clearInterval(tick); tick = null; }
                if (defer) { clearTimeout(defer); defer = null; }
                if (ok) resolve(val); else reject(val);
              }
              function probe() {
                if (done) return;
                last = performance.now();
                try {
                  var found = targetOnce(args, allowHiddenFile, verb);
                  if (found) { finish(true, found); return; }
                } catch (err) {
                  lastErr = err;
                  if (!err.notFound) { finish(false, err); return; }
                }
              }
              function onMut() {
                if (done) return;
                var elapsed = performance.now() - last;
                if (elapsed >= 32) {
                  if (defer) { clearTimeout(defer); defer = null; }
                  probe();
                } else if (!defer) {
                  defer = setTimeout(function () { defer = null; probe(); }, Math.max(1, 32 - elapsed));
                }
              }
              try {
                obs = new MutationObserver(onMut);
                obs.observe(document.documentElement || document, { childList: true, subtree: true, attributes: true, characterData: args.match != null });
              } catch (x) {}
              tick = setInterval(probe, 150);
              timer = setTimeout(function () { finish(false, lastErr); }, ms);
            });
          }
        }
        function extractReaderText() {
          function prose(el) {
            var paragraphs = el.querySelectorAll('p');
            if (paragraphs.length < 2) return 0;
            var letters = 0;
            for (var i = 0; i < paragraphs.length; i++) letters += (paragraphs[i].textContent || '').trim().length;
            if (letters < 400) return 0;
            var links = el.querySelectorAll('a').length;
            return letters / (1 + links * 14);
          }
          var candidates = document.querySelectorAll('article, main, [role="main"], .post, .entry, .article, .content, #content, div, section');
          var top = null, mark = 0;
          for (var i = 0; i < candidates.length; i++) {
            var score = prose(candidates[i]);
            if (score > mark) { mark = score; top = candidates[i]; }
          }
          if (!top) return null;
          var clone = top.cloneNode(true);
          var clutter = clone.querySelectorAll('script,style,noscript,form,nav,aside,footer,button,input,select,textarea,[role="complementary"],[role="navigation"],[role="banner"],[aria-hidden="true"]');
          for (var c = 0; c < clutter.length; c++) clutter[c].remove();
          var h1 = document.querySelector('h1');
          var heading = (h1 && fastText(h1, 200)) || document.title;
          var blocks = clone.querySelectorAll('h1,h2,h3,h4,p,li,blockquote,pre');
          var lines = [];
          if (heading) lines.push('# ' + heading);
          if (blocks.length) {
            for (var b = 0; b < blocks.length; b++) {
              var bt = clean(blocks[b].textContent, 4000);
              if (!bt) continue;
              if (b === 0 && bt === heading) continue;
              var tag = blocks[b].tagName;
              if (/^H[1-4]$/.test(tag)) lines.push('\n## ' + bt);
              else if (tag === 'LI') lines.push('- ' + bt);
              else lines.push(bt);
            }
          } else {
            lines.push(clean(clone.textContent, 60000));
          }
          return lines.join('\n\n').trim();
        }
        function header() {
          return document.title + ' — ' + location.href + '\nviewport ' + innerWidth + '×' + innerHeight + ', scrolled ' + Math.round(scrollY) + ' of ' + Math.max(0, document.documentElement.scrollHeight - innerHeight);
        }

        function run(op, args) {
          if (S.byId.size > 5000) S.byId.forEach(function (w, id) { if (!w.deref()) S.byId.delete(id); });
          var verb = op || args.verb;
          if (verb === 'a.read') {
            var all = args.filter === 'all';
            var compact = args.compact === true;
            var viewportOnly = args.viewportOnly != null ? !!args.viewportOnly : compact;
            var showCoords = args.coords != null ? !!args.coords : !compact;
            var includeRects = args.includeRects === true;
            var max = args.max || (all ? 600 : 400);
            var root, includeRoot = false;
            if (args.ref) {
              root = byRef(args.ref);
            } else if (args.selector) {
              try {
                root = queryDeep(args.selector);
              } catch (e) {
                return { error: 'invalid selector: ' + args.selector };
              }
              if (!root) return { error: 'no element matches selector: ' + args.selector };
              includeRoot = root !== document.documentElement;
            } else {
              root = document.documentElement;
            }
            var out = [], rects = [], seenFiles = new Set(), hiddenFiles = [], count = 0, offscreen = 0, cut = false;
            walk(root, function (el) {
              var t = el.tagName;
              if (SKIP[t]) return false;
              if (t === 'INPUT' && el.type === 'file') {
                seenFiles.add(el);
                var fr0 = box(el);
                if (!visible(el, fr0)) { hiddenFiles.push({ el: el, r: fr0 }); return false; }
              }
              if (isHiddenContainer(el)) return false;
              if (t === 'IFRAME' || t === 'FRAME') {
                var fr = box(el);
                if (!visible(el, fr)) return false;
                if (frameDoc(el)) return;
                if (viewportOnly && !inView(fr)) { offscreen++; return false; }
                if (count >= max) { cut = true; return false; }
                out.push('[' + refOf(el) + '] frame from another site ' + clean(el.src, 80) + ' — read on its own, below' + place(fr, showCoords));
                count++;
                return false;
              }
              var rl = role(el);
              if (!rl) return;
              if (!all && !ACTIVE[rl] && rl !== 'heading' && rl !== 'dialog' && rl !== 'alert') return;
              var r = box(el);
              if (!visible(el, r)) return false;
              if (viewportOnly && !inView(r)) {
                offscreen++;
                if (rl === 'link' || rl === 'button') return false;
                return;
              }
              if (count >= max) { cut = true; return false; }
              var id = refOf(el);
              out.push(line(el, r, rl, showCoords));
              if (includeRects && ACTIVE[rl] && inView(r)) {
                rects.push({ ref: id, x: r.left, y: r.top, w: r.width, h: r.height });
              }
              count++;
              if (rl === 'link' || rl === 'button') return false;
            }, includeRoot);
            // Also catch hidden file inputs inside pruned `display:none` wrappers.
            var domFiles = root.querySelectorAll ? Array.prototype.slice.call(root.querySelectorAll('input[type=file]')) : [];
            if (includeRoot && root.matches && root.matches('input[type=file]')) domFiles.unshift(root);
            domFiles.forEach(function (el) {
              if (seenFiles.has(el)) return;
              seenFiles.add(el);
              var r = box(el);
              if (!visible(el, r)) hiddenFiles.push({ el: el, r: r });
            });
            hiddenFiles.forEach(function (item) {
              if (count >= max) { cut = true; return; }
              out.push(hiddenFile(item.el, item.r));
              count++;
            });
            var text = header() + '\n' + out.join('\n');
            if (cut) text += '\n… more than ' + max + ' — read a part with ref, or use find';
            var hasFrames = !args.ref && !args.selector && window === window.top && hasCrossOriginFrames(window, document, 0);
            var res = { page: text, count: count, offscreen: offscreen, hasFrames: hasFrames };
            if (includeRects) res.rects = rects;
            return res;
          }
          if (verb === 'a.find') {
            var q = String(args.query || '').toLowerCase().split(/\s+/).filter(Boolean);
            if (!q.length) throw new Error('find needs a query');
            var hits = [];
            walk(document.documentElement, function (el) {
              var t = el.tagName;
              if (SKIP[t]) return false;
              var isFile = t === 'INPUT' && el.type === 'file';
              if (!isFile && isHiddenContainer(el)) return false;
              var rl = role(el);
              var own = rl ? (name(el) + ' ' + (el.getAttribute('placeholder') || '') + ' ' + (el.getAttribute('title') || '') + ' ' + rl + ' ' + (el.id || '') + ' ' + (el.getAttribute('name') || '')) : '';
              if (!own) {
                var direct = Array.prototype.filter.call(el.childNodes, function (n) { return n.nodeType === 3; }).map(function (n) { return n.textContent; }).join(' ').trim();
                if (!direct) return;
                own = direct;
                rl = 'text';
              }
              var low = own.toLowerCase();
              var score = q.reduce(function (s, w) { return s + (low.indexOf(w) >= 0 ? 1 : 0); }, 0);
              if (!score) return;
              var r = box(el);
              var shown = visible(el, r);
              if (!shown && rl !== 'file') return;
              hits.push({ score: score + (ACTIVE[rl] ? 0.5 : 0), line: !shown ? hiddenFile(el, r) : rl === 'text' ? '[' + refOf(el) + '] text "' + clean(own, 120) + '"' + place(r, true) : line(el, r, rl, true) });
            });
            hits.sort(function (a, b) { return b.score - a.score; });
            var hasFrames = window === window.top && hasCrossOriginFrames(window, document, 0);
            return { found: hits.slice(0, args.max || 20).map(function (h) { return h.line; }), total: hits.length, hasFrames: hasFrames };
          }
          if (verb === 'a.text') {
            var limit = args.max || 60000;
            var mode = String(args.mode || 'text').toLowerCase();
            if (mode === 'reader' && !args.ref && !args.selector) {
              var extracted = extractReaderText();
              if (extracted) {
                return { title: document.title, url: location.href, mode: 'reader', text: extracted.length > limit ? extracted.slice(0, limit) : extracted, truncated: extracted.length > limit };
              }
            }
            var node = args.ref ? byRef(args.ref) : (args.selector ? queryDeep(args.selector) : (document.querySelector('article, main, [role=main]') || document.body));
            var txt = (node && node.innerText) || '';
            return { title: document.title, url: location.href, mode: 'text', text: txt.length > limit ? txt.slice(0, limit) : txt, truncated: txt.length > limit };
          }
          if (verb === 'a.active') {
            var a = deepActive();
            var sel = selectOf(a);
            return { select: !!sel, ref: sel ? refOf(sel) : (a && a !== document.body ? refOf(a) : null) };
          }
          if (verb === 'a.at') {
            var px, py;
            if (Array.isArray(args.norm) && args.norm.length === 2) {
              var pt = normToCss(args.norm);
              px = pt.x; py = pt.y;
            } else {
              px = Number(args.x); py = Number(args.y);
              if (!(px >= 0 && py >= 0 && px <= innerWidth && py <= innerHeight)) throw new Error('(' + px + ', ' + py + ') is outside the page\'s ' + innerWidth + '×' + innerHeight + ' — scroll first');
            }
            var hit = hitAt(px, py);
            var sel = selectOf(hit);
            var drag = hit ? draggableOf(hit) : null;
            var out = { x: px, y: py, note: null, draggable: !!drag, tag: hit ? hit.tagName.toLowerCase() : null };
            if (sel) { out.select = Array.prototype.map.call(sel.options, function (o) { return clean(o.text, 40); }).slice(0, 40); out.selectRef = refOf(sel); }
            return out;
          }
          if (verb === 'a.point' || verb === 'a.focus' || verb === 'a.rect') {
            function finishPoint(el) {
              el.scrollIntoView({ block: verb === 'a.rect' ? 'nearest' : 'center', inline: 'nearest', behavior: 'instant' });
              if (verb === 'a.focus') { el.focus(); return { ok: true, ref: refOf(el) }; }
              var r = box(el);
              if (!r.width && !r.height) throw new Error((args.ref || args.selector || args.match || args.role) + ' has no size — hidden?');
              if (verb === 'a.rect') return { x: r.left, y: r.top, width: r.width, height: r.height, ref: refOf(el) };
              var x = r.left + r.width / 2, y = r.top + r.height / 2;
              var hit = hitAt(x, y), note = null;
              if (hit && hit !== el && !el.contains(hit) && !hit.contains(el)) {
                note = 'covered by ' + hit.tagName.toLowerCase() + (hit.id ? '#' + hit.id : '') + ' "' + fastText(hit, 40) + '" — clicked there anyway';
              }
              var sel = selectOf(el);
              var drag = draggableOf(el);
              var out = { x: x, y: y, ref: refOf(el), note: note, draggable: !!drag, tag: el.tagName.toLowerCase() };
              if (sel) { out.select = Array.prototype.map.call(sel.options, function (o) { return clean(o.text, 40); }).slice(0, 40); out.selectRef = refOf(sel); }
              return out;
            }
            var t = resolveTarget(args, false, verb);
            return (t && typeof t.then === 'function') ? t.then(finishPoint) : finishPoint(t);
          }
          if (verb === 'a.dnd') {
            var from = hitAt(Number(args.x), Number(args.y)), onto = hitAt(Number(args.toX), Number(args.toY));
            if (!from || !onto) throw new Error('nothing there to drag or drop on');
            var source = draggableOf(from) || from;
            var dt = new DataTransfer();
            function fire(el, type, px, py) {
              var ev = new DragEvent(type, { bubbles: true, cancelable: true, clientX: px, clientY: py, dataTransfer: dt });
              return el.dispatchEvent(ev);
            }
            fire(source, 'dragstart', args.x, args.y);
            fire(onto, 'dragenter', args.toX, args.toY);
            var over = fire(onto, 'dragover', args.toX, args.toY);
            var dropped = !over;
            if (dropped) fire(onto, 'drop', args.toX, args.toY);
            fire(source, 'dragend', args.toX, args.toY);
            return { ok: true, dropped: dropped, note: dropped ? null : 'the target did not take the drop (no dragover handler called preventDefault)' };
          }
          if (verb === 'a.fill') {
            function finishFill(el) {
              el.scrollIntoView({ block: 'center', behavior: 'instant' });
              el.focus();
              var v = args.value;
              if (el.tagName === 'SELECT') {
                var want = [].concat(v).map(String);
                var found = 0;
                Array.prototype.forEach.call(el.options, function (o) {
                  var hit = want.indexOf(o.value) >= 0 || want.indexOf(o.text.trim()) >= 0;
                  if (el.multiple) o.selected = hit; else if (hit && !found) el.value = o.value;
                  if (hit) found++;
                });
                if (!found) throw new Error('no option ' + v + ' — there are: ' + Array.prototype.map.call(el.options, function (o) { return o.text.trim(); }).slice(0, 30).join(' | '));
              } else if (el.type === 'checkbox' || el.type === 'radio') {
                var on = v === true || v === 'true' || v === 'on' || v === 1;
                if (el.checked !== on) el.click();
                return { ok: true, ref: refOf(el), checked: el.checked };
              } else if (el.type === 'file') {
                throw new Error('a file field: use a.upload');
              } else if (el.isContentEditable) {
                el.textContent = String(v);
                el.dispatchEvent(new InputEvent('input', { bubbles: true, data: String(v), inputType: 'insertText' }));
                return { ok: true, ref: refOf(el) };
              } else {
                var proto = el.tagName === 'TEXTAREA' ? win(el).HTMLTextAreaElement.prototype : win(el).HTMLInputElement.prototype;
                var d = Object.getOwnPropertyDescriptor(proto, 'value');
                if (d && d.set) d.set.call(el, String(v)); else el.value = String(v);
                el.dispatchEvent(new Event('input', { bubbles: true }));
              }
              el.dispatchEvent(new Event('change', { bubbles: true }));
              return { ok: true, ref: refOf(el) };
            }
            var tf = resolveTarget(args, false, verb);
            return (tf && typeof tf.then === 'function') ? tf.then(finishFill) : finishFill(tf);
          }
          if (verb === 'a.upload') {
            function finishUpload(el, px, py) {
              if (!el) throw new Error('nothing at that point');
              var input = el.tagName === 'INPUT' && el.type === 'file' ? el : (el.querySelector && el.querySelector('input[type=file]'));
              var dt = new DataTransfer();
              (args.files || []).forEach(function (f) {
                var bin = atob(f.data), bytes = new Uint8Array(bin.length);
                for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
                dt.items.add(new File([bytes], f.name, { type: f.type || '', lastModified: Date.now() }));
              });
              if (!dt.files.length) throw new Error('upload needs files');
              if (input) {
                input.files = dt.files;
                input.dispatchEvent(new Event('input', { bubbles: true }));
                input.dispatchEvent(new Event('change', { bubbles: true }));
                return { ok: true, files: input.files.length, into: 'field' };
              }
              var r = box(el), cx = px != null ? px : r.left + r.width / 2, cy = py != null ? py : r.top + r.height / 2;
              ['dragenter', 'dragover', 'drop'].forEach(function (type) {
                el.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, clientX: cx, clientY: cy, dataTransfer: dt }));
              });
              return { ok: true, files: dt.files.length, into: 'drop' };
            }
            var hasTarget = args.ref || args.selector || args.match != null || args.role != null;
            if (!hasTarget && Array.isArray(args.norm) && args.norm.length === 2) {
              var np = normToCss(args.norm);
              return finishUpload(hitAt(np.x, np.y), np.x, np.y);
            }
            if (!hasTarget && args.x != null && args.y != null) {
              return finishUpload(hitAt(Number(args.x), Number(args.y)), Number(args.x), Number(args.y));
            }
            var tu = resolveTarget(args, true, verb);
            return (tu && typeof tu.then === 'function') ? tu.then(function (el) { return finishUpload(el, null, null); }) : finishUpload(tu, null, null);
          }
          if (verb === 'a.scroll') {
            var dx = Number(args.dx || 0), dy = Number(args.dy || 0);
            function scroller(n) {
              while (n && n !== document.body && n !== document.documentElement) {
                var st = win(n).getComputedStyle(n);
                if ((n.scrollHeight > n.clientHeight + 1 && /(auto|scroll|overlay)/.test(st.overflowY)) || (n.scrollWidth > n.clientWidth + 1 && /(auto|scroll|overlay)/.test(st.overflowX))) return n;
                n = n.parentElement || (win(n).frameElement);
              }
              return null;
            }
            function finishScroll(at) {
              if (at && !dx && !dy) { at.scrollIntoView({ block: 'center', behavior: 'instant' }); return { ok: true, scrolled: 'into view' }; }
              var s = at ? scroller(at) : null;
              (s || (at ? win(at) : window)).scrollBy({ left: dx, top: dy, behavior: 'instant' });
              return s ? { ok: true, scrolled: 'inside ' + s.tagName.toLowerCase(), top: Math.round(s.scrollTop), of: s.scrollHeight - s.clientHeight }
                       : { ok: true, scrollY: Math.round(scrollY), of: Math.max(0, document.documentElement.scrollHeight - innerHeight) };
            }
            if (args.ref || args.selector || args.match != null || args.role != null) {
              var ts = resolveTarget(args, false, verb);
              return (ts && typeof ts.then === 'function') ? ts.then(finishScroll) : finishScroll(ts);
            }
            if (Array.isArray(args.norm) && args.norm.length === 2) {
              var sp = normToCss(args.norm);
              return finishScroll(hitAt(sp.x, sp.y));
            }
            var at = (args.x != null && args.y != null) ? hitAt(Number(args.x), Number(args.y)) : null;
            return finishScroll(at);
          }
          throw new Error('unknown verb ' + verb);
        }

        return { v: 2, run: run };
      })();
    }
    return window.__claude.run(op, args);
    """#
}

extension Agent {
    /// Active engagement snapshot per tab so repeated calls skip redundant
    /// occlusion notifications while still re-engaging if the view or window changes.
    struct Engagement {
        weak var web: WKWebView?
        weak var window: NSWindow?
    }

    /// Cached bootstrap state for a frame in `Web.world` (weak web view prevents leaks).
    struct WarmFrame {
        weak var web: WKWebView?
        let url: String
    }

    /// When each tab Claude works in is left to rest (see Bench.engage).
    static var resting: [Tab.ID: DispatchWorkItem] = [:]
    /// Currently engaged (unoccluded) web view & window per tab.
    static var engaged: [Tab.ID: Engagement] = [:]
    /// Main-frame `window.__claude` cache state per tab.
    static var warmMain: [Tab.ID: WarmFrame] = [:]
    /// Cross-origin subframe `window.__claude` cache state per tab & WebKit frame ID.
    static var warmFar: [Tab.ID: [UInt64: WarmFrame]] = [:]

    // MARK: - Swift-side per-tab `a.read` diff cache

    struct SnapshotKey: Hashable {
        let tab: Tab.ID
        let filter: String
        let viewportOnly: Bool
        let selector: String
        let coords: Bool
        let maxItems: Int?
    }

    struct SnapshotState {
        let url: String
        let header: String
        let lines: [String]
    }

    static var snapshots: [SnapshotKey: SnapshotState] = [:]

    static func clearDiffCache(_ tabID: Tab.ID) {
        snapshots = snapshots.filter { $0.key.tab != tabID }
    }

    /// Updates the per-tab snapshot cache and, when `diff` is true with a
    /// matching previous snapshot on the same URL, rewrites `out["page"]` into
    /// a compact `+/-` delta (or sets `unchanged: true`).
    static func applyDiff(
        to out: inout [String: Any],
        tab: Tab,
        filter: String,
        viewportOnly: Bool,
        selector: String,
        coords: Bool,
        maxItems: Int?,
        diff: Bool
    ) {
        guard let fullPage = out["page"] as? String else { return }
        let allLines = fullPage.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let header = allLines.prefix(2).joined(separator: "\n")
        let rawBody = allLines.count > 2 ? Array(allLines.dropFirst(2)) : []
        let body = rawBody.filter { !$0.isEmpty && !$0.hasPrefix("… more than ") }
        let url = baseURL(tab.built?.url ?? tab.address)
        let key = SnapshotKey(tab: tab.id, filter: filter, viewportOnly: viewportOnly, selector: selector, coords: coords, maxItems: maxItems)
        let previous = snapshots[key]
        snapshots[key] = SnapshotState(url: url, header: header, lines: body)

        guard diff else { return }
        guard let previous, previous.url == url else {
            out["diff"] = false
            out["unchanged"] = false
            return
        }
        if body == previous.lines {
            out["diff"] = true
            out["unchanged"] = true
            out["page"] = header + "\n(unchanged)"
            return
        }
        let prevSet = Set(previous.lines)
        let currSet = Set(body)
        // A +/- list cannot represent reordering or a change in multiplicity.
        // Send the full page whenever the common subsequences differ.
        guard previous.lines.lazy.filter({ currSet.contains($0) })
            .elementsEqual(body.lazy.filter { prevSet.contains($0) }) else {
            out["diff"] = false
            out["unchanged"] = false
            return
        }
        let added = body.filter { !prevSet.contains($0) }
        let removed = previous.lines.filter { !currSet.contains($0) }
        var deltaLines = [header, "(diff: +\(added.count) / -\(removed.count) of \(body.count))"]
        deltaLines.append(contentsOf: added.map { "+ " + $0 })
        deltaLines.append(contentsOf: removed.map { "- " + $0 })
        let deltaText = deltaLines.joined(separator: "\n")
        if deltaText.count < fullPage.count {
            out["diff"] = true
            out["unchanged"] = false
            out["added"] = added.count
            out["removed"] = removed.count
            out["page"] = deltaText
        } else {
            out["diff"] = false
            out["unchanged"] = false
        }
    }

    // MARK: - numeric & mark helpers

    static func double(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }

    static func doubles(_ value: Any?) -> [Double]? {
        if let ds = value as? [Double] { return ds }
        if let ns = value as? [NSNumber] { return ns.map(\.doubleValue) }
        if let arr = value as? [Any] {
            let parsed = arr.compactMap { double($0) }
            return parsed.count == arr.count ? parsed : nil
        }
        return nil
    }

    struct Mark: Sendable {
        let ref: String
        let rect: CGRect
    }

    static func parseMarks(_ raw: Any?) -> [Mark] {
        guard let list = raw as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let ref = item["ref"] as? String,
                  let x = double(item["x"]),
                  let y = double(item["y"]),
                  let w = double(item["w"]),
                  let h = double(item["h"]),
                  w >= 1, h >= 1 else { return nil }
            return Mark(ref: ref, rect: CGRect(x: x, y: y, width: w, height: h))
        }
    }

    /// URL string stripped of `#fragment` (hash moves preserve `window.__claude`).
    static func baseURL(_ url: URL?) -> String {
        guard let s = url?.absoluteString, !s.isEmpty else { return "" }
        return s.firstIndex(of: "#").map { String(s[..<$0]) } ?? s
    }

    /// True when two http(s) URLs match in scheme, host, effective port, path,
    /// and query (differing at most by `#fragment`).
    static func sameDocument(_ a: URL, _ b: URL) -> Bool {
        guard let ca = URLComponents(url: a, resolvingAgainstBaseURL: true),
              let cb = URLComponents(url: b, resolvingAgainstBaseURL: true) else { return false }
        let schemeA = (ca.scheme ?? "").lowercased(), schemeB = (cb.scheme ?? "").lowercased()
        guard schemeA == schemeB, schemeA == "http" || schemeA == "https" else { return false }
        let hostA = (ca.host ?? "").lowercased(), hostB = (cb.host ?? "").lowercased()
        guard hostA == hostB else { return false }
        func effectivePort(_ c: URLComponents, scheme: String) -> Int {
            c.port ?? (scheme == "https" ? 443 : 80)
        }
        guard effectivePort(ca, scheme: schemeA) == effectivePort(cb, scheme: schemeB) else { return false }
        let pathA = ca.percentEncodedPath.isEmpty ? "/" : ca.percentEncodedPath
        let pathB = cb.percentEncodedPath.isEmpty ? "/" : cb.percentEncodedPath
        guard pathA == pathB else { return false }
        return ca.percentEncodedQuery == cb.percentEncodedQuery
    }

    static func isWarm(tab: Tab, frame: WKFrameInfo?, web: WKWebView) -> Bool {
        if let frame {
            guard let fid = frameID(frame) else { return false }
            let url = baseURL(frame.request.url)
            guard !url.isEmpty, let entry = warmFar[tab.id]?[fid] else { return false }
            return entry.web === web && entry.url == url
        }
        let url = baseURL(web.url)
        guard !url.isEmpty, let entry = warmMain[tab.id] else { return false }
        return entry.web === web && entry.url == url
    }

    static func markWarm(tab: Tab, frame: WKFrameInfo?, web: WKWebView) {
        if let frame {
            guard let fid = frameID(frame) else { return }
            let url = baseURL(frame.request.url)
            guard !url.isEmpty else { return }
            warmFar[tab.id, default: [:]][fid] = WarmFrame(web: web, url: url)
            return
        }
        let url = baseURL(web.url)
        guard !url.isEmpty else { return }
        warmMain[tab.id] = WarmFrame(web: web, url: url)
    }

    static func clearWarm(_ tabID: Tab.ID, frame: WKFrameInfo? = nil) {
        if let frame, let fid = frameID(frame) {
            warmFar[tabID]?.removeValue(forKey: fid)
            return
        }
        warmMain[tabID] = nil
        warmFar[tabID] = nil
    }

    /// WebKit told to take the page for visible whenever its window is up,
    /// whatever covers the window — or to go by that again. It looks again
    /// at the next word about the window, so one is given.
    static func visible(_ web: WKWebView, _ on: Bool) {
        let set = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard web.responds(to: set) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(web.method(for: set), to: Setter.self)(web, set, !on)
        if let window = web.window {
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
    }

    /// The places code could end with a statement whose value is the
    /// answer: split after each `;` or line from the end, the part after it
    /// taken as an expression — `const a = 1; a + 1` answers 2. Only splits
    /// whose last part could be an expression at all; whether it is, WebKit
    /// says by refusing the ones that aren't (see a.js).
    static func lastStatements(of code: String) -> [(String, String)] {
        let words: Set<String> = ["const", "let", "var", "if", "for", "while", "do", "switch", "try",
                                  "return", "throw", "function", "class", "import", "export", "break", "continue"]
        var found: [(String, String)] = []
        var text = code
        while let end = text.last, end == ";" || end.isWhitespace { text.removeLast() }
        var cut = text.endIndex
        while found.count < 24, let split = text[..<cut].lastIndex(where: { $0 == ";" || $0 == "\n" }) {
            cut = split
            let last = text[text.index(after: split)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !last.isEmpty, !last.hasPrefix("}"), !last.hasPrefix("//") else { continue }
            let first = last.prefix { $0.isLetter }
            guard !words.contains(String(first)) else { break }
            found.append((String(text[...split]), last))
        }
        return found
    }

    /// navigator.mediaDevices gone from the pages these preferences make.
    static func withoutCapture(_ preferences: WKPreferences) {
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        for name in ["_setMediaDevicesEnabled:", "_setMediaStreamEnabled:"] {
            let set = NSSelectorFromString(name)
            guard preferences.responds(to: set) else { continue }
            unsafeBitCast(preferences.method(for: set), to: Setter.self)(preferences, set, false)
        }
    }

    /// Frame aliases per tab — f1, f2 … by WebKit's frame id — so a ref read
    /// in a frame stays good for the frame's life.
    static var aliases: [Tab.ID: [UInt64: String]] = [:]

    /// f2.r7 → ("f2", "r7").
    static func far(_ ref: String) -> (alias: String, ref: String)? {
        let clean = ref.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        guard let dot = clean.firstIndex(of: "."), clean.hasPrefix("f") else { return nil }
        let alias = String(clean[..<dot]), local = String(clean[clean.index(after: dot)...])
        guard alias.dropFirst().allSatisfy(\.isNumber), local.hasPrefix("r") else { return nil }
        return (alias, local)
    }

    /// A property of WebKit's own, by name — asked first: a name a later
    /// WebKit dropped would otherwise throw where Swift can't catch it, and
    /// every read of every page would take the browser down with it.
    private static func kvc(_ object: Any?, _ key: String) -> Any? {
        guard let object = object as? NSObject, object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key)
    }

    private static func frameID(_ info: WKFrameInfo) -> UInt64? {
        (kvc(kvc(info, "_handle"), "frameID") as? NSNumber)?.uint64Value
    }

    /// The frames of the page from another site than the one they are in —
    /// what the page's own reading can't look into — with their aliases.
    static func farFrames(of tab: Tab, _ then: @escaping ([(alias: String, info: WKFrameInfo)]) -> Void) {
        let web = tab.web
        let list = NSSelectorFromString("_frames:")
        guard web.responds(to: list) else { then([]); return }
        let done: @convention(block) (AnyObject?) -> Void = { root in
            MainActor.assumeIsolated {
                var found: [(alias: String, info: WKFrameInfo)] = []
                @MainActor func origin(_ o: WKSecurityOrigin) -> String { "\(o.`protocol`)://\(o.host):\(o.port)" }
                @MainActor func walk(_ node: NSObject?, parent: String?) {
                    guard let info = kvc(node, "info") as? WKFrameInfo else { return }
                    let here = origin(info.securityOrigin)
                    if let parent, here != parent || here.hasPrefix("://"), let id = frameID(info) {
                        var known = aliases[tab.id] ?? [:]
                        let alias = known[id] ?? "f\(known.count + 1)"
                        known[id] = alias
                        aliases[tab.id] = known
                        found.append((alias, info))
                    }
                    for child in (kvc(node, "childFrames") as? [NSObject]) ?? [] { walk(child, parent: here) }
                }
                walk(root as? NSObject, parent: nil)
                then(found)
            }
        }
        web.perform(list, with: done)
    }

    /// The frame an alias names, if it is still in the page.
    static func frame(_ alias: String, of tab: Tab, _ then: @escaping (WKFrameInfo?) -> Void) {
        farFrames(of: tab) { frames in then(frames.first { $0.alias == alias }?.info) }
    }

    /// A rect in a frame's own coordinates, in the page's.
    static func onPage(_ rect: CGRect, from frame: WKFrameInfo, in web: WKWebView, _ then: @escaping (CGRect) -> Void) {
        let convert = NSSelectorFromString("_convertRect:fromFrame:toMainFrameCoordinates:")
        guard web.responds(to: convert) else { then(rect); return }
        typealias Convert = @convention(c) (AnyObject, Selector, CGRect, WKFrameInfo, @convention(block) (CGRect, NSError?) -> Void) -> Void
        let done: @convention(block) (CGRect, NSError?) -> Void = { place, _ in
            MainActor.assumeIsolated { then(place) }
        }
        unsafeBitCast(web.method(for: convert), to: Convert.self)(web, convert, rect, frame, done)
    }

    /// A line a frame read, with the frame's alias on its refs and its place
    /// moved into the page — off the page's screen, it says so.
    static func moved(_ line: String, to alias: String, by offset: CGPoint, within viewport: CGSize) -> String {
        var line = line.replacingOccurrences(of: #"\[(r\d+)\]"#, with: "[\(alias).$1]", options: .regularExpression)
        if let at = line.range(of: #" @(-?\d+),(-?\d+)$"#, options: .regularExpression) {
            let numbers = line[at].dropFirst(2).split(separator: ",").compactMap { Double($0) }
            if numbers.count == 2 {
                let x = numbers[0] + offset.x, y = numbers[1] + offset.y
                let inside = x >= 0 && y >= 0 && x <= viewport.width && y <= viewport.height
                line.replaceSubrange(at, with: inside ? " @\(Int(x.rounded())),\(Int(y.rounded()))" : " (offscreen)")
            }
        }
        return line
    }

    /// Once WebKit has handed the page every mouse event sent so far.
    static func afterMouse(_ web: WKWebView, _ then: @escaping () -> Void) {
        let wait = NSSelectorFromString("_doAfterProcessingAllPendingMouseEvents:")
        guard web.responds(to: wait) else { then(); return }
        let done: @convention(block) () -> Void = {
            MainActor.assumeIsolated { then() }
        }
        web.perform(wait, with: done)
    }

    /// The object WebKit has the pointer's moves go to: the owner of one of
    /// the view's tracking areas that isn't the view.
    static func tracker(of web: WKWebView) -> NSObject? {
        web.trackingAreas.lazy.compactMap { $0.owner as? NSObject }.first {
            $0 !== web && $0.responds(to: #selector(NSResponder.mouseMoved(with:)))
        }
    }
}

// MARK: - off-MainActor image & recording encoding

extension Agent {
    struct SnapshotResult: Sendable {
        let path: String?
        let base64: String?
        let bytes: Int
        let format: String
    }

    /// Resize, composite onto white, optionally draw Set-of-Mark `[rN]` badges,
    /// encode as JPEG or WebP, and either write directly to `path` or base64-encode
    /// off `@MainActor` using only CoreGraphics, CoreText, and ImageIO.
    nonisolated static func encodeSnapshot(
        _ image: CGImage,
        width: Int,
        height: Int,
        quality: Double,
        format: String = "jpeg",
        marks: [Mark] = [],
        cropOrigin: CGPoint = .zero,
        density: Double = 1.0,
        path: String? = nil
    ) -> SnapshotResult? {
        guard !Task.isCancelled, width > 0, height > 0 else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)

        if !marks.isEmpty {
            drawSetOfMarks(marks, in: context, width: width, height: height, cropOrigin: cropOrigin, density: density)
        }

        guard !Task.isCancelled, let rendered = context.makeImage() else { return nil }

        func encode(typeIdentifier: CFString) -> Data? {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, typeIdentifier, 1, nil) else {
                return nil
            }
            let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
            CGImageDestinationAddImage(destination, rendered, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return data as Data
        }

        var actualFormat = format == "webp" ? "webp" : "jpeg"
        var encodedData: Data?
        if actualFormat == "webp" {
            encodedData = encode(typeIdentifier: UTType.webP.identifier as CFString)
            if encodedData == nil {
                actualFormat = "jpeg"
            }
        }
        if encodedData == nil {
            encodedData = encode(typeIdentifier: UTType.jpeg.identifier as CFString)
            actualFormat = "jpeg"
        }
        guard !Task.isCancelled, let data = encodedData else { return nil }

        if let path, !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tmpPath = "\(url.path).tmp-\(UUID().uuidString)"
            let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
            guard fd >= 0 else { return nil }
            _ = fchmod(fd, mode_t(0o600))
            let wroteAll: Bool = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return raw.count == 0 }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base + written, raw.count - written)
                    if n > 0 {
                        written += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
            let closedOK = Darwin.close(fd) == 0
            guard wroteAll, closedOK, Darwin.rename(tmpPath, url.path) == 0 else {
                _ = Darwin.unlink(tmpPath)
                return nil
            }
            return SnapshotResult(path: url.path, base64: nil, bytes: data.count, format: actualFormat)
        }
        return SnapshotResult(path: nil, base64: data.base64EncodedString(), bytes: data.count, format: actualFormat)
    }

    /// Draws compact high-contrast Set-of-Mark bounding boxes and `[rN]` pill
    /// labels directly onto `context` (bottom-left CG origin) off `@MainActor`.
    nonisolated private static func drawSetOfMarks(
        _ marks: [Mark],
        in context: CGContext,
        width: Int,
        height: Int,
        cropOrigin: CGPoint,
        density: Double
    ) {
        let palette: [CGColor] = [
            CGColor(red: 0.92, green: 0.34, blue: 0.08, alpha: 0.92),
            CGColor(red: 0.10, green: 0.50, blue: 0.92, alpha: 0.92),
            CGColor(red: 0.12, green: 0.64, blue: 0.32, alpha: 0.92),
            CGColor(red: 0.66, green: 0.22, blue: 0.84, alpha: 0.92),
            CGColor(red: 0.86, green: 0.16, blue: 0.36, alpha: 0.92),
        ]
        let labelWhite = CGColor(gray: 1, alpha: 1)
        let fontSize: CGFloat = max(9, min(12, CGFloat(11.0 * max(0.75, min(1.0, density)))))
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: labelWhite,
        ]
        var placedBadges: [CGRect] = []
        let imgW = CGFloat(width), imgH = CGFloat(height)
        let scale = CGFloat(density)

        for (index, mark) in marks.prefix(160).enumerated() {
            if Task.isCancelled { return }
            let bx = (mark.rect.minX - cropOrigin.x) * scale
            let bw = mark.rect.width * scale
            let bh = mark.rect.height * scale
            let by = imgH - (mark.rect.maxY - cropOrigin.y) * scale
            let box = CGRect(x: bx, y: by, width: bw, height: bh)
            guard box.maxX > 0, box.maxY > 0, box.minX < imgW, box.minY < imgH else { continue }

            let color = palette[index % palette.count]
            context.setStrokeColor(color)
            context.setLineWidth(max(1.0, min(1.8, 1.5 * scale)))
            context.stroke(box.intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH)))

            let text = "[\(mark.ref)]"
            guard let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary) else { continue }
            let ctLine = CTLineCreateWithAttributedString(attrStr)
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let tw = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
            let th = ceil(ascent + descent)
            let padX: CGFloat = 3, padY: CGFloat = 1.5
            let pillW = ceil(tw) + padX * 2
            let pillH = th + padY * 2
            var px = max(1, min(imgW - pillW - 1, box.minX))
            var py = max(1, min(imgH - pillH - 1, box.maxY - pillH))
            var badge = CGRect(x: px, y: py, width: pillW, height: pillH)
            // Nudge badge slightly right/down if colliding with an already placed badge.
            for _ in 0..<4 where placedBadges.contains(where: { $0.intersects(badge) }) {
                px = min(imgW - pillW - 1, px + pillW + 2)
                if px + pillW >= imgW - 1 {
                    px = max(1, min(imgW - pillW - 1, box.minX))
                    py = max(1, py - pillH - 2)
                }
                badge = CGRect(x: px, y: py, width: pillW, height: pillH)
            }
            placedBadges.append(badge)
            context.setFillColor(color)
            context.addPath(CGPath(roundedRect: badge, cornerWidth: 3, cornerHeight: 3, transform: nil))
            context.fillPath()
            context.saveGState()
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: badge.minX + padX, y: badge.minY + padY + descent)
            CTLineDraw(ctLine, context)
            context.restoreGState()
        }
    }

    /// Compatibility wrapper for callers expecting a base64 JPEG string.
    nonisolated static func encodeJPEG(_ image: CGImage, width: Int, height: Int, quality: Double) -> String? {
        encodeSnapshot(image, width: width, height: height, quality: quality, format: "jpeg")?.base64
    }

    struct GIFFailure: LocalizedError, Sendable {
        let errorDescription: String?
    }

    struct GIFFrame: Sendable {
        let jpegBase64: String
        let pageWidth: Double?
        let click: [Double]?
        let drag: [Double]?
        let label: String?
    }

    struct GIFOptions: Sendable {
        let showClickIndicators: Bool
        let showDragPaths: Bool
        let showActionLabels: Bool
        let showProgressBar: Bool
    }

    /// Output paths currently being written asynchronously so concurrent `a.gif`
    /// calls with the same filename never collide before the file hits disk.
    static var pendingGIFPaths: Set<String> = []

    /// Frames — a JPEG each, with what was done: a label, a click, a drag —
    /// into one looping GIF, no wider than 960 points. Returns its size.
    /// Runs entirely off `@MainActor` with CoreGraphics, ImageIO, and CoreText.
    nonisolated static func encodeGIF(_ frames: [GIFFrame], options: GIFOptions, to file: URL) throws -> Int {
        var pictures: [(CGImage, GIFFrame)] = []
        pictures.reserveCapacity(frames.count)
        for frame in frames {
            if Task.isCancelled { throw CancellationError() }
            guard let data = Data(base64Encoded: frame.jpegBase64),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            pictures.append((image, frame))
        }
        guard let first = pictures.first?.0, first.width > 0, first.height > 0 else {
            throw GIFFailure(errorDescription: "no frame could be read")
        }
        let fit = min(1, 960 / CGFloat(first.width))
        let width = max(1, Int(CGFloat(first.width) * fit))
        let height = max(1, Int(CGFloat(first.height) * fit))
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let out = CGImageDestinationCreateWithURL(file as CFURL, UTType.gif.identifier as CFString, pictures.count, nil)
        else { throw GIFFailure(errorDescription: "no GIF writer") }
        CGImageDestinationSetProperties(out, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let orange = CGColor(red: 0.96, green: 0.45, blue: 0.1, alpha: 1)
        let orangeFill = orange.copy(alpha: 0.3) ?? orange
        let dragRed = CGColor(red: 0.9, green: 0.15, blue: 0.15, alpha: 1)
        let plateFill = CGColor(gray: 0, alpha: 0.78)
        let labelWhite = CGColor(gray: 1, alpha: 1)
        let labelFont = CTFontCreateUIFontForLanguage(.emphasizedSystem, 15, nil)
            ?? CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 15, nil)
        let labelAttrs: [CFString: Any] = [
            kCTFontAttributeName: labelFont,
            kCTForegroundColorAttributeName: labelWhite,
        ]
        for (index, (image, frame)) in pictures.enumerated() {
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: file)
                throw CancellationError()
            }
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { continue }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            // The frame's own pixels to the page's: a frame may be smaller.
            let pageWidth = frame.pageWidth.flatMap { $0 > 0 ? $0 : nil } ?? Double(image.width)
            let across = pageWidth > 0 ? CGFloat(width) / CGFloat(pageWidth) : 1
            let point = { (x: Double, y: Double) in CGPoint(x: CGFloat(x) * across, y: CGFloat(height) - CGFloat(y) * across) }
            if options.showClickIndicators, let click = frame.click, click.count == 2 {
                let at = point(click[0], click[1])
                context.setFillColor(orangeFill)
                context.fillEllipse(in: CGRect(x: at.x - 16, y: at.y - 16, width: 32, height: 32))
                context.setStrokeColor(orange)
                context.setLineWidth(3)
                context.strokeEllipse(in: CGRect(x: at.x - 16, y: at.y - 16, width: 32, height: 32))
            }
            if options.showDragPaths, let drag = frame.drag, drag.count == 4 {
                let from = point(drag[0], drag[1]), to = point(drag[2], drag[3])
                context.setStrokeColor(dragRed)
                context.setLineWidth(3)
                context.move(to: from); context.addLine(to: to); context.strokePath()
                let angle = atan2(to.y - from.y, to.x - from.x)
                for turn in [CGFloat.pi * 0.8, -CGFloat.pi * 0.8] {
                    context.move(to: to)
                    context.addLine(to: CGPoint(x: to.x + 14 * cos(angle + turn), y: to.y + 14 * sin(angle + turn)))
                }
                context.strokePath()
            }
            if options.showActionLabels, let label = frame.label, !label.isEmpty,
               let attrText = CFAttributedStringCreate(kCFAllocatorDefault, String(label.prefix(80)) as CFString, labelAttrs as CFDictionary) {
                let ctLine = CTLineCreateWithAttributedString(attrText)
                var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
                let textWidth = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
                let textHeight = ceil(ascent + descent)
                let plate = CGRect(x: 12, y: CGFloat(height) - 12 - textHeight - 12, width: ceil(textWidth) + 20, height: textHeight + 12)
                context.setFillColor(plateFill)
                context.addPath(CGPath(roundedRect: plate, cornerWidth: 7, cornerHeight: 7, transform: nil))
                context.fillPath()
                context.saveGState()
                context.textMatrix = .identity
                context.textPosition = CGPoint(x: plate.minX + 10, y: plate.minY + 6 + descent)
                CTLineDraw(ctLine, context)
                context.restoreGState()
            }
            if options.showProgressBar {
                context.setFillColor(orange)
                context.fill(CGRect(x: 0, y: 0, width: CGFloat(width) * CGFloat(index + 1) / CGFloat(pictures.count), height: 5))
            }
            guard let drawn = context.makeImage() else { continue }
            let delay = index == pictures.count - 1 ? 1.6 : 0.9
            CGImageDestinationAddImage(out, drawn, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        guard !Task.isCancelled else {
            try? FileManager.default.removeItem(at: file)
            throw CancellationError()
        }
        guard CGImageDestinationFinalize(out) else {
            try? FileManager.default.removeItem(at: file)
            throw GIFFailure(errorDescription: "the GIF writer failed")
        }
        return (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
    }
}
