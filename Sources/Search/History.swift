import Foundation

// Where you have been, so the field can finish the address for you. Kept in one
// small file next to the app's own settings, written a moment after a visit
// rather than on every keystroke.

struct Suggestion: Identifiable, Equatable {
    /// What you would have typed to get here: no scheme, no www.
    let key: String
    let title: String
    let url: URL
    let kind: Kind
    /// Set when this is a page you already have open somewhere.
    var tab: UUID?

    enum Kind {
        /// A page that is open right now.
        case open
        /// Somewhere you have actually been.
        case visited
        /// A bookmark you haven't opened from here yet — brought in from
        /// another browser, say.
        case bookmark
        /// One of the well-known addresses the field knows from the start.
        case known
        /// Not a place at all — words, and an engine to ask.
        case search
    }

    var id: String { key }
}

/// What was typed, taken as words. A place matches when every word turns up
/// in its title or its address, in any order — "github search" finds
/// github.com/driceroland/Search, as it would in Zen or Firefox. Case and
/// accents don't count: "urun katalogu" finds "Ürün kataloğu".
struct Words {
    /// How well a place holds the words. Every word beginning a word of its
    /// own is what was meant; one buried inside a longer word less often is.
    enum Fit {
        case inside
        case starts
    }

    /// Each word, folded, as UTF-8.
    let all: [[UInt8]]

    init(_ typed: String) {
        all = Words.lower(typed).split(whereSeparator: \.isWhitespace).map { Array($0.utf8) }
    }

    var isEmpty: Bool { all.isEmpty }

    /// Nothing but single letters. The address field takes a letter alone as
    /// the start of an address, not a word: every title has some word
    /// beginning with it.
    var isLetters: Bool { !all.contains { $0.count > 1 } }

    /// How `text` (see `fold`) holds every word, if it does. A word of one or
    /// two bytes only counts at the start of a word: "x" found inside every
    /// name with an x in it answers nothing.
    func fit(in text: [UInt8]) -> Fit? {
        var fit = Fit.starts
        for word in all {
            switch Words.find(word, in: text) {
            case nil:
                return nil
            case .starts:
                continue
            case .inside:
                guard word.count >= 3 else { return nil }
                fit = .inside
            }
        }
        return fit
    }

    /// A title or an address as `fit(in:)` reads it: lowercase, without
    /// accents, as UTF-8 — compared byte for byte, which is what keeps a
    /// key press quick over ten thousand places.
    static func fold(_ text: String) -> [UInt8] {
        // ASCII needs only case folding. Keep the full Unicode rules for
        // every other address and title, including the Turkish dotless i.
        if text.utf8.allSatisfy({ $0 < 128 }) {
            return text.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }
        }
        return Array(lower(text).utf8)
    }

    /// The dotless ı is a letter of its own rather than an accented i, so
    /// folding leaves it alone; typed on a keyboard without it, it is an i.
    private static func lower(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "ı", with: "i")
    }

    /// Whether `word` begins a word of `text`, is only inside one, or isn't
    /// there at all.
    private static func find(_ word: [UInt8], in text: [UInt8]) -> Fit? {
        text.withUnsafeBytes { hay in
            word.withUnsafeBytes { needle in
                guard let base = hay.baseAddress, let sought = needle.baseAddress else { return nil }
                var found: Fit?
                var from = 0
                while from < hay.count,
                      let hit = memmem(base + from, hay.count - from, sought, needle.count) {
                    let at = base.distance(to: UnsafeRawPointer(hit))
                    if at == 0 || !isWordByte(hay[at - 1]) { return .starts }
                    found = .inside
                    from = at + 1
                }
                return found
            }
        }
    }

    /// A byte of a letter or a digit. Past ASCII every byte counts as one:
    /// folding lowers only what it can to ASCII, and what it leaves — ß, a
    /// Cyrillic or a Chinese word — is letters far more often than a dash.
    private static func isWordByte(_ byte: UInt8) -> Bool {
        byte >= 0x80 || (0x30...0x39).contains(byte) || (0x61...0x7A).contains(byte)
    }
}

private struct Visit: Codable {
    var url: String
    var key: String
    var title: String
    var count: Int
    var last: Date
}

@MainActor
final class History: ObservableObject {
    private var visits: [String: Visit] = [:] {
        didSet {
            recentCache = nil
            timeline = nil
            objectWillChange.send()
        }
    }
    /// The last few places, as the History menu lists them. The menu bar is
    /// drawn again whenever anything in the window changes — every key typed
    /// into the address field included — and sorting the whole history for
    /// it each time cost more than everything else a key press does.
    private var recentCache: [Trace]?
    /// Built only when the full list is requested. Searching it keeps
    /// the same order and reuses the parsed addresses across keystrokes.
    private var timeline: [Trace]?
    /// Each place's address and title, folded for `Words`, kept between key
    /// presses rather than folded again for every place on every key. Checked
    /// against the title it was made from, the one part of a place that
    /// changes.
    private var folded: [String: (title: String, text: [UInt8])] = [:]
    private var saving = false

    private let file: URL?

    init(file: URL? = Store.file("history.json")) {
        self.file = file
        load()
    }

    // MARK: - which place

    /// What a page is kept under: its address without the scheme, the www or
    /// the #, but with its query — youtube.com/watch?v=… is a different video
    /// for every v, and google.com/search?q=… a different search for every q.
    /// The query keeps its case, as its values do. Only the parameters that
    /// say how you got there are dropped, so a link from a newsletter is the
    /// same place as the page itself.
    static func key(for url: URL) -> String {
        let place = Address.pretty(url).lowercased()
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems
        else { return place }
        let query = items
            .filter { !History.isTrail($0.name) }
            .map { item in item.value.map { item.name + "=" + $0 } ?? item.name }
            .joined(separator: "&")
        guard !query.isEmpty else { return place }
        // github.com/?tab=x, not github.com?tab=x: a key without a slash is
        // a site's front door, and this is a page of it.
        return (place.contains("/") ? place : place + "/") + "?" + query
    }

    /// Campaign and click tags, added by whoever sent the link.
    private static func isTrail(_ name: String) -> Bool {
        let name = name.lowercased()
        return name.hasPrefix("utm_") || trails.contains(name)
    }

    private static let trails: Set<String> = [
        "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid",
        "mc_cid", "mc_eid", "igshid", "yclid", "_ga", "_gl",
    ]

    // MARK: - writing

    func record(_ url: URL, title: String) {
        guard url.scheme == "http" || url.scheme == "https" else { return }
        let key = History.key(for: url)
        guard !key.isEmpty else { return }

        // Reading a deep page is also, in the way that matters here, another
        // visit to the site. Without this, typing three letters offers the
        // article you happened to open last week rather than the front page —
        // and nobody types a domain meaning to land halfway down it.
        if let host = url.host(), key.contains("/") {
            let root = (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host).lowercased()
            var home = visits[root] ?? Visit(
                url: "https://" + root + "/", key: root, title: "", count: 0, last: Date()
            )
            home.count += 1
            home.last = Date()
            visits[root] = home
        }

        if var seen = visits[key] {
            seen.count += 1
            seen.last = Date()
            seen.url = url.absoluteString
            if !title.isEmpty { seen.title = title }
            visits[key] = seen
        } else {
            visits[key] = Visit(
                url: url.absoluteString,
                key: key,
                title: title,
                count: 1,
                last: Date()
            )
        }
        save()
    }

    /// Somewhere another browser has been. Counted as it was counted there,
    /// so a site visited daily for a year outranks one seen once — the day
    /// you switch, the field already knows you.
    func take(_ url: URL, title: String, count: Int, last: Date) {
        guard url.scheme == "http" || url.scheme == "https" else { return }
        let key = History.key(for: url)
        guard !key.isEmpty else { return }
        if var seen = visits[key] {
            seen.count += count
            if last > seen.last { seen.last = last }
            if seen.title.isEmpty { seen.title = title }
            visits[key] = seen
        } else {
            visits[key] = Visit(url: url.absoluteString, key: key, title: title, count: count, last: last)
        }
    }

    /// After a batch of `take`s.
    func settle() { save() }

    /// A page's title usually lands a beat after the page does.
    func retitle(_ url: URL, _ title: String) {
        let key = History.key(for: url)
        guard !title.isEmpty, var seen = visits[key], seen.title != title else { return }
        seen.title = title
        visits[key] = seen
        save()
    }

    /// Clear History. Written before this returns, not a moment later: a
    /// history cleared and the app quit in the same breath came back whole
    /// at the next launch, the file never having heard of it.
    func forget() {
        visits = [:]
        folded = [:]
        write(now: true)
    }

    /// Everywhere you have been, newest first, for the window that shows it.
    struct Trace: Identifiable, Equatable {
        let key: String
        let title: String
        let url: URL
        let last: Date
        let count: Int

        var id: String { key }
    }

    // Deep visits also credit the host. Its untitled credit is not a
    // second page in either the menu or the history panel.
    private func trace(_ visit: Visit) -> Trace? {
        guard !visit.title.isEmpty || visit.key.contains("/"),
              let url = URL(string: visit.url) else { return nil }
        return Trace(key: visit.key, title: visit.title, url: url, last: visit.last, count: visit.count)
    }

    func everything(matching typed: String = "") -> [Trace] {
        let rows: [Trace]
        if let timeline {
            rows = timeline
        } else {
            rows = visits.values.compactMap(trace).sorted { $0.last > $1.last }
            timeline = rows
        }
        let words = Words(typed)
        guard !words.isEmpty else { return rows }
        return rows.filter { words.fit(in: text($0.key, $0.title)) != nil }
    }

    /// One place taken off the list. Coalesced like a visit: an extension
    /// clearing history forgets one place at a time, thousands in a row, and
    /// a write each sorted the whole history on the main thread every time.
    /// A quit meanwhile still writes it (see `flush`).
    func forget(_ key: String) {
        visits[key] = nil
        folded[key] = nil
        save()
    }

    /// The last eight places, newest first; worked out again only once the
    /// history has changed.
    func recent() -> [Trace] {
        if let recentCache { return recentCache }
        if let timeline {
            let pages = Array(timeline.prefix(8))
            recentCache = pages
            return pages
        }
        var newest: [Trace] = []
        for visit in visits.values {
            if newest.count == 8, visit.last <= newest[7].last { continue }
            guard let page = trace(visit) else { continue }
            let slot = newest.firstIndex { $0.last < page.last } ?? newest.count
            newest.insert(page, at: slot)
            if newest.count > 8 { newest.removeLast() }
        }
        recentCache = newest
        return newest
    }

    // MARK: - reading

    /// Best matches first. A place you have been always beats a place the app
    /// merely knows the name of, and among places you have been, one you go to
    /// often and recently beats one you saw once in March. A bookmark is a
    /// place kept on purpose: a step ahead of one that matches as well, and
    /// offered even before it has been visited from here.
    func suggestions(for typed: String, limit: Int = 5, bookmarks kept: Bookmarks.Places = [:]) -> [Suggestion] {
        let needle = strip(typed)
        // An empty field proposes nothing. A list of guesses in front of
        // someone who has not yet said what they want is noise, and it is in
        // the way of the one thing they came here to do.
        guard !needle.isEmpty, limit > 0 else { return [] }

        let words = Words(needle)
        let now = Date()
        let ascii = needle.utf8.allSatisfy { $0 < 128 } ? Array(needle.utf8) : nil
        // The field shows only a handful of places. Keep that many in
        // order and parse a URL only if it can enter the list. Equal scores
        // prefer shorter keys, then the original traversal order.
        var best: [(place: Suggestion, score: Double)] = []
        func offer(_ key: String, _ title: String, _ kind: Suggestion.Kind,
                   _ score: Double, _ address: @autoclosure () -> URL?) {
            var slot = best.count
            while slot > 0 {
                let previous = best[slot - 1]
                guard score > previous.score ||
                    (score == previous.score && key.count < previous.place.key.count) else { break }
                slot -= 1
            }
            guard slot < limit, let url = address(),
                  kind != .visited || !Engine.isResults(url) else { return }
            if best.count == limit { best.removeLast() }
            best.insert((Suggestion(key: key, title: title, url: url, kind: kind), score), at: slot)
        }

        for visit in visits.values {
            guard let rank = rank(visit.key, visit.title, needle, words, ascii) else { continue }
            let score = rank + 4 + standing(visit, now: now) + (kept[visit.key] == nil ? 0 : 1)
            offer(visit.key, visit.title, .visited, score, URL(string: visit.url))
        }

        for (key, bookmark) in kept where visits[key] == nil {
            guard let rank = rank(key, bookmark.title, needle, words, ascii) else { continue }
            offer(key, bookmark.title, .bookmark, rank + 5, bookmark.url)
        }

        // Only where memory has nothing to offer.
        for (key, title) in History.known where visits[key] == nil && kept[key] == nil {
            guard let rank = rank(key, title, needle, words, ascii) else { continue }
            offer(key, title, .known, rank, URL(string: "https://" + key))
        }
        return best.map(\.place)
    }

    /// What the field should draw greyed out after the caret: the rest of the
    /// best match, or nothing if it doesn't carry on from what was typed.
    func completion(for typed: String, among options: [Suggestion]) -> String? {
        let lower = typed.lowercased()
        guard !lower.isEmpty, lower.count >= 2 else { return nil }
        guard let hit = options.first(where: { $0.key.hasPrefix(lower) }) else { return nil }
        let rest = String(hit.key.dropFirst(lower.count))
        return rest.isEmpty ? nil : rest
    }

    /// How much a place is yours: frecency, plus a preference for a front
    /// door over a room inside it — a bare domain is what a bare domain typed
    /// into a field means. Counted in orders of magnitude, so a site opened
    /// four thousand times sits ahead of one opened forty without drowning
    /// how well each matches what was typed.
    private func standing(_ visit: Visit, now: Date) -> Double {
        log1p(Self.frecency(visit, now: now)) + (visit.key.contains("/") ? 0 : 1.5)
    }

    /// Where the match falls decides most of the ordering: the start of the
    /// host is what people mean when they type an address. Then the words,
    /// in any order, beginning words of the title or the address; then the
    /// middle of a host; a word buried inside a longer one last. "blog" can
    /// find six articles from three sites this way, but only below every
    /// site called blog-something.
    private func rank(_ key: String, _ title: String, _ needle: String, _ words: Words,
                      _ ascii: [UInt8]?) -> Double? {
        if key.hasPrefix(needle) { return 6 }
        let host = Self.hostMatch(key, needle, ascii)
        if host == .afterDot { return 3 }
        let fit = words.isLetters ? nil : words.fit(in: text(key, title))
        if fit == .starts { return 2.5 }
        if host == .inside { return 2 }
        return fit == .inside ? 1 : nil
    }

    private enum HostMatch { case afterDot, inside, absent }

    /// The key is already lowercase. ASCII hosts can be read in place,
    /// without walking Swift characters twice per history entry. Preserve
    /// canonical equivalence for international names and queries.
    private static func hostMatch(_ key: String, _ needle: String, _ ascii: [UInt8]?) -> HostMatch {
        if let ascii,
           let result = key.utf8.withContiguousStorageIfAvailable({ asciiHost($0, needle: ascii) }),
           let match = result {
            return match
        }
        let host = key.prefix { $0 != "/" }
        if let dot = host.firstIndex(of: "."), host[host.index(after: dot)...].hasPrefix(needle) {
            return .afterDot
        }
        return needle.count >= 2 && host.contains(needle) ? .inside : .absent
    }

    private static func asciiHost(_ bytes: UnsafeBufferPointer<UInt8>, needle: [UInt8]) -> HostMatch? {
        var end = 0
        var dot: Int?
        while end < bytes.count && bytes[end] != 0x2F {
            let byte = bytes[end]
            guard byte < 128 else { return nil }
            if byte == 0x2E && dot == nil { dot = end }
            end += 1
        }
        if let dot, bytes[(dot + 1)..<end].starts(with: needle) { return .afterDot }
        // A single letter may start a name, but never matches inside it.
        guard needle.count >= 2, needle.count <= end, let start = bytes.baseAddress else { return .absent }
        return needle.withUnsafeBytes { query -> HostMatch in
            guard let base = query.baseAddress else { return .absent }
            return memmem(start, end, base, query.count) == nil ? .absent : .inside
        }
    }

    /// A place's address and title, folded for `Words`. The address is read
    /// with its percent escapes undone, so a word in a path matches as typed.
    private func text(_ key: String, _ title: String) -> [UInt8] {
        if let made = folded[key], made.title == title { return made.text }
        let text = Words.fold((key.removingPercentEncoding ?? key) + " " + title)
        folded[key] = (title, text)
        return text
    }

    /// Often, and lately. A month-old visit counts for about a third of a
    /// fresh one, which is roughly how long a habit takes to stop being one.
    private nonisolated static func frecency(_ visit: Visit, now: Date) -> Double {
        let days = max(0, now.timeIntervalSince(visit.last) / 86_400)
        return Double(visit.count) * exp(-days / 30)
    }

    private func strip(_ typed: String) -> String {
        var text = typed.trimmingCharacters(in: .whitespaces).lowercased()
        for scheme in ["https://", "http://"] where text.hasPrefix(scheme) {
            text = String(text.dropFirst(scheme.count))
        }
        if text.hasPrefix("www.") { text = String(text.dropFirst(4)) }
        return text
    }

    // MARK: - the file

    private func load() {
        guard let file, let data = try? Data(contentsOf: file) else { return }
        guard let list = try? JSONDecoder().decode([Visit].self, from: data) else {
            Store.quarantine(file)
            return
        }
        // Keys written by an older Search can meet under the new rule:
        // they are merged, never trusted to be unique.
        var rekeyed = false
        let entries = list.map { saved in
            var visit = saved
            // Never a front door: its count is the whole site's, and it stays
            // the site's whichever address it last went to. 1.0.3 moved one
            // last seen with a query under it (google.com?pli=1); it goes back.
            if !visit.key.contains("/") {
                let door = String(visit.key.prefix { $0 != "?" })
                if door != visit.key {
                    visit.key = door
                    rekeyed = true
                }
                return (visit.key, visit)
            }
            guard let url = URL(string: visit.url) else { return (visit.key, visit) }
            let key = History.key(for: url)
            if key != visit.key {
                // Kept before the query counted, every video of a site or
                // every search was one place, counting the visits of them all.
                // Its address is the last of them, and it keeps one visit:
                // the rest can't be told apart any more.
                if key.contains("?"), !visit.key.contains("?") { visit.count = 1 }
                visit.key = key
                rekeyed = true
            }
            return (visit.key, visit)
        }
        visits = Dictionary(entries, uniquingKeysWith: { a, b in
            var newer = a.last >= b.last ? a : b
            newer.count = a.count + b.count
            return newer
        })
        if rekeyed { save() }
    }

    /// One write at a time, in the order they were asked for. On a queue that
    /// runs several at once, an older list still being encoded could reach
    /// the file after a newer one — after the empty one Clear History had
    /// just written, putting back what was cleared.
    private static let disk = DispatchQueue(label: "com.officecommun.search.history", qos: .utility)

    /// Coalesced: a busy minute of browsing writes the file once, not thirty
    /// times, and never on the main thread.
    private func save() {
        guard !saving else { return }
        saving = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            // Already written, by a quit or by something forgotten meanwhile.
            guard let self, saving else { return }
            write()
        }
    }

    /// The history as it stands, to its file. `now` writes before returning
    /// — behind whatever write is already on its way, so it is the one the
    /// file is left with — for what can't be left to a queue: a history just
    /// cleared, and the app quitting.
    private func write(now: Bool = false) {
        saving = false
        guard let file else { return }
        let moment = Date()
        // Capture the copy-on-write snapshot here. The serial writer owns
        // the work of trimming it, including for a final synchronous flush.
        let snapshot = visits
        let folder = file.deletingLastPathComponent()
        let put: @Sendable () -> Void = {
            let limit = 10_000
            let list: [Visit]
            if snapshot.count <= limit {
                list = Array(snapshot.values)
            } else {
                // Score once per entry. Keep the original order on ties.
                list = snapshot.values.map { ($0, Self.frecency($0, now: moment)) }
                    .sorted { $0.1 > $1.1 }
                    .prefix(limit)
                    .map { $0.0 }
            }
            guard let data = try? JSONEncoder().encode(list) else { return }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        if now { History.disk.sync(execute: put) } else { History.disk.async(execute: put) }
    }

    /// The app is quitting. Quitting doesn't wait for a timer or for a
    /// queue: the page visited a second ago, and anything forgotten since,
    /// reach the file here or not at all (see Session.write).
    func flush() {
        if saving { write(now: true) } else { History.disk.sync {} }
    }

    /// Somewhere to start on the first day, before there is any history to go
    /// on. Ranked below anything actually visited, and dropped from the list
    /// the moment you have been there yourself.
    private static let known: [(String, String)] = [
        ("google.com", "Google"), ("mail.google.com", "Gmail"),
        ("drive.google.com", "Google Drive"), ("calendar.google.com", "Google Calendar"),
        ("maps.google.com", "Google Maps"), ("youtube.com", "YouTube"),
        ("github.com", "GitHub"), ("figma.com", "Figma"), ("vercel.com", "Vercel"),
        ("notion.so", "Notion"), ("linear.app", "Linear"), ("slack.com", "Slack"),
        ("discord.com", "Discord"), ("x.com", "X"), ("linkedin.com", "LinkedIn"),
        ("instagram.com", "Instagram"), ("reddit.com", "Reddit"),
        ("news.ycombinator.com", "Hacker News"), ("stackoverflow.com", "Stack Overflow"),
        ("claude.ai", "Claude"), ("chatgpt.com", "ChatGPT"),
        ("dribbble.com", "Dribbble"), ("behance.net", "Behance"),
        ("awwwards.com", "Awwwards"), ("mobbin.com", "Mobbin"),
        ("siteinspire.com", "SiteInspire"), ("are.na", "Are.na"),
        ("pinterest.com", "Pinterest"), ("framer.com", "Framer"),
        ("webflow.com", "Webflow"), ("developer.apple.com", "Apple Developer"),
        ("swift.org", "Swift"), ("npmjs.com", "npm"), ("supabase.com", "Supabase"),
        ("stripe.com", "Stripe"), ("shopify.com", "Shopify"),
        ("cloudflare.com", "Cloudflare"), ("netlify.com", "Netlify"),
        ("apple.com", "Apple"), ("spotify.com", "Spotify"), ("netflix.com", "Netflix"),
        ("wikipedia.org", "Wikipedia"), ("deepl.com", "DeepL"), ("loom.com", "Loom"),
        ("amazon.fr", "Amazon"), ("leboncoin.fr", "leboncoin"), ("lemonde.fr", "Le Monde"),
    ]
}
