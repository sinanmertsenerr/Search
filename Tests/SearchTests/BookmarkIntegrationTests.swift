import Foundation
import Testing
@testable import Search

@MainActor
struct BookmarkIntegrationTests {
    @Test func undoRestoresFolderOrderAndSearchResults() throws {
        let store = Bookmarks(file: nil)
        let group = store.addFolder("Projects")
        let first = store.addFolder("First", into: group.id)
        let second = store.addFolder("Second", into: group.id)
        let url = try #require(URL(string: "https://example.org/guide"))
        let site = try #require(store.add(url, title: "Guide", into: first.id))
        #expect(store.add(url, title: "Duplicate") == nil)
        #expect(store.search("first guide").first?.id == site.id)
        #expect(store.suggestionPlaces.count == 1)
        #expect(store.count == 1)
        let removed = try #require(store.remove(first.id))
        #expect(store.folders.map { $0.node.id } == [group.id, second.id])
        #expect(store.suggestionPlaces.isEmpty)
        #expect(store.count == 0)
        store.restore(removed)
        #expect(store.folders.map { $0.node.id } == [group.id, first.id, second.id])
        #expect(store.suggestionPlaces[History.key(for: url)]?.title == "Guide")
        #expect(store.count == 1)
        store.move(site.id, into: second.id)
        #expect(store.search("first guide").isEmpty)
        #expect(store.search("second guide").first?.id == site.id)
    }

    @Test func previouslySavedBookmarksLoadWithoutTimestamps() throws {
        let url = try #require(URL(string: "https://example.org/old"))
        var saved = Bookmark.site("Old", url)
        saved.addedAt = nil
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode([saved]).write(to: file)
        let store = Bookmarks(file: file)
        #expect(store.find(url: url)?.node == saved)
        #expect(store.recentSites().first?.id == saved.id)
    }
}
