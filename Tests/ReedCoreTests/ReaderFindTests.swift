import Foundation
import Testing
import WebKit
@testable import ReedCore

@MainActor private func findPage(_ html: String) async throws -> LoadedPage {
    let page = try await LoadedPage(html: html)
    page.view.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
    let scripts = try ["ReaderProgress", "ReaderNarration", "ReaderFind"].map { try BundledResource.text($0, extension: "js") }
    _ = try await page.view.callAsyncJavaScript(scripts.joined(separator: "\n") + "\nreturn true;", contentWorld: .defaultClient)
    return page
}

@Test @MainActor func findInArticleMatchesInlineTextAndClearsHighlights() async throws {
    let page = try await findPage("""
        <body><header>Title</header><main><p>Café <em>ol</em>é!</p><p>CAFE   <a href="#">OLE</a>.</p></main>
        <a class="reed-next">Cafe ole</a></body>
        """)
    let result = try await page.view.callAsyncJavaScript("""
        const current = () => [...CSS.highlights.get('reed-current')][0].toString();
        const {count} = reedFind.find('cafe ole', 0);
        const first = current();
        const others = CSS.highlights.get('reed-matches').size;
        reedFind.find('cafe ole', 1);
        const second = current();
        reedFind.find('cafe ole', 2);
        const wrapped = current();
        const missing = reedFind.find('missing', 0).count;
        const cleared = !CSS.highlights.has('reed-current') && !CSS.highlights.has('reed-matches');
        const title = reedFind.find('Title', 0).count;
        reedFind.find('', 0);
        return [count, first, others, second, wrapped, missing, cleared, title, CSS.highlights.size].join('|');
        """, contentWorld: .defaultClient)
    #expect(result as? String == "2|Café olé|1|CAFE   OLE|Café olé|0|true|1|0")
}

@Test @MainActor func searchOpensTheRankedPassageWithoutCreditingReading() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("article.html")
    let html = ArticleHTML.document(title: "Café", author: nil, domain: "example.com", minutes: 1, body: """
        <p>An early café.</p>
        <p style="height:2000px">A long walk from there led us over the bridge and around the bend in the path across the field.</p>
        <p id="best">The <em>café</em> by the riverbank was a welcome sight.</p>
        """)
    try html.write(to: file, atomically: true, encoding: .utf8)
    let index = try SearchIndex(url: root.appendingPathComponent("Search.sqlite"))
    try await index.index(.init(id: UUID(), version: "1", title: "Café", author: nil, domain: "example.com", content: file))
    let hits = try await index.search("cafe river")
    let snippet = try #require(hits.first?.snippet)
    let page = try await findPage(html)
    let result = try await page.view.callAsyncJavaScript("""
        const reports = [];
        window.webkit = {messageHandlers: {readingProgress: {postMessage: value => reports.push(value)}}};
        reedProgress.restore(.1);
        const result = reedFind.find('cafe river', null, snippet);
        await new Promise(resolve => setTimeout(resolve, 200));
        const current = () => [...CSS.highlights.get('reed-current')][0];
        const best = document.getElementById('best');
        const opened = [result.index, result.count, current().toString(), best.contains(current().startContainer),
                        best.getBoundingClientRect().top < innerHeight, scrollY > 1000, reports.length];
        reedFind.find('cafe river', result.index + 1, snippet);
        return [...opened, current().toString()].join('|');
        """, arguments: ["snippet": snippet], contentWorld: .defaultClient)
    #expect(result as? String == "2|4|café|true|true|true|0|riverbank")
}

@Test @MainActor func findStartsAtTheSearchExcerptAndNavigatesOtherOccurrences() async throws {
    let page = try await findPage("""
        <body><header>River walk</header><main>
        <p>First river walk.</p><p>Second <em>river</em> walk.</p><p>Third river walk.</p>
        </main></body>
        """)
    let snippet = "…Second \(SearchIndex.highlightStart)river\(SearchIndex.highlightEnd) \(SearchIndex.highlightStart)walk\(SearchIndex.highlightEnd).…"
    let result = try await page.view.callAsyncJavaScript("""
        const find = index => reedFind.find('River walk', index, snippet);
        const current = () => [...CSS.highlights.get('reed-current')][0].startContainer.parentElement.closest('p, header').textContent;
        const start = find(null);
        const opened = current();
        find(start.index + 1);
        const next = current();
        find(start.index - 1);
        const previous = current();
        find(null);
        const reopened = current();
        reedFind.find('River walk', 0);
        return [start.index, start.count, opened, next, previous, reopened, current()].join('|');
        """, arguments: ["snippet": snippet], contentWorld: .defaultClient)
    #expect(result as? String == "2|4|Second river walk.|Third river walk.|First river walk.|Second river walk.|River walk")
}

@Test @MainActor func headerOnlySearchFindsSeparateTermsUntilEdited() async throws {
    let page = try await findPage("<body><header><h1>River walks</h1><div>Jane Doe</div></header><main>Body</main></body>")
    let result = try await page.view.callAsyncJavaScript("""
        const library = reedFind.find('jane river', null, '');
        const manual = reedFind.find('jane river', 0);
        return [library.count, manual.count, CSS.highlights.size];
        """, contentWorld: .defaultClient)
    #expect(result as? [Int] == [2, 0, 0])
}
