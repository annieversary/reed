import SwiftUI
#if SWIFT_PACKAGE
import ReedCore
#endif

/// A saved article or book chapter, read offline.
struct ReaderView: View {
    let library: Library
    let readable: any Readable
    var searchHit: SearchHit?
    /// An element to open at, by ID, as when following a link from another chapter.
    var anchor: String?
    /// Opens another chapter of the book, at an element if given.
    var onOpenChapter: (BookChapter, String?) -> Void = { _, _ in }
    /// The article after this one in the list it was opened from.
    var next: Article?
    var onOpenNext: () -> Void = {}
    @AppStorage("readerFontSize") private var fontSize = 19.0
    @Environment(\.openURL) private var openURL
    @Environment(Narrator.self) private var narrator
    @Environment(\.showNarrationReturn) private var showNarrationReturn
    @Environment(\.showingListeningQueue) private var showingQueue
    @Environment(\.openArticle) private var openArticle
    @Environment(UndoToast.self) private var undo
    @State private var passages: [[String]]?
    @State private var reader = ReaderProxy()
    @State private var headings: [ArticleHeading] = []
    @State private var find: ReaderFind?
    @State private var findResult: (index: Int, count: Int)?
    @FocusState private var findFocused: Bool
    @State private var position = ReadingPosition()
    @State private var notes: ReadableNotes?
    @State private var notesOpen = false
    @State private var findingChapters = false
    @State private var commentsOpen = false
    /// The comments last fetched from each place the article is discussed.
    @State private var discussions: [DiscussionSite: Discussion] = [:]

    private var article: Article? { readable as? Article }
    private var chapter: BookChapter? { readable as? BookChapter }
    private var isNarrating: Bool { narrator.readableID == readable.id }
    /// Whether what's shown is about to be replaced by a fuller copy, as while a new article's images are fetched.
    private var isSaving: Bool { article.map { $0.state == .downloading || $0.state == .queued } ?? false }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            HStack(spacing: 16) {
                Text(readable.source).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if library.contentURL(for: readable) != nil {
                    progressLabel
                    if !headings.isEmpty && !notesOpen { ArticleContentsButton(headings: headings, reader: reader) }
                    if !isNarrating && !isSaving { listenButton }
                }
                readerMenu
            }
            .padding(.horizontal, 22).padding(.vertical, 15)
            Divider()
            #endif
            if let url = library.contentURL(for: readable) {
                if let find {
                    findBar(find.query)
                    Divider()
                }
                if let article, isSaving {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(article.saveState.reason ?? (article.state == .queued ? "Waiting to save…" : library.imageActivity ?? "Saving…"))
                        Spacer()
                        if article.isWaitingToRetry {
                            Button("Retry") { library.retry(article) }.buttonStyle(.plain).foregroundStyle(ReedStyle.accent)
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary).padding(12)
                } else if let article, article.state == .partial {
                    HStack {
                        Image(systemName: "photo.badge.exclamationmark")
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(article.missingImageCount) \(article.missingImageCount == 1 ? "image is" : "images are") unavailable.")
                            if let summary = article.imageFailureSummary {
                                Text(summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        if !article.imageBudgetExhausted {
                            Button("Retry") { library.retry(article) }.buttonStyle(.plain).foregroundStyle(ReedStyle.accent)
                        }
                    }
                    .font(.caption).padding(12).background(.yellow.opacity(0.08))
                }
                OfflineWebView(url: url, fontSize: fontSize, progress: readable.progress, anchor: anchor, passages: passages,
                               narrating: isNarrating ? NarrationPosition(passage: narrator.current, sentence: narrator.sentence) : nil,
                               proxy: reader, find: find, onFindResult: { findResult = ($0, $1) },
                               notes: notes, notesOpen: notesOpen, cards: endCards,
                               onContents: article == nil ? nil : { headings = $0 },
                               isSaved: { savedArticle(at: $0) != nil }, libraryRevision: library.articles.count) { value in
                    position.scrolled(readable.id, to: value) { [library, readable, narrator] in
                        library.updateProgress(readable, value: value, listening: narrator.readableID == readable.id && narrator.isPlaying)
                    }
                } onAddLink: { link in
                    do { try library.add(link.absoluteString) }
                    catch { library.errorMessage = error.localizedDescription }
                } onNarrateFrom: { position in
                    if !isSaving { narrator.play(readable, from: position.passage, sentence: position.sentence, in: library) }
                } onNarrationAway: { direction in
                    let follow = reader.followNarration
                    withAnimation(.easeOut(duration: 0.2)) { showNarrationReturn(isNarrating ? direction.map { NarrationReturn(direction: $0, follow: follow) } : nil) }
                } onNotesOpen: { open in
                    notesOpen = open
                } onNoteChange: { place, text in
                    switch place {
                    case .overall: library.setOverallNote(text, for: readable)
                    case .sentence(let at): library.setNote(text, at: at.passage, sentence: at.sentence, for: readable)
                    case .picture(let source, let alt): library.setPictureNote(text, source: source, alt: alt, for: readable)
                    }
                } onOpenSibling: { file, anchor in
                    guard let index = BookFiles.chapterIndex(of: file),
                          let target = chapter?.book?.orderedChapters.first(where: { $0.index == index }) else { return }
                    onOpenChapter(target, anchor)
                } onOpenCard: { id in
                    if id == Self.commentsCard { commentsOpen = true } else { onOpenNext() }
                } onOpenSaved: { link in
                    if let saved = savedArticle(at: link) { openArticle(saved) }
                }
                .id(readable.id.uuidString + (readable.contentVersion ?? "") + (anchor ?? ""))
                // Text runs under the home indicator, but not under the narration controls.
                .ignoresSafeArea(edges: narrator.readableID == nil && !findFocused ? .bottom : [])
                .task(id: url) {
                    let speech = await library.speech(for: readable)
                    notes = speech.map { library.notes(for: readable, speech: $0) }
                    passages = speech?.sentences
                }
                .onChange(of: isNarrating) { if !isNarrating { showNarrationReturn(nil) } }
                #if os(macOS)
                .onReceive(NotificationCenter.default.publisher(for: .reedFind)) { _ in showFind() }
                #endif
                .onDisappear { showNarrationReturn(nil) }
            } else if let article {
                VStack(spacing: 18) {
                    if article.state == .downloading || article.state == .queued {
                        ProgressView().controlSize(.large)
                        Text("Saving").font(.system(size: 25, design: .serif))
                        if article.isWaitingToRetry, let message = article.saveState.reason {
                            Text(message).font(.subheadline).foregroundStyle(.secondary)
                        } else if article.state == .downloading, let imageActivity = library.imageActivity {
                            Text(imageActivity).font(.subheadline).foregroundStyle(.secondary)
                        }
                    } else {
                        Image(systemName: "wifi.exclamationmark").font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
                        Text("Save failed.").font(.system(size: 25, design: .serif))
                        Text(article.saveState.reason ?? "The article couldn't be downloaded.")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
                        HStack {
                            Button("Retry download") { library.retry(article) }.buttonStyle(.borderedProminent)
                            if let url = article.sourceURL { Button("Open original") { openURL(url) }.buttonStyle(.reedSecondary) }
                        }
                    }
                }.padding(30).frame(maxWidth: .infinity, maxHeight: .infinity).background(ReedStyle.paper)
            } else {
                Text("This chapter isn't saved.").font(.system(size: 20, design: .serif)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(ReedStyle.paper)
            }
        }
        .navigationTitle("")
        #if os(iOS)
        .toolbar {
            if library.contentURL(for: readable) != nil {
                ToolbarItem(placement: .principal) { progressLabel }
                if !headings.isEmpty && !notesOpen {
                    ToolbarItem(placement: .primaryAction) { ArticleContentsButton(headings: headings, reader: reader) }
                }
                if !isNarrating && !isSaving { ToolbarItem(placement: .primaryAction) { listenButton } }
            }
            ToolbarItem(placement: .primaryAction) { readerMenu }
        }
        #endif
        .sheet(isPresented: $findingChapters) { if let article { FindChaptersView(library: library, start: article) } }
        .inspector(isPresented: $commentsOpen) {
            if let article {
                DiscussionView(library: library, article: article, isPresented: $commentsOpen) { discussions[$0] = $1 }
                    .inspectorColumnWidth(min: 320, ideal: 420)
            }
        }
        .task(id: article?.id) {
            guard let article else { return }
            loadDiscussions(of: article)
            library.lookForSiteFeeds(of: article)
        }
        .onAppear {
            if let chapter { library.open(chapter) }
            if let article { library.open(article) }
        }
        .onChange(of: readable.id) { position.settle(); find = nil }
        .onChange(of: searchHit, initial: true) {
            if let searchHit {
                notesOpen = false
                findFocused = false
                findResult = nil
                find = searchHit.find
            }
        }
        .onDisappear {
            position.settle()
            library.save()
        }
    }

    private static let commentsCard = "comments"

    private func showFind() {
        notesOpen = false
        if find != nil {
            findFocused = true
        } else {
            findResult = nil
            find = ReaderFind(query: "", index: 0)
        }
    }

    private func moveMatch(_ step: Int) {
        guard let result = findResult, result.count > 0 else { return }
        let index = find?.index ?? result.index
        find?.index = (index + step + result.count) % result.count
    }

    private func findBar(_ query: String) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find", text: Binding(get: { query }, set: {
                    // AppKit also writes the field's unchanged value when submitting it.
                    guard let previous = find?.query, previous != $0 else { return }
                    findResult = nil
                    find = ReaderFind(query: $0, index: 0)
                }))
                .textFieldStyle(.plain).focused($findFocused)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never).submitLabel(.search)
                #endif
                .onSubmit { moveMatch(1) }
                if let result = findResult, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(result.count == 0 ? "No matches" : "\(result.index + 1) of \(result.count)")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                }
            }
            .padding(8).background(ReedStyle.warm, in: RoundedRectangle(cornerRadius: 8))
            Group {
                Button("Previous match", systemImage: "chevron.up") { moveMatch(-1) }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Next match", systemImage: "chevron.down") { moveMatch(1) }
                    .keyboardShortcut("g")
            }
            .labelStyle(.iconOnly).disabled((findResult?.count ?? 0) == 0)
            Button("Done") { find = nil }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 8)
        // Keep the keyboard out of the way when arriving from library search.
        .onAppear { if find?.snippet == nil { findFocused = true } }
        #if os(macOS)
        .onExitCommand { find = nil }
        #endif
    }

    /// The saved article a link leads to, other than this one.
    private func savedArticle(at link: URL) -> Article? {
        let parsed = (try? ArticleURL.parse(link.absoluteString)) ?? link
        let found = library.article(at: link) ?? library.article(at: parsed) ?? library.article(at: ArticleURL.shareable(parsed))
        return found?.id == readable.id ? nil : found
    }

    private var endCards: [EndCard] {
        var cards: [EndCard] = []
        if let sites = article?.discussionSites, !sites.isEmpty {
            let counted = sites.compactMap { site in discussions[site].map { (site, $0.count) } }
            let total = counted.reduce(0) { $0 + $1.1 }
            let title = counted.isEmpty ? "Read the discussion" : "\(total) \(total == 1 ? "comment" : "comments")"
            let detail = counted.count > 1 ? counted.map { "\($1) on \($0.name)" }.joined(separator: " · ") : ""
            cards.append(EndCard(id: Self.commentsCard, kicker: "DISCUSSION", source: sites.map { $0.name.uppercased() }.joined(separator: " · "),
                                 title: title, detail: detail))
        }
        if let next {
            let detail = [next.author, next.state.isReadable ? "\(next.readingMinutes) min read" : nil].compactMap { $0 }.filter { !$0.isEmpty }
            cards.append(EndCard(id: "next", kicker: "NEXT ARTICLE", source: next.domain.uppercased(), title: next.title, detail: detail.joined(separator: " · ")))
        }
        return cards
    }

    /// The comments kept from when they were last shown; opening an article doesn't fetch them again.
    private func loadDiscussions(of article: Article) {
        discussions = Dictionary(article.discussionSites.compactMap { site in library.discussion(site, of: article).map { (site, $0) } },
                                 uniquingKeysWith: { first, _ in first })
    }

    private var progressLabel: some View {
        ProgressLabel(readable: readable, position: position)
            // Opening another article shows its position straight away rather than counting to it.
            .id(readable.id)
    }

    private var listenButton: some View {
        Button("Listen", systemImage: "headphones") {
            Task {
                // Pick up where listening stopped; otherwise start from what's on screen.
                let visible = readable.narrationPassage == nil ? await reader.visiblePassage() : nil
                narrator.play(readable, from: visible, in: library)
            }
        }
            .labelStyle(.iconOnly)
            #if os(macOS)
            .buttonStyle(.borderless)
            #endif
            .help("Listen")
    }

    private var readerMenu: some View {
        Menu {
            if let article {
                if article.isCached {
                    Button("Save to Library", systemImage: "tray.and.arrow.down") { library.keep(article) }
                } else {
                    Button("Remove from Library", systemImage: "tray.and.arrow.up") {
                        if let removal = library.removeFromLibrary(article) { library.commit(removal) }
                    }
                }
                Divider()
                Button(article.isFavorite ? "Remove Favorite" : "Favorite", systemImage: article.isFavorite ? "star.slash" : "star") {
                    library.toggleFavorite(article)
                }
                ListeningQueueActions(library: library, article: article)
                Button("Listening Queue…", systemImage: "list.bullet") { showingQueue.wrappedValue = true }
            } else if let book = chapter?.book {
                // Books are favorited whole, rather than by chapter.
                Button(book.isFavorite ? "Remove Book from Favorites" : "Favorite Book", systemImage: book.isFavorite ? "star.slash" : "star") {
                    library.toggleFavorite(book)
                }
            }
            Button(readable.isRead ? "Mark Unread" : "Mark Finished", systemImage: readable.isRead ? "circle" : "checkmark.circle") {
                undo.toggleRead(readable, in: library)
            }
            #if os(iOS)
            if library.contentURL(for: readable) != nil {
                Button("Find", systemImage: "magnifyingglass", action: showFind)
            }
            ControlGroup { textSizeButtons }.menuActionDismissBehavior(.disabled)
            #else
            Menu("Text Size", systemImage: "textformat.size") { textSizeButtons }
            #endif
            if let article, article.mayHaveOtherChapters {
                Button("Find Other Chapters…", systemImage: "square.stack.3d.up") { findingChapters = true }
            }
            if let url = article?.sourceURL {
                Divider()
                feedButton
                Button("Comments", systemImage: "text.bubble") { commentsOpen.toggle() }
                Button("Open Original", systemImage: "safari") { openURL(url) }
                ShareLink(item: ArticleURL.shareable(url)) { Label("Share", systemImage: "square.and.arrow.up") }
            }
        } label: { Label("More", systemImage: "ellipsis") }
        .labelStyle(.iconOnly)
        #if os(macOS)
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        #endif
        .help("More")
    }

    /// Subscribes to the article's site, once its feeds have been found.
    @ViewBuilder private var feedButton: some View {
        if let article, library.savedFeed(for: article) != nil {
            Button("Feed Saved", systemImage: "checkmark.circle") {}.disabled(true)
        } else if let article, let found = library.siteFeeds[article.domain], !found.isEmpty {
            if found.count == 1 {
                Button("Save Feed", systemImage: "dot.radiowaves.up.forward") { subscribe(to: found[0]) }
            } else {
                Menu("Save Feed", systemImage: "dot.radiowaves.up.forward") {
                    ForEach(found) { candidate in Button(candidate.title) { subscribe(to: candidate) } }
                }
            }
        }
    }

    private func subscribe(to candidate: FeedCandidate) {
        Task {
            do { try await library.subscribe(to: candidate.url) }
            catch { library.errorMessage = error.localizedDescription }
        }
    }

    @ViewBuilder private var textSizeButtons: some View {
        Button("Smaller", systemImage: "textformat.size.smaller") { fontSize = max(14, fontSize - 1) }
        Button("Reset", systemImage: "textformat.size") { fontSize = 19 }
        Button("Larger", systemImage: "textformat.size.larger") { fontSize = min(28, fontSize + 1) }
    }
}

extension EnvironmentValues {
    /// Opens a saved article in the reader.
    @Entry var openArticle: (Article) -> Void = { _ in }
}

/// Where the page is scrolled to. The label follows every scroll, but the library, and every list showing the
/// article, is only told once scrolling settles, since redrawing those while scrolling makes it stutter.
@MainActor @Observable private final class ReadingPosition {
    private(set) var shown: (id: UUID, progress: Double)?
    @ObservationIgnored private var save: (() -> Void)?
    @ObservationIgnored private var pending: Task<Void, Never>?

    func scrolled(_ id: UUID, to progress: Double, save: @escaping () -> Void) {
        shown = (id, progress)
        self.save = save
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            self?.settle()
        }
    }

    /// Saves the position now, if it hasn't been.
    func settle() {
        pending?.cancel()
        pending = nil
        save?()
        save = nil
    }
}

private struct ProgressLabel: View {
    let readable: any Readable
    let position: ReadingPosition

    private var progress: Double {
        if let shown = position.shown, shown.id == readable.id { shown.progress } else { readable.progress }
    }

    var body: some View {
        Group {
            if readable.isRead { Text("Finished") } else { PercentText(fraction: progress) }
        }
        .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
        .animation(.easeOut(duration: 0.1), value: progress)
    }
}

/// Counts through every whole percent between two values when animated.
private struct PercentText: View, Animatable {
    var fraction: Double
    nonisolated var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    var body: some View { Text("\(Int(fraction * 100))%") }
}
