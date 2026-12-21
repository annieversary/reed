import Foundation
import Testing
@testable import ReedCore

// Each test uses a new temporary library and a local stand-in for FxTwitter.
private final class PostServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let post = #"{"status":{"id":"1002","url":"https://x.com/Reeder/status/1002","author":{"name":"Ree","screen_name":"Reeder"},"raw_text":{"text":"Blueberry pie"}}}"#
        client?.urlProtocol(self, didLoad: Data(post.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor struct LibraryDownloadTests {
    private let link = "https://x.com/reeder/status/1002"

    private func withLibrary(_ check: @MainActor (Library) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PostServer.self]
        let library = try Library(root: root, downloader: ArticleDownloader(session: URLSession(configuration: config)))
        try await check(library)
    }

    private func inFlight(_ library: Library) async throws -> Article {
        let article = try library.add(link)
        let deadline = ContinuousClock.now + .seconds(2)
        while article.state == .queued && ContinuousClock.now < deadline { await Task.yield() }
        try #require(article.state == .downloading)
        return article
    }

    @Test func immediateResumeRestartsCancelledWorker() async throws {
        try await withLibrary { library in
            let article = try await inFlight(library)
            library.pauseDownloads()
            library.resumeDownloads()
            await library.idle()
            #expect(article.state == .ready)
        }
    }

    @Test func anotherPauseCancelsThePendingRestart() async throws {
        try await withLibrary { library in
            let article = try await inFlight(library)
            library.pauseDownloads()
            library.resumeDownloads()
            library.pauseDownloads()
            await library.idle()
            #expect(article.state == .queued)
            #expect(library.retryWake == nil)
            library.resumeDownloads()
            await library.idle()
            #expect(article.state == .ready)
        }
    }

    @Test func undoAfterDownloadFinishesIndexesText() async throws {
        try await withLibrary { library in
            let article = try await inFlight(library)
            let pending = try #require(library.deleteUndoably(article))
            await library.idle()
            library.undo(pending)
            await library.idle()
            try #require(article.state == .ready)
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                if await library.search("Blueberry").contains(where: { $0.id == article.id }) { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("The restored post is readable but searching its text did not find it")
        }
    }

    @Test func editingPreservesUnreadableNotes() async throws {
        try await withLibrary { library in
            let article = try library.add(link)
            await library.idle()
            let file = library.storage.notesURL(article.id)
            let original = Data(#"{"overall":"My note","sentences":[{"text":"An annotation with no anchor"}]}"#.utf8)
            try original.write(to: file)
            library.setOverallNote("Edited", for: article)
            #expect(library.errorMessage != nil)
            library.setPictureNote("A picture", source: "1.jpg", alt: "", for: article)
            library.setNote("An edit", at: 0, sentence: 0, for: article)
            library.setOverallNote("", for: article)
            #expect(try Data(contentsOf: file) == original)

            let unknown = Data(#"{"annotations":["An older format"]}"#.utf8)
            try unknown.write(to: file)
            library.setOverallNote("New note", for: article)
            #expect(try Data(contentsOf: file) == unknown)
        }
    }

    @Test func cacheRefreshKeepsFilesWhileRemovalCanBeUndone() async throws {
        try await withLibrary { library in
            let article = try library.add(link)
            await library.idle()
            library.setOverallNote("Keep this", for: article)
            let notes = library.storage.notesURL(article.id)
            try #require(FileManager.default.fileExists(atPath: notes.path))
            let removal = try #require(library.removeFromLibrary(article))
            // A feed refresh drops this story from the set of articles cached ahead.
            library.syncCache()
            try #require(FileManager.default.fileExists(atPath: notes.path))
            library.undo(removal)
            #expect(library.articles.contains { $0.id == article.id })
            #expect(try JSONDecoder().decode(ReadableNotes.self, from: Data(contentsOf: notes)).overall == "Keep this")

            let committed = try #require(library.removeFromLibrary(article))
            library.commit(committed)
            library.syncCache()
            #expect(!FileManager.default.fileExists(atPath: notes.path))
        }
    }

    @Test func statusLinksShareOneArticle() async throws {
        try await withLibrary { library in
            let named = try library.add(link)
            await library.idle()
            let generic = try library.add("https://twitter.com/i/web/status/1002")
            await library.idle()
            #expect(named.id == generic.id)
        }
    }

    @Test func discoverCachesOneCopyAcrossPostLinks() async throws {
        try await withLibrary { library in
            let generic = try ArticleURL.parse("https://twitter.com/i/web/status/1002")
            let named = try ArticleURL.parse(link)
            let items = [generic, named].map {
                SourceItem(id: $0.absoluteString, title: "Post", url: $0, discussionURL: nil,
                           author: nil, points: nil, comments: nil, postedAt: nil)
            }
            library.frontPages[.lobsters] = FrontPage(items: items, fetchedAt: .now)
            library.syncCache()
            #expect(library.cached.count == 1)
            let cached = try #require(library.cachedArticle(at: named))
            let saved = try library.add(link)
            #expect(saved.id == cached.id)
            await library.idle()
            library.syncCache()
            #expect(library.cached.isEmpty)
            #expect(library.article(at: generic)?.id == saved.id)
            #expect(library.article(at: URL(string: "https://x.com/reeder/status/1003")!) == nil)
        }
    }
}
