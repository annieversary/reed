import Foundation
import Testing
@testable import ReedCore

@Test func postLinksSaveAsTheirPageOnX() throws {
    for link in ["https://twitter.com/Reeder/status/1001?s=20&t=abc", "x.com/reeder/status/1001", "https://mobile.twitter.com/Reeder/status/1001/photo/1",
                 "https://fxtwitter.com/Reeder/status/1001", "https://fixupx.com/Reeder/status/1001", "https://vxtwitter.com/Reeder/statuses/1001",
                 "https://nitter.net/Reeder/status/1001#m", "https://www.x.com/Reeder/status/1001/"] {
        #expect(try ArticleURL.parse(link).absoluteString == "https://x.com/reeder/status/1001")
    }
    #expect(try ArticleURL.parse("https://twitter.com/i/web/status/1001").absoluteString == "https://x.com/i/status/1001")
    for link in ["https://x.com/Reeder", "https://x.com/Reeder/status/abc", "https://notx.com/Reeder/status/1001", "https://x.com/status/1001"] {
        #expect(Tweet.statusID(in: try ArticleURL.parse(link)) == nil)
    }
}

@Test func aThreadReadsAsOneArticle() throws {
    let data = try Data(contentsOf: Bundle.module.url(forResource: "Fixtures/tweet-thread", withExtension: "json")!)
    let (article, url) = try Tweet.article(from: data)
    #expect(url.absoluteString == "https://x.com/Reeder/status/1002")
    #expect(article.title == "🚀 Big news & more today")
    #expect(article.author == "Ree Der (@Reeder)")
    #expect(article.publishedAt == 1_700_000_100_000)
    #expect(article.excerpt == "🚀 Big news & more today Read it at example.com/post with @friend #reading")
    let html = article.html
    #expect(html.contains("<p>🚀 <strong>Big news</strong> &amp; more today</p>"))
    #expect(html.contains(#"Read it at <a href="https://example.com/post">example.com/post</a> with <a href="https://x.com/friend">@friend</a> <a href="https://x.com/hashtag/reading">#reading</a></p>"#))
    #expect(!html.contains("t.co"))
    #expect(html.contains(#"<img src="77.jpg" alt="A rocket">"#))
    #expect(html.contains(#"<img src="88.jpg" alt=""><figcaption><a href="https://x.com/Reeder/status/1002">Video, 1:15</a></figcaption>"#))
    #expect(html.contains(#"<blockquote><p><a href="https://x.com/other/status/900">Other (@other)</a></p><p>Quoted words</p>"#))
    #expect(html.contains("<li>Yes: 66.7%</li>") && html.contains("<p>3 votes</p>"))
    #expect(html.contains("Readers added context:</strong></p><p>Context here</p>"))
    #expect(html.range(of: "Big news")!.lowerBound < html.range(of: "And the second.")!.lowerBound)
    #expect(article.images.map(\.url) == ["https://pbs.twimg.com/media/abc.jpg?name=large", "https://pbs.twimg.com/thumb/88.jpg"])
}

@Test func aPostOutsideItsThreadIsReadAlone() throws {
    let data = Data(#"""
        {"code":200,"status":{"type":"status","id":"5","url":"https://x.com/a/status/5","author":{"name":"A","screen_name":"a"},
         "raw_text":{"text":"@b sure thing","display_text_range":[3,13],"facets":[{"type":"mention","indices":[0,2],"original":"b"}]},"media":{}},
         "thread":null}
        """#.utf8)
    let (article, _) = try Tweet.article(from: data)
    #expect(article.html == "<p>sure thing</p>\n")
    #expect(article.title == "sure thing")
    #expect(throws: (any Error).self) { try Tweet.article(from: Data(#"{"code":404,"status":null,"thread":null}"#.utf8)) }
}

@Test func longTitlesStopAtAWord() {
    let text = String(repeating: "word ", count: 30)
    let title = Tweet.title(from: text)!
    #expect(title.count <= 81 && title.hasSuffix("word…"))
    #expect(Tweet.title(from: "") == nil)
}

@Test func xArticlesKeepTheirShape() throws {
    let data = Data(#"""
        {"code":200,"status":{"type":"status","id":"9","url":"https://x.com/a/status/9","author":{"name":"A","screen_name":"a"},
         "raw_text":{"text":"https://t.co/x","display_text_range":[0,0],"facets":[]},"media":{},
         "article":{"id":"1","title":"On reading","preview_text":"Why we read.","created_at":"",
           "cover_media":{"media_id":"c1","media_info":{"original_img_url":"https://pbs.twimg.com/media/cover.jpg"}},
           "media_entities":[{"media_id":"m1","media_info":{"original_img_url":"https://pbs.twimg.com/media/inline.png"}}],
           "content":{"blocks":[
             {"key":"a","type":"header-one","text":"Start","data":{},"entityRanges":[],"inlineStyleRanges":[]},
             {"key":"b","type":"unstyled","text":"Some 😀 bold words, see site","data":{"urls":[{"fromIndex":24,"toIndex":28,"text":"https://example.com"}]},"entityRanges":[],"inlineStyleRanges":[{"offset":8,"length":4,"style":"Bold"}]},
             {"key":"c","type":"unordered-list-item","text":"one","data":{},"entityRanges":[],"inlineStyleRanges":[]},
             {"key":"d","type":"unordered-list-item","text":"two","data":{},"entityRanges":[],"inlineStyleRanges":[]},
             {"key":"e","type":"atomic","text":" ","data":{},"entityRanges":[{"key":0,"offset":0,"length":1}],"inlineStyleRanges":[]},
             {"key":"f","type":"atomic","text":" ","data":{},"entityRanges":[{"key":1,"offset":0,"length":1}],"inlineStyleRanges":[]}
           ],"entityMap":[
             {"key":"0","value":{"type":"MEDIA","mutability":"Immutable","data":{"entityKey":"0","mediaItems":[{"localMediaId":"x","mediaCategory":"DraftTweetImage","mediaId":"m1"}]}}},
             {"key":"1","value":{"type":"MARKDOWN","mutability":"Mutable","data":{"entityKey":"1","markdown":"```swift\nlet a = 1\n```"}}}
           ]}}},
         "thread":null}
        """#.utf8)
    let (article, _) = try Tweet.article(from: data)
    #expect(article.title == "On reading")
    #expect(article.excerpt == "Why we read.")
    #expect(article.html == """
        <figure><img src="c1.jpg" alt=""></figure>
        <h2>Start</h2>
        <p>Some 😀 <strong>bold</strong> words, see <a href="https://example.com">site</a></p>
        <ul><li>one</li><li>two</li></ul>
        <figure><img src="m1.png" alt=""></figure>
        <pre><code>let a = 1</code></pre>

        """)
}

@Test func aReplyShowsWhatItAnswersAbove() throws {
    func post(_ id: Int, _ handle: String, _ text: String, replyingTo: Int? = nil) -> String {
        #"{"type":"status","id":"\#(id)","url":"https://x.com/\#(handle)/status/\#(id)","author":{"name":"\#(handle.capitalized)","screen_name":"\#(handle)"},"raw_text":{"text":"\#(text)","facets":[]},"media":{}}"#
    }
    let data = Data(#"""
        {"code":200,"status":\#(post(3, "reeder", "My answer")),
         "thread":[\#(post(1, "reeder", "Opening post")),\#(post(2, "other", "A question")),\#(post(3, "Reeder", "My answer")),\#(post(4, "reeder", "And more"))]}
        """#.utf8)
    let (article, _) = try Tweet.article(from: data)
    #expect(article.title == "My answer")
    #expect(article.html == """
        <blockquote><p><a href="https://x.com/reeder/status/1">Reeder (@reeder)</a></p><p>Opening post</p>
        </blockquote>
        <blockquote><p><a href="https://x.com/other/status/2">Other (@other)</a></p><p>A question</p>
        </blockquote>
        <p>My answer</p>
        <p>And more</p>

        """)
}

@Test func aThreadEndsWhenSomeoneElseReplies() throws {
    let data = Data(#"""
        {"status":{"id":"1","url":"https://x.com/alice/status/1","author":{"name":"Alice","screen_name":"alice"},"raw_text":{"text":"Hello"}},
         "thread":[{"id":"1","author":{"name":"Alice","screen_name":"alice"},"raw_text":{"text":"Hello"}},
                   {"id":"2","author":{"name":"Bob","screen_name":"bob"},"raw_text":{"text":"Hi Alice"}},
                   {"id":"3","author":{"name":"Alice","screen_name":"alice"},"raw_text":{"text":"Hi Bob"}}]}
        """#.utf8)
    let article = try Tweet.article(from: data).article
    #expect(article.html == "<p>Hello</p>\n")
}

@Test func postFormattingStaysWithinTheText() {
    let text = Tweet.RawText(text: "Hello", display_text_range: [-1, 50], facets: nil)
    #expect(Tweet.Text.plain(text) == "Hello")
    #expect(Tweet.Text.html(text) == "<p>Hello</p>\n")
    let block = Tweet.XArticle.Block(type: "unstyled", text: "Hello", data: nil, inlineStyleRanges: [
        .init(offset: 10, length: 1, style: "Italic"),
        .init(offset: -2, length: 1, style: "Italic"),
        .init(offset: 2, length: -1, style: "Italic"),
        .init(offset: 1, length: .max, style: "Bold")
    ], entityRanges: nil)
    #expect(Tweet.Text.html(of: block) == "H<strong>ello</strong>")
}
