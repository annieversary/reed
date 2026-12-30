import CryptoKit
import Foundation
import NaturalLanguage

public enum ArticleSpeech {
    /// The passages of a saved reader document to read aloud, one per block, starting with the title.
    /// Code, tables, drawings and equations are left out, since they don't make sense spoken. Preformatted text marked as
    /// a paragraph, like a poem, is read a line at a time. A picture standing on its own
    /// is its own passage, read by its alt text; one beside text is left out, so it doesn't break up the sentence.
    /// A figure's caption takes precedence over its pictures. A paper's references and citations in brackets are left out.
    public static func passages(title: String, html: String) -> [String] {
        blocks(title: title, html: html).map(\.text)
    }

    struct Passage {
        let text: String
        var quoted = false
        var dialogue = true
        var quotedWords = IndexSet()
    }

    static func blocks(title: String, html: String) -> [Passage] {
        let body = ArticleHTML.main(of: html)
        let unspoken = #/<(pre|table|svg|script|style)\b.*?</\1\s*>|<span class="missing-image">.*?</span>|<figure class="equation">.*?</figure\s*>/#
            .dotMatchesNewlines().ignoresCase()
        let verse = #/<pre\b[^>]*\brole="paragraph"[^>]*>(.*?)</pre\s*>/#.dotMatchesNewlines().ignoresCase()
        let references = #/<section\b[^>]*\brole="doc-bibliography"[^>]*>.*?</section\s*>/#.dotMatchesNewlines().ignoresCase()
        let citation = #/(?:\s|&nbsp;)*<span\b[^>]*\brole="doc-biblioref"[^>]*>.*?</span\s*>/#.dotMatchesNewlines().ignoresCase()
        let block = #/<(/?)(p|div|h[1-6]|li|ul|ol|dl|dt|dd|blockquote|section|article|header|footer|aside|hr|br)\b(?:"[^"]*"|'[^']*'|[^"'>])*>|\u{1}/#
            .ignoresCase()
        // Source line breaks fall inside paragraphs, so blocks are separated with a character HTML text never contains.
        let readable = String(body).replacing(references, with: "\u{1}").replacing(citation, with: "")
            .replacing(footnoteMarker()) { $0.1.isEmpty || !$0.2.hasPrefix("<sup") ? String($0.1) : String($0.0) }
            .replacing(verse) { "\u{1}" + $0.output.1.replacing(#/\R/#, with: "\u{1}") + "\u{1}" }
            .replacing(unspoken, with: "\u{1}")
        let html = readingFigures(in: readable)
        var result = [Passage(text: title, dialogue: false)]
        var blockquoteDepth = 0, inlineDepth = 0, heading = false
        var start = html.startIndex
        func appendBlock(until end: String.Index) {
            guard start < end else { return }
            let fragment = String(html[start..<end])
            let words = inlineQuotes(in: fragment, depth: &inlineDepth)
            for text in spoken(block: fragment) {
                result.append(Passage(text: text, quoted: blockquoteDepth > 0, dialogue: !heading, quotedWords: words))
            }
        }
        for match in html.matches(of: block) {
            appendBlock(until: match.range.lowerBound)
            start = match.range.upperBound
            guard let tag = match.2?.lowercased() else { continue }
            let opening = match.1 == ""
            if tag == "blockquote" { blockquoteDepth = max(0, blockquoteDepth + (opening ? 1 : -1)) }
            if tag.first == "h", tag.last?.isNumber == true { heading = opening }
        }
        appendBlock(until: html.endIndex)
        return result.filter { $0.text.contains { $0.isLetter || $0.isNumber } }
    }

    /// Plain text puts a space at each tag. Count words on either side of <q> so repeated
    /// phrases, nested markup and quotes crossing a line break keep their place.
    private static func inlineQuotes(in html: String, depth: inout Int) -> IndexSet {
        guard depth > 0 || html.contains("<") else { return [] }
        let tag = #/<(/?)q\b(?:"[^"]*"|'[^']*'|[^"'>])*>/#.ignoresCase()
        var words = IndexSet(), offset = 0, start = html.startIndex
        for match in html.matches(of: tag) {
            let count = ArticleText.plain(String(html[start..<match.range.lowerBound])).split(separator: " ").count
            if depth > 0 { words.insert(integersIn: offset..<(offset + count)) }
            offset += count
            depth = max(0, depth + (match.1.isEmpty ? 1 : -1))
            start = match.range.upperBound
        }
        if depth > 0 {
            let count = ArticleText.plain(String(html[start...])).split(separator: " ").count
            words.insert(integersIn: offset..<(offset + count))
        }
        return words
    }

    /// Keep a figure's readable caption, otherwise its pictures and subfigures in order. A paper may nest
    /// several panels inside a figure and give the whole group a caption after the last panel.
    private static func readingFigures(in html: String) -> String {
        struct Figure {
            var caption = ""
            var fallback = ""
        }
        let tag = #/<(?<closing>/?)figure\b[^>]*>|<figcaption\b(?:"[^"]*"|'[^']*'|[^"'>])*>(?<caption>.*?)</figcaption\s*>/#
            .dotMatchesNewlines().ignoresCase()
        var stack: [Figure] = []
        var result = "", start = html.startIndex
        for match in html.matches(of: tag) {
            let before = html[start..<match.range.lowerBound]
            start = match.range.upperBound
            if stack.isEmpty {
                result += before
            } else {
                for image in before.matches(of: ArticleHTML.imageTag()) {
                    stack[stack.count - 1].fallback += "\(image.output)\u{1}"
                }
            }
            if let caption = match.caption {
                guard !stack.isEmpty else { result += match.0; continue }
                let text = String(caption).replacing(ArticleHTML.imageTag(), with: "")
                if ArticleText.plain(text).contains(where: { $0.isLetter || $0.isNumber }) {
                    stack[stack.count - 1].caption += text + "\u{1}"
                }
            } else if match.closing == "" {
                stack.append(Figure())
            } else if let figure = stack.popLast() {
                let content = figure.caption.isEmpty ? figure.fallback : figure.caption
                if stack.isEmpty { result += "\u{1}" + content }
                else { stack[stack.count - 1].fallback += content }
            }
        }
        return result + html[start...]
    }

    /// A footnote marker, with the digit before it if there is one: a superscript holding just a number, letter or symbol,
    /// which after a digit is an exponent instead, or an in-page link holding just a number or symbol, like a note's way back.
    /// The reader's narration highlighting skips the same ones.
    private static func footnoteMarker() -> Regex<(Substring, Substring, Substring)> {
        #/(\d?)(<sup\b[^>]*>(?:\s|<(?!/?sup\b)[^>]*>)*\[?(?:\d{1,3}|[a-z]|[*†‡§]{1,3})\]?(?:\s|<(?!/?sup\b)[^>]*>)*</sup\s*>|<a\s[^>]*\bhref="#[^"]*"[^>]*>(?:\s|<(?!/?a\b)[^>]*>)*\[?(?:\d{1,3}|[*†‡§]{1,3}|↩[\x{FE0E}\x{FE0F}]?)\]?(?:\s|<(?!/?a\b)[^>]*>)*</a\s*>)/#
            .matchingSemantics(.unicodeScalar)
    }

    /// A block's text, or each of its pictures by its alt text when it has nothing else to read.
    /// The reader's narration highlighting reads pictures the same way.
    private static func spoken(block: String) -> [String] {
        let text = ArticleText.plain(block)
        if text.contains(where: { $0.isLetter || $0.isNumber }) { return [text] }
        return block.matches(of: ArticleHTML.imageTag()).compactMap { image in
            let alt = ArticleText.plain(ArticleHTML.alt(of: String(image.output)))
            return isWorthReading(alt: alt) ? "Image: \(alt)" : nil
        }
    }

    /// Whether alt text says something: not TeX, which reads as a jumble of symbols, nor a file name or a word like "image".
    static func isWorthReading(alt: String) -> Bool {
        alt.contains { $0.isLetter || $0.isNumber }
            && !alt.contains { "\\^_{".contains($0) }
            && alt.wholeMatch(of: #/.*\.(?:jpe?g|png|gif|webp|avif|svg|bmp|tiff?|heic)/#.ignoresCase()) == nil
            && alt.wholeMatch(of: #/(?:image|img|picture|pic|photo|figure|graphic|untitled|null|undefined)\s*\d*/#.ignoresCase()) == nil
    }

    /// The sentences of a passage, in order. Fragments with nothing to say, like a lone dash, stay with the sentence before,
    /// as does what follows an abbreviation like "Gov.", "St." or "a.k.a." that the tokenizer took for the end of a sentence.
    public static func sentences(in passage: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = passage
        var sentences: [String] = []
        tokenizer.enumerateTokens(in: passage.startIndex..<passage.endIndex) { range, _ in
            var sentence = passage[range].trimmingCharacters(in: .whitespacesAndNewlines)
            // Footnote markers after a period, as in "big.[1][2]", are split down the middle.
            if let last = sentences.last, last.hasSuffix("["), let marker = sentence.prefixMatch(of: #/[^\[\]]{1,30}\](?:\[[^\[\]]{1,30}\])*/#) {
                sentences[sentences.count - 1] = last + marker.output
                sentence = String(sentence[marker.range.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            if sentence.isEmpty { return true }
            if let last = sentences.last, !sentence.contains(where: { $0.isLetter || $0.isNumber }) || continues(last, into: sentence) {
                sentences[sentences.count - 1] = last + " " + sentence
            } else {
                sentences.append(sentence)
            }
            return true
        }
        return sentences.isEmpty ? [passage] : sentences
    }

    public struct Run: Equatable, Sendable {
        public let text: String
        public let quoted: Bool
    }

    /// Only sentences containing quotes need an alternate reading. Notes, seeking and
    /// highlighting still refer to the original sentences, even for an inline <q>.
    public struct Reading: Sendable {
        public let sentences: [String]
        let quotes: [Int: [Run]]

        init(_ passage: Passage) {
            let sentences = ArticleSpeech.sentences(in: passage.text)
            self.sentences = sentences
            var quotedWords = passage.quotedWords
            if passage.dialogue, !passage.quoted, passage.text.contains(where: { Self.closingQuote[$0] != nil }) {
                quotedWords.formUnion(Self.dialogue(in: sentences))
            }
            var quotes: [Int: [Run]] = [:], offset = 0
            for (index, sentence) in sentences.enumerated() {
                if passage.quoted {
                    quotes[index] = [Run(text: sentence, quoted: true)]
                } else if !quotedWords.isEmpty {
                    let words = sentence.split(separator: " ")
                    let runs = Self.runs(words, quoted: quotedWords, offset: offset)
                    if runs.contains(where: \.quoted) { quotes[index] = runs }
                    offset += words.count
                }
            }
            self.quotes = quotes
        }

        public func runs(at index: Int, usingQuoteVoice: Bool) -> [Run] {
            if usingQuoteVoice, let runs = quotes[index] { return runs }
            return [Run(text: sentences[index], quoted: false)]
        }

        /// Keep the original key for single-voice audio. The same words can also occur
        /// with different <q> boundaries, each needing its own audio and sentence times.
        public func audioKey(quoteVoice: String?) -> String {
            var text = sentences.joined(separator: "\n")
            if let quoteVoice, !quotes.isEmpty {
                text += "\u{0}\(quoteVoice)"
                for index in sentences.indices {
                    guard let runs = quotes[index] else { continue }
                    text += "\n\(index)"
                    for run in runs { text += "\(run.quoted ? "q" : "n")\(run.text.utf8.count)" }
                }
            }
            return SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        }

        private static let closingQuote: [Character: Character] = ["“": "”", "\"": "\"", "‘": "’", "'": "'"]
        private static let speechVerbs: Set<String> = [
            "said", "says", "asked", "asks", "replied", "replies", "answered", "added", "whispered",
            "shouted", "cried", "yelled", "murmured", "called", "continued", "wrote", "writes"
        ]

        private static func introducesSpeech(_ word: Substring) -> Bool {
            guard let last = word.last else { return false }
            return ",:—".contains(last) || speechVerbs.contains(word.lowercased())
        }

        /// A comma can also end a quoted term, as in “simple,” for example.
        /// Look for a speaker or speech verb before treating it as dialogue.
        private static func attribution(_ words: ArraySlice<Substring>, afterComma: Bool) -> Bool {
            guard let first = words.first else { return false }
            let speaker = first.first?.isUppercase == true || ["he", "she", "they", "we", "you"].contains(first)
            if afterComma && speaker { return true }
            let limit = afterComma ? 5 : speaker ? 3 : 1
            return words.prefix(limit).contains { speechVerbs.contains($0.prefix(while: \.isLetter).lowercased()) }
        }

        /// Mark only the words between matched quotes, using the same positions as <q>.
        /// Speech can span sentences or resume after an attribution in the same sentence.
        private static func dialogue(in sentences: [String]) -> IndexSet {
            var result = IndexSet(), offset = 0
            var pending: (start: Int, close: Character, introduced: Bool)?
            for sentence in sentences {
                let words = sentence.split(separator: " ")
                for (index, word) in words.enumerated() {
                    let position = offset + index
                    // Leave nested quotations in the outer speaker's voice.
                    if let first = word.first, let close = closingQuote[first], pending == nil || pending?.close == close {
                        pending = (position, close, index > 0 && introducesSpeech(words[index - 1]))
                    }
                    guard let pair = pending else { continue }
                    // Quotes may precede the comma in British punctuation. Apostrophes
                    // inside words and inch marks after numbers aren't dialogue openers.
                    let token = word.last == "," || word.last == "." ? word.dropLast() : word[...]
                    guard token.last == pair.close, position != pair.start || token.count > 1 else { continue }
                    pending = nil
                    let end = token.dropLast().last ?? (index > 0 ? words[index - 1].last : nil)
                    guard let end else { continue }
                    let after = words.dropFirst(index + 1)
                    let comma = end == "," || word.last == ","
                    let complete = ".!?…".contains(end) || word.last == "."
                    let standalone = pair.start <= offset && ".!?…".contains(end)
                    let introduced = pair.introduced && (complete || comma)
                    if standalone || introduced || attribution(after, afterComma: comma) {
                        result.insert(integersIn: pair.start...position)
                    }
                }
                offset += words.count
            }
            return result
        }

        /// Attach punctuation outside a tag to the adjoining words. Never send a
        /// stand-alone comma or period to the synthesizer.
        private static func runs(_ words: [Substring], quoted: IndexSet, offset: Int) -> [Run] {
            var result: [Run] = []
            var start = 0, role: Bool?
            for (index, word) in words.enumerated() where word.contains(where: { $0.isLetter || $0.isNumber }) {
                let quote = quoted.contains(offset + index)
                if let role, role != quote {
                    result.append(Run(text: words[start..<index].joined(separator: " "), quoted: role))
                    start = index
                }
                role = quote
            }
            result.append(Run(text: words[start...].joined(separator: " "), quoted: role ?? false))
            return result
        }
    }

    /// A sentence as Kokoro should be given it, with shorthand said in words (see `inWords(_:)`).
    /// Kokoro reads punctuation as pauses and splits words on it,
    /// so names written with dots, underscores or symbols ("Node.js", "io_uring", "C++", "v1.2.3") are spelled the way they're said,
    /// names ending in an initialism ("CockroachDB", "SolidJS") are split so it's spelled out, and numeronyms ("k8s", "a11y") are said in full.
    /// Plural initialisms ("LLMs", "APIs") are written as possessives, which Kokoro spells out letter by letter,
    /// where it would otherwise sound them out as a word.
    public static func spoken(_ sentence: String) -> String {
        nounAffect(verbAbuseAndExcuse(adjectiveContent(verbLive(inWords(sentence)))))
            .replacing(#/\b([a-z]\d+[a-z]s?)\b/#.ignoresCase()) { numeronyms[$0.1.lowercased()] ?? String($0.0) }
            .replacing(#/\b([CF])[#]/#) { "\($0.1) sharp" }
            .replacing(#/\bC\+\+/#, with: "C plus plus")
            .replacing(#/(^|[^\w.])\.NET\b/#) { "\($0.1)dot net" }
            .replacing(#/([A-Za-z0-9])\.(js|ts)\b/#.ignoresCase()) { "\($0.1) \($0.2.uppercased())" }
            .replacing(#/\b([A-Za-z][A-Za-z0-9]+)\.(?=[A-Za-z][A-Za-z0-9]+\b)/#.wordBoundaryKind(.simple)) { "\($0.1) dot " }
            .replacing(#/\bv(?=\d+(\.\d+)+\b)/#.wordBoundaryKind(.simple), with: "version ")
            .replacing(#/(^|[^\d.])(\d+)\.(\d+)\.(\d+)(?![.\d])/#) { "\($0.1)\($0.2) dot \($0.3) dot \($0.4)" }
            .replacing(#/([A-Za-z0-9])_+(?=[A-Za-z0-9])/#) { "\($0.1) " }
            .replacing(#/\b([A-Z][a-z]{2,})(DB|JS)\b/#) { "\($0.1) \($0.2)" }
            .replacing(#/\b([A-Z]{2,5})s\b/#) { "\($0.1)'s" }
    }

    /// "live" and "lives" as verbs ("we live here", "she lives alone") written as "liv" and "livs":
    /// Kokoro reads a word the same way wherever it stands, and its lexicon has them only as the adjective and noun
    /// ("live music", "their lives"). Which one is meant is guessed from the words either side.
    static func verbLive(_ text: String) -> String {
        text.replacing(#/(?<before>[\w']+\s+)?\b(?<word>[Ll]ives?)\b(?!-)(?<after>\s+[\w']+)?/#) { match in
            let before = match.before.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            let after = match.after.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            let plural = match.word.count == 5
            let (notVerb, verbBefore) = plural ? (nounLivesBefore, verbLivesBefore) : (adjectiveLiveBefore, verbLiveBefore)
            guard !notVerb.contains(before), verbBefore.contains(before) || verbLiveAfter.contains(after) else { return String(match.output.0) }
            let word = (match.word.first == "L" ? "Liv" : "liv") + (plural ? "s" : "")
            return (match.before.map(String.init) ?? "") + word + (match.after.map(String.init) ?? "")
        }
    }

    private static let adjectiveLiveBefore: Set = ["a", "an", "the", "go", "goes", "going", "went", "gone", "is", "are", "was", "were", "be", "been", "being", "it's"]
    private static let verbLiveBefore: Set = [
        "i", "you", "we", "they", "to", "who", "will", "would", "can", "could", "should", "must", "might", "may", "shall",
        "do", "does", "did", "don't", "doesn't", "didn't", "can't", "cannot", "won't", "wouldn't", "couldn't", "shouldn't",
        "i'll", "you'll", "we'll", "they'll", "i'd", "you'd", "we'd", "they'd", "not", "never", "still", "also", "really",
        "just", "actually", "people", "let",
    ]
    private static let nounLivesBefore: Set = [
        "their", "our", "my", "your", "his", "her", "its", "the", "whose", "many", "of", "save", "saves", "saved", "saving",
        "lost", "these", "those", "two", "three", "nine", "own", "other", "change", "changed", "changes", "ruin", "ruined",
        "millions", "thousands", "hundreds", "daily", "everyday", "private", "personal", "past", "multiple",
    ]
    private static let verbLivesBefore: Set = [
        "he", "she", "it", "who", "which", "still", "also", "now", "currently", "only", "actually", "really", "never", "always",
        "everyone", "everybody", "someone", "somebody", "nobody", "one",
    ]
    private static let verbLiveAfter: Set = [
        "in", "with", "near", "at", "here", "there", "together", "alone", "abroad", "forever", "longer", "without", "off",
        "through", "among", "like", "happily", "by", "out", "up", "under", "within", "inside", "outside", "nearby", "apart",
        "next", "where", "for",
    ]

    /// "content" as an adjective or verb ("content with that", "content themselves") written as "kontent":
    /// Kokoro reads a word the same way wherever it stands, and `pronunciations` has it as the far more common noun.
    static func adjectiveContent(_ text: String) -> String {
        text.replacing(#/(?<before>[\w'’]+\s+)?\b(?<word>[Cc]ontent)\b(?!-)(?<after>\s+[\w'’]+)?/#) { match in
            let before = match.before.map { $0.trimmingCharacters(in: .whitespaces).lowercased().replacing("’", with: "'") } ?? ""
            let after = match.after.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            guard adjectiveContentBefore.contains(before) || verbContentAfter.contains(after)
                    || beforeEitherContent.contains(before) && adjectiveContentAfter.contains(after) else { return String(match.output.0) }
            return (match.before.map(String.init) ?? "") + (match.word.first == "C" ? "Kontent" : "kontent") + (match.after.map(String.init) ?? "")
        }
    }

    private static let adjectiveContentBefore: Set = [
        "i'm", "you're", "we're", "they're", "he's", "she's", "am", "feel", "feels", "felt", "feeling", "seem", "seems", "seemed",
        "perfectly", "quite", "entirely", "remain", "remains", "remained", "heart's", "hearts'",
    ]
    /// Words that come before the noun too ("this is content"), so what follows decides.
    private static let beforeEitherContent: Set = ["is", "are", "was", "were", "be", "been", "being", "not", "isn't", "aren't", "wasn't", "weren't"]
    private static let adjectiveContentAfter: Set = ["with", "to", "just", "simply", "merely"]
    /// Not "itself", which mostly follows the noun ("the content itself").
    private static let verbContentAfter: Set = ["myself", "yourself", "himself", "herself", "oneself", "ourselves", "yourselves", "themselves"]

    /// "abuse" and "excuse" as verbs ("abuse the system", "excuse me") written as "abuze" and "excuze",
    /// since `pronunciations` has them as the nouns, which end in an "s" sound.
    static func verbAbuseAndExcuse(_ text: String) -> String {
        let word = #/(abu|excu)s(es?)/#.ignoresCase()
        guard text.contains(word) else { return text }
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        tagger.setLanguage(.english, range: text.startIndex..<text.endIndex)
        var spoken = "", copied = text.startIndex
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass) { tag, range in
            if tag == .verb, let match = text[range].wholeMatch(of: word) {
                spoken += text[copied..<range.lowerBound] + match.output.1 + "z" + match.output.2
                copied = range.upperBound
            }
            return true
        }
        return spoken + text[copied...]
    }

    /// "affect" as the noun for how someone's feelings show ("a flat affect") written as "affekt",
    /// since `pronunciations` has it as the far more common verb.
    static func nounAffect(_ text: String) -> String {
        text.replacing(#/\b((?:an|the|of|my|your|his|her|their|flat|flattened|blunted|positive|negative)\s+aff)ect(s?)\b/#.ignoresCase()) { "\($0.1)ekt\($0.2)" }
    }

    /// Words abbreviated by their first and last letters around a count of the ones between, said in full.
    private static let numeronyms = [
        "k8s": "Kubernetes", "a11y": "accessibility", "i18n": "internationalization", "l10n": "localization",
        "o11y": "observability", "p13n": "personalization", "g11n": "globalization", "m17n": "multilingualization",
    ]

    /// Misaki IPA for technical terms Kokoro's lexicon lacks or gets wrong. Keys match exactly,
    /// or in lowercase when the key is lowercase, so "macos" covers "macOS" and "MacOS".
    public static let pronunciations: [String: String] = [
        // Data formats and protocols
        "JSON": "ʤˈAsᵊn",
        "YAML": "jˈæmᵊl",
        "TOML": "tˈɑmᵊl",
        "wasm": "wˈɑzᵊm",
        "webassembly": "wˈɛbəsˌɛmbli",
        "WASI": "wˈɑzi",
        "OAuth": "ˈO ˌɔθ",
        "CORS": "kˈɔɹz",
        "ssh": "ˌɛs ˌɛs ˈAʧ",
        "grpc": "ʤˌi ˌɑɹ pˌi sˈi",
        "protobuf": "pɹˈOtObˌʌf",
        "avro": "ˈævɹO",
        "webp": "wˈɛb pˈi",
        "webgl": "wˈɛb ʤˌi ˈɛl",
        "webgpu": "wˈɛb ʤˌi pˌi jˈu",
        "webrtc": "wˈɛb ˌɑɹ tˌi sˈi",
        "activitypub": "æktˈɪvəɾi pˌʌb",
        "fediverse": "fˈɛdəvˌɜɹs",
        "nostr": "nˈɑstəɹ",
        "wifi": "wˈIfˌI",
        // Hardware
        "CUDA": "kˈudə",
        "rocm": "ɹˈɑk ˈɛm",
        "SIMD": "sˈɪmdi",
        "CISC": "sˈɪsk",
        "riscv": "ɹˈɪsk fˈIv",
        "amd": "ˌA ˌɛm dˈi",
        "NUMA": "nˈumə",
        "nvme": "ˌɛn vˌi ˌɛm ˈi",
        "pcie": "pˌi sˌi ˌI ˈi",
        "arduino": "ɑɹdwˈinO",
        "vulkan": "vˈʌlkən",
        "opengl": "ˈOpən ʤˌi ˈɛl",
        "directx": "dəɹˈɛktˌɛks",
        // Operating systems and platforms
        "OS": "ˌO ˈɛs",
        "macos": "mˈæk ˌO ˈɛs",
        "ipados": "ˈIpˌæd ˌO ˈɛs",
        "watchos": "wˈɑʧ ˌO ˈɛs",
        "tvos": "tˌi vˈi ˌO ˈɛs",
        "visionos": "vˈɪʒən ˌO ˈɛs",
        "nixos": "nˈɪks ˌO ˈɛs",
        "centos": "sˈɛntˌɑs",
        "POSIX": "pˈɑzɪks",
        "SUSE": "sˈuzə",
        "freebsd": "fɹˈi bˌi ˌɛs dˈi",
        "openbsd": "ˈOpən bˌi ˌɛs dˈi",
        "netbsd": "nˈɛt bˌi ˌɛs dˈi",
        "debian": "dˈɛbiən",
        "wayland": "wˈAlənd",
        "xfce": "ˌɛks ˌɛf sˌi ˈi",
        "systemd": "sˈɪstəm dˈi",
        "cron": "kɹˈɑn",
        "ebpf": "ˌi bˌi pˌi ˈɛf",
        "dtrace": "dˈi tɹˌAs",
        "strace": "ˈɛs tɹˌAs",
        "epoll": "ˈipˌOl",
        "kqueue": "kˈA kjˌu",
        "mmap": "ˈɛm mˌæp",
        "malloc": "mˈælˌɑk",
        "printf": "pɹˈɪnt ˈɛf",
        "stdin": "stˈændəɹd ˈɪn",
        "stdout": "stˈændəɹd ˈWt",
        "qemu": "kˈimjˌu",
        "btrfs": "bˈʌɾəɹ ˌɛf ˈɛs",
        "ext": "ˌi ˌɛks tˈi",
        "seL": "ˌɛs ˌi ˈɛl",
        "selinux": "ˈɛs ˈi lˈɪnəks",
        "apparmor": "ˈæp ˌɑɹməɹ",
        "seccomp": "sˈɛk kˌɑmp",
        "iptables": "ˈI pˈi tˌAbᵊlz",
        "nftables": "ˌɛn ˈɛf tˌAbᵊlz",
        "dnsmasq": "dˌi ˌɛn ˈɛs mˌæsk",
        "openwrt": "ˈOpən dˌʌbᵊlju ˌɑɹ tˈi",
        "pfsense": "pˌi ˈɛf sˌɛns",
        "opnsense": "ˈOpən sˌɛns",
        "guix": "ɡˈiks",
        "nixpkgs": "nˈɪks pˌækɪʤᵻz",
        "dnf": "dˌi ˌɛn ˈɛf",
        "appimage": "ˈæp ˌɪmɪʤ",
        "iterm": "ˈI tˌɜɹm",
        "nushell": "nˈu ʃˌɛl",
        "xargs": "ˈɛks ˌɑɹɡz",
        "chroot": "ʧɹˈut",
        "fsync": "ˈɛf sˌɪŋk",
        "inode": "ˈI nˌOd",
        "execve": "ɪɡzˈɛk vˈi",
        "ioctl": "ˈI ˈɑktᵊl",
        "procfs": "pɹˈɑk ˌɛf ˈɛs",
        "sysfs": "sˈɪs ˌɛf ˈɛs",
        "tmpfs": "tˈɛmp ˌɛf ˈɛs",
        "cgroup": "sˈi ɡɹˌup",
        "cgroups": "sˈi ɡɹˌups",
        "openrc": "ˈOpən ˌɑɹ sˈi",
        "launchd": "lˈɔnʧ dˈi",
        // Languages and compilers
        "ocaml": "ˌOkˈæmᵊl",
        "erlang": "ˈɜɹlæŋ",
        "haskell": "hˈæskᵊl",
        "clojure": "klˈOʒəɹ",
        "golang": "ɡˈOlˌæŋ",
        "rustacean": "ɹʌstˈAʃən",
        "lua": "lˈuə",
        "luajit": "lˈuə ʤˌɪt",
        "matlab": "mˈætlˌæb",
        "TeX": "tˈɛk",
        "LaTeX": "lˈAtˌɛk",
        "typst": "tˈIpst",
        "JIT": "ʤˈɪt",
        "cpp": "sˌi pˌi pˈi",
        "rustc": "ɹˈʌst sˈi",
        "rustup": "ɹˈʌstˌʌp",
        "clippy": "klˈɪpi",
        "miri": "mˈɪɹi",
        "emscripten": "ɛmskɹˈɪptən",
        "valgrind": "vˈælɡɹˌɪnd",
        "gdb": "ʤˌi dˌi bˈi",
        "lldb": "ˌɛl ˌɛl dˌi bˈi",
        "GHCi": "ʤˌi ˌAʧ sˌi ˈI",
        "agda": "ˈæɡdə",
        "coq": "kˈOk",
        "isabelle": "ˈɪzəbˌɛl",
        "pharo": "fˈɑɹO",
        "elisp": "ˈi lˌɪsp",
        "tcl": "tˈɪkᵊl",
        "graalvm": "ɡɹˈAl vˌi ˈɛm",
        "openjdk": "ˈOpən ʤˌA dˌi kˈA",
        "rustfmt": "ɹˈʌst fˈɔɹmˌæt",
        "gofmt": "ɡˈO fˈʌmpt",
        "musl": "mˈʌsᵊl",
        "glibc": "ʤˈi lˌɪb sˈi",
        "libc": "lˈɪb sˈi",
        "libuv": "lˈɪb jˌu vˈi",
        "pthread": "pˈi θɹˌɛd",
        "pthreads": "pˈi θɹˌɛdz",
        "serde": "sˈɜɹdi",
        "objdump": "ˈɑbʤ dˌʌmp",
        "readelf": "ɹˈid ˌɛlf",
        "dlopen": "dˌi ˈɛl ˌOpən",
        "ccache": "sˈi kˌæʃ",
        "sccache": "ˌɛs sˈi kˌæʃ",
        "bazel": "bˈAzᵊl",
        "cmake": "sˈi mˌAk",
        "meson": "mˈɛsˌɑn",
        "vcpkg": "vˌi sˌi pˈækɪʤ",
        // Libraries, frameworks and tools
        "nginx": "ˈɛnʤənˌɛks",
        "kubernetes": "kˌubəɹnˈɛtiz",
        "kubectl": "kjˈub kəntɹˈOl",
        "istio": "ˈɪstiˌO",
        "ansible": "ˈænsəbᵊl",
        "podman": "pˈɑdmˌæn",
        "homebrew": "hˈOmbɹˌu",
        "powershell": "pˈWəɹʃˌɛl",
        "zsh": "zˌi ˌɛs ˈAʧ",
        "tmux": "tˈimˌʌks",
        "sudo": "sˈudˌu",
        "sed": "sˈɛd",
        "jq": "ʤˌA kjˈu",
        "wget": "dˈʌbᵊlju ɡˌɛt",
        "fzf": "ˌɛf zˌi ˈɛf",
        "ripgrep": "ɹˈɪpɡɹˌɛp",
        "emacs": "ˈimˌæks",
        "neovim": "nˈiOvˌɪm",
        "vscode": "vˌi ˌɛs kˈOd",
        "xcode": "ˈɛkskˌOd",
        "openssl": "ˈOpən ˌɛs ˌɛs ˈɛl",
        "wireguard": "wˈIəɹɡˌɑɹd",
        "jujutsu": "ʤuʤˈʊtsu",
        "npm": "ˌɛn pˌi ˈɛm",
        "pnpm": "pˌi ˌɛn pˌi ˈɛm",
        "pypi": "pˈI pˌi ˈI",
        "conda": "kˈɑndə",
        "uv": "jˌu vˈi",
        "deno": "dˈinO",
        "vite": "vˈit",
        "webpack": "wˈɛbpˌæk",
        "rollup": "ɹˈOlˌʌp",
        "esbuild": "ˈi ˈɛs bˌɪld",
        "eslint": "ˈi ˈɛs lˌɪnt",
        "vue": "vjˈu",
        "nuxt": "nˈʌkst",
        "sveltekit": "svˈɛltkˌɪt",
        "qwik": "kwˈɪk",
        "astro": "ˈæstɹO",
        "htmx": "ˌAʧ tˌi ˌɛm ˈɛks",
        "jquery": "ʤˈAkwˌɪɹi",
        "tauri": "tˈWɹi",
        "django": "ʤˈæŋɡO",
        "fastapi": "fˈæst ˌA pˌi ˈI",
        "laravel": "lˈæɹəvˌɛl",
        "swiftui": "swˈɪft jˌu ˈI",
        "numpy": "nˈʌmpˌI",
        "scipy": "sˈIpˌI",
        "jupyter": "ʤˈupəɾəɹ",
        "pytorch": "pˈItˌɔɹʧ",
        "tensorflow": "tˈɛnsəɹflˌO",
        "ONNX": "ˈɑnɪks",
        "vllm": "vˈi ˌɛl ˌɛl ˈɛm",
        "pandoc": "pˈændˌɑk",
        "asciidoc": "ˈæskidˌɑk",
        "webkit": "wˈɛbkˌɪt",
        "firefox": "fˈIəɹfˌɑks",
        "ollama": "Olˈɑmə",
        "langchain": "lˈæŋʧˌAn",
        "llamaindex": "lˈɑmə ˌɪndɛks",
        "JAX": "ʤˈæks",
        "xgboost": "ˌɛks ʤˌi bˈust",
        "sklearn": "sˈIkɪt lˌɜɹn",
        "cudnn": "kjˌu dˌi ˌɛn ˈɛn",
        "NCCL": "nˈɪkᵊl",
        "qlora": "kjˈu lˌɔɹə",
        "MoE": "ˌɛm ˌO ˈi",
        "relu": "ɹˈAlu",
        "tiktoken": "tˈɪk tˌOkən",
        "dalle": "dˈɑli",
        "trpc": "tˌi ˌɑɹ pˌi sˈi",
        "vitest": "vˈit ˌɛst",
        "shadcn": "ʃˈæd sˌi ˈɛn",
        "liveview": "lˈIv vjˌu",
        "etcd": "ˌɛt sˌi dˈi",
        "traefik": "tɹˈæfɪk",
        "haproxy": "ˌAʧ ˈA pɹˌɑksi",
        "memcached": "mˈɛm kˌæʃ dˈi",
        "rabbitmq": "ɹˈæbɪt ˌɛm kjˈu",
        "zeromq": "zˈɪɹO ˌɛm kjˈu",
        "NATS": "nˈæts",
        "hadoop": "hədˈup",
        "certbot": "sˈɜɹt bˌɑt",
        "sqlx": "ˌɛs kjˌu ˌɛl ˈɛks",
        // Databases
        "postgres": "pˈOstɡɹˌɛs",
        "postgresql": "pˈOstɡɹˌɛs kjˌu ˈɛl",
        "postgis": "pˈOstʤˌɪs",
        "pgvector": "pˌi ʤˈi vˈɛktəɹ",
        "mysql": "mˌI ˌɛs kjˌu ˈɛl",
        "sqlite": "ˌɛs kjˌu lˈIt",
        "nosql": "nˈO sˈikwəl",
        "sqlalchemy": "ˌɛs kjˌu ˈɛl ˈælkəmi",
        "graphql": "ɡɹˈæf kjˌu ˈɛl",
        "redis": "ɹˈɛdɪs",
        "kafka": "kˈɑfkə",
        "clickhouse": "klˈɪkhˌWs",
        "bigquery": "bˈɪɡkwˌɪɹi",
        "databricks": "dˈAɾəbɹˌɪks",
        "prisma": "pɹˈɪzmə",
        "qdrant": "kwˈɑdɹənt",
        "weaviate": "wivˈiˌAt",
        "libsql": "lˈɪb ˌɛs kjˌu ˈɛl",
        "TiDB": "tˈI dˌi bˈi",
        // Companies and services
        "github": "ɡˈɪthˌʌb",
        "gitlab": "ɡˈɪtlˌæb",
        "gitea": "ɡˈɪtˌi",
        "forgejo": "fɔɹʤˈAO",
        "codeberg": "kˈOdbˌɜɹɡ",
        "openai": "ˌOpən ˌA ˈI",
        "xAI": "ˈɛks ˌA ˈI",
        "deepseek": "dˈipsˌik",
        "qwen": "kwˈɛn",
        "chatgpt": "ʧˈæt ʤˌi pˌi tˈi",
        "FAANG": "fˈæŋ",
        "ycombinator": "wˈI kˈɑmbənˌAɾəɹ",
        "spacex": "spˈAsˌɛks",
        "starlink": "stˈɑɹlˌɪŋk",
        "qualcomm": "kwˈɑlkˌɑm",
        "huawei": "wˈɑwˌA",
        "xiaomi": "ʃˈWmi",
        "bytedance": "bˈItdˌæns",
        "tiktok": "tˈɪktˌɑk",
        "linkedin": "lˈɪŋktˌɪn",
        "whatsapp": "wˈʌtsˌæp",
        "substack": "sˈʌbstˌæk",
        "bluesky": "blˈuskˌI",
        "figma": "fˈɪɡmə",
        "jetbrains": "ʤˈɛtbɹˌAnz",
        "jira": "ʤˈɪɹə",
        "pagerduty": "pˈAʤəɹdˌuɾi",
        "datadog": "dˈAɾədˌɔɡ",
        "grafana": "ɡɹəfˈɑnə",
        "opentelemetry": "ˈOpən təlˈɛmətɹi",
        "shopify": "ʃˈɑpəfˌI",
        "bitwarden": "bˈɪtwˌɔɹdən",
        "tailscale": "tˈAlskˌAl",
        "cloudflare": "klˈWdflˌɛɹ",
        "vercel": "vəɹsˈɛl",
        "netlify": "nˈɛtləfˌI",
        "heroku": "həɹˈOku",
        "supabase": "sˈupəbˌAs",
        "hetzner": "hˈɛtsnəɹ",
        "digitalocean": "dˈɪʤəɾᵊl ˈOʃən",
        "linode": "lˈInˌOd",
        "iphone": "ˈIfˌOn",
        "ipad": "ˈIpˌæd",
        "icloud": "ˈIklˌWd",
        "airpods": "ˈɛɹpˌɑdz",
        "macbook": "mˈækbˌʊk",
        // Everything else
        "PhD": "pˌi ˌAʧ dˈi",
        "paas": "pˈæs",
        "iaas": "ˈIæs",
        "FOSS": "fˈɑs",
        "YAGNI": "jˈæɡni",
        "ethereum": "əθˈɪɹiəm",
        "monero": "mənˈɛɹO",
        "defi": "dˈifˌI",
        "gwern": "ɡwˈɜɹn",
        "voila": "vwɑlˈɑ",
        "voilà": "vwɑlˈɑ",
        // "live" and "lives" as verbs (see `verbLive(_:)`)
        "liv": "lˈɪv",
        "livs": "lˈɪvz",
        // "content" as a noun, and as an adjective or verb (see `adjectiveContent(_:)`)
        "content": "kˈɑntɛnt",
        "contents": "kˈɑntɛnts",
        "kontent": "kəntˈɛnt",
        // "abuse" and "excuse" as nouns, and as verbs (see `verbAbuseAndExcuse(_:)`)
        "abuse": "əbjˈus",
        "abuses": "əbjˈusᵻz",
        "abuze": "əbjˈuz",
        "abuzes": "əbjˈuzᵻz",
        "excuse": "ɪkskjˈus",
        "excuses": "ɪkskjˈusᵻz",
        "excuze": "ɪkskjˈuz",
        "excuzes": "ɪkskjˈuzᵻz",
        // "affect" as a verb, and as a noun (see `nounAffect(_:)`)
        "affect": "əfˈɛkt",
        "affects": "əfˈɛkts",
        "affekt": "ˈæfˌɛkt",
        "affekts": "ˈæfˌɛkts",
        // Everyday words
        "recipes": "ɹˈɛsəpˌiz",
    ]
}
