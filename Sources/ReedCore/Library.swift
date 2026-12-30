import Foundation
import Network
import Observation
import os
import SwiftData

@MainActor @Observable
public final class Library {
    /// The saved articles, newest first. `place(_:as:)` keeps this and `cached` to each article's `membership`.
    public internal(set) var articles: [Article] = []
    /// Front-page stories and recent feed entries downloaded ahead to read offline, kept outside the
    /// library until saved, in the order they're downloaded.
    public internal(set) var cached: [Article] = []
    /// Cached articles kept even once they are no longer wanted, such as the one being read.
    public var retained: Set<UUID> = [] { didSet { removeClosedVersions() } }
    /// Replaced versions kept while they're open.
    @ObservationIgnored var retiredVersions: Set<RetiredVersion> = []
    /// Articles deleted from the library whose delete can still be undone, so they aren't erased yet.
    @ObservationIgnored var pendingDeletes: Set<UUID> = []
    /// The current undo offer for each removal from Discover. A later removal supersedes the earlier one.
    @ObservationIgnored var pendingRemovals: [UUID: UUID] = [:]
    public var errorMessage: String?
    /// The article or book being saved to the library, and how far along it is. Caching ahead goes unreported.
    public internal(set) var saving: SaveProgress?
    /// Image progress of the article being saved, such as "Saving image 2 of 5…".
    public internal(set) var imageActivity: String?
    /// The front page last fetched from each source, kept between launches.
    public internal(set) var frontPages: [ExternalSource: FrontPage] = [:]
    /// Subscribed feeds, in the order they were added.
    public internal(set) var feeds: [Feed] = [] { didSet { feedItems = Self.river(of: feeds) } }
    /// Entries from every feed, newest first, each link only once.
    public internal(set) var feedItems: [SourceItem] = []
    /// When the feeds were last looked at, so what has arrived since can be told apart.
    public internal(set) var feedsVisitedAt: Date?
    public internal(set) var refreshingFeeds = false
    /// The feeds found on each site something was saved from, by domain; empty where it has none.
    public internal(set) var siteFeeds: [String: [FeedCandidate]] = [:]
    @ObservationIgnored var lookingForSiteFeeds: Set<String> = []
    /// Books added from EPUB files, most recently added first.
    public internal(set) var books: [Book] = []
    /// Saved articles grouped into series, in the order they were made.
    public internal(set) var series: [Series] = []
    /// Saved articles still to be played, in listening order.
    public internal(set) var listeningQueue: [Article] = []
    /// What's been read, kept after it leaves the library.
    public internal(set) var readingRecords: [ReadingRecord] = []
    /// Advances whenever the search index changes, so searches can be rerun.
    public internal(set) var searchRevision = 0
    public let container: ModelContainer
    public let storage: ArticleStorage
    let downloader: ArticleDownloader
    let extractor = ArticleExtractor()
    let renderer = PageRenderer()
    let searchIndex: SearchIndex
    var worker: Task<Void, Never>?
    /// A resume requested while the cancelled worker is still putting its work back in the queue.
    @ObservationIgnored var restartAfterCancellation = false
    /// Wakes the worker when the next save waiting to be retried is due.
    var retryWake: Task<Void, Never>?
    @ObservationIgnored var networkMonitor: NWPathMonitor?
    /// Whether the network was last seen reachable; nil until it has been looked at.
    @ObservationIgnored var connected: Bool?
    var progressSave: Task<Void, Never>?
    /// Whether saving describes pictures with the on-device model. Off while Reed is in the background, where the
    /// model is slow and rate limited; pictures left undescribed are described once it's back on.
    @ObservationIgnored public var describesImages = true {
        didSet { if describesImages && !oldValue { resumeDownloads() } }
    }
    /// How many times each shared item has failed to be added, by its file name in the inbox.
    @ObservationIgnored var inboxFailures: [String: Int] = [:]
    struct PassageKey: Hashable { let content: URL, title: String }
    @ObservationIgnored var speechCache: [PassageKey: Speech] = [:]
    @ObservationIgnored var addingShared = false
    /// Something more was shared while the inbox was being emptied.
    @ObservationIgnored var inboxChanged = false
    static let inboxAttempts = 3

    public init(root: URL? = nil, downloader: ArticleDownloader = ArticleDownloader()) throws {
        let root = try root ?? ArticleStorage.defaultRoot()
        storage = try ArticleStorage(root: root)
        self.downloader = downloader
        let configuration = ModelConfiguration(url: root.appendingPathComponent("Library.store"))
        container = try ModelContainer(for: Article.self, Book.self, BookChapter.self, ReadingRecord.self, ReadingDay.self,
                                       configurations: configuration)
        searchIndex = try SearchIndex(url: root.appendingPathComponent("Search.sqlite"))
        var stored = try container.mainContext.fetch(FetchDescriptor<Article>(sortBy: [SortDescriptor(\.savedAt, order: .reverse)]))
        // Let go of while downloading, and Reed closed before the download settled.
        let discarded = stored.filter { $0.membership == .discarded }
        stored.removeAll { $0.membership == .discarded }
        for article in discarded { erase(article) }
        articles = stored.filter(\.membership.isSaved)
        cached = stored.filter(\.isCached)
        try storage.cleanStaging()
        for article in stored {
            switch article.saveState {
            // Opening Reed is as good a time as any to try again.
            case .downloading(let failures), .waiting(_, let failures, _): article.saveState = .queued(failures: failures)
            case .saved where contentURL(for: article) == nil: article.saveState = .failed(reason: ReedError.damagedArticle.localizedDescription)
            // Older versions could mark an interrupted preview as saved when resuming offline.
            case .saved where article.downloadedAt == nil && article.missingImageCount > 0: article.saveState = .queued(failures: 0)
            default: break
            }
        }
        books = try container.mainContext.fetch(FetchDescriptor<Book>(sortBy: [SortDescriptor(\.addedAt, order: .reverse)]))
        for book in books {
            if book.state == .downloading { book.state = .queued }
            // Converted again from the EPUB kept with it.
            if book.state.isReadable && !hasContent(book) { book.state = .queued }
        }
        try container.mainContext.save()
        try loadReadingRecords()
        for source in ExternalSource.allCases {
            if let data = try? Data(contentsOf: Self.frontPageURL(root: root, source: source)),
               let page = try? JSONDecoder().decode(FrontPage.self, from: data) {
                frontPages[source] = page
            }
        }
        if let store = Self.restore(FeedStore.self, from: Self.feedsURL(root: root)) {
            feeds = store.feeds
            feedItems = Self.river(of: feeds)
            feedsVisitedAt = store.visitedAt
        }
        siteFeeds = Self.restore([String: [FeedCandidate]].self, from: Self.siteFeedsURL(root: root)) ?? [:]
        if let stored = Self.restore([Series].self, from: Self.seriesURL(root: root)) {
            let saved = Set(articles.map(\.id))
            series = stored.map { var series = $0; series.parts.removeAll { !saved.contains($0) }; return series }
                .filter { !$0.parts.isEmpty }
        }
        restoreListeningQueue()
        syncCache()
        syncSearch()
        removeLeftoverVersions()
        removeUnheardAudio()
    }

    /// What was saved at `url`, or nil if nothing was. A file that can't be read is moved aside to
    /// `<name>.unreadable` rather than left to be overwritten by the next save.
    static func restore<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let value = try? JSONDecoder().decode(type, from: data) { return value }
        let aside = url.appendingPathExtension("unreadable")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
        return nil
    }

    /// `discussion` is where the link was found being discussed, if it was.
    @discardableResult public func add(_ input: String, discussion: URL? = nil) throws -> Article {
        let url = try ArticleURL.parse(input)
        if let existing = article(at: url) { note(discussion, of: existing); save(); return existing }
        if let cached = cachedArticle(at: url) { note(discussion, of: cached); keep(cached); return cached }
        let article = Article(url: url)
        note(discussion, of: article)
        container.mainContext.insert(article)
        do { try container.mainContext.save() }
        catch { container.mainContext.delete(article); throw error }
        place(article, as: .saved(favorite: false))
        reindex(article)
        resumeDownloads()
        return article
    }

    /// The saved article for `url`, whether saved from that link or redirected to it.
    public func article(at url: URL) -> Article? {
        let address = ArticleAddress(url)
        return articles.first { address.matches($0) }
    }

    public func cachedArticle(at url: URL) -> Article? {
        let address = ArticleAddress(url)
        return cached.first { address.matches($0) }
    }

    /// The copy of `url` to read: the saved one, else the cached one, cached now if need be.
    public func readable(at url: URL, discussion: URL? = nil) -> Article? {
        if let saved = article(at: url) { note(discussion, of: saved); save(); return saved }
        let article: Article
        if let existing = cachedArticle(at: url) {
            article = existing
            note(discussion, of: article)
            switch article.saveState {
            case .failed: article.saveState = .queued(failures: 0)
            case .waiting(_, let failures, _): article.saveState = .queued(failures: failures)
            default: break
            }
            save()
        } else {
            article = Article(url: url)
            note(discussion, of: article)
            article.membership = .cached
            container.mainContext.insert(article)
            do { try container.mainContext.save() }
            catch { container.mainContext.delete(article); errorMessage = error.localizedDescription; return nil }
        }
        // Cached articles download in order, so the one being opened goes first.
        place(article, as: .cached)
        resumeDownloads()
        return article
    }

    /// Moves a cached or discarded article into the library, without downloading it again.
    public func keep(_ article: Article, asFavorite favorite: Bool = false) {
        guard !article.membership.isSaved else { return }
        pendingRemovals[article.id] = nil
        article.savedAt = .now
        if case .failed = article.saveState { article.saveState = .queued(failures: 0) }
        place(article, as: .saved(favorite: favorite))
        save()
        reindex(article)
        if article.state.isReadable { lookForSiteFeeds(of: article) }
        resumeDownloads()
    }

    /// Takes the article out of the library but keeps its copy cached, so it stays readable while it is open
    /// or still wanted in the cache. Undo or commit the removal when the offer ends.
    @discardableResult public func removeFromLibrary(_ article: Article) -> Removal? {
        guard article.membership.isSaved, let index = articles.firstIndex(where: { $0.id == article.id }) else { return nil }
        let series = series(of: article)
        let removal = Removal(article: article, membership: article.membership, index: index,
                              series: series, part: series?.parts.firstIndex(of: article.id),
                              queueIndex: listeningQueue.firstIndex(of: article))
        pendingRemovals[article.id] = removal.token
        place(article, as: .cached)
        save()
        removeFromSeries(article)
        let id = article.id
        updateSearch { try await $0.remove(id) }
        return removal
    }

    public func delete(_ article: Article) {
        guard article.membership.isSaved else { return }
        // One downloading goes from the library now, and is erased once its download settles, leaving nothing behind.
        if article.state == .downloading {
            place(article, as: .discarded)
            save()
        } else if !erase(article) { return }
        removeFromSeries(article)
    }

    /// Sets the article's membership, moving it to the front of the list that holds articles with it.
    func place(_ article: Article, as membership: Membership) {
        if !membership.isSaved { removeFromListeningQueue(article) }
        article.membership = membership
        articles.removeAll { $0.id == article.id }
        cached.removeAll { $0.id == article.id }
        switch membership {
        case .saved: articles.insert(article, at: 0)
        case .cached: cached.insert(article, at: 0)
        case .discarded: break
        }
    }

    /// Whether the article's metadata is gone; leftover files are reported but don't count against it.
    @discardableResult func erase(_ article: Article) -> Bool {
        let id = article.id
        container.mainContext.delete(article)
        do { try container.mainContext.save() } catch { errorMessage = error.localizedDescription; return false }
        removeFromListeningQueue(article)
        articles.removeAll { $0.id == id }
        cached.removeAll { $0.id == id }
        updateSearch { try await $0.remove(id) }
        do { try storage.removeArticle(id) } catch { errorMessage = error.localizedDescription }
        return true
    }

    /// Favoriting a cached article saves it, so it isn't dropped from the cache.
    public func toggleFavorite(_ article: Article) {
        if case .saved(let favorite) = article.membership {
            article.membership = .saved(favorite: !favorite)
            save()
        } else {
            keep(article, asFavorite: true)
        }
    }

    public func setRead(_ read: Bool, for articles: [Article]) {
        for article in articles {
            article.isRead = read
            if read { noteFinished(article) }
        }
        save()
    }

    public func open(_ article: Article) {
        guard article.openedAt == nil else { return }
        article.openedAt = .now
        save()
    }

    public func toggleRead(_ readable: any Readable) {
        readable.isRead.toggle()
        if readable.isRead { noteFinished(readable) }
        save()
    }

    /// While `listening`, the words aren't counted as read; narration counts them as it goes.
    public func updateProgress(_ readable: any Readable, value: Double, listening: Bool = false) {
        guard value.isFinite else { return }
        readable.progress = min(max(value, 0), 1)
        if !listening { creditReading(readable, through: readable.progress) }
        if value >= 0.95 {
            readable.isRead = true
            noteFinished(readable)
        }
        progressSave?.cancel()
        progressSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            self?.save()
        }
    }

    public func save() {
        do { try container.mainContext.save() } catch { errorMessage = error.localizedDescription }
    }

    public func contentURL(for readable: any Readable) -> URL? {
        guard let version = readable.contentVersion else { return nil }
        let url = storage.contentURL(readable.location, version: version)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The first image saved with the article, or a chapter's book cover, if any.
    public func leadImage(for readable: any Readable) async -> URL? {
        if let chapter = readable as? BookChapter { return chapter.book.flatMap(cover(of:)) }
        guard let url = contentURL(for: readable) else { return nil }
        return await Self.firstImage(of: url)
    }

    nonisolated static func firstImage(of document: URL) async -> URL? {
        guard let html = try? String(contentsOf: document, encoding: .utf8), let source = ArticleHTML.firstImage(in: html) else { return nil }
        let image = document.deletingLastPathComponent().appendingPathComponent(source)
        return FileManager.default.fileExists(atPath: image.path) ? image : nil
    }

    public func search(_ text: String) async -> [SearchIndex.Match] {
        do { return try await searchIndex.search(text) } catch {
            Self.searchLog.error("Searching failed: \(error, privacy: .public)")
            return []
        }
    }

    static let searchLog = Logger(subsystem: "town.versary.reed", category: "Search")

    func reindex(_ article: Article) {
        let entry = searchEntry(for: article)
        updateSearch { try await $0.index(entry) }
    }

    /// Applies `change` to the index. If it fails, the whole index is brought up to date with the library instead.
    func updateSearch(_ change: @escaping @Sendable (SearchIndex) async throws -> Void) {
        Task { [weak self, searchIndex] in
            do {
                try await change(searchIndex)
                self?.searchRevision += 1
            } catch {
                Self.searchLog.error("Updating the search index failed: \(error, privacy: .public)")
                self?.syncSearch()
            }
        }
    }

    /// Brings the index up to date with the whole library.
    func syncSearch() {
        let entries = articles.map(searchEntry)
        Task { [weak self, searchIndex] in
            do { try await searchIndex.sync(entries) } catch {
                Self.searchLog.error("Syncing the search index failed: \(error, privacy: .public)")
            }
            self?.searchRevision += 1
        }
    }

    func searchEntry(for article: Article) -> SearchIndex.Entry {
        SearchIndex.Entry(id: article.id, version: article.contentVersion, title: article.title, author: article.author,
                          domain: article.domain, content: contentURL(for: article))
    }
}

/// X links can omit the author's handle. Keep the link for opening and sharing, but compare posts by ID.
enum ArticleAddress: Hashable {
    case link(String), post(String)

    init(_ url: URL) {
        self = Tweet.statusID(in: url).map(Self.post) ?? .link(url.absoluteString)
    }

    init(_ address: String) {
        self = URL(string: address).map(Self.init) ?? .link(address)
    }

    func matches(_ article: Article) -> Bool {
        switch self {
        case .link(let address): article.originalURL == address || article.resolvedURL == address
        case .post: ArticleAddress(article.originalURL) == self || article.resolvedURL.map(ArticleAddress.init) == self
        }
    }
}

extension Article {
    /// The addresses it's known by.
    var addresses: [ArticleAddress] { [ArticleAddress(originalURL)] + (resolvedURL.map { [ArticleAddress($0)] } ?? []) }
}
