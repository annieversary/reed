#if DEBUG && os(macOS)
import AppKit
import WebKit
#if SWIFT_PACKAGE
import ReedCore
#endif

// Runs the real macOS app, WebKit, downloader, and persistent store against a local fixture server.
// Only enabled in debug builds; uses an explicitly supplied, isolated library directory.
@MainActor enum SmokeTest {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(library: Library, narrator: Narrator) async {
        let arguments = ProcessInfo.processInfo.arguments
        func argument(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        var checks: [String] = []
        func check(_ condition: Bool, _ name: String) throws {
            guard condition else { throw Failure(message: name) }
            checks.append(name)
        }
        var failure: String?
        do {
            guard argument("--library-root") != nil else { throw Failure(message: "Smoke test requires an isolated library root") }
            if let base = argument("--smoke-url") {
                let rendered = try library.add(base + "/rendered")
                let figures = try library.add(base + "/figures-elsewhere")
                let article = try library.add(base + "/article")
                let duplicate = try library.add(base + "/article#section")
                try check(article.id == duplicate.id, "URL fragments do not create duplicate articles")
                let failed = try library.add(base + "/missing")
                let busy = try library.add(base + "/unavailable")
                let unsupported = try library.add(base + "/document.pdf")
                let paper = try library.add(base + "/paper.pdf")
                let deadline = Date().addingTimeInterval(90)
                while library.articles.contains(where: { ($0.state == .queued && !$0.isWaitingToRetry) || $0.state == .downloading }) && Date() < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try check(article.state == .partial, "Article text survives a missing image (\(article.saveState.reason ?? article.state.rawValue))")
                try check(article.imageCount == 1 && article.missingImageCount == 1, "One local image saved; one failed image reported")
                try check(article.title == "The art of paying attention", "Readability extracts the article title")
                try check(article.author == "Reed Studio", "Readability extracts the author")
                try check(article.resolvedURL == base + "/story", "Redirected source URL is retained")
                try check(failed.state == .failed && failed.saveState.reason?.contains("404") == true, "HTTP errors are surfaced")
                try check(busy.isWaitingToRetry && busy.saveState.reason?.contains("503") == true, "Saves from a busy site are tried again later")
                try check(unsupported.state == .failed, "Content that is neither HTML nor a readable PDF is rejected")
                try check(rendered.state == .ready && rendered.wordCount > 150, "Pages built by script are rendered before extraction")
                try check(figures.state == .ready && figures.imageCount == 1,
                          "Lazy images are fetched from where the page's script points them (\(figures.missingImageCount) missing)")
                try check(paper.state == .ready && paper.title == "Reading Papers Offline" && paper.wordCount > 150,
                          "PDFs are saved as articles (\(paper.saveState.reason ?? paper.title))")
                if let content = library.contentURL(for: paper) {
                    let html = try String(contentsOf: content, encoding: .utf8)
                    try check(html.contains("<h2>1 Introduction</h2>") && html.components(separatedBy: "<p>").count - 1 == 2,
                              "PDF text is reflowed into its heading and paragraphs")
                }
                library.toggleFavorite(article)
                library.enqueue(rendered)
                library.enqueue(paper)
                library.updateProgress(article, value: 0.4)
                library.save()
                if let file = argument("--smoke-book") {
                    let book = try await library.add(bookAt: URL(fileURLWithPath: file), name: "book.epub")
                    while (book.state == .queued || book.state == .downloading) && Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
                    try check(book.state == .ready && book.orderedChapters.map(\.title) == ["Chapter One: The Mill", "Chapter Two"],
                              "EPUBs are converted a chapter at a time (\(book.failureMessage ?? book.state.rawValue))")
                    library.updateProgress(book.orderedChapters[0], value: 1)
                    library.save()
                }
            } else {
                try check(library.articles.count == 7, "Library survives a full app restart")
                try check(library.listeningQueue.map(\.title) == ["Built on arrival", "Reading Papers Offline"],
                          "The listening queue survives a full app restart")
                try await checkPlayback(library: library, narrator: narrator)
                checks.append("Narration resumes each article, advances through the queue and stops")
                if argument("--smoke-book") != nil {
                    try check(library.books.count == 1 && library.books[0].orderedChapters.first?.isRead == true, "Books and their reading survive a restart")
                }
            }
            guard let article = library.articles.first(where: { $0.state.isReadable && $0.isFavorite }), let url = library.contentURL(for: article) else {
                throw Failure(message: "No readable local article")
            }
            try check(article.isFavorite && abs(article.progress - 0.4) < 0.01, "Favorite and reading position persist")
            let html = try String(contentsOf: url, encoding: .utf8)
            try check(!html.contains("<script") && !html.contains("onerror=") && !html.contains("javascript:") && !html.contains("<iframe"), "Active content is removed")
            try check(!html.contains("src=\"http"), "Saved images have no remote references")
            try check(html.contains("Image unavailable"), "Missing images have a readable placeholder")
            let probe = ReaderProbe()
            let result = try await probe.read(url)
            try check(result["text"] as? Bool == true, "WebKit displays the saved article from disk")
            try check(result["images"] as? Bool == true, "WebKit decodes the saved image from disk")
            try check(result["inert"] as? Bool == true, "Publisher scripts never execute")
            if let snapshot = argument("--smoke-snapshot") {
                try await probe.snapshot(to: URL(fileURLWithPath: snapshot))
                // Window restoration and activation finish asynchronously after the app launches.
                NSApplication.shared.activate(ignoringOtherApps: true)
                let windowDeadline = Date().addingTimeInterval(15)
                while !NSApplication.shared.windows.contains(where: { $0.canBecomeMain }) && Date() < windowDeadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                let windows = NSApplication.shared.windows
                guard windows.contains(where: { $0.canBecomeMain }) else {
                    let descriptions = windows.map { "\(type(of: $0)) title=\($0.title) visible=\($0.isVisible) key=\($0.canBecomeKey) frame=\($0.frame)" }.joined(separator: "; ")
                    throw Failure(message: "No main library window: " + descriptions)
                }
                checks.append("Desktop library window is available")
                if let window = NSApplication.shared.windows.first(where: { $0.contentView != nil && $0.canBecomeMain }) {
                    window.makeKeyAndOrderFront(nil)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    let folder = URL(fileURLWithPath: snapshot).deletingLastPathComponent()
                    NotificationCenter.default.post(name: Notification.Name("reed.smokeSelectArticle"), object: article.id)
                    try await Task.sleep(for: .seconds(1))
                    try capture(window, to: folder.appendingPathComponent("library.png"))
                    if let book = library.books.first, let chapter = book.orderedChapters.first {
                        NotificationCenter.default.post(name: .reedShowBook, object: [book.id])
                        try await Task.sleep(for: .seconds(1))
                        try capture(window, to: folder.appendingPathComponent("book.png"))
                        NotificationCenter.default.post(name: .reedShowBook, object: [book.id, chapter.id])
                        try await Task.sleep(for: .seconds(1))
                        try capture(window, to: folder.appendingPathComponent("chapter.png"))
                    }
                }
            }
        } catch { failure = error.localizedDescription }
        if let report = argument("--smoke-report") {
            let payload: [String: Any] = ["passed": failure == nil, "checks": checks, "error": failure ?? ""]
            do { try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: report), options: .atomic) }
            catch { NSLog("Smoke report failed: %@", error.localizedDescription) }
        }
        NSApplication.shared.terminate(nil)
    }

    /// Use the real player without downloading a voice. Only the last passage of each article is cached.
    private static func checkPlayback(library: Library, narrator: Narrator) async throws {
        let queued = library.listeningQueue
        for article in queued {
            guard let speech = await library.speech(for: article), let last = speech.readings.last,
                  let version = article.contentVersion else { throw Failure(message: "Missing queued text") }
            article.narrationPassage = speech.passages.count - 1
            let directory = library.storage.audioDirectory(article.id, version: version, voice: narrator.voice)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = PassageAudio.audioURL(last.audioKey(quoteVoice: narrator.distinctQuoteVoice), in: directory)
            try await PassageAudio.write([Float](repeating: 0, count: 2400), to: url)
        }
        narrator.playNextArticle(in: library)
        narrator.stop()
        guard library.listeningQueue == queued else { throw Failure(message: "Stopping while opening lost a queued article") }
        narrator.playNextArticle(in: library)
        let deadline = ContinuousClock.now + .seconds(10)
        while (!library.listeningQueue.isEmpty || narrator.readableID != nil) && ContinuousClock.now < deadline {
            if let error = narrator.errorMessage { throw Failure(message: error) }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard narrator.readableID == nil, library.listeningQueue.isEmpty,
              queued.allSatisfy({ $0.isRead && $0.narrationPassage == nil }) else {
            throw Failure(message: "Queued playback did not finish")
        }
    }

    /// The window as drawn, which needs no permission to record the screen.
    private static func capture(_ window: NSWindow, to url: URL) throws {
        guard let content = window.contentView, let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    @MainActor final class ReaderProbe: NSObject, WKNavigationDelegate {
        var view: WKWebView!
        var continuation: CheckedContinuation<Void, Error>?
        var timeout: Task<Void, Never>?

        func read(_ url: URL) async throws -> [String: Any] {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            view = WKWebView(frame: CGRect(x: 0, y: 0, width: 740, height: 900), configuration: configuration)
            view.navigationDelegate = self
            defer { timeout?.cancel() }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.continuation = continuation
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    self?.finish(.failure(ReedError.extractionTimeout))
                }
                view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            }
            let result = try await view.callAsyncJavaScript("""
            await Promise.all(Array.from(document.images).map(img => img.complete ? Promise.resolve() : new Promise(resolve => { img.onload=resolve; img.onerror=resolve; })));
            return { text: document.body.textContent.includes('The art of paying attention'),
                     images: document.images.length === 1 && Array.from(document.images).every(img => img.naturalWidth > 0),
                     inert: !window.publisherScriptRan };
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
            return result as? [String: Any] ?? [:]
        }

        func snapshot(to url: URL) async throws {
            let image = try await view.takeSnapshot(configuration: nil)
            guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else { return }
            try png.write(to: url)
        }

        func finish(_ result: Result<Void, Error>) {
            timeout?.cancel()
            let callback = continuation
            continuation = nil
            callback?.resume(with: result)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    }
}
#endif
