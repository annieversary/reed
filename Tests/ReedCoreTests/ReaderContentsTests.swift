import Foundation
import Testing
import WebKit
@testable import ReedCore

@MainActor private func contentsPage(_ body: String) async throws -> LoadedPage {
    let html = ArticleHTML.document(title: "Title", author: nil, domain: "example.org", minutes: 15,
                                    body: body, after: "<footer><h2>Next article</h2></footer>")
    let page = try await LoadedPage(html: html)
    page.view.frame = CGRect(x: 0, y: 0, width: 640, height: 400)
    let scripts = try ["ReaderProgress", "ReaderContents"].map { try BundledResource.text($0, extension: "js") }
    _ = try await page.view.callAsyncJavaScript(scripts.joined(separator: "\n") + "\nreturn true;", contentWorld: .defaultClient)
    return page
}

@Test @MainActor func articleContentsFollowHeadingHierarchyAndIgnoreReaderChrome() async throws {
    let page = try await contentsPage("""
        <p>Lead</p><h1>Part I</h1><h2>Results <em>&amp; discussion</em></h2>
        <h4>First<br>trial</h4><h6>Detail</h6><h3>Second trial</h3>
        <h2>   </h2><div hidden><h2>Hidden</h2></div>
        <h5>Detail</h5><h2><a href="https://example.org/watch?t=70">Conclusion</a></h2>
        """)
    let result = try await page.view.callAsyncJavaScript("return reedContents.headings", contentWorld: .defaultClient)
    let headings = try #require(result as? [[String: Any]])
    #expect(headings.compactMap { $0["title"] as? String } == [
        "Part I", "Results & discussion", "First trial", "Detail", "Second trial", "Detail", "Conclusion"
    ])
    #expect(headings.compactMap { $0["depth"] as? Int } == [0, 1, 2, 3, 2, 3, 1])
}

@Test @MainActor func articleContentsAreEmptyWithoutBodyHeadings() async throws {
    let page = try await contentsPage("<p>Words</p><h2>&nbsp;</h2>")
    let result = try await page.view.callAsyncJavaScript("return reedContents.headings.length", contentWorld: .defaultClient)
    #expect(result as? Int == 0)
}

@Test @MainActor func articleContentsJumpByElementAfterReflowWithoutFollowingLinksOrCreditingReading() async throws {
    let page = try await contentsPage("""
        <h2 id="same">Chapter</h2><p>Lead</p>
        <h2 id="same"><a href="https://example.org/watch?t=70">Chapter</a></h2>
        <p style="height:1400px">Transcript</p><h2>Closing</h2>
        """)
    let result = try await page.view.callAsyncJavaScript("""
        const reports = [];
        window.webkit = {messageHandlers: {readingProgress: {postMessage: value => reports.push(value)}}};
        const chapters = document.querySelectorAll('main h2');
        const first = reedContents.current();
        document.querySelector('p').style.height = '2000px';
        reedProgress.restore(.1);
        reedContents.jump(1);
        await new Promise(resolve => setTimeout(resolve, 200));
        const placed = Math.abs(chapters[1].getBoundingClientRect().top - 24) < 1;
        const linked = chapters[1].querySelector('a').href === 'https://example.org/watch?t=70';
        scrollBy(0, 100);
        const reading = reedContents.current();
        reedContents.jump(2);
        const last = reedContents.current();
        const visible = chapters[2].getBoundingClientRect().bottom <= innerHeight;
        reedContents.jump(-1);
        return [first, placed, linked, reading, last, visible, scrollY, reedContents.current(), reports.length].join('|');
        """, contentWorld: .defaultClient)
    #expect(result as? String == "-1|true|true|1|2|true|0|-1|0")
}
