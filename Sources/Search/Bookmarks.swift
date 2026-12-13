import AppKit
import SwiftUI

// Bookmarks: folders and sites, kept in a small file.
//
// Save in one beat, find in one glance, file only when you want to.
// The same monochrome tokens, corners and springs as Settings, History and
// Downloads — one quiet system across the button, its popover, the saved
// capsule, the bookmarks bar and the full manager.

struct Bookmark: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    /// Nil for a folder.
    var url: String?
    var children: [Bookmark]?
    /// When it was kept, for Recently Saved; nil on imports and older files.
    var addedAt: Date? = nil

    var isFolder: Bool { url == nil }

    var host: String? {
        url.flatMap { URL(string: $0)?.host()?.lowercased() }
    }

    var prettyURL: String {
        guard let text = url else { return "" }
        if let parsed = URL(string: text) { return Address.pretty(parsed) }
        return text
    }

    static func site(_ title: String, _ url: URL) -> Bookmark {
        Bookmark(
            title: title.isEmpty ? Address.pretty(url) : title,
            url: url.absoluteString,
            children: nil,
            addedAt: Date()
        )
    }

    static func folder(_ title: String, _ children: [Bookmark]) -> Bookmark {
        Bookmark(title: title, url: nil, children: children, addedAt: nil)
    }
}

@MainActor
final class Bookmarks: ObservableObject {
    @Published private(set) var roots: [Bookmark] = [] {
        didSet {
            cachedPlaces = nil
            cachedFolders = nil
            cachedCount = nil
        }
    }

    private let file: URL?

    init(file: URL? = Store.file("bookmarks.json")) {
        self.file = file
        load()
    }

    /// Where a bookmark sits in the tree.
    struct Location: Equatable {
        let node: Bookmark
        let parent: Bookmark?
    }

    /// What was just taken out, so Undo puts it straight back where it was.
    struct Removed: Equatable {
        let node: Bookmark
        let parentID: Bookmark.ID?
        let index: Int
    }

    /// A site flattened out with the folder that holds it, for search and
    /// the manager's smart views.
    struct SiteMatch: Identifiable, Hashable {
        let node: Bookmark
        let folderName: String?
        let folderID: Bookmark.ID?

        var id: Bookmark.ID { node.id }
    }

    /// Folded title + address cache so searching thousands of imported
    /// bookmarks stays instant on every keystroke.
    private var folded: [Bookmark.ID: (title: String, url: String, folder: String, text: [UInt8])] = [:]

    var isEmpty: Bool { roots.isEmpty }

    /// How many sites, folders included.
    private var cachedCount: Int?
    var count: Int {
        if let cachedCount { return cachedCount }
        let total = Self.count(roots)
        cachedCount = total
        return total
    }

    static func count(_ nodes: [Bookmark]) -> Int {
        nodes.reduce(0) { $0 + ($1.isFolder ? count($1.children ?? []) : 1) }
    }

    /// Every site in the list, in order, folders opened.
    static func urls(_ nodes: [Bookmark]) -> [URL] {
        nodes.flatMap { node -> [URL] in
            if node.isFolder { return urls(node.children ?? []) }
            return node.url.flatMap(URL.init(string:)).map { [$0] } ?? []
        }
    }

    typealias Places = [String: (title: String, url: URL)]
    private var cachedPlaces: Places?

    /// Build once on demand after an edit or import. Walk in display
    /// order so the first bookmark for a page supplies its title.
    var suggestionPlaces: Places {
        if let cachedPlaces { return cachedPlaces }
        let places = Self.index(roots)
        cachedPlaces = places
        return places
    }

    static func index(_ roots: [Bookmark]) -> Places {
        var places: Places = [:]
        func visit(_ nodes: [Bookmark]) {
            for node in nodes {
                if let raw = node.url {
                    guard let url = URL(string: raw) else { continue }
                    let key = History.key(for: url)
                    if places[key] == nil { places[key] = (node.title, url) }
                } else if let children = node.children {
                    visit(children)
                }
            }
        }
        visit(roots)
        return places
    }

    /// Every folder in the tree, each with how deep it sits — for "move to
    /// folder" lists, where a folder three deep should look like it.
    typealias Folder = (node: Bookmark, depth: Int)
    private var cachedFolders: [Folder]?

    var folders: [Folder] {
        if let cachedFolders { return cachedFolders }
        var result: [Folder] = []
        func collect(_ nodes: [Bookmark], depth: Int) {
            for node in nodes where node.isFolder {
                result.append((node, depth))
                if let children = node.children { collect(children, depth: depth + 1) }
            }
        }
        collect(roots, depth: 0)
        cachedFolders = result
        return result
    }

    func destinations(for node: Bookmark) -> [Folder] {
        let all = folders
        // Sites can go anywhere. A folder and its descendants occupy
        // one continuous stretch of the depth-first list.
        guard node.isFolder, let start = all.firstIndex(where: { $0.node.id == node.id })
        else { return all }
        let end = all[(start + 1)...].firstIndex { $0.depth <= all[start].depth } ?? all.endIndex
        return Array(all[..<start] + all[end...])
    }

    // MARK: - reading

    func find(id: Bookmark.ID) -> Location? {
        func walk(_ nodes: [Bookmark], parent: Bookmark?) -> Location? {
            for node in nodes {
                if node.id == id { return Location(node: node, parent: parent) }
                if let kids = node.children, let hit = walk(kids, parent: node) { return hit }
            }
            return nil
        }
        return walk(roots, parent: nil)
    }

    /// Matches the exact address first, then the normalized place key so
    /// trailing slashes or tracking tags still recognise a saved page.
    func find(url: URL) -> Location? {
        let exact = url.absoluteString
        func walkExact(_ nodes: [Bookmark], parent: Bookmark?) -> Location? {
            for node in nodes {
                if node.url == exact { return Location(node: node, parent: parent) }
                if let kids = node.children, let hit = walkExact(kids, parent: node) { return hit }
            }
            return nil
        }
        if let hit = walkExact(roots, parent: nil) { return hit }
        let wanted = History.key(for: url)
        func walkKey(_ nodes: [Bookmark], parent: Bookmark?) -> Location? {
            for node in nodes {
                if let text = node.url, let parsed = URL(string: text), History.key(for: parsed) == wanted {
                    return Location(node: node, parent: parent)
                }
                if let kids = node.children, let hit = walkKey(kids, parent: node) { return hit }
            }
            return nil
        }
        return walkKey(roots, parent: nil)
    }

    func contains(_ url: URL) -> Bool { find(url: url) != nil }

    func folder(with id: Bookmark.ID) -> Bookmark? {
        guard let hit = find(id: id), hit.node.isFolder else { return nil }
        return hit.node
    }

    func children(of folderID: Bookmark.ID?) -> [Bookmark] {
        guard let folderID else { return roots }
        return folder(with: folderID)?.children ?? []
    }

    /// Ancestor folder IDs leading to `folderID` (including `folderID`), so
    /// the popover can drill straight to wherever a bookmark lives.
    func path(to folderID: Bookmark.ID) -> [Bookmark.ID] {
        func walk(_ nodes: [Bookmark], trail: [Bookmark.ID]) -> [Bookmark.ID]? {
            for node in nodes where node.isFolder {
                let next = trail + [node.id]
                if node.id == folderID { return next }
                if let kids = node.children, let hit = walk(kids, trail: next) { return hit }
            }
            return nil
        }
        return walk(roots, trail: []) ?? []
    }

    func allSites(in folderID: Bookmark.ID? = nil) -> [SiteMatch] {
        func collect(_ nodes: [Bookmark], folderName: String?, folderID: Bookmark.ID?) -> [SiteMatch] {
            nodes.flatMap { node -> [SiteMatch] in
                if node.isFolder {
                    return collect(node.children ?? [], folderName: node.title, folderID: node.id)
                }
                return [SiteMatch(node: node, folderName: folderName, folderID: folderID)]
            }
        }
        if let folderID, let folder = folder(with: folderID) {
            return collect(folder.children ?? [], folderName: folder.title, folderID: folder.id)
        }
        return collect(roots, folderName: nil, folderID: nil)
    }

    /// Newest saves first. Bookmarks kept before timestamps existed sit in
    /// reverse list order behind timed ones so Recently Saved is always useful.
    func recentSites(limit: Int = 24) -> [SiteMatch] {
        let indexed = allSites().enumerated().map { ($0.offset, $0.element) }
        return indexed
            .sorted { a, b in
                switch (a.1.node.addedAt, b.1.node.addedAt) {
                case let (da?, db?): return da != db ? da > db : a.0 > b.0
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return a.0 > b.0
                }
            }
            .prefix(limit)
            .map(\.1)
    }

    func search(_ query: String, inside folderID: Bookmark.ID? = nil) -> [SiteMatch] {
        let words = Words(query)
        let pool = allSites(in: folderID)
        guard !words.isEmpty else { return pool }
        return pool.filter { match in
            words.fit(in: foldedText(for: match)) != nil
        }
    }

    private func foldedText(for match: SiteMatch) -> [UInt8] {
        let node = match.node
        let url = node.url ?? ""
        let folder = match.folderName ?? ""
        if let cached = folded[node.id], cached.title == node.title, cached.url == url, cached.folder == folder {
            return cached.text
        }
        let raw = node.title + " " + node.prettyURL + " " + folder
        let bytes = Words.fold(raw)
        folded[node.id] = (node.title, url, folder, bytes)
        return bytes
    }

    // MARK: - changing

    /// Saves a page immediately — into `folderID` or at the top level.
    /// Returns the created bookmark, or nil if the page is already kept.
    @discardableResult
    func add(_ url: URL, title: String, into folderID: Bookmark.ID? = nil, at index: Int? = nil) -> Bookmark? {
        guard !contains(url) else { return nil }
        let made = Bookmark.site(title, url)
        insert(made, into: folderID, at: index)
        return made
    }

    /// Creates a new folder in `folderID` (or at the top level).
    @discardableResult
    func addFolder(_ title: String, into folderID: Bookmark.ID? = nil, at index: Int? = nil) -> Bookmark {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let made = Bookmark.folder(clean.isEmpty ? "New Folder" : clean, [])
        insert(made, into: folderID, at: index)
        return made
    }

    @discardableResult
    func remove(_ id: Bookmark.ID) -> Removed? {
        var working = roots
        guard let detached = Bookmarks.detachWithOrigin(id, from: &working, parentID: nil) else { return nil }
        roots = working
        folded[id] = nil
        save()
        return detached
    }

    /// Puts a removed bookmark or folder back where it lived (or at the top
    /// level if its old folder is gone).
    func restore(_ removed: Removed) {
        insert(removed.node, into: removed.parentID, at: removed.index)
    }

    /// Moves a bookmark or whole folder into `folderID` (or top level when nil),
    /// optionally at a specific sibling index for drag-to-reorder. Refuses to
    /// loop a folder into its own descendants.
    func move(_ id: Bookmark.ID, into folderID: Bookmark.ID?, at index: Int? = nil) {
        guard id != folderID else { return }
        var working = roots
        guard let origin = Bookmarks.detachWithOrigin(id, from: &working, parentID: nil) else { return }
        var adjustedIndex = index
        if let wanted = index, origin.parentID == folderID, origin.index < wanted {
            adjustedIndex = max(0, wanted - 1)
        }
        if let folderID {
            guard !Bookmarks.holds(folderID, origin.node) else { return }
            guard Bookmarks.insert(origin.node, into: folderID, at: adjustedIndex, nodes: &working) else { return }
        } else {
            if let at = adjustedIndex {
                working.insert(origin.node, at: min(max(0, at), working.count))
            } else {
                working.append(origin.node)
            }
        }
        roots = working
        save()
    }

    private static func detachWithOrigin(_ id: Bookmark.ID, from nodes: inout [Bookmark], parentID: Bookmark.ID?) -> Removed? {
        for i in nodes.indices {
            if nodes[i].id == id {
                let node = nodes.remove(at: i)
                return Removed(node: node, parentID: parentID, index: i)
            }
            guard nodes[i].children != nil else { continue }
            var kids = nodes[i].children!
            if let found = detachWithOrigin(id, from: &kids, parentID: nodes[i].id) {
                nodes[i].children = kids
                return found
            }
        }
        return nil
    }

    @discardableResult
    private static func insert(_ node: Bookmark, into id: Bookmark.ID, at index: Int?, nodes: inout [Bookmark]) -> Bool {
        for i in nodes.indices {
            if nodes[i].id == id, nodes[i].isFolder {
                var kids = nodes[i].children ?? []
                if let at = index {
                    kids.insert(node, at: min(max(0, at), kids.count))
                } else {
                    kids.append(node)
                }
                nodes[i].children = kids
                return true
            }
            guard nodes[i].children != nil else { continue }
            var kids = nodes[i].children!
            if insert(node, into: id, at: index, nodes: &kids) {
                nodes[i].children = kids
                return true
            }
        }
        return false
    }

    /// `id` is `node` itself, or somewhere inside it — keeps a folder out of
    /// its own move targets.
    static func holds(_ id: Bookmark.ID, _ node: Bookmark) -> Bool {
        node.id == id || (node.children ?? []).contains { holds(id, $0) }
    }

    /// Another browser's, kept apart in a folder of that browser's name
    /// unless there was nothing here yet.
    func take(_ nodes: [Bookmark], from name: String) {
        guard !nodes.isEmpty else { return }
        if roots.isEmpty {
            roots = nodes
        } else {
            roots.removeAll { $0.isFolder && $0.title == name }
            roots.append(.folder(name, nodes))
        }
        folded = [:]
        save()
    }

    // MARK: - extensions & shared edits

    /// A page or a folder filed under `parent`, or at the top level for nil
    /// or a folder that isn't there. What chrome.bookmarks.create also uses.
    @discardableResult
    func insert(_ node: Bookmark, into parent: Bookmark.ID?, at index: Int? = nil) -> Bookmark {
        if let parent {
            var nodes = roots
            if Bookmarks.insert(node, into: parent, at: index, nodes: &nodes) {
                roots = nodes
                save()
                return node
            }
        }
        if let at = index {
            roots.insert(node, at: min(max(0, at), roots.count))
        } else {
            roots.append(node)
        }
        save()
        return node
    }

    /// A new title or address for one that is kept. chrome.bookmarks.update.
    func update(_ id: Bookmark.ID, title: String?, url: String?) {
        func walk(_ nodes: inout [Bookmark]) -> Bool {
            for i in nodes.indices {
                if nodes[i].id == id {
                    if let title {
                        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty { nodes[i].title = clean }
                    }
                    if let url, !nodes[i].isFolder {
                        let clean = url.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty { nodes[i].url = clean }
                    }
                    return true
                }
                guard var kids = nodes[i].children else { continue }
                if walk(&kids) {
                    nodes[i].children = kids
                    return true
                }
            }
            return false
        }
        var nodes = roots
        if walk(&nodes) {
            roots = nodes
            folded[id] = nil
            save()
        }
    }

    // MARK: - the file

    private func load() {
        guard let file, let data = try? Data(contentsOf: file) else { return }
        guard let list = try? JSONDecoder().decode([Bookmark].self, from: data) else {
            Store.quarantine(file)
            return
        }
        roots = list
    }

    private func save() {
        guard let file else { return }
        let snapshot = roots
        DispatchQueue.global(qos: .utility).async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }
}

// MARK: - living bookmark door

/// The bookmarks door in both the top strip and the sidebar foot.
/// Reflects whether the page on screen is saved, pulses gently when a page is
/// saved, and opens the drill-down popover anchored to itself.
struct BookmarkDoor: View {
    @ObservedObject var browser: Browser
    @ObservedObject var bookmarks: Bookmarks
    var edge: Edge = .bottom

    var body: some View {
        if let tab = browser.active {
            Watch(browser: browser, bookmarks: bookmarks, tab: tab, edge: edge)
        } else {
            Face(browser: browser, bookmarks: bookmarks, saved: nil, edge: edge)
        }
    }

    /// Watches the live tab's own address so navigating inside a tab updates
    /// the door immediately without waiting for a tab switch.
    private struct Watch: View {
        @ObservedObject var browser: Browser
        @ObservedObject var bookmarks: Bookmarks
        @ObservedObject var tab: Tab
        let edge: Edge

        var body: some View {
            let location = tab.isBlank ? nil : tab.address.flatMap { bookmarks.find(url: $0) }
            Face(browser: browser, bookmarks: bookmarks, saved: location, edge: edge)
        }
    }

    private struct Face: View {
        @ObservedObject var browser: Browser
        @ObservedObject var bookmarks: Bookmarks
        let saved: Bookmarks.Location?
        let edge: Edge

        @State private var hovering = false
        @State private var pulsing = false
        @Environment(\.accessibilityReduceMotion) private var still

        private var isSaved: Bool { saved != nil }

        private var helpText: String {
            if let saved {
                let place = saved.parent?.title ?? "Bookmarks"
                return "Bookmarked in \(place)"
            }
            return "Bookmarks"
        }

        var body: some View {
            Button {
                browser.dismissBookmarkNotice()
                browser.bookmarksOpen.toggle()
            } label: {
                Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(browser.bookmarksOpen || isSaved ? Palette.ink : (hovering ? Palette.ink.opacity(0.7) : Palette.muted))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(browser.bookmarksOpen ? Palette.wash : (hovering ? Palette.hover : .clear))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .scaleEffect(pulsing ? 1.15 : 1)
            .onHover { hovering = $0 }
            .help(helpText)
            .animation(Motion.quick, value: hovering)
            .animation(Motion.quick, value: browser.bookmarksOpen)
            .animation(Motion.quick, value: isSaved)
            .onChange(of: browser.bookmarkPulse) { _, _ in bump() }
            .popover(isPresented: $browser.bookmarksOpen, arrowEdge: edge) {
                BookmarksDropdown(browser: browser, bookmarks: bookmarks)
            }
        }

        private func bump() {
            guard !still else { return }
            withAnimation(.spring(response: 0.16, dampingFraction: 0.55)) { pulsing = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) {
                withAnimation(Motion.settle) { pulsing = false }
            }
        }
    }
}

// MARK: - one-beat saved capsule

/// Rises from the bottom edge after ⇧⌘B or a removal: confirms in one beat,
/// offers a folder pill, inline rename or Undo, and glides away quietly if
/// ignored. Same capsule grammar as password saving and announcements.
struct BookmarkSavedCapsule: View {
    @ObservedObject var browser: Browser
    @ObservedObject var bookmarks: Bookmarks

    @State private var editingTitle = false
    @State private var draftTitle = ""
    @State private var hovering = false
    @FocusState private var titleFocused: Bool

    private enum Resolved: Equatable {
        case saved(Bookmarks.Location)
        case removed(Bookmarks.Removed)
    }

    private var resolved: Resolved? {
        guard let notice = browser.bookmarkNotice else { return nil }
        switch notice {
        case .saved(let id):
            guard let hit = bookmarks.find(id: id) else { return nil }
            return .saved(hit)
        case .removed(let removed):
            return .removed(removed)
        }
    }

    var body: some View {
        Group {
            if let resolved {
                content(for: resolved)
                    .background(Palette.ground, in: Capsule())
                    .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
                    .shadow(color: .black.opacity(0.12), radius: 20, y: 6)
                    .onHover { over in
                        hovering = over
                        browser.holdBookmarkNotice(over || editingTitle)
                    }
                    .onChange(of: browser.bookmarkNotice) { _, _ in
                        editingTitle = false
                        titleFocused = false
                    }
                    .onChange(of: editingTitle) { _, editing in
                        browser.holdBookmarkNotice(hovering || editing)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: bookmarks.roots) { _, _ in
            if case .saved(let id) = browser.bookmarkNotice, bookmarks.find(id: id) == nil {
                browser.dismissBookmarkNotice()
            }
        }
    }

    @ViewBuilder
    private func content(for resolved: Resolved) -> some View {
        switch resolved {
        case .saved(let hit):
            savedBody(hit)
        case .removed(let removed):
            HStack(spacing: 12) {
                Text("Removed “\(removed.node.title)”")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                    .frame(maxWidth: 260, alignment: .leading)
                Pill("Undo", filled: true) {
                    browser.restoreBookmark(removed)
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func savedBody(_ hit: Bookmarks.Location) -> some View {
        let node = hit.node
        let folderName = hit.parent?.title ?? "Bookmarks"
        let folders = bookmarks.destinations(for: node)

        if editingTitle {
            HStack(spacing: 8) {
                Mark(icon: Favicons.shared.cached(node.host ?? ""), letter: String((node.host ?? "•").prefix(1)).uppercased(), size: 14)
                TextField("Title", text: $draftTitle)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.ink)
                    .frame(width: 190)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Palette.wash, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .focused($titleFocused)
                    .onSubmit { commitRename(id: node.id) }
                Pill("Done", filled: true) { commitRename(id: node.id) }
            }
            .padding(.leading, 12)
            .padding(.trailing, 9)
            .padding(.vertical, 7)
            .onAppear {
                draftTitle = node.title
                DispatchQueue.main.async { titleFocused = true }
            }
        } else {
            HStack(spacing: 9) {
                Mark(icon: Favicons.shared.cached(node.host ?? ""), letter: String((node.host ?? "•").prefix(1)).uppercased(), size: 14)
                Text("Saved")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Palette.ink)

                Menu {
                    Button {
                        bookmarks.move(node.id, into: nil)
                        browser.refreshBookmarkNoticeTimer()
                    } label: {
                        if hit.parent == nil {
                            Label("Bookmarks (Top Level)", systemImage: "checkmark")
                        } else {
                            Text("Bookmarks (Top Level)")
                        }
                    }
                    if !folders.isEmpty {
                        Divider()
                        ForEach(folders, id: \.node.id) { target in
                            Button {
                                bookmarks.move(node.id, into: target.node.id)
                                browser.refreshBookmarkNoticeTimer()
                            } label: {
                                let label = String(repeating: "   ", count: target.depth) + target.node.title
                                if hit.parent?.id == target.node.id {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(folderName)
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.ink)
                            .lineLimit(1)
                            .frame(maxWidth: 120)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(Palette.muted)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Palette.hover, in: Capsule())
                    .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                CapsuleTextButton("Edit") {
                    draftTitle = node.title
                    withAnimation(Motion.settle) { editingTitle = true }
                }

                CapsuleTextButton("Remove", danger: true) {
                    browser.removeBookmark(node.id)
                }
            }
            .padding(.leading, 13)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
        }
    }

    private func commitRename(id: Bookmark.ID) {
        let trimmed = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { bookmarks.update(id, title: trimmed, url: nil) }
        withAnimation(Motion.settle) { editingTitle = false }
        browser.refreshBookmarkNoticeTimer()
    }
}

private struct CapsuleTextButton: View {
    let title: String
    var danger = false
    let act: () -> Void
    @State private var hovering = false

    init(_ title: String, danger: Bool = false, act: @escaping () -> Void) {
        self.title = title
        self.danger = danger
        self.act = act
    }

    var body: some View {
        Button(action: act) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(hovering ? (danger ? Color.red.opacity(0.85) : Palette.ink) : Palette.muted)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hovering ? Palette.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
    }
}

// MARK: - shared inline editor

/// Edits a bookmark's title, URL and folder right underneath its row — no
/// nested modal on top of a popover or panel.
struct BookmarkInlineEditor: View {
    @ObservedObject var bookmarks: Bookmarks
    let node: Bookmark
    let done: () -> Void

    @State private var title: String
    @State private var url: String
    @State private var folderID: Bookmark.ID?
    @FocusState private var titleFocused: Bool

    init(bookmarks: Bookmarks, node: Bookmark, done: @escaping () -> Void) {
        self.bookmarks = bookmarks
        self.node = node
        self.done = done
        _title = State(initialValue: node.title)
        _url = State(initialValue: node.url ?? "")
        _folderID = State(initialValue: bookmarks.find(id: node.id)?.parent?.id)
    }

    private var folders: [(node: Bookmark, depth: Int)] {
        bookmarks.destinations(for: node)
    }

    private var folderTitle: String {
        guard let folderID else { return "Bookmarks (Top Level)" }
        return bookmarks.folder(with: folderID)?.title ?? "Bookmarks (Top Level)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            EditorField(prompt: "Title", text: $title, focus: $titleFocused, submit: save)
            if !node.isFolder {
                EditorField(prompt: "https://…", text: $url, submit: save)
            }
            Menu {
                Button {
                    folderID = nil
                } label: {
                    if folderID == nil { Label("Bookmarks (Top Level)", systemImage: "checkmark") }
                    else { Text("Bookmarks (Top Level)") }
                }
                if !folders.isEmpty {
                    Divider()
                    ForEach(folders, id: \.node.id) { target in
                        Button {
                            folderID = target.node.id
                        } label: {
                            let label = String(repeating: "   ", count: target.depth) + target.node.title
                            if folderID == target.node.id { Label(label, systemImage: "checkmark") }
                            else { Text(label) }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Palette.muted)
                    Text(folderTitle)
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9))
                        .foregroundStyle(Palette.muted)
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(Palette.ground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)

            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Pill("Cancel", action: done)
                Pill("Save", filled: true, action: save)
            }
            .padding(.top, 2)
        }
        .padding(10)
        .background(Palette.hover, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
        .onAppear {
            DispatchQueue.main.async { titleFocused = true }
        }
        .onKeyPress(.escape) {
            done()
            return .handled
        }
    }

    private func save() {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleanURL: String? = nil
        if !node.isFolder {
            var raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty, !raw.contains("://") { raw = "https://" + raw }
            cleanURL = raw
        }
        bookmarks.update(node.id, title: cleanTitle.isEmpty ? nil : cleanTitle, url: cleanURL)
        let currentParent = bookmarks.find(id: node.id)?.parent?.id
        if currentParent != folderID {
            bookmarks.move(node.id, into: folderID)
        }
        done()
    }

    private struct EditorField: View {
        let prompt: String
        @Binding var text: String
        var focus: FocusState<Bool>.Binding? = nil
        let submit: () -> Void

        var body: some View {
            ZStack(alignment: .leading) {
                if text.isEmpty {
                    Text(prompt)
                        .foregroundStyle(Palette.muted.opacity(0.7))
                }
                if let focus {
                    TextField("", text: $text)
                        .textFieldStyle(.plain)
                        .foregroundStyle(Palette.ink)
                        .focused(focus)
                        .onSubmit(submit)
                } else {
                    TextField("", text: $text)
                        .textFieldStyle(.plain)
                        .foregroundStyle(Palette.ink)
                        .onSubmit(submit)
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(Palette.ground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
        }
    }
}

// MARK: - drill-down bookmarks popover

/// The button's popover: current-page save status, instant search across every
/// folder, smooth horizontal folder drill-down, inline editing and New Folder.
/// Sized to match Recently Closed (320 pt) with no duplicate inner border.
struct BookmarksDropdown: View {
    @ObservedObject var browser: Browser
    @ObservedObject var bookmarks: Bookmarks

    @State private var path: [Bookmark.ID] = []
    @State private var goingBack = false
    @State private var query = ""
    @State private var editingID: Bookmark.ID?
    @State private var creatingFolder = false
    @State private var newFolderName = ""
    @State private var highlighted: Int = -1

    @FocusState private var searchFocused: Bool
    @FocusState private var newFolderFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var still

    private var currentFolderID: Bookmark.ID? { path.last }
    private var currentFolder: Bookmark? { currentFolderID.flatMap { bookmarks.folder(with: $0) } }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Items visible in the current list, unified so keyboard navigation works
    /// identically in folder view and flat search view.
    private var displayedItems: [(node: Bookmark, folderTag: String?)] {
        if !trimmedQuery.isEmpty {
            return bookmarks.search(trimmedQuery).map { ($0.node, $0.folderName) }
        }
        return bookmarks.children(of: currentFolderID).map { ($0, nil) }
    }

    private var drillTransition: AnyTransition {
        if still { return .opacity }
        let enter: Edge = goingBack ? .leading : .trailing
        let exit: Edge = goingBack ? .trailing : .leading
        return .asymmetric(
            insertion: .move(edge: enter).combined(with: .opacity),
            removal: .move(edge: exit).combined(with: .opacity)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let tab = browser.active {
                CurrentPageStrip(
                    browser: browser,
                    bookmarks: bookmarks,
                    tab: tab,
                    currentFolder: currentFolder,
                    onEdit: { hit in
                        query = ""
                        highlighted = -1
                        if let parent = hit.parent {
                            path = bookmarks.path(to: parent.id)
                        } else {
                            path = []
                        }
                        withAnimation(Motion.settle) { editingID = hit.node.id }
                    }
                )
                Divider().overlay(Palette.hairline)
            }

            // Compact inline search
            Hunt(text: $query, prompt: "Search bookmarks", focus: $searchFocused)
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 4)

            // Breadcrumb bar when drilled into a folder
            if trimmedQuery.isEmpty, let folder = currentFolder {
                breadcrumb(for: folder)
            }

            // Inline new-folder row stays pinned above the scroll list so it is
            // always visible even when scrolled deep inside a folder.
            if creatingFolder, trimmedQuery.isEmpty {
                newFolderInlineRow
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }

            // Drill-down or search list
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 1) {
                    let items = displayedItems
                    if items.isEmpty, !creatingFolder {
                        Text(trimmedQuery.isEmpty ? (bookmarks.isEmpty ? "No bookmarks yet." : "Empty folder.") : "Nothing matches “\(trimmedQuery)”.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.muted)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 16)
                    } else {
                        ForEach(Array(items.enumerated()), id: \.element.node.id) { index, item in
                            DropdownRow(
                                browser: browser,
                                bookmarks: bookmarks,
                                node: item.node,
                                folderTag: item.folderTag,
                                highlighted: highlighted == index,
                                editing: editingID == item.node.id,
                                activate: { activate(item.node) },
                                beginEdit: {
                                    withAnimation(Motion.settle) {
                                        editingID = editingID == item.node.id ? nil : item.node.id
                                    }
                                },
                                finishEdit: {
                                    withAnimation(Motion.settle) { editingID = nil }
                                },
                                dropBefore: { droppedID in
                                    guard trimmedQuery.isEmpty, droppedID != item.node.id else { return }
                                    withAnimation(Motion.settle) {
                                        bookmarks.move(droppedID, into: currentFolderID, at: index)
                                    }
                                },
                                dropIntoFolder: { droppedID in
                                    guard item.node.isFolder, droppedID != item.node.id else { return }
                                    withAnimation(Motion.settle) {
                                        bookmarks.move(droppedID, into: item.node.id)
                                    }
                                }
                            )
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 2)
                .padding(.bottom, 6)
                .id(trimmedQuery.isEmpty ? (currentFolderID?.uuidString ?? "root") : "search")
                .transition(drillTransition)
            }
            .frame(maxHeight: 340)
            .clipped()

            Divider().overlay(Palette.hairline)

            VStack(spacing: 1) {
                Foot("folder.badge.plus", "New Folder") {
                    query = ""
                    creatingFolder = true
                    newFolderName = ""
                    DispatchQueue.main.async { newFolderFocused = true }
                }
                Foot("sidebar.left", "All Bookmarks…", keys: Shortcuts.shared.keys(.bookmarks)?.label ?? "⌥⌘B") {
                    browser.bookmarksOpen = false
                    browser.bookmarking = true
                }
            }
            .padding(6)
        }
        .frame(width: 320)
        .background(Palette.ground)
        .onAppear {
            if let editTarget = browser.editingBookmarkID, let hit = bookmarks.find(id: editTarget) {
                browser.editingBookmarkID = nil
                path = hit.parent.map { bookmarks.path(to: $0.id) } ?? []
                editingID = hit.node.id
            } else {
                DispatchQueue.main.async { searchFocused = true }
            }
        }
        .onChange(of: query) { _, value in
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) {
                highlighted = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? -1 : 0
            }
        }
        .onChange(of: bookmarks.roots) { _, _ in
            // Drop any folder from the breadcrumb trail or active editor that was deleted.
            path = path.filter { bookmarks.folder(with: $0) != nil }
            if let editID = editingID, bookmarks.find(id: editID) == nil {
                editingID = nil
            }
        }
        .onKeyPress(.downArrow) {
            let count = displayedItems.count
            guard count > 0, editingID == nil, !creatingFolder else { return .ignored }
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { highlighted = (highlighted + 1) % count }
            return .handled
        }
        .onKeyPress(.upArrow) {
            let count = displayedItems.count
            guard count > 0, editingID == nil, !creatingFolder else { return .ignored }
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { highlighted = highlighted <= 0 ? count - 1 : highlighted - 1 }
            return .handled
        }
        .onKeyPress(.return) {
            guard editingID == nil, !creatingFolder else { return .ignored }
            let items = displayedItems
            guard highlighted >= 0, highlighted < items.count else { return .ignored }
            activate(items[highlighted].node)
            return .handled
        }
        .onKeyPress(.leftArrow) {
            guard trimmedQuery.isEmpty, editingID == nil, !creatingFolder, !path.isEmpty else { return .ignored }
            navigateBack()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard trimmedQuery.isEmpty, editingID == nil, !creatingFolder else { return .ignored }
            let items = displayedItems
            guard highlighted >= 0, highlighted < items.count, items[highlighted].node.isFolder else { return .ignored }
            navigateForward(into: items[highlighted].node.id)
            return .handled
        }
    }

    private func breadcrumb(for folder: Bookmark) -> some View {
        let parentName: String = {
            guard path.count > 1, let parent = bookmarks.folder(with: path[path.count - 2]) else { return "Bookmarks" }
            return parent.title
        }()
        return HStack(spacing: 4) {
            Button(action: navigateBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                    Text("\(parentName) /")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.muted)
                        .lineLimit(1)
                    Text(folder.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            MicroIconButton(icon: "plus", help: "New subfolder") {
                creatingFolder = true
                newFolderName = ""
                DispatchQueue.main.async { newFolderFocused = true }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
    }

    private var newFolderInlineRow: some View {
        HStack(spacing: 7) {
            Image(systemName: "folder.fill")
                .font(.system(size: 11))
                .foregroundStyle(Palette.muted)
                .frame(width: 16)
            TextField("Folder name…", text: $newFolderName)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(Palette.ink)
                .focused($newFolderFocused)
                .onSubmit(commitNewFolder)
            Pill("Add", filled: true, action: commitNewFolder)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Palette.wash, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.bottom, 2)
        .onKeyPress(.escape) {
            withAnimation(Motion.settle) { creatingFolder = false }
            return .handled
        }
    }

    private func commitNewFolder() {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        withAnimation(Motion.settle) {
            creatingFolder = false
            if !trimmed.isEmpty {
                bookmarks.addFolder(trimmed, into: currentFolderID, at: 0)
            }
        }
    }

    private func navigateForward(into folderID: Bookmark.ID) {
        goingBack = false
        editingID = nil
        highlighted = -1
        withAnimation(still ? Motion.quick : Motion.glide) {
            path.append(folderID)
        }
    }

    private func navigateBack() {
        guard !path.isEmpty else { return }
        goingBack = true
        editingID = nil
        highlighted = -1
        withAnimation(still ? Motion.quick : Motion.glide) {
            _ = path.removeLast()
        }
    }

    private func activate(_ node: Bookmark) {
        if node.isFolder {
            navigateForward(into: node.id)
        } else if let text = node.url, let url = URL(string: text) {
            browser.pickBookmark(url)
        }
    }

    /// Top strip reflecting the active tab: one-click save into the viewed
    /// folder, or instant folder switcher + Edit/Remove when already saved.
    private struct CurrentPageStrip: View {
        @ObservedObject var browser: Browser
        @ObservedObject var bookmarks: Bookmarks
        @ObservedObject var tab: Tab
        let currentFolder: Bookmark?
        let onEdit: (Bookmarks.Location) -> Void

        @State private var hovering = false

        var body: some View {
            if !tab.isBlank, let url = tab.address {
                let saved = bookmarks.find(url: url)
                Group {
                    if let saved {
                        savedRow(saved)
                    } else {
                        unsavedRow(url: url)
                    }
                }
                .padding(6)
            }
        }

        private func unsavedRow(url: URL) -> some View {
            let dest = currentFolder.map { " to \($0.title)" } ?? ""
            let label = tab.title.isEmpty ? Address.pretty(url) : tab.title
            return Button {
                browser.bookmarkCurrent(into: currentFolder?.id, quietly: true)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "bookmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Palette.muted)
                        .frame(width: 14)
                    Text("Save “\(label)”\(dest)")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let keys = Shortcuts.shared.keys(.addBookmark)?.label {
                        Text(keys)
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.muted)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovering ? Palette.wash : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .animation(Motion.quick, value: hovering)
        }

        private func savedRow(_ hit: Bookmarks.Location) -> some View {
            let folderName = hit.parent?.title ?? "Bookmarks"
            let folders = bookmarks.destinations(for: hit.node)
            return HStack(spacing: 7) {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.ink)
                Text("Saved")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.ink)

                Menu {
                    Button {
                        bookmarks.move(hit.node.id, into: nil)
                    } label: {
                        if hit.parent == nil { Label("Bookmarks (Top Level)", systemImage: "checkmark") }
                        else { Text("Bookmarks (Top Level)") }
                    }
                    if !folders.isEmpty {
                        Divider()
                        ForEach(folders, id: \.node.id) { target in
                            Button {
                                bookmarks.move(hit.node.id, into: target.node.id)
                            } label: {
                                let label = String(repeating: "   ", count: target.depth) + target.node.title
                                if hit.parent?.id == target.node.id { Label(label, systemImage: "checkmark") }
                                else { Text(label) }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(folderName)
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.ink)
                            .lineLimit(1)
                            .frame(maxWidth: 96)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(Palette.muted)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Palette.ground, in: Capsule())
                    .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Spacer(minLength: 4)

                CapsuleTextButton("Edit") { onEdit(hit) }
                CapsuleTextButton("Remove", danger: true) { browser.removeBookmark(hit.node.id) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Palette.hover, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private struct DropdownRow: View {
        @ObservedObject var browser: Browser
        @ObservedObject var bookmarks: Bookmarks
        let node: Bookmark
        let folderTag: String?
        let highlighted: Bool
        let editing: Bool
        let activate: () -> Void
        let beginEdit: () -> Void
        let finishEdit: () -> Void
        let dropBefore: (Bookmark.ID) -> Void
        let dropIntoFolder: (Bookmark.ID) -> Void

        @State private var hovering = false
        @State private var targeted = false

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    if node.isFolder {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.muted)
                            .frame(width: 16, height: 16)
                    } else {
                        Mark(icon: Favicons.shared.cached(node.host ?? ""), letter: String((node.host ?? "•").prefix(1)).uppercased(), size: 16)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(node.title)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.ink)
                            .lineLimit(1)
                        if !node.isFolder {
                            Text(node.prettyURL)
                                .font(.system(size: 11))
                                .foregroundStyle(Palette.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 6)

                    if hovering {
                        HStack(spacing: 2) {
                            MicroIconButton(icon: "pencil", help: "Edit", act: beginEdit)
                            MicroIconButton(icon: "xmark", help: "Remove", danger: true) {
                                browser.removeBookmark(node.id)
                            }
                        }
                    } else {
                        if let folderTag {
                            Text(folderTag)
                                .font(.system(size: 10.5))
                                .foregroundStyle(Palette.muted)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Palette.hover, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
                        }
                        if node.isFolder {
                            let count = Bookmarks.count(node.children ?? [])
                            if count > 0 {
                                Text("\(count)")
                                    .font(.system(size: 11))
                                    .monospacedDigit()
                                    .foregroundStyle(Palette.faint)
                            }
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Palette.faint)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(targeted || highlighted || hovering ? Palette.wash : .clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(targeted ? Palette.faint : .clear, lineWidth: 1)
                )
                .contentShape(Rectangle())
                .onTapGesture(perform: activate)
                .onHover { hovering = $0 }
                .onDrag { NSItemProvider(object: node.id.uuidString as NSString) }
                .onDrop(of: [.text], isTargeted: $targeted) { providers in
                    guard let provider = providers.first(where: { $0.canLoadObject(ofClass: String.self) }) else { return false }
                    _ = provider.loadObject(ofClass: String.self) { text, _ in
                        guard let text, let droppedID = UUID(uuidString: text) else { return }
                        DispatchQueue.main.async {
                            if node.isFolder { dropIntoFolder(droppedID) }
                            else { dropBefore(droppedID) }
                        }
                    }
                    return true
                }
                .contextMenu {
                    BookmarkContextMenu(browser: browser, bookmarks: bookmarks, node: node, onEdit: beginEdit)
                }
                .animation(Motion.quick, value: hovering)
                .animation(Motion.quick, value: targeted)

                if editing {
                    BookmarkInlineEditor(bookmarks: bookmarks, node: node, done: finishEdit)
                        .padding(.horizontal, 2)
                        .padding(.vertical, 4)
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                }
            }
        }
    }

    private struct Foot: View {
        let symbol: String
        let title: String
        var keys = ""
        let act: () -> Void
        @State private var hovering = false

        init(_ symbol: String, _ title: String, keys: String = "", act: @escaping () -> Void) {
            self.symbol = symbol
            self.title = title
            self.keys = keys
            self.act = act
        }

        var body: some View {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.muted)
                    .frame(width: 14)
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.ink)
                Spacer(minLength: 0)
                if !keys.isEmpty {
                    Text(keys)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.muted)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovering ? Palette.wash : .clear))
            .contentShape(Rectangle())
            .onTapGesture(perform: act)
            .onHover { hovering = $0 }
            .animation(Motion.quick, value: hovering)
        }
    }
}

/// Shared right-click menu for a bookmark or folder across Popover, Bar and Manager.
struct BookmarkContextMenu: View {
    @ObservedObject var browser: Browser
    @ObservedObject var bookmarks: Bookmarks
    let node: Bookmark
    let onEdit: () -> Void

    private var moveTargets: [(node: Bookmark, depth: Int)] {
        bookmarks.destinations(for: node)
    }

    var body: some View {
        if node.isFolder {
            let urls = Bookmarks.urls(node.children ?? [])
            Button("Open All in Tabs (\(urls.count))") {
                browser.bookmarksOpen = false
                browser.bookmarking = false
                browser.dismissBookmarkNotice()
                for url in urls { browser.open(url, foreground: false) }
            }
            .disabled(urls.isEmpty)
        } else if let text = node.url, let url = URL(string: text) {
            Button("Open") { browser.pickBookmark(url) }
            Button("Open in Background Tab") {
                browser.bookmarksOpen = false
                browser.bookmarking = false
                browser.dismissBookmarkNotice()
                browser.openBehind(url, from: browser.active)
            }
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                browser.announce("Copied address")
            }
        }
        Divider()
        Button("Edit…", action: onEdit)
        Menu("Move to") {
            Button("Top Level") { bookmarks.move(node.id, into: nil) }
            if !moveTargets.isEmpty {
                Divider()
                ForEach(moveTargets, id: \.node.id) { target in
                    Button(String(repeating: "   ", count: target.depth) + target.node.title) {
                        bookmarks.move(node.id, into: target.node.id)
                    }
                }
            }
        }
        Divider()
        Button("Remove", role: .destructive) { browser.removeBookmark(node.id) }
    }
}

private struct MicroIconButton: View {
    let icon: String
    let help: String
    var danger = false
    let act: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: act) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(hovering ? (danger ? Color.red.opacity(0.85) : Palette.ink) : Palette.muted)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hovering ? Palette.faint : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .animation(Motion.quick, value: hovering)
    }
}

// MARK: - two-column bookmarks manager (SettingsPanel grammar)

/// The full manager, shaped like Settings: a 188 pt rail on the left for smart
/// views and folders (each a drop target), and a searchable hairline card on
/// the right with inline editing and multi-select bulk actions.
struct BookmarksPanel: View {
    @ObservedObject var browser: Browser
    @ObservedObject var bookmarks: Bookmarks

    private enum Selection: Hashable {
        case all
        case recent
        case folder(Bookmark.ID)
    }

    @State private var selection: Selection = .all
    @State private var query = ""
    @State private var editingID: Bookmark.ID?
    @State private var selected: Set<Bookmark.ID> = []
    @State private var creatingFolder = false
    @State private var newFolderName = ""
    @State private var renamingFolderID: Bookmark.ID?
    @State private var renameFolderDraft = ""

    @FocusState private var hunting: Bool
    @FocusState private var newFolderFocused: Bool
    @FocusState private var renameFolderFocused: Bool

    private static let rail: CGFloat = 188
    private static let width: CGFloat = 780
    private static let height: CGFloat = 560
    private static let margin: CGFloat = 32

    private var activeTitle: String {
        switch selection {
        case .all: return "All Bookmarks"
        case .recent: return "Recently Saved"
        case .folder(let id): return bookmarks.folder(with: id)?.title ?? "All Bookmarks"
        }
    }

    private var rows: [Bookmarks.SiteMatch] {
        let base: [Bookmarks.SiteMatch]
        switch selection {
        case .all:
            base = bookmarks.search(query)
        case .recent:
            let recent = bookmarks.recentSites(limit: 40)
            let words = Words(query)
            base = words.isEmpty ? recent : recent.filter {
                words.fit(in: Words.fold($0.node.title + " " + $0.node.prettyURL + " " + ($0.folderName ?? ""))) != nil
            }
        case .folder(let id):
            base = bookmarks.search(query, inside: id)
        }
        return base
    }

    private var showFolderTags: Bool {
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        switch selection {
        case .all, .recent: return true
        case .folder: return false
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            railView
            Rectangle().fill(Palette.hairline).frame(width: 1)
            contentPane
        }
        .frame(maxWidth: BookmarksPanel.width, maxHeight: BookmarksPanel.height)
        .background(Palette.ground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 34, y: 12)
        .padding(BookmarksPanel.margin)
        .onAppear {
            hunting = true
            browser.bookmarkPanelCancel = {
                if editingID != nil {
                    withAnimation(Motion.settle) { editingID = nil }
                    return true
                }
                if renamingFolderID != nil {
                    renamingFolderID = nil
                    return true
                }
                if creatingFolder {
                    creatingFolder = false
                    return true
                }
                if !selected.isEmpty {
                    withAnimation(Motion.settle) { selected.removeAll() }
                    return true
                }
                return false
            }
        }
        .onDisappear {
            browser.bookmarkPanelCancel = nil
        }
        .onChange(of: bookmarks.roots) { _, _ in
            if case .folder(let id) = selection, bookmarks.folder(with: id) == nil {
                selection = .all
            }
            if let editID = editingID, bookmarks.find(id: editID) == nil {
                editingID = nil
            }
            selected = selected.filter { bookmarks.find(id: $0) != nil }
        }
    }

    // MARK: - left rail

    private var railView: some View {
        let folders = bookmarks.folders
        return VStack(alignment: .leading, spacing: 2) {
            Text("Bookmarks")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .padding(.horizontal, 10)
                .padding(.top, 14)
                .padding(.bottom, 12)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    RailRow(
                        icon: "bookmark",
                        title: "All Bookmarks",
                        count: bookmarks.count,
                        active: selection == .all,
                        onTap: { pick(.all) },
                        onDropBookmark: { id in
                            withAnimation(Motion.settle) { bookmarks.move(id, into: nil) }
                        }
                    )
                    RailRow(
                        icon: "clock",
                        title: "Recently Saved",
                        count: min(bookmarks.count, 40),
                        active: selection == .recent,
                        onTap: { pick(.recent) },
                        onDropBookmark: nil
                    )

                    Rectangle()
                        .fill(Palette.hairline)
                        .frame(height: 1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)

                    ForEach(folders, id: \.node.id) { item in
                        if renamingFolderID == item.node.id {
                            HStack(spacing: 6) {
                                Image(systemName: "folder")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Palette.muted)
                                TextField("Folder name", text: $renameFolderDraft)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Palette.ink)
                                    .focused($renameFolderFocused)
                                    .onSubmit { commitFolderRename(item.node.id) }
                            }
                            .padding(.leading, 10 + CGFloat(item.depth) * 12)
                            .padding(.trailing, 8)
                            .frame(height: 30)
                            .background(Palette.wash, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .onKeyPress(.escape) {
                                renamingFolderID = nil
                                return .handled
                            }
                        } else {
                            RailRow(
                                icon: "folder",
                                title: item.node.title,
                                count: Bookmarks.count(item.node.children ?? []),
                                depth: item.depth,
                                active: selection == .folder(item.node.id),
                                onTap: { pick(.folder(item.node.id)) },
                                onDropBookmark: { id in
                                    withAnimation(Motion.settle) {
                                        bookmarks.move(id, into: item.node.id)
                                    }
                                }
                            )
                            .contextMenu {
                                let urls = Bookmarks.urls(item.node.children ?? [])
                                Button("Open All in Tabs (\(urls.count))") {
                                    browser.bookmarking = false
                                    for url in urls { browser.open(url, foreground: false) }
                                }
                                .disabled(urls.isEmpty)
                                Button("Rename") {
                                    renameFolderDraft = item.node.title
                                    renamingFolderID = item.node.id
                                    DispatchQueue.main.async { renameFolderFocused = true }
                                }
                                Divider()
                                Button("Remove Folder", role: .destructive) {
                                    browser.removeBookmark(item.node.id)
                                }
                            }
                        }
                    }

                    if creatingFolder {
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Palette.muted)
                            TextField("Folder name…", text: $newFolderName)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .foregroundStyle(Palette.ink)
                                .focused($newFolderFocused)
                                .onSubmit(commitNewFolder)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(Palette.wash, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .onKeyPress(.escape) {
                            creatingFolder = false
                            return .handled
                        }
                    }
                }
            }

            Rectangle()
                .fill(Palette.hairline)
                .frame(height: 1)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)

            RailRow(
                icon: "plus",
                title: "New Folder",
                count: nil,
                active: false,
                onTap: {
                    creatingFolder = true
                    newFolderName = ""
                    DispatchQueue.main.async { newFolderFocused = true }
                },
                onDropBookmark: nil
            )
        }
        .padding(8)
        .frame(width: BookmarksPanel.rail, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Palette.wash.opacity(0.45), in: Rectangle())
    }

    private func pick(_ next: Selection) {
        selection = next
        selected.removeAll()
        editingID = nil
    }

    private func commitNewFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        creatingFolder = false
        guard !name.isEmpty else { return }
        let made = bookmarks.addFolder(name)
        selection = .folder(made.id)
    }

    private func commitFolderRename(_ id: Bookmark.ID) {
        let name = renameFolderDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingFolderID = nil
        if !name.isEmpty { bookmarks.update(id, title: name, url: nil) }
    }

    private struct RailRow: View {
        let icon: String
        let title: String
        let count: Int?
        var depth: Int = 0
        let active: Bool
        let onTap: () -> Void
        let onDropBookmark: ((Bookmark.ID) -> Void)?

        @State private var hovering = false
        @State private var targeted = false

        var body: some View {
            Button(action: onTap) {
                HStack(spacing: 8) {
                    Image(systemName: icon)
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(width: 15)
                    Text(title)
                        .font(.system(size: 13, weight: active ? .medium : .regular))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let count {
                        Text("\(count)")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(Palette.muted)
                    }
                }
                .foregroundStyle(active || targeted ? Palette.ink : (hovering ? Palette.ink.opacity(0.75) : Palette.muted))
                .padding(.leading, 10 + CGFloat(depth) * 12)
                .padding(.trailing, 10)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(targeted ? Palette.wash : (active ? Palette.ground : (hovering ? Palette.hover : .clear)))
                        .shadow(color: .black.opacity(active ? 0.06 : 0), radius: 3, y: 1)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(targeted ? Palette.faint : .clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .animation(Motion.quick, value: hovering)
            .animation(Motion.quick, value: targeted)
            .modifier(DropTarget(active: onDropBookmark != nil, targeted: $targeted) { id in
                onDropBookmark?(id)
            })
        }

        private struct DropTarget: ViewModifier {
            let active: Bool
            @Binding var targeted: Bool
            let action: (Bookmark.ID) -> Void

            func body(content: Content) -> some View {
                if active {
                    content.onDrop(of: [.text], isTargeted: $targeted) { providers in
                        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: String.self) }) else { return false }
                        _ = provider.loadObject(ofClass: String.self) { text, _ in
                            guard let text, let id = UUID(uuidString: text) else { return }
                            DispatchQueue.main.async { action(id) }
                        }
                        return true
                    }
                } else {
                    content
                }
            }
        }
    }

    // MARK: - right content pane

    private var contentPane: some View {
        let items = rows
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(activeTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Spacer(minLength: 0)
                Door(icon: "xmark", help: "Done   esc") { browser.bookmarking = false }
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Hunt(text: $query, prompt: "Search bookmarks", focus: $hunting)
                .padding(.horizontal, 22)
                .padding(.bottom, 14)

            ZStack(alignment: .bottom) {
                if items.isEmpty {
                    Card {
                        Nothing(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "Nothing kept here yet. Add this page with \(Shortcuts.shared.keys(.addBookmark)?.label ?? "⇧⌘B"), or bring yours in below."
                            : "Nothing matches.")
                    }
                    .padding(.horizontal, 22)
                    .frame(maxHeight: .infinity, alignment: .top)
                } else {
                    ScrollView(showsIndicators: false) {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, match in
                                let first = index == 0
                                let last = index == items.count - 1
                                VStack(spacing: 0) {
                                    if !first { Rule() }
                                    ManagerRow(
                                        browser: browser,
                                        bookmarks: bookmarks,
                                        match: match,
                                        showFolder: showFolderTags,
                                        selected: selected.contains(match.node.id),
                                        editing: editingID == match.node.id,
                                        tap: { handleTap(match.node) },
                                        beginEdit: {
                                            withAnimation(Motion.settle) {
                                                editingID = editingID == match.node.id ? nil : match.node.id
                                            }
                                        },
                                        finishEdit: {
                                            withAnimation(Motion.settle) { editingID = nil }
                                        }
                                    )
                                }
                                .background(Palette.ground)
                                .clipShape(HistoryPanel.Slice(first: first, last: last))
                                .overlay(
                                    HistoryPanel.Slice(first: first, last: last)
                                        .strokeBorder(Palette.hairline, lineWidth: 1)
                                        .padding(.top, first ? 0 : -1)
                                        .padding(.bottom, last ? 0 : -1)
                                        .clipped()
                                )
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.bottom, selected.isEmpty ? 12 : 56)
                    }
                }

                if !selected.isEmpty {
                    bulkBar
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    BookmarkSavedCapsule(browser: browser, bookmarks: bookmarks)
                        .padding(.bottom, 12)
                }
            }
            .animation(Motion.settle, value: selected.isEmpty)
            .animation(Motion.settle, value: browser.bookmarkNotice)

            Rectangle().fill(Palette.hairline).frame(height: 1)
            footer(count: items.count)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func handleTap(_ node: Bookmark) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.command) || flags.contains(.shift) {
            if selected.contains(node.id) { selected.remove(node.id) }
            else { selected.insert(node.id) }
        } else if let text = node.url, let url = URL(string: text) {
            browser.pickBookmark(url)
        }
    }

    private var bulkBar: some View {
        let folders = bookmarks.folders
        return HStack(spacing: 8) {
            Text("\(selected.count) selected")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.ground)
                .padding(.leading, 4)

            Menu {
                Button("Top Level") { moveSelected(into: nil) }
                if !folders.isEmpty {
                    Divider()
                    ForEach(folders, id: \.node.id) { target in
                        Button(String(repeating: "   ", count: target.depth) + target.node.title) {
                            moveSelected(into: target.node.id)
                        }
                    }
                }
            } label: {
                Text("Move to ▾")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Palette.ground)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Palette.ground.opacity(0.18), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Button("Open All") {
                let urls = selected.compactMap { bookmarks.find(id: $0)?.node.url.flatMap(URL.init(string:)) }
                browser.bookmarking = false
                for url in urls { browser.open(url, foreground: false) }
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5))
            .foregroundStyle(Palette.ground)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Palette.ground.opacity(0.18), in: Capsule())

            Button("Remove") {
                for id in selected { bookmarks.remove(id) }
                selected.removeAll()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5))
            .foregroundStyle(Palette.ground)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Palette.ground.opacity(0.18), in: Capsule())

            Button("Done") { selected.removeAll() }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(Palette.ground.opacity(0.8))
                .padding(.horizontal, 6)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Palette.ink, in: Capsule())
        .shadow(color: .black.opacity(0.22), radius: 18, y: 6)
    }

    private func moveSelected(into folderID: Bookmark.ID?) {
        for id in selected { bookmarks.move(id, into: folderID) }
        selected.removeAll()
    }

    private func footer(count: Int) -> some View {
        let installed = Chromium.installed()
        return HStack(spacing: 8) {
            Text(count == 1 ? "1 bookmark" : "\(count) bookmarks")
                .font(.system(size: 12))
                .foregroundStyle(Palette.muted)
            Spacer()
            Menu {
                ForEach(installed) { source in
                    Button("Import from \(source.name)") { browser.takeBookmarks(from: source) }
                }
                if !installed.isEmpty { Divider() }
                Button("HTML file…") { browser.importBookmarks() }
            } label: {
                HStack(spacing: 4) {
                    Text("Import")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Palette.muted)
                }
                .font(.system(size: 11.5))
                .foregroundStyle(Palette.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Palette.ground, in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            if !bookmarks.isEmpty {
                Pill("Export…") { browser.exportBookmarks() }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    private struct ManagerRow: View {
        @ObservedObject var browser: Browser
        @ObservedObject var bookmarks: Bookmarks
        let match: Bookmarks.SiteMatch
        let showFolder: Bool
        let selected: Bool
        let editing: Bool
        let tap: () -> Void
        let beginEdit: () -> Void
        let finishEdit: () -> Void

        @State private var hovering = false

        var body: some View {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Mark(icon: Favicons.shared.cached(match.node.host ?? ""), letter: String((match.node.host ?? "•").prefix(1)).uppercased(), size: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(match.node.title)
                            .font(.system(size: 13))
                            .foregroundStyle(Palette.ink)
                            .lineLimit(1)
                        Text(match.node.prettyURL)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Palette.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    if hovering {
                        HStack(spacing: 6) {
                            Quick("Edit", act: beginEdit)
                            Quick("Remove", tint: .red.opacity(0.75)) {
                                browser.removeBookmark(match.node.id)
                            }
                        }
                    } else if showFolder, let folder = match.folderName {
                        Text(folder)
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.muted)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Palette.hover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(selected ? Palette.wash : (hovering ? Palette.hover : .clear))
                .contentShape(Rectangle())
                .onTapGesture(perform: tap)
                .onHover { hovering = $0 }
                .onDrag { NSItemProvider(object: match.node.id.uuidString as NSString) }
                .contextMenu {
                    BookmarkContextMenu(browser: browser, bookmarks: bookmarks, node: match.node, onEdit: beginEdit)
                }
                .animation(Motion.quick, value: hovering)

                if editing {
                    BookmarkInlineEditor(bookmarks: bookmarks, node: match.node, done: finishEdit)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                }
            }
        }
    }
}

// MARK: - menu bar Bookmarks menu (lazy AppKit NSMenuDelegate)

/// The bookmarks in the menu bar's Bookmarks menu, made by AppKit rather
/// than SwiftUI. SwiftUI makes a menu bar's items all at once, folders
/// and all, before the app has finished launching: 1,500 bookmarks, as a
/// Chrome import brings, held the window back by 230 ms at every launch.
/// Here the top of the list is made as the menu opens, and a folder's
/// items as that folder opens.
///
/// SwiftUI keeps its own items, and its own delegate, which lays the
/// menu out afresh each time it opens — anything added beside them was
/// gone by then. So its delegate is wrapped: SwiftUI does its update,
/// then the bookmarks go in after it. SwiftUI puts its delegate back on
/// every update, so the wrapping is put back too (see `start`).
@MainActor
final class BookmarkMenu: NSObject, NSMenuDelegate {
    static let shared = BookmarkMenu()

    private weak var browser: Browser?
    private var watch: [Any] = []
    private let relay = Relay()
    /// What each folder's submenu holds, until it opens.
    private var folders: [ObjectIdentifier: [Bookmark]] = [:]
    /// The items put in here, among SwiftUI's own.
    fileprivate static let mark = 0x5EAC

    func start(for browser: Browser) {
        guard self.browser == nil else { return }
        self.browser = browser
        relay.after = { [weak self] menu in self?.fill(menu) }
        let centre = NotificationCenter.default
        watch = [
            centre.addObserver(forName: NSApplication.didUpdateNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.wrap() }
            },
            centre.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] note in
                MainActor.assumeIsolated {
                    guard (note.object as? NSMenu) === NSApp.mainMenu else { return }
                    self?.wrap()
                }
            },
        ]
        wrap()
    }

    private func wrap() {
        guard let menu = NSApp.mainMenu?.items.first(where: { $0.title == "Bookmarks" })?.submenu,
              menu.delegate !== relay
        else { return }
        relay.inner = menu.delegate
        menu.delegate = relay
    }

    /// How many items this has put in the menu, for the bench.
    var count: Int {
        NSApp.mainMenu?.items.first(where: { $0.title == "Bookmarks" })?.submenu?.items.filter { $0.tag == Self.mark }.count ?? 0
    }

    /// The top of the list, after SwiftUI's items, in place of any left
    /// from the last time.
    private func fill(_ menu: NSMenu) {
        for item in menu.items where item.tag == Self.mark { menu.removeItem(item) }
        folders = [:]
        guard let roots = browser?.bookmarks.roots, !roots.isEmpty else { return }
        let line = NSMenuItem.separator()
        line.tag = Self.mark
        menu.addItem(line)
        for item in items(for: roots) { menu.addItem(item) }
    }

    /// A folder of the bookmarks bar, opened as a menu at the pointer.
    func popUp(_ folder: Bookmark) {
        let menu = NSMenu(title: folder.title)
        let made = items(for: folder.children ?? [])
        if made.isEmpty {
            let empty = NSMenuItem(title: "Empty", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for item in made { menu.addItem(item) }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private func items(for nodes: [Bookmark]) -> [NSMenuItem] {
        nodes.compactMap { node in
            let item: NSMenuItem
            if node.isFolder {
                item = NSMenuItem(title: node.title, action: nil, keyEquivalent: "")
                let sub = NSMenu(title: node.title)
                sub.delegate = self
                folders[ObjectIdentifier(sub)] = node.children ?? []
                item.submenu = sub
            } else if let text = node.url, let url = URL(string: text) {
                item = NSMenuItem(title: node.title, action: #selector(open(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = url
            } else {
                return nil
            }
            item.tag = Self.mark
            return item
        }
    }

    /// A folder, opening.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let kids = folders[ObjectIdentifier(menu)] else { return }
        menu.removeAllItems()
        let made = items(for: kids)
        if made.isEmpty {
            let empty = NSMenuItem(title: "Empty", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for item in made { menu.addItem(item) }
    }

    @objc private func open(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        browser?.visit(url)
    }

    /// SwiftUI's delegate, with the bookmarks put in after its update.
    /// Everything else it answers goes straight to it.
    private final class Relay: NSObject, NSMenuDelegate {
        weak var inner: NSMenuDelegate?
        var after: ((NSMenu) -> Void)?

        func menuNeedsUpdate(_ menu: NSMenu) {
            inner?.menuNeedsUpdate?(menu)
            MainActor.assumeIsolated { after?(menu) }
        }

        func menuDidClose(_ menu: NSMenu) { inner?.menuDidClose?(menu) }

        /// Only for its own items: the bookmarks aren't SwiftUI's to know.
        func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
            guard item?.tag != BookmarkMenu.mark else { return }
            inner?.menu?(menu, willHighlight: item)
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || (inner?.responds(to: selector) ?? false)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? { inner }
    }
}
