import Foundation
import Synchronization
import Testing
@testable import ReedCore

@Test func retriesBackOffOnlyForFailuresThatMayPass() {
    var failures = 0
    #expect(SaveRetry.wait(after: URLError(.notConnectedToInternet), failures: &failures) == SaveRetry.offlineWait)
    #expect(failures == 0)
    #expect(SaveRetry.wait(after: ReedError.httpStatus(404), failures: &failures) == nil)
    #expect(SaveRetry.wait(after: ReedError.unsupportedContent, failures: &failures) == nil)
    #expect(failures == 0)
    let waits = (0..<SaveRetry.backoff.count).map { _ in SaveRetry.wait(after: ReedError.httpStatus(503), failures: &failures) }
    #expect(waits == SaveRetry.backoff)
    #expect(SaveRetry.wait(after: URLError(.timedOut), failures: &failures) == nil)
}

@MainActor @Test func savesWaitThroughABusySiteThenFailForGood() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubServer.self]
    let library = try Library(root: root, downloader: ArticleDownloader(session: URLSession(configuration: configuration)))
    defer { StubServer.respond = nil }

    StubServer.respond = { _ in .failure(URLError(.notConnectedToInternet)) }
    let article = try library.add("https://stub.test/story")
    await library.idle()
    guard case .waiting(_, 0, "Waiting for a connection to save.") = article.saveState else { Issue.record("\(article.saveState)"); return }

    StubServer.respond = { _ in .success(503) }
    library.retryWaiting()
    await library.idle()
    guard case .waiting(_, 1, let reason) = article.saveState, reason.contains("503") else { Issue.record("\(article.saveState)"); return }
    #expect(library.retryWake != nil)

    StubServer.respond = { _ in .success(404) }
    library.retryWaiting()
    await library.idle()
    guard case .failed(let reason) = article.saveState, reason.contains("404") else { Issue.record("\(article.saveState)"); return }
}

@MainActor @Test func launchingTriesWaitingSavesAgain() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try Library(root: root)
    let article = try library.add("https://reed.invalid/story")
    await library.idle()
    article.saveState = .waiting(until: .distantFuture, failures: 2, reason: "")
    library.save()
    let reopened = try Library(root: root)
    #expect(reopened.articles.first?.saveState == .queued(failures: 2))
    await reopened.idle()
}

@MainActor @Test func interruptedPreviewStaysSearchableAndRetriesAfterGoingOffline() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PreviewServer.self]
    let library = try Library(root: root, downloader: ArticleDownloader(session: URLSession(configuration: config)))
    library.siteFeeds["preview.test"] = []
    PreviewServer.phase.withLock { $0 = .stall }
    let article = try library.add("https://preview.test/story")
    let deadline = ContinuousClock.now + .seconds(5)
    while PreviewServer.phase.withLock({ $0 }) != .fetchingImage && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    library.pauseDownloads()
    await library.idle()
    let preview = try #require(library.contentURL(for: article))
    try #require(article.state == .queued && article.missingImageCount == 1)

    PreviewServer.phase.withLock { $0 = .offline }
    library.resumeDownloads()
    await library.idle()
    #expect(article.isWaitingToRetry && article.downloadedAt == nil)
    #expect(library.contentURL(for: article) == preview)
    #expect(try !String(contentsOf: preview, encoding: .utf8).contains("Saving image"))
    let searchDeadline = ContinuousClock.now + .seconds(2)
    while await library.search("Blueberry").isEmpty && ContinuousClock.now < searchDeadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(await library.search("Blueberry").map(\.id) == [article.id])

    PreviewServer.phase.withLock { $0 = .online }
    library.retryWaiting()
    await library.idle()
    #expect(article.state == .ready && article.imageCount == 1 && article.downloadedAt != nil)
    #expect(library.contentURL(for: article) != preview)
}

private final class PreviewServer: URLProtocol {
    enum Phase { case stall, fetchingImage, offline, online }
    static let phase = Mutex(Phase.stall)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let phase = Self.phase.withLock { $0 }
        if phase == .offline {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let image = request.url!.path == "/figure.png"
        if image && phase == .stall {
            Self.phase.withLock { $0 = .fetchingImage }
            return
        }
        let html = "<html><body><article><p>" + String(repeating: "Blueberry tarts and apple pie. ", count: 60)
            + "</p><img src='/figure.png' alt='pie'></article></body></html>"
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": image ? "image/png" : "text/html"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: image ? Data([0x89, 0x50, 0x4e, 0x47]) : Data(html.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class StubServer: URLProtocol {
    nonisolated(unsafe) static var respond: ((URLRequest) -> Result<Int, URLError>)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        switch Self.respond?(request) ?? .success(500) {
        case .success(let status):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "text/plain"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

@MainActor @Test func aHostThatDoesNotAnswerIsAskedForFewOfItsImages() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ImageServer.self]
    let library = try Library(root: root, downloader: ArticleDownloader(session: URLSession(configuration: configuration)))
    let images = (0..<12).map { index in
        ExtractedArticle.Image(url: "https://\(index.isMultiple(of: 3) ? "good" : "slow").test/\(index).png", filename: "\(index).png", alt: "")
    }
    let directory = try library.storage.createStagingDirectory()
    let page = try #require(URL(string: "https://good.test/story"))
    let result = try await library.saveImages(images, pageURL: page, into: directory) { _ in }
    #expect(result.missing(in: images).map(\.filename) == images.filter { $0.url.contains("slow") }.map(\.filename))
    #expect(ImageServer.slowRequests.withLock { $0 } <= Library.imageFetches + 1)
    for index in stride(from: 0, to: 12, by: 3) {
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(index).png").path))
    }
}

@MainActor @Test func arxivPapersCanSaveFiguresPastTheUsualImageLimit() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ImageServer.self]
    let library = try Library(root: root, downloader: ArticleDownloader(session: URLSession(configuration: configuration)))
    let images = (0..<47).map { index in
        ExtractedArticle.Image(url: "https://good.test/\(index).png", filename: "\(index).png", alt: "")
    }
    for (address, count) in [("https://arxiv.org/abs/2511.08544", 47), ("https://good.test/abs/story", 40)] {
        let page = try #require(URL(string: address))
        let directory = try library.storage.createStagingDirectory()
        let result = try await library.saveImages(images, pageURL: page, into: directory) { _ in }
        #expect(result.missing(in: images).map(\.filename) == images.dropFirst(count).map(\.filename))
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(Set(files) == Set(images.prefix(count).map(\.filename)))
    }
}

@Test func largeDownloadsAreGivenTimeBySize() {
    #expect(ArticleDownloader.Receiver.time(for: 1024) == ArticleDownloader.Receiver.leastTime)
    // A 64MB PDF on a connection managing 64KB a second.
    #expect(ArticleDownloader.Receiver.time(for: 64 * 1024 * 1024) >= 1024)
}

@MainActor @Test func replacedVersionsAreKeptWhileOpen() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try Library(root: root)
    let id = UUID(), version = UUID().uuidString
    let folder = library.storage.articleDirectory(id).appendingPathComponent(version, isDirectory: true)
    let audio = library.storage.audioDirectory(id, version: version, voice: "voice")
    for url in [folder, audio] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

    library.retained = [id]
    library.retire(version, of: .article(id), heldBy: [id])
    #expect(FileManager.default.fileExists(atPath: folder.path))
    library.retained = [UUID()]
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    #expect(!FileManager.default.fileExists(atPath: audio.path))
}

@Test func leftoverVersionsGoButNotTheCurrentOneOrNewerOnes() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let current = UUID().uuidString, leftover = UUID().uuidString
    for name in [current, leftover, "Discussions"] {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    let before = Date.now.addingTimeInterval(1)
    let newer = UUID().uuidString
    try FileManager.default.createDirectory(at: directory.appendingPathComponent(newer), withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.creationDate: before.addingTimeInterval(60)], ofItemAtPath: directory.appendingPathComponent(newer).path)
    ArticleStorage.removeVersions(in: directory, except: current, madeBefore: before)
    let left = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    #expect(left == [current, "Discussions", newer])
}

@Test func audioNotListenedToLatelyGoesButTheRestStays() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = try ArticleStorage(root: root)
    let stale = UUID(), heard = UUID(), book = UUID(), version = UUID().uuidString
    let staleAudio = storage.audioDirectory(stale, version: version, voice: "voice")
    let heardAudio = storage.audioDirectory(heard, version: version, voice: "voice")
    let bookAudio = storage.audioDirectory(.chapter(book: book, index: 0), version: version, voice: "voice")
    for url in [staleAudio, heardAudio, bookAudio, storage.articleDirectory(stale).appendingPathComponent(version)] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    let longAgo = Date.now.addingTimeInterval(-30 * 24 * 60 * 60)
    for location in [ReadableLocation.article(stale), .article(heard), .chapter(book: book, index: 0)] {
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: storage.audioRoot(location).path)
    }
    storage.noteListened(.article(heard))
    storage.removeAudio(unheardSince: Date.now.addingTimeInterval(-60))
    #expect(!FileManager.default.fileExists(atPath: storage.audioRoot(.article(stale)).path))
    #expect(!FileManager.default.fileExists(atPath: storage.audioRoot(.chapter(book: book, index: 0)).path))
    #expect(FileManager.default.fileExists(atPath: storage.articleDirectory(stale).appendingPathComponent(version).path))
    #expect(FileManager.default.fileExists(atPath: heardAudio.path))
}

@MainActor @Test func retryOnlyFetchesMissingImagesAndKeepsThePreviousCopyOnFailure() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RetryServer.self]
    let library = try Library(root: root, downloader: ArticleDownloader(session: URLSession(configuration: config)))
    library.describesImages = false
    library.siteFeeds["retry.test"] = []
    let article = try library.add("https://retry.test/story")
    await library.idle()
    #expect(article.imageCount == 2 && article.missingImageCount == 1)
    #expect(article.imageFailureSummary?.contains("HTTP 503") == true)
    let first = try #require(library.contentURL(for: article))
    let original = try Data(contentsOf: first)
    // An older download has no retry plan. A worse refresh must leave it untouched.
    let plan = first.deletingLastPathComponent().appendingPathComponent("Retry.json")
    let backup = root.appendingPathComponent("plan")
    try FileManager.default.moveItem(at: plan, to: backup)
    RetryServer.state.withLock { $0 = (.refresh, []) }
    library.retry(article)
    await library.idle()
    #expect(library.contentURL(for: article) == first && article.imageCount == 2)
    #expect(library.errorMessage == ReedError.incompleteRefresh.localizedDescription)
    library.errorMessage = nil
    try FileManager.default.moveItem(at: backup, to: plan)
    // The article and its two good images are no longer available.
    RetryServer.state.withLock { $0 = (.offline, []) }
    library.retry(article)
    await library.idle()
    #expect(RetryServer.state.withLock { $0.paths } == ["/3.png"])
    #expect(article.imageCount == 2 && article.missingImageCount == 1)
    let current = try #require(library.contentURL(for: article))
    #expect(current == first)
    #expect(try Data(contentsOf: current) == original)
    RetryServer.state.withLock { $0 = (.recovered, []) }
    library.retry(article)
    await library.idle()
    #expect(RetryServer.state.withLock { $0.paths } == ["/3.png"])
    #expect(article.state == .ready && article.imageCount == 3 && article.imageFailureSummary == nil)
    let complete = try #require(library.contentURL(for: article))
    for i in 0..<3 {
        let file = complete.deletingLastPathComponent().appendingPathComponent("image-\(i)")
        #expect(try Data(contentsOf: file).last == UInt8(i + 1))
    }
    // A full refresh with no images available must not replace a good copy either.
    RetryServer.state.withLock { $0 = (.refresh, []) }
    library.retry(article)
    await library.idle()
    #expect(article.state == .ready && library.contentURL(for: article) == complete)
    #expect(library.errorMessage == ReedError.incompleteRefresh.localizedDescription)
}

private final class RetryServer: URLProtocol {
    enum Phase { case initial, offline, recovered, refresh }
    static let state = Mutex<(phase: Phase, paths: [String])>((.initial, []))

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let phase = Self.state.withLock { state in
            if url.path == "/story" || url.pathExtension == "png" { state.paths.append(url.path) }
            return state.phase
        }
        let image = UInt8(url.deletingPathExtension().lastPathComponent)
        let ok = switch phase {
        case .initial: image != 3
        case .offline: false
        case .recovered: image == 3
        case .refresh: image == nil
        }
        let response = HTTPURLResponse(url: url, statusCode: ok ? 200 : 503, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": image == nil ? "text/html" : "image/png"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let image {
            client?.urlProtocol(self, didLoad: Data([0x89, 0x50, 0x4e, 0x47, image]))
        } else {
            let prose = String(repeating: "<p>A study of trees, their leaves and the life of a forest over the last hundred years.</p>", count: 12)
            let pictures = (1...3).map { "<figure><img src='/\($0).png' alt='Tree \($0)'></figure>" }.joined()
            client?.urlProtocol(self, didLoad: Data("<html><body><article>\(prose)\(pictures)\(prose)</article></body></html>".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor @Test func oneTimeoutDoesNotSkipOtherImagesAndTheByteBudgetIsEnforced() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ImageServer.self]
    let library = try Library(root: root, downloader: ArticleDownloader(session: URLSession(configuration: config)))
    let page = try #require(URL(string: "https://good.test/story"))
    let images = (0..<12).map { i in ExtractedArticle.Image(url: "https://good.test/img\(i)", filename: "img\(i)", alt: "") }
    let files = try library.storage.createStagingDirectory()
    let result = try await library.saveImages(images, pageURL: page, into: files) { _ in }
    #expect(result.failures == ["img0": .timeout])
    let small = try library.storage.createStagingDirectory()
    let limited = try await library.saveImages(Array(images.dropFirst()), pageURL: page, into: small, remaining: 6) { _ in }
    #expect(limited.onlySizeFailures && limited.failures.count == 10 && limited.remaining == 2)
    #expect(limited.summary?.contains("64 MB") == true)
}

@MainActor @Test func aRetryGetsPastABatchOfFailedImagesAfterRelaunch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ImageServer.self]
    let downloader = ArticleDownloader(session: URLSession(configuration: config))
    do {
        let library = try Library(root: root, downloader: downloader)
        library.siteFeeds["gallery.test"] = []
        let article = try library.add("https://gallery.test/story")
        await library.idle()
        #expect(article.imageCount == 0 && article.missingImageCount == 41)
        #expect(article.imageFailureSummary?.contains("batch") == true)
    }
    let reopened = try Library(root: root, downloader: downloader)
    let article = try #require(reopened.articles.first)
    reopened.retry(article)
    await reopened.idle()
    #expect(article.imageCount == 1 && article.missingImageCount == 40)
    let page = try #require(reopened.contentURL(for: article))
    let large = page.deletingLastPathComponent().appendingPathComponent("image-40")
    #expect(try large.resourceValues(forKeys: [.fileSizeKey]).fileSize == 13 * 1024 * 1024)
}

private final class ImageServer: URLProtocol {
    static let slowRequests = Mutex(0)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let url = request.url, url.host == "gallery.test" {
            let story = url.path == "/story"
            let ok = story || url.path == "/41.png"
            let response = HTTPURLResponse(url: url, statusCode: ok ? 200 : 404, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": story ? "text/html" : "image/png"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if story {
                let body = (1...41).map { "<p>Here is another tree in the forest.</p><figure><img src='/\($0).png' alt='Tree \($0)'></figure>" }.joined()
                client?.urlProtocol(self, didLoad: Data("<html><body><article>\(body)</article></body></html>".utf8))
            } else if ok {
                client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 13 * 1024 * 1024))
            }
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if request.url?.path == "/img0" {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        if request.url?.host() == "slow.test" {
            Self.slowRequests.withLock { $0 += 1 }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [self] in
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            }
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/png"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data([0x89, 0x50, 0x4E, 0x47]))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor @Test func pausingPutsWhatWasBeingSavedBackInTheQueue() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SilentServer.self]
    let library = try Library(root: root, downloader: ArticleDownloader(session: URLSession(configuration: configuration)))
    let article = try library.add("https://stub.test/story")
    while article.saveState != .downloading(failures: 0) { await Task.yield() }
    #expect(library.hasPendingSaves)
    library.pauseDownloads()
    await library.idle()
    #expect(article.saveState == .queued(failures: 0))
}

@MainActor @Test func savingEverythingAddsWhatWasShared() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = ShareInbox(directory: root.appendingPathComponent("Inbox"))
    try inbox.deposit(URL(string: "https://reed.invalid/story")!)
    #expect(!inbox.isEmpty)
    let library = try Library(root: root.appendingPathComponent("Library"))
    await library.saveAll(from: inbox)
    #expect(inbox.isEmpty)
    #expect(library.articles.map(\.originalURL) == ["https://reed.invalid/story"])
    // Tried, and left to retry, as the host can't be found.
    guard case .waiting = library.articles.first?.saveState else { Issue.record("\(String(describing: library.articles.first?.saveState))"); return }
}

/// Never answers, so a save stays in progress until it's cancelled.
private final class SilentServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

@MainActor @Test func pausingLeavesRetriesForLater() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try Library(root: root)
    let article = try library.add("https://reed.invalid/story")
    await library.idle()
    guard case .waiting = article.saveState else { Issue.record("\(article.saveState)"); return }
    library.resumeDownloads()
    library.pauseDownloads()
    await library.idle()
    #expect(library.retryWake == nil)
}
