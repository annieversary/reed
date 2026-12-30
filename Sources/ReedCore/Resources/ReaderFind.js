// Keep the document intact: notes and narration also use ranges in the article.
window.reedFind = (() => {
    const style = document.createElement('style');
    style.textContent = `
        ::highlight(reed-matches) { background-color: rgba(245, 202, 64, .35); }
        ::highlight(reed-current) { color: #241900; background-color: #ffbd47; }`;
    document.head.appendChild(style);

    const fold = text => text.normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase();
    const blocks = 'p,div,h1,h2,h3,h4,h5,h6,li,dt,dd,blockquote,section,article,header,footer,aside,figure,figcaption,pre,td,th,main';
    // Map offsets in the searchable text back to the original nodes. Find keeps word boundaries
    // across inline markup. For snippets, ignore spacing since ArticleText inserts spaces at every tag.
    const scan = snippet => {
        const main = document.querySelector('body > main') ?? document.body;
        const header = document.querySelector('body > header');
        const nodes = [], offsets = [], ends = [];
        let text = '', block, space = true;
        for (const root of snippet || !header || main === document.body ? [main] : [header, main]) {
            const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
            for (let node; (node = walker.nextNode());) {
                if (node.localName === 'br') block = null;
                const formula = snippet && node.localName === 'math';
                if (!formula && node.nodeType !== Node.TEXT_NODE) continue;
                if (node.parentElement.closest('script,style,[hidden],.reed-next') || (snippet && node.parentElement.closest('math'))) continue;
                const raw = formula ? node.getAttribute('aria-label') ?? node.textContent : node.data;
                if (!snippet) {
                    const next = node.parentElement.closest(blocks);
                    if (next !== block && !space) {
                        text += ' ';
                        space = true;
                    }
                    block = next;
                }
                let offset = 0;
                for (const char of raw) {
                    const whitespace = /\s/.test(char);
                    const value = whitespace ? (snippet || space ? '' : ' ') : fold(char);
                    if (value) space = whitespace;
                    for (let i = 0; i < value.length; i++) {
                        nodes[text.length + i] = node;
                        offsets[text.length + i] = offset;
                        ends[text.length + i] = offset + char.length;
                    }
                    text += value;
                    offset += char.length;
                }
            }
        }
        const range = (at, length) => {
            const last = at + length - 1;
            const span = document.createRange();
            if (nodes[at].localName === 'math') span.setStartBefore(nodes[at]);
            else span.setStart(nodes[at], offsets[at]);
            if (nodes[last].localName === 'math') span.setEndAfter(nodes[last]);
            else span.setEnd(nodes[last], ends[last]);
            return span;
        };
        return {text, range};
    };

    let query = '', excerpt = null, matches = [], current = 0, initial = 0, article;
    const clear = () => {
        CSS.highlights?.delete('reed-current');
        CSS.highlights?.delete('reed-matches');
        matches = [];
        initial = 0;
    };
    const reveal = range => {
        const box = range.getBoundingClientRect();
        window.reedNarration?.detach();
        reedProgress.jump(scrollY + box.top - innerHeight * .35);
    };
    // Use the context around SQLite's first highlighted term to distinguish repeated occurrences.
    const passage = snippet => {
        const page = scan(true);
        const parts = fold(snippet.replace(/^…|…$/g, '').replace(/\s/g, '')).split(/[\x02\x03]/);
        if (!parts[1]) return null;
        const start = page.text.indexOf(parts.join(''));
        const at = start >= 0 ? start + parts[0].length : page.text.indexOf(parts[1]);
        return at < 0 ? null : page.range(at, parts[1].length);
    };
    const collect = () => {
        clear();
        if (!query) {
            article = null;
            return;
        }
        article ??= scan(false);
        for (let at = article.text.indexOf(query); at >= 0; at = article.text.indexOf(query, at + query.length)) {
            matches.push(article.range(at, query.length));
        }
        if (excerpt === null) return;
        const target = excerpt && passage(excerpt);
        const inPassage = range => range.compareBoundaryPoints(Range.START_TO_START, target) === 0;
        // Library search accepts separated words and prefixes. If the ranked match isn't
        // a literal phrase, navigate the matching words in reading order instead.
        if (!matches.length || (target && !matches.some(inPassage))) {
            const terms = query.match(/[\p{L}\p{N}]+/gu) ?? [];
            matches = [];
            for (const word of article.text.matchAll(/[\p{L}\p{N}]+/gu)) {
                if (terms.some(term => word[0].startsWith(term))) matches.push(article.range(word.index, word[0].length));
            }
        }
        if (!target) return;
        // A spoken formula, for example, may only be present in the index.
        if (!matches.some(inPassage)) {
            matches.push(target);
            matches.sort((a, b) => a.compareBoundaryPoints(Range.START_TO_START, b));
        }
        initial = matches.findIndex(inPassage);
    };
    const paint = () => {
        if (!CSS.highlights || !matches.length) return;
        const others = new Highlight();
        matches.forEach((range, i) => { if (i !== current) others.add(range); });
        CSS.highlights.set('reed-matches', others);
        CSS.highlights.set('reed-current', new Highlight(matches[current]));
    };
    return {
        find(value, index, snippet = null) {
            const needle = fold(value.trim().replace(/\s+/g, ' '));
            if (needle !== query || excerpt !== snippet) {
                query = needle;
                excerpt = snippet;
                collect();
            }
            if (!matches.length) return {index: 0, count: 0};
            current = (index ?? initial) % matches.length;
            paint();
            reveal(matches[current]);
            return {index: current, count: matches.length};
        },
        // Narration moves text into and out of spans when the spoken sentence changes.
        refresh() {
            article = null;
            if (!query || !matches.length) return;
            collect();
            if (current >= matches.length) current = 0;
            paint();
        },
    };
})();
