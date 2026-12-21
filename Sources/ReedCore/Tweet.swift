import Foundation

/// Posts on X, saved through FxTwitter's API, which gives a post and the thread its author wrote around it
/// without signing in. X's own page is mostly sign-in prompts and other people's replies.
public enum Tweet {
    /// X, its old name, and the sites that mirror or embed its posts under the same paths.
    static let hosts: Set<String> = [
        "x.com", "twitter.com", "fxtwitter.com", "fixupx.com", "vxtwitter.com", "fixvx.com", "nitter.net", "xcancel.com",
    ]

    /// The id of the post `url` shows, from any of the links X and its mirrors give out.
    public static func statusID(in url: URL) -> String? {
        guard var host = url.host()?.lowercased() else { return nil }
        for prefix in ["www.", "mobile.", "m.", "d.", "g."] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        guard hosts.contains(host) else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let index = parts.firstIndex(where: { $0 == "status" || $0 == "statuses" }), index > 0, index + 1 < parts.count else { return nil }
        let id = parts[index + 1]
        guard id.wholeMatch(of: #/[0-9]{1,20}/#) != nil else { return nil }
        return id
    }

    /// The post's address on X, under its author's handle when `url` names one.
    public static func statusURL(_ id: String, in url: URL) -> URL {
        let parts = url.pathComponents.filter { $0 != "/" }
        let handle = parts.first.flatMap { $0.wholeMatch(of: #/[A-Za-z0-9_]{1,15}/#) != nil && $0 != "i" ? $0.lowercased() : nil }
        return URL(string: "https://x.com/\(handle ?? "i")/status/\(id)")!
    }

    static func apiURL(_ id: String) -> URL { URL(string: "https://api.fxtwitter.com/2/thread/\(id)")! }

    /// The post `id` and the rest of its author's thread as an article, with the post's address on X.
    static func thread(of id: String, using downloader: ArticleDownloader) async throws -> (article: ExtractedArticle, url: URL) {
        try article(from: await downloader.json(at: apiURL(id)))
    }

    static func article(from data: Data) throws -> (article: ExtractedArticle, url: URL) {
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard let status = response.status, status.isPost, let url = URL(string: status.url ?? "") else { throw ReedError.emptyArticle }
        let (context, thread) = Self.split(response.thread ?? [], at: status)
        var page = Page()
        if let article = status.article {
            page.add(article)
        } else {
            for post in context { page.add(Quote(post)) }
            for post in thread { page.add(post) }
        }
        let first = thread[0]
        let author = status.author.map { "\($0.name) (@\($0.screen_name))" }
        let lead = first.raw_text.map(Text.plain) ?? ""
        let title = status.article?.title ?? Self.title(from: lead) ?? status.author.map { "Post by \($0.name)" } ?? "Post on X"
        let excerpt = status.article?.preview_text ?? lead.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (ExtractedArticle(title: title, author: author, publishedAt: status.created_timestamp.map { $0 * 1000 },
                                 excerpt: excerpt.count > 300 ? String(excerpt.prefix(299)) + "…" : excerpt,
                                 html: page.html, wordCount: page.words, images: page.images,
                                 page: PageLinks(title: title, links: [])), url)
    }

    /// The posts a reply answers, by others, and the run of posts by its own author that it's part of. A reply's
    /// thread starts at the top of the conversation and ends where its author's own posts do.
    static func split(_ thread: [Post], at status: Post) -> (context: [Post], own: [Post]) {
        let posts = thread.filter(\.isPost)
        guard let id = status.id, let index = posts.firstIndex(where: { $0.id == id }) else { return ([], [status]) }
        guard let author = status.author?.screen_name.lowercased(), !author.isEmpty,
              posts[index].author?.screen_name.lowercased() == author else { return (Array(posts[..<index]), [status]) }
        var start = index
        while start > 0, posts[start - 1].author?.screen_name.lowercased() == author { start -= 1 }
        let own = posts[start...].prefix { $0.author?.screen_name.lowercased() == author }
        return (Array(posts[..<start]), Array(own))
    }

    /// The post's first line, cut at a word near 80 characters.
    static func title(from text: String) -> String? {
        guard let line = text.split(whereSeparator: \.isNewline).first.map({ $0.trimmingCharacters(in: .whitespaces) }),
              !line.isEmpty else { return nil }
        guard line.count > 80 else { return line }
        let cut = line.prefix(80)
        return String(cut[..<(cut.lastIndex(of: " ") ?? cut.endIndex)]).trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }

    // MARK: - The API's answer

    struct Response: Decodable {
        let status: Post?
        let thread: [Post]?
    }

    struct Author: Decodable {
        let name: String
        let screen_name: String
    }

    struct Facet: Decodable {
        let type: String
        let indices: [Int]
        let original: String?
        let replacement: String?
        let display: String?
    }

    struct RawText: Decodable {
        let text: String
        let display_text_range: [Int]?
        let facets: [Facet]?
    }

    struct Photo: Decodable {
        let id: String?
        let url: String
        let altText: String?
    }

    struct Video: Decodable {
        let id: String?
        let thumbnail_url: String?
        let duration: Double?
    }

    struct Media: Decodable {
        let photos: [Photo]?
        let videos: [Video]?
    }

    struct Poll: Decodable {
        struct Choice: Decodable { let label: String; let percentage: Double }
        let choices: [Choice]
        let total_votes: Int
    }

    struct Note: Decodable {
        let text: String
        let facets: [Facet]?
        var raw: RawText { RawText(text: text, display_text_range: nil, facets: facets) }
    }

    /// A quoted post, or why it can't be shown.
    struct Quote: Decodable {
        let type: String?
        let url: String?
        let author: Author?
        let raw_text: RawText?
        let media: Media?
        let message: String?

        init(_ post: Post) {
            type = post.type
            url = post.url
            author = post.author
            raw_text = post.raw_text
            media = post.media
            message = nil
        }
    }

    struct Post: Decodable {
        let type: String?
        let id: String?
        let url: String?
        let created_timestamp: Double?
        let author: Author?
        let raw_text: RawText?
        let media: Media?
        let quote: Quote?
        let poll: Poll?
        let community_note: Note?
        let article: XArticle?

        var isPost: Bool { type != "tombstone" && raw_text != nil }
    }

    /// One of X's long-form articles, as the blocks of its editor.
    struct XArticle: Decodable {
        struct Span: Decodable { let fromIndex: Int; let toIndex: Int; let text: String }
        struct BlockData: Decodable { let urls: [Span]?; let mentions: [Span]? }
        struct Style: Decodable { let offset: Int; let length: Int; let style: String }
        struct EntityRange: Decodable { let key: Int; let offset: Int; let length: Int }
        struct Block: Decodable {
            let type: String
            let text: String
            let data: BlockData?
            let inlineStyleRanges: [Style]?
            let entityRanges: [EntityRange]?
        }
        struct Entity: Decodable {
            struct Value: Decodable {
                struct Data: Decodable {
                    struct Item: Decodable { let mediaId: String }
                    let markdown: String?
                    let mediaItems: [Item]?
                    let tweetId: String?
                }
                let type: String
                let data: Data
            }
            let key: String
            let value: Value
        }
        struct Content: Decodable {
            let blocks: [Block]?
            let entityMap: [Entity]?
        }
        struct MediaEntity: Decodable {
            struct Info: Decodable { let original_img_url: String?; let media_url_https: String? }
            let media_id: String
            let media_info: Info
            var picture: String? { media_info.original_img_url ?? media_info.media_url_https }
        }
        let title: String
        let preview_text: String?
        let cover_media: MediaEntity?
        let content: Content?
        let media_entities: [MediaEntity]?
    }

    // MARK: - Setting it out

    /// The article's body, built a post at a time.
    struct Page {
        var html = ""
        var words = 0
        var images: [ExtractedArticle.Image] = []

        mutating func add(_ post: Post) {
            if let text = post.raw_text {
                html += Text.html(text)
                words += Text.plain(text).split(whereSeparator: \.isWhitespace).count
            }
            if let media = post.media { add(media, link: post.url) }
            if let quote = post.quote { add(quote) }
            if let poll = post.poll {
                html += "<ol>" + poll.choices.map { "<li>\(ArticleHTML.escape($0.label)): \(Self.percent($0.percentage))</li>" }.joined()
                html += "</ol>\n<p>\(poll.total_votes) \(poll.total_votes == 1 ? "vote" : "votes")</p>\n"
            }
            if let note = post.community_note {
                html += "<blockquote><p><strong>Readers added context:</strong></p>\(Text.html(note.raw))</blockquote>\n"
                words += Text.plain(note.raw).split(whereSeparator: \.isWhitespace).count
            }
        }

        mutating func add(_ quote: Quote) {
            guard quote.type != "tombstone", let text = quote.raw_text else {
                html += "<blockquote><p>\(ArticleHTML.escape(quote.message ?? "This post is unavailable."))</p></blockquote>\n"
                return
            }
            html += "<blockquote>"
            if let author = quote.author {
                let name = ArticleHTML.escape("\(author.name) (@\(author.screen_name))")
                html += "<p>" + (quote.url.map { "<a href=\"\(ArticleHTML.escape($0))\">\(name)</a>" } ?? name) + "</p>"
            }
            html += Text.html(text)
            words += Text.plain(text).split(whereSeparator: \.isWhitespace).count
            if let media = quote.media { add(media, link: quote.url) }
            html += "</blockquote>\n"
        }

        mutating func add(_ media: Media, link: String?) {
            for photo in media.photos ?? [] {
                // The largest size X keeps short of the original, which can be several times its size.
                let url = photo.url.replacingOccurrences(of: "name=orig", with: "name=large")
                let name = picture(url, id: photo.id, alt: photo.altText ?? "")
                html += "<figure><img src=\"\(ArticleHTML.escape(name))\" alt=\"\(ArticleHTML.escape(photo.altText ?? ""))\"></figure>\n"
            }
            for video in media.videos ?? [] {
                let caption = "Video" + (video.duration.map { ", " + Self.duration($0) } ?? "")
                let captionHTML = link.map { "<a href=\"\(ArticleHTML.escape($0))\">\(caption)</a>" } ?? caption
                let still = video.thumbnail_url.map { picture($0, id: video.id, alt: caption) }
                html += "<figure>" + (still.map { "<img src=\"\(ArticleHTML.escape($0))\" alt=\"\">" } ?? "")
                html += "<figcaption>\(captionHTML)</figcaption></figure>\n"
            }
        }

        mutating func add(_ article: XArticle) {
            let media = Dictionary((article.media_entities ?? []).map { ($0.media_id, $0) }, uniquingKeysWith: { first, _ in first })
            let entities = Dictionary((article.content?.entityMap ?? []).map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
            if let cover = article.cover_media?.picture {
                html += "<figure><img src=\"\(ArticleHTML.escape(picture(cover, id: article.cover_media?.media_id, alt: "")))\" alt=\"\"></figure>\n"
            }
            var list: String?
            func endList() {
                if let list { html += "</\(list)>\n" }
                list = nil
            }
            for block in article.content?.blocks ?? [] {
                words += block.text.split(whereSeparator: \.isWhitespace).count
                if block.type == "atomic" {
                    endList()
                    for range in block.entityRanges ?? [] {
                        guard let entity = entities[String(range.key)] else { continue }
                        if let id = entity.data.mediaItems?.first?.mediaId, let url = media[id]?.picture {
                            html += "<figure><img src=\"\(ArticleHTML.escape(picture(url, id: id, alt: "")))\" alt=\"\"></figure>\n"
                        } else if let markdown = entity.data.markdown {
                            html += Self.markdownBlock(markdown)
                        } else if let id = entity.data.tweetId {
                            html += "<p><a href=\"https://x.com/i/status/\(id)\">A post on X</a></p>\n"
                        }
                    }
                    continue
                }
                let text = Text.html(of: block)
                switch block.type {
                case "ordered-list-item", "unordered-list-item":
                    let kind = block.type == "ordered-list-item" ? "ol" : "ul"
                    if list != kind { endList(); html += "<\(kind)>"; list = kind }
                    html += "<li>\(text)</li>"
                    continue
                case "header-one": endList(); html += "<h2>\(text)</h2>\n"
                case "header-two": endList(); html += "<h3>\(text)</h3>\n"
                case "blockquote": endList(); html += "<blockquote><p>\(text)</p></blockquote>\n"
                default:
                    endList()
                    if !text.isEmpty { html += "<p>\(text)</p>\n" }
                }
            }
            endList()
        }

        /// The file name a picture is saved as, adding it to those to fetch.
        mutating func picture(_ url: String, id: String?, alt: String) -> String {
            if let known = images.first(where: { $0.url == url }) { return known.filename }
            let ext = URLComponents(string: url)?.queryItems?.first { $0.name == "format" }?.value
                ?? URL(string: url).map(\.pathExtension).flatMap { $0.isEmpty ? nil : $0 } ?? "jpg"
            let name = "\(id ?? String(images.count + 1)).\(ext)"
            images.append(.init(url: url, filename: name, alt: alt))
            return name
        }

        static func markdownBlock(_ markdown: String) -> String {
            guard markdown.hasPrefix("```") else { return "<blockquote><p>\(ArticleHTML.escape(markdown))</p></blockquote>\n" }
            let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
            let code = (lines.last?.hasPrefix("```") == true ? lines.dropLast() : lines).joined(separator: "\n")
            return "<pre><code>\(ArticleHTML.escape(code))</code></pre>\n"
        }

        static func duration(_ seconds: Double) -> String {
            let whole = Int(seconds.rounded())
            return String(format: "%d:%02d", whole / 60, whole % 60)
        }

        static func percent(_ value: Double) -> String {
            (value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)) + "%"
        }
    }

    /// A post's text with its links and emphasis, from the facets X marks it with.
    enum Text {
        /// Kinds of facet that stand for a stretch of text, rather than styling it.
        private static let replaced: Set<String> = ["url", "mention", "hashtag", "cashtag", "media"]

        /// The text as paragraphs, without the leading mentions of a reply or the links to its own pictures.
        static func html(_ text: RawText) -> String {
            let scalars = Array(text.text.unicodeScalars)
            let range = visible(text, count: scalars.count)
            let facets = text.facets ?? []
            let links = facets.filter { replaced.contains($0.type) && $0.indices.count == 2 && $0.indices[0] < $0.indices[1] }
                .sorted { $0.indices[0] < $1.indices[0] }
            func styled(_ kind: String, at index: Int) -> Bool {
                facets.contains { $0.type == kind && $0.indices.count == 2 && $0.indices[0] <= index && index < $0.indices[1] }
            }
            var out = ""
            var open: [String] = []
            func setStyles(_ wanted: [String]) {
                guard wanted != open else { return }
                for tag in open.reversed() { out += "</\(tag)>" }
                for tag in wanted { out += "<\(tag)>" }
                open = wanted
            }
            var next = links.startIndex
            var i = range.lowerBound
            while i < range.upperBound {
                while next < links.endIndex && links[next].indices[0] < i { next += 1 }
                let styles = [("bold", "strong"), ("italic", "em")].filter { styled($0.0, at: i) }.map(\.1)
                if next < links.endIndex, links[next].indices[0] == i {
                    let facet = links[next]
                    let end = min(facet.indices[1], scalars.count)
                    let written = String(String.UnicodeScalarView(scalars[i..<end]))
                    setStyles(styles)
                    out += link(facet, written: written)
                    i = end
                    continue
                }
                let scalar = scalars[i]
                if scalar == "\n" {
                    setStyles([])
                    out += "\n"
                } else {
                    setStyles(styles)
                    out += ArticleHTML.escape(String(scalar))
                }
                i += 1
            }
            setStyles([])
            return out.split(separator: #/\n\s*\n/#)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { "<p>" + $0.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "<br>") + "</p>\n" }
                .joined()
        }

        /// The text as it reads, links given as X shows them.
        static func plain(_ text: RawText) -> String {
            let scalars = Array(text.text.unicodeScalars)
            let range = visible(text, count: scalars.count)
            let links = (text.facets ?? []).filter { ["url", "media"].contains($0.type) && $0.indices.count == 2 }
            var out = String.UnicodeScalarView()
            var i = range.lowerBound
            while i < range.upperBound {
                if let facet = links.first(where: { $0.indices[0] == i }) {
                    if facet.type == "url" { out.append(contentsOf: (facet.display ?? facet.replacement ?? "").unicodeScalars) }
                    i = max(i + 1, min(facet.indices[1], scalars.count))
                    continue
                }
                out.append(scalars[i])
                i += 1
            }
            return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private static func visible(_ text: RawText, count: Int) -> Range<Int> {
            guard let range = text.display_text_range, range.count == 2, range[0] <= range[1] else { return 0..<count }
            return (range[0]..<range[1]).clamped(to: 0..<count)
        }

        private static func link(_ facet: Facet, written: String) -> String {
            let href: String
            var label = written
            switch facet.type {
            case "url":
                href = facet.replacement ?? facet.original ?? written
                label = facet.display ?? href
            case "mention":
                href = "https://x.com/" + (facet.original ?? String(written.drop { $0 == "@" }))
            case "hashtag":
                href = "https://x.com/hashtag/" + (facet.original ?? String(written.drop { $0 == "#" }))
            case "cashtag":
                href = "https://x.com/search?q=%24" + (facet.original ?? String(written.drop { $0 == "$" }))
            default:
                // A link to the post's own pictures, which are set out after its text.
                return ""
            }
            guard let url = URL(string: href), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return ArticleHTML.escape(label) }
            return "<a href=\"\(ArticleHTML.escape(url.absoluteString))\">\(ArticleHTML.escape(label))</a>"
        }

        /// A block of an X article with its emphasis and links. The editor counts its offsets in UTF-16.
        static func html(of block: XArticle.Block) -> String {
            let units = Array(block.text.utf16)
            var tags = Array(repeating: [String](), count: units.count)
            for style in block.inlineStyleRanges ?? [] {
                guard let tag = ["Bold": "strong", "Italic": "em", "Strikethrough": "s"][style.style],
                      units.indices.contains(style.offset), style.length > 0 else { continue }
                let end = style.offset + min(style.length, units.count - style.offset)
                for i in style.offset..<end where !tags[i].contains(tag) { tags[i].append(tag) }
            }
            let spans = ((block.data?.urls ?? []).map { ($0, $0.text) } + (block.data?.mentions ?? []).map { ($0, "https://x.com/" + $0.text) })
                .filter { $0.0.fromIndex < $0.0.toIndex }
                .sorted { $0.0.fromIndex < $1.0.fromIndex }
            var out = ""
            var open: [String] = []
            func setStyles(_ wanted: [String]) {
                guard wanted != open else { return }
                for tag in open.reversed() { out += "</\(tag)>" }
                for tag in wanted { out += "<\(tag)>" }
                open = wanted
            }
            func text(_ range: Range<Int>) -> String { ArticleHTML.escape(String(decoding: units[range], as: UTF16.self)) }
            var i = 0
            var spanIndex = 0
            while i < units.count {
                while spanIndex < spans.count && spans[spanIndex].0.fromIndex < i { spanIndex += 1 }
                if spanIndex < spans.count, spans[spanIndex].0.fromIndex == i {
                    let (span, href) = spans[spanIndex]
                    let end = min(span.toIndex, units.count)
                    setStyles(tags[i])
                    if let url = URL(string: href), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                        out += "<a href=\"\(ArticleHTML.escape(url.absoluteString))\">\(text(i..<end))</a>"
                    } else {
                        out += text(i..<end)
                    }
                    i = end
                    continue
                }
                var end = i + 1
                while end < units.count && tags[end] == tags[i] && !(spans.indices.contains(spanIndex) && spans[spanIndex].0.fromIndex == end) { end += 1 }
                setStyles(tags[i])
                out += text(i..<end)
                i = end
            }
            setStyles([])
            return out.replacingOccurrences(of: "\n", with: "<br>")
        }
    }
}
