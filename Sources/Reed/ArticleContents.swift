import SwiftUI

struct ArticleHeading: Identifiable {
    /// Index in the page's list of heading elements.
    let id: Int
    let title: String
    let depth: Int
}

struct ArticleContentsButton: View {
    let headings: [ArticleHeading]
    let reader: ReaderProxy
    @State private var presented = false
    @State private var current = -1
    @State private var hovered: Int?

    var body: some View {
        Button("Table of Contents", systemImage: "list.bullet.indent") {
            Task {
                guard let index = await reader.currentHeading() else { return }
                current = index
                presented = true
            }
        }
        .labelStyle(.iconOnly)
        .help("Table of Contents")
        #if os(macOS)
        .buttonStyle(.borderless)
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Table of Contents").font(.headline).padding(14)
                Divider()
                sections
            }
            .frame(width: 340, height: min(440, 64 + CGFloat(headings.count + 1) * 34))
        }
        #else
        .sheet(isPresented: $presented) {
            NavigationStack {
                sections
                    .navigationTitle("Table of Contents")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { presented = false } }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        #endif
    }

    private var sections: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 2) {
                    row(ArticleHeading(id: -1, title: "Top of Article", depth: 0))
                    ForEach(headings) { heading in row(heading) }
                }
                .padding(8)
            }
            .onAppear { scroll.scrollTo(current, anchor: .center) }
        }
    }

    private func row(_ heading: ArticleHeading) -> some View {
        let selected = heading.id == current
        return Button {
            presented = false
            reader.jumpToHeading(heading.id)
        } label: {
            HStack(spacing: 8) {
                Circle().fill(ReedStyle.accent).frame(width: 6, height: 6).opacity(selected ? 1 : 0)
                Text(heading.title)
                    .fontWeight(heading.depth == 0 ? .medium : .regular)
                    .multilineTextAlignment(.leading)
                    .padding(.leading, CGFloat(heading.depth) * 14)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            #if os(iOS)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            #else
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            #endif
            .background(selected ? ReedStyle.accent.opacity(0.14) : hovered == heading.id ? ReedStyle.warm : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering in hovered = hovering ? heading.id : nil }
        .id(heading.id)
    }
}
