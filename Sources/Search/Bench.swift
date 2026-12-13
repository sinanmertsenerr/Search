import AppKit
import AuthenticationServices
import Combine
import SwiftUI
import WebKit

// A way for a script on this Mac to drive the browser you already have open,
// in tabs of its own, without ever taking the window from you.
//
// Off unless switched on in Settings › General. On, the app listens on a Unix
// socket in its own folder — readable by this user and nobody else, and the
// other end is checked for the same uid before a word is read. One JSON
// object per line in, one per line out, one request per connection. The
// tabs it opens sit at the end of your row with a flask on them, are never
// selected on your behalf, never enter the session or the history, and go
// when the script says so. `./bench` at the root of the repository speaks
// this protocol from the shell.
//
// Pages a script has opened but you are not looking at live in a window of
// their own, off every screen: WebKit lays out and paints a page only when
// it has a size and a window, and a snapshot of a page that has neither is
// a snapshot of nothing.

@MainActor
final class Bench: ObservableObject {
    static let shared = Bench()
    private var awake: NSObjectProtocol?

    private(set) weak var browser: Browser?
    private var listener: Int32 = -1
    private var accepting: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]

    /// Where the socket is. Beside the session file, so a test run's bench is
    /// as separate from the real one as everything else it keeps.
    static var socket: URL { Store.file("bench.sock") }

    /// True while something is listening.
    private(set) var running = false

    /// When each AI client (`"claude"`, `"gemini"`, `"cli"`, …) last used
    /// Search over the bench socket. Requests marked `"from": "settings"` do
    /// not count as agent activity so Settings' own health check leaves these
    /// untouched.
    @Published private(set) var heardFrom: [String: Date] = [:]

    /// When Claude last asked something, through the MCP server.
    var heardFromClaude: Date? { heardFrom["claude"] }

    /// When Gemini / Antigravity last asked something, through MCP or `gweb`.
    var heardFromGemini: Date? { heardFrom["gemini"] }

    /// Extracts the command verb from `"do"` or `"cmd"`.
    static func requestVerb(_ request: [String: Any]) -> String {
        (request["do"] as? String) ?? (request["cmd"] as? String) ?? ""
    }

    /// The key code of a letter on a US keyboard, which is what WebKit reads
    /// alongside the characters; anything else goes as the space bar's.
    static func keyCode(for character: Character) -> UInt16 {
        let codes: [Character: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32,
            "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
        ]
        return codes[Character(character.lowercased())] ?? 49
    }

    /// Where the traffic lights are: each one's left edge and its centre's
    /// height from the top, in the window's points.
    static func lights(of window: NSWindow) -> [[Int]] {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { type in
            guard let button = window.standardWindowButton(type) else { return nil }
            let frame = button.convert(button.bounds, to: nil)
            return [Int(frame.minX.rounded()), Int((window.frame.height - frame.midY).rounded())]
        }
    }

    // MARK: - who switched it on

    /// Whether Claude's access was set in Settings, by you, and to what. The
    /// setting itself lives in the defaults, which any program you run can
    /// write; on its own it opens nothing. The switch also leaves a mark in
    /// the keychain holding the level — its data protection half, where only
    /// apps signed as Search with its profile can read or write, under the
    /// app's own access group — and a level the defaults say above the
    /// mark's is held at the mark's at launch, and you are asked (see
    /// Preferences.claude). Test runs keep the setting alone unless started
    /// with SEARCH_CONSENT=real (see Store.strict): their worlds hold nothing
    /// of yours, and scripts set them up with a defaults write.
    @MainActor
    enum Consent {
        /// `what`: which mark — "access" for Claude's level; "" and "claude"
        /// are the two switches there were before it, read once to carry
        /// them over (see Preferences.migrateClaude).
        private static func query(_ what: String) -> [String: Any] {
            let account = what.isEmpty ? "consent" : "consent \(what)"
            return [kSecClass as String: kSecClassGenericPassword,
                    kSecUseDataProtectionKeychain as String: true,
                    kSecAttrService as String: "com.officecommun.search.bench",
                    kSecAttrAccount as String: Store.world.map { "\(account) (\($0))" } ?? account]
        }

        /// Whether this copy has anywhere to keep a mark. The data protection
        /// keychain is only for an app with an application identifier, which
        /// only Search's provisioning profile gives it. Asked of the app's
        /// own entitlements rather than read off the keychain's answers:
        /// without them, writing says there is no access group but reading
        /// says only that nothing is there — taken for a mark that went
        /// missing, it turned the switch off at every launch of such a copy.
        static let keepable: Bool = {
            guard let task = SecTaskCreateFromSelf(nil) else { return false }
            return ["com.apple.application-identifier", "keychain-access-groups"].contains {
                SecTaskCopyValueForEntitlement(task, $0 as CFString, nil) != nil
            }
        }()

        /// The level the mark holds; nil with no mark. Int.max where there
        /// is nowhere to keep one (see keepable): such a copy keeps the
        /// setting as it always was. A mark from before levels says "on",
        /// the most its switch could.
        static func level(_ what: String) -> Int? {
            guard keepable else { return .max }
            var asked = query(what)
            asked[kSecReturnData as String] = true
            asked[kSecMatchLimit as String] = kSecMatchLimitOne
            var found: CFTypeRef?
            let status = SecItemCopyMatching(asked as CFDictionary, &found)
            if status == errSecMissingEntitlement { return .max }
            guard status == errSecSuccess else { return nil }
            let text = (found as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return Int(text) ?? .max
        }

        static func grant(_ what: String, level: Int) {
            let data = Data(String(level).utf8)
            var item = query(what)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            var status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query(what) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            }
            if status != errSecSuccess, status != errSecMissingEntitlement {
                NSLog("Bench: the switch left no mark (%d)", status)
            }
        }

        static func revoke(_ what: String) {
            SecItemDelete(query(what) as CFDictionary)
        }
    }

    // MARK: - starting and stopping

    func start(for browser: Browser) {
        guard !running else { return }
        self.browser = browser
        // Nor App Nap, which a test run behind other windows falls into.
        if Store.testing, !Store.measuring, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Bench")
        }
        let path = Bench.socket.path
        try? FileManager.default.createDirectory(
            at: Bench.socket.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        unlink(path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < room else { close(fd); return }
        withUnsafeMutablePointer(to: &address.sun_path) { sun in
            sun.withMemoryRebound(to: CChar.self, capacity: room) { bytes in
                _ = strlcpy(bytes, path, room)
            }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 64) == 0 else {
            close(fd)
            unlink(path)
            return
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in self?.accept() }
        // Closing `fd` in the cancel handler waits until libdispatch has
        // detached its kqueue watch, so another open cannot reuse the number
        // while the source still owns it (see Sync.swift).
        source.setCancelHandler { close(fd) }
        source.resume()
        accepting = source
        listener = fd
        running = true
    }

    func stop() {
        guard running else { return }
        accepting?.cancel()
        accepting = nil
        listener = -1
        unlink(Bench.socket.path)
        clients.values.forEach { $0.drop() }
        clients = [:]
        running = false
        rooms.values.forEach { $0.close() }
        rooms = [:]
        // The tabs a script left open go with it.
        if let browser {
            for tab in browser.tabs where tab.bench { browser.close(tab) }
        }
    }

    private func accept() {
        // Drain up to 64 pending connections per wakeup so parallel fan-outs
        // don't wait one run-loop turn per accept().
        for _ in 0..<64 {
            guard listener >= 0 else { return }
            let fd = Darwin.accept(listener, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                return
            }
            // Only this user. The file mode already says so; this says it again,
            // for the day the folder's permissions are not what they were.
            var uid = uid_t(0)
            var gid = gid_t(0)
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
                close(fd)
                continue
            }
            // An answer written to a script that has gone fails, and that is all:
            // left to SIGPIPE, it ended the whole browser — a script that stopped
            // waiting before its batch was done took every tab with it.
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            // macOS defaults AF_UNIX stream buffers to 8 KB, causing `say()` to
            // hit EAGAIN + usleep(2000) on @MainActor for replies like a.read or
            // a.shot. Best-effort 256 KB avoids main-thread stalls while keeping
            // say()'s hardened EAGAIN loop intact for even larger payloads.
            var bufSize: Int32 = 262_144
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
            let client = Client(fd: fd) { [weak self] request, ticket, answer in
                self?.handle(request, ticket, answer)
            } gone: { [weak self] fd in
                self?.clients[fd] = nil
            }
            clients[fd] = client
        }
    }

    // MARK: - one connection

    /// One request's life. Called off once its answer is given — the time it
    /// had ran out, say — or its script goes away: work still to do for it,
    /// the next steps of a batch, stops there rather than clicking and typing
    /// for a script that was told it failed and may well try again.
    final class Ticket {
        private(set) var cancelled = false
        private var cleanups: [() -> Void] = []

        func onCancel(_ cleanup: @escaping () -> Void) {
            if cancelled {
                cleanup()
                return
            }
            cleanups.append(cleanup)
        }

        func cancel() {
            guard !cancelled else { return }
            cancelled = true
            let pending = cleanups
            cleanups.removeAll()
            pending.forEach { $0() }
        }
    }

    /// Reference-counted file descriptor owner ensuring `close(fd)` runs only
    /// after every attached libdispatch read/write source has finished
    /// cancelling its kqueue watch.
    @MainActor
    private final class FDCloser {
        let fd: Int32
        private var refs: Int

        init(fd: Int32, refs: Int) {
            self.fd = fd
            self.refs = refs
        }

        func retain() { refs += 1 }

        func release() {
            refs -= 1
            if refs == 0 { close(fd) }
        }
    }

    /// Speaks NDJSON over one accepted Unix stream socket. Supports both
    /// legacy one-shot connections (1 request -> 1 reply -> close) and
    /// persistent keepalive connections (`"keepalive": true`, optional
    /// `"req_id"` correlation). Distinguishes client half-close
    /// (`shutdown(SHUT_WR)`) from full disconnect (`close()`) and streams
    /// large replies asynchronously via `DispatchSourceWrite` without ever
    /// blocking `@MainActor`.
    @MainActor
    private final class Client {
        let fd: Int32
        private static var scratch = [UInt8](repeating: 0, count: 65536)

        private var bytes = Data()
        private var oneShotDispatched = false
        private var readEOF = false
        private var closed = false
        private var closeAfterDrain = false

        private let closer: FDCloser
        private let readSource: DispatchSourceRead
        private var writeSource: DispatchSourceWrite?
        private var writeQueue: [Data] = []
        private var writeOffset = 0

        private var nextToken: UInt64 = 1
        private var inFlight: [UInt64: Ticket] = [:]

        private let handle: ([String: Any], Ticket, @escaping ([String: Any]) -> Void) -> Void
        private let gone: (Int32) -> Void

        init(
            fd: Int32,
            handle: @escaping ([String: Any], Ticket, @escaping ([String: Any]) -> Void) -> Void,
            gone: @escaping (Int32) -> Void
        ) {
            self.fd = fd
            self.handle = handle
            self.gone = gone
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            // 2 refs: 1 held by Client until `drop()`, 1 held by `readSource` until its cancel handler runs.
            let closer = FDCloser(fd: fd, refs: 2)
            self.closer = closer
            readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            readSource.setEventHandler { [weak self] in self?.read() }
            readSource.setCancelHandler { closer.release() }
            readSource.resume()
        }

        deinit {
            if !readSource.isCancelled { readSource.cancel() }
        }

        /// True when the peer has closed its read end (full `close()`), as
        /// opposed to half-closing only its write end (`shutdown(SHUT_WR)`).
        private func isPeerWriteClosed() -> Bool {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 0)
            guard rc > 0 else { return false }
            return (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0
        }

        private func read() {
            guard !closed, !readEOF else { return }
            let count = Client.scratch.withUnsafeMutableBufferPointer { buf in
                Darwin.read(fd, buf.baseAddress, buf.count)
            }
            if count <= 0 {
                if count == 0 {
                    if isPeerWriteClosed() {
                        // Peer closed its socket completely: abort in-flight work.
                        drop()
                    } else {
                        // Peer called shutdown(SHUT_WR) and is still waiting for replies.
                        // Cancel readSource cleanly; `closer` keeps `fd` open until `drop()`.
                        readEOF = true
                        closeAfterDrain = true
                        if !readSource.isCancelled { readSource.cancel() }
                        if inFlight.isEmpty && writeQueue.isEmpty { drop() }
                    }
                } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    drop()
                }
                return
            }
            guard !oneShotDispatched else { return }
            // Scan only the newly read bytes so 32 MB base64 uploads stay O(N).
            var cursor = 0
            while cursor < count && !closed && !oneShotDispatched {
                if let end = Client.scratch[cursor..<count].firstIndex(of: 0x0A) {
                    bytes.append(contentsOf: Client.scratch[cursor..<end])
                    cursor = end + 1
                    let line = bytes
                    bytes = Data()
                    dispatchLine(line)
                } else {
                    bytes.append(contentsOf: Client.scratch[cursor..<count])
                    // Files uploaded as base64 can reach ~32 MB.
                    if bytes.count > 32_000_000 {
                        bytes = Data()
                        oneShotDispatched = true
                        enqueue(["error": "request too long"], closeWhenDone: true)
                    }
                    break
                }
            }
        }

        private func dispatchLine(_ line: Data) {
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                oneShotDispatched = true
                enqueue(["error": "not a JSON object"], closeWhenDone: true)
                return
            }
            let keepalive = json["keepalive"] as? Bool == true
            let reqId = json["req_id"]
            if !keepalive { oneShotDispatched = true }
            let token = nextToken
            nextToken &+= 1
            let ticket = Ticket()
            inFlight[token] = ticket
            handle(json, ticket) { [weak self] answer in
                guard let self, !self.closed else { return }
                guard self.inFlight.removeValue(forKey: token) != nil else { return }
                var reply = answer
                if let reqId { reply["req_id"] = reqId }
                let shouldClose = !keepalive || (self.readEOF && self.inFlight.isEmpty)
                self.enqueue(reply, closeWhenDone: shouldClose)
            }
        }

        private func enqueue(_ answer: [String: Any], closeWhenDone: Bool) {
            guard !closed else { return }
            // Check validity first: `JSONSerialization.data` throws an
            // uncatchable ObjC `NSInvalidArgumentException` on NaN or
            // Infinity (such as from JavaScript or a null CGRect).
            let fallback = Data("{\"error\":\"unwritable answer\"}".utf8)
            var out = JSONSerialization.isValidJSONObject(answer)
                ? ((try? JSONSerialization.data(withJSONObject: answer)) ?? fallback)
                : fallback
            out.append(0x0A)
            writeQueue.append(out)
            if closeWhenDone { closeAfterDrain = true }
            flushWrites()
        }

        private func flushWrites() {
            guard !closed else { return }
            var eintrCount = 0
            while !writeQueue.isEmpty {
                let frame = writeQueue[0]
                let remaining = frame.count - writeOffset
                if remaining <= 0 {
                    writeQueue.removeFirst()
                    writeOffset = 0
                    continue
                }
                let n = frame.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.write(fd, base + writeOffset, remaining)
                }
                if n > 0 {
                    writeOffset += n
                    eintrCount = 0
                    if writeOffset >= frame.count {
                        writeQueue.removeFirst()
                        writeOffset = 0
                    }
                    continue
                }
                if n == 0 {
                    drop()
                    return
                }
                let err = errno
                if err == EINTR && eintrCount < 16 {
                    eintrCount += 1
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                    armWriteSource()
                    return
                }
                // Fatal socket error (EPIPE / ECONNRESET / etc.).
                drop()
                return
            }
            // Queue drained: release any active write source.
            if let ws = writeSource {
                writeSource = nil
                ws.cancel()
            }
            if closeAfterDrain && inFlight.isEmpty {
                drop()
            }
        }

        private func armWriteSource() {
            guard writeSource == nil, !closed else { return }
            closer.retain()
            let closer = self.closer
            let ws = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: .main)
            ws.setEventHandler { [weak self] in self?.flushWrites() }
            ws.setCancelHandler { closer.release() }
            writeSource = ws
            ws.resume()
        }

        /// Once: the descriptor's number may be another file's after it.
        /// Closing happens via `FDCloser` once libdispatch finishes tearing
        /// down every active source watching `fd`.
        func drop() {
            guard !closed else { return }
            closed = true
            writeQueue.removeAll()
            writeOffset = 0
            let pending = Array(inFlight.values)
            inFlight.removeAll()
            pending.forEach { $0.cancel() }
            if !readSource.isCancelled { readSource.cancel() }
            if let ws = writeSource {
                writeSource = nil
                if !ws.isCancelled { ws.cancel() }
            }
            closer.release()
            gone(fd)
        }
    }

    // MARK: - the commands

    private func handle(_ request: [String: Any], _ ticket: Ticket, _ given: @escaping ([String: Any]) -> Void) {
        // One answer, and always one: a page that never replies to a script
        // would otherwise hold the bench — every later command waits behind it.
        // Once it is given, nothing more is done for the request.
        var answered = false
        let answer: ([String: Any]) -> Void = { reply in
            guard !answered else { return }
            answered = true
            ticket.cancel()
            given(reply)
        }
        let verb = Bench.requestVerb(request)
        let patience = verb == "wait" ? (request["seconds"] as? Double ?? 30) + 5
            : verb == "claude-setup" ? 90
            : Bench.agentPatience(verb, request) ?? 25
        let timeoutWork = DispatchWorkItem {
            answer(["error": "no answer within \(Int(patience)) s"])
        }
        ticket.onCancel { timeoutWork.cancel() }
        DispatchQueue.main.asyncAfter(deadline: .now() + patience, execute: timeoutWork)
        guard let browser else {
            answer(["error": "no browser"])
            return
        }
        if !verb.isEmpty,
           let rawFrom = (request["from"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawFrom.isEmpty, rawFrom != "settings" {
            heardFrom[rawFrom] = Date()
        }

        switch verb {
        case "tabs":
            // What Claude may see and no more (see Bench.visible): a script on
            // the socket is anyone's, Claude's own shell included.
            answer(["tabs": browser.tabs.filter { !Store.strict || visible($0, in: browser) }.map(describe)])

        case "downloads":
            // The downloads, and each one paused, resumed, cancelled, started
            // over or taken off the list; `fetch` starts one through a tab,
            // `quit` quits as ⌘Q would, without the question. Only on a
            // SEARCH_PROBE run: it reads and changes what you downloaded.
            guard Store.testing else { answer(["error": "downloads only works on a --test run"]); return }
            let downloads = Downloads.shared
            let item = (request["n"] as? Int).flatMap { n in downloads.items.first { $0.number == n } }
            switch request["action"] as? String ?? "" {
            case "fetch":
                guard let tab = find(request, in: browser), let url = (request["url"] as? String).flatMap(URL.init(string:))
                else { answer(missing(request)); return }
                tab.web.startDownload(using: URLRequest(url: url)) { browser.keep($0) }
            case "pause": item.map(downloads.pause)
            case "resume": item.map(downloads.resume)
            case "cancel": item.map(downloads.cancel)
            case "restart": item.map(downloads.restart)
            case "remove": item.map(downloads.remove)
            case "clear": downloads.clear()
            case "quit":
                downloads.quitWithoutAsking()
            case "list":
                guard let path = request["path"] as? String,
                      let data = downloadsListPicture()?.representation(using: .png, properties: [:])
                else { answer(["error": "list needs a path"]); return }
                try? data.write(to: URL(fileURLWithPath: path))
            case "popover":
                Arrivals.shared.listOpen = request["on"] as? Bool ?? true
            case "pdf-save":
                // The PDF viewer's own save button, pressed: the pointer over
                // the PDF brings its panel up, and the last of its controls
                // is Save. Straight to the viewer's view — a window in the
                // background takes a first click as a click to come forward.
                guard let web = browser.active?.built, let window = web.window,
                      let hud = web.subviews.first(where: { "\(type(of: $0))".contains("PDFHUD") })
                else { answer(["error": "no PDF on screen"]); return }
                let over = web.convert(NSPoint(x: web.bounds.midX, y: web.bounds.height - 60), to: nil)
                if let moved = NSEvent.mouseEvent(with: .mouseMoved, location: over, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
                    web.mouseMoved(with: moved)
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.8))
                guard let panel = hud.layer?.sublayers?.first, let save = panel.sublayers?.last else {
                    answer(["error": "the PDF viewer's panel didn't come up"])
                    return
                }
                let spot = hud.convert(NSPoint(x: panel.frame.minX + save.frame.midX, y: panel.frame.minY + save.frame.midY), to: nil)
                for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                    guard let event = NSEvent.mouseEvent(with: type, location: spot, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                         clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0)
                    else { continue }
                    switch type {
                    case .leftMouseDown: hud.mouseDown(with: event)
                    case .leftMouseUp: hud.mouseUp(with: event)
                    default: hud.mouseMoved(with: event)
                    }
                }
            case "hand":
                // A file handed over whole, through the selector the PDF
                // viewer's download button calls — asked for by name, as
                // WebKit asks, so a wrong name fails here too.
                let selector = NSSelectorFromString("_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:")
                guard browser.responds(to: selector), let web = browser.active?.built,
                      let path = request["path"] as? String, let data = FileManager.default.contents(atPath: path)
                else { answer(["error": "hand needs a path, a page, and the selector answered"]); return }
                browser.webView(web, saveDataToFile: data as NSData, suggestedFilename: (path as NSString).lastPathComponent as NSString,
                                mimeType: "application/pdf", originatingURL: web.url as NSURL?)
            default: break
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let arrivals = Arrivals.shared
                answer(["count": downloads.count, "overall": downloads.overall ?? -1,
                        "trips": arrivals.trips.count, "landings": arrivals.landings,
                        "finale": arrivals.finale.map { $0.ok ? "done" : "failed" } ?? "",
                        "button": arrivals.target.map { [Int($0.minX), Int($0.minY), Int($0.width), Int($0.height)] } ?? [],
                        "said": browser.announcement ?? "", "badge": NSApp.dockTile.badgeLabel ?? "",
                        "items": downloads.items.map { item in
                    let state: String = switch item.state {
                    case .starting: "starting"
                    case .running: "running"
                    case .paused: "paused"
                    case .done: "done"
                    case .failed(let why): "failed: \(why)"
                    case .cancelled: "cancelled"
                    }
                    return ["n": item.number, "name": item.name, "state": state, "received": item.received,
                            "expected": item.expected, "speed": Int(item.speed), "left": item.remaining.map { Int($0) } ?? -1,
                            "resumable": item.resumeData != nil, "retryable": item.retryable, "method": item.method, "there": item.there, "file": item.file?.path ?? "",
                            "host": item.host] as [String: Any]
                }])
            }

        case "open":
            guard let url = (request["url"] as? String).flatMap(Address.url(from:)), !Store.strict || Bench.web(url) else {
                answer(["error": "open needs a web address"])
                return
            }
            let tab = browser.benchOpen(url)
            house(tab)
            answer(describe(tab))

        case "go":
            guard let tab = find(request, in: browser) else { answer(missing(request)); return }
            guard let url = (request["url"] as? String).flatMap(Address.url(from:)), !Store.strict || Bench.web(url) else {
                answer(["error": "go needs a web address"])
                return
            }
            tab.go(to: url)
            answer(describe(tab))

        case "close":
            if (request["id"] as? String) == "all" {
                let mine = browser.tabs.filter { $0.bench }
                mine.forEach { browser.close($0) }
                answer(["closed": mine.count])
                return
            }
            guard let tab = find(request, in: browser) else { answer(missing(request)); return }
            guard tab.bench else {
                answer(["error": "not a bench tab — only tabs the bench opened can be closed from here"])
                return
            }
            browser.close(tab)
            answer(["closed": 1])

        case "wait":
            guard let tab = find(request, in: browser) else { answer(missing(request)); return }
            let limit = Date().addingTimeInterval(request["seconds"] as? Double ?? 20)
            wait(for: tab, until: limit, ticket: ticket, answer)

        case "sleep":
            // The sweep the timer makes once a minute, now — test runs only,
            // since it puts your tabs to sleep. A second on, every tab with
            // whether it went (see Sleep.swift).
            if (request["id"] as? String) == "sweep" {
                guard Store.testing else {
                    answer(["error": "sleep sweep only works on a --test run — it would put your tabs to sleep"])
                    return
                }
                browser.sleepIdle()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
                    answer(["tabs": browser.tabs.map(describe)])
                }
                return
            }
            // Now rather than after half an hour, but past every other check
            // a tab has to clear — the answer says which one kept it awake.
            guard let tab = find(request, in: browser) else { answer(missing(request)); return }
            browser.sleep(tab) { said in answer(["said": said, "asleep": tab.asleep]) }

        case "select":
            // Picking a tab takes the window over, which the bench never does
            // to someone using it: only on a SEARCH_PROBE run.
            guard Store.testing else {
                answer(["error": "select only works on a --test run — it would take your window over"])
                return
            }
            guard let tab = find(request, in: browser) else { answer(missing(request)); return }
            browser.select(tab)
            answer(describe(tab))

        case "text":
            guard let tab = find(request, in: browser) else { answer(missing(request)); return }
            house(tab)
            tab.web.evaluateJavaScript("document.body ? document.body.innerText : ''") { value, error in
                MainActor.assumeIsolated {
                    if let error { answer(["error": error.localizedDescription]); return }
                    var text = (value as? String) ?? ""
                    var cut = false
                    if text.count > 120_000 { text = String(text.prefix(120_000)); cut = true }
                    answer(["text": text, "truncated": cut, "url": tab.address?.absoluteString ?? "", "title": tab.title])
                }
            }

        case "eval":
            guard let tab = find(request, in: browser) else { answer(missing(request)); return }
            guard let js = request["js"] as? String else { answer(["error": "eval needs js"]); return }
            house(tab)
            // Search's own world is where its page scripts live (see Web.world).
            if request["world"] as? String == "search" {
                tab.web.evaluateJavaScript(js, in: nil, in: Web.world) { result in
                    switch result {
                    case .success(let value): answer(["value": Bench.plain(value)])
                    case .failure(let error): answer(["error": error.localizedDescription])
                    }
                }
                return
            }
            tab.web.evaluateJavaScript(js) { value, error in
                MainActor.assumeIsolated {
                    if let error { answer(["error": error.localizedDescription]); return }
                    answer(["value": Bench.plain(value)])
                }
            }

        case "tap":
            // A real click on an element, delivered to the view as mouse
            // events — trusted, as a hand's is — where `click` only runs
            // element.click() in the page, which a password manager, for one,
            // is right to ignore. `text=Sign in` picks a button or link by its
            // words. Only on a SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "tap only works on a --test run — it would click in your page"]); return }
            guard let tab = find(request, in: browser), let selector = request["selector"] as? String else { answer(missing(request)); return }
            house(tab)
            let view = tab.web
            // Keys held through the click: ⌘ for a tab beside, the glance's
            // keys (⇧⌘ out of the box) for a glance.
            var flags: NSEvent.ModifierFlags = []
            for name in request["mods"] as? [String] ?? [] {
                switch name {
                case "cmd": flags.insert(.command)
                case "shift": flags.insert(.shift)
                case "ctrl": flags.insert(.control)
                case "opt": flags.insert(.option)
                default: break
                }
            }
            // `@x,y`: a point on the page rather than an element — for what
            // isn't one, like the PDF viewer's own buttons. The pointer
            // arrives there first, as a hand's would, which is what brings
            // those buttons up.
            let spotted: [Double]? = selector.hasPrefix("@")
                ? selector.dropFirst().split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                : nil
            let script = spotted.map { "[\($0.first ?? 0), \($0.last ?? 0)]" } ?? Bench.locate(selector)
            view.evaluateJavaScript(script) { value, error in
                MainActor.assumeIsolated {
                    guard let point = (value as? [Double]) ?? spotted, point.count == 2, let window = view.window else {
                        answer(["error": error?.localizedDescription ?? "nothing matches \(selector)"])
                        return
                    }
                    let local = NSPoint(x: point[0], y: view.isFlipped ? point[1] : view.bounds.height - point[1])
                    let spot = view.convert(local, to: nil)
                    if spotted != nil, let moved = NSEvent.mouseEvent(
                        with: .mouseMoved, location: spot, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
                    ) {
                        view.mouseMoved(with: moved)
                        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
                    }
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        guard let event = NSEvent.mouseEvent(
                            with: type, location: spot, modifierFlags: flags,
                            timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: window.windowNumber, context: nil,
                            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
                        ) else { continue }
                        if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
                    }
                    answer(["ok": true, "at": point.map { Int($0) }])
                }
            }

        case "click", "type", "submit":
            guard let tab = find(request, in: browser) else { answer(missing(request)); return }
            guard let selector = request["selector"] as? String else {
                answer(["error": "\(verb) needs a selector"])
                return
            }
            house(tab)
            let text = request["text"] as? String ?? ""
            tab.web.evaluateJavaScript(Bench.act(verb, selector: selector, text: text)) { value, error in
                MainActor.assumeIsolated {
                    if let error { answer(["error": error.localizedDescription]); return }
                    let said = (value as? String) ?? "?"
                    answer(said == "ok" ? ["ok": true] : ["error": said])
                }
            }

        case "shot":
            guard let tab = find(request, in: browser) else { answer(missing(request)); return }
            house(tab)
            let path = (request["path"] as? String)
                ?? NSTemporaryDirectory() + "search-bench-\(Bench.short(tab)).png"
            let width = request["width"] as? Double
            shoot(tab, to: URL(fileURLWithPath: path), width: width, answer)

        case "probe":
            // The state of the window itself, for the bug that is not in a
            // page: which panels are up, whether something modal has the
            // app, and every window the app owns.
            var out: [String: Any] = [
                "settings": browser.tuning,
                "welcome": browser.welcoming,
                "passwords": browser.managing,
                "history": browser.recalling,
                "downloads": browser.hoarding,
                "bookmarks": browser.bookmarking,
                "field": browser.editing,
                "suggesting": browser.suggesting != nil,
                "offering": browser.offering != nil,
                "modal": NSApp.modalWindow.map { "\(type(of: $0)) “\($0.title)”" } ?? "",
                "look": browser.prefs.look.rawValue,
                "appearance": NSApp.appearance?.name.rawValue ?? "system",
                "key": NSApp.keyWindow.map { "\(type(of: $0)) “\($0.title)”" } ?? "",
            ]
            out["windows"] = NSApp.windows.map { window -> [String: Any] in
                [
                    "kind": "\(type(of: window))",
                    "title": window.title,
                    "visible": window.isVisible,
                    "level": window.level.rawValue,
                    "frame": [Int(window.frame.minX), Int(window.frame.minY), Int(window.frame.width), Int(window.frame.height)],
                    "number": window.windowNumber,
                ]
            }
            if let window = Links.window { out["lights"] = Bench.lights(of: window) }
            out["keysQuieted"] = PageView.quieted
            out["sync"] = ["on": SettingsSync.on, "waiting": SettingsSync.waiting, "offered": SettingsSync.offered, "who": Store.settings.string(forKey: "sync.who") ?? ""]
            // Full screen in the window (see Fullscreen.swift): the tab on
            // screen's word, the tab holding the window, the window itself,
            // and what the column makes of it — out, or its edge watched.
            out["fullscreen"] = [
                "window": Links.window?.styleMask.contains(.fullScreen) ?? false,
                "holder": Fullscreen.holder.map { String($0.uuidString.prefix(8)).lowercased() } ?? "",
                "tookWindow": Fullscreen.tookWindow,
                "immersed": browser.active?.immersed ?? false,
                "inWindow": browser.active?.inWindow ?? false,
                "column": browser.prefs.sidebar && !browser.folded && browser.active?.immersed != true,
                "edgeWatched": Fold.watching,
            ] as [String: Any]
            out["launch"] = Launch.marks
            if let back = Tab.lastReturn { out["lastReturn"] = ["away": back.away, "shownMs": back.shown] }
            // Settings › General › Web Inspector, as each page's WebKit has it.
            let asked = NSSelectorFromString("_developerExtrasEnabled")
            out["inspector"] = browser.tabs.compactMap { tab -> Bool? in
                guard let preferences = tab.built?.configuration.preferences, preferences.responds(to: asked) else { return nil }
                return preferences.value(forKey: "developerExtrasEnabled") as? Bool
            }
            // Settings › General › Pages at 120 Hz, as each page's WebKit has
            // it: true is held near 60, WebKit's own default.
            out["prefersNear60FPS"] = browser.tabs.compactMap { tab -> Bool? in
                guard let preferences = tab.built?.configuration.preferences else { return nil }
                return FrameRate.prefersNear60(preferences)
            }
            // The column folded away, out for a look, and the lights with it (see Fold.swift).
            // A link glanced at over the page (see Glance.swift), and where.
            out["glance"] = browser.glance?.tab.address?.absoluteString ?? ""
            out["glanceFrom"] = browser.glance.map { String($0.from.uuidString.prefix(8)).lowercased() } ?? ""
            out["peek"] = browser.peekTab?.address?.absoluteString ?? ""
            // Where the peek's page sits in the window, from its top-left corner, in points.
            if let web = browser.peekTab?.built, let window = web.window {
                let r = web.convert(web.bounds, to: nil)
                out["peekFrame"] = [Int(r.minX), Int(window.frame.height - r.maxY), Int(r.width), Int(r.height)]
            }
            out["folded"] = browser.folded
            out["peeking"] = browser.peeking
            out["sideHides"] = browser.prefs.sideHides
            out["lightsHidden"] = Fold.titlebar?.isHidden ?? false
            out["siteCard"] = SiteCardPanel.isShown
            // Whether this Mac lets the browser use its passkeys at all — the
            // one-time permission macOS asks a browser other than Safari for.
            switch ASAuthorizationWebBrowserPublicKeyCredentialManager().authorizationStateForPlatformCredentials {
            case .authorized: out["passkeyAccess"] = "authorized"
            case .denied: out["passkeyAccess"] = "denied"
            default: out["passkeyAccess"] = "notDetermined"
            }
            out["passkeyAsks"] = Passkeys.asked
            out["passkeyLast"] = Passkeys.last
            answer(out)

        case "press":
            // A key pressed on the app as a whole, through its event queue —
            // so its own shortcuts see it first, as they do a real press;
            // `key` goes straight to a page instead. Only on a SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "press only works on a --test run — it would press keys in your browser"]); return }
            guard let code = request["code"] as? Int, let chars = request["chars"] as? String
            else { answer(["error": "press needs a key code and the characters it types"]); return }
            var flags: NSEvent.ModifierFlags = []
            for name in request["mods"] as? [String] ?? [] {
                switch name {
                case "cmd": flags.insert(.command)
                case "shift": flags.insert(.shift)
                case "ctrl": flags.insert(.control)
                case "opt": flags.insert(.option)
                default: break
                }
            }
            // "repeat": the press a key held down sends again and again.
            let repeats = (request["mods"] as? [String] ?? []).contains("repeat")
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: Links.window?.windowNumber ?? 0, context: nil,
                    characters: chars, charactersIgnoringModifiers: chars,
                    isARepeat: repeats && type == .keyDown, keyCode: UInt16(code)
                ) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                answer(["active": browser.active.map { String($0.id.uuidString.prefix(8)).lowercased() } ?? ""])
            }

        case "key":
            // Keys pressed on a tab, as real key events handed to its view —
            // for what the page does with them, and what comes back unused.
            // Only on a SEARCH_PROBE run: it types into a page.
            guard Store.testing else { answer(["error": "key only works on a --test run — it would type into your page"]); return }
            guard let tab = find(request, in: browser), let text = request["text"] as? String else { answer(missing(request)); return }
            house(tab)
            let view = tab.web
            view.window?.makeFirstResponder(view)
            let before = PageView.quieted
            // What WebKit sends back through the app because the page didn't
            // use it: a key press seen here again after it was handed over.
            var pressed: [NSEvent] = []
            var resent = 0
            let watch = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                if pressed.contains(where: { PageView.same($0, event) }) { resent += 1 }
                return event
            }
            for character in text {
                let chars = String(character)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    guard let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: view.window?.windowNumber ?? 0, context: nil,
                        characters: chars, charactersIgnoringModifiers: chars,
                        isARepeat: false, keyCode: Bench.keyCode(for: character)
                    ) else { continue }
                    if type == .keyDown { pressed.append(event); view.keyDown(with: event) } else { view.keyUp(with: event) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if let watch { NSEvent.removeMonitor(watch) }
                answer(["typed": text, "sentBackUnused": resent, "quieted": PageView.quieted - before])
            }

        case "resize":
            // The window taken to another size in steps, a frame apart, the
            // way a hand drags its corner — for what that does to the title
            // bar. It moves the window, so only on a SEARCH_PROBE run.
            guard Store.testing else {
                answer(["error": "resize only works on a --test run — it would move your window"])
                return
            }
            guard let window = Links.window,
                  let width = request["width"] as? Double, let height = request["height"] as? Double
            else { answer(["error": "resize needs a width and a height"]); return }
            let steps = max(1, request["steps"] as? Int ?? 12)
            let from = window.frame
            func step(_ n: Int) {
                let t = CGFloat(n) / CGFloat(steps)
                var frame = from
                frame.size.width = from.width + (CGFloat(width) - from.width) * t
                frame.size.height = from.height + (CGFloat(height) - from.height) * t
                frame.origin.y = from.maxY - frame.height
                window.setFrame(frame, display: true)
                if n < steps {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { step(n + 1) }
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        answer(["size": [Int(window.frame.width), Int(window.frame.height)], "lights": Bench.lights(of: window)])
                    }
                }
            }
            step(1)

        case "hit":
            // What a press at a point of the window lands on, and whether
            // AppKit would carry the window off on a drag from there — the
            // question behind a tab that moved the window instead of itself.
            // Only looked at, unless asked for a double-click.
            guard let window = Links.window, let x = request["x"] as? Double, let y = request["y"] as? Double,
                  let frame = window.contentView?.superview
            else { answer(["error": "hit needs an x and a y"]); return }
            let point = NSPoint(x: x, y: Double(window.frame.height) - y)
            let hit = frame.hitTest(frame.convert(point, from: nil))
            if request["middle"] as? Bool == true {
                // The middle button pressed and let go there. A probe's window
                // is hidden and takes no events through the app, so they are
                // handed to the view that catches the middle button over the
                // tabs (MiddleClick in TabBar.swift), the topmost one there.
                guard Store.testing else { answer(["error": "hit … middle only works on a --test run"]); return }
                func catcher(in view: NSView) -> NSView? {
                    for sub in view.subviews.reversed() { if let found = catcher(in: sub) { return found } }
                    guard String(describing: type(of: view)).contains("Catch") else { return nil }
                    return view.convert(view.bounds, to: nil).contains(point) ? view : nil
                }
                guard let target = catcher(in: frame) else { answer(["error": "nothing catches the middle button there"]); return }
                let before = browser.tabs.count
                for type in [NSEvent.EventType.otherMouseDown, .otherMouseUp] {
                    guard let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                        pressure: type == .otherMouseUp ? 0 : 1
                    ) else { continue }
                    if type == .otherMouseDown { target.otherMouseDown(with: event) } else { target.otherMouseUp(with: event) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    answer(["tabsBefore": before, "tabsAfter": browser.tabs.count])
                }
                return
            }
            if request["three"] as? Bool == true {
                // A click with three fingers on the trackpad, at X Y of the
                // page on screen (from its top left: a hidden probe's page is
                // in a window of the backstage's, not under the point in
                // this one). Touches can't be made up, so the page's count of
                // them is set by hand and the click handed to the page (see
                // PageView.mouseDown). The small window it opens stays off
                // screen; `little` lists it.
                guard Store.testing else { answer(["error": "hit … three only works on a --test run"]); return }
                guard let page = browser.active?.built, let home = page.window else { answer(["error": "no page on screen"]); return }
                let at = page.convert(NSPoint(x: x, y: page.isFlipped ? y : page.bounds.height - y), to: nil)
                let before = LittleWindow.all.count
                LittleWindow.offscreen = true
                page.fingers = request["fingers"] as? Int ?? 3
                func event(_ type: NSEvent.EventType) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: home.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                       pressure: type == .leftMouseUp ? 0 : 1)
                }
                if let down = event(.leftMouseDown) { page.mouseDown(with: down) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    if let up = event(.leftMouseUp) { page.mouseUp(with: up) }
                    page.fingers = 0
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        LittleWindow.offscreen = false
                        answer([
                            "littlesBefore": before,
                            "littles": LittleWindow.all.map { $0.tab.address?.absoluteString ?? "" },
                            "private": LittleWindow.all.last?.tab.shy ?? false,
                            "page": browser.active?.address?.absoluteString ?? "",
                        ])
                    }
                }
                return
            }
            if request["double"] as? Bool == true {
                // A double-click there, handed to the view under it — through
                // the window it would never arrive, the probe being in the
                // back. On a test run only, and meant for a probe started
                // hidden, where the window changing size shows on no screen.
                guard Store.testing else { answer(["error": "hit … double only works on a --test run"]); return }
                let before = window.frame
                func event(_ type: NSEvent.EventType, _ clicks: Int) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks,
                                       pressure: type == .leftMouseUp ? 0 : 1)
                }
                for clicks in [1, 2] {
                    if let down = event(.leftMouseDown, clicks) { hit?.mouseDown(with: down) }
                    if let up = event(.leftMouseUp, clicks) { hit?.mouseUp(with: up) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    let after = window.frame
                    answer(["view": hit.map { String("\(type(of: $0))".prefix(60)) } ?? "",
                            "before": [Int(before.width), Int(before.height)], "after": [Int(after.width), Int(after.height)],
                            "zoomed": window.isZoomed])
                }
                return
            }
            answer([
                "view": hit.map { String("\(type(of: $0))".prefix(60)) } ?? "",
                "canMoveWindow": hit?.mouseDownCanMoveWindow ?? false,
                "windowMovable": window.isMovable,
                "titleBar": y <= Double(window.frame.height - window.contentLayoutRect.height),
            ])

        case "field":
            // Text put into the address field the way a paste puts it — the
            // whole of it replacing what is selected — or typed a character
            // at a time, each timed from the moment it goes in to the moment
            // the run loop next rests: the list worked out, SwiftUI's update
            // and Core Animation's commit included. Only on a SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "field only works on a --test run — it would type into your browser"]); return }
            guard let text = request["text"] as? String, !text.isEmpty else { answer(["error": "field needs some text"]); return }
            let pieces = request["type"] as? Bool == true ? text.map(String.init) : [text]
            if browser.fieldShowing { browser.askFocus() } else { browser.edit() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let field = Bench.addressField(in: Links.window?.contentView),
                      let editor = field.currentEditor() as? NSTextView
                else { answer(["error": "the address field has no editor"]); return }
                var times: [[Double]] = []
                @MainActor func next(_ index: Int) {
                    guard index < pieces.count else {
                        var out: [String: Any] = ["field": field.stringValue, "typed": browser.typed, "offers": browser.offers.map(\.key), "ms": times]
                        guard request["go"] as? Bool == true, let tab = browser.active else { answer(out); return }
                        // Then Return, as the field's own delegate takes it:
                        // how long until WebKit is loading the page.
                        out["viewWasBuilt"] = tab.built != nil
                        let start = CACurrentMediaTime()
                        var loading: Double?
                        let watch = tab.$loading.first(where: { $0 }).sink { _ in loading = (CACurrentMediaTime() - start) * 1000 }
                        browser.submit()
                        out["returned"] = (CACurrentMediaTime() - start) * 1000
                        Bench.whenResting(since: start) { rested in
                            out["rested"] = rested
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                                watch.cancel()
                                out["loading"] = loading ?? -1
                                answer(out)
                            }
                        }
                        return
                    }
                    let start = CACurrentMediaTime()
                    editor.insertText(pieces[index], replacementRange: NSRange(location: NSNotFound, length: 0))
                    let inserted = (CACurrentMediaTime() - start) * 1000
                    Bench.whenResting(since: start) { rested in
                        times.append([inserted, rested])
                        DispatchQueue.main.async { next(index + 1) }
                    }
                }
                next(0)
            }

        case "bookmark":
            // A bookmark picked from the button's list, through the same
            // call the list makes: how long until WebKit is loading it, and
            // until the run loop rests. Only on a SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "bookmark only works on a --test run — it would load a page in your tab"]); return }
            guard let url = (request["url"] as? String).flatMap(Address.url(from:)) else { answer(["error": "bookmark needs a url"]); return }
            // "new": into a new tab, whose page has yet to be built.
            if request["new"] as? Bool == true { browser.newTab() }
            guard let before = browser.active else { answer(["error": "no tab to open it in"]); return }
            browser.bookmarksOpen = true
            let built = before.built != nil
            var loading: Double?
            let start = CACurrentMediaTime()
            var watch: AnyCancellable? = before.$loading.first(where: { $0 }).sink { _ in loading = (CACurrentMediaTime() - start) * 1000 }
            browser.pickBookmark(url)
            let returned = (CACurrentMediaTime() - start) * 1000
            let target = browser.active ?? before
            if target.id != before.id {
                watch?.cancel()
                if target.loading {
                    loading = returned
                } else {
                    watch = target.$loading.first(where: { $0 }).sink { _ in loading = (CACurrentMediaTime() - start) * 1000 }
                }
            }
            let place: String = switch target.place {
            case .essential: "essential"
            case .kept: "kept"
            case .loose: "loose"
            }
            Bench.whenResting(since: start) { rested in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    watch?.cancel()
                    answer(["returned": returned, "loading": loading ?? -1, "rested": rested,
                            "viewWasBuilt": built, "listStillOpen": browser.bookmarksOpen,
                            "sameTab": target.id == before.id, "place": place])
                }
            }

        case "menu":
            // The Bookmarks menu as it is about to open: the menu bar
            // told it is being tracked, SwiftUI's own update run on it, its
            // first folder opened — then what each holds. Only on a
            // SEARCH_PROBE run; nothing is drawn.
            guard Store.testing else { answer(["error": "menu only works on a --test run"]); return }
            guard let main = NSApp.mainMenu, let menu = main.items.first(where: { $0.title == "Bookmarks" })?.submenu
            else { answer(["error": "no Bookmarks menu"]); return }
            let before = menu.items.count
            let wrapped = menu.delegate.map { "\(type(of: $0))" } ?? "none"
            let start = CACurrentMediaTime()
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: main)
            let filled = (CACurrentMediaTime() - start) * 1000
            menu.delegate?.menuNeedsUpdate?(menu)
            let folder = menu.items.first { $0.submenu != nil && $0.tag != 0 }?.submenu
            if let folder { folder.delegate?.menuNeedsUpdate?(folder) }
            // "open": the first bookmark in that folder picked, as a click would.
            if request["open"] as? Bool == true, let folder,
               let index = folder.items.firstIndex(where: { $0.representedObject is URL }) {
                folder.performActionForItem(at: index)
            }
            answer(["delegate": wrapped, "before": before, "after": menu.items.count, "ours": BookmarkMenu.shared.count, "fillMs": filled,
                    "titles": menu.items.prefix(8).map { $0.isSeparatorItem ? "—" : $0.title },
                    "firstFolder": folder?.items.prefix(4).map(\.title) ?? [],
                    "active": browser.active?.address?.absoluteString ?? ""])

        case "transfer":
            // Tabs › Transfer Tabs, as the menu bar has it: each submenu and
            // what it offers, and — "bring": NAME — that browser's item
            // picked as a click would, then the row as it came out. Only on
            // a SEARCH_PROBE run: it adds tabs.
            guard Store.testing else { answer(["error": "transfer only works on a --test run — it would add tabs to your row"]); return }
            guard let tabsMenu = NSApp.mainMenu?.items.first(where: { $0.title == "Tabs" })?.submenu,
                  let transfer = tabsMenu.items.first(where: { $0.title == "Transfer Tabs" })?.submenu
            else { answer(["error": "no Transfer Tabs menu"]); return }
            var offered: [String: Any] = [:]
            for item in transfer.items where item.submenu != nil {
                offered[item.title] = ["enabled": item.isEnabled, "items": item.submenu?.items.map(\.title) ?? []]
            }
            if let name = request["bring"] as? String {
                guard let bring = transfer.items.first(where: { $0.title == "Bring Tabs from" })?.submenu,
                      let index = bring.items.firstIndex(where: { $0.title == name })
                else { answer(["error": "no \(name) under Bring Tabs from", "menu": offered]); return }
                bring.performActionForItem(at: index)
            }
            DispatchQueue.main.async {
                answer(["menu": offered, "said": browser.announcement ?? "",
                        "active": browser.active?.address?.absoluteString ?? "",
                        "row": browser.tabs.map { ["url": $0.address?.absoluteString ?? "", "title": $0.title,
                                                   "place": "\($0.place)", "asleep": $0.asleep] }])
            }

        case "keyeq":
            // A ⌘ shortcut pressed while the page has the keyboard, put
            // through the app's key handling and then to the page's view, as
            // AppKit does with a key window — which a hidden probe hasn't.
            // Reports what Search did and what the page saw. Only on a
            // SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "keyeq only works on a --test run"]); return }
            guard let tab = browser.active, let web = tab.built, let window = web.window,
                  let chars = request["chars"] as? String, let code = request["code"] as? Int
            else { answer(["error": "keyeq needs a loaded tab, the characters and the key code"]); return }
            var flags: NSEvent.ModifierFlags = [.command]
            if (request["mods"] as? [String] ?? []).contains("shift") { flags.insert(.shift) }
            window.makeFirstResponder(web)
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(code)
            ) else { answer(["error": "no event"]); return }
            let before = (finding: browser.finding, summoning: browser.editing, folded: browser.folded)
            var firstPass = "search"
            if ContentView.keyHook?(event) != nil {
                firstPass = "page"
                _ = web.performKeyEquivalent(with: event)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                web.evaluateJavaScript("JSON.stringify(window.__keys || [])") { seen, _ in
                    MainActor.assumeIsolated {
                        answer(["firstPass": firstPass, "pageSaw": seen as? String ?? "",
                                "finding": [before.finding, browser.finding], "fieldUp": [before.summoning, browser.editing],
                                "folded": [before.folded, browser.folded]])
                    }
                }
            }

        case "find":
            // Find on Page in the tab in front: a word put in the field, the
            // next match or the one before, the bar closed, or nothing done
            // at all — then what the bar says beside the field, and the match
            // the page has selected. Only on a SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "find only works on a --test run"]); return }
            // "times": Return held down — that many steps asked for at once.
            let times = max(1, request["times"] as? Int ?? 1)
            switch request["action"] as? String ?? "" {
            case "next": for _ in 0..<times { browser.look(forward: true) }
            case "previous": for _ in 0..<times { browser.look(forward: false) }
            case "close": browser.closeFind()
            case "state": break
            default:
                // "type": a letter at a time with no wait between them, as
                // quick fingers type it.
                let text = request["text"] as? String ?? ""
                browser.openFind()
                if request["type"] as? Bool == true {
                    for end in text.indices { browser.needle = String(text[...end]) }
                } else {
                    browser.needle = text
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let selection = """
                (function () { var s = getSelection(); if (!s.rangeCount || s.isCollapsed) return '';
                  var e = s.getRangeAt(0).startContainer.parentElement; return (e && e.id ? e.id + ':' : '') + s.toString(); })()
                """
                let web = browser.active?.built
                // Asked quietly: looked at the public way, the page would
                // count as touched for having been looked at.
                web?.evaluateQuietly(selection, in: .page) { value, _ in
                    MainActor.assumeIsolated {
                        answer(["finding": browser.finding, "needle": browser.needle, "missed": browser.missed,
                                "said": browser.tally?.said ?? "", "count": browser.tally?.count ?? -1,
                                "place": browser.tally?.place ?? -1, "selected": value as? String ?? "",
                                "counts": web.map { PageFind.counts($0) } ?? false])
                    }
                }
                if web == nil { answer(["finding": browser.finding, "needle": browser.needle, "said": ""]) }
            }

        case "peek":
            // A link's page in the peek panel over the tab in front, as a
            // shift-click on it would open it (see Peek.swift); "close" puts
            // it away. Only on a SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "peek only works on a --test run"]); return }
            if request["url"] as? String == "close" {
                browser.closePeek()
                answer(["peek": ""])
                return
            }
            guard let tab = browser.active, let text = request["url"] as? String, let url = URL(string: text)
            else { answer(["error": "peek needs a tab in front and an address"]); return }
            browser.peek(url, from: tab)
            answer(["peek": url.absoluteString])

        case "pull":
            // Two fingers sideways over the page: DX points in STEPS scroll
            // events spread over MS milliseconds, with a trackpad's phases,
            // handed to the page's view — for the swipe back and forward.
            // ZOOM magnifies the page first, as a pinch would. Reports where
            // the tab is after. Only on a SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "pull only works on a --test run"]); return }
            guard let tab = browser.active, let web = tab.built, let dx = request["dx"] as? Double
            else { answer(["error": "pull needs a loaded tab and a distance"]); return }
            let steps = max(2, request["steps"] as? Int ?? 10)
            let ms = max(1, request["ms"] as? Double ?? 200)
            let before = tab.address?.absoluteString ?? ""
            // Over the middle of the page, so the page has an element under
            // the fingers to say whether the swipe is its own. A made event
            // has no window, and WebKit reads its place on screen as a place
            // in the window.
            let middle = web.convert(CGPoint(x: web.bounds.midX, y: web.bounds.midY), to: nil)
            let ground = NSScreen.screens.first?.frame.height ?? 0
            // DY: a little up or down along the way, as a hand never swipes
            // dead level. GLIDE: the momentum events a flick sends after the
            // fingers lift — they reach whatever page is there by then.
            let drift = request["dy"] as? Double ?? 0
            let glide = request["glide"] as? Int ?? 0
            func send(_ phase: Int64, _ delta: Double, _ vertical: Double = 0, momentum: Int64 = 0) {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(vertical), wheel2: Int32(delta), wheel3: 0) else { return }
                cg.location = CGPoint(x: middle.x, y: ground - middle.y)
                cg.setIntegerValueField(CGEventField(rawValue: 88)!, value: 1) // kCGScrollWheelEventIsContinuous
                cg.setIntegerValueField(CGEventField(rawValue: 99)!, value: phase) // kCGScrollWheelEventScrollPhase
                cg.setIntegerValueField(CGEventField(rawValue: 123)!, value: momentum) // kCGScrollWheelEventMomentumPhase
                cg.setIntegerValueField(CGEventField(rawValue: 96)!, value: Int64(vertical)) // kCGScrollWheelEventPointDeltaAxis1
                cg.setIntegerValueField(CGEventField(rawValue: 97)!, value: Int64(delta)) // kCGScrollWheelEventPointDeltaAxis2
                if let event = NSEvent(cgEvent: cg) { web.scrollWheel(with: event) }
            }
            var wait = 0.0
            if let zoom = request["zoom"] as? Double {
                web.setMagnification(zoom, centeredAt: CGPoint(x: web.bounds.midX, y: web.bounds.midY))
                wait = 0.5
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                send(1, 0)
                for n in 1...steps {
                    DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000 * Double(n) / Double(steps)) {
                        send(2, dx / Double(steps), drift / Double(steps))
                        if n == steps {
                            send(4, 0)
                            for g in 0..<glide {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(g + 1)) {
                                    let fade = pow(0.92, Double(g + 1)), last = g == glide - 1
                                    send(0, last ? 0 : dx / Double(steps) * fade, last ? 0 : drift / Double(steps) * fade,
                                         momentum: g == 0 ? 1 : (last ? 3 : 2))
                                }
                            }
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000 + 0.016 * Double(glide) + 1.2) {
                    answer(["before": before, "after": tab.address?.absoluteString ?? "", "zoom": Double(web.magnification)])
                }
            }

        case "leave":
            // The question a page raises before it is left, or before its
            // tab is closed by hand (see Dialogs.swift): whether one is up,
            // what it says and over which tab, and how many wait behind it.
            // `stay` and `go` answer it as its two buttons do. Only on a
            // SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "leave only works on a --test run"]); return }
            if let act = request["action"] as? String, let ask = browser.leaveAsking {
                // The sheet itself where there is one, as a click on its
                // button ends it; hidden, there is none (see askToLeave).
                if let sheet = ask.alert?.window, let under = sheet.sheetParent {
                    under.endSheet(sheet, returnCode: act == "go" ? .alertFirstButtonReturn : .alertSecondButtonReturn)
                } else {
                    ask.finish?(act == "go")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let ask = browser.leaveAsking
                answer(["asking": ask != nil, "says": ask?.alert?.messageText ?? "", "detail": ask?.alert?.informativeText ?? "",
                        "buttons": ask?.alert?.buttons.map(\.title) ?? [], "waiting": browser.leaveAsks.count,
                        "tab": ask?.tab.map { String($0.uuidString.prefix(8)).lowercased() } ?? "",
                        "sheet": ask?.alert?.window.sheetParent != nil, "closing": browser.parting.count])
            }

        case "close-after":
            // Close Tabs Below, or to the Right, as a tab's menu has it:
            // what the menu calls it and how many tabs it would close —
            // and, asked to, the closing, or Close Other Tabs from the same
            // menu. Only on a SEARCH_PROBE run: it closes tabs.
            guard Store.testing else { answer(["error": "close-after only works on a --test run"]); return }
            guard let tab = find(request, in: browser) else { answer(missing(request)); return }
            let going = browser.tabsAfter(tab).count
            if request["close"] as? Bool == true { browser.closeAfter(tab) }
            // "others": the line above it in the same menu, Close Other Tabs.
            if request["others"] as? Bool == true { browser.closeOthers(but: tab) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                // And the Tabs menu's own line for it, as the menu bar has
                // it for the tab on screen.
                let tabsMenu = NSApp.mainMenu?.items.first { $0.title == "Tabs" }?.submenu
                if let main = NSApp.mainMenu { NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: main) }
                if let tabsMenu { tabsMenu.delegate?.menuNeedsUpdate?(tabsMenu) }
                let item = tabsMenu?.items.first { $0.title == browser.closeAfterTitle }
                answer(["title": browser.closeAfterTitle, "after": going, "tabs": browser.tabs.count,
                        "menu": item.map { $0.isEnabled ? "enabled" : "disabled" } ?? "missing"])
            }

        case "place":
            // A tab put at another place in the row, as a drag would.
            guard let id = request["id"] as? String, let to = request["to"] as? Int,
                  let tab = browser.tabs.first(where: { Bench.short($0) == id })
            else { answer(["error": "place needs a tab id and an index"]); return }
            browser.move(tab, to: to)
            answer(["at": browser.tabs.firstIndex { $0.id == tab.id } ?? -1])

        case "history":
            // How many places the History window lists, and how many entries
            // its file holds as this is answered: a visit is in the file a
            // moment after it is made, and a quit in between must not lose
            // it. `clear` is History › Clear History. Only on a SEARCH_PROBE
            // run: it is the history being read and emptied.
            guard Store.testing else { answer(["error": "history only works on a --test run"]); return }
            if request["action"] as? String == "clear" { browser.clearHistory() }
            let written = (try? Data(contentsOf: Store.file("history.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [Any] }
            answer(["kept": browser.history.everything().count, "file": written?.count ?? -1])

        case "pin":
            // Where a tab sits: a square, a pinned line, or neither; or
            // Clear, which closes every tab that is neither.
            let how = request["how"] as? String ?? ""
            if how == "clear" {
                browser.clearTabs()
                answer(["tabs": browser.tabs.count])
                return
            }
            guard let id = request["id"] as? String,
                  let tab = browser.tabs.first(where: { Bench.short($0) == id })
            else { answer(["error": "pin needs a tab id"]); return }
            if how == "essential" || how == "line", tab.isBlank {
                answer(["error": "a blank tab can't be pinned"])
                return
            }
            switch how {
            case "essential": browser.pin(tab)
            case "line": browser.keep(tab)
            case "none": browser.put(tab, .loose, at: 0)
            case "close": browser.close(tab)
            default: answer(["error": "pin ID essential|line|none|close, or pin clear"]); return
            }
            answer(["at": browser.tabs.firstIndex { $0.id == tab.id } ?? -1, "asleep": tab.asleep])

        case "groups":
            // The tabs' groups, and what the column's own controls do to
            // them. `press` is the group's line pressed where a hand would,
            // `drag` a hand carrying a line; both go through the window's
            // real views. Only on a SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "groups only works on a --test run"]); return }
            let name = request["name"] as? String ?? ""
            let group = browser.groups.first { $0.name == name }
            func presser(_ index: Int) -> GroupPresser? {
                func all(in view: NSView) -> [GroupPresser] {
                    (view as? GroupPresser).map { [$0] } ?? view.subviews.flatMap(all)
                }
                guard let frame = Links.window?.contentView?.superview else { return nil }
                let found = all(in: frame).sorted {
                    $0.convert($0.bounds, to: nil).minY > $1.convert($1.bounds, to: nil).minY
                }
                return found.indices.contains(index) ? found[index] : nil
            }
            func state() -> [String: Any] {
                [
                    "groups": browser.groups.map { group in
                        ["name": group.name, "site": group.site, "folded": group.folded,
                         "tabs": browser.tabs.filter { $0.group == group.id }.map(\.label)] as [String: Any]
                    },
                    "free": browser.tabs.filter { $0.place == .loose && $0.group == nil }.map(\.label),
                    "row": browser.tabs.map(\.label),
                    "active": browser.active?.label ?? "",
                    "canGroup": browser.canGroup,
                    "closed": browser.closedGroups.map(\.pages.count),
                    "editing": browser.editingGroup != nil,
                    "ghosts": browser.ghosts.count,
                ]
            }
            switch request["how"] as? String ?? "state" {
            case "state": break
            case "group": browser.groupBySite()
            case "clear": browser.clearTabs()
            case "new": browser.newTab()
            case "reopen": browser.reopen()
            case "switch": browser.prefs.tabGroups = request["name"] as? String != "off"
            case "fold": if let group { browser.toggleFold(group.id) }
            case "ungroup": if let group { browser.ungroup(group.id) }
            case "close": if let group { browser.closeGroup(group.id) }
            case "undo": if let last = browser.closedGroups.last { browser.reopenGroup(last) }
            case "rename": if let group { browser.beginGroupRename(group.id); browser.finishGroupRename(group.id, name: request["to"] as? String ?? "") }
            case "press":
                guard let window = Links.window, let view = presser(request["index"] as? Int ?? 0) else {
                    answer(["error": "no group line there"])
                    return
                }
                let middle = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
                let clicks = request["clicks"] as? Int ?? 1
                for click in 1...max(1, clicks) {
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        guard let event = NSEvent.mouseEvent(
                            with: type, location: middle, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: click,
                            pressure: type == .leftMouseUp ? 0 : 1
                        ) else { continue }
                        if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
                    }
                }
            case "where":
                guard let view = presser(request["index"] as? Int ?? 0), let window = Links.window else {
                    answer(["error": "no group line there"])
                    return
                }
                let box = view.convert(view.bounds, to: nil)
                answer(["x": box.midX, "y": window.frame.height - box.midY])
                return
            case "drag":
                guard let window = Links.window, let from = request["from"] as? [Double], let to = request["to"] as? [Double],
                      from.count == 2, to.count == 2
                else { answer(["error": "drag needs from and to"]); return }
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                let height = Double(window.frame.height)
                func send(_ type: NSEvent.EventType, _ x: Double, _ y: Double) {
                    guard let event = NSEvent.mouseEvent(
                        with: type, location: NSPoint(x: x, y: height - y), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
                    ) else { return }
                    window.sendEvent(event)
                }
                let steps = request["steps"] as? Int ?? 24
                func step(_ n: Int) {
                    let t = Double(n) / Double(steps)
                    let (x, y) = (from[0] + (to[0] - from[0]) * t, from[1] + (to[1] - from[1]) * t)
                    if n == 0 { send(.leftMouseDown, x, y) }
                    send(.leftMouseDragged, x, y)
                    if n < steps {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { step(n + 1) }
                    } else {
                        send(.leftMouseUp, x, y)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            answer(state().merging(["key": window.isKeyWindow, "appActive": NSApp.isActive]) { $1 })
                        }
                    }
                }
                // Dropped by a window that isn't key yet, which takes a moment.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { step(0) }
                return
            default:
                answer(["error": "groups [state|group|clear|new|reopen|switch on|off|fold NAME|ungroup NAME|close NAME|undo|rename NAME TO|press N [CLICKS]|where N|drag X Y X Y]"])
                return
            }
            // After the animation's start, so what is asked of it has landed.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { answer(state()) }

        case "window":
            // The browser's window, when a probe started hidden came up
            // without one: the Window menu's own item for it.
            guard Store.testing else { answer(["error": "window only works on a --test run"]); return }
            if Links.window?.contentView != nil, NSApp.windows.contains(where: { $0 === Links.window }) {
                answer(["window": "there"])
                return
            }
            let items = NSApp.mainMenu?.items.first { $0.submenu?.title == "Window" }?.submenu?.items ?? []
            guard let item = items.first(where: { $0.title == "Search" }), let action = item.action else {
                answer(["error": "no Search item in the Window menu", "items": items.map(\.title)])
                return
            }
            NSApp.sendAction(action, to: item.target, from: item)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                answer(["window": NSApp.windows.map { "\(type(of: $0))" }, "hidden": NSApp.isHidden])
            }

        case "files":
            // Files in and out as File › Open File… and the Bookmarks menu
            // take them, without their panels — or the panel itself, put up
            // and taken down again. Only on a SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "files only works on a --test run"]); return }
            let paths = (request["paths"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
            switch request["action"] as? String {
            case "open":
                browser.openFiles(paths)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    answer(["active": browser.active?.address?.absoluteString ?? "", "tabs": browser.tabs.count])
                }
            case "import":
                guard let file = paths.first else { answer(["error": "files import needs a path"]); return }
                let came = browser.importBookmarks(from: file)
                answer(["came": came, "total": browser.bookmarks.count,
                        "folders": browser.bookmarks.roots.filter(\.isFolder).map(\.title)])
            case "export":
                guard let file = paths.first else { answer(["error": "files export needs a path"]); return }
                answer(["written": browser.exportBookmarks(to: file), "total": browser.bookmarks.count])
            case "menu":
                // The menu bar's lines for them, with their keys, as AppKit has
                // them — without opening a panel on anybody's screen.
                func lines(_ title: String) -> [String] {
                    let menu = NSApp.mainMenu?.items.first { $0.submenu?.title == title }?.submenu
                    return (menu?.items ?? []).filter { !$0.isSeparatorItem }.map { item in
                        let keys = item.keyEquivalent.isEmpty ? "" : " \(item.keyEquivalentModifierMask.contains(.command) ? "⌘" : "")\(item.keyEquivalent)"
                        return item.title + keys + (item.isEnabled ? "" : " (off)")
                    }
                }
                answer(["file": lines("File"), "bookmarks": lines("Bookmarks").prefix(6).map { $0 }])
            default:
                answer(["error": "files open PATH…|import PATH|export PATH|menu"])
            }

        case "permit":
            // What sites were allowed, the question at the top of the page and the
            // pop-up notice (see Permissions.swift) — read anywhere, answered
            // only on a SEARCH_PROBE run.
            let kept = SitePermissions.shared
            func state() -> [String: Any] {
                var out: [String: Any] = [
                    "asking": browser.asking.map { ["host": $0.host, "kinds": $0.kinds.map(\.rawValue), "question": $0.question] as [String: Any] } ?? NSNull(),
                    "waiting": browser.asks.count,
                    "popup": browser.blockedPopup.map { ["host": $0.host, "url": $0.url?.absoluteString ?? ""] as [String: Any] } ?? NSNull(),
                    "sites": kept.sites.mapValues { answers in Dictionary(uniqueKeysWithValues: answers.map { ($0.key.rawValue, $0.value.rawValue) }) },
                ]
                if Store.testing { out["notified"] = WebNotifications.shared.shown }
                // The tab on screen: what its site may use as that tab knows
                // it, and what it was answered there as a private tab —
                // which the settings never hear of (see Permissions.swift).
                if let tab = browser.active, let host = tab.address?.host()?.lowercased() {
                    out["here"] = Dictionary(uniqueKeysWithValues: Permission.keptKinds.compactMap { kind in
                        browser.choice(kind, for: host, in: tab).map { (kind.rawValue, $0.rawValue) }
                    })
                    out["own"] = Dictionary(uniqueKeysWithValues: (tab.answers[host] ?? [:]).map { ($0.key.rawValue, $0.value.rawValue) })
                }
                out["answered"] = Bench.permitAnswer.map { $0 as Any } ?? NSNull()
                if let tab = browser.active { out["capture"] = ["camera": tab.capture.camera.rawValue, "microphone": tab.capture.microphone.rawValue, "screen": tab.capture.screen.rawValue] }
                // Where the Mac is, as macOS lets Search know it (see Location.swift).
                var location: [String: Any] = ["macOS": LocationFeed.shared.authorization, "refused": browser.locationRefused,
                                               "provider": LocationFeed.shared.installed, "asked": LocationFeed.shared.asked]
                if let handed = LocationFeed.shared.handed {
                    location["accuracy"] = Int(handed.accuracy)
                    location["secondsAgo"] = Int(-handed.at.timeIntervalSinceNow)
                }
                out["location"] = location
                // Speech recognition, as macOS lets Search have it (see SpeechAccess.swift).
                out["speech"] = ["macOS": SpeechAccess.authorization, "refused": browser.speechRefused?.rawValue ?? NSNull(),
                                 "heard": SpeechAccess.heard] as [String: Any]
                return out
            }
            let action = request["action"] as? String ?? "state"
            guard action == "state" || Store.testing else { answer(["error": "permit \(action) only works on a --test run"]); return }
            switch action {
            case "allow", "deny":
                guard browser.asking != nil else { answer(["error": "nothing is being asked"]); return }
                browser.answerAsk(action == "allow")
            case "set":
                guard let host = request["host"] as? String, let kind = (request["kind"] as? String).flatMap(Permission.init(rawValue:)) else {
                    answer(["error": "permit set HOST KIND allow|block|ask"]); return
                }
                kept.set(Choice(rawValue: request["choice"] as? String ?? ""), kind, for: host.lowercased())
            case "forget":
                if let host = request["host"] as? String { kept.forget(host.lowercased()) } else { kept.forgetAll() }
            case "ask":
                // The page in the tab on screen asking for something, handed
                // over as WebKit hands it: a page WebKit doesn't take for
                // focused — every page of a probe started hidden — is never
                // let ask at all.
                guard let tab = browser.active, let host = tab.address?.host()?.lowercased(),
                      let kind = (request["kind"] as? String).flatMap(Permission.init(rawValue:))
                else { answer(["error": "permit ask KIND, with a page on screen"]); return }
                Bench.permitAnswer = nil
                browser.ask([kind], host: host, from: tab.web) { Bench.permitAnswer = $0 }
            case "pop":
                // And opening a window by itself, without a click or a key.
                guard let tab = browser.active, let host = tab.address?.host()?.lowercased()
                else { answer(["error": "permit pop, with a page on screen"]); return }
                Bench.permitAnswer = browser.mayPop(URL(string: "https://example.com/opened-by-itself"), on: host, from: tab)
            case "popup-open": browser.openBlockedPopup()
            case "popup-allow": browser.allowPopups()
            case "pause": browser.active?.toggleCapturePause()
            case "picture":
                // The question and the pop-up notice as they are drawn over
                // the page, light and dark, to a PNG — without a window.
                guard let path = request["path"] as? String else { answer(["error": "permit picture PATH"]); return }
                let sample = browser.asking ?? browser.tabs.first?.built.map { PermissionAsk(host: "maps.example.com", kinds: [.location], page: $0) { _ in } }
                let notice = BlockedPopup(host: "www.example.com", url: URL(string: "https://example.com/window"), tab: browser.activeID ?? UUID())
                let card = HStack(alignment: .top, spacing: 24) {
                    ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                        VStack(spacing: 8) {
                            if let sample { PermissionCard(ask: sample, browser: browser) }
                            PopupNotice(blocked: notice, browser: browser)
                            SpeechNotice(refusal: .permission, browser: browser)
                            SpeechNotice(refusal: .service, browser: browser)
                        }
                        .padding(24)
                        .frame(width: 560)
                        .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.96))
                        .environment(\.colorScheme, scheme)
                    }
                }
                let renderer = ImageRenderer(content: card)
                renderer.scale = 2
                guard let image = renderer.nsImage, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:])
                else { answer(["error": "nothing drawn"]); return }
                try? png.write(to: URL(fileURLWithPath: path))
                answer(["path": path])
                return
            case "click-page": WebNotifications.shared.clickLast(from: "page", browser: browser)
            case "click-worker": WebNotifications.shared.clickLast(from: "worker", browser: browser)
            default: break
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { answer(state()) }

        case "translate":
            // The page on screen, translated or put back as View › Translate
            // does it, and what the translator knows of it. A test run marks
            // each piece instead of translating it (see Translate.swift).
            // Languages, rules and the menus of the page's bar change only on
            // a test run, whose settings are its own.
            let translator = Translator.shared
            guard let tab = find(request, in: browser) ?? browser.active else { answer(["error": "no tab"]); return }
            let action = request["action"] as? String ?? ""
            guard ["", "off", "read", "menu", "popover"].contains(action) || Store.testing else {
                answer(["error": "translate \(action) only works on a --test run"]); return
            }
            let menus = ["target": translator.targetMenu, "source": translator.sourceMenu, "rules": translator.rulesMenu]
            switch action {
            case "on":
                translator.translate(tab, browser: browser)
            case "accept":
                translator.accept(tab, browser: browser)
            case "off":
                translator.showOriginal(tab)
            case "read":
                translator.read(tab, browser: browser)
            case "dismiss":
                translator.dismiss()
            case "offer":
                translator.offers = request["on"] as? Bool ?? true
            case "target":
                // What pages are translated into, as Settings sets it: nothing
                // translated changes. "" is the Mac's language.
                let key = request["language"] as? String ?? ""
                translator.setTarget(key.isEmpty ? nil : key)
            case "rule":
                let rule = TranslateRule(rawValue: request["rule"] as? String ?? "")
                let subject = request["subject"] as? String ?? ""
                if request["kind"] as? String == "site" {
                    translator.setRule(rule, site: subject, shy: tab.shy)
                } else {
                    translator.setRule(rule, language: subject)
                }
            case "forget-rules":
                for kept in translator.rules {
                    if let code = kept.language { translator.setRule(nil, language: code) }
                    if let host = kept.site { translator.setRule(nil, site: host, shy: false) }
                }
                for key in ["translate.target", "translate.accepted", "translate.nudged", "translate.offer"] { Store.settings.removeObject(forKey: key) }
                translator.setTarget(nil)
            case "menu":
                // One of the bar's menus as words, or a line of it picked as
                // a click would pick it.
                guard let build = menus[request["which"] as? String ?? ""] else { answer(["error": "which menu: target, source or rules"]); return }
                let entries = build(tab, browser)
                if let title = request["pick"] as? String {
                    guard Store.testing else { answer(["error": "picking only works on a --test run"]); return }
                    guard TranslateMenu.pick(title, in: entries) else { answer(["error": "no line \(title)", "menu": TranslateMenu.describe(entries)]); return }
                } else {
                    answer(["menu": TranslateMenu.describe(entries)])
                    return
                }
            case "popover":
                guard let path = request["path"] as? String else { answer(["error": "popover needs a path"]); return }
                let host = NSHostingView(rootView: AnyView(TranslatePopover(browser: browser, tab: tab).fixedSize()))
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = NSApp.effectiveAppearance
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    host.frame = NSRect(origin: .zero, size: host.fittingSize)
                    guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { answer(["error": "nothing drawn"]); return }
                    host.cacheDisplay(in: host.bounds, to: picture)
                    do {
                        try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                        answer(["saved": path])
                    } catch { answer(["error": error.localizedDescription]) }
                    window.contentView = nil
                }
                return
            default: break
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let progress = translator.progress[tab.id]
                let site = Translator.site(of: tab.address)
                answer(["language": translator.read[tab.id]?.code ?? "", "detected": translator.read[tab.id]?.detected ?? "",
                        "target": translator.target, "readable": translator.readable,
                        "translated": translator.translated.contains(tab.id), "cached": translator.hasCachedTranslation(tab.id),
                        "offered": translator.offered == tab.id,
                        "settled": translator.settled == tab.id, "nudge": translator.nudge ?? "", "trouble": translator.trouble ?? "",
                        "sent": progress?.sent ?? 0, "done": progress?.done ?? 0,
                        "site": site ?? "", "siteRule": site.flatMap { translator.rule(site: $0, shy: tab.shy)?.rawValue } ?? "",
                        "languageRule": translator.read[tab.id].flatMap { translator.rule(language: $0.code)?.rawValue } ?? "",
                        "rules": translator.rules.map { ["language": $0.language ?? "", "site": $0.site ?? "", "rule": $0.rule.rawValue] },
                        "kept": ["always": Store.settings.stringArray(forKey: "translate.always") ?? [],
                                 "never": Store.settings.stringArray(forKey: "translate.never") ?? [],
                                 "sites": Store.settings.dictionary(forKey: "translate.sites") ?? [:]]])
            }

        case "autofill":
            // Addresses and cards kept, and what hangs from the box the caret
            // is in — a strong password included (see AutoFill.swift). Kept
            // ones are added, picked and cleared only on a SEARCH_PROBE run.
            let action = request["action"] as? String ?? "state"
            guard action == "state" || Store.testing else { answer(["error": "autofill \(action) only works on a --test run"]); return }
            switch action {
            case "add-contact":
                var contact = Contact()
                let fields = request["fields"] as? [String: String] ?? [:]
                contact.name = fields["name"] ?? ""; contact.email = fields["email"] ?? ""; contact.phone = fields["phone"] ?? ""
                contact.organization = fields["organization"] ?? ""; contact.street = fields["street"] ?? ""; contact.street2 = fields["street2"] ?? ""
                contact.city = fields["city"] ?? ""; contact.region = fields["region"] ?? ""; contact.postal = fields["postal"] ?? ""; contact.country = fields["country"] ?? ""
                AutoFill.save(AutoFill.contacts() + [contact])
            case "add-card":
                let fields = request["fields"] as? [String: String] ?? [:]
                let card = PaymentCard(name: fields["name"] ?? "", number: (fields["number"] ?? "").filter(\.isNumber),
                                       month: Int(fields["month"] ?? "") ?? 1, year: Int(fields["year"] ?? "") ?? 2030)
                AutoFill.save(AutoFill.cards() + [card])
            case "clear":
                AutoFill.save([Contact]())
                AutoFill.save([PaymentCard]())
            case "pick":
                let n = request["n"] as? Int ?? 0
                if let offer = browser.autofilling {
                    if offer.category == "card", offer.cards.indices.contains(n) { browser.fill(offer.cards[n]) }
                    else if offer.contacts.indices.contains(n) { browser.fill(offer.contacts[n]) }
                }
            case "strong":
                browser.useStrongPassword()
            case "picture":
                // The lists and the panel, light and dark, to a PNG — without a window.
                guard let path = request["path"] as? String, let tab = browser.active else { answer(["error": "autofill picture PATH, with a tab"]); return }
                let spot = CGRect(x: 0, y: 0, width: 300, height: 30)
                let contacts = AutoFill.contacts(), cards = AutoFill.cards()
                let views = HStack(alignment: .top, spacing: 24) {
                    ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                        HStack(alignment: .top, spacing: 16) {
                            VStack(alignment: .leading, spacing: 110) {
                                AutoFillList(browser: browser, offer: AutoFillOffer(tab: tab.id, spot: spot, category: "address", contacts: contacts, cards: [], host: "x"))
                                AutoFillList(browser: browser, offer: AutoFillOffer(tab: tab.id, spot: spot, category: "card", contacts: [], cards: cards, host: "x"))
                                AccountList(browser: browser, asked: Browser.Suggesting(tab: tab.id, spot: spot, logins: [], host: "x", clear: false, strong: AutoFill.strongPassword()))
                            }
                            .frame(width: 320, height: 420, alignment: .topLeading)
                            AutoFillPanel(browser: browser).frame(width: 640)
                        }
                        .padding(20)
                        .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.96))
                        .environment(\.colorScheme, scheme)
                    }
                }
                let renderer = ImageRenderer(content: views)
                renderer.scale = 1.5
                guard let image = renderer.nsImage, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:])
                else { answer(["error": "nothing drawn"]); return }
                try? png.write(to: URL(fileURLWithPath: path))
                answer(["path": path])
                return
            default: break
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                answer([
                    "offer": browser.autofilling.map { ["category": $0.category, "contacts": $0.contacts.count, "cards": $0.cards.count] as [String: Any] } ?? NSNull(),
                    "strong": browser.suggesting?.strong ?? NSNull(),
                    "accounts": browser.suggesting?.logins.count ?? 0,
                    "contacts": AutoFill.contacts().count,
                    "cards": AutoFill.cards().map { $0.title },
                ])
            }

        case "windowfs":
            // The window in or out of full screen, as the green button does.
            // Only on a SEARCH_PROBE run.
            guard Store.testing, let window = Links.window else { answer(["error": "windowfs only works on a --test run"]); return }
            window.toggleFullScreen(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                answer(["fullScreen": window.styleMask.contains(.fullScreen)])
            }

        case "front":
            // The test window on screen and in front, key, for a page that
            // only asks for something while it is focused — the camera, where
            // you are, the screen. `pages on` puts it away again.
            guard Store.testing, let window = Links.window else { answer(["error": "front only works on a --test run"]); return }
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                answer(["key": window.isKeyWindow, "active": NSApp.isActive])
            }

        case "pages":
            // Pages that WebKit will paint, for `picture`, from a probe started
            // hidden: the app shown again without coming forward, but only
            // once its windows are all off the screen — the browser's own put
            // away, the bench's room far off every screen. Anything of the
            // app's that would show on a screen and the app is hidden again.
            guard Store.testing, let window = Links.window else { answer(["error": "pages only works on a --test run"]); return }
            func onScreen(_ w: NSWindow) -> Bool { NSScreen.screens.contains { $0.frame.intersects(w.frame) } }
            if request["on"] as? Bool == true {
                let room = Backstage.window
                window.orderOut(nil)
                for other in NSApp.windows where other !== room && onScreen(other) { other.orderOut(nil) }
                NSApp.unhideWithoutActivation()
                let showing = NSApp.windows.filter { $0.isVisible && onScreen($0) }
                if !showing.isEmpty {
                    NSApp.hide(nil)
                    answer(["error": "a window would have shown: \(showing.map { "\(type(of: $0))" })"])
                    return
                }
                answer(["pages": true])
            } else {
                NSApp.hide(nil)
                window.orderFront(nil)
                answer(["pages": false])
            }

        case "picture":
            // The whole window as a picture — the app's own drawing, with each
            // page on screen put in as WebKit pictures it — from a probe
            // started hidden, so nothing shows on anybody's screen. For the
            // images on the site.
            guard Store.testing else { answer(["error": "picture only works on a --test run"]); return }
            guard let window = Links.window, let frame = window.contentView?.superview,
                  let path = request["path"] as? String, !path.isEmpty
            else { answer(["error": "picture needs a path"]); return }
            func pages(in view: NSView) -> [WKWebView] {
                if let web = view as? WKWebView { return [web] }
                return view.subviews.flatMap(pages)
            }
            // The page, when WebKit paints (see `pages`): the tab's address
            // loaded afresh in a view of its own in the bench's room, sized
            // as the page is, and pictured there.
            if !NSApp.isHidden, request["page"] as? Bool != false, let tab = browser.active, let address = tab.address,
               let live = tab.built, live.window === window {
                let rect = live.convert(live.bounds, to: nil)
                guard let chrome = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { answer(["error": "nothing drawn"]); return }
                frame.cacheDisplay(in: frame.bounds, to: chrome)
                let stand = Backstage.window
                // The tab's own page by default — as it is, reader view or
                // things hidden included — lent to the room for the picture
                // and handed back; or, with `fresh`, the address loaded anew.
                let fresh = request["fresh"] as? Bool == true
                let home = live.superview
                let homeFrame = live.frame
                let page = fresh ? WKWebView(frame: NSRect(origin: .zero, size: rect.size), configuration: Web.configuration()) : live
                if !fresh {
                    live.removeFromSuperview()
                    live.frame = NSRect(origin: .zero, size: rect.size)
                    live.alphaValue = 1
                }
                func giveBack() {
                    guard !fresh else { page.removeFromSuperview(); return }
                    live.removeFromSuperview()
                    live.frame = homeFrame
                    home?.addSubview(live)
                }
                // A window off every screen counts as covered, and WebKit
                // paints nothing it thinks nobody sees; this one is told to
                // paint regardless.
                let occlusion = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
                if page.responds(to: occlusion) {
                    typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
                    unsafeBitCast(page.method(for: occlusion), to: Setter.self)(page, occlusion, false)
                }
                stand.contentView?.addSubview(page)
                if fresh { page.load(URLRequest(url: address)) }
                let settle = request["settle"] as? Double ?? 3
                func whenLoaded(_ tries: Int) {
                    guard page.isLoading, tries > 0 else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
                            page.takeSnapshot(with: nil) { image, _ in
                                MainActor.assumeIsolated {
                                    giveBack()
                                    let drawn = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: chrome.pixelsWide, pixelsHigh: chrome.pixelsHigh,
                                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
                                    guard let drawn else { answer(["error": "nothing drawn"]); return }
                                    drawn.size = frame.bounds.size
                                    NSGraphicsContext.saveGraphicsState()
                                    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: drawn)
                                    chrome.draw(in: frame.bounds)
                                    image?.draw(in: rect)
                                    NSGraphicsContext.restoreGraphicsState()
                                    do {
                                        try drawn.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                                        answer(["saved": path, "pixels": [drawn.pixelsWide, drawn.pixelsHigh], "page": [Int(rect.minX), Int(frame.bounds.height - rect.maxY), Int(rect.width), Int(rect.height)],
                                                "points": [Int(frame.bounds.width), Int(frame.bounds.height)], "lights": Bench.lights(of: window)])
                                    } catch { answer(["error": error.localizedDescription]) }
                                }
                            }
                        }
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { whenLoaded(tries - 1) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { whenLoaded(80) }
                return
            }
            let shown = pages(in: frame).filter { !$0.isHidden && $0.alphaValue > 0 && !$0.frame.isEmpty }
            var taken: [(WKWebView, NSImage)] = []
            var left = shown.count
            func draw() {
                // Each page's picture where the page is, the page itself put
                // aside for the one drawing.
                var covers: [NSImageView] = []
                for (web, image) in taken {
                    let cover = NSImageView(frame: web.frame)
                    cover.image = image
                    cover.imageScaling = .scaleAxesIndependently
                    cover.autoresizingMask = web.autoresizingMask
                    web.superview?.addSubview(cover, positioned: .above, relativeTo: web)
                    web.isHidden = true
                    covers.append(cover)
                }
                frame.layoutSubtreeIfNeeded()
                defer {
                    covers.forEach { $0.removeFromSuperview() }
                    taken.forEach { $0.0.isHidden = false }
                }
                guard let picture = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else {
                    answer(["error": "nothing drawn"])
                    return
                }
                frame.cacheDisplay(in: frame.bounds, to: picture)
                do {
                    try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    answer(["saved": path, "pixels": [picture.pixelsWide, picture.pixelsHigh],
                            "points": [Int(frame.bounds.width), Int(frame.bounds.height)], "lights": Bench.lights(of: window)])
                } catch { answer(["error": error.localizedDescription]) }
            }
            guard left > 0 else { draw(); return }
            for web in shown {
                web.takeSnapshot(with: nil) { image, _ in
                    MainActor.assumeIsolated {
                        if let image { taken.append((web, image)) }
                        left -= 1
                        if left == 0 { draw() }
                    }
                }
            }

        case "film":
            // The whole window, title bar and lights included, drawn every few
            // hundredths of a second while something animates — what a person
            // would see of it, from a probe started hidden that nobody sees.
            // The lights' own slide is a Core Animation one, which a drawing
            // doesn't show: where they are is reported beside each frame.
            guard Store.testing else { answer(["error": "film only works on a --test run"]); return }
            guard let window = Links.window, let frame = window.contentView?.superview,
                  let path = request["path"] as? String, !path.isEmpty
            else { answer(["error": "film needs something to do and a path"]); return }
            let count = min(60, max(1, request["frames"] as? Int ?? 14))
            let every = min(0.5, max(0.01, request["every"] as? Double ?? 0.03))
            // The column's corner — the lights, the pins, the first rows — is
            // what moves; the whole window would take longer to draw than a
            // frame lasts. Written out once the filming is over.
            let corner = NSRect(x: 0, y: frame.bounds.height - 460, width: min(380, frame.bounds.width), height: 460)
            // The pages under it take a third of a second each to draw into a
            // picture, longer than the whole animation: they sit the filming
            // out, and come back after.
            func pages(in view: NSView) -> [NSView] { view is WKWebView ? [view] : view.subviews.flatMap(pages) }
            let resting = pages(in: frame).filter { !$0.isHidden }
            resting.forEach { $0.isHidden = true }
            var shots: [[String: Any]] = []
            var pictures: [NSBitmapImageRep] = []
            let started = CACurrentMediaTime()
            func take(_ index: Int) {
                guard index < count else {
                    resting.forEach { $0.isHidden = false }
                    for (index, picture) in pictures.enumerated() {
                        let file = path + String(format: "-%02d.png", index)
                        if let data = picture.representation(using: .png, properties: [:]),
                           (try? data.write(to: URL(fileURLWithPath: file))) != nil { shots[index]["file"] = file }
                    }
                    answer(["frames": shots])
                    return
                }
                var shot: [String: Any] = ["t": Int((CACurrentMediaTime() - started) * 1000)]
                if let picture = frame.bitmapImageRepForCachingDisplay(in: corner) {
                    frame.cacheDisplay(in: corner, to: picture)
                    pictures.append(picture)
                }
                if let bar = Fold.titlebar {
                    let moved = bar.layer?.presentation()?.value(forKeyPath: "transform.translation.x") as? CGFloat ?? 0
                    let lifted = bar.layer?.presentation()?.value(forKeyPath: "transform.translation.y") as? CGFloat ?? 0
                    shot["lights"] = ["hidden": bar.isHidden, "x": Int(moved.rounded()), "y": Int(lifted.rounded()),
                                      "flipped": bar.superview?.isFlipped ?? false]
                }
                shots.append(shot)
                DispatchQueue.main.asyncAfter(deadline: .now() + every) { take(index + 1) }
            }
            take(0)
            switch request["action"] as? String {
            case "peek": browser.peek(true)
            case "unpeek": browser.peek(false)
            case "fold": browser.toggleFold()
            default: break
            }

        case "vpn":
            // The VPN: its state and what has gone through it; on and off on
            // a test run; the panel from its button drawn to a PNG.
            let vpn = Vpn.shared
            func state() -> [String: Any] {
                let phase: String
                switch vpn.phase {
                case .off: phase = "off"
                case .connecting: phase = "connecting"
                case .reconnecting: phase = "reconnecting"
                case .on: phase = "on"
                case .failed(let why): phase = "failed: " + why
                }
                return ["phase": phase, "configured": vpn.configured, "server": vpn.server.host,
                        "proxies": Vpn.proxies.count, "exit": vpn.exit?.ip ?? "", "latency": vpn.latency ?? -1,
                        "down": vpn.meter.down, "up": vpn.meter.up, "connections": vpn.meter.connections,
                        "month": vpn.meter.month, "late": vpn.late, "calls": vpn.callsRelay ?? (vpn.wanted ? "blocked" : "untouched"),
                        // Pages whose store isn't pointed where the rest are: should be none.
                        "uncovered": Web.pages.allObjects.filter { $0.configuration.websiteDataStore.proxyConfigurations.count != Vpn.proxies.count }.count,
                        "pages": Web.pages.allObjects.count,
                        "sites": vpn.meter.sites.map { ["site": $0.site, "bytes": $0.bytes] }]
            }
            switch request["what"] as? String ?? "state" {
            case "on", "off":
                guard Store.testing else { answer(["error": "vpn on|off only works on a --test run"]); return }
                request["what"] as? String == "on" ? vpn.turnOn() : vpn.turnOff()
                answer(state())
            case "forget", "import":
                // What Forget this server, and Import client.yaml… then Save, do.
                guard Store.testing else { answer(["error": "vpn forget|import only works on a --test run"]); return }
                if request["what"] as? String == "forget" {
                    vpn.use(VpnServer())
                } else {
                    guard let path = request["path"] as? String, let text = try? String(contentsOfFile: path, encoding: .utf8)
                    else { answer(["error": "vpn import needs a readable client.yaml"]); return }
                    vpn.use(VpnServer.reading(yaml: text))
                }
                answer(state())
            case "measure":
                Task { @MainActor in await vpn.measure(); answer(state()) }
            case "panel":
                guard let path = request["path"] as? String else { answer(["error": "vpn panel needs a path"]); return }
                let host = NSHostingView(rootView: VpnPanel(vpn: vpn, meter: vpn.meter).fixedSize())
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = NSApp.effectiveAppearance
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    host.frame = NSRect(origin: .zero, size: host.fittingSize)
                    guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { answer(["error": "nothing drawn"]); return }
                    host.cacheDisplay(in: host.bounds, to: picture)
                    do {
                        try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                        answer(["saved": path])
                    } catch { answer(["error": error.localizedDescription]) }
                    window.contentView = nil
                }
            default:
                answer(state())
            }

        case "strip":
            // The row of tabs across the top, drawn off screen at a width,
            // with what the browser has now — for what the row looks like
            // without a window on anybody's screen.
            guard let path = request["path"] as? String else { answer(["error": "strip needs a path"]); return }
            let width = request["width"] as? Double ?? 1100
            let host = NSHostingView(rootView: TabBar(browser: browser).frame(width: width, height: Metrics.strip).background(Palette.ground))
            host.frame = NSRect(x: 0, y: 0, width: width, height: Double(Metrics.strip))
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSApp.effectiveAppearance
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { answer(["error": "nothing drawn"]); return }
                host.cacheDisplay(in: host.bounds, to: picture)
                do {
                    try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    answer(["saved": path])
                } catch { answer(["error": error.localizedDescription]) }
                window.contentView = nil
            }

        case "print":
            // What printing is doing: whether a sheet is up and the last
            // print, from a frame or the page. `to PATH` writes the next print
            // to a PDF there, without the sheet, so what went on the paper can
            // be read; `cancel` puts the sheet away, as its Cancel button does;
            // `pdf` chooses Save as PDF.
            // Only on a SEARCH_PROBE run.
            guard Store.testing else { answer(["error": "print only works on a --test run"]); return }
            let window = Links.window
            switch request["action"] as? String ?? "" {
            case "to": Printing.toFile = (request["path"] as? String).map { URL(fileURLWithPath: $0) }
            case "cancel": if let window, let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            case "pdf":
                // The PDF menu's Save as PDF, as if chosen: the save panel
                // comes down over the print sheet.
                func combo(_ v: NSView) -> NSComboButton? { (v as? NSComboButton) ?? v.subviews.lazy.compactMap(combo).first }
                guard let sheet = window?.attachedSheet, let root = sheet.contentView, let menu = combo(root)?.menu,
                      let item = menu.items.first(where: { $0.title.contains("PDF") && $0.isEnabled }) else { answer(["error": "no Save as PDF"]); return }
                menu.performActionForItem(at: menu.index(of: item))
            default: break
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                answer([
                    "busy": Printing.busy,
                    "sheet": window?.attachedSheet.map { "\(type(of: $0))" } ?? "",
                    // Each sheet's size, the print sheet's first and one over
                    // it after, so their room can be read (see Printing.Room).
                    "sizes": sequence(first: window?.attachedSheet) { $0?.attachedSheet }.prefix { $0 != nil }.compactMap { $0 }
                        .map { [Int($0.frame.width), Int($0.frame.height)] },
                    "window": window.map { [Int($0.frame.width), Int($0.frame.height)] } ?? [],
                    "to": Printing.toFile?.path ?? "",
                    "last": Printing.last,
                ])
            }

        case "consent":
            // The mark the Settings switch leaves (see Consent), in this test
            // world's own account: given, then granted or revoked if asked.
            // `level` grants at that level; `set` changes Claude's access as
            // the switch would, mark and all.
            guard Store.testing else { answer(["error": "consent only works on a --test run"]); return }
            let before = Consent.level("access") ?? 0
            switch request["action"] as? String {
            case "grant": Consent.grant("access", level: request["level"] as? Int ?? ClaudeAccess.yours.rawValue)
            case "revoke": Consent.revoke("access")
            default: break
            }
            if let level = (request["set"] as? Int).flatMap(ClaudeAccess.init(rawValue:)) { browser.prefs.claude = level }
            answer(["before": before, "after": Consent.level("access") ?? 0, "level": browser.prefs.claude.rawValue,
                    "withheld": browser.prefs.claudeWithheld?.rawValue ?? 0, "asking": browser.claudeAsking?.rawValue ?? 0])

        case "pointer":
            // The pointer a folded column or strip follows (see Fold.swift),
            // put at a point of the window by hand — points from its top
            // left, negative above it or to its left — over the window, one
            // of the app's panels, or something else, as said; the real one
            // is not looked at meanwhile, and `release` gives it back. Then,
            // WAIT seconds on, whether the column or the strip is out.
            guard Store.testing else { answer(["error": "pointer only works on a --test run"]); return }
            guard let window = Links.window else { answer(["error": "no window"]); return }
            if request["release"] as? Bool == true {
                Fold.virtual = nil
                answer(["released": true, "peeking": browser.peeking])
                return
            }
            guard let x = request["x"] as? Double, let y = request["y"] as? Double else { answer(["error": "pointer needs an x and a y"]); return }
            let under: Fold.Under = switch request["under"] as? String {
            case "panel": .panel
            case "other": .other
            default: .window
            }
            Fold.virtual = (NSPoint(x: window.frame.minX + x, y: window.frame.maxY - y), under)
            NotificationCenter.default.post(name: Fold.steered, object: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + (request["wait"] as? Double ?? 0.1)) {
                answer(["peeking": browser.peeking, "folded": browser.folded, "watched": Fold.watching])
            }

        case "fold":
            // The strip or the column as it comes out over the page once
            // folded (see Fold.swift), drawn off screen over red: whatever of
            // the page would show through it shows red. `picture` can't say —
            // it lays the page's own picture over everything drawn above it.
            guard Store.testing else { answer(["error": "fold only works on a --test run"]); return }
            guard let path = request["path"] as? String else { answer(["error": "fold needs a path"]); return }
            guard browser.folded, browser.peeking else { answer(["error": "fold and peek first: ui folded on, ui peek on"]); return }
            let width = request["width"] as? Double ?? 1100
            let size = NSSize(width: width, height: browser.prefs.sidebar ? 500 : 120)
            let host = NSHostingView(rootView: ZStack(alignment: .topLeading) {
                Color.red
                Fold(browser: browser, prefs: browser.prefs)
            }.frame(width: size.width, height: size.height))
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSApp.effectiveAppearance
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { answer(["error": "nothing drawn"]); return }
                host.cacheDisplay(in: host.bounds, to: picture)
                do {
                    try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    answer(["saved": path])
                } catch { answer(["error": error.localizedDescription]) }
                window.contentView = nil
            }

        case "little":
            // A small window for a link, made without being shown (see
            // Little.swift); then kept into the row, or closed.
            switch request["what"] as? String ?? "" {
            case "keep": LittleWindow.all.last?.keep()
            case "close": LittleWindow.all.last?.close()
            default:
                guard let text = request["what"] as? String, let url = URL(string: text) else { answer(["error": "little needs a url, keep or close"]); return }
                LittleWindow.show(url, for: browser, front: false)
            }
            answer([
                "littles": LittleWindow.all.map { $0.tab.address?.absoluteString ?? "" },
                "tabs": browser.tabs.map { ($0.pin != nil ? "PIN " : "") + ($0.address?.host() ?? "blank") },
                "active": browser.active?.address?.host() ?? "",
            ])

        case "site":
            // The site card for the tab on screen, or one step in on its
            // connection, drawn off screen (see SiteCard.swift).
            guard let path = request["path"] as? String else { answer(["error": "site needs a path"]); return }
            guard let tab = browser.active, !tab.isBlank else { answer(["error": "no page on screen"]); return }
            let deeper = request["security"] as? Bool == true
            let allowing = request["permissions"] as? Bool == true
            let translating = request["translation"] as? Bool == true
            // On the ground: off screen there is no glass to stand on.
            let host = NSHostingView(rootView: AnyView(SiteCard(browser: browser, tab: tab, deeper: deeper, allowing: allowing,
                                                                translating: translating) {}.fixedSize().background(Palette.ground)))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSApp.effectiveAppearance
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { answer(["error": "nothing drawn"]); return }
                host.cacheDisplay(in: host.bounds, to: picture)
                do {
                    try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    answer(["saved": path])
                } catch { answer(["error": error.localizedDescription]) }
                window.contentView = nil
            }

        case "ghosts":
            // The recently closed list from the door beside reload, as a picture.
            guard let path = request["path"] as? String, let data = ghostListPicture(browser)?.representation(using: .png, properties: [:]) else {
                answer(["error": "ghosts needs a path"])
                return
            }
            do { try data.write(to: URL(fileURLWithPath: path)); answer(["saved": path]) }
            catch { answer(["error": error.localizedDescription]) }
        case "column":
            // The column of tabs, drawn off screen at its width, with what the
            // browser has now — the rows, the card for a new space, the dots.
            guard let path = request["path"] as? String else { answer(["error": "column needs a path"]); return }
            let height = request["height"] as? Double ?? 600
            let width = Double(browser.prefs.sideWidth)
            let host = NSHostingView(rootView: SideBar(browser: browser, prefs: browser.prefs).frame(width: width, height: height))
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSApp.effectiveAppearance
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { answer(["error": "nothing drawn"]); return }
                host.cacheDisplay(in: host.bounds, to: picture)
                do {
                    try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    answer(["saved": path])
                } catch { answer(["error": error.localizedDescription]) }
                window.contentView = nil
            }

        case "space":
            // The spaces, and switching between them, for a test of what a
            // space keeps apart. Test runs only: it moves your tabs about.
            guard Store.testing else { answer(["error": "space only works on a --test run"]); return }
            switch request["action"] as? String ?? "" {
            case "new": browser.addSpace(named: request["name"] as? String ?? "Test", sharesSignIns: request["fresh"] as? Bool != true)
            case "go": browser.switchSpace(index: (request["index"] as? Int ?? 1) - 1)
            case "delete": browser.deleteSpace(browser.spaceID)
            case "swipe":
                // Two fingers sideways over the column, as the swipe reads
                // them — the trackpad's own events can't reach a probe in the back.
                let dx = request["dx"] as? Double ?? -120
                SpaceSwipe.shared.start(for: browser)
                SpaceSwipe.shared.began()
                for _ in 0..<12 { SpaceSwipe.shared.moved(along: dx / 12) }
                SpaceSwipe.shared.ended()
            case "hold":
                // The fingers down and DX along, not yet let go — for a look
                // at the column mid-swipe.
                let dx = request["dx"] as? Double ?? -120
                SpaceSwipe.shared.start(for: browser)
                SpaceSwipe.shared.began()
                for _ in 0..<12 { SpaceSwipe.shared.moved(along: dx / 12) }
            case "release":
                SpaceSwipe.shared.ended()
            case "move":
                if let index = request["index"] as? Int { browser.moveSpace(browser.spaceID, to: index - 1) }
            default: break
            }
            let out: [String: Any] = [
                "on": browser.prefs.usesSpaces,
                "current": browser.space.name,
                "spaces": browser.spaces.map { ["name": $0.name, "id": $0.id.uuidString, "downloads": $0.downloads ?? "", "shared": $0.sharesSignIns == true] },
                "parked": browser.parked.map { [$0.key.uuidString: $0.value.tabs.count] },
                "tabs": browser.tabs.count,
                "making": browser.makingSpace,
                "swipe": Double(browser.spaceSwipe),
                "pages": Web.pages.allObjects.map { $0.configuration.websiteDataStore.identifier?.uuidString ?? "default" },
            ]
            // And the stores WebKit keeps by identifier, a moment later —
            // what a deleted space should have taken with it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                WKWebsiteDataStore.fetchAllDataStoreIdentifiers { ids in
                    MainActor.assumeIsolated {
                        // What is still in the stores of deleted spaces — none, if deleting emptied them.
                        let erasing = (Store.settings.stringArray(forKey: "spaces.erasing") ?? []).compactMap(UUID.init)
                        guard request["records"] as? Bool == true, !erasing.isEmpty else {
                            answer(out.merging(["stores": ids.map(\.uuidString)]) { a, _ in a })
                            return
                        }
                        Task { @MainActor in
                            var left: [String: [String]] = [:]
                            for id in erasing where ids.contains(id) {
                                let records = await WKWebsiteDataStore(forIdentifier: id)
                                    .dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
                                left[id.uuidString] = records.map { "\($0.displayName): \($0.dataTypes.sorted().joined(separator: ","))" }
                            }
                            answer(out.merging(["stores": ids.map(\.uuidString), "erasingRecords": left]) { a, _ in a })
                        }
                    }
                }
            }

        case "ui":
            // Open or close the app's own panels, to reproduce what a person
            // did without a person.
            if let on = request["settings"] as? Bool { browser.tuning = on }
            if let on = request["passwords"] as? Bool { browser.managing = on }
            if let on = request["welcome"] as? Bool { browser.welcoming = on }
            if let on = request["history"] as? Bool { browser.recalling = on }
            if let on = request["downloads"] as? Bool { browser.hoarding = on }
            if let on = request["bookmarks"] as? Bool { browser.bookmarking = on }
            if let on = request["hidden"] as? Bool { browser.reviewing = on }
            if let look = (request["look"] as? String).flatMap(Look.init) { browser.prefs.look = look }
            if let on = request["pages120"] as? Bool { browser.prefs.fastPages = on }
            if let on = request["sidebar"] as? Bool { browser.prefs.sidebar = on }
            if let on = request["spaces"] as? Bool { browser.prefs.usesSpaces = on }
            if let on = request["hides"] as? Bool { browser.prefs.sideHides = on }
            if let on = request["folded"] as? Bool { browser.folded = on }
            if let on = request["pinnedfolded"] as? Bool { browser.prefs.pinnedFolded = on }
            if let on = request["peek"] as? Bool { browser.peeking = on }
            // The glance over the page kept as a tab, or put away.
            switch request["glance"] as? String {
            case "keep": browser.expandGlance()
            case "off": browser.closeGlance()
            default: break
            }
            // A peek at a link (Peek.swift): its two buttons.
            if let what = request["peeklink"] as? String {
                if what == "keep" { browser.keepPeek() } else { browser.closePeek() }
            }
            // The address of the tab on screen being edited in the tab, with
            // this typed, and that edit let go of by a click elsewhere.
            if let text = request["edittab"] as? String, let tab = browser.active {
                browser.beginTabEdit(tab)
                browser.tabDraft = text
            }
            if request["finishedit"] as? Bool == true { browser.finishTabEdit() }
            if #available(macOS 15.4, *), let on = request["extensions"] as? Bool { Extensions.shared.menuOpen = on }
            answer(["ok": true])

        case "extensions", "ext-add", "ext-folder", "ext-press", "ext-remove", "ext-reload", "ext-page", "ext-popup", "ext-menu", "ext-pin", "ext-shot", "ext-answer", "ext-enable":
            guard #available(macOS 15.4, *) else {
                answer(["error": "extensions need macOS 15.4"])
                return
            }
            extensionCommand(verb, request, browser: browser, answer)

        case "sync":
            // Settings through iCloud Drive (see Sync.swift): what it has, and
            // on a test run its buttons — use theirs (opens again), keep mine.
            switch request["action"] as? String ?? "" {
            case "use" where Store.testing: SettingsSync.useTheirs()
            case "keep" where Store.testing: SettingsSync.keepMine { browser.announce($0) }
            case "add" where Store.testing:
                if #available(macOS 15.4, *) { SettingsSync.addOffered(Extensions.shared) }
            case "", "state": break
            default: answer(["error": "sync use|keep only on a --test run"]); return
            }
            answer(["on": SettingsSync.on, "waiting": SettingsSync.waiting, "offered": SettingsSync.offered,
                    "another": SettingsSync.another()?.from ?? "", "who": Store.settings.string(forKey: "sync.who") ?? "",
                    "differences": SettingsSync.differences()])

        case "claude-setup":
            // Settings' Connect Claude Code, from the shell (see ClaudeLink):
            // each step as it stands after looking again, adding Search to
            // Claude Code, or checking the connection. Only on a test run,
            // whose Claude Code settings are its own.
            guard Store.testing else { answer(["error": "claude-setup only works on a --test run"]); return }
            let link = ClaudeLink.shared
            switch request["action"] as? String ?? "" {
            case "add": link.add { _ in }
            case "check": link.check()
            default: link.refresh()
            }
            func said(_ step: ClaudeLink.Step) -> [String: Any] {
                let state: String = switch step {
                case .unknown: "unknown"
                case .checking: "checking"
                case .done: "done"
                case .missing: "missing"
                case .warning: "warning"
                }
                return ["state": state, "said": step.said]
            }
            // Once nothing is being looked at or done.
            func report() {
                guard !link.busy, !link.looking else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { report() }
                    return
                }
                answer(["claude": said(link.claude), "python": said(link.python), "added": said(link.added),
                        "connection": said(link.connection), "command": link.command, "name": ClaudeLink.name,
                        "script": ClaudeLink.script?.path ?? "", "heard": heardFromClaude.map { $0.timeIntervalSince1970 } ?? 0])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { report() }

        case _ where verb.hasPrefix("a."):
            agent(verb, request, browser: browser, ticket: ticket, answer)

        default:
            answer(["error": "unknown command “\(verb)”", "commands": [
                "tabs", "open", "go", "close", "wait", "sleep", "select", "print", "text", "eval", "click", "type", "submit", "shot", "probe", "key", "resize", "hit", "film", "window", "pages", "picture", "place", "pin", "field", "bookmark", "menu", "keyeq", "pull", "space", "strip", "column", "ghosts", "fold", "pointer", "consent", "site", "little", "ui",
            ]])
        }
    }

    /// Extensions, from the shell. Installing asks as it always does, except
    /// in a test run given `yes` — a real browser can't be made to skip it.
    @available(macOS 15.4, *)
    private func extensionCommand(_ verb: String, _ request: [String: Any], browser: Browser, _ answer: @escaping ([String: Any]) -> Void) {
        let extensions = Extensions.shared
        let skip = Store.testing && (request["yes"] as? Bool ?? false)
        switch verb {
        case "extensions":
            answer(["busy": extensions.busy ?? "", "blockedSeen": extensions.blockedSeen, "extensions": extensions.installed.map { item -> [String: Any] in
                let context = extensions.contexts[item.id]
                let action = context?.action(for: extensions.activeAdapter)
                return [
                    "id": item.id, "name": item.name, "version": item.version, "enabled": item.enabled,
                    "loaded": context != nil,
                    "base": context?.baseURL.absoluteString ?? "",
                    "errors": (context.map(Extensions.errors(of:)) ?? []).map { e in
                        let under = Extensions.errors(in: [e.userInfo[NSUnderlyingErrorKey]].compactMap { $0 } as NSArray).first.map { " ← \($0.text) \($0.userInfo)" } ?? ""
                        return e.text + under + (e.userInfo.isEmpty ? "" : " \(e.userInfo.filter { $0.key != NSLocalizedDescriptionKey && $0.key != NSUnderlyingErrorKey })")
                    },
                    "reported": extensions.errors[item.id] ?? [],
                    "action": action?.label ?? "", "badge": action?.badgeText ?? "",
                    "popup": action?.presentsPopup ?? false,
                    "pinned": item.pinned ?? false, "source": item.source ?? "",
                    "blockedSeen": extensions.blockedSeen[item.id] ?? 0,
                ]
            }])
        case "ext-add":
            guard let text = request["id"] as? String else { answer(["error": "ext-add needs an id or link"]); return }
            extensions.install(from: text, confirm: !skip)
            answer(["started": true])
        case "ext-folder":
            guard let path = request["path"] as? String else { answer(["error": "ext-folder needs a path"]); return }
            extensions.installFolder(at: URL(fileURLWithPath: path), confirm: !skip)
            answer(["started": true])
        case "ext-press":
            guard let id = request["id"] as? String else { answer(["error": "ext-press needs an id"]); return }
            extensions.press(id)
            answer(["pressed": true])
        case "ext-enable":
            guard let id = request["id"] as? String else { answer(["error": "ext-enable needs an id"]); return }
            extensions.setEnabled(id, request["on"] as? Bool ?? true)
            answer(["enabled": request["on"] as? Bool ?? true])
        case "ext-answer":
            // In a test run: answer every extension's question yes or no
            // without asking, or go back to asking.
            guard Store.testing else { answer(["error": "only in a test run"]); return }
            switch request["answer"] as? String {
            case "yes": extensions.answerForTests = true
            case "no": extensions.answerForTests = false
            default: extensions.answerForTests = nil
            }
            answer(["answer": request["answer"] as? String ?? "ask", "asked": extensions.asked])
        case "ext-shot":
            // A picture of the extension's popup, while it is open.
            guard let id = request["id"] as? String, ExtensionPopup.shared.extensionID == id,
                  let web = ExtensionPopup.shared.view, let path = request["path"] as? String
            else { answer(["error": "no popup open for that extension"]); return }
            shoot(web, to: URL(fileURLWithPath: path), width: nil, answer)
        case "ext-menu":
            // The list behind the puzzle button, as a picture.
            guard let path = request["path"] as? String, let data = extensionMenuPicture()?.representation(using: .png, properties: [:]) else {
                answer(["error": "ext-menu needs a path"])
                return
            }
            do { try data.write(to: URL(fileURLWithPath: path)); answer(["saved": path]) }
            catch { answer(["error": error.localizedDescription]) }
        case "ext-pin":
            guard let id = request["id"] as? String else { answer(["error": "ext-pin needs an id"]); return }
            extensions.setPinned(id, request["on"] as? Bool ?? true)
            answer(["pinned": request["on"] as? Bool ?? true])
        case "ext-reload":
            guard let id = request["id"] as? String else { answer(["error": "ext-reload needs an id"]); return }
            extensions.reload(id)
            answer(["reloading": true])
        case "ext-remove":
            guard let id = request["id"] as? String else { answer(["error": "ext-remove needs an id"]); return }
            extensions.remove(id)
            answer(["removed": true])
        case "ext-popup":
            // JavaScript in the extension's popup, while it is open.
            guard let id = request["id"] as? String, ExtensionPopup.shared.extensionID == id,
                  let web = ExtensionPopup.shared.view
            else { answer(["error": "no popup open for that extension"]); return }
            web.evaluateJavaScript(request["js"] as? String ?? "document.title") { value, error in
                MainActor.assumeIsolated {
                    if let error { answer(["error": error.localizedDescription]); return }
                    answer(["value": Bench.plain(value)])
                }
            }
        case "ext-page":
            // One of the extension's own pages in a bench tab, where `eval`
            // runs with the extension's APIs.
            guard let id = request["id"] as? String, let context = extensions.contexts[id] else {
                answer(["error": "no such extension loaded"])
                return
            }
            let path = (request["path"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let tab = browser.benchOpen(context.baseURL.appendingPathComponent(path))
            house(tab)
            answer(describe(tab))
        default:
            answer(["error": "unknown"])
        }
    }

    /// What the last `permit ask` or `permit pop` was answered, once it was.
    static var permitAnswer: Bool?

    /// The tab a request names, among the ones the bench opened itself. The
    /// bench is how this browser is driven while somebody is using it, and
    /// reading, clicking or sleeping in one of their tabs is not part of
    /// that: a script here is meant for tabs marked with the flask. A
    /// SEARCH_PROBE run has nobody's tabs in it, so there any tab answers
    /// (unless started with SEARCH_CONSENT=real, see Store.strict),
    /// as for `tap` and `select`: a popup a bench page opened with
    /// `window.open` carries no flask and would be out of reach otherwise.
    private func find(_ request: [String: Any], in browser: Browser) -> Tab? {
        guard let ref = (request["id"] as? String)?.lowercased(), !ref.isEmpty else { return nil }
        return browser.tabs.first { (!Store.strict || $0.bench) && $0.id.uuidString.lowercased().hasPrefix(ref) }
    }

    func missing(_ request: [String: Any]) -> [String: Any] {
        ["error": "no tab “\(request["id"] as? String ?? "")” — see tabs"]
    }

    func describe(_ tab: Tab) -> [String: Any] {
        [
            "id": Bench.short(tab),
            "url": tab.address?.absoluteString ?? "",
            "title": tab.title,
            "name": tab.name ?? "",
            "loading": tab.loading,
            "hollow": tab.hollow,
            "view": tab.built?.url?.absoluteString ?? "",
            "bench": tab.bench,
            "active": tab.id == browser?.activeID,
            "asleep": tab.asleep,
            "pin": tab.pin ?? "",
            "kept": tab.kept,
            "group": tab.group.flatMap { id in browser?.groups.first { $0.id == id }?.name } ?? "",
            "shy": tab.shy,
            "noisy": tab.noisy,
            "muted": tab.muted,
            // What its page costs the Mac, as the heavy-tab sleep reads it (see Sleep.swift).
            "footprintMB": browser.flatMap { $0.footprint(of: tab) }.map { Int($0 / 1_048_576) } ?? 0,
            "extensions": { if #available(macOS 15.4, *) { return tab.carriesExtensions } else { return false } }(),
        ]
    }

    static func short(_ tab: Tab) -> String {
        String(tab.id.uuidString.prefix(8)).lowercased()
    }

    /// The address field, wherever it is in the window.
    static func addressField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.delegate is AddressField.Coordinator { return field }
        for sub in view.subviews { if let found = addressField(in: sub) { return found } }
        return nil
    }

    /// Milliseconds from `start` to the run loop's next rest — after every
    /// observer that runs before it sleeps, Core Animation's commit included.
    static func whenResting(since start: CFTimeInterval, _ then: @escaping @MainActor (Double) -> Void) {
        var observer: CFRunLoopObserver?
        observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { _, _ in
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            let rested = (CACurrentMediaTime() - start) * 1000
            MainActor.assumeIsolated { then(rested) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    /// Tracks one pending Combine-driven `wait(for:until:)` observation so its
    /// subscription and deadline timer are always torn down together, once.
    @MainActor
    private final class LoadWaiter {
        var watch: AnyCancellable?
        var timer: DispatchWorkItem?
        private(set) var finished = false

        func finish() -> Bool {
            guard !finished else { return false }
            finished = true
            watch?.cancel()
            watch = nil
            timer?.cancel()
            timer = nil
            return true
        }
    }

    /// Once the page has stopped loading, or the time is up.
    /// Observes `tab.$loading` and `tab.$address` via Combine instead of
    /// polling every 25 ms, waking immediately when WebKit finishes navigation.
    func wait(for tab: Tab, until limit: Date, ticket: Ticket? = nil, _ answer: @escaping ([String: Any]) -> Void) {
        guard ticket?.cancelled != true else { return }

        let finishLoaded: (Tab) -> Void = { [weak self] tab in
            guard let self, ticket?.cancelled != true else { return }
            let scheme = tab.address?.scheme?.lowercased() ?? ""
            if tab.failure != nil || scheme == "data" || scheme == "about" {
                var out = self.describe(tab)
                if let failure = tab.failure { out["failure"] = failure }
                answer(out)
                return
            }
            // A brief beat for SPA hydration / initial XHRs (see `settle`).
            self.settle(tab, until: Date().addingTimeInterval(0.20), ticket: ticket) { [weak self, weak tab] in
                guard let self, let tab, ticket?.cancelled != true else { return }
                var out = self.describe(tab)
                if let failure = tab.failure { out["failure"] = failure }
                answer(out)
            }
        }

        let isReady: (Tab, Bool, URL?, String?) -> Bool = { tab, isLoading, address, failure in
            guard !isLoading, !(tab.built?.isLoading ?? false), let address else { return false }
            if failure != nil || address.absoluteString == "about:blank" { return true }
            return !tab.hollow
        }

        if isReady(tab, tab.loading, tab.address, tab.failure) {
            finishLoaded(tab)
            return
        }
        let remaining = limit.timeIntervalSinceNow
        guard remaining > 0 else {
            var out = describe(tab)
            out["timeout"] = true
            answer(out)
            return
        }

        let waiter = LoadWaiter()
        ticket?.onCancel { [weak waiter] in
            _ = waiter?.finish()
        }

        let timeout = DispatchWorkItem { [weak self, weak tab] in
            guard waiter.finish(), ticket?.cancelled != true else { return }
            guard let self, let tab else { return }
            var out = self.describe(tab)
            out["timeout"] = true
            answer(out)
        }
        waiter.timer = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: timeout)

        waiter.watch = tab.$loading.combineLatest(tab.$address, tab.$failure)
            .sink(
                receiveCompletion: { _ in
                    guard waiter.finish(), ticket?.cancelled != true else { return }
                    answer(["error": "tab closed"])
                },
                receiveValue: { [weak self, weak tab] isLoading, address, failure in
                    if ticket?.cancelled == true {
                        _ = waiter.finish()
                        return
                    }
                    guard let tab, isReady(tab, isLoading, address, failure) else { return }
                    guard waiter.finish() else { return }
                    // `@Published` emits in `willSet`, before `tab.loading` and
                    // `tab.failure` have been updated. Yield one main-queue turn
                    // so `describe(tab)` sees the settled post-load state.
                    DispatchQueue.main.async { [weak self, weak tab] in
                        guard let self, let tab, ticket?.cancelled != true else { return }
                        if !isReady(tab, tab.loading, tab.address, tab.failure), limit.timeIntervalSinceNow > 0 {
                            self.wait(for: tab, until: limit, ticket: ticket, answer)
                            return
                        }
                        finishLoaded(tab)
                    }
                }
            )
    }

    /// A loaded page, left to its scripts until none of the requests they
    /// started is still open — seen twice, 15 ms apart — or the deadline.
    /// Without the listener that counts requests (see Agent.hook), a loaded
    /// page counts as quiet.
    private func settle(
        _ tab: Tab,
        until deadline: Date,
        quiet: Bool = false,
        immediate: Bool = true,
        ticket: Ticket? = nil,
        _ then: @escaping () -> Void
    ) {
        guard ticket?.cancelled != true else { return }
        guard Date() < deadline, tab.built != nil else { then(); return }
        let probe: () -> Void = { [weak self, weak tab] in
            guard ticket?.cancelled != true else { return }
            guard let tab, let web = tab.built else { then(); return }
            web.callAsyncJavaScript(Agent.idle, arguments: [:], in: nil, in: .page) { result in
                MainActor.assumeIsolated {
                    guard ticket?.cancelled != true else { return }
                    let value = try? result.get()
                    // Agent.idle returns `{ idle: Bool, long?: Int }` (legacy callers returned Bool).
                    let idle = (value as? Bool == true) || ((value as? [String: Any])?["idle"] as? Bool == true)
                    if idle, quiet { then(); return }
                    guard let self, Date() < deadline else { then(); return }
                    self.settle(tab, until: deadline, quiet: idle, immediate: false, ticket: ticket, then)
                }
            }
        }
        if immediate {
            probe()
        } else {
            let work = DispatchWorkItem { probe() }
            ticket?.onCancel { work.cancel() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.015, execute: work)
        }
    }

    // MARK: - the room off screen

    /// A room of its own for each tab Claude gave a size of its own (see
    /// Agent.swift), so that the others keep theirs.
    var rooms: [Tab.ID: Room] = [:]

    /// A page nobody is looking at has to be somewhere to be laid out at all
    /// (see Backstage). The stage takes it back the moment you pick its tab.
    /// `any`: one of yours too, while Claude uses it.
    func house(_ tab: Tab, any: Bool = false) {
        guard tab.bench || any else { return }
        // A tab Claude works in waits in a room of its own, at the size Claude
        // gave it or the stage's: its room says it is key while Claude works
        // (see Agent.engage), which the room every background tab shares
        // mustn't — each of those pages would take itself for the one in
        // front. Also when the stage let go of it backstage.
        guard tab.web.window == nil || Backstage.holds(tab.web) else { return }
        // Rooms of tabs that are gone go with them.
        let open = Set(browser?.tabs.map(\.id) ?? [])
        for (id, room) in rooms where !open.contains(id) { rooms[id] = nil; room.close() }
        let size = Agent.sizes[tab.id] ?? Backstage.stageSize
        let window = rooms[tab.id] ?? Backstage.makeRoom(size: size)
        rooms[tab.id] = window
        window.setContentSize(size)
        tab.web.frame = NSRect(origin: .zero, size: size)
        tab.web.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(tab.web)
    }

    private func shoot(_ tab: Tab, to file: URL, width: Double?, _ answer: @escaping ([String: Any]) -> Void) {
        shoot(tab.web, to: file, width: width, answer)
    }

    private func shoot(_ web: WKWebView, to file: URL, width: Double?, _ answer: @escaping ([String: Any]) -> Void) {
        let shot = WKSnapshotConfiguration()
        shot.afterScreenUpdates = true
        if let width { shot.snapshotWidth = NSNumber(value: width) }
        web.takeSnapshot(with: shot) { image, error in
            MainActor.assumeIsolated {
                guard let image, let tiff = image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:])
                else {
                    answer(["error": error?.localizedDescription ?? "no picture"])
                    return
                }
                do {
                    try png.write(to: file)
                    answer(["path": file.path, "width": rep.pixelsWide, "height": rep.pixelsHigh])
                } catch {
                    answer(["error": error.localizedDescription])
                }
            }
        }
    }

    // MARK: - page-side helpers

    /// A JavaScript value the way JSON can carry it.
    static func plain(_ value: Any?) -> Any {
        guard let value else { return NSNull() }
        if JSONSerialization.isValidJSONObject(["v": value]) { return value }
        return String(describing: value)
    }

    /// Where an element's middle is, in the page's own points, scrolled
    /// into view first. A selector, or `text=…` for a button or link by its
    /// words.
    private static func locate(_ selector: String) -> String {
        let sel = (try? JSONSerialization.data(withJSONObject: [selector])).flatMap { String(data: $0, encoding: .utf8) }.map { String($0.dropFirst().dropLast()) } ?? "\"\""
        return """
        (function () {
          var s = \(sel), el = null;
          if (s.indexOf('text=') === 0) {
            var want = s.slice(5).trim().toLowerCase();
            el = Array.prototype.find.call(document.querySelectorAll('button, a, [role=button], input[type=submit]'), function (e) {
              return ((e.innerText || e.value || '').trim().toLowerCase()) === want;
            }) || null;
          } else {
            el = document.querySelector(s);
          }
          if (!el) return null;
          el.scrollIntoView({ block: 'center', inline: 'nearest' });
          var r = el.getBoundingClientRect();
          return [r.left + r.width / 2, r.top + r.height / 2];
        })()
        """
    }

    /// Click, type into, or submit the element a selector names. Typing goes
    /// through the field's own setter and fires the events a keystroke
    /// would, the same as the password filler, so frameworks notice.
    private static func act(_ verb: String, selector: String, text: String) -> String {
        let sel = (try? JSONSerialization.data(withJSONObject: [selector])).flatMap { String(data: $0, encoding: .utf8) }.map { String($0.dropFirst().dropLast()) } ?? "\"\""
        let txt = (try? JSONSerialization.data(withJSONObject: [text])).flatMap { String(data: $0, encoding: .utf8) }.map { String($0.dropFirst().dropLast()) } ?? "\"\""
        return """
        (function () {
          var el = document.querySelector(\(sel));
          if (!el) return 'nothing matches ' + \(sel);
          if (el.scrollIntoView) el.scrollIntoView({ block: 'center', inline: 'nearest' });
          var verb = '\(verb)';
          if (verb === 'click') { el.focus && el.focus(); el.click(); return 'ok'; }
          if (verb === 'submit') {
            var form = el.tagName === 'FORM' ? el : el.form || el.closest('form');
            if (!form) return 'no form around ' + \(sel);
            if (form.requestSubmit) form.requestSubmit(); else form.submit();
            return 'ok';
          }
          el.focus && el.focus();
          var value = \(txt);
          if (el.isContentEditable) {
            el.textContent = value;
            el.dispatchEvent(new InputEvent('input', { bubbles: true, data: value, inputType: 'insertText' }));
            return 'ok';
          }
          var proto = el.tagName === 'TEXTAREA' ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
          var setter = Object.getOwnPropertyDescriptor(proto, 'value');
          if (setter && setter.set) setter.set.call(el, value); else el.value = value;
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
          return 'ok';
        })();
        """
    }
}

/// How far the launch had got at each point, in ms from the process's own
/// start, for `./bench probe`. Each point is written once.
@MainActor
enum Launch {
    static private(set) var marks: [String: Int] = [:]

    static func mark(_ point: String) {
        guard marks[point] == nil else { return }
        marks[point] = Int((Date().timeIntervalSince1970 - started) * 1000)
    }

    /// When the kernel says the process began: before any of the app's code.
    private static let started: TimeInterval = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 }
        let start = info.kp_proc.p_starttime
        return TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000
    }()
}
