import Foundation
import Testing
@testable import ReedCore

@MainActor struct ListeningQueueTests {
    private func saved(_ name: String, in library: Library) throws -> Article {
        let article = Article(url: URL(string: "https://reed.invalid/\(name)")!)
        let staging = try library.storage.createStagingDirectory()
        try "<p>\(name)</p>".write(to: staging.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try library.storage.commit(staging: staging, id: article.id, version: "v1")
        article.contentVersion = "v1"
        article.saveState = .saved
        library.container.mainContext.insert(article)
        library.place(article, as: .saved(favorite: false))
        library.save()
        return article
    }

    @Test func orderedOnceAndKeptAcrossLaunches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library(root: root)
        let a = try saved("a", in: library)
        let b = try saved("b", in: library)
        let c = try saved("c", in: library)
        b.missingImageCount = 1
        for article in [a, b, c, b] { library.enqueue(article) }
        #expect(library.listeningQueue == [a, b, c])
        library.moveInListeningQueue(from: [0, 2], to: 3)
        #expect(library.listeningQueue == [b, a, c])
        library.enqueue(c, at: 0)
        #expect(library.listeningQueue == [c, b, a])
        library.removeFromListeningQueue(a)
        #expect(library.listeningQueue == [c, b])
        let reopened = try Library(root: root)
        #expect(reopened.listeningQueue.map(\.id) == [c.id, b.id])
        reopened.clearListeningQueue()
        let cleared = try Library(root: root)
        #expect(cleared.listeningQueue.isEmpty)
        #expect(cleared.articles.count == 3)
    }

    @Test func removingArticlesAndUndoingRestoresTheirPlace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library(root: root)
        let a = try saved("a", in: library)
        let b = try saved("b", in: library)
        library.enqueue(a)
        library.enqueue(b)
        let pending = try #require(library.deleteUndoably(a))
        #expect(library.listeningQueue == [b])
        library.undo(pending)
        #expect(library.listeningQueue == [a, b])
        let removal = try #require(library.removeFromLibrary(a))
        library.enqueue(a)
        #expect(library.listeningQueue == [b])
        library.undo(removal)
        #expect(library.listeningQueue == [a, b])
        library.delete(b)
        #expect(library.listeningQueue == [a])
        await library.idle()
    }

    @Test func incompleteDownloadsAndStaleIDsStayOut() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library(root: root)
        let article = try saved("a", in: library)
        library.enqueue(Article(url: URL(string: "https://reed.invalid/waiting")!))
        #expect(library.listeningQueue.isEmpty)
        let ids = [UUID(), article.id, article.id]
        try JSONEncoder().encode(ids).write(to: root.appendingPathComponent("ListeningQueue.json"))
        let reopened = try Library(root: root)
        #expect(reopened.listeningQueue.map(\.id) == [article.id])
    }
}
