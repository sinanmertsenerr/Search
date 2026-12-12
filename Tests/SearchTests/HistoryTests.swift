import Foundation
import Testing
@testable import Search

@MainActor
struct HistoryTests {
    private let history = History(file: nil)

    @Test func recentMatchesFullListAfterRemoval() throws {
        for i in 0..<20 {
            let url = try #require(URL(string: "https://example.org/\(i)"))
            history.take(url, title: "Page \(i)", count: 1, last: Date(timeIntervalSince1970: Double(i)))
        }
        // A visit to a page also creates an untitled host entry.
        history.record(try #require(URL(string: "https://example.org/latest")), title: "Latest")
        let recent = history.recent()
        #expect(recent.count == 8)
        #expect(recent.map(\.title) == ["Latest", "Page 19", "Page 18", "Page 17", "Page 16", "Page 15", "Page 14", "Page 13"])
        #expect(recent == Array(history.everything().prefix(8)))
        history.forget("example.org/latest")
        #expect(history.recent().first?.title == "Page 19")
        #expect(history.everything().count == 20)
        history.forget()
        #expect(history.recent().isEmpty)
        #expect(history.everything().isEmpty)
    }

    @Test func suggestionsKeepBestValidMatches() throws {
        let now = Date()
        for i in 1...50 {
            let url = try #require(URL(string: "https://example.org/\(i)"))
            history.take(url, title: "Library \(i)", count: i, last: now)
        }
        let results = try #require(URL(string: "https://www.google.com/search?q=library"))
        history.take(results, title: "Library", count: 500, last: now)
        let saved = Bookmark.site("Saved", try #require(URL(string: "https://example.org/25")))
        let matches = history.suggestions(for: "library", limit: 3, bookmarks: Bookmarks.index([saved]))
        #expect(matches.map(\.title) == ["Library 25", "Library 50", "Library 49"])
        #expect(history.suggestions(for: "library", limit: 0).isEmpty)
    }

    @Test func shorterKeyWinsTiesAndTitlesStayFresh() throws {
        let now = Date()
        let short = try #require(URL(string: "https://example.org/a"))
        let long = try #require(URL(string: "https://example.org/longer"))
        for url in [short, long] {
            history.take(url, title: "Ürün kataloğu", count: 1, last: now)
        }
        #expect(history.suggestions(for: "katalogu urun", limit: 1).first?.url == short)
        #expect(history.everything(matching: "urun").count == 2)
        history.retitle(short, "Işık")
        #expect(history.everything(matching: "urun").map(\.url) == [long])
        #expect(history.suggestions(for: "isik").first?.url == short)
    }

    @Test func menuSkipsUntitledHostsWhenTimelineIsAlreadyCached() throws {
        let page = try #require(URL(string: "https://example.org/deep"))
        history.record(page, title: "Deep")
        #expect(history.everything().map(\.url) == [page])
        #expect(history.recent().map(\.url) == [page])
        history.retitle(page, "Updated")
        #expect(history.recent().first?.title == "Updated")
        #expect(history.everything(matching: "updated").count == 1)
    }

    @Test func suggestionsIncludeUnvisitedBookmarksAndDecodeEscapes() throws {
        let page = try #require(URL(string: "https://example.org/istanbul%20guide"))
        let bookmark = Bookmark.site("Travel", page)
        let hits = history.suggestions(for: "guide istanbul", bookmarks: Bookmarks.index([bookmark]))
        #expect(hits.map(\.url) == [page])
        #expect(hits.first?.kind == .bookmark)
        history.take(page, title: "Travel", count: 2, last: Date())
        let visited = history.suggestions(for: "guide istanbul", bookmarks: Bookmarks.index([bookmark]))
        #expect(visited.map(\.url) == [page])
        #expect(visited.first?.kind == .visited)
    }

    @Test func filteredDayBoundaries() throws {
        let start = Calendar.current.startOfDay(for: Date())
        for i in [-1, 0, 1, 2] {
            let url = try #require(URL(string: "https://example.org/\(i)"))
            history.take(url, title: i == 1 ? "Skip" : "Keep", count: 1, last: start.addingTimeInterval(Double(i)))
        }
        let rows = HistoryPanel.listed(history.everything(matching: "keep"))
        let shapes = rows.map { row in
            switch row.kind {
            case .day: return "day"
            case .trace(_, let first, let last): return "\(first)-\(last)"
            }
        }
        #expect(shapes == ["day", "true-false", "false-true", "day", "true-true"])
    }

    @Test func hostRankingKeepsBoundariesAndPrefixPriority() throws {
        let now = Date()
        for host in ["forzxy.invalid", "example.invalid", "sub.zxy.invalid", "zxy.invalid"] {
            let url = try #require(URL(string: "https://\(host)/path"))
            history.take(url, title: host == "example.invalid" ? "Zxy" : "", count: 1, last: now)
        }
        let result = history.suggestions(for: "zxy")
        #expect(result.compactMap { $0.url.host() } == [
            "zxy.invalid", "sub.zxy.invalid", "example.invalid", "forzxy.invalid"
        ])
        #expect(!history.suggestions(for: "z").contains { $0.url.host() == "forzxy.invalid" })
        #expect(history.suggestions(for: "zx").contains { $0.url.host() == "forzxy.invalid" })
        #expect(!history.suggestions(for: "at").contains { $0.url.host() == "forzxy.invalid" })
    }

    @Test func bookmarkIndexTracksNestedEditsAndDuplicateRemoval() throws {
        let bookmarks = Bookmarks(file: nil)
        let url = try #require(URL(string: "https://example.org/page"))
        let first = Bookmark.site("Initial", url)
        let duplicate = Bookmark.site("Second", url)
        bookmarks.take([.folder("Folder", [.folder("Inner", [first])]), duplicate], from: "Fixture")
        let key = History.key(for: url)
        #expect(bookmarks.suggestionPlaces.count == 1)
        #expect(bookmarks.suggestionPlaces[key]?.title == "Initial")
        bookmarks.update(first.id, title: "Updated", url: nil)
        #expect(bookmarks.suggestionPlaces[key]?.title == "Updated")
        bookmarks.remove(first.id)
        #expect(bookmarks.suggestionPlaces[key]?.title == "Second")
        bookmarks.update(duplicate.id, title: nil, url: "https://example.org/moved")
        #expect(bookmarks.suggestionPlaces[key] == nil)
        #expect(bookmarks.suggestionPlaces["example.org/moved"]?.title == "Second")
        bookmarks.remove(duplicate.id)
        #expect(bookmarks.suggestionPlaces.isEmpty)
    }

    @Test func unicodeQueriesKeepAccentFolding() throws {
        let url = try #require(URL(string: "https://example.org/guide"))
        history.take(url, title: "Çağrı İstanbul 東京", count: 1, last: Date())
        for query in ["ÇAĞRI", "cagri", "i̇stanbul", "東京", "İstanbul çağrı"] {
            #expect(history.suggestions(for: query).first?.url == url)
        }
    }

    @Test func folderDestinationsFollowEditsAndExcludeDescendants() throws {
        let marks = Bookmarks(file: nil)
        let site = Bookmark.site("Page", try #require(URL(string: "https://example.org/page")))
        let nested = Bookmark.folder("Inner", [site])
        let outer = Bookmark.folder("Outer", [nested])
        let other = Bookmark.folder("Other", [])
        marks.take([outer, other], from: "Fixture")
        #expect(marks.count == 1)
        #expect(marks.destinations(for: site).map(\.depth) == [0, 1, 0])
        #expect(marks.destinations(for: outer).map(\.node.id) == [other.id])
        #expect(marks.destinations(for: other).map(\.node.id) == [outer.id, nested.id])
        marks.move(nested.id, into: other.id)
        #expect(marks.destinations(for: other).map(\.node.id) == [outer.id])
        marks.update(other.id, title: "Renamed", url: nil)
        #expect(marks.folders.map(\.node.title) == ["Outer", "Renamed", "Inner"])
        marks.remove(other.id)
        #expect(marks.folders.map(\.node.id) == [outer.id])
        #expect(marks.count == 0)
    }

    @Test func diskLimitKeepsStrongestVisitsAndClearWins() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = History(file: file)
        let now = Date()
        for i in 1...10_001 {
            let url = try #require(URL(string: "https://example.org/\(i)"))
            store.take(url, title: "Page \(i)", count: i, last: now)
        }
        store.settle()
        store.flush()
        let kept = History(file: file).everything()
        #expect(kept.count == 10_000)
        #expect(kept.map(\.count).min() == 2)
        #expect(kept.map(\.count).max() == 10_001)
        store.forget()
        #expect(History(file: file).everything().isEmpty)
        store.take(try #require(URL(string: "https://example.org/new")), title: "New", count: 1, last: now)
        store.settle()
        store.flush()
        #expect(History(file: file).everything().map(\.title) == ["New"])
    }
}
