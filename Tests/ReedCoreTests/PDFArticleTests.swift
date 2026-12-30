import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import ReedCore

@Test func wrappedLinesRejoinWordsBrokenAtTheEnd() {
    #expect(PDFText.join(["the residual func-", "tions are learned"]) == "the residual functions are learned")
    // Spelled with its hyphen elsewhere in the document, it keeps it.
    #expect(PDFText.join(["a user-", "specified map"], hyphenated: ["user-specified"]) == "a user-specified map")
    #expect(PDFText.join(["our 34-", "layer net"]) == "our 34-layer net")
    #expect(PDFText.join(["ends here -", "Then"]) == "ends here - Then")
}

@Test func linesAreToldApartByWhatTheySay() {
    #expect(PDFText.isMarker("1)") && PDFText.isMarker("[12]") && PDFText.isMarker("•"))
    #expect(!PDFText.isMarker("Abstract"))
    #expect(PDFText.looksLikeCode(["int main() {", "  return 0;", "}"]))
    #expect(!PDFText.looksLikeCode(["The map function emits pairs; the reduce", "function merges them."]))
    #expect(PDFText.looksLikeMath("λ = z q/p"))
    #expect(!PDFText.looksLikeMath("1) 2)") && !PDFText.looksLikeMath("Owner 1's Signature"))
}

@Test func aPapersReferencesEndAtItsAppendix() {
    let entries = ["[1] A. One and B. Two. Sprockets. In BMVC, 2011.", "2000.", "[2] C. Three. Gears, part", "S. Four, and T. Five. Caffe: an architecture for",
                   "fast gears. arXiv:1408.5093, 2014. [3] D. Six. Teeth. 1999.", "[Cao-C] E. Cao. Cogs. 1998."]
    let paper = ["1 Introduction", "We build on gears [2]."]
    let appendix = ["A. Further Gears", "In this section we go on.", "Unlike the gears of [2], ours turn.", "They mesh.", "They turn."]
    #expect(PDFReferences(paper + ["References"] + entries + appendix).range == 2..<9)
    #expect(PDFReferences(paper + ["7. REFERENCES"] + entries).range == 2..<9)
    // Without a heading, and without a list.
    #expect(PDFReferences(paper + entries.filter { $0.hasPrefix("[") } + entries).range == 2..<11)
    #expect(PDFReferences(["References", "are checked", "in this paper."] + appendix).range.isEmpty)
}

@Test func citationsInPDFsAreMarkedForNarration() {
    let references = PDFReferences(["References", "[1] Zeiler, M. (2012). Adadelta.", "[2] J. Duchi. AdaGrad. 2011.", "[3] Sohl-Dickstein, J. 2014.", "[H 1] R. Hamilton. Flows. 1982."])
    let spoken = { (text: String) in ArticleSpeech.passages(title: "T", html: "<main><p>\(references.html(text))</p></main>").last }
    #expect(spoken("Gears [1, 3] turn [1–3], as Hamilton [H 1, §4] & others say.") == "Gears turn, as Hamilton & others say.")
    #expect(spoken("Some (such as [2]) turn.") == "Some (such as) turn.")
    #expect(spoken("Adadelta (Zeiler, 2012) and more (see Duchi et al., 2011a,b; Sohl-Dickstein & Two 2014).") == "Adadelta and more.")
    for kept in ["Duchi et al. (2011) say so.", "For x ∈ [1, 2] and = [1, 2] it holds.", "Pick [le] or [0, 1] or [9].", "It ran (June 2011) in Paris (see Figure 2)."] {
        #expect(spoken(kept) == kept)
    }
}

@Test func arxivPapersWithoutHTMLAreReadFromTheirPDF() throws {
    let abstract = try #require(URL(string: "https://arxiv.org/abs/1512.03385"))
    #expect(ArticleDownloader.arxivPDF(for: abstract, extracted: "<h2>Abstract</h2><p>We present</p>")?.absoluteString == "https://arxiv.org/pdf/1512.03385")
    #expect(ArticleDownloader.arxivPDF(for: abstract, extracted: "<h2>Abstract</h2><p>We present</p><h2>Paper</h2>") == nil)
    #expect(ArticleDownloader.arxivPDF(for: try #require(URL(string: "https://example.com/abs/1")), extracted: "") == nil)
}

@Test func aPDFReflowsIntoParagraphsHeadingsAndCode() async throws {
    guard #available(macOS 26, iOS 26, *) else { return }
    let lorem = "Reading a paper laid out for print means following its columns and skipping the running heads. "
    let pdf = drawnPDF([
        .init(text: "Reading Papers Offline", font: "Times-Bold", size: 22, gapAfter: 18),
        .init(text: "1 Introduction", font: "Times-Bold", size: 12, gapAfter: 6),
        .init(text: String(repeating: lorem, count: 5) + "So the text is reflowed.", font: "Times-Roman", size: 10, gapAfter: 10),
        .init(text: String(repeating: lorem, count: 3) + "Here is a listing.", font: "Times-Roman", size: 10, gapAfter: 10),
        .init(text: "int main(int argc, char** argv) {\n    puts(\"hello\");\n    return 0;\n}", font: "Courier", size: 9, gapAfter: 10),
        .init(text: String(repeating: lorem, count: 2) + "That is all.", font: "Times-Roman", size: 10, gapAfter: 0),
    ])
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let article = try await PDFArticle.extract(pdf, url: try #require(URL(string: "https://example.com/papers/offline.pdf")), into: directory)
    #expect(article.title == "Reading Papers Offline")
    #expect(article.html.contains("<h2>1 Introduction</h2>"))
    #expect(article.html.components(separatedBy: "<p>").count - 1 == 3)
    #expect(article.html.contains("<pre>int main(int argc, char** argv) {\n    puts(&quot;hello&quot;);\n    return 0;\n}</pre>"))
    #expect(article.excerpt.hasPrefix("Reading a paper laid out"))
    #expect(article.wordCount > 150)
    #expect(article.images.isEmpty)
}

@Test func aLongPDFIncludesTheLastPageAndItsFigures() async throws {
    guard #available(macOS 26, iOS 26, *) else { return }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let data = NSMutableData()
    var page = CGRect(x: 0, y: 0, width: 240, height: 200)
    let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &page, nil)!
    for _ in 1...150 {
        context.beginPDFPage(nil)
        context.endPDFPage()
    }
    context.beginPDFPage(nil)
    let text = NSAttributedString(string: "The last page of the book is here.",
                                  attributes: [.init(kCTFontAttributeName as String): CTFontCreateWithName("Times-Roman" as CFString, 10, nil)])
    context.textPosition = CGPoint(x: 16, y: 168)
    CTLineDraw(CTLineCreateWithAttributedString(text), context)
    context.fillEllipse(in: CGRect(x: 40, y: 45, width: 100, height: 80))
    context.endPDFPage()
    context.closePDF()
    let article = try await PDFArticle.extract(data as Data, url: directory.appendingPathComponent("Long.pdf"), into: directory)
    #expect(article.html.contains("The last page of the book is here."))
    #expect(!article.images.isEmpty)
    for image in article.images {
        let png = try Data(contentsOf: directory.appendingPathComponent(image.filename))
        #expect(png.starts(with: [0x89, 0x50, 0x4e, 0x47]))
    }
}

struct Paragraph {
    let text: String, font: String, size: CGFloat, gapAfter: CGFloat
}

/// A one-page PDF with each paragraph set in its own frame, top to bottom.
func drawnPDF(_ paragraphs: [Paragraph]) -> Data {
    let data = NSMutableData()
    var page = CGRect(x: 0, y: 0, width: 612, height: 792)
    let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &page, nil)!
    context.beginPDFPage(nil)
    var top: CGFloat = 720
    for paragraph in paragraphs {
        let font = CTFontCreateWithName(paragraph.font as CFString, paragraph.size, nil)
        let text = NSAttributedString(string: paragraph.text, attributes: [.init(kCTFontAttributeName as String): font])
        let setter = CTFramesetterCreateWithAttributedString(text)
        let size = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil, CGSize(width: 468, height: CGFloat.greatestFiniteMagnitude), nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: CGRect(x: 72, y: top - size.height, width: 468, height: size.height), transform: nil), nil)
        CTFrameDraw(frame, context)
        top -= size.height + paragraph.gapAfter
    }
    context.endPDFPage()
    context.closePDF()
    return data as Data
}

@Test @MainActor func sharedPDFsAreSavedOnceAndReadFromTheirCopy() async throws {
    guard #available(macOS 26, iOS 26, *) else { return }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let lorem = "A paper shared from the Files app is saved from its own copy, with no link to fetch it from again. "
    let pdf = drawnPDF([.init(text: "Shared Without a Link", font: "Times-Bold", size: 22, gapAfter: 18),
                        .init(text: String(repeating: lorem, count: 4), font: "Times-Roman", size: 10, gapAfter: 0)])
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("handed-over.pdf"), text = root.appendingPathComponent("notes.txt")
    try pdf.write(to: file)
    try Data("not a pdf".utf8).write(to: text)
    let inbox = ShareInbox(directory: root.appendingPathComponent("Inbox"))
    try inbox.deposit(pdfAt: file, name: "Field Notes")
    try inbox.deposit(URL(string: "https://reed.invalid/link")!)
    try inbox.deposit(pdfAt: file, name: "Field Notes again.pdf")
    #expect(throws: ShareInbox.InvalidPDF.self) { try inbox.deposit(pdfAt: text) }
    // A file already queued by an older share extension.
    try Data("not a pdf".utf8).write(to: inbox.directory.appendingPathComponent("123 Notes.pdf"))

    let library = try Library(root: root.appendingPathComponent("Library"))
    await library.addShared(from: inbox)
    #expect(library.errorMessage?.contains("Notes.pdf") == true)
    #expect(inbox.isEmpty)
    #expect(try Data(contentsOf: inbox.directory.appendingPathComponent("Failed/123 Notes.pdf")) == Data("not a pdf".utf8))
    #expect(library.articles.count == 2)
    let shared = try #require(library.articles.first { $0.isFile })
    #expect(shared.title == "Field Notes" && shared.domain == "PDF" && shared.sourceURL == nil)
    #expect(URL(string: shared.originalURL)?.lastPathComponent == "Field Notes.pdf")

    let deadline = Date().addingTimeInterval(60)
    while shared.state != .ready && shared.state != .failed && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
    #expect(shared.state == .ready, "\(shared.saveState.reason ?? "")")
    #expect(shared.title == "Shared Without a Link" && shared.wordCount > 50)
    let html = try String(contentsOf: try #require(library.contentURL(for: shared)), encoding: .utf8)
    #expect(html.contains("A paper shared from the Files app"))
    await library.idle()
}
