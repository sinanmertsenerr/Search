import Foundation

// Inline Step DSL parser for `gweb run -s '...'` and `gweb do ...`.
// Supports shell-like single/double quoting, `key=val` / `key="val"` pairs,
// `?` optional verb suffix (`click? match="Accept all"`), semantic locators,
// 0-1000 normalized coordinates (`norm=500,320`), and JSON batch step normalization.

enum StepDSL {
    /// Verbs whose last output already observes the page (so `run` defaults `observe` to `"none"`).
    static let observingVerbs: Set<String> = [
        "a.read", "a.find", "a.text", "a.js", "a.shot", "a.capture", "a.console", "a.network", "a.tabs"
    ]

    /// Tokenize a DSL step string respecting `'...'`, `"..."` (with escapes), and `key="val"` forms.
    static func tokenize(_ input: String) throws -> [String] {
        var tokens: [String] = []
        var cur = ""
        var hasToken = false
        var quote: Character? = nil
        var escaped = false

        for ch in input {
            if escaped {
                switch ch {
                case "n": cur.append("\n")
                case "t": cur.append("\t")
                case "r": cur.append("\r")
                default: cur.append(ch)
                }
                escaped = false
                hasToken = true
                continue
            }
            if let q = quote {
                if q == "\"" && ch == "\\" {
                    escaped = true
                } else if ch == q {
                    quote = nil
                } else {
                    cur.append(ch)
                    hasToken = true
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                hasToken = true
            } else if ch == "\\" {
                escaped = true
                hasToken = true
            } else if ch.isWhitespace {
                if hasToken {
                    tokens.append(cur)
                    cur = ""
                    hasToken = false
                }
            } else {
                cur.append(ch)
                hasToken = true
            }
        }
        if escaped { cur.append("\\") }
        if quote != nil {
            throw GWebError.usage("unterminated quote in step: \(input)")
        }
        if hasToken { tokens.append(cur) }
        return tokens
    }

    /// Parse an inline DSL step string into a canonical wire step dict (`"do": "a.<verb>"`).
    static func parse(_ raw: String) throws -> [String: Any] {
        let tokens = try tokenize(raw)
        return try parseTokens(tokens)
    }

    /// Parse pre-tokenized verb + arguments (used by both `gweb run -s` and `gweb do`).
    static func parseTokens(_ tokens: [String]) throws -> [String: Any] {
        guard let rawVerb = tokens.first, !rawVerb.isEmpty else {
            throw GWebError.usage("empty step")
        }
        var verb = rawVerb.lowercased()
        var optional = false
        if verb.hasSuffix("?") {
            optional = true
            verb.removeLast()
        }
        if verb.hasPrefix("a.") {
            verb = String(verb.dropFirst(2))
        }
        let rest = Array(tokens.dropFirst())

        var step = try buildStep(verb: verb, args: rest)
        if optional {
            step["optional"] = true
            if step["waitMs"] == nil {
                step["waitMs"] = 0
            }
        }
        return step
    }

    /// Normalize a JSON step object from `--json` input so both `"do": "click"` and `"cmd": "a.click"` work.
    static func normalizeJSONStep(_ raw: [String: Any]) throws -> [String: Any] {
        var step = raw
        var verbRaw = (step["do"] as? String) ?? (step["cmd"] as? String) ?? ""
        verbRaw = verbRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !verbRaw.isEmpty else {
            throw GWebError.usage("JSON step missing 'do' (or 'cmd') verb")
        }
        var optional = (step["optional"] as? Bool) ?? false
        if verbRaw.hasSuffix("?") {
            optional = true
            verbRaw.removeLast()
        }
        let lower = verbRaw.lowercased()
        let base = lower.hasPrefix("a.") ? String(lower.dropFirst(2)) : lower
        let mapped = canonicalVerb(base)
        step["do"] = "a.\(mapped)"
        step.removeValue(forKey: "cmd")

        // Map friendly click/drag aliases
        if base == "double_click" || base == "dblclick" { step["button"] = "double" }
        else if base == "triple_click" { step["button"] = "triple" }
        else if base == "right_click" || base == "rightclick" || base == "rclick" { step["button"] = "right" }
        else if base == "reader" { step["mode"] = "reader" }
        else if base == "som" {
            step["annotate"] = step["annotate"] ?? true
            step["compact"] = step["compact"] ?? true
        } else if base == "diff" {
            step["diff"] = true
            if step["compact"] == nil && step["filter"] == nil { step["compact"] = true }
        }

        // Normalize coordinate aliases
        if let xy = step.removeValue(forKey: "coordinate") as? [Any], xy.count == 2,
           let x = asDouble(xy[0]), let y = asDouble(xy[1]) {
            step["x"] = x
            step["y"] = y
        }
        if let toRef = step.removeValue(forKey: "to_ref") { step["toRef"] = toRef }
        if let toCoord = step.removeValue(forKey: "to_coordinate") as? [Any], toCoord.count == 2,
           let x = asDouble(toCoord[0]), let y = asDouble(toCoord[1]) {
            step["toX"] = x
            step["toY"] = y
        }
        if let toNorm = step.removeValue(forKey: "to_norm") { step["toNorm"] = toNorm }
        if let regNorm = step.removeValue(forKey: "region_norm") { step["regionNorm"] = regNorm }
        if let vp = step.removeValue(forKey: "viewport_only") { step["viewportOnly"] = vp }
        if let maxDim = step.removeValue(forKey: "max_dim") { step["maxDim"] = maxDim }
        if let waitMs = step.removeValue(forKey: "wait_ms") { step["waitMs"] = waitMs }
        if let mods = step.removeValue(forKey: "modifiers"), step["mods"] == nil { step["mods"] = mods }
        if optional {
            step["optional"] = true
            if step["waitMs"] == nil { step["waitMs"] = 0 }
        }
        return step
    }

    private static func canonicalVerb(_ v: String) -> String {
        switch v {
        case "goto", "nav": return "navigate"
        case "eval": return "js"
        case "screenshot": return "shot"
        case "som": return "capture"
        case "diff": return "read"
        case "reader": return "text"
        case "net": return "network"
        case "left_click", "double_click", "dblclick", "triple_click", "right_click", "rightclick", "rclick":
            return "click"
        case "left_click_drag": return "drag"
        case "scroll_to": return "scroll"
        default: return v
        }
    }

    // MARK: - Verb Builders

    private static func buildStep(verb: String, args: [String]) throws -> [String: Any] {
        switch verb {
        case "open":
            var step: [String: Any] = ["do": "a.open"]
            var pos: [String] = []
            for a in args {
                if let (k, v) = splitKV(a) {
                    switch k {
                    case "url": step["url"] = v
                    case "seconds", "timeout": step["seconds"] = try parseFiniteDouble(v, label: k)
                    case "width", "w": step["width"] = try parseFiniteDouble(v, label: k)
                    case "height", "h": step["height"] = try parseFiniteDouble(v, label: k)
                    case "wait": step["wait"] = parseBool(v)
                    case "private": step["private"] = parseBool(v)
                    case "mobile": step["mobile"] = parseBool(v)
                    case "show": step["show"] = parseBool(v)
                    default: throw GWebError.usage("open: unknown option '\(k)'")
                    }
                } else if a == "private" || a == "--private" { step["private"] = true }
                else if a == "mobile" || a == "--mobile" { step["mobile"] = true }
                else if a == "show" || a == "--show" { step["show"] = true }
                else if a == "--no-wait" { step["wait"] = false }
                else { pos.append(a) }
            }
            if step["url"] == nil { step["url"] = pos.first ?? "about:blank" }
            return step

        case "close":
            var step: [String: Any] = ["do": "a.close"]
            if let first = args.first, !first.isEmpty { step["id"] = first }
            return step

        case "nav", "navigate", "goto":
            var step: [String: Any] = ["do": "a.navigate"]
            var pos: [String] = []
            for a in args {
                if let (k, v) = splitKV(a) {
                    switch k {
                    case "url": step["url"] = v
                    case "wait": step["wait"] = parseBool(v)
                    case "seconds", "timeout": step["seconds"] = try parseFiniteDouble(v, label: k)
                    default: throw GWebError.usage("nav: unknown option '\(k)'")
                    }
                } else if a == "--no-wait" { step["wait"] = false }
                else { pos.append(a) }
            }
            guard let url = (step["url"] as? String) ?? pos.first, !url.isEmpty else {
                throw GWebError.usage("nav requires <url|back|forward|reload|hard|empty>")
            }
            step["url"] = url
            return step

        case "click", "dblclick", "double_click", "triple_click", "rightclick", "right_click", "rclick":
            var step: [String: Any] = ["do": "a.click"]
            if verb == "dblclick" || verb == "double_click" { step["button"] = "double" }
            else if verb == "triple_click" { step["button"] = "triple" }
            else if verb == "rightclick" || verb == "right_click" || verb == "rclick" { step["button"] = "right" }
            var pos: [String] = []
            for a in args {
                if try applyTargetOrCommonOption(a, into: &step) { continue }
                if let (k, v) = splitKV(a) {
                    switch k {
                    case "button": step["button"] = v
                    case "mods", "modifiers": step["mods"] = v
                    default: throw GWebError.usage("click: unknown option '\(k)'")
                    }
                } else if a == "--recheck" { step["recheck"] = true }
                else { pos.append(a) }
            }
            if !hasTarget(step) {
                guard let first = pos.first else {
                    throw GWebError.usage("click requires target (r12, sel=\"CSS\", match=\"Text\", norm=500,320, or x,y)")
                }
                try applyPositionalTarget(first, into: &step)
            }
            return step

        case "norm-click":
            guard let first = args.first else {
                throw GWebError.usage("norm-click requires <nx,ny> (0-1000)")
            }
            let (nx, ny) = try parsePair(first, label: "norm")
            var step: [String: Any] = ["do": "a.click", "norm": [nx, ny]]
            for a in args.dropFirst() {
                if try applyTargetOrCommonOption(a, into: &step) { continue }
            }
            return step

        case "hover":
            var step: [String: Any] = ["do": "a.hover"]
            var pos: [String] = []
            for a in args {
                if try applyTargetOrCommonOption(a, into: &step) { continue }
                pos.append(a)
            }
            if !hasTarget(step) {
                guard let first = pos.first else { throw GWebError.usage("hover requires target") }
                try applyPositionalTarget(first, into: &step)
            }
            return step

        case "focus":
            var step: [String: Any] = ["do": "a.focus"]
            var pos: [String] = []
            for a in args {
                if try applyTargetOrCommonOption(a, into: &step) { continue }
                pos.append(a)
            }
            if !hasTarget(step) {
                guard let first = pos.first else { throw GWebError.usage("focus requires target") }
                try applyPositionalTarget(first, into: &step)
            }
            return step

        case "fill":
            var step: [String: Any] = ["do": "a.fill"]
            var pos: [String] = []
            for a in args {
                if try applyTargetOrCommonOption(a, into: &step) { continue }
                if let (k, v) = splitKV(a), k == "value" || k == "val" {
                    step["value"] = v
                    continue
                }
                pos.append(a)
            }
            if !hasTarget(step) {
                guard pos.count >= 2 || (pos.count == 1 && step["value"] != nil) else {
                    throw GWebError.usage("fill requires <target> <value>")
                }
                try applyPositionalTarget(pos.removeFirst(), into: &step)
            }
            if step["value"] == nil {
                guard !pos.isEmpty else { throw GWebError.usage("fill requires a value") }
                step["value"] = pos.joined(separator: " ")
            }
            return step

        case "type":
            var step: [String: Any] = ["do": "a.type"]
            var pos: [String] = []
            for a in args {
                if a == "--keys" || a == "keys" { step["keys"] = true; continue }
                if let (k, v) = splitKV(a) {
                    if k == "keys" { step["keys"] = parseBool(v); continue }
                    if k == "text" { step["text"] = v; continue }
                }
                if try applyTargetOrCommonOption(a, into: &step) { continue }
                pos.append(a)
            }
            if step["text"] == nil {
                if !hasTarget(step) && pos.count >= 2 && looksLikeExplicitTarget(pos[0]) {
                    try applyPositionalTarget(pos.removeFirst(), into: &step)
                }
                guard !pos.isEmpty else { throw GWebError.usage("type requires <text>") }
                step["text"] = pos.joined(separator: " ")
            }
            return step

        case "key":
            var step: [String: Any] = ["do": "a.key"]
            var pos: [String] = []
            for a in args {
                if try applyTargetOrCommonOption(a, into: &step) { continue }
                if let (k, v) = splitKV(a) {
                    switch k {
                    case "keys": step["keys"] = v
                    case "repeat": step["repeat"] = try parseInt(v, label: "repeat", min: 1)
                    default: throw GWebError.usage("key: unknown option '\(k)'")
                    }
                } else {
                    pos.append(a)
                }
            }
            if step["keys"] == nil {
                guard !pos.isEmpty else { throw GWebError.usage("key requires key chord (e.g. Enter, cmd+a)") }
                step["keys"] = pos.joined(separator: " ")
            }
            return step

        case "scroll", "scroll_to":
            var step: [String: Any] = ["do": "a.scroll"]
            var pos: [String] = []
            for a in args {
                if try applyTargetOrCommonOption(a, into: &step) { continue }
                if let (k, v) = splitKV(a) {
                    switch k {
                    case "dx": step["dx"] = try parseFiniteDouble(v, label: "dx")
                    case "dy": step["dy"] = try parseFiniteDouble(v, label: "dy")
                    case "px", "amount":
                        let px = try parseFiniteDouble(v, label: k)
                        step["_px"] = px
                    default: throw GWebError.usage("scroll: unknown option '\(k)'")
                    }
                } else {
                    pos.append(a)
                }
            }
            if let first = pos.first?.lowercased(), ["down", "up", "left", "right"].contains(first) {
                pos.removeFirst()
                var px = (step.removeValue(forKey: "_px") as? Double) ?? 300.0
                if let next = pos.first, let num = Double(next), num.isFinite {
                    px = num
                    pos.removeFirst()
                }
                switch first {
                case "down": step["dy"] = abs(px)
                case "up": step["dy"] = -abs(px)
                case "right": step["dx"] = abs(px)
                case "left": step["dx"] = -abs(px)
                default: break
                }
                if !hasTarget(step), let targetTok = pos.first {
                    try applyPositionalTarget(targetTok, into: &step)
                }
            } else {
                step.removeValue(forKey: "_px")
                if !hasTarget(step), let targetTok = pos.first {
                    try applyPositionalTarget(targetTok, into: &step)
                }
                if !hasTarget(step) && step["dx"] == nil && step["dy"] == nil {
                    step["dy"] = 300.0
                }
            }
            return step

        case "drag":
            var step: [String: Any] = ["do": "a.drag"]
            var pos: [String] = []
            for a in args {
                if let (k, v) = splitKV(a) {
                    switch k {
                    case "to", "toRef", "to_ref":
                        step["toRef"] = stripRefBrackets(v)
                    case "toNorm", "to_norm":
                        let (nx, ny) = try parsePair(v, label: k)
                        step["toNorm"] = [nx, ny]
                    case "toAt", "toXY", "to_xy":
                        let (x, y) = try parsePair(v, label: k)
                        step["toX"] = x
                        step["toY"] = y
                    default:
                        if try applyTargetOrCommonOption(a, into: &step) { continue }
                        throw GWebError.usage("drag: unknown option '\(k)'")
                    }
                } else {
                    if try applyTargetOrCommonOption(a, into: &step) { continue }
                    pos.append(a)
                }
            }
            if !hasTarget(step), !pos.isEmpty {
                try applyPositionalTarget(pos.removeFirst(), into: &step)
            }
            if step["toRef"] == nil && step["toNorm"] == nil && step["toX"] == nil, !pos.isEmpty {
                let dst = pos.removeFirst()
                if isRefToken(dst) {
                    step["toRef"] = stripRefBrackets(dst)
                } else if let (x, y) = try? parsePair(dst, label: "to") {
                    step["toX"] = x
                    step["toY"] = y
                } else {
                    throw GWebError.usage("drag destination must be a ref (rN), x,y, or toNorm=nx,ny")
                }
            }
            guard hasTarget(step), (step["toRef"] != nil || step["toNorm"] != nil || step["toX"] != nil) else {
                throw GWebError.usage("drag requires source and destination")
            }
            return step

        case "wait":
            var step: [String: Any] = ["do": "a.wait"]
            var pos: [String] = []
            for a in args {
                if a == "idle" || a == "--idle" { step["idle"] = true }
                else if a == "gone" || a == "--gone" { step["gone"] = true }
                else if let (k, v) = splitKV(a) {
                    switch k {
                    case "sel", "selector": step["selector"] = v
                    case "text": step["text"] = v
                    case "url": step["url"] = v
                    case "idle": step["idle"] = parseBool(v)
                    case "gone": step["gone"] = parseBool(v)
                    case "seconds", "timeout", "sec": step["seconds"] = try parseFiniteDouble(v, label: k)
                    default: throw GWebError.usage("wait: unknown option '\(k)'")
                    }
                } else {
                    pos.append(a)
                }
            }
            if step["selector"] == nil && step["text"] == nil && step["idle"] == nil && step["url"] == nil {
                if let first = pos.first {
                    if let secs = Double(first), secs.isFinite {
                        return ["do": "a.sleep", "seconds": max(0.0, min(30.0, secs))]
                    }
                    step["text"] = pos.joined(separator: " ")
                } else {
                    step["idle"] = true
                }
            }
            return step

        case "sleep":
            guard let first = args.first else { return ["do": "a.sleep", "seconds": 1.0] }
            let secs = try parseFiniteDouble(first, label: "sleep")
            return ["do": "a.sleep", "seconds": max(0.0, min(30.0, secs))]

        case "read", "diff", "snap":
            var step: [String: Any] = ["do": "a.read"]
            if verb == "diff" {
                step["diff"] = true
                step["compact"] = true
            }
            for a in args {
                if a == "all" || a == "--all" { step["filter"] = "all" }
                else if a == "diff" || a == "--diff" { step["diff"] = true }
                else if a == "compact" || a == "--compact" { step["compact"] = true }
                else if a == "viewport" || a == "--viewport" { step["viewportOnly"] = true }
                else if a == "coords" || a == "--coords" { step["coords"] = true }
                else if let (k, v) = splitKV(a) {
                    switch k {
                    case "filter": step["filter"] = v
                    case "sel", "selector": step["selector"] = v
                    case "ref": step["ref"] = stripRefBrackets(v)
                    case "max": step["max"] = try parseInt(v, label: "max", min: 1)
                    case "diff": step["diff"] = parseBool(v)
                    case "compact": step["compact"] = parseBool(v)
                    case "viewport", "viewportOnly": step["viewportOnly"] = parseBool(v)
                    case "coords": step["coords"] = parseBool(v)
                    default: throw GWebError.usage("read: unknown option '\(k)'")
                    }
                } else if isRefToken(a) {
                    step["ref"] = stripRefBrackets(a)
                }
            }
            return step

        case "find":
            var step: [String: Any] = ["do": "a.find"]
            var pos: [String] = []
            for a in args {
                if let (k, v) = splitKV(a) {
                    switch k {
                    case "query", "q": step["query"] = v
                    case "max": step["max"] = try parseInt(v, label: "max", min: 1)
                    default: pos.append(a)
                    }
                } else {
                    pos.append(a)
                }
            }
            if step["query"] == nil {
                guard !pos.isEmpty else { throw GWebError.usage("find requires a query") }
                step["query"] = pos.joined(separator: " ")
            }
            return step

        case "text", "reader":
            var step: [String: Any] = ["do": "a.text"]
            if verb == "reader" { step["mode"] = "reader" }
            for a in args {
                if a == "reader" || a == "--reader" { step["mode"] = "reader" }
                else if let (k, v) = splitKV(a) {
                    switch k {
                    case "ref": step["ref"] = stripRefBrackets(v)
                    case "max", "maxChars": step["max"] = try parseInt(v, label: k, min: 1)
                    case "mode": step["mode"] = v
                    default: throw GWebError.usage("text: unknown option '\(k)'")
                    }
                } else if isRefToken(a) {
                    step["ref"] = stripRefBrackets(a)
                }
            }
            return step

        case "js", "eval":
            guard !args.isEmpty else { throw GWebError.usage("js requires JavaScript code") }
            return ["do": "a.js", "code": args.joined(separator: " ")]

        case "shot", "screenshot", "som", "capture":
            let isCapture = (verb == "som" || verb == "capture")
            var step: [String: Any] = ["do": isCapture ? "a.capture" : "a.shot"]
            if isCapture {
                step["annotate"] = true
                step["compact"] = true
            }
            var pos: [String] = []
            for a in args {
                if a == "webp" || a == "--webp" { step["format"] = "webp" }
                else if a == "annotate" || a == "--som" { step["annotate"] = true }
                else if a == "--no-som" { step["annotate"] = false }
                else if let (k, v) = splitKV(a) {
                    switch k {
                    case "path": step["path"] = (v as NSString).expandingTildeInPath
                    case "scale": step["scale"] = try parseFiniteDouble(v, label: "scale")
                    case "quality": step["quality"] = try parseFiniteDouble(v, label: "quality")
                    case "format": step["format"] = v
                    case "maxDim", "max_dim": step["maxDim"] = try parseInt(v, label: k, min: 64)
                    case "annotate": step["annotate"] = parseBool(v)
                    case "ref": step["ref"] = stripRefBrackets(v)
                    case "sel", "selector": step["selector"] = v
                    case "regionNorm", "region_norm":
                        step["regionNorm"] = try parseQuad(v, label: k)
                    default: throw GWebError.usage("\(verb): unknown option '\(k)'")
                    }
                } else {
                    pos.append(a)
                }
            }
            if step["path"] == nil, let p = pos.first {
                step["path"] = (p as NSString).expandingTildeInPath
            }
            return step

        case "console":
            var step: [String: Any] = ["do": "a.console"]
            for a in args {
                if a == "clear" || a == "--clear" { step["clear"] = true }
                else if a == "errors" || a == "--errors" { step["onlyErrors"] = true }
                else if let (k, v) = splitKV(a) {
                    if k == "clear" { step["clear"] = parseBool(v) }
                    else if k == "pattern" { step["pattern"] = v }
                    else if k == "limit" { step["limit"] = try parseInt(v, label: "limit", min: 1) }
                }
            }
            return step

        case "net", "network":
            var step: [String: Any] = ["do": "a.network"]
            for a in args {
                if a == "clear" || a == "--clear" { step["clear"] = true }
                else if a == "failed" || a == "--failed" { step["failedOnly"] = true }
                else if let (k, v) = splitKV(a) {
                    if k == "clear" { step["clear"] = parseBool(v) }
                    else if k == "pattern" { step["pattern"] = v }
                    else if k == "limit" { step["limit"] = try parseInt(v, label: "limit", min: 1) }
                }
            }
            return step

        case "resize":
            var step: [String: Any] = ["do": "a.resize"]
            var nums: [Double] = []
            for a in args {
                if a == "mobile" || a == "--mobile" { step["mobile"] = true }
                else if a == "desktop" || a == "--desktop" { step["mobile"] = false }
                else if let (k, v) = splitKV(a) {
                    switch k {
                    case "w", "width": step["width"] = try parseFiniteDouble(v, label: k)
                    case "h", "height": step["height"] = try parseFiniteDouble(v, label: k)
                    case "mobile": step["mobile"] = parseBool(v)
                    default: throw GWebError.usage("resize: unknown option '\(k)'")
                    }
                } else if let n = Double(a), n.isFinite {
                    nums.append(n)
                }
            }
            if step["width"] == nil && nums.count >= 2 {
                step["width"] = nums[0]
                step["height"] = nums[1]
            }
            guard step["width"] != nil && step["height"] != nil else {
                throw GWebError.usage("resize requires <width> <height>")
            }
            return step

        case "dialog":
            var step: [String: Any] = ["do": "a.dialog", "accept": true]
            for a in args {
                if a == "dismiss" || a == "cancel" || a == "reject" { step["accept"] = false }
                else if a == "accept" || a == "ok" { step["accept"] = true }
                else if let (k, v) = splitKV(a) {
                    if k == "accept" { step["accept"] = parseBool(v) }
                    else if k == "text" { step["text"] = v }
                } else {
                    step["text"] = a
                }
            }
            return step

        case "upload":
            var step: [String: Any] = ["do": "a.upload"]
            var pos: [String] = []
            for a in args {
                if try applyTargetOrCommonOption(a, into: &step) { continue }
                pos.append(a)
            }
            if !hasTarget(step) {
                guard !pos.isEmpty else { throw GWebError.usage("upload requires <target> <file...>") }
                try applyPositionalTarget(pos.removeFirst(), into: &step)
            }
            guard !pos.isEmpty else { throw GWebError.usage("upload requires at least one file path") }
            step["files"] = try encodeUploadFiles(pos)
            return step

        default:
            throw GWebError.usage("unknown step verb '\(verb)'")
        }
    }

    // MARK: - Target & Value Helpers

    private static func applyTargetOrCommonOption(_ token: String, into step: inout [String: Any]) throws -> Bool {
        if token == "--no-settle" { step["settle"] = false; return true }
        if token == "--settle" { step["settle"] = true; return true }
        if token == "--exact" || token == "exact" { step["exact"] = true; return true }
        if token == "--optional" || token == "optional" {
            step["optional"] = true
            if step["waitMs"] == nil { step["waitMs"] = 0 }
            return true
        }
        guard let (k, v) = splitKV(token) else { return false }
        switch k {
        case "ref":
            step["ref"] = stripRefBrackets(v)
        case "sel", "selector":
            step["selector"] = v
        case "match", "label", "placeholder":
            step["match"] = v
        case "role":
            step["role"] = v
        case "nth":
            step["nth"] = try parseInt(v, label: "nth", min: 0)
        case "exact":
            step["exact"] = parseBool(v)
        case "waitMs", "wait_ms", "wait":
            step["waitMs"] = try parseInt(v, label: k, min: 0)
        case "norm":
            let (nx, ny) = try parsePair(v, label: "norm")
            step["norm"] = [nx, ny]
        case "at", "xy":
            let (x, y) = try parsePair(v, label: k)
            step["x"] = x
            step["y"] = y
        case "settle":
            step["settle"] = parseBool(v)
        case "optional":
            step["optional"] = parseBool(v)
            if parseBool(v) && step["waitMs"] == nil { step["waitMs"] = 0 }
        default:
            return false
        }
        return true
    }

    private static func hasTarget(_ step: [String: Any]) -> Bool {
        step["ref"] != nil || step["selector"] != nil || step["match"] != nil
            || step["norm"] != nil || (step["x"] != nil && step["y"] != nil)
    }

    static func isRefToken(_ tok: String) -> Bool {
        let s = stripRefBrackets(tok)
        guard !s.isEmpty else { return false }
        let parts = s.split(separator: ".")
        let refPart: Substring
        if parts.count == 2 {
            guard parts[0].hasPrefix("f"), parts[0].count > 1, parts[0].dropFirst().allSatisfy(\.isNumber) else {
                return false
            }
            refPart = parts[1]
        } else if parts.count == 1 {
            refPart = parts[0]
        } else {
            return false
        }
        return refPart.hasPrefix("r") && refPart.count > 1 && refPart.dropFirst().allSatisfy(\.isNumber)
    }

    static func stripRefBrackets(_ tok: String) -> String {
        var s = tok.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("[") && s.hasSuffix("]") && s.count >= 2 {
            s.removeFirst()
            s.removeLast()
        }
        return s
    }

    private static func looksLikeExplicitTarget(_ tok: String) -> Bool {
        if isRefToken(tok) { return true }
        if tok.hasPrefix("#") || tok.hasPrefix(".") || tok.hasPrefix("[") { return true }
        if (try? parsePair(tok, label: "xy")) != nil { return true }
        return false
    }

    private static func applyPositionalTarget(_ tok: String, into step: inout [String: Any]) throws {
        if isRefToken(tok) {
            step["ref"] = stripRefBrackets(tok)
        } else if let (x, y) = try? parsePair(tok, label: "xy") {
            step["x"] = x
            step["y"] = y
        } else if tok.hasPrefix("#") || tok.hasPrefix(".") || tok.hasPrefix("[") || tok.contains(">") {
            step["selector"] = tok
        } else {
            // Bare words as semantic match fallback
            step["match"] = tok
        }
    }

    static func splitKV(_ token: String) -> (String, String)? {
        guard !token.hasPrefix("-"), let eq = token.firstIndex(of: "=") else { return nil }
        let key = String(token[..<eq])
        guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return nil }
        let val = String(token[token.index(after: eq)...])
        return (key, val)
    }

    static func parseBool(_ s: String) -> Bool {
        let l = s.lowercased()
        return l == "1" || l == "true" || l == "yes" || l == "on"
    }

    static func parseFiniteDouble(_ s: String, label: String) throws -> Double {
        guard let v = Double(s), v.isFinite else {
            throw GWebError.usage("\(label) must be a finite number, got '\(s)'")
        }
        return v
    }

    static func parseInt(_ s: String, label: String, min: Int? = nil) throws -> Int {
        guard let v = Int(s) else {
            throw GWebError.usage("\(label) must be an integer, got '\(s)'")
        }
        if let min, v < min {
            throw GWebError.usage("\(label) must be >= \(min)")
        }
        return v
    }

    static func parsePair(_ s: String, label: String) throws -> (Double, Double) {
        let parts = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2,
              let a = Double(parts[0]), a.isFinite,
              let b = Double(parts[1]), b.isFinite else {
            throw GWebError.usage("\(label) must be 'x,y', got '\(s)'")
        }
        return (a, b)
    }

    static func parseQuad(_ s: String, label: String) throws -> [Double] {
        let parts = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 4 else {
            throw GWebError.usage("\(label) must be 'x0,y0,x1,y1', got '\(s)'")
        }
        var out: [Double] = []
        for p in parts {
            guard let v = Double(p), v.isFinite else {
                throw GWebError.usage("\(label) must contain 4 finite numbers, got '\(s)'")
            }
            out.append(v)
        }
        return out
    }

    static func asDouble(_ any: Any) -> Double? {
        if let d = any as? Double, d.isFinite { return d }
        if let i = any as? Int { return Double(i) }
        if let n = any as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    static func encodeUploadFiles(_ paths: [String]) throws -> [[String: Any]] {
        var totalBytes = 0
        var encoded: [[String: Any]] = []
        for raw in paths {
            let path = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: path)
            guard let data = try? Data(contentsOf: url) else {
                throw GWebError.io("cannot read upload file: \(path)")
            }
            totalBytes += data.count
            guard totalBytes <= 24_000_000 else {
                throw GWebError.usage("upload exceeds 24 MB total limit")
            }
            encoded.append([
                "name": url.lastPathComponent,
                "type": mimeType(forExtension: url.pathExtension),
                "data": data.base64EncodedString(),
            ])
        }
        return encoded
    }

    private static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "pdf": return "application/pdf"
        case "json": return "application/json"
        case "txt", "md": return "text/plain"
        case "html", "htm": return "text/html"
        case "csv": return "text/csv"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }
}
