import Darwin
import Foundation

// Low-level AF_UNIX NDJSON client for Search's bench.sock.
// Zero third-party dependencies, sub-millisecond connect, no half-close pitfalls,
// optional persistent keepalive with automatic fallback for older Search builds.

enum GWebError: Error {
    case usage(String)
    case socketUnavailable(String)
    case sandboxBlocked(String)
    case timeout(String)
    case refused(String)
    case io(String)

    var exitCode: Int32 {
        switch self {
        case .usage: return 2
        default: return 1
        }
    }

    var message: String {
        switch self {
        case .usage(let m),
             .socketUnavailable(let m),
             .sandboxBlocked(let m),
             .timeout(let m),
             .refused(let m),
             .io(let m):
            return m
        }
    }
}

enum BenchSocket {
    static let defaultTimeout: Double = 30.0
    static let batchTimeout: Double = 180.0
    static let maxLineBytes: Int = 64 * 1024 * 1024

    /// Matches Sources/Search/Store.swift world normalization.
    static func normalizeWorld(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cleaned = trimmed.lowercased().filter {
            ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-"
        }
        return (cleaned.isEmpty || cleaned == "1" || cleaned == "test") ? "test" : cleaned
    }

    /// Effective world name (`nil` = installed user browser).
    static func effectiveWorld(explicit: String?) -> String? {
        let env = ProcessInfo.processInfo.environment
        if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return normalizeWorld(explicit)
        }
        if let w = env["SEARCH_WORLD"], !w.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return normalizeWorld(w)
        }
        if let probe = env["SEARCH_PROBE"] {
            return normalizeWorld(probe.isEmpty ? "test" : probe)
        }
        return nil
    }

    /// Priority:
    /// 1. Explicit `--socket`
    /// 2. `SEARCH_BENCH_SOCK`
    /// 3. `SEARCH_SOCKET`
    /// 4. Explicit `--world` > `SEARCH_WORLD` > `SEARCH_PROBE`
    /// 5. Default `~/Library/Application Support/Search/bench.sock`
    static func resolvePath(explicitSocket: String? = nil, explicitWorld: String? = nil) -> (path: String, world: String?) {
        let env = ProcessInfo.processInfo.environment
        let world = effectiveWorld(explicit: explicitWorld)
        if let s = explicitSocket, !s.isEmpty {
            return ((s as NSString).expandingTildeInPath, world)
        }
        if let s = env["SEARCH_BENCH_SOCK"]?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return ((s as NSString).expandingTildeInPath, world)
        }
        if let s = env["SEARCH_SOCKET"]?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return ((s as NSString).expandingTildeInPath, world)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folder = world.map { "Search (\($0))" } ?? "Search"
        return ("\(home)/Library/Application Support/\(folder)/bench.sock", world)
    }

    static var defaultFromTag: String {
        if let tag = ProcessInfo.processInfo.environment["GWEB_FROM"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !tag.isEmpty {
            return tag
        }
        return "gemini"
    }
}

/// NDJSON Unix-domain socket connection to `bench.sock`.
/// Never calls `shutdown(SHUT_WR)` so it avoids the half-close cancel bug on
/// older Search.app builds. Supports persistent `keepalive: true` + `req_id`
/// with transparent reconnect fallback if connected to a one-shot server.
final class BenchConnection {
    let socketPath: String
    let world: String?
    let fromTag: String
    let keepAlive: Bool

    private var fd: Int32 = -1
    private var readBuffer = Data()
    private var seq: UInt64 = 0

    init(socketPath: String, world: String? = nil, fromTag: String = BenchSocket.defaultFromTag, keepAlive: Bool = false) {
        self.socketPath = socketPath
        self.world = world
        self.fromTag = fromTag
        self.keepAlive = keepAlive
    }

    deinit {
        closeSocket()
    }

    func closeSocket() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        readBuffer.removeAll(keepingCapacity: false)
    }

    private func connectFresh() throws -> Int32 {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw GWebError.io("failed to create Unix socket: \(Self.errnoString(errno))")
        }

        var one: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var bufSize: Int32 = 262_144
        _ = setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let maxPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard socketPath.utf8.count < maxPath else {
            Darwin.close(sock)
            throw GWebError.io("socket path too long (\(socketPath.utf8.count) bytes): \(socketPath)")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxPath) { dst in
                _ = strlcpy(dst, socketPath, maxPath)
            }
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            Darwin.close(sock)
            throw classifyConnectError(err)
        }
        return sock
    }

    private func classifyConnectError(_ err: Int32) -> GWebError {
        switch err {
        case EPERM, EACCES:
            return .sandboxBlocked(
                "Permission denied connecting to Search socket (\(socketPath)). " +
                "If running inside a sandboxed shell (e.g. Antigravity default sandbox), " +
                "use the 'search' MCP tools (web_browse / web_run / web_inspect) or run outside the sandbox."
            )
        case ENOENT, ECONNREFUSED, ENOTDIR:
            if let world {
                return .socketUnavailable(
                    "Search test world '\(world)' isn't listening at \(socketPath). " +
                    "Start it with SEARCH_PROBE=\(world) ./fresh.sh again (or run 'gweb doctor')."
                )
            }
            return .socketUnavailable(
                "Search isn't listening at \(socketPath). " +
                "Open Search and enable Settings › General › Let AI agents use Search (or run 'gweb doctor')."
            )
        default:
            return .socketUnavailable("could not connect to \(socketPath): \(Self.errnoString(err))")
        }
    }

    private func ensureConnected() throws {
        if fd >= 0 { return }
        readBuffer.removeAll(keepingCapacity: true)
        fd = try connectFresh()
    }

    /// Measure raw AF_UNIX connect latency in milliseconds.
    static func probeConnectMs(path: String, world: String?) throws -> Double {
        let conn = BenchConnection(socketPath: path, world: world, keepAlive: false)
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        try conn.ensureConnected()
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        conn.closeSocket()
        return Double(t1 - t0) / 1_000_000.0
    }

    /// Send one request object and decode its newline-delimited JSON response.
    /// Automatically injects `from`, and in keepalive mode injects `keepalive: true`
    /// and `req_id` with one transparent reconnect retry if an older one-shot server
    /// closed the prior socket.
    func ask(
        _ request: [String: Any],
        timeout: Double = BenchSocket.defaultTimeout,
        checkError: Bool = true,
        injectKeepAlive: Bool? = nil
    ) throws -> [String: Any] {
        let useKeepAlive = injectKeepAlive ?? keepAlive
        var wire = request
        if wire["from"] == nil {
            wire["from"] = fromTag
        }
        var expectedReqId: String? = wire["req_id"] as? String
        if useKeepAlive {
            wire["keepalive"] = true
            if expectedReqId == nil {
                seq &+= 1
                let rid = "gw-\(getpid())-\(seq)"
                wire["req_id"] = rid
                expectedReqId = rid
            }
        }

        let payload = try Self.encodeJSONLine(wire)
        let deadlineNs = Self.deadline(seconds: timeout)

        var attempt = 0
        while true {
            attempt += 1
            let wasReused = (fd >= 0)
            try ensureConnected()
            do {
                try writeAll(payload, deadlineNs: deadlineNs)
                let replyLine = try readLine(deadlineNs: deadlineNs)
                if !useKeepAlive {
                    closeSocket()
                }
                guard let obj = try JSONSerialization.jsonObject(with: replyLine) as? [String: Any] else {
                    throw GWebError.io("Search returned non-object JSON")
                }
                if let expected = expectedReqId, let got = obj["req_id"] as? String, got != expected {
                    throw GWebError.io("mismatched req_id (expected \(expected), got \(got))")
                }
                if checkError, let errMsg = obj["error"] as? String, !errMsg.isEmpty {
                    throw GWebError.refused(errMsg)
                }
                return obj
            } catch let err as GWebError {
                closeSocket()
                // If a reused keepalive socket had been closed by an older one-shot server,
                // transparently retry once on a fresh connection.
                if wasReused && attempt == 1 {
                    if case .io = err { continue }
                }
                throw err
            } catch {
                closeSocket()
                if wasReused && attempt == 1 { continue }
                throw GWebError.io("invalid JSON reply from Search: \(error.localizedDescription)")
            }
        }
    }

    private func writeAll(_ data: Data, deadlineNs: UInt64) throws {
        var offset = 0
        let total = data.count
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < total {
                let remainingMs = Self.remainingMilliseconds(until: deadlineNs)
                if remainingMs <= 0 {
                    throw GWebError.timeout("timed out writing request to Search")
                }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let prc = Darwin.poll(&pfd, 1, Int32(min(remainingMs, Int64(Int32.max))))
                if prc < 0 {
                    if errno == EINTR { continue }
                    throw GWebError.io("poll(write) failed: \(Self.errnoString(errno))")
                }
                if prc == 0 {
                    throw GWebError.timeout("timed out writing request to Search")
                }
                let n = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if n > 0 {
                    offset += n
                    continue
                }
                if n == 0 {
                    throw GWebError.io("Search closed socket while writing")
                }
                let e = errno
                if e == EINTR || e == EAGAIN || e == EWOULDBLOCK { continue }
                throw GWebError.io("write to Search failed: \(Self.errnoString(e))")
            }
        }
    }

    private func readLine(deadlineNs: UInt64) throws -> Data {
        if let nl = readBuffer.firstIndex(of: 0x0A) {
            let line = Data(readBuffer[..<nl])
            readBuffer.removeSubrange(...nl)
            return line
        }

        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let remainingMs = Self.remainingMilliseconds(until: deadlineNs)
            if remainingMs <= 0 {
                throw GWebError.timeout("Search didn't answer before timeout (\(socketPath))")
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let prc = Darwin.poll(&pfd, 1, Int32(min(remainingMs, Int64(Int32.max))))
            if prc < 0 {
                if errno == EINTR { continue }
                throw GWebError.io("poll(read) failed: \(Self.errnoString(errno))")
            }
            if prc == 0 {
                throw GWebError.timeout("Search didn't answer before timeout (\(socketPath))")
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                if let nl = chunk[0..<n].firstIndex(of: 0x0A) {
                    var line = readBuffer
                    line.append(contentsOf: chunk[0..<nl])
                    readBuffer.removeAll(keepingCapacity: true)
                    if nl + 1 < n {
                        readBuffer.append(contentsOf: chunk[(nl + 1)..<n])
                    }
                    return line
                }
                readBuffer.append(contentsOf: chunk[0..<n])
                if readBuffer.count > BenchSocket.maxLineBytes {
                    throw GWebError.io("Search reply exceeded \(BenchSocket.maxLineBytes) bytes")
                }
                continue
            }
            if n == 0 {
                if !readBuffer.isEmpty {
                    let line = readBuffer
                    readBuffer.removeAll(keepingCapacity: false)
                    return line
                }
                throw GWebError.io("Search closed connection before replying")
            }
            let e = errno
            if e == EINTR || e == EAGAIN || e == EWOULDBLOCK { continue }
            throw GWebError.io("read from Search failed: \(Self.errnoString(e))")
        }
    }

    static func encodeJSONLine(_ obj: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(obj) else {
            throw GWebError.usage("request contains non-serializable values (e.g. NaN/Infinity)")
        }
        var data = try JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }

    private static func deadline(seconds: Double) -> UInt64 {
        let clamped = max(0.05, seconds.isFinite ? seconds : BenchSocket.defaultTimeout)
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let delta = UInt64(clamped * 1_000_000_000.0)
        return now &+ delta
    }

    private static func remainingMilliseconds(until deadlineNs: UInt64) -> Int64 {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if now >= deadlineNs { return 0 }
        let remNs = deadlineNs - now
        return Int64((remNs + 999_999) / 1_000_000)
    }

    static func errnoString(_ code: Int32) -> String {
        if let cstr = strerror(code) {
            return String(cString: cstr)
        }
        return "errno \(code)"
    }
}
