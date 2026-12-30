import SwiftUI
#if SWIFT_PACKAGE
import ReedCore
#endif

enum CollectionFilter: String, CaseIterable, Identifiable {
    case unread = "Unread", favorites = "Favorites", read = "Finished", all = "All articles"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .all: "tray.full"
        case .unread: "book.closed"
        case .favorites: "star"
        case .read: "checkmark.circle"
        }
    }
    func includes(_ article: Article) -> Bool {
        switch self {
        case .all: true
        case .unread: !article.isRead
        case .favorites: article.isFavorite
        case .read: article.isRead
        }
    }
}

enum ArticleSort: String, CaseIterable, Identifiable {
    case progress = "Progress", newest = "Newest First", oldest = "Oldest First"
    case shortest = "Shortest First", longest = "Longest First", shuffled = "Shuffled"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .progress: "chart.bar.fill"
        case .newest: "arrow.down"
        case .oldest: "arrow.up"
        case .shortest: "hare"
        case .longest: "tortoise"
        case .shuffled: "shuffle"
        }
    }
}

enum SidebarItem: Hashable {
    case collection(CollectionFilter), books(BookFilter), discover(Discover), stats, downloads
}

struct LibraryView: View {
    @Bindable var library: Library
    @Environment(Narrator.self) private var narrator
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    /// Set once the layout is known: on iPhone a selection would open straight past the sidebar.
    @State private var selection: SidebarItem?
    @State private var selectedID: UUID?
    @State private var selectedBookID: UUID?
    @State private var narrationReturn: NarrationReturn?
    /// The chapter open in the selected book, if any.
    @State private var bookPath: [BookPage] = []
    @State private var bookToDelete: Book?
    @State private var query = ""
    @State private var results: (query: String, matches: [SearchIndex.Match]) = ("", [])
    @State private var searchHit: SearchHit?
    @State private var showingAdd = false
    @State private var showingQueue = false
    @State private var showingSettings = false
    @State private var undo = UndoToast()
    @State private var visibility = NavigationSplitViewVisibility.all
    @State private var searchRowHeight: CGFloat = 0
    /// How much of the search row is scrolled out of view, from 0 to 1.
    @State private var searchTucked: CGFloat = 0
    @FocusState private var searchFocused: Bool
    /// Articles that just stopped matching the filter, kept briefly so the change shows before the row goes.
    @State private var lingering: Set<UUID> = []
    @State private var expandedSeries: Set<UUID> = []
    /// The article a new series is being made from.
    @State private var seriesStart: Article?
    @State private var chaptersStart: Article?
    @State private var seriesToRename: Series?
    @State private var seriesName = ""
    /// The article after the open one in the list, kept while the open one lingers out of it, as when finishing it in Unread.
    @State private var nextID: UUID?
    @AppStorage("articleSort") private var sort = ArticleSort.progress
    @AppStorage("lastOpenedArticle") private var lastOpenedID = ""
    /// Mixed into each row's place when shuffled; choosing Shuffled again picks a new one.
    @State private var shuffleSeed = Int.random(in: .min ... .max)

    private var filter: CollectionFilter? {
        if case .collection(let filter) = selection { filter } else { nil }
    }

    private var visibleArticles: [Article] {
        let candidates: [Article]
        if query.isEmpty {
            candidates = library.articles
        } else {
            let byID = Dictionary(uniqueKeysWithValues: library.articles.map { ($0.id, $0) })
            candidates = results.matches.compactMap { byID[$0.id] }
        }
        return candidates.filter { (filter ?? .all).includes($0) || lingering.contains($0.id) }
    }
    private enum Entry: Identifiable {
        case article(Article), series(Series, [Article])
        var id: UUID {
            switch self {
            case .article(let article): article.id
            case .series(let series, _): series.id
            }
        }
        var articles: [Article] {
            switch self {
            case .article(let article): [article]
            case .series(_, let parts): parts
            }
        }
        var articleCount: Int { articles.count }
    }

    /// The list's rows in the chosen order, except search results, which keep the best matches first.
    private var entries: [Entry] {
        query.isEmpty ? sorted(unsortedEntries) : visibleArticles.map(Entry.article)
    }

    /// The list's rows: series gathered into one row where their first listed part would be, except in
    /// favorites, which are about single articles. A series is unread while any part is, and finished once
    /// every part is. Unread lists oldest first, so the queue reads in order saved, and the rest newest first.
    private var unsortedEntries: [Entry] {
        let filter = filter ?? .all
        guard filter != .favorites else { return visibleArticles.map(Entry.article) }
        var shown = Set<UUID>()
        var entries: [Entry] = []
        // Looked up once, rather than searching every series and article for each row.
        let byID = Dictionary(uniqueKeysWithValues: library.articles.map { ($0.id, $0) })
        let seriesOf = Dictionary(library.series.flatMap { series in series.parts.map { ($0, series) } }) { first, _ in first }
        for article in filter == .unread ? Array(library.articles.reversed()) : library.articles {
            if let series = seriesOf[article.id] {
                guard shown.insert(series.id).inserted else { continue }
                let parts = series.parts.compactMap { byID[$0] }
                let included = filter == .read ? parts.allSatisfy(filter.includes) : parts.contains(where: filter.includes)
                if included || parts.contains(where: { lingering.contains($0.id) }) { entries.append(.series(series, parts)) }
            } else if filter.includes(article) || lingering.contains(article.id) {
                entries.append(.article(article))
            }
        }
        return entries
    }

    /// Orders `entries` by `sort`, a series by all its parts together. Ties keep the order given.
    private func sorted(_ entries: [Entry]) -> [Entry] {
        // An article finished just now stays where its reading left it while it lingers.
        func done(_ article: Article) -> Double { article.isRead && !lingering.contains(article.id) ? 1 : article.progress }
        func key(_ entry: Entry) -> Double {
            let parts = entry.articles
            let words = Double(parts.reduce(0) { $0 + $1.wordCount })
            switch sort {
            case .progress: return -parts.reduce(0) { $0 + done($1) } / Double(max(parts.count, 1))
            case .newest: return -(parts.map(\.savedAt).max() ?? .distantPast).timeIntervalSinceReferenceDate
            case .oldest: return (parts.map(\.savedAt).min() ?? .distantPast).timeIntervalSinceReferenceDate
            case .shortest: return words
            case .longest: return -words
            case .shuffled:
                var hasher = Hasher()
                hasher.combine(shuffleSeed)
                hasher.combine(entry.id)
                return Double(hasher.finalize())
            }
        }
        return entries.enumerated()
            .map { (key: key($1), index: $0, entry: $1) }
            .sorted { ($0.key, $0.index) < ($1.key, $1.index) }
            .map(\.entry)
    }

    private func choose(_ option: ArticleSort) {
        withAnimation(.snappy(duration: 0.3)) {
            if option == .shuffled { shuffleSeed = .random(in: .min ... .max) }
            sort = option
        }
    }

    private var sortMenu: some View {
        Menu {
            ForEach(ArticleSort.allCases) { option in
                Toggle(option.rawValue, systemImage: option.symbol, isOn: Binding(get: { sort == option }, set: { _ in choose(option) }))
            }
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .disabled(!query.isEmpty)
    }

    private struct Following: Equatable {
        let current: UUID?
        /// Nil when the open article isn't in the list.
        let next: UUID??
    }
    /// What comes after the open article in the article list, reading each series' parts in place of its row.
    private var following: Following {
        guard filter != nil, let selectedID else { return Following(current: selectedID, next: nil) }
        let ids = entries.flatMap { entry -> [UUID] in
            switch entry {
            case .article(let article): [article.id]
            case .series(_, let parts): parts.map(\.id)
            }
        }
        guard let index = ids.firstIndex(of: selectedID) else { return Following(current: selectedID, next: nil) }
        return Following(current: selectedID, next: .some(ids.indices.contains(index + 1) ? ids[index + 1] : nil))
    }

    private func openNext() {
        guard let next = library.articles.first(where: { $0.id == nextID }) else { return }
        if let series = library.series(of: next) { expandedSeries.insert(series.id) }
        selectResult(next.id)
    }

    // Capture the query that produced the displayed row. Editing the library search while reading
    // shouldn't move the page, nor should opening a saved link or returning to narration.
    private func selectResult(_ id: UUID?) {
        if let id, !query.isEmpty, let match = results.matches.first(where: { $0.id == id }) {
            searchHit = SearchHit(article: id, find: ReaderFind(query: results.query, snippet: match.snippet ?? ""))
        } else {
            searchHit = nil
        }
        selectedID = id
    }

    private var snippets: [UUID: String] {
        query.isEmpty ? [:] : Dictionary(results.matches.compactMap { match in match.snippet.map { (match.id, $0) } }) { first, _ in first }
    }

    private struct Search: Equatable {
        let query: String
        let revision: Int
    }
    private var selectedArticle: Article? { (library.articles + library.cached).first { $0.id == selectedID } }

    private struct Membership: Equatable {
        let filter: CollectionFilter
        let ids: [UUID]
    }
    private var membership: Membership {
        let filter = filter ?? .all
        return Membership(filter: filter, ids: library.articles.filter { filter.includes($0) }.map(\.id))
    }

    private func lingerOnRemoval(from old: Membership, to new: Membership) {
        guard old.filter == new.filter else { lingering = []; return }
        let remaining = Set(library.articles.map(\.id))
        let left = Set(old.ids).subtracting(new.ids).intersection(remaining)
        guard !left.isEmpty else { return }
        lingering.formUnion(left)
        Task {
            try? await Task.sleep(for: .milliseconds(900))
            withAnimation { lingering.subtract(left) }
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            LibrarySidebar(library: library, selection: $selection, showingSettings: $showingSettings)
                .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 230)
                .safeAreaInset(edge: .bottom, spacing: 0) { narrationBar(when: columnsStack) }
        } content: {
            Group {
                if case .discover(let origin) = selection {
                    SourceListView(library: library, origin: origin) { selectedID = $0?.id }
                        .id(origin)
                } else if case .books(let filter) = selection {
                    BookShelfView(library: library, filter: filter, selection: $selectedBookID) { bookToDelete = $0 }
                } else if selection == .stats {
                    StatsView(library: library)
                } else if selection == .downloads {
                    DownloadsView(library: library, selection: $selectedID) { delete($0) } onDeleteBook: { bookToDelete = $0 }
                } else {
                    articleList
                }
            }
            .navigationSplitViewColumnWidth(min: 270, ideal: 340, max: 430)
            .safeAreaInset(edge: .bottom, spacing: 0) { narrationBar(when: columnsStack) }
            .environment(\.showDownloads) { selection = .downloads }
        } detail: {
            Group {
                if case .books = selection {
                    if let book = library.books.first(where: { $0.id == selectedBookID }) {
                        BookView(library: library, book: book, path: $bookPath) { bookToDelete = $0 }
                            .id(book.id)
                    } else {
                        bookPlaceholder
                    }
                } else if let article = selectedArticle {
                    ReaderView(library: library, readable: article, searchHit: searchHit?.article == article.id ? searchHit : nil,
                               next: library.articles.first { $0.id == nextID }, onOpenNext: openNext)
                        .id(article.id)
                } else {
                    readerPlaceholder
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { narrationBar(when: true, narrationReturn: narrationReturn) }
            .environment(\.showNarrationReturn) { narrationReturn = $0 }
            .environment(\.openArticle) { open($0) }
        }
        .overlay(alignment: .bottom) {
            UndoToastView(toast: undo).padding(.bottom, narrator.readableID == nil ? 18 : 80)
        }
        .environment(undo)
        .environment(\.showingListeningQueue, $showingQueue)
        .sheet(isPresented: $showingQueue) { ListeningQueueView(library: library) }
        .sheet(isPresented: $showingAdd) {
            AddArticleView { url in
                let article = try library.add(url)
                selection = .collection(.all)
                query = ""
                selectedID = article.id
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .reedAddArticle)) { _ in showingAdd = true }
        .onReceive(NotificationCenter.default.publisher(for: .reedShowBook)) { notification in
            guard let ids = notification.object as? [UUID], let book = ids.first else { return }
            selection = .books(.all)
            selectedBookID = book
            // After the book's selection has reset what's open in it.
            Task { bookPath = ids.dropFirst().map { BookPage(chapter: $0) } }
        }
        .onAppear {
            if let article = articleToResume {
                selection = .collection(.unread)
                selectedID = article.id
            } else if !columnsStack {
                selection = .collection(.all)
            }
        }
        // Back at the sidebar nothing is open; a selection left behind would push its article again.
        .onChange(of: selection) { _, item in
            if columnsStack, item == nil { selectedID = nil }
        }
        .onChange(of: selectedID) { _, id in
            if searchHit?.article != id { searchHit = nil }
            if let id, library.articles.contains(where: { $0.id == id }) { lastOpenedID = id.uuidString }
        }
        .onChange(of: [selectedID, narrator.readableID], initial: true) { _, ids in library.retained = Set(ids.compactMap { $0 }) }
        .onChange(of: narrator.savedVersion) { narrator.followNewVersion() }
        .onChange(of: narrator.readableID) { old, new in
            // Follow the queue only while the article it just left is still on screen.
            if case .books = selection { return }
            guard let old, old == selectedID, let article = library.articles.first(where: { $0.id == new }) else { return }
            open(article)
        }
        .onChange(of: selectedBookID) { bookPath = [] }
        .onChange(of: following, initial: true) { old, new in
            if let next = new.next { nextID = next } else if old.current != new.current { nextID = nil }
        }
        .onChange(of: SubstackAccount.shared.isSignedIn, initial: true) { _, signedIn in
            guard !signedIn else { return }
            library.forgetFrontPage(of: .substack)
            if selection == .discover(.frontPage(.substack)) { selection = .collection(.all) }
        }
        #if os(iOS)
        .sheet(isPresented: $showingSettings) { NavigationStack { SettingsView() } }
        #endif
        #if DEBUG && os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("reed.smokeSelectArticle"))) { notification in
            selectedID = notification.object as? UUID
        }
        #endif
        .alert("Library error", isPresented: Bindable(library).errorMessage.isPresent(), presenting: library.errorMessage) { _ in
            Button("OK") { library.errorMessage = nil }
        } message: { Text($0) }
        .confirmationDialog("Delete this book?", isPresented: $bookToDelete.isPresent(), titleVisibility: .visible,
                            presenting: bookToDelete) { book in
            Button("Delete Book", role: .destructive) {
                if selectedBookID == book.id { selectedBookID = nil }
                if book.chapters.contains(where: { $0.id == narrator.readableID }) { narrator.stop() }
                library.delete(book)
            }
        } message: { _ in Text("Its chapters and the notes written beside them will be removed from this device.") }
        .sheet(item: $seriesStart) { article in
            MakeSeriesView(library: library, start: article) { expandedSeries.insert($0.id) }
        }
        .sheet(item: $chaptersStart) { article in FindChaptersView(library: library, start: article) }
        .alert("Rename series", isPresented: $seriesToRename.isPresent(), presenting: seriesToRename) { series in
            TextField("Name", text: $seriesName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { library.rename(series, to: seriesName) }
        }
    }

    /// The last article opened if it isn't finished, or else the unread one furthest along, if any is started.
    private var articleToResume: Article? {
        let unread = library.articles.filter { !$0.isRead }
        if let last = unread.first(where: { $0.id.uuidString == lastOpenedID }) { return last }
        return unread.filter { $0.progress > 0 }.max { $0.progress < $1.progress }
    }

    /// Whether the columns are shown one at a time, as on iPhone, rather than side by side.
    private var columnsStack: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    /// Narration controls, attached to each column's own content: an inset around the whole split view
    /// doesn't reach into the columns on iOS, which would leave the reader running underneath it.
    @ViewBuilder private func narrationBar(when shown: Bool, narrationReturn: NarrationReturn? = nil) -> some View {
        if shown, narrator.readableID != nil {
            NarrationBar(narrator: narrator, queueCount: library.listeningQueue.count,
                         narrationReturn: narrationReturn, compact: columnsStack, onOpen: openNarrated)
        }
    }

    /// Takes the article out of the library, offering to put it back.
    private func delete(_ article: Article) {
        if selectedID == article.id { selectedID = nil }
        if narrator.readableID == article.id { narrator.stop() }
        guard let pending = library.deleteUndoably(article) else { return }
        undo.offer("Deleted “\(article.title)”") { library.undo(pending) } commit: { library.commit(pending) }
    }

    /// Opens a saved article, showing all of them if it isn't in the list shown.
    private func open(_ article: Article) {
        if let series = library.series(of: article) { expandedSeries.insert(series.id) }
        if filter == nil || !visibleArticles.contains(where: { $0.id == article.id }) {
            selection = .collection(.all)
            query = ""
        }
        selectedID = article.id
    }

    /// When the columns stack, the article is pushed from the article list's selection, so that list
    /// must be the one showing, and hold the article, from the sidebar, Discover or another collection.
    private func openNarrated() {
        guard let id = narrator.readableID else { return }
        if let book = library.books.first(where: { $0.chapters.contains { $0.id == id } }) {
            if case .books = selection {} else { selection = .books(.all) }
            if selectedBookID != book.id { selectedBookID = book.id }
            // After the book's selection has reset what's open in it.
            Task { bookPath = [BookPage(chapter: id)] }
            return
        }
        if let article = library.articles.first(where: { $0.id == id }), let series = library.series(of: article) {
            expandedSeries.insert(series.id)
        }
        if columnsStack, filter == nil || !visibleArticles.contains(where: { $0.id == id }) {
            selection = .collection(.all)
            query = ""
        }
        selectedID = id
    }

    private var articleList: some View {
        let entries = entries
        let articleCount = Self.count(of: entries)
        return VStack(spacing: 0) {
            #if os(macOS)
            ColumnHeader(title: (filter ?? .all).rawValue, subtitle: articleCount) {
                ListeningQueueButton(count: library.listeningQueue.count, inHeader: true)
                    .buttonStyle(.reedSecondaryIcon).font(.system(size: 15, weight: .medium))
                sortMenu
                    .labelStyle(.iconOnly).font(.system(size: 15, weight: .medium))
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .frame(width: 32, height: 32)
                    .background(ReedStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                    .tint(ReedStyle.accent)
                    .help("Sort articles")
                HeaderButton(help: "Save an article (⌘N)", label: "Save an article", symbol: "plus") { showingAdd = true }
            } below: {
                searchField
            }
            #endif
            List(selection: Binding(get: { selectedID }, set: selectResult)) {
                #if os(iOS)
                Fading(hidden: $searchTucked) { searchField }
                    .padding(.horizontal, 20).padding(.bottom, 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { searchRowHeight = $0 }
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets())
                    .id(ListRow.search)
                Text(articleCount).font(.system(size: 11)).foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .id(ListRow.count)
                #endif
                let snippets = snippets
                ForEach(entries) { entry in
                    switch entry {
                    case .article(let article):
                        actionable(articleRow(article, snippet: snippets[article.id]), for: article,
                                   insets: EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                    case .series(let series, let parts):
                        seriesRows(series, parts: parts)
                    }
                }
            }
            .listStyle(.plain)
            .onChange(of: membership, lingerOnRemoval)
            .task(id: Search(query: query, revision: library.searchRevision)) {
                let text = query
                let found = await library.search(text)
                if !Task.isCancelled { results = (text, found) }
            }
            #if os(iOS)
            .environment(\.defaultMinListRowHeight, 0)
            .pullToReveal(ListRow.search, next: ListRow.count, height: searchRowHeight, startHidden: query.isEmpty, tucked: $searchTucked)
            // Each collection opens with the search field tucked away.
            .id(filter)
            // The list stays alive under a pushed article, so its field would keep the keyboard up.
            .onChange(of: selectedID) { searchFocused = false }
            .onDisappear { searchFocused = false }
            #endif
            .overlay {
                if entries.isEmpty {
                    Text(emptyMessage).font(.system(size: 18, design: .serif))
                        .foregroundStyle(.secondary)
                }
            }
            ActivityFooter(library: library)
        }
        .columnTitle((filter ?? .all).rawValue) {
            ListeningQueueButton(count: library.listeningQueue.count)
            sortMenu
            Button("Save an article", systemImage: "plus") { showingAdd = true }
        }
    }

    #if os(iOS)
    private enum ListRow { case search, count }
    #endif

    @ViewBuilder private func seriesRows(_ series: Series, parts: [Article]) -> some View {
        let expanded = Binding(get: { expandedSeries.contains(series.id) },
                               set: { if $0 { expandedSeries.insert(series.id) } else { expandedSeries.remove(series.id) } })
        if let first = parts.first {
            // Opens the part to carry on with, or the first once every part is finished. The tag replaces
            // the series' own ID, which the list would otherwise select.
            let next = (SeriesRow.upNext(in: parts) ?? first).id
            SeriesRow(series: series, parts: parts, expanded: expanded)
                .listLink(value: next, insets: EdgeInsets(top: 4, leading: 12, bottom: expanded.wrappedValue ? 0 : 4, trailing: 12))
                .tag(next)
                .contextMenu {
                    Button(expanded.wrappedValue ? "Hide Parts" : "Show Parts", systemImage: "list.bullet") {
                        withAnimation(.snappy(duration: 0.25)) { expanded.wrappedValue.toggle() }
                    }
                    Button("Rename Series…", systemImage: "pencil") { seriesName = series.name; seriesToRename = series }
                    if let last = parts.last(where: \.mayHaveOtherChapters) {
                        Button("Find Other Chapters…", systemImage: "square.stack.3d.up") { chaptersStart = last }
                    }
                    let finished = parts.allSatisfy(\.isRead)
                    Button(finished ? "Mark All Unread" : "Mark All Finished", systemImage: "checkmark.circle") {
                        if finished { library.setRead(false, for: parts) } else { undo.markFinished(parts, in: library) }
                    }
                    Divider()
                    Button("Ungroup Series", systemImage: "square.stack.3d.down.right") { library.ungroup(series) }
                }
            if expanded.wrappedValue {
                ForEach(Array(parts.enumerated()), id: \.element.id) { index, part in
                    actionable(PartRow(article: part, number: index + 1, seriesName: series.name), for: part,
                               insets: EdgeInsets(top: 0, leading: 19, bottom: 0, trailing: 12))
                }
                .onMove { library.moveParts(of: series, from: $0, to: $1) }
            }
        }
    }

    @ViewBuilder private func articleRow(_ article: Article, snippet: String?) -> some View {
        let row = ArticleRow(article: article, snippet: snippet, queued: library.listeningQueue.contains(article))
        // Clicking an already selected row doesn't change the list selection.
        if article.id == selectedID, !query.isEmpty {
            Button { selectResult(article.id) } label: { row.contentShape(Rectangle()) }
                .buttonStyle(.plain)
        } else {
            row
        }
    }

    /// A row that opens `article`, with its swipe actions and context menu.
    private func actionable(_ row: some View, for article: Article, insets: EdgeInsets) -> some View {
        row
            .listLink(value: article.id, insets: insets)
            .articleSwipes(article, library: library) { delete($0) }
            .contextMenu {
                ListeningQueueActions(library: library, article: article)
                Button(article.isFavorite ? "Remove Favorite" : "Favorite", systemImage: "star") { library.toggleFavorite(article) }
                Button(article.isRead ? "Mark Unread" : "Mark Finished", systemImage: "checkmark.circle") { undo.toggleRead(article, in: library) }
                if article.state == .failed || (article.state == .partial && !article.imageBudgetExhausted) {
                    Button("Retry Download", systemImage: "arrow.clockwise") { library.retry(article) }
                } else if article.state == .ready {
                    Button("Refresh", systemImage: "arrow.clockwise") { library.retry(article) }
                }
                if let url = article.sourceURL {
                    ShareLink(item: ArticleURL.shareable(url)) { Label("Share", systemImage: "square.and.arrow.up") }
                }
                Divider()
                seriesMenu(for: article)
                Divider()
                Button("Delete", systemImage: "trash", role: .destructive) { delete(article) }
            }
    }

    @ViewBuilder private func seriesMenu(for article: Article) -> some View {
        if let series = library.series(of: article) {
            if let index = series.parts.firstIndex(of: article.id) {
                if index > 0 {
                    Button("Move Earlier", systemImage: "arrow.up") { library.moveParts(of: series, from: [index], to: index - 1) }
                }
                if index < series.parts.count - 1 {
                    Button("Move Later", systemImage: "arrow.down") { library.moveParts(of: series, from: [index], to: index + 2) }
                }
            }
            Button("Remove from Series", systemImage: "minus.circle") { library.removeFromSeries(article) }
        } else if library.series.isEmpty {
            Button("Make Series…", systemImage: "square.stack") { seriesStart = article }
        } else {
            Menu("Add to Series", systemImage: "square.stack") {
                ForEach(library.series) { series in
                    Button(series.name) { library.add(article, to: series) }
                }
                Divider()
                Button("New Series…") { seriesStart = article }
            }
        }
        if article.mayHaveOtherChapters {
            Button("Find Other Chapters…", systemImage: "square.stack.3d.up") { chaptersStart = article }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
            TextField("Search", text: $query).textFieldStyle(.plain)
                .font(.system(size: 12)).focused($searchFocused)
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
            }
        }
        .padding(10).background(ReedStyle.warm, in: RoundedRectangle(cornerRadius: 8))
    }

    private var emptyMessage: String {
        if !query.isEmpty { return "No articles found." }
        if library.articles.isEmpty { return "No articles saved." }
        return switch filter ?? .all {
        case .all: "No articles saved."
        case .unread: "Nothing left to read."
        case .favorites: "No favorites yet."
        case .read: "Nothing finished yet."
        }
    }

    private static func count(of entries: [Entry]) -> String {
        let count = entries.reduce(0) { $0 + $1.articleCount }
        return "\(count) \(count == 1 ? "article" : "articles")"
    }

    private var bookPlaceholder: some View {
        Text(library.books.isEmpty ? "No books yet." : "No book selected.")
            .font(.system(size: 13)).foregroundStyle(.secondary)
            .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity).background(ReedStyle.warm)
    }

    private var readerPlaceholder: some View {
        VStack(spacing: 14) {
            Text(library.articles.isEmpty ? "No articles saved." : "No article selected.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
            Button("Save an article", systemImage: "plus") { showingAdd = true }
        }
        .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity).background(ReedStyle.warm)
    }
}
