import Foundation
import WebKit

// Chrome's native messaging, for the extensions that talk to an app on this
// Mac — a password manager unlocking with its desktop app, a clipper handing
// a page to a notes app.
//
// Those apps register with Chrome by leaving a small JSON file in Chrome's
// NativeMessagingHosts folder: a name, the program to run, and which
// extensions may run it. Search reads the same files, runs the same program
// with the same argument, and speaks the same protocol — each message a
// four-byte length and a line of JSON, over the program's stdin and stdout.
// A host that lists the extension's id among its allowed origins is run;
// any other is not. Some hosts also check which browser is calling and may
// refuse one they don't know; that is theirs to decide.

@available(macOS 15.4, *)
enum ExtensionNative {
    struct Refused: LocalizedError {
        let why: String
        var errorDescription: String? { why }
    }

    /// Where Chromium browsers look, per user and for the whole Mac.
    private static var folders: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let support = home.appendingPathComponent("Library/Application Support")
        return [
            support.appendingPathComponent("Google/Chrome/NativeMessagingHosts"),
            support.appendingPathComponent("Chromium/NativeMessagingHosts"),
            support.appendingPathComponent("Microsoft Edge/NativeMessagingHosts"),
            support.appendingPathComponent("BraveSoftware/Brave-Browser/NativeMessagingHosts"),
            support.appendingPathComponent("Arc/User Data/NativeMessagingHosts"),
            URL(fileURLWithPath: "/Library/Google/Chrome/NativeMessagingHosts"),
            URL(fileURLWithPath: "/Library/Application Support/Chromium/NativeMessagingHosts"),
            URL(fileURLWithPath: "/Library/Microsoft/Edge/NativeMessagingHosts"),
        ]
    }

    /// The program for `name`, if one is registered and lets this extension in.
    private static func host(_ name: String, for extensionID: String) throws -> URL {
        guard name.range(of: #"^[a-z0-9_]+(\.[a-z0-9_]+)*$"#, options: .regularExpression) != nil else {
            throw Refused(why: "Invalid native messaging host name")
        }
        let origin = "chrome-extension://\(extensionID)/"
        for folder in folders {
            let file = folder.appendingPathComponent(name + ".json")
            guard let data = try? Data(contentsOf: file),
                  let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let path = manifest["path"] as? String
            else { continue }
            let allowed = manifest["allowed_origins"] as? [String] ?? []
            guard allowed.contains(origin) else {
                throw Refused(why: "Access to the specified native messaging host is forbidden.")
            }
            let program = path.hasPrefix("/") ? URL(fileURLWithPath: path) : folder.appendingPathComponent(path)
            guard FileManager.default.isExecutableFile(atPath: program.path) else {
                throw Refused(why: "Specified native messaging host not found.")
            }
            return program
        }
        throw Refused(why: "Specified native messaging host not found.")
    }

    /// `runtime.sendNativeMessage`: run, send one, read one, stop.
    static func send(_ message: Any, to name: String, from extensionID: String) async throws -> Any? {
        let program = try host(name, for: extensionID)
        let pipe = HostPipe(program: program, origin: "chrome-extension://\(extensionID)/")
        try pipe.start()
        defer { pipe.stop() }
        try pipe.write(message)
        return try await pipe.readOne()
    }

    /// `runtime.connectNative`: run, and keep the two talking until either
    /// end lets go.
    @MainActor
    static func connect(_ port: WKWebExtension.MessagePort, from extensionID: String) throws {
        guard let name = port.applicationIdentifier else { throw Refused(why: "No host named") }
        let program = try host(name, for: extensionID)
        // A new port is often a worker starting over; the one before may
        // have left its host behind.
        stopOrphans()
        let pipe = HostPipe(program: program, origin: "chrome-extension://\(extensionID)/")
        // Wire handlers and register the pipe before starting the host: a
        // host that exits at once can finish before the next line runs, which
        // would leave onExit unset and its entry stranded in Live.
        //
        // The port is held weakly by everything it holds itself. Its own
        // handlers holding it made a cycle, port to handler to port and
        // pipe, that WebKit never broke: each host that ever ran kept its
        // two pipe ends open, an extension that retries (Bitwarden, its app
        // not running) left thousands, and once Search ran out of files the
        // VPN's relay, which every page goes through, could take no more.
        pipe.onMessage = { [weak port] message in
            DispatchQueue.main.async { port?.sendMessage(message, completionHandler: nil) }
        }
        var beating: Timer?
        pipe.onExit = { [weak port] in
            DispatchQueue.main.async {
                beating?.invalidate()
                beating = nil
                guard let port else { return }
                port.messageHandler = nil
                port.disconnectHandler = nil
                if !port.isDisconnected { port.disconnect() }
            }
        }
        port.messageHandler = { [weak port] message, _ in
            guard let message else { return }
            // A worker's shim asking whether the port has arrived (see the
            // shim, after its WebSocket): answered here, never passed on.
            if let asked = message as? [String: Any], let word = asked["__searchNative"] {
                // The shim's answer to "alive" (below) is only the worker
                // keeping itself: nothing to say back.
                guard (word as? String) == "here?" else { return }
                port?.sendMessage(["__searchNative": "here"], completionHandler: nil)
                // Asked, it is a worker's port, and WebKit unloads a worker
                // that hasn't posted on a port for two minutes: iCloud
                // Passwords then forgets it was paired and asks for a code
                // again. Chrome keeps a worker with a port to an app alive;
                // here a word on the port now and then, heard only by the
                // shim, has the worker answer on it, which is what WebKit
                // counts.
                if beating == nil {
                    beating = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak port] timer in
                        guard let port, !port.isDisconnected else { timer.invalidate(); return }
                        port.sendMessage(["__searchNative": "alive"], completionHandler: nil)
                    }
                }
                return
            }
            try? pipe.write(message)
        }
        port.disconnectHandler = { _ in
            beating?.invalidate()
            beating = nil
            pipe.stop()
        }
        Live.keep(pipe, for: port)
        do {
            try pipe.start()
        } catch {
            beating?.invalidate()
            beating = nil
            port.messageHandler = nil
            port.disconnectHandler = nil
            pipe.onMessage = nil
            pipe.onExit = nil
            Live.drop(pipe)
            pipe.stop()
            throw error
        }
    }

    /// WebKit doesn't always say when a port goes: an extension unloaded —
    /// taken up afresh, turned off, removed — leaves its worker's ports
    /// disconnected without calling their disconnect handlers. Each host
    /// would run on, with any code prompt it had open, until the browser
    /// quit: iCloud Passwords left a helper behind at every restart. So the
    /// hosts of ports that have gone are stopped here; a port still
    /// connected keeps its own.
    @MainActor
    static func stopOrphans() {
        for (pipe, port) in Live.all where port.isDisconnected { pipe.stop() }
    }

    /// Hosts that are connected, held until they end.
    private enum Live {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var pipes: [ObjectIdentifier: (pipe: HostPipe, port: WKWebExtension.MessagePort)] = [:]

        static func keep(_ pipe: HostPipe, for port: WKWebExtension.MessagePort) {
            let id = ObjectIdentifier(pipe)
            lock.withLock { pipes[id] = (pipe, port) }
            let previous = pipe.onExit
            pipe.onExit = {
                previous?()
                DispatchQueue.main.async { drop(id) }
            }
        }

        static func drop(_ pipe: HostPipe) {
            drop(ObjectIdentifier(pipe))
        }

        private static func drop(_ id: ObjectIdentifier) {
            let removed = lock.withLock { pipes.removeValue(forKey: id) }
            _ = removed
        }

        static var all: [(pipe: HostPipe, port: WKWebExtension.MessagePort)] {
            lock.withLock { Array(pipes.values) }
        }
    }
}

/// One host program and the framing Chrome uses to talk to it.
@available(macOS 15.4, *)
final class HostPipe: @unchecked Sendable {
    /// Chrome's native messaging caps host-to-browser frames at 1 MiB; Search
    /// enforces the same 1 MiB ceiling in both directions.
    private static let maxFrame = 1 << 20
    /// Bound replies buffered for `readOne()` before a caller registers.
    private static let maxUnread = 64

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private let lock = NSLock()
    /// Serializes stdout reads and closing across `readabilityHandler` and
    /// `terminationHandler` so a fast-exiting host's final bytes are drained
    /// in order before `finish()` runs.
    private let reading = NSLock()
    private var outputClosed = false
    /// Writes and the closing of stdin, apart from `lock`: a write can wait
    /// on a host that is busy writing back, which `lock` must not.
    private let writing = NSLock()
    private var inputClosed = false
    /// Ensures at most one fallback `closeInput()` is queued onto the global
    /// pool while `writing` is contended (e.g. repeated `stopOrphans()` calls
    /// against a wedged host). Protected by `lock`.
    private var inputCloseQueued = false
    private var waiters: [CheckedContinuation<Any?, Error>] = []
    /// Replies that arrived for `sendNativeMessage` (no `onMessage` handler)
    /// before `readOne()` registered in `waiters`.
    private var unread: [Any] = []
    // The host's end is heard twice — its stdout closing and the process
    // ending, each on a queue of its own — and often at the same moment, as
    // when the Mac wakes and a helper quits. Both used to run `finish`,
    // calling and clearing `onExit` together: its closure was released
    // twice and the browser crashed. So the handlers are kept under the
    // lock, and the end is taken once.
    private var finished = false
    private var messageHandler: ((Any) -> Void)?
    private var exitHandler: (() -> Void)?
    var onMessage: ((Any) -> Void)? {
        get { lock.withLock { messageHandler } }
        set { lock.withLock { messageHandler = newValue } }
    }
    var onExit: (() -> Void)? {
        get { lock.withLock { exitHandler } }
        set { lock.withLock { exitHandler = newValue } }
    }

    init(program: URL, origin: String) {
        process.executableURL = program
        process.arguments = [origin]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A host that is already gone — refused to run, killed as it
        // started — would take the browser with it: writing to its closed
        // pipe raises SIGPIPE. Refused, the write only fails.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        // Non-blocking on our read end only: reads take whatever bytes are
        // ready without waiting to fill a buffer or stalling when a grandchild
        // inherits stdout. The child's write end keeps its default blocking mode.
        let outFD = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(outFD, F_GETFL)
        if flags >= 0 { _ = fcntl(outFD, F_SETFL, flags | O_NONBLOCK) }
    }

    deinit {
        process.terminationHandler = nil
        reading.withLock {
            if !outputClosed {
                outputClosed = true
                output.fileHandleForReading.readabilityHandler = nil
                try? output.fileHandleForReading.close()
            }
        }
        closeInput()
    }

    func start() throws {
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            // At its end a closed stdout reads empty for good: let go of it
            // even if the pipe is already gone, or this runs on, a core's
            // worth, for as long as the browser does.
            guard let self else {
                handle.readabilityHandler = nil
                return
            }
            self.readOnce(from: handle)
        }
        process.terminationHandler = { [weak self] _ in self?.drainAndFinish() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            reading.withLock {
                if !outputClosed {
                    outputClosed = true
                    output.fileHandleForReading.readabilityHandler = nil
                    try? output.fileHandleForReading.close()
                }
            }
            try? output.fileHandleForWriting.close()
            try? input.fileHandleForReading.close()
            closeInput()
            throw error
        }
    }

    private enum DrainResult {
        case keepOpen
        case closed
        case oversized
    }

    /// Reads available bytes from stdout via POSIX `read` rather than legacy
    /// `FileHandle.availableData` (which raises an uncatchable ObjC
    /// `NSFileHandleOperationException` on pipe errors) or
    /// `FileHandle.read(upToCount:)` (which blocks until the full count or EOF,
    /// stalling persistent hosts that send small messages).
    private func drainStdout(from handle: FileHandle, maxReads: Int, closeOnStop: Bool) -> DrainResult {
        reading.lock()
        guard !outputClosed else { reading.unlock(); return .keepOpen }
        let fd = handle.fileDescriptor
        var scratch = [UInt8](repeating: 0, count: 65536)
        var result: DrainResult = closeOnStop ? .closed : .keepOpen
        var reads = 0
        while fd >= 0, reads < maxReads {
            let count = Darwin.read(fd, &scratch, scratch.count)
            if count > 0 {
                reads += 1
                if !take(Data(scratch[0..<count])) {
                    result = .oversized
                    break
                }
                continue
            }
            if count == 0 {
                result = .closed
                break
            }
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN || err == EWOULDBLOCK {
                result = closeOnStop ? .closed : .keepOpen
                break
            }
            result = .closed
            break
        }
        if result != .keepOpen {
            outputClosed = true
            handle.readabilityHandler = nil
            try? handle.close()
        }
        reading.unlock()
        return result
    }

    private func readOnce(from handle: FileHandle) {
        switch drainStdout(from: handle, maxReads: 1, closeOnStop: false) {
        case .keepOpen:
            break
        case .closed:
            finish()
        case .oversized:
            stop()
            finish()
        }
    }

    /// Drains any bytes the host already wrote to stdout before exiting,
    /// without blocking if a grandchild inherited stdout and kept it open.
    private func drainAndFinish() {
        let result = drainStdout(from: output.fileHandleForReading, maxReads: 32, closeOnStop: true)
        if result == .oversized { stop() }
        finish()
    }

    /// Ends the host. Terminate first so any `write()` currently blocked on a
    /// full stdin buffer unblocks with EPIPE before we close our write end;
    /// stdout is closed once read to its end or torn down in `deinit`.
    func stop() {
        if process.isRunning { process.terminate() }
        closeInputNonBlocking()
    }

    /// The host's stdin, closed once it has ended: whoever still holds this
    /// pipe shouldn't hold its files too.
    private func closeInput() {
        writing.withLock {
            guard !inputClosed else { return }
            inputClosed = true
            try? input.fileHandleForWriting.close()
        }
    }

    /// Closes stdin immediately when `writing` is uncontended; if a `write()`
    /// is still unwinding on another thread, hands the close off once so
    /// repeated `stop()`/`stopOrphans()` calls never pile up blocked global
    /// worker threads or deadlock waiting on a blocked pipe write.
    private func closeInputNonBlocking() {
        if writing.try() {
            if !inputClosed {
                inputClosed = true
                try? input.fileHandleForWriting.close()
            }
            writing.unlock()
            return
        }
        let shouldQueue = lock.withLock {
            if inputCloseQueued { return false }
            inputCloseQueued = true
            return true
        }
        if shouldQueue {
            DispatchQueue.global().async { self.closeInput() }
        }
    }

    func write(_ message: Any) throws {
        // `JSONSerialization.data(withJSONObject:)` raises an uncatchable ObjC
        // `NSInvalidArgumentException` on NaN, Infinity, or non-JSON values;
        // wrapping in an array validates both collections and JSON fragments.
        guard JSONSerialization.isValidJSONObject([message]) else {
            throw ExtensionNative.Refused(why: "Message cannot be encoded as JSON.")
        }
        let json = try JSONSerialization.data(withJSONObject: message, options: [.fragmentsAllowed])
        guard json.count <= HostPipe.maxFrame else { throw ExtensionNative.Refused(why: "Message too long for a native host") }
        var length = UInt32(json.count).littleEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(json)
        try writing.withLock {
            guard !inputClosed else { throw ExtensionNative.Refused(why: "Native host has exited.") }
            try input.fileHandleForWriting.write(contentsOf: frame)
        }
    }

    func readOne() async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            // A fast host can write its reply and exit before `readOne()`
            // reaches `waiters`: hand back any buffered reply before failing
            // on `finished`.
            if !unread.isEmpty {
                let message = unread.removeFirst()
                lock.unlock()
                continuation.resume(returning: message)
                return
            }
            // Ended before it was asked — a host that quits at once — or
            // this would wait for ever, holding the pipe.
            guard !finished else {
                lock.unlock()
                continuation.resume(throwing: ExtensionNative.Refused(why: "Native host has exited."))
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    /// Appends a stdout chunk and delivers complete frames. Returns `false`
    /// when a frame exceeds Chrome's 1 MiB limit so the caller drops the host.
    private func take(_ chunk: Data) -> Bool {
        lock.lock()
        guard !finished else { lock.unlock(); return false }
        buffer.append(chunk)
        var messages: [Any] = []
        while buffer.count >= 4 {
            let length = Int(buffer.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
            guard length <= HostPipe.maxFrame else {
                buffer.removeAll(keepingCapacity: false)
                lock.unlock()
                return false
            }
            guard buffer.count >= 4 + length else { break }
            let body = buffer.subdata(in: 4..<(4 + length))
            buffer.removeSubrange(0..<(4 + length))
            if let message = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) {
                messages.append(message)
            }
        }
        var handed: [(CheckedContinuation<Any?, Error>, Any)] = []
        for message in messages where !waiters.isEmpty {
            handed.append((waiters.removeFirst(), message))
        }
        let rest = messages.dropFirst(handed.count)
        let deliver = messageHandler
        if deliver == nil {
            for message in rest where unread.count < HostPipe.maxUnread {
                unread.append(message)
            }
        }
        lock.unlock()
        handed.forEach { $0.0.resume(returning: $0.1) }
        if let deliver {
            rest.forEach { deliver($0) }
        }
        return true
    }

    private func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let pending = waiters
        waiters = []
        let droppedMessage = messageHandler
        messageHandler = nil
        let exit = exitHandler
        exitHandler = nil
        lock.unlock()
        _ = droppedMessage
        closeInputNonBlocking()
        pending.forEach { $0.resume(throwing: ExtensionNative.Refused(why: "Native host has exited.")) }
        exit?()
    }
}
