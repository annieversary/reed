import SwiftUI
import WebKit
import LinkPresentation
#if SWIFT_PACKAGE
import ReedCore
#endif

/// Lets the reader's owner navigate the page and ask about narration.
@MainActor final class ReaderProxy {
    fileprivate weak var webView: WKWebView?

    /// The section at the top of the page, or -1 for the introduction.
    func currentHeading() async -> Int? {
        guard let webView else { return nil }
        let value = try? await webView.callAsyncJavaScript("return reedContents.current()", contentWorld: .defaultClient)
        return webView === self.webView ? value as? Int : nil
    }

    func jumpToHeading(_ index: Int) {
        webView?.callAsyncJavaScript("reedContents.jump(index)", arguments: ["index": index],
                                     in: nil, in: .defaultClient) { _ in }
    }

    /// The first passage at least partly on screen.
    func visiblePassage() async -> Int? {
        let value = try? await webView?.callAsyncJavaScript("return reedNarration.visible()", contentWorld: .defaultClient)
        return (value as? NSNumber)?.intValue
    }

    /// Scrolls back to the passage being read and keeps following it.
    func followNarration() {
        webView?.evaluateJavaScript("reedNarration.follow()", in: nil, in: .defaultClient) { _ in }
    }
}

/// A sentence, by its passage and its number there, such as the one being read aloud.
struct NarrationPosition: Equatable {
    var passage: Int
    var sentence: Int
}

/// A card at the end of the page, such as the way on to what's next in the list.
struct EndCard: Equatable {
    /// Sent back when the card is tapped.
    var id: String
    var kicker: String
    var source: String
    var title: String
    var detail: String
}

/// What a note is written on.
enum NotePlace {
    case overall
    case sentence(NarrationPosition)
    /// A picture, by its file and alt text.
    case picture(source: String, alt: String)
}

/// Where the passage being read is, once you've scrolled away from it.
enum NarrationDirection: String {
    case up, down
}

struct SearchHit: Equatable {
    let article: UUID
    let find: ReaderFind
}

struct ReaderFind: Equatable {
    let query: String
    /// Nil for a literal Find, empty for a library result that matched only the header.
    var snippet: String?
    /// Until the reader chooses a match, WebKit picks the one in the search excerpt.
    var index: Int?
    /// Reopening the same result should return to its excerpt.
    let id = UUID()
}

/// What the page has been sent, so each change is sent once, and only once the page can take it.
enum PageState {
    /// Loading, from the start or again after its process ended; nothing has been sent to it.
    case loading
    case loaded(PageShown)
}

/// What a loaded page has been sent.
struct PageShown {
    var find: ReaderFind?
    var fontSize: Double?
    var cards: [EndCard]?
    /// The library's revision when links to saved articles were last marked.
    var savedLinks: Int?
    /// The passages and notes, sent together once both are known.
    var text: PageText?
}

/// What's shown of the text. Narration and opening the notes need the passages and notes on the page first.
struct PageText {
    var passages: [[String]]
    var narration: NarrationPosition?
    var notesOpen: Bool
}

@MainActor struct OfflineWebView {
    let url: URL
    let fontSize: Double
    let progress: Double
    /// An element to open at, by ID, rather than where reading was left.
    var anchor: String?
    /// The article's text as narration reads it, sentence by sentence within each passage, so it can be found on the page.
    var passages: [[String]]?
    /// What's being read aloud, if this article is being narrated.
    var narrating: NarrationPosition?
    var proxy: ReaderProxy?
    var find: ReaderFind?
    var onFindResult: (Int, Int) -> Void = { _, _ in }
    /// The notes on the article and beside its sentences, once loaded.
    var notes: ReadableNotes?
    var notesOpen = false
    var cards: [EndCard] = []
    var onContents: (([ArticleHeading]) -> Void)?
    /// Whether a link leads to an article saved in the library, to open in Reed rather than the browser.
    var isSaved: (URL) -> Bool = { _ in false }
    /// Changes whenever what's saved may have, so links are marked again.
    var libraryRevision = 0
    var onProgress: (Double) -> Void
    var onAddLink: (URL) -> Void
    var onNarrateFrom: (NarrationPosition) -> Void = { _ in }
    var onNarrationAway: (NarrationDirection?) -> Void = { _ in }
    var onNotesOpen: (Bool) -> Void = { _ in }
    var onNoteChange: (NotePlace, String) -> Void = { _, _ in }
    /// Another saved document beside this one, such as a book's next chapter, by file name and element ID.
    var onOpenSibling: (String, String?) -> Void = { _, _ in }
    var onOpenCard: (String) -> Void = { _ in }
    var onOpenSaved: (URL) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor func makeWebView(coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.userContentController.add(coordinator, contentWorld: .defaultClient, name: "readingProgress")
        configuration.userContentController.addUserScript(Self.userScript(Self.script("ReaderProgress")))
        if onContents != nil {
            configuration.userContentController.add(coordinator, contentWorld: .defaultClient, name: "articleContents")
            configuration.userContentController.addUserScript(Self.userScript(Self.script("ReaderContents") + """

            window.webkit.messageHandlers.articleContents.postMessage(reedContents.headings);
            """))
        }
        // Articles saved with an older template carry their own background.
        configuration.userContentController.addUserScript(Self.userScript("""
        const style = document.createElement('style');
        style.textContent = ':root{--paper:#fff}@media(prefers-color-scheme:dark){:root{--paper:#000}}';
        document.head.appendChild(style);
        """))
        configuration.userContentController.addUserScript(Self.userScript("""
        const savedStyle = document.createElement('style');
        savedStyle.textContent = 'a.reed-saved{text-decoration-style:dotted}'
            + 'a.reed-saved::after{content:"";display:inline-block;width:.34em;height:.34em;margin-left:.22em;'
            + 'vertical-align:.42em;border-radius:50%;background:var(--accent)}';
        document.head.appendChild(savedStyle);
        """))
        // While narrating, the reader follows the narration rather than returning to where it was left.
        if let anchor {
            configuration.userContentController.addUserScript(Self.userScript(Self.anchorScript(anchor)))
        } else if narrating == nil, progress > 0 {
            configuration.userContentController.addUserScript(Self.userScript("reedProgress.restore(\(min(max(progress, 0), 1)));"))
        }
        configuration.userContentController.addUserScript(Self.userScript(Self.script("ReaderNarration")))
        configuration.userContentController.addUserScript(Self.userScript(Self.script("ReaderFind")))
        configuration.userContentController.add(coordinator, contentWorld: .defaultClient, name: "narrationJump")
        configuration.userContentController.add(coordinator, contentWorld: .defaultClient, name: "narrationAway")
        configuration.userContentController.addUserScript(Self.userScript(Self.script("ReaderNotes")))
        configuration.userContentController.add(coordinator, contentWorld: .defaultClient, name: "notesOpen")
        configuration.userContentController.add(coordinator, contentWorld: .defaultClient, name: "noteChanged")
        configuration.userContentController.addUserScript(Self.userScript(Self.script("ReaderCards")))
        configuration.userContentController.add(coordinator, contentWorld: .defaultClient, name: "openCard")
        #if os(macOS)
        // AppKit's menu hook doesn't say which link was clicked, so the page reports it first.
        configuration.userContentController.add(coordinator, contentWorld: .defaultClient, name: "contextLink")
        configuration.userContentController.addUserScript(Self.userScript("""
        document.addEventListener('contextmenu', event => {
            const link = event.target.closest && event.target.closest('a[href]');
            window.webkit.messageHandlers.contextLink.postMessage(link ? link.href : '');
        }, true);
        """))
        let webView = ReaderWebView(frame: .zero, configuration: configuration)
        webView.coordinator = coordinator
        #else
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.uiDelegate = coordinator
        #endif
        webView.navigationDelegate = coordinator
        #if os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        #else
        webView.isOpaque = false
        webView.backgroundColor = .clear
        #endif
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        proxy?.webView = webView
        return webView
    }

    @MainActor func update(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.parent = self
        coordinator.sync(webView)
        #if os(iOS)
        // Swiping back from the screen's edge closes the notes, rather than leaving the article.
        if coordinator.backSwipeDisabled != notesOpen { coordinator.setBackSwipe(enabled: !notesOpen, from: webView) }
        #endif
    }

    /// The page's own scripts are off, so Reed's run in a world of their own once the document has loaded.
    private static func userScript(_ source: String) -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
    }

    /// A script bundled with ReedCore. They ship with the app, so a missing one is a build mistake.
    private static func script(_ name: String) -> String {
        do { return try BundledResource.text(name, extension: "js") } catch {
            assertionFailure("Missing \(name).js")
            return ""
        }
    }

    /// Returns to where reading left off before the text fades in, so it doesn't appear at the top first.
    private static func anchorScript(_ anchor: String) -> String {
        let id = (try? String(data: JSONEncoder().encode(anchor), encoding: .utf8)) ?? "\"\""
        return "document.getElementById(\(id))?.scrollIntoView();"
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        var parent: OfflineWebView
        var contextLink: URL?
        private var page = PageState.loading
        init(parent: OfflineWebView) { self.parent = parent }

        /// Sends the page whatever it hasn't been sent yet.
        func sync(_ webView: WKWebView) {
            guard case .loaded(var shown) = page else { return }
            if shown.fontSize != parent.fontSize {
                shown.fontSize = parent.fontSize
                webView.evaluateJavaScript("document.documentElement.style.setProperty('--font-size', '\(parent.fontSize)px')", in: nil, in: .defaultClient) { _ in }
            }
            if shown.cards != parent.cards {
                shown.cards = parent.cards
                let cards = parent.cards.map { ["id": $0.id, "kicker": $0.kicker, "source": $0.source, "title": $0.title, "detail": $0.detail] }
                webView.callAsyncJavaScript("reedCards.set(cards)", arguments: ["cards": cards], in: nil, in: .defaultClient) { _ in }
            }
            if shown.savedLinks != parent.libraryRevision {
                shown.savedLinks = parent.libraryRevision
                markSavedLinks(webView)
            }
            if let passages = parent.passages, let notes = parent.notes, passages != shown.text?.passages {
                // New passages clear what narration showed, but the notes stay open or closed.
                shown.text = PageText(passages: passages, narration: nil, notesOpen: shown.text?.notesOpen ?? false)
                let written: [String: Any] = ["overall": notes.overall,
                                              "sentences": notes.sentences.map { ["passage": $0.passage, "sentence": $0.sentence, "text": $0.text] },
                                              "pictures": notes.pictures.map { ["source": $0.source, "alt": $0.alt, "text": $0.text] }]
                webView.callAsyncJavaScript("reedNarration.setPassages(passages); reedNotes.setNotes(notes)",
                                            arguments: ["passages": passages, "notes": written], in: nil, in: .defaultClient) { _ in }
            }
            if var text = shown.text {
                if text.narration != parent.narrating {
                    text.narration = parent.narrating
                    if let position = parent.narrating {
                        webView.callAsyncJavaScript("reedNarration.show(index, sentence)", arguments: ["index": position.passage, "sentence": position.sentence],
                                                    in: nil, in: .defaultClient) { _ in }
                    } else {
                        webView.evaluateJavaScript("reedNarration.clear()", in: nil, in: .defaultClient) { _ in }
                    }
                }
                if text.notesOpen != parent.notesOpen {
                    text.notesOpen = parent.notesOpen
                    webView.evaluateJavaScript("reedNotes.setOpen(\(parent.notesOpen))", in: nil, in: .defaultClient) { _ in }
                }
                shown.text = text
            }
            if shown.find != parent.find {
                shown.find = parent.find
                if let find = parent.find {
                    let arguments: [String: Any] = ["query": find.query, "index": find.index ?? NSNull(), "snippet": find.snippet ?? NSNull()]
                    webView.callAsyncJavaScript("return reedFind.find(query, index, snippet)", arguments: arguments,
                                                in: nil, in: .defaultClient) { [weak self] result in
                        guard let self, parent.find == find,
                              case .success(let match as [String: Int]) = result,
                              let index = match["index"], let count = match["count"] else { return }
                        parent.onFindResult(index, count)
                    }
                } else {
                    webView.evaluateJavaScript("reedFind.find('', 0)", in: nil, in: .defaultClient) { _ in }
                }
            }
            page = .loaded(shown)
        }

        /// Marks the links to articles in the library, which open in Reed.
        private func markSavedLinks(_ webView: WKWebView) {
            Task {
                let found = try? await webView.callAsyncJavaScript("return [...new Set([...document.querySelectorAll('a[href]')].map(a => a.href))]",
                                                                    contentWorld: .defaultClient)
                guard let links = found as? [String] else { return }
                let saved = links.filter { URL(string: $0).map { isWebLink($0) && parent.isSaved($0) } ?? false }
                _ = try? await webView.callAsyncJavaScript("""
                    for (const link of document.querySelectorAll('a[href]')) {
                        const isSaved = saved.includes(link.href);
                        if (isSaved === link.classList.contains('reed-saved')) continue;
                        link.classList.toggle('reed-saved', isSaved);
                        if (isSaved) link.title = 'In your library'; else link.removeAttribute('title');
                    }
                    """, arguments: ["saved": saved], contentWorld: .defaultClient)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if case .loading = page { page = .loaded(PageShown()) }
            sync(webView)
        }

        /// The system ends the page's process when memory runs short, such as while narrating with the phone locked,
        /// which leaves the page blank until it's loaded again.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            page = .loading
            webView.loadFileURL(parent.url, allowingReadAccessTo: parent.url.deletingLastPathComponent())
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "articleContents" {
                guard message.webView === parent.proxy?.webView, let rows = message.body as? [[String: Any]] else { return }
                parent.onContents?(rows.enumerated().compactMap { index, row in
                    guard let title = row["title"] as? String, let depth = row["depth"] as? Int else { return nil }
                    return ArticleHeading(id: index, title: title, depth: depth)
                })
                return
            }
            if message.name == "contextLink" {
                contextLink = (message.body as? String).flatMap(URL.init(string:)).flatMap { isWebLink($0) ? $0 : nil }
                return
            }
            if message.name == "openCard" {
                if let id = message.body as? String { parent.onOpenCard(id) }
                return
            }
            if message.name == "narrationJump" {
                guard let body = message.body as? [String: Any], let passage = body["passage"] as? Int, let sentence = body["sentence"] as? Int else { return }
                parent.onNarrateFrom(NarrationPosition(passage: passage, sentence: sentence))
                return
            }
            if message.name == "notesOpen" {
                guard let open = message.body as? Bool else { return }
                if case .loaded(var shown) = page, shown.text != nil {
                    shown.text?.notesOpen = open
                    page = .loaded(shown)
                }
                parent.onNotesOpen(open)
                return
            }
            if message.name == "noteChanged" {
                guard let body = message.body as? [String: Any], let text = body["text"] as? String else { return }
                if let source = body["source"] as? String {
                    parent.onNoteChange(.picture(source: source, alt: body["alt"] as? String ?? ""), text)
                } else if let passage = body["passage"] as? Int, let sentence = body["sentence"] as? Int {
                    parent.onNoteChange(.sentence(NarrationPosition(passage: passage, sentence: sentence)), text)
                } else if body["passage"] == nil {
                    parent.onNoteChange(.overall, text)
                }
                return
            }
            if message.name == "narrationAway" {
                parent.onNarrationAway((message.body as? String).flatMap(NarrationDirection.init(rawValue:)))
                return
            }
            guard case .loaded = page, let number = message.body as? Double else { return }
            parent.onProgress(number)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url else { return .cancel }
            if navigationAction.navigationType == .linkActivated {
                if url.fragment != nil, url.isFileURL, url.standardizedFileURL.path == parent.url.standardizedFileURL.path { return .allow }
                if url.isFileURL, url.deletingLastPathComponent().standardizedFileURL == parent.url.deletingLastPathComponent().standardizedFileURL {
                    parent.onOpenSibling(url.lastPathComponent, url.fragment)
                    return .cancel
                }
                if isWebLink(url), parent.isSaved(url) { parent.onOpenSaved(url) } else { await openInBrowser(url) }
                return .cancel
            } else {
                return url.isFileURL && url.deletingLastPathComponent().standardizedFileURL == parent.url.deletingLastPathComponent().standardizedFileURL ? .allow : .cancel
            }
        }

        #if os(iOS)
        private(set) var backSwipeDisabled = false

        /// Where back-swipe was turned off, to turn it on again once the view has left the hierarchy.
        private weak var swipeNavigation: UINavigationController?

        func setBackSwipe(enabled: Bool, from view: UIView) {
            var responder: UIResponder? = view
            while let next = responder, !(next is UIViewController) { responder = next.next }
            guard let navigation = (responder as? UIViewController)?.navigationController ?? swipeNavigation else { return }
            swipeNavigation = navigation
            backSwipeDisabled = !enabled
            navigation.interactivePopGestureRecognizer?.isEnabled = enabled
            if #available(iOS 26, *) { navigation.interactiveContentPopGestureRecognizer?.isEnabled = enabled }
        }
        #endif

        #if os(iOS)
        func webView(_ webView: WKWebView, contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo) async -> UIContextMenuConfiguration? {
            guard let url = elementInfo.linkURL, isWebLink(url) else { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: { LinkPreviewController(url: url) }) { [weak self] suggested in
                let save = UIAction(title: "Save", image: UIImage(systemName: "tray.and.arrow.down")) { _ in self?.parent.onAddLink(url) }
                return UIMenu(children: [save] + suggested)
            }
        }
        #endif
    }
}

#if os(iOS)
/// A held link's title and address, shown above its menu. Until the title arrives, or if it can't be fetched, the site's name stands in.
final class LinkPreviewController: UIViewController {
    private let url: URL
    private let titleLabel = UILabel()
    private let stack = UIStackView()
    private let provider = LPMetadataProvider()

    init(url: URL) {
        self.url = url
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.numberOfLines = 3
        titleLabel.text = url.host() ?? url.absoluteString

        let addressLabel = UILabel()
        addressLabel.font = .preferredFont(forTextStyle: .footnote)
        addressLabel.textColor = .secondaryLabel
        addressLabel.numberOfLines = 2
        addressLabel.lineBreakMode = .byTruncatingMiddle
        addressLabel.text = url.absoluteString

        stack.axis = .vertical
        stack.spacing = 4
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(addressLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
        ])
        fit()

        provider.shouldFetchSubresources = false
        provider.timeout = 10
        provider.startFetchingMetadata(for: url) { [weak self] metadata, _ in
            let title = metadata?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                guard let self, let title, !title.isEmpty else { return }
                self.titleLabel.text = title
                self.fit()
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        provider.cancel()
    }

    private func fit() {
        let width: CGFloat = 320
        let height = stack.systemLayoutSizeFitting(CGSize(width: width - 32, height: 0),
                                                   withHorizontalFittingPriority: .required,
                                                   verticalFittingPriority: .fittingSizeLevel).height
        preferredContentSize = CGSize(width: width, height: height + 32)
    }
}
#endif

extension OfflineWebView {
    /// Notes still waiting to be saved are sent before the page stops being listened to.
    static func dismantle(_ webView: WKWebView) {
        webView.navigationDelegate = nil
        webView.evaluateJavaScript("window.reedNotes?.flush()") { _, _ in
            webView.configuration.userContentController.removeAllScriptMessageHandlers()
        }
    }
}

func isWebLink(_ url: URL) -> Bool { ["https", "http"].contains(url.scheme?.lowercased() ?? "") }

/// Opens a web link in the browser. Links of any other kind are left alone.
@MainActor func openInBrowser(_ url: URL) async {
    guard isWebLink(url) else { return }
    #if os(macOS)
    NSWorkspace.shared.open(url)
    #else
    _ = await UIApplication.shared.open(url)
    #endif
}

#if os(macOS)
final class ReaderWebView: WKWebView {
    weak var coordinator: OfflineWebView.Coordinator?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard let coordinator, let url = coordinator.contextLink else { return }
        let item = NSMenuItem(title: "Save", action: #selector(addLink(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = url
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
    }

    @objc private func addLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        coordinator?.parent.onAddLink(url)
    }
}

extension OfflineWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(coordinator: context.coordinator) }
    func updateNSView(_ nsView: WKWebView, context: Context) { update(nsView, coordinator: context.coordinator) }
    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        dismantle(nsView)
    }
}
#else
extension OfflineWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(coordinator: context.coordinator) }
    func updateUIView(_ uiView: WKWebView, context: Context) { update(uiView, coordinator: context.coordinator) }
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        dismantle(uiView)
        uiView.uiDelegate = nil
        if coordinator.backSwipeDisabled { coordinator.setBackSwipe(enabled: true, from: uiView) }
    }
}
#endif
