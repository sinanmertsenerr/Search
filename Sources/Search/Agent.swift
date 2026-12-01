import AppKit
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
        case "a.wait", "a.navigate", "a.open": return (request["seconds"] as? Double ?? 20) + 5
        case "a.batch": return 170
        default: return verb.hasPrefix("a.") ? 30 : nil
        }
    }

    /// Whether Claude may see and use a tab at all: one of its own, or at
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

    /// Ready to be read or used: awake, in a window so it is laid out, and
    /// a page in front of someone as far as it can tell (see `engage`).
    private func ready(_ tab: Tab) {
        tab.wake()
        if tab.web.window == nil || Backstage.holds(tab.web) { house(tab, any: true) }
        engage(tab)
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
        for key in ["filter", "ref", "query", "value", "dx", "dy", "x", "y", "max", "selector", "files", "toRef", "toX", "toY"] {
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
                for key in ["filter", "query", "max"] { if let value = request[key] { arguments[key] = value } }
                var parts = Array(repeating: [String](), count: frames.count)
                var left = frames.count
                for (index, frame) in frames.enumerated() {
                    self.runPage(verb, arguments, on: tab, in: frame.info) { result in
                        let lines: [String] = {
                            guard case .success(let got) = result else { return [] }
                            if verb == "a.find" { return got["found"] as? [String] ?? [] }
                            return (got["page"] as? String ?? "").split(separator: "\n").dropFirst(2).map(String.init)
                        }()
                        Agent.onPage(.zero, from: frame.info, in: tab.web) { origin in
                            let viewport = tab.web.bounds.size
                            parts[index] = lines.map { Agent.moved($0, to: frame.alias, by: origin.origin, within: viewport) }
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
                            }
                            then(.success(out))
                        }
                    }
                }
            }
        }
    }

    func agent(_ verb: String, _ request: [String: Any], browser: Browser, ticket: Ticket, _ answer: @escaping ([String: Any]) -> Void) {
        let yours = browser.prefs.claude >= .yours
        let noTab: [String: Any] = ["error": yours
            ? "no tab “\(request["id"] as? String ?? "")” Claude can use — see a.tabs (private tabs and extensions' pages are never Claude's)"
            : "no tab — Claude can use only the tabs it opened; Settings › General › “Let Claude use Search” set to “Your tabs too” lets it use yours"]
        let reply: (Result<[String: Any], Agent.Failure>) -> Void = { result in
            switch result {
            case .success(let out): answer(out)
            case .failure(let error): answer(["error": error.said])
            }
        }

        switch verb {
        case "a.tabs":
            // Only what Claude may use: below “Your tabs too”, your tabs'
            // addresses and titles are not its to see either.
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
            if request["wait"] as? Bool == false { answer(describe(tab)); return }
            wait(for: tab, until: Date().addingTimeInterval(request["seconds"] as? Double ?? 20), ticket: ticket) { [weak self] out in
                answer(self?.decorated(out, tab) ?? out)
            }

        case "a.show":
            guard yours else {
                answer(["error": "showing a tab takes your window — only with “Let Claude use Search” set to “Your tabs too”"])
                return
            }
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            // In your window: at its size, or at the size Claude gave the
            // tab, in the middle of it (see StageView).
            browser.select(tab)
            answer(describe(tab))

        case "a.close":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard tab.bench else { answer(["error": "Claude closes only the tabs it opened"]); return }
            browser.close(tab)
            forget(tab)
            answer(["closed": Bench.short(tab)])

        case "a.resize":
            // A tab of Claude's at any size: a phone's, a tablet's, a wide
            // screen's — in its room, or in front of you, where the stage
            // shows it at that size in the middle of the page's place, as a
            // browser's responsive design mode does (see StageView). A tab
            // in front used to be refused, and a sized one brought there took
            // your window's size: a click on Claude's tab, to watch its phone
            // layout, was the end of the phone layout. Yours take the size of
            // your window.
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard tab.bench else {
                answer(["error": "only Claude's own tabs can be resized — yours follow your window; tabs_create opens one of Claude's at any size, as a phone with mobile"])
                return
            }
            guard let size = Agent.size(request) else { answer(["error": "a.resize needs width and height, 200 to 4000"]); return }
            Agent.sizes[tab.id] = size
            // A phone's user agent, or the Mac's again. A page reads it as it
            // loads — the server picks its markup by it, scripts decide once
            // — so a change of it loads the page again, as Safari's Develop ›
            // User Agent does: without that, the page was the one served to a
            // Mac, at a phone's width.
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
            // Answered once the page has laid itself out at its new size: the
            // answer used to come before the page had heard of it, and what
            // Claude read or pictured next could still be the old layout.
            let told: () -> Void = {
                tab.web.callAsyncJavaScript(Agent.laidOut, arguments: [:], in: nil, in: Web.world) { result in
                    MainActor.assumeIsolated {
                        let seen = ((try? result.get()) as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
                        var out: [String: Any] = ["ok": true, "width": Int(size.width), "height": Int(size.height),
                                                  "mobile": !(tab.web.customUserAgent ?? "").isEmpty, "front": front, "reloaded": reload]
                        if seen.count == 2 { out["page"] = seen }
                        answer(out)
                    }
                }
            }
            guard reload else { return told() }
            let limit = Date().addingTimeInterval(request["seconds"] as? Double ?? 20)
            let mark = UUID().uuidString
            tab.web.evaluateJavaScript("window.__claudeOld = '\(mark)'", in: nil, in: Web.world) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !ticket.cancelled else { return }
                    Agent.clearWarm(tab.id)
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
                answer(decorated(describe(tab), tab))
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
                    answer(decorated(out, tab))
                    return
                }
                Agent.clearWarm(tab.id)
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
            let limit = Date().addingTimeInterval(request["seconds"] as? Double ?? 20)
            if isHashOnly, let target = url {
                tab.web.callAsyncJavaScript(Agent.hashNavigate, arguments: ["target": target.absoluteString], in: nil, in: Web.world) { [weak self] result in
                    MainActor.assumeIsolated {
                        guard let self, !ticket.cancelled else { return }
                        switch result {
                        case .success(let value):
                            if tab.loading || (tab.built?.isLoading ?? false) {
                                self.wait(for: tab, until: limit, ticket: ticket) { [weak self] out in answer(self?.decorated(out, tab) ?? out) }
                                return
                            }
                            var out = self.describe(tab)
                            if let resolved = (value as? [String: Any])?["url"] as? String, !resolved.isEmpty {
                                out["url"] = resolved
                            }
                            answer(self.decorated(out, tab))
                        case .failure:
                            tab.go(to: target)
                            self.wait(for: tab, until: limit, ticket: ticket) { [weak self] out in answer(self?.decorated(out, tab) ?? out) }
                        }
                    }
                }
                return
            }
            // The page there now is marked, in Search's world, so the new one
            // is known by not having the mark — even one that loads before
            // anyone sees it loading, as a page from this Mac does. A mark of
            // this call's own: back or forward can bring a page out of
            // WebKit's back-forward cache with an older call's mark still on
            // it, and a plain one had that page waited on for the whole cap.
            let mark = UUID().uuidString
            let beforeURL = currentURL
            tab.web.evaluateJavaScript("window.__claudeOld = '\(mark)'", in: nil, in: Web.world) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !ticket.cancelled else { return }
                    let wasLoading = tab.loading || (tab.built?.isLoading ?? false)
                    Agent.clearWarm(tab.id)
                    switch to {
                    case "back": tab.back()
                    case "forward": tab.forward()
                    case "reload": tab.reload()
                    // Every file checked with the server, what a service
                    // worker kept dropped: what a developer means after
                    // changing a file (⇧⌘R).
                    case "hard": tab.hardReload()
                    // The site's whole cache emptied first, for a server
                    // that says a changed file hasn't changed.
                    case "empty": tab.reloadEmptied()
                    default: if let url { tab.go(to: url) }
                    }
                    if !wasLoading && to != "hard" && to != "empty" && (tab.loading || (tab.built?.isLoading ?? false)) {
                        self.wait(for: tab, until: limit, ticket: ticket) { [weak self] out in answer(self?.decorated(out, tab) ?? out) }
                        return
                    }
                    self.arrived(tab, unmarked: mark, within: to == "empty" ? 5 : to == "hard" ? 3 : 1.5,
                                 movedFrom: (to == "back" || to == "forward") ? beforeURL : nil,
                                 ticket: ticket) { [weak self] in
                        self?.wait(for: tab, until: limit, ticket: ticket) { [weak self] out in answer(self?.decorated(out, tab) ?? out) }
                    }
                }
            }

        case "a.wait":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            ready(tab)
            let limit = Date().addingTimeInterval(request["seconds"] as? Double ?? 10)
            let selector = request["selector"] as? String
            let text = request["text"] as? String
            let idle = request["idle"] as? Bool == true
            guard selector != nil || text != nil || idle else {
                wait(for: tab, until: limit, ticket: ticket) { [weak self] out in answer(self?.decorated(out, tab) ?? out) }
                return
            }
            if idle {
                var quiet: Date?
                func pollIdle() {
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
                                    // Open longer than a page's request takes: a
                                    // stream, a long poll — not waited on, and said.
                                    if let long = (value as? [String: Any])?["long"] as? Int, long > 0 { out["longRequests"] = long }
                                    answer(out)
                                    return
                                }
                                if quiet == nil { quiet = Date() }
                            default: quiet = nil
                            }
                            guard Date() < limit else { answer(["error": "the page kept loading or fetching for the whole wait", "timeout": true]); return }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { pollIdle() }
                        }
                    }
                }
                pollIdle()
                return
            }
            var checkedOnce = false
            func watch() {
                guard !ticket.cancelled else { return }
                let remaining = limit.timeIntervalSinceNow
                if checkedOnce && remaining <= 0 {
                    answer(["error": "not there after the wait", "timeout": true])
                    return
                }
                checkedOnce = true
                guard let web = tab.built else {
                    answer(["error": "tab is gone"])
                    return
                }
                let sliceMs = remaining > 0 ? max(1, Int(min(remaining, 5.0) * 1000)) : 0
                web.callAsyncJavaScript(
                    Agent.watchPresent,
                    arguments: ["selector": selector ?? "", "text": text ?? "", "timeoutMs": sliceMs],
                    in: nil,
                    in: Web.world
                ) { result in
                    MainActor.assumeIsolated {
                        guard !ticket.cancelled else { return }
                        switch result {
                        case .success(let value):
                            if let dict = value as? [String: Any] {
                                if dict["found"] as? Bool == true { answer(["ok": true]); return }
                                if let err = dict["syntaxError"] as? String { answer(["error": err]); return }
                            } else if value as? Bool == true {
                                answer(["ok": true])
                                return
                            }
                            guard Date() < limit else {
                                answer(["error": "not there after the wait", "timeout": true])
                                return
                            }
                            watch()
                        case .failure(let error):
                            let msg = Agent.said(error)
                            // A selector that can't be read never will be.
                            if msg.contains("SyntaxError") { answer(["error": msg]); return }
                            // Navigation or frame swap interrupted JS — retry until deadline.
                            guard Date() < limit else {
                                answer(["error": "not there after the wait", "timeout": true])
                                return
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { watch() }
                        }
                    }
                }
            }
            watch()

        case "a.read", "a.find", "a.text", "a.fill", "a.scroll", "a.focus", "a.upload":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            ready(tab)
            (verb == "a.read" || verb == "a.find" ? everywhere : page)(verb, request, tab) { result in
                if case .success(var out) = result, out["error"] == nil, verb == "a.read" || verb == "a.text" {
                    out["tab"] = Bench.short(tab)
                    answer(out)
                    return
                }
                reply(result)
            }

        case "a.click", "a.hover":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            ready(tab)
            point(on: tab, request) { [weak self] spot, found in
                guard let self else { return }
                guard let spot else { answer(["error": found["error"] as? String ?? "nowhere to click"]); return }
                if verb == "a.hover" {
                    self.mouse(tab.web, at: spot, kinds: [.mouseMoved], clicks: 1, mods: [])
                    // Answered once the page has had it: the next look finds
                    // the menu the hover opened. A page in your window while
                    // Search isn't in front takes no hover from WebKit — the
                    // window isn't key — so it is told the pointer's events
                    // itself: a menu opened by script opens, one made of CSS
                    // :hover alone can't, and the answer says so.
                    Agent.afterMouse(tab.web) {
                        self.run(Agent.hoverCheck, ["x": found["x"] ?? 0, "y": found["y"] ?? 0], on: tab, in: .page) { result in
                            var out: [String: Any] = ["ok": true, "at": found["at"] ?? []]
                            if case .success(let seen) = result, seen["hovered"] as? Bool == false {
                                out["note"] = "Search's window isn't in front, so this page of yours can't be given CSS :hover — it heard the pointer's events; a menu that opens with CSS alone may stay shut (a tab of Claude's own has no such limit)"
                            }
                            answer(out)
                        }
                    }
                    return
                }
                // A select's list is AppKit's menu, which holds the whole app
                // until someone picks from it: chosen with a.fill instead.
                if let options = found["select"] as? [String] {
                    answer(["error": "that is a select — choose with form_input (ref \(found["selectRef"] ?? "?")) and one of: " + options.joined(separator: " | ")])
                    return
                }
                let button = request["button"] as? String ?? "left"
                let mods = Agent.flags(request["mods"])
                if button == "right" {
                    // A real right-click opens a menu the same way: the page
                    // hears the events instead.
                    self.run(Agent.contextMenu, ["x": found["x"] ?? 0, "y": found["y"] ?? 0], on: tab, in: .page) { _ in
                        answer(["ok": true, "at": found["at"] ?? []])
                    }
                    return
                }
                let count = button == "double" ? 2 : button == "triple" ? 3 : 1
                let shouldSettle = request["settle"] as? Bool ?? true
                let press = { (at: NSPoint, found: [String: Any]) in
                    for n in 1...count {
                        self.mouse(tab.web, at: at, kinds: [.leftMouseDown, .leftMouseUp], clicks: n, mods: mods)
                    }
                    var out: [String: Any] = ["ok": true, "at": found["at"] ?? []]
                    if let note = found["note"] as? String { out["note"] = note }
                    self.settled(tab, out, wait: shouldSettle, flushMouse: !shouldSettle, ticket: ticket, answer)
                }
                // The pointer arrives first, as a hand's does — and what that
                // sets off can move the target: a menu open from the last
                // hover closes, and a button below it rises. An element named
                // by ref or selector is looked for again once the page has
                // had the move, and pressed where it is now.
                self.mouse(tab.web, at: spot, kinds: [.mouseMoved], clicks: 1, mods: mods)
                guard request["ref"] != nil || request["selector"] != nil else { press(spot, found); return }
                Agent.afterMouse(tab.web) {
                    self.point(on: tab, request) { again, refound in
                        guard let again else { press(spot, found); return }
                        if hypot(again.x - spot.x, again.y - spot.y) > 1 {
                            self.mouse(tab.web, at: again, kinds: [.mouseMoved], clicks: 1, mods: mods)
                        }
                        press(again, refound)
                    }
                }
            }

        case "a.drag":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            ready(tab)
            var to: [String: Any] = [:]
            if let ref = request["toRef"] { to["ref"] = ref }
            if let x = request["toX"], let y = request["toY"] { to["x"] = x; to["y"] = y }
            guard !to.isEmpty else { answer(["error": "a.drag needs where to: toRef, or toX and toY"]); return }
            point(on: tab, request) { [weak self] start, from in
                guard let self, let start else { answer(["error": from["error"] as? String ?? "nowhere to start"]); return }
                self.point(on: tab, to) { end, onto in
                    guard let end else { answer(["error": onto["error"] as? String ?? "nowhere to drop"]); return }
                    // What the page lets be dragged the HTML way — a link, a
                    // picture, anything draggable — would start AppKit's own
                    // drag, which follows the real pointer and drops wherever
                    // it is, in any app. The page is told the drag instead.
                    let shouldSettle = request["settle"] as? Bool ?? true
                    if from["draggable"] as? Bool == true {
                        let arguments: [String: Any] = ["x": from["x"] ?? 0, "y": from["y"] ?? 0, "toX": onto["x"] ?? 0, "toY": onto["y"] ?? 0]
                        self.page("a.dnd", arguments, on: tab) { result in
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
                    self.settled(tab, ["ok": true, "from": from["at"] ?? [], "to": onto["at"] ?? []], wait: shouldSettle, flushMouse: !shouldSettle, ticket: ticket, answer)
                }
            }

        case "a.type":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard let text = request["text"] as? String else { answer(["error": "a.type needs text"]); return }
            ready(tab)
            let keys = request["keys"] as? Bool == true
            let shouldSettle = request["settle"] as? Bool ?? true
            let go = { [weak self] (note: Any?) in
                guard let self else { return }
                self.typeText(text, into: tab.web, keys: keys) {
                    var out: [String: Any] = ["ok": true, "typed": text.count]
                    if let note { out["note"] = note }
                    self.settled(tab, out, wait: shouldSettle, ticket: ticket, answer)
                }
            }
            guard request["ref"] != nil || request["selector"] != nil || request["x"] != nil else { go(nil); return }
            // Into a field: clicked first, as a hand would, so the page sees focus.
            point(on: tab, request) { [weak self] spot, found in
                guard let self, let spot else { answer(["error": found["error"] as? String ?? "no field"]); return }
                if found["select"] != nil { answer(["error": "that is a select — choose with form_input"]); return }
                self.mouse(tab.web, at: spot, kinds: [.leftMouseDown, .leftMouseUp], clicks: 1, mods: [])
                go(found["note"] as? String)
            }

        case "a.key":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard let keys = request["keys"] as? String, !keys.isEmpty else { answer(["error": "a.key needs keys, like “Enter” or “cmd+a Backspace”"]); return }
            ready(tab)
            let chords = keys.split(separator: " ").map(String.init).filter { !$0.isEmpty }
            let unknown = chords.filter { Agent.chord($0) == nil }
            guard unknown.isEmpty else { answer(["error": "unknown keys: " + unknown.joined(separator: ", ")]); return }
            // Copy, cut and paste go through your clipboard — what you last
            // copied, a password included, is yours: only at "Your tabs too".
            let clipboard = chords.compactMap(Agent.chord).filter { $0.mods.contains(.command) && Agent.clipboard($0.ignoring) }
            guard clipboard.isEmpty || yours else {
                answer(["error": "⌘C, ⌘X and ⌘V use your clipboard — only with “Let Claude use Search” set to “Your tabs too”; type the text with computer type instead"])
                return
            }
            let times = max(1, min(100, request["repeat"] as? Int ?? 1))
            let shouldSettle = request["settle"] as? Bool ?? true
            page("a.active", [:], on: tab) { [weak self] focused in
                guard let self else { return }
                // Space, Enter or an arrow on a select opens its menu, which
                // holds the app like a click on it does.
                if case .success(let out) = focused, out["select"] as? Bool == true,
                   chords.contains(where: { ["space", "enter", "return", "arrowup", "arrowdown", "up", "down"].contains($0.lowercased()) }) {
                    answer(["error": "a select has the focus — choose with form_input (ref \(out["ref"] ?? "?"))"])
                    return
                }
                self.pressAll(Array(repeating: chords, count: times).flatMap { $0 }, on: tab.web) {
                    self.settled(tab, ["ok": true], wait: shouldSettle, ticket: ticket, answer)
                }
            }

        case "a.shot":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            ready(tab)
            let quality = request["quality"] as? Double ?? 0.6
            // Smaller for fewer tokens; the coordinates stay the page's own.
            let scale = max(0.1, min(1, request["scale"] as? Double ?? 1))
            // A part of the page by its corners — to look closer, drawn at
            // twice the density, as a Retina screen shows it.
            if let x = request["x"] as? Double, let y = request["y"] as? Double,
               let w = request["w"] as? Double, let h = request["h"] as? Double {
                picture(tab.web, of: CGRect(x: x, y: y, width: w, height: h), quality: quality, density: 2 * scale, ticket: ticket, answer)
                return
            }
            guard request["ref"] != nil || request["selector"] != nil else {
                picture(tab.web, of: nil, quality: quality, density: scale, ticket: ticket, answer)
                return
            }
            page("a.rect", request, on: tab) { [weak self] result in
                guard !ticket.cancelled else { return }
                switch result {
                case .success(let out):
                    guard let x = out["x"] as? Double, let y = out["y"] as? Double, let w = out["width"] as? Double, let h = out["height"] as? Double
                    else { answer(["error": "no picture of that"]); return }
                    self?.picture(tab.web, of: CGRect(x: x, y: y, width: w, height: h), quality: quality, density: scale, ticket: ticket, answer)
                case .failure(let error): answer(["error": error.said])
                }
            }

        case "a.js":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            guard let code = request["code"] as? String else { answer(["error": "a.js needs code"]); return }
            ready(tab)
            // In the page's world only: Search's own has its handlers in it.
            // Its value as a console gives it, as Claude in Chrome's does: an
            // expression's, or the last statement's when it is one, awaited
            // either way; or a body's return. Each way is tried in turn, and
            // one that isn't valid JavaScript never runs — WebKit refuses it
            // before a line of it does — so the code runs once, in the first
            // way it is. What it throws is caught and told. Run twice, a click
            // or a request in code that then threw would have happened twice.
            let caught = "} catch (e) { return { \(Agent.threw): String(e && e.stack ? e.name + ': ' + e.message : e) }; }"
            var ways = ["try { return await (\n" + code + "\n);\n" + caught]
            for (head, last) in Agent.lastStatements(of: code) {
                ways.append("try {\n" + head + "\nreturn await (\n" + last + "\n);\n" + caught)
            }
            ways.append(code)
            func attempt(_ index: Int) {
                tab.web.callAsyncJavaScript(ways[index], arguments: [:], in: nil, in: .page) { [weak self] result in
                    MainActor.assumeIsolated {
                        switch result {
                        case .success(let value):
                            if let thrown = (value as? [String: Any])?[Agent.threw] { answer(["error": thrown]); return }
                            answer(self?.decorated(["value": Bench.plain(value)], tab) ?? [:])
                        case .failure(let error):
                            // The last way is the body as written: what it
                            // says is what the code did or couldn't.
                            guard index + 1 < ways.count else { answer(["error": Agent.said(error)]); return }
                            // A value WebKit can't hand back came from code
                            // that ran: tried another way, it would run twice.
                            if (error as? WKError)?.code == .javaScriptResultTypeIsUnsupported {
                                answer(["error": "the code ran, but its value can't be returned (a DOM node, a function, a window…) — return something plain, e.g. el.outerHTML or el.textContent"])
                                return
                            }
                            attempt(index + 1)
                        }
                    }
                }
            }
            attempt(0)

        case "a.gif":
            // A recording, as Claude in Chrome's gif_creator makes one: the
            // frames the MCP server kept, each with what was done drawn on it,
            // written into the Downloads folder.
            guard let rawFrames = request["frames"] as? [[String: Any]], !rawFrames.isEmpty else { answer(["error": "a.gif needs frames"]); return }
            let rawOptions = request["options"] as? [String: Any] ?? [:]
            let parsedFrames: [Agent.GIFFrame] = rawFrames.compactMap { frame in
                guard let jpeg = frame["jpeg"] as? String else { return nil }
                return Agent.GIFFrame(
                    jpegBase64: jpeg,
                    pageWidth: (frame["pageWidth"] as? Double) ?? (frame["pageWidth"] as? NSNumber)?.doubleValue,
                    click: (frame["click"] as? [Double]) ?? (frame["click"] as? [NSNumber])?.map(\.doubleValue),
                    drag: (frame["drag"] as? [Double]) ?? (frame["drag"] as? [NSNumber])?.map(\.doubleValue),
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
            // Never over a file already there: "recording 2.gif" beside it.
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
            ready(tab)
            run(Agent.console, ["clear": request["clear"] as? Bool ?? false], on: tab, in: .page, reply)

        case "a.network":
            guard let tab = agentTab(request, in: browser) else { answer(noTab); return }
            ready(tab)
            run(Agent.network, ["clear": request["clear"] as? Bool ?? false], on: tab, in: .page, reply)

        case "a.dialog":
            // How the next confirm, prompt or login in this tab of Claude's is
            // answered. Until told, a confirm is OK, a prompt takes what it
            // offers, a login is cancelled.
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
            func next(_ index: Int) {
                // Answered for already — out of time, or the script is gone:
                // no step more.
                guard !ticket.cancelled else { return }
                guard index < steps.count else { answer(["results": results]); return }
                var step = steps[index]
                if step["id"] == nil, let id = defaultId { step["id"] = id }
                let name = step["do"] as? String ?? ""
                guard name.hasPrefix("a."), name != "a.batch" else {
                    results.append(["error": "not a step: \(name)"])
                    answer(["results": results, "stopped": index])
                    return
                }
                agent(name, step, browser: browser, ticket: ticket) { out in
                    results.append(out)
                    if out["error"] == nil {
                        if name == "a.open", let openedId = out["id"] as? String, !openedId.isEmpty {
                            defaultId = openedId
                        } else if name == "a.close", let closed = (out["closed"] as? String)?.lowercased(),
                                  let current = defaultId?.lowercased(),
                                  closed.hasPrefix(current) || current.hasPrefix(closed) {
                            defaultId = nil
                        }
                    }
                    if out["error"] != nil, request["keepGoing"] as? Bool != true {
                        answer(["results": results, "stopped": index])
                        return
                    }
                    next(index + 1)
                }
            }
            next(0)

        default:
            answer(["error": "unknown command “\(verb)”", "commands": [
                "a.tabs", "a.open", "a.show", "a.close", "a.resize", "a.navigate", "a.wait", "a.read", "a.find", "a.text", "a.click",
                "a.hover", "a.drag", "a.type", "a.key", "a.fill", "a.upload", "a.scroll", "a.focus", "a.shot", "a.js", "a.console",
                "a.network", "a.dialog", "a.dialogs", "a.batch",
            ]])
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

    /// After a click or a key: a beat for what it set off, and if that was a
    /// page loading, until it has — so the next read is of the new page.
    /// Pass `wait: false` (`settle: false`) to skip the 120 ms delay.
    private func settled(_ tab: Tab, _ out: [String: Any], wait shouldSettle: Bool = true, flushMouse: Bool = false, ticket: Ticket? = nil, _ answer: @escaping ([String: Any]) -> Void) {
        guard shouldSettle else {
            if flushMouse, let web = tab.built {
                Agent.afterMouse(web) { [weak self] in
                    guard let self, ticket?.cancelled != true else { return }
                    answer(self.decorated(out, tab))
                }
            } else {
                guard ticket?.cancelled != true else { return }
                answer(decorated(out, tab))
            }
            return
        }
        let before = tab.address
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, ticket?.cancelled != true else { return }
            var out = out
            guard tab.loading else {
                if tab.address != before { out["url"] = tab.address?.absoluteString ?? "" }
                answer(decorated(out, tab))
                return
            }
            wait(for: tab, until: Date().addingTimeInterval(15), ticket: ticket) { page in
                out["navigated"] = ["url": page["url"] ?? "", "title": page["title"] ?? "", "timeout": page["timeout"] ?? false]
                answer(self.decorated(out, tab))
            }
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
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { look() }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { look() }
    }

    private func forget(_ tab: Tab) {
        Agent.resting.removeValue(forKey: tab.id)?.cancel()
        Agent.engaged[tab.id] = nil
        Agent.clearWarm(tab.id)
        Agent.aliases[tab.id] = nil
        Agent.sizes[tab.id] = nil
        Agent.next[tab.id] = nil
        Agent.asked[tab.id] = nil
        rooms.removeValue(forKey: tab.id)?.close()
    }

    // MARK: - pointing

    /// Where to act, in the view's own points: a ref or selector's middle,
    /// scrolled into view first, or x and y on the page as a screenshot
    /// shows it — with what is there, as the page's side found it.
    private func point(on tab: Tab, _ request: [String: Any], _ then: @escaping (NSPoint?, [String: Any]) -> Void) {
        let web = tab.web
        let scale = web.pageZoom * web.magnification
        let at = request["ref"] == nil && request["selector"] == nil
        guard !at || (request["x"] != nil && request["y"] != nil) else {
            then(nil, ["error": "needs a ref, or x and y"])
            return
        }
        page(at ? "a.at" : "a.point", request, on: tab) { result in
            switch result {
            case .success(var out):
                guard let x = out["x"] as? Double, let y = out["y"] as? Double else { then(nil, ["error": "no place"]); return }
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
            // A move goes where the pointer's own do: WebKit's tracking
            // observer. Handed to the view, it is passed on and lost, and
            // the page never hears the pointer arrive.
            default: (Agent.tracker(of: web) ?? web).perform(#selector(NSResponder.mouseMoved(with:)), with: event)
            }
        }
    }

    // MARK: - keys

    /// Text into the focused field, as Chrome's Input.insertText puts it:
    /// one edit, beforeinput and input fired, any character — ş and emoji
    /// included — and in order with whatever comes after it. With `keys`,
    /// a key press per character instead, for a page that listens to keys.
    private func typeText(_ text: String, into web: WKWebView, keys: Bool, _ done: @escaping () -> Void) {
        web.window?.makeFirstResponder(web)
        guard keys else {
            // Lines as Enter, so a form or a chat sees them as a hand's.
            let lines = text.components(separatedBy: "\n")
            var steps: [Step] = []
            for (n, line) in lines.enumerated() {
                if n > 0 { steps.append { next in self.send(Agent.chord("Enter")!, to: web, next) } }
                if !line.isEmpty { steps.append { next in web.insertText(line); next() } }
            }
            settle(steps, on: web, done)
            return
        }
        let chords: [Agent.Chord] = text.map { character in
            if character == "\n" { return Agent.chord("Enter")! }
            if character == "\t" { return Agent.chord("Tab")! }
            let chars = String(character)
            return Agent.Chord(name: chars, code: Agent.code(for: character), chars: chars, ignoring: chars.lowercased(), mods: character.isUppercase ? [.shift] : [])
        }
        settle(chords.map { chord in { next in self.send(chord, to: web, next) } }, on: web, done)
    }

    /// Chords — "Enter", "cmd+a", "shift+Tab" — pressed one after another.
    private func pressAll(_ chords: [String], on web: WKWebView, _ done: @escaping () -> Void) {
        web.window?.makeFirstResponder(web)
        settle(chords.compactMap(Agent.chord).map { chord in { next in self.send(chord, to: web, next) } }, on: web, done)
    }

    typealias Step = (@escaping () -> Void) -> Void

    /// Steps that each hand the page something, run one at a time: the next
    /// only once the page has done with the last. WebKit queues key events
    /// and sends each after the one before is handled, while an edit command
    /// or a script goes at once — ⌘A after typing selected the half typed so
    /// far. A script's round trip behind each step keeps them in order.
    private func settle(_ steps: [Step], on web: WKWebView, _ done: @escaping () -> Void) {
        guard let first = steps.first else { done(); return }
        first { [weak self] in
            guard self != nil else { return }
            web.evaluateJavaScript("0") { [weak self] _, _ in
                MainActor.assumeIsolated { self?.settle(Array(steps.dropFirst()), on: web, done) }
            }
        }
    }

    /// One chord, pressed on the page.
    ///
    /// Never a key with ⌘ as a real key event: WebKit takes those as the
    /// app's key equivalents, and whatever the page doesn't use runs the
    /// app's menu — ⌘W sent to a tab of Claude's closed the tab you were
    /// looking at. The page is told the key as its own event instead, and
    /// the edit menu's ones — ⌘A, ⌘C, ⌘V, ⌘X, ⌘Z — are done as the
    /// commands, on this view only, unless the page took the key itself.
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
        done()
    }

    // MARK: - looking

    /// The page as it is on screen, one pixel per CSS pixel: a point on the
    /// picture is a point for `a.click`. `rect`, in the page's CSS pixels,
    /// for one element's part of it.
    /// `density`: pixels to a page pixel — below 1 for a smaller picture,
    /// 2 for a closer look. The coordinates reported stay the page's.
    private func picture(_ web: WKWebView, of rect: CGRect?, quality: Double, density: Double = 1, ticket: Ticket, _ answer: @escaping ([String: Any]) -> Void) {
        let scale = web.pageZoom * web.magnification
        let whole = CGRect(x: 0, y: 0, width: web.bounds.width / scale, height: web.bounds.height / scale)
        let area = (rect ?? whole).intersection(whole)
        guard !area.isNull, area.width >= 1, area.height >= 1 else { answer(["error": "that is not on screen — scroll to it first"]); return }
        // Never past 2400 pixels a side, however close the look.
        let density = min(density, 2400 / max(area.width, area.height))
        let size = NSSize(width: (area.width * density).rounded(), height: (area.height * density).rounded())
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
                Task { @MainActor in
                    let encodeTask = Task.detached(priority: .userInitiated) {
                        Agent.encodeJPEG(cgImage, width: targetWidth, height: targetHeight, quality: clampedQuality)
                    }
                    ticket.onCancel { encodeTask.cancel() }
                    let encoded = await encodeTask.value
                    guard !ticket.cancelled else { return }
                    guard let encoded else {
                        answer(["error": "no picture"])
                        return
                    }
                    answer(["jpeg": encoded, "width": targetWidth, "height": targetHeight,
                            "left": left, "top": top, "pageWidth": pageWidth,
                            "pageHeight": pageHeight, "density": density])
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

    /// Event-driven wait for a selector or visible text: checks immediately,
    /// then uses MutationObserver for <5 ms resolution when the DOM mutates.
    static let watchPresent = #"""
    return await new Promise(function (resolve) {
      function check() {
        if (selector) return !!document.querySelector(selector);
        return !!(document.body && document.body.innerText.indexOf(text) >= 0);
      }
      try {
        if (check()) { resolve({ found: true }); return; }
      } catch (e) {
        resolve({ syntaxError: String(e && e.message ? (e.name || 'SyntaxError') + ': ' + e.message : e) });
        return;
      }
      var ms = Number(timeoutMs) || 0;
      if (ms <= 0) { resolve({ found: false }); return; }
      var done = false, observer = null, timer = null, tick = null, defer = null, last = -100;
      function finish(result) {
        if (done) return;
        done = true;
        if (observer) { try { observer.disconnect(); } catch (e) {} observer = null; }
        if (timer) { clearTimeout(timer); timer = null; }
        if (tick) { clearInterval(tick); tick = null; }
        if (defer) { clearTimeout(defer); defer = null; }
        window.removeEventListener('load', probe);
        resolve(result);
      }
      function probe() {
        if (done) return;
        last = performance.now();
        try {
          if (check()) finish({ found: true });
        } catch (e) {
          finish({ syntaxError: String(e && e.message ? (e.name || 'SyntaxError') + ': ' + e.message : e) });
        }
      }
      function onMutation() {
        if (done) return;
        if (selector) { probe(); return; }
        var elapsed = performance.now() - last;
        if (elapsed >= 16) {
          if (defer) { clearTimeout(defer); defer = null; }
          probe();
        } else if (!defer) {
          defer = setTimeout(function () { defer = null; probe(); }, Math.max(1, 16 - elapsed));
        }
      }
      try {
        observer = new MutationObserver(onMutation);
        observer.observe(document.documentElement || document, {
          childList: true,
          subtree: true,
          characterData: true,
          attributes: true
        });
      } catch (e) {}
      window.addEventListener('load', probe);
      tick = setInterval(probe, 250);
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
      var log = [], net = [], open = new Map(), serial = 0;
      function keep(list, item, max) { list.push(item); if (list.length > max) list.shift(); }
      function show(x) {
        if (typeof x === 'string') return x;
        if (x instanceof Error) return x.stack && x.stack.indexOf(x.message) >= 0 ? x.name + ': ' + x.message + '\n' + x.stack : x.name + ': ' + x.message + (x.stack ? '\n' + x.stack : '');
        try { var s = JSON.stringify(x); return s === undefined ? String(x) : s; } catch (e) { return String(x); }
      }
      function say(level, parts) {
        keep(log, { level: level, time: Date.now(), text: Array.prototype.map.call(parts, show).join(' ').slice(0, 4000) }, 1000);
      }
      function copy(list) { return list.map(function (e) { return Object.assign({}, e); }); }
      var box = Object.freeze({
        since: since,
        read: function (which, clear) {
          var list = which === 'net' ? net : log;
          var out = copy(list);
          if (clear) list.length = 0;
          return out;
        },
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

    /// Fast-path stub for frames where `window.__claude` is already cached.
    static let pageFast = #"""
    if (typeof window.__claude === 'object' && window.__claude && window.__claude.v === 1 && typeof window.__claude.run === 'function') {
      return window.__claude.run(op, args);
    }
    return { __searchClaudeCold: true };
    """#

    /// Reading, finding, filling, scrolling and pointing, in Search's world.
    /// Bootstrapped once per frame onto `window.__claude = { v: 1, run }` and
    /// immediately invoked in the same evaluation on cold frames.
    /// Refs are kept here, per element, for as long as the element lives.
    /// Frames from the same site are read as part of the page; a frame from
    /// another site is run through this on its own (see Bench.everywhere),
    /// its refs named after it.
    static let page = #"""
    if (!(typeof window.__claude === 'object' && window.__claude && window.__claude.v === 1 && typeof window.__claude.run === 'function')) {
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
        function target(args) {
          if (args.ref) return byRef(args.ref);
          if (args.selector) {
            var el = document.querySelector(args.selector);
            if (!el) throw new Error('nothing matches ' + args.selector);
            return el;
          }
          throw new Error('needs a ref or a selector');
        }
        function clean(s, n) { s = (s || '').replace(/\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n - 1) + '…' : s; }
        function win(el) { return (el.ownerDocument && el.ownerDocument.defaultView) || window; }
        function frameDoc(f) { try { var d = f.contentDocument; return d && d.documentElement ? d : null; } catch (e) { return null; } }
        // Detects any cross-origin, opaque/sandboxed, non-http(s), nested, or
        // unattached child frame so Swift can skip `_frames:` IPC when none exist.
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
        // Where an element of a frame from the same site is on the top page.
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
        // What is under a point of the top page, through frames from the same site.
        function hitAt(x, y) {
          var h = document.elementFromPoint(x, y), ox = 0, oy = 0;
          while (h && (h.tagName === 'IFRAME' || h.tagName === 'FRAME')) {
            var d = frameDoc(h);
            if (!d) break;
            var r = h.getBoundingClientRect();
            ox += r.left + h.clientLeft; oy += r.top + h.clientTop;
            var inner = d.elementFromPoint(x - ox, y - oy);
            if (!inner) break;
            h = inner;
          }
          return h;
        }
        function deepActive() {
          var a = document.activeElement;
          while (a && (a.tagName === 'IFRAME' || a.tagName === 'FRAME')) { var d = frameDoc(a); if (!d) break; a = d.activeElement; }
          return a;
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
        function name(el) {
          var l = el.getAttribute('aria-label');
          if (l) return clean(l, 100);
          var by = el.getAttribute('aria-labelledby');
          if (by) { var t = by.split(' ').map(function (i) { var n = el.ownerDocument.getElementById(i); return n ? n.innerText : ''; }).join(' '); if (t.trim()) return clean(t, 100); }
          if (el.labels && el.labels.length) return clean(Array.prototype.map.call(el.labels, function (x) { return x.innerText; }).join(' '), 100);
          if (el.tagName === 'IMG') return clean(el.alt, 100);
          if (el.tagName === 'INPUT' && /^(submit|button|reset)$/i.test(el.type)) return clean(el.value, 100);
          var text = clean(el.innerText || el.textContent, 100);
          if (text) return text;
          var img = el.querySelector && el.querySelector('img[alt]');
          return clean(el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('name') || (img ? img.alt : ''), 100);
        }
        function place(r) {
          var inView = r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth;
          return inView ? ' @' + Math.round(r.left + r.width / 2) + ',' + Math.round(r.top + r.height / 2) : ' (offscreen)';
        }
        function line(el, r, rl) {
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
          return s + place(r);
        }
        function hiddenFile(el, r) {
          return line(el, r, 'file').replace(/ @-?\d+,-?\d+$| \(offscreen\)$/, '') + ' (hidden: upload_file and upload_image still put files in it)';
        }
        // Every element under root, into shadow roots and frames from the same
        // site; each() returning false skips what is under that element.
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
        function header() {
          return document.title + ' — ' + location.href + '\nviewport ' + innerWidth + '×' + innerHeight + ', scrolled ' + Math.round(scrollY) + ' of ' + Math.max(0, document.documentElement.scrollHeight - innerHeight);
        }
        var SKIP = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, SVG: 1, svg: 1, HEAD: 1 };

        function run(op, args) {
          if (S.byId.size > 5000) S.byId.forEach(function (w, id) { if (!w.deref()) S.byId.delete(id); });
          var verb = op || args.verb;
          if (verb === 'a.read') {
            var all = args.filter === 'all';
            var max = args.max || (all ? 600 : 400);
            var root, includeRoot = false;
            if (args.ref) {
              root = byRef(args.ref);
            } else if (args.selector) {
              try {
                root = document.querySelector(args.selector);
              } catch (e) {
                return { error: 'invalid selector: ' + args.selector };
              }
              if (!root) return { error: 'no element matches selector: ' + args.selector };
              includeRoot = root !== document.documentElement;
            } else {
              root = document.documentElement;
            }
            var out = [], count = 0, cut = false;
            walk(root, function (el) {
              var t = el.tagName;
              if (SKIP[t]) return false;
              if (el.getAttribute('aria-hidden') === 'true') return false;
              if (t === 'IFRAME' || t === 'FRAME') {
                var fr = box(el);
                if (!visible(el, fr)) return false;
                if (frameDoc(el)) return;
                if (count >= max) { cut = true; return false; }
                out.push('[' + refOf(el) + '] frame from another site ' + clean(el.src, 80) + ' — read on its own, below' + place(fr));
                count++;
                return false;
              }
              var rl = role(el);
              if (!rl) return;
              if (!all && !ACTIVE[rl] && rl !== 'heading' && rl !== 'dialog' && rl !== 'alert') return;
              var r = box(el);
              if (!visible(el, r)) return false;
              if (count >= max) { cut = true; return false; }
              out.push(line(el, r, rl));
              count++;
              if (rl === 'link' || rl === 'button') return false;
            }, includeRoot);
            // A file field is often hidden behind a button of the page's own, and
            // it is still where files go (upload_file, upload_image) — listed as
            // Claude in Chrome lists it, hidden or not.
            var files = root.querySelectorAll ? Array.prototype.slice.call(root.querySelectorAll('input[type=file]')) : [];
            if (includeRoot && root.matches && root.matches('input[type=file]')) files.unshift(root);
            files.forEach(function (el) {
              var r = box(el);
              if (visible(el, r)) return;
              if (count >= max) { cut = true; return; }
              out.push(hiddenFile(el, r));
              count++;
            });
            var text = header() + '\n' + out.join('\n');
            if (cut) text += '\n… more than ' + max + ' — read a part with ref, or use find';
            var hasFrames = !args.ref && !args.selector && window === window.top && hasCrossOriginFrames(window, document, 0);
            return { page: text, count: count, hasFrames: hasFrames };
          }
          if (verb === 'a.find') {
            var q = String(args.query || '').toLowerCase().split(/\s+/).filter(Boolean);
            if (!q.length) throw new Error('find needs a query');
            var hits = [];
            walk(document.documentElement, function (el) {
              var t = el.tagName;
              if (SKIP[t]) return false;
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
              hits.push({ score: score + (ACTIVE[rl] ? 0.5 : 0), line: !shown ? hiddenFile(el, r) : rl === 'text' ? '[' + refOf(el) + '] text "' + clean(own, 120) + '"' + place(r) : line(el, r, rl) });
            });
            hits.sort(function (a, b) { return b.score - a.score; });
            var hasFrames = window === window.top && hasCrossOriginFrames(window, document, 0);
            return { found: hits.slice(0, args.max || 20).map(function (h) { return h.line; }), total: hits.length, hasFrames: hasFrames };
          }
          if (verb === 'a.text') {
            var node = args.ref ? byRef(args.ref) : (document.querySelector('article, main, [role=main]') || document.body);
            var txt = (node && node.innerText) || '';
            var limit = args.max || 60000;
            return { title: document.title, url: location.href, text: txt.length > limit ? txt.slice(0, limit) : txt, truncated: txt.length > limit };
          }
          if (verb === 'a.active') {
            var a = deepActive();
            var sel = selectOf(a);
            return { select: !!sel, ref: sel ? refOf(sel) : (a && a !== document.body ? refOf(a) : null) };
          }
          if (verb === 'a.point' || verb === 'a.focus' || verb === 'a.at' || verb === 'a.rect') {
            var el = null, x, y;
            if (verb === 'a.at') {
              x = Number(args.x); y = Number(args.y);
              if (!(x >= 0 && y >= 0 && x <= innerWidth && y <= innerHeight)) throw new Error('(' + x + ', ' + y + ') is outside the page\'s ' + innerWidth + '×' + innerHeight + ' — scroll first');
            } else {
              el = target(args);
              el.scrollIntoView({ block: verb === 'a.rect' ? 'nearest' : 'center', inline: 'nearest', behavior: 'instant' });
              if (verb === 'a.focus') { el.focus(); return { ok: true }; }
              var r = box(el);
              if (!r.width && !r.height) throw new Error((args.ref || args.selector) + ' has no size — hidden?');
              if (verb === 'a.rect') return { x: r.left, y: r.top, width: r.width, height: r.height };
              x = r.left + r.width / 2; y = r.top + r.height / 2;
            }
            var hit = hitAt(x, y), note = null;
            if (el && hit && hit !== el && !el.contains(hit) && !hit.contains(el)) {
              note = 'covered by ' + hit.tagName.toLowerCase() + (hit.id ? '#' + hit.id : '') + ' "' + clean(hit.innerText, 40) + '" — clicked there anyway';
            }
            var at = el || hit;
            var sel = selectOf(at);
            var drag = at ? draggableOf(at) : null;
            var out = { x: x, y: y, note: note, draggable: !!drag, tag: at ? at.tagName.toLowerCase() : null };
            if (sel) { out.select = Array.prototype.map.call(sel.options, function (o) { return clean(o.text, 40); }).slice(0, 40); out.selectRef = refOf(sel); }
            return out;
          }
          if (verb === 'a.dnd') {
            // A drag the HTML way, told to the page: dragstart on what is dragged,
            // dragenter, dragover and drop on what is under the end, dragend.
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
            var el = target(args);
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
              return { ok: true, checked: el.checked };
            } else if (el.type === 'file') {
              throw new Error('a file field: use upload');
            } else if (el.isContentEditable) {
              el.textContent = String(v);
              el.dispatchEvent(new InputEvent('input', { bubbles: true, data: String(v), inputType: 'insertText' }));
              return { ok: true };
            } else {
              var proto = el.tagName === 'TEXTAREA' ? win(el).HTMLTextAreaElement.prototype : win(el).HTMLInputElement.prototype;
              var d = Object.getOwnPropertyDescriptor(proto, 'value');
              if (d && d.set) d.set.call(el, String(v)); else el.value = String(v);
              el.dispatchEvent(new Event('input', { bubbles: true }));
            }
            el.dispatchEvent(new Event('change', { bubbles: true }));
            return { ok: true };
          }
          if (verb === 'a.upload') {
            // Files into a file field, or dropped on a drop zone, as the page would
            // get them from the chooser or from a drag.
            var at = !args.ref && !args.selector && args.x != null && args.y != null;
            var el = at ? hitAt(Number(args.x), Number(args.y)) : target(args);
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
            var r = box(el), px = at ? Number(args.x) : r.left + r.width / 2, py = at ? Number(args.y) : r.top + r.height / 2;
            ['dragenter', 'dragover', 'drop'].forEach(function (type) {
              el.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, clientX: px, clientY: py, dataTransfer: dt }));
            });
            return { ok: true, files: dt.files.length, into: 'drop' };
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
            var at = args.ref || args.selector ? target(args) : (args.x != null && args.y != null ? hitAt(Number(args.x), Number(args.y)) : null);
            if (at && !dx && !dy) { at.scrollIntoView({ block: 'center', behavior: 'instant' }); return { ok: true, scrolled: 'into view' }; }
            var s = at ? scroller(at) : null;
            (s || (at ? win(at) : window)).scrollBy({ left: dx, top: dy, behavior: 'instant' });
            return s ? { ok: true, scrolled: 'inside ' + s.tagName.toLowerCase(), top: Math.round(s.scrollTop), of: s.scrollHeight - s.clientHeight }
                     : { ok: true, scrollY: Math.round(scrollY), of: Math.max(0, document.documentElement.scrollHeight - innerHeight) };
          }
          throw new Error('unknown verb ' + verb);
        }

        return { v: 1, run: run };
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
    /// Resize, composite onto white, JPEG-encode, and base64-encode a captured
    /// `CGImage` off `@MainActor` using only CoreGraphics and ImageIO.
    nonisolated static func encodeJPEG(_ image: CGImage, width: Int, height: Int, quality: Double) -> String? {
        guard !Task.isCancelled, width > 0, height > 0 else { return nil }
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)
        guard !Task.isCancelled, let rendered = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, rendered, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination), !Task.isCancelled else { return nil }
        return (data as Data).base64EncodedString()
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
