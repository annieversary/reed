import Foundation
import Testing
import WebKit
@testable import ReedCore

@MainActor private final class LoadedPage: NSObject, WKNavigationDelegate {
    let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    private var continuation: CheckedContinuation<Void, Error>?

    init(html: String) async throws {
        super.init()
        view.navigationDelegate = self
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            view.loadHTMLString(html, baseURL: nil)
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
}

@Test @MainActor func narrationFindsEachPassageInReadingOrder() async throws {
    let page = try await LoadedPage(html: """
        <html><head></head><body><main><h1>T</h1><p>and more.</p><figure><img alt="A barn"></figure>\
        <p>Look <img alt="a chart"> here now</p><div><img alt="A diagram"><br>and more.</div><p>After</p></main></body></html>
        """)
    _ = try await page.view.callAsyncJavaScript(try BundledResource.text("ReaderNarration", extension: "js") + "\nreturn true;",
                                                contentWorld: .page)
    let found = try await page.view.callAsyncJavaScript("""
        reedNarration.setPassages([["T"], ["and more."], ["Image: A barn"], ["Look here now"], ["Image: A diagram"], ["and more."], ["After"]]);
        return reedNarration.elements.map(element => element && element.tagName + ':' + (element.alt || element.textContent));
        """, contentWorld: .page)
    // The second "and more." follows the diagram, so it's the div's, not the first paragraph's.
    #expect(found as? [String] == ["H1:T", "P:and more.", "IMG:A barn", "P:Look  here now", "IMG:A diagram", "DIV:and more.", "P:After"])
}

@Test @MainActor func narrationHighlightsTheCaptionEvenWhenItRepeatsTheAltText() async throws {
    let body = """
        <figure><img alt="A barn"><figcaption>A barn</figcaption></figure>
        <figure><figure><img alt="A field"><figcaption id="panel">A field</figcaption></figure>
        <figcaption id="overall">A field</figcaption></figure>
        <figure><img alt="Snow"><figcaption><sup>1</sup></figcaption></figure>
        """
    let page = try await LoadedPage(html: "<html><head></head><body><main>\(body)</main></body></html>")
    _ = try await page.view.callAsyncJavaScript(try BundledResource.text("ReaderNarration", extension: "js") + "\nreturn true;",
                                                contentWorld: .page)
    let passages = ArticleSpeech.passages(title: "T", html: body).dropFirst().map(ArticleSpeech.sentences(in:))
    let found = try await page.view.callAsyncJavaScript("""
        reedNarration.setPassages(passages);
        reedNarration.show(0, 0);
        return [...reedNarration.elements.map(element => element?.id || element?.tagName), document.querySelector('.reed-sentence')?.textContent].join();
        """, arguments: ["passages": passages], contentWorld: .page)
    #expect(found as? String == "FIGCAPTION,overall,IMG,A barn")
}

@Test @MainActor func narrationFindsHeadingsRepeatingTheTextBefore() async throws {
    let page = try await LoadedPage(html: """
        <html><head></head><body><main><p>The first is <em>interacting</em>. Then more.</p><h4>interacting</h4><p>After</p></main></body></html>
        """)
    _ = try await page.view.callAsyncJavaScript(try BundledResource.text("ReaderNarration", extension: "js") + "\nreturn true;",
                                                contentWorld: .page)
    let found = try await page.view.callAsyncJavaScript("""
        reedNarration.setPassages([["The first is interacting.", "Then more."], ["interacting"], ["After"]]);
        return reedNarration.elements.map(element => element && element.tagName);
        """, contentWorld: .page)
    #expect(found as? [String] == ["P", "H4", "P"])
}

@Test @MainActor func narrationFindsLinesOfVerse() async throws {
    let page = try await LoadedPage(html: """
        <html><head></head><body><main><p>Intro</p><pre role="paragraph">O sprocket,\n    turn</pre><p>After</p></main></body></html>
        """)
    _ = try await page.view.callAsyncJavaScript(try BundledResource.text("ReaderNarration", extension: "js") + "\nreturn true;",
                                                contentWorld: .page)
    let found = try await page.view.callAsyncJavaScript("""
        reedNarration.setPassages([["Intro"], ["O sprocket,"], ["turn"], ["After"]]);
        reedNarration.show(2, 0);
        return [...reedNarration.elements.map(element => element && element.tagName), document.querySelector('.reed-sentence')?.textContent];
        """, contentWorld: .page)
    #expect(found as? [String] == ["P", "PRE", "PRE", "P", "turn"])
}

@Test @MainActor func narrationKeepsItsPlacePastAPassageFoundFarAhead() async throws {
    let page = try await LoadedPage(html: """
        <html><head></head><body><main><ul><li>Alpha</li></ul><h2>Alpha</h2><p>Text</p><footer><p>Site</p></footer></main></body></html>
        """)
    _ = try await page.view.callAsyncJavaScript(try BundledResource.text("ReaderNarration", extension: "js") + "\nreturn true;",
                                                contentWorld: .page)
    let found = try await page.view.callAsyncJavaScript("""
        reedNarration.setPassages([["Site"], ["Alpha"], ["Alpha"], ["Text"]]);
        return reedNarration.elements.map(element => element && element.tagName);
        """, contentWorld: .page)
    #expect(found as? [String] == ["P", "LI", "H2", "P"])
}

@Test @MainActor func narrationTintsSentencesAcrossFootnoteMarkers() async throws {
    let body = ##"<p>Africa<sup>1</sup>, then<sup><a href="#fn:2">2</a></sup> and<a href="#fn3"><sup>3</sup></a> 10<sup>6</sup> cells. Next.</p>"##
    let page = try await LoadedPage(html: "<html><head></head><body><main>\(body)</main></body></html>")
    _ = try await page.view.callAsyncJavaScript(try BundledResource.text("ReaderNarration", extension: "js") + "\nreturn true;",
                                                contentWorld: .page)
    let passages = ArticleSpeech.passages(title: "T", html: "<main>\(body)</main>").dropFirst().map(ArticleSpeech.sentences(in:))
    let tinted = try await page.view.callAsyncJavaScript("""
        reedNarration.setPassages(passages);
        reedNarration.show(0, 0);
        return document.querySelector('.reed-narrating') ? null
            : Array.from(document.querySelectorAll('.reed-sentence')).map(span => span.textContent).join('|');
        """, arguments: ["passages": passages], contentWorld: .page)
    #expect(tinted as? String == "Africa|1|, then|2| and|3| 10|6| cells.")
}

@Test @MainActor func narrationTintsSentencesAroundCitations() async throws {
    let body = """
        <p>Flows <span role="doc-biblioref">[<a href="https://example.org/#b1">14</a>, <a href="https://example.org/#b2">27</a>]</span>, and gears. Next.</p>\
        <section role="doc-bibliography"><h2>References</h2><ul><li>After</li></ul></section><h2>After</h2>
        """
    let page = try await LoadedPage(html: "<html><head></head><body><main>\(body)</main></body></html>")
    _ = try await page.view.callAsyncJavaScript(try BundledResource.text("ReaderNarration", extension: "js") + "\nreturn true;",
                                                contentWorld: .page)
    let passages = ArticleSpeech.passages(title: "T", html: "<main>\(body)</main>").dropFirst().map(ArticleSpeech.sentences(in:))
    #expect(passages == [["Flows, and gears.", "Next."], ["After"]])
    let found = try await page.view.callAsyncJavaScript("""
        reedNarration.setPassages(passages);
        reedNarration.show(0, 0);
        return [document.querySelectorAll('.reed-sentence').length > 0, ...reedNarration.elements.map(element => element?.tagName)].join();
        """, arguments: ["passages": passages], contentWorld: .page)
    #expect(found as? String == "true,P,H2")
}

@Test @MainActor func narrationFindsListItemsInsideLists() async throws {
    let page = try await LoadedPage(html: """
        <html><head></head><body><main><p>Intro</p><ul><li>One<ul><li>Sub</li></ul></li><li><p>Two</p></li></ul>\
        <p>After</p></main></body></html>
        """)
    _ = try await page.view.callAsyncJavaScript(try BundledResource.text("ReaderNarration", extension: "js") + "\nreturn true;",
                                                contentWorld: .page)
    let found = try await page.view.callAsyncJavaScript("""
        reedNarration.setPassages([["Intro"], ["One"], ["Sub"], ["Two"], ["After"]]);
        return reedNarration.elements.map(element => element && element.tagName + ':' + element.textContent);
        """, contentWorld: .page)
    #expect(found as? [String] == ["P:Intro", "LI:OneSub", "LI:Sub", "P:Two", "P:After"])
}
