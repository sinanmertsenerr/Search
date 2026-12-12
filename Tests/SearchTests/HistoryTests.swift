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
        let matches = history.suggestions(for: "library", limit: 3, bookmarks: [saved])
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
        let hits = history.suggestions(for: "guide istanbul", bookmarks: [bookmark])
        #expect(hits.map(\.url) == [page])
        #expect(hits.first?.kind == .bookmark)
        history.take(page, title: "Travel", count: 2, last: Date())
        let visited = history.suggestions(for: "guide istanbul", bookmarks: [bookmark])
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
}
