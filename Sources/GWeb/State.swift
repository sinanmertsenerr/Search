import Darwin
import Foundation

// Atomic 0600 session state persistence, LLM-friendly output formatting,
// client-side snapshot diff fallback, and 24 KB pull-model auto-spill.

struct SessionState {
    var tabId: String?
    /// Fallback per-tab snapshot lines for older Search.app builds without native `diff: true`.
    var snapshots: [String: [String: Any]] = [:]

    static let maxSnapshots = 12

    static func defaultPath(world: String?) -> String {
        let tmp = NSTemporaryDirectory().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let dir = tmp.isEmpty ? "/tmp" : "/\(tmp)"
        let uid = getuid()
        if let world, !world.isEmpty {
            return "\(dir)/gweb-state-\(uid)-\(world).json"
        }
        return "\(dir)/gweb-state-\(uid).json"
    }

    static func load(path: String) -> SessionState {
        let expanded = (path as NSString).expandingTildeInPath
        let fd = Darwin.open(expanded, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return SessionState() }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid() else {
            return SessionState()
        }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
                if data.count > 4 * 1024 * 1024 { return SessionState() }
            } else {
                break
            }
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return SessionState()
        }
        var state = SessionState()
        if let tid = obj["tab_id"] as? String, !tid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            state.tabId = tid
        }
        if let snaps = obj["snapshots"] as? [String: [String: Any]] {
            state.snapshots = snaps
        }
        return state
    }

    func save(path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        let parent = url.deletingLastPathComponent().path
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)

        var capped = snapshots
        if capped.count > Self.maxSnapshots {
            let sorted = capped.keys.sorted()
            for k in sorted.prefix(capped.count - Self.maxSnapshots) {
                capped.removeValue(forKey: k)
            }
        }
        var payload: [String: Any] = ["snapshots": capped]
        if let tabId { payload["tab_id"] = tabId }
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]) else {
            return
        }

        let tmpPath = "\(parent)/.gweb-state-\(getpid())-\(UUID().uuidString.prefix(8)).tmp"
        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { return }
        _ = fchmod(fd, mode_t(0o600))
        var wroteAll = false
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base.advanced(by: off), raw.count - off)
                if n > 0 { off += n }
                else if n < 0 && errno == EINTR { continue }
                else { break }
            }
            wroteAll = (off == raw.count)
        }
        Darwin.close(fd)
        if wroteAll {
            if Darwin.rename(tmpPath, expanded) != 0 {
                _ = Darwin.unlink(tmpPath)
            }
        } else {
            _ = Darwin.unlink(tmpPath)
        }
    }

    mutating func invalidateSnapshot(tabId: String?) {
        guard let tabId else { return }
        snapshots.removeValue(forKey: tabId)
    }

    mutating func recordSnapshot(tabId: String, url: String, lines: [String]) {
        snapshots[tabId] = ["url": url, "lines": lines]
    }

    mutating func computeFallbackDiff(tabId: String, pageText: String) -> (isDiff: Bool, rendered: String) {
        let parts = pageText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let headerCount = min(2, parts.count)
        let header = Array(parts.prefix(headerCount))
        let elemLines = Array(parts.dropFirst(headerCount)).filter { !$0.isEmpty && !$0.hasPrefix("…") }
        let url: String = {
            guard let first = header.first, let range = first.range(of: " — ", options: .backwards) else {
                return header.first ?? ""
            }
            return String(first[range.upperBound...])
        }()

        defer { recordSnapshot(tabId: tabId, url: url, lines: elemLines) }

        guard let prev = snapshots[tabId],
              let prevUrl = prev["url"] as? String, prevUrl == url,
              let prevLines = prev["lines"] as? [String] else {
            return (false, pageText)
        }

        let prevSet = Set(prevLines)
        let currSet = Set(elemLines)
        let added = elemLines.filter { !prevSet.contains($0) }
        let removed = prevLines.filter { !currSet.contains($0) }
        if added.isEmpty && removed.isEmpty {
            return (true, "\(header.first ?? url)\n(unchanged: \(elemLines.count) elements)")
        }
        var out: [String] = []
        if let h = header.first { out.append(h) }
        out.append("diff: +\(added.count) -\(removed.count) (\(elemLines.count) total)")
        for r in removed { out.append("- \(r)") }
        for a in added { out.append("+ \(a)") }
        return (true, out.joined(separator: "\n"))
    }
}

enum OutputWriter {
    static let defaultMaxChars: Int = 24_000

    /// Write raw bytes atomically to a 0600 file at `path`.
    static func writePrivateFile(path: String, data: Data) throws -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        let parent = url.deletingLastPathComponent().path
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)

        let tmpPath = "\(parent)/.gweb-file-\(getpid())-\(UUID().uuidString.prefix(8)).tmp"
        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw GWebError.io("could not create \(expanded): \(BenchConnection.errnoString(errno))")
        }
        _ = fchmod(fd, mode_t(0o600))
        var ok = false
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { ok = true; return }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base.advanced(by: off), raw.count - off)
                if n > 0 { off += n }
                else if n < 0 && errno == EINTR { continue }
                else { break }
            }
            ok = (off == raw.count)
        }
        Darwin.close(fd)
        guard ok, Darwin.rename(tmpPath, expanded) == 0 else {
            let err = errno
            _ = Darwin.unlink(tmpPath)
            throw GWebError.io("failed writing \(expanded): \(BenchConnection.errnoString(err))")
        }
        return expanded
    }

    /// Spill oversized text to `/tmp/gweb-out-<uuid>.txt` (0600) and return compact head/tail preview.
    static func spillIfNeeded(_ text: String, maxChars: Int) -> String {
        guard maxChars > 0, text.count > maxChars else { return text }
        let uuid = UUID().uuidString.lowercased().prefix(12)
        let spillPath = "/tmp/gweb-out-\(uuid).txt"
        let lineCount = text.reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
        if let data = text.data(using: .utf8),
           (try? writePrivateFile(path: spillPath, data: data)) != nil {
            let headBudget = min(2000, maxChars / 2)
            let tailBudget = min(1000, maxChars / 4)
            let head = String(text.prefix(headBudget))
            let tail = String(text.suffix(tailBudget))
            let omitted = max(0, text.count - head.count - tail.count)
            return """
            [output spilled: \(text.count) chars, \(lineCount) lines -> \(spillPath)]
            --- head ---
            \(head)
            ... (\(omitted) chars omitted; full output in \(spillPath)) ...
            --- tail ---
            \(tail)
            """
        }
        return String(text.prefix(maxChars)) + "\n… [truncated at \(maxChars) chars]"
    }

    static func emit(data: Any, text: String, asJSON: Bool, maxChars: Int) {
        if asJSON {
            if JSONSerialization.isValidJSONObject(data),
               let encoded = try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys, .withoutEscapingSlashes]),
               let str = String(data: encoded, encoding: .utf8) {
                print(str)
                return
            }
        }
        let final = spillIfNeeded(text, maxChars: maxChars)
        if !final.isEmpty {
            print(final)
        }
    }

    static func printError(_ message: String) {
        let line = "error: \(message)\n"
        line.withCString { cstr in
            _ = Darwin.write(STDERR_FILENO, cstr, strlen(cstr))
        }
    }
}

enum ReplyFormatter {
    static func formatTabLine(_ tab: [String: Any]) -> String {
        let id = tab["id"] as? String ?? "?"
        let title = (tab["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let url = tab["url"] as? String ?? ""
        var tags: [String] = []
        if tab["bench"] as? Bool == true { tags.append("agent") }
        if tab["shy"] as? Bool == true { tags.append("private") }
        if tab["active"] as? Bool == true { tags.append("front") }
        if tab["loading"] as? Bool == true { tags.append("loading") }
        if tab["asleep"] as? Bool == true { tags.append("asleep") }
        let tagStr = tags.isEmpty ? "" : " [\(tags.joined(separator: ", "))]"
        let label = title.isEmpty ? url : "\(title) — \(url)"
        return "\(id)\(tagStr)  \(label)"
    }

    static func formatDecorations(_ reply: [String: Any]) -> [String] {
        var extra: [String] = []
        if let dialogs = reply["dialogs"] as? [[String: Any]], !dialogs.isEmpty {
            for d in dialogs {
                let kind = d["kind"] as? String ?? "dialog"
                let msg = d["message"] as? String ?? ""
                let acc = (d["accepted"] as? Bool == true) ? "accepted" : "dismissed"
                extra.append("[dialog \(kind): \(msg) -> \(acc)]")
            }
        }
        if let opened = reply["opened"] as? [String], !opened.isEmpty {
            extra.append("[opened popup tab(s): \(opened.joined(separator: ", "))]")
        }
        return extra
    }

    static func formatAnswer(verb: String, reply: [String: Any], compact: Bool = false) -> String {
        let cleanVerb = verb.hasPrefix("a.") ? String(verb.dropFirst(2)) : verb
        if let err = reply["error"] as? String {
            if reply["skipped"] as? Bool == true {
                return "skipped (\(err))"
            }
            return "ERROR: \(err)"
        }

        var main: String
        switch cleanVerb {
        case "tabs":
            let tabs = reply["tabs"] as? [[String: Any]] ?? []
            let level = reply["level"] as? String ?? ""
            var lines = tabs.map(formatTabLine)
            if lines.isEmpty { lines.append("(no accessible tabs)") }
            if !level.isEmpty { lines.append("access: \(level)") }
            main = lines.joined(separator: "\n")

        case "open":
            let id = reply["id"] as? String ?? ""
            let title = reply["title"] as? String ?? ""
            let url = reply["url"] as? String ?? ""
            var s = "tabId: \(id)"
            if !title.isEmpty || !url.isEmpty {
                s += "  \(title.isEmpty ? url : "\(title) — \(url)")"
            }
            if reply["failure"] != nil { s += " [failed: \(reply["failure"]!)]" }
            if reply["timeout"] as? Bool == true { s += " [still loading]" }
            main = s

        case "close":
            main = "closed \(reply["closed"] as? String ?? "tab")"

        case "show":
            main = "in front: \(formatTabLine(reply))"

        case "navigate":
            let title = reply["title"] as? String ?? ""
            let url = reply["url"] as? String ?? ""
            var s = title.isEmpty ? url : "\(title) — \(url)"
            if reply["failure"] != nil { s += " [failed: \(reply["failure"]!)]" }
            if reply["timeout"] as? Bool == true { s += " [still loading]" }
            main = s.isEmpty ? "ok" : s

        case "read":
            var text = reply["page"] as? String ?? ""
            if reply["unchanged"] as? Bool == true && text.isEmpty {
                text = "(unchanged)"
            }
            var meta: [String] = []
            if let errs = reply["errors"] as? Int, errs > 0 { meta.append("errors=\(errs)") }
            if let nf = reply["netFailed"] as? Int, nf > 0 { meta.append("netFailed=\(nf)") }
            if let dlgs = reply["dialogs"] as? Int, dlgs > 0 { meta.append("dialogs=\(dlgs)") }
            if let wm = reply["webmcp"] as? [String], !wm.isEmpty { meta.append("webmcp=[\(wm.joined(separator: ","))]") }
            if !meta.isEmpty {
                text = "[\(meta.joined(separator: " "))]\n" + text
            }
            main = compact ? firstLineSummary(text) : text

        case "find":
            let found = reply["found"] as? [String] ?? []
            if found.isEmpty {
                main = "(no matches)"
            } else {
                let total = reply["total"] as? Int ?? found.count
                var lines = found
                if total > found.count { lines.append("… \(total) total") }
                main = lines.joined(separator: "\n")
            }

        case "text":
            let title = reply["title"] as? String ?? ""
            let url = reply["url"] as? String ?? ""
            let body = reply["text"] as? String ?? ""
            let head = title.isEmpty ? url : "\(title) — \(url)"
            main = head.isEmpty ? body : "\(head)\n\n\(body)"
            if reply["truncated"] as? Bool == true { main += "\n… [truncated]" }

        case "js":
            main = formatJSValue(reply["value"])

        case "shot":
            if let path = reply["path"] as? String {
                let w = reply["width"] as? Int ?? 0
                let h = reply["height"] as? Int ?? 0
                let fmt = reply["format"] as? String ?? "jpeg"
                let bytes = reply["bytes"] as? Int ?? 0
                main = "saved \(path) (\(w)x\(h) \(fmt)\(bytes > 0 ? ", \(bytes / 1024) KB" : ""))"
            } else {
                let w = reply["width"] as? Int ?? 0
                let h = reply["height"] as? Int ?? 0
                let fmt = reply["format"] as? String ?? (reply["webp"] != nil ? "webp" : "jpeg")
                let b64Len = (reply["webp"] as? String)?.count
                    ?? (reply["jpeg"] as? String)?.count
                    ?? (reply["data"] as? String)?.count
                    ?? 0
                main = "captured \(w)x\(h) \(fmt) (\(b64Len) b64 chars)"
            }

        case "capture":
            var parts: [String] = []
            if let path = reply["path"] as? String {
                let w = reply["width"] as? Int ?? 0
                let h = reply["height"] as? Int ?? 0
                parts.append("shot: \(path) (\(w)x\(h))")
            } else if let shot = reply["shot"] as? [String: Any] {
                parts.append("shot: \(formatAnswer(verb: "shot", reply: shot))")
            }
            if let page = reply["page"] as? String, !page.isEmpty {
                parts.append(page)
            }
            main = parts.isEmpty ? "ok" : parts.joined(separator: "\n")

        case "click", "hover", "drag", "fill", "type", "key", "scroll", "focus", "resize", "wait", "sleep", "dialog", "upload":
            var s = "ok"
            if let nav = reply["navigated"] as? [String: Any], let url = nav["url"] as? String {
                s = "ok -> navigated \(url)"
            } else if let url = reply["url"] as? String, !url.isEmpty {
                s = "ok -> \(url)"
            } else if let note = reply["note"] as? String, !note.isEmpty {
                s = "ok (\(note))"
            } else if cleanVerb == "wait" {
                let found = reply["found"] as? Bool
                let idle = reply["idle"] as? Bool
                if found == false || reply["timeout"] as? Bool == true {
                    s = "timeout"
                } else if idle == true {
                    s = "idle"
                }
            } else if cleanVerb == "resize" {
                let w = reply["width"] as? Int ?? 0
                let h = reply["height"] as? Int ?? 0
                s = "\(w)x\(h)" + ((reply["mobile"] as? Bool == true) ? " (mobile)" : "")
            } else if cleanVerb == "upload" {
                let n = reply["files"] as? Int ?? 0
                s = "uploaded \(n) file(s)"
            }
            main = s

        case "console":
            main = formatConsole(reply: reply, onlyErrors: false, pattern: nil, limit: 100)

        case "network":
            main = formatNetwork(reply: reply, failedOnly: false, pattern: nil, limit: 100)

        default:
            if JSONSerialization.isValidJSONObject(reply),
               let d = try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys, .withoutEscapingSlashes]),
               let s = String(data: d, encoding: .utf8) {
                main = s
            } else {
                main = "ok"
            }
        }

        var pieces = [main]
        pieces.append(contentsOf: formatDecorations(reply))

        if let obs = reply["observation"] as? [String: Any] {
            let obsText = formatObservation(obs)
            if !obsText.isEmpty {
                pieces.append(obsText)
            }
        }
        return pieces.joined(separator: "\n")
    }

    static func formatObservation(_ obs: [String: Any]) -> String {
        if obs["path"] != nil || obs["jpeg"] != nil || obs["webp"] != nil || obs["data"] != nil {
            return formatAnswer(verb: obs["page"] != nil ? "capture" : "shot", reply: obs)
        }
        if obs["page"] is String {
            return formatAnswer(verb: "read", reply: obs)
        }
        if obs["text"] is String {
            return formatAnswer(verb: "text", reply: obs)
        }
        if obs["unchanged"] as? Bool == true {
            return "(unchanged)"
        }
        if let err = obs["error"] as? String {
            return "observation error: \(err)"
        }
        return ""
    }

    static func formatConsole(reply: [String: Any], onlyErrors: Bool, pattern: String?, limit: Int) -> String {
        let raw = reply["messages"] as? [[String: Any]] ?? []
        let regex = pattern.flatMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
        var filtered: [[String: Any]] = []
        for m in raw {
            let lvl = (m["level"] as? String ?? "log").lowercased()
            if onlyErrors && lvl != "error" && lvl != "exception" { continue }
            let txt = m["text"] as? String ?? ""
            if let regex {
                let range = NSRange(txt.startIndex..., in: txt)
                if regex.firstMatch(in: txt, range: range) == nil { continue }
            }
            filtered.append(m)
        }
        let sliced = filtered.suffix(max(1, limit))
        if sliced.isEmpty { return onlyErrors ? "0 console errors" : "0 console messages" }
        return sliced.map { m in
            let lvl = (m["level"] as? String ?? "log").uppercased()
            let txt = m["text"] as? String ?? ""
            return "[\(lvl)] \(txt)"
        }.joined(separator: "\n")
    }

    static func formatNetwork(reply: [String: Any], failedOnly: Bool, pattern: String?, limit: Int) -> String {
        let raw = reply["requests"] as? [[String: Any]] ?? []
        let regex = pattern.flatMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
        var filtered: [[String: Any]] = []
        for r in raw {
            let status = r["status"] as? Int ?? 0
            let failed = (r["failed"] as? String) != nil || status >= 400
            if failedOnly && !failed { continue }
            let url = r["url"] as? String ?? ""
            if let regex {
                let range = NSRange(url.startIndex..., in: url)
                if regex.firstMatch(in: url, range: range) == nil { continue }
            }
            filtered.append(r)
        }
        let sliced = filtered.suffix(max(1, limit))
        if sliced.isEmpty { return failedOnly ? "0 failed requests" : "0 network requests" }
        return sliced.map { r in
            let method = r["method"] as? String ?? "GET"
            let url = r["url"] as? String ?? ""
            let ms = r["ms"] as? Int
            let msStr = ms.map { " \($0)ms" } ?? ""
            if let fail = r["failed"] as? String {
                return "\(method) ERR(\(fail)) \(url)\(msStr)"
            }
            let status = r["status"] as? Int
            let stStr = status.map(String.init) ?? "-"
            return "\(method) \(stStr) \(url)\(msStr)"
        }.joined(separator: "\n")
    }

    private static func firstLineSummary(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard let first = lines.first else { return "(empty)" }
        return "\(first) (\(lines.count) lines)"
    }

    private static func formatJSValue(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "null" }
        if let s = value as? String { return s }
        if let b = value as? Bool { return b ? "true" : "false" }
        if let n = value as? NSNumber { return n.stringValue }
        if JSONSerialization.isValidJSONObject(value),
           let d = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let s = String(data: d, encoding: .utf8) {
            return s
        }
        return String(describing: value)
    }
}
