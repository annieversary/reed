import SwiftUI
#if SWIFT_PACKAGE
import ReedCore
#endif

extension EnvironmentValues {
    @Entry var showingListeningQueue: Binding<Bool> = .constant(false)
}

/// Shared by the reader and the menus on article rows.
struct ListeningQueueActions: View {
    let library: Library
    let article: Article
    @Environment(Narrator.self) private var narrator

    var body: some View {
        if article.membership.isSaved, article.contentVersion != nil, narrator.readableID != article.id,
           let first = library.listeningQueue.first, first != article {
            Button("Play Next", systemImage: "text.insert") {
                library.enqueue(article, at: 0)
            }
        }
        if library.listeningQueue.contains(article) {
            Button("Remove from Listening Queue", systemImage: "minus.circle") {
                library.removeFromListeningQueue(article)
            }
        } else if narrator.readableID != article.id, article.contentVersion != nil, article.membership != .discarded {
            Button(article.isCached ? "Save and Add to Listening Queue" : "Add to Listening Queue", systemImage: "text.append") {
                if article.isCached { library.keep(article) }
                library.enqueue(article)
            }
        }
    }
}

struct ListeningQueueButton: View {
    let count: Int
    var inHeader = false
    @Environment(\.showingListeningQueue) private var showingQueue

    var body: some View {
        Button { showingQueue.wrappedValue = true } label: {
            Image(systemName: "list.bullet")
                .frame(width: inHeader ? 32 : nil, height: inHeader ? 32 : nil)
        }
        .accessibilityLabel("Listening Queue")
        .overlay(alignment: .topTrailing) {
            if count > 0 {
                Text("\(count)").font(.system(size: 10, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(.white).padding(.horizontal, 4).frame(minHeight: 15)
                    .background(ReedStyle.accent, in: Capsule()).fixedSize()
                    .offset(x: 7, y: -7).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .accessibilityValue("\(count) up next")
        .help("Listening Queue")
    }
}

struct ListeningQueueView: View {
    let library: Library
    @Environment(Narrator.self) private var narrator
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingClear = false

    var body: some View {
        let queue = library.listeningQueue
        VStack(spacing: 0) {
            HStack {
                Text("Listening Queue").font(.system(size: 26, design: .serif))
                Spacer()
                #if os(iOS)
                if queue.count > 1 { EditButton() }
                Button("Close", systemImage: "xmark.circle.fill") { dismiss() }
                    .labelStyle(.iconOnly).font(.title2).foregroundStyle(.secondary)
                #else
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                #endif
            }
            .padding(20)
            if narrator.readableID != nil {
                HStack(spacing: 12) {
                    Button(narrator.isPlaying ? "Pause" : "Resume", systemImage: narrator.isPlaying ? "pause.fill" : "play.fill") {
                        narrator.togglePlayback()
                    }
                    .labelStyle(.iconOnly).buttonStyle(.reedSecondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(narrator.isPlaying ? "NOW PLAYING" : "PAUSED")
                            .font(.system(size: 10, weight: .medium)).tracking(1.4).foregroundStyle(ReedStyle.accent)
                        Text(narrator.title).font(.headline).lineLimit(2)
                    }
                    Spacer()
                }
                .padding(16).background(ReedStyle.warm)
            }
            if queue.isEmpty {
                ContentUnavailableView("No articles queued", systemImage: "headphones",
                                       description: Text("Choose “Add to Listening Queue” from an article’s menu."))
            } else {
                HStack {
                    Text("Up Next (\(queue.count))").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Clear Queue", role: .destructive) { confirmingClear = true }
                        .buttonStyle(.borderless)
                        .confirmationDialog("Clear the listening queue?", isPresented: $confirmingClear, titleVisibility: .visible) {
                            Button("Clear Queue", role: .destructive) { library.clearListeningQueue() }
                        } message: { Text("The articles will stay in your library.") }
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                Divider()
                List {
                    ForEach(queue) { article in
                        row(article)
                    }
                    .onMove { library.moveInListeningQueue(from: $0, to: $1) }
                }
                .listStyle(.plain)
                Divider()
                Button(narrator.readableID == nil ? "Play Queue" : "Play Next Article",
                       systemImage: narrator.readableID == nil ? "play.fill" : "forward.end.fill") {
                    narrator.playNextArticle(in: library)
                    dismiss()
                }
                .buttonStyle(.borderedProminent).controlSize(.large).padding(16)
            }
        }
        #if os(macOS)
        .frame(width: 480, height: 500)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    private func row(_ article: Article) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(article.title).font(.system(size: 17, design: .serif)).lineLimit(2)
                Text(article.domain).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Menu {
                Button("Play Now", systemImage: "play.fill") {
                    narrator.play(article, in: library)
                    dismiss()
                }
                ListeningQueueActions(library: library, article: article)
            } label: {
                Label("Queue Options", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly).font(.title3).frame(width: 32, height: 32)
            }
            .menuIndicator(.hidden)
            #if os(macOS)
            .menuStyle(.borderlessButton).fixedSize()
            #endif
        }
        .padding(.vertical, 6)
        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 14))
        .swipeActions {
            Button("Remove", systemImage: "minus.circle", role: .destructive) { library.removeFromListeningQueue(article) }
        }
    }
}
