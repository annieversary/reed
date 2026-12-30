// Matches each passage read aloud to the element holding it, by text and in reading order. While narrating,
// the current sentence is tinted (or its whole passage, if the sentence can't be found) and kept in view;
// scrolling away stops that and reports which way it went.
// Tapping a sentence asks to read from there.
window.reedNarration = (() => {
    const blocks = 'p,h1,h2,h3,h4,h5,h6,li,dt,dd,blockquote,div,section,article,header,footer,aside,main,figure,figcaption,img,pre[role="paragraph"]';
    const squash = text => text.replace(/\s+/g, '');
    // Narration reads a formula as ArticleText does: by its spoken label, as its text when that's plain,
    // or not at all. Each is read whole, so a sentence can only start or end beside one.
    const formulaText = math => math.getAttribute('aria-label')
        ?? (/^[^\\^_{]*$/.test(math.getAttribute('alttext') ?? '\\') ? math.textContent : '');
    // A picture reads as ArticleSpeech reads it: by its alt text, as a passage of its own, unless it sits beside text,
    // or its alt text is TeX, a file name, or a word like "image".
    const breaks = 'p,div,h1,h2,h3,h4,h5,h6,li,ul,ol,dl,dt,dd,blockquote,section,article,header,footer,aside,main,hr,br,'
        + 'figure,pre,table,svg,script,style,span.missing-image';
    const worthReading = alt => /[\p{L}\p{N}]/u.test(alt) && !/[\\^_{]/.test(alt)
        && !/^.*\.(jpe?g|png|gif|webp|avif|svg|bmp|tiff?|heic)$/i.test(alt)
        && !/^(image|img|picture|pic|photo|figure|graphic|untitled|null|undefined)\s*\d*$/i.test(alt);
    // The text between the block boundaries either side of `img`, which ArticleSpeech reads as one passage.
    const besideText = img => {
        if (img.closest('figure')) return false;
        let inline = img;
        while (inline.parentElement && !inline.parentElement.matches(breaks)) inline = inline.parentElement;
        const isBreak = node => node.nodeType === Node.ELEMENT_NODE && (node.matches(breaks) || node.querySelector(breaks));
        const run = [inline];
        for (let node = inline.previousSibling; node && !isBreak(node); node = node.previousSibling) run.push(node);
        for (let node = inline.nextSibling; node && !isBreak(node); node = node.nextSibling) run.push(node);
        return run.some(node => /[\p{L}\p{N}]/u.test(node.textContent));
    };
    const imageText = img => {
        const alt = img.alt.trim().replace(/\s+/g, ' ');
        return worthReading(alt) && !img.closest('figcaption') && !besideText(img) ? `Image: ${alt}` : '';
    };
    // Footnote markers, which ArticleSpeech leaves out: a superscript holding just a number, letter or symbol,
    // unless it follows a digit as an exponent would, or an in-page link holding just a number or symbol.
    const isFootnote = element => {
        const text = element.textContent.trim();
        if (element.localName === 'sup') {
            return /^\[?(\d{1,3}|[a-z]|[*†‡§]{1,3})\]?$/u.test(text) && !/\d$/.test(element.previousSibling?.textContent ?? '');
        }
        return /^\[?(\d{1,3}|[*†‡§]{1,3}|↩[︎️]?)\]?$/u.test(text);
    };
    const markers = 'sup, a[href^="#"]';
    const unspoken = 'section[role="doc-bibliography"], span[role="doc-biblioref"], figure.equation, '
        + 'pre:not([role="paragraph"]), table, svg, script, style, span.missing-image';
    const inFootnote = node => {
        for (let element = node.parentElement.closest(markers); element; element = element.parentElement?.closest(markers)) {
            if (isFootnote(element)) return true;
        }
        return false;
    };
    // The text nodes, formulas and pictures narration reads within `element`, in order.
    const spokenParts = element => {
        const walker = document.createTreeWalker(element, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
            acceptNode: node => node.nodeType === Node.ELEMENT_NODE && node.matches(unspoken) ? NodeFilter.FILTER_REJECT
                : node.localName === 'math' || (node.localName === 'img' && imageText(node))
                || (node.nodeType === Node.TEXT_NODE && !node.parentElement.closest('math') && !inFootnote(node))
                ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP
        });
        const parts = [];
        for (let node; (node = walker.nextNode());) parts.push(node);
        return parts;
    };
    const partText = part => part.nodeType === Node.TEXT_NODE ? part.data : part.localName === 'img' ? imageText(part) : formulaText(part);
    // A caption can repeat the alt text or a panel's caption verbatim. Only match the one read aloud.
    const captioned = new Set();
    for (const caption of document.querySelectorAll('figure figcaption')) {
        if (spokenParts(caption).some(part => /[\p{L}\p{N}]/u.test(partText(part)))) captioned.add(caption.closest('figure'));
    }
    const readInFigure = part => {
        const figure = part.parentElement.closest('figure');
        if (!figure) return true;
        for (let outer = figure.parentElement.closest('figure'); outer; outer = outer.parentElement.closest('figure')) {
            if (captioned.has(outer)) return false;
        }
        return captioned.has(figure) ? !!part.parentElement.closest('figcaption') : part.localName === 'img';
    };
    const style = document.createElement('style');
    style.textContent = `
        :root { --narrating: color-mix(in srgb, var(--accent) 9%, transparent); }
        @media (prefers-color-scheme: dark) { :root { --narrating: color-mix(in srgb, var(--accent) 15%, transparent); } }
        :where(${blocks}) { transition: background-color .5s, box-shadow .5s; }
        :root { --narrating-sentence: color-mix(in srgb, var(--accent) 20%, transparent); }
        @media (prefers-color-scheme: dark) { :root { --narrating-sentence: color-mix(in srgb, var(--accent) 32%, transparent); } }
        .reed-narrating { background-color: var(--narrating); box-shadow: 0 0 0 .4em var(--narrating); border-radius: .25em; }
        .reed-sentence { background-color: var(--narrating-sentence); }
        .reed-narration-active .reed-passage { cursor: pointer; }`;
    document.head.appendChild(style);
    // Pictures are local files, so they load at once rather than lazily as they near the screen; following waits for them
    // so the page doesn't shift under what's being read, but not for long, in case one never settles.
    for (const img of document.images) img.loading = 'eager';
    const imagesLoaded = Promise.race([
        Promise.all(Array.from(document.images).map(img => img.complete ? null
            : new Promise(resolve => { img.addEventListener('load', resolve); img.addEventListener('error', resolve); }))),
        new Promise(resolve => setTimeout(resolve, 1500)),
    ]);

    let elements = [], sentences = [], passagesOf = new Map();
    let current = null, currentIndex = null, currentSentence = null;
    // Whether what's being read is kept on screen:
    // - idle: nothing is being read;
    // - following: it is, the page scrolling along as it moves;
    // - scrolled: the reader scrolled by hand, last at `at`, and it hasn't left the screen since;
    // - away: it has left the screen since, and is `direction` of it ('up' or 'down'), or '' when back on screen
    //   without the reader scrolling there. Scrolling it back into view follows it again.
    let view = {mode: 'idle'};
    // What's being read: the sentence's range when it was found, otherwise its passage's element.
    let target = null, marks = [], tintedFormulas = [];

    // The page's spoken text, without whitespace, is read through once in order: each passage is found after the one
    // before it, so text that repeats is matched where it's read. Its element is the innermost block holding all of it.
    // A passage not found from there is looked for from the start, leaving where the next is looked for unchanged,
    // as does one found far out of place.
    const locate = passages => {
        let text = '';
        // The part holding each character, and the span of characters each block holds.
        const owners = [], spans = new Map();
        for (const part of spokenParts(document.body)) {
            if (!readInFigure(part)) continue;
            const start = text.length;
            text += squash(partText(part));
            if (text.length === start) continue;
            owners.length = text.length;
            owners.fill(part, start);
            for (let element = part.nodeType === Node.ELEMENT_NODE ? part : part.parentElement;
                 element && element !== document.body; element = element.parentElement) {
                if (!element.matches(blocks)) continue;
                const span = spans.get(element);
                if (span) span[1] = text.length; else spans.set(element, [start, text.length]);
            }
        }
        const targets = passages.map(squash);
        const onPage = targets.map(target => Boolean(target) && text.includes(target));
        let read = 0;
        return targets.map((target, index) => {
            if (!onPage[index]) return null;
            let at = text.indexOf(target, read);
            const ordered = at >= 0;
            if (!ordered) at = text.indexOf(target);
            const end = at + target.length;
            // A passage found out of place, far ahead, would leave the ones after it behind; one of the next few
            // being found only between here and there gives it away.
            const following = [];
            for (let after = index + 1; after < targets.length && following.length < 3; after++) {
                if (onPage[after]) following.push(targets[after]);
            }
            const ahead = ordered && following.some(next => text.includes(next, read) && !text.includes(next, end));
            const part = owners[at];
            let found = part.nodeType === Node.ELEMENT_NODE ? part : part.parentElement;
            for (; found && found !== document.body; found = found.parentElement) {
                const span = spans.get(found);
                if (span && span[1] >= end) break;
            }
            if (ordered && !ahead) read = end;
            return found === document.body ? null : found;
        });
    };
    // The range of each sentence of the passages at `indexes`, all held by `element`, matching text the same way passages
    // are matched and each sentence after the one before; null where a sentence can't be found.
    const sentenceRanges = (element, indexes) => {
        // Each character's range: within its text node, or around its whole formula or picture.
        const characters = [];
        let text = '';
        for (const part of spokenParts(element)) {
            const content = partText(part);
            const formulaAt = part.nodeType === Node.TEXT_NODE ? null : Array.prototype.indexOf.call(part.parentNode.childNodes, part);
            for (let offset = 0; offset < content.length; offset++) {
                if (/\s/.test(content[offset])) continue;
                characters.push(formulaAt === null ? [part, offset, part, offset + 1] : [part.parentNode, formulaAt, part.parentNode, formulaAt + 1]);
                text += content[offset];
            }
        }
        let from = 0;
        return indexes.map(index => (sentences[index] ?? []).map(sentence => {
            sentence = squash(sentence);
            const at = sentence ? text.indexOf(sentence, from) : -1;
            if (at < 0) return null;
            from = at + sentence.length;
            const range = document.createRange();
            range.setStart(characters[at][0], characters[at][1]);
            range.setEnd(characters[from - 1][2], characters[from - 1][3]);
            return range;
        }));
    };
    // Wraps the text in `range` in tinted spans, one per text node, so it can cross inline elements like links.
    // Formulas are tinted whole, since spans inside one would break its layout.
    const mark = range => {
        const container = range.commonAncestorContainer;
        tintedFormulas = container.nodeType === Node.ELEMENT_NODE
            ? Array.from(container.querySelectorAll('math')).filter(math => range.intersectsNode(math)) : [];
        tintedFormulas.forEach(math => math.classList.add('reed-sentence'));
        const pieces = [];
        const walker = document.createTreeWalker(range.commonAncestorContainer, NodeFilter.SHOW_TEXT);
        for (let node = walker.currentNode.nodeType === Node.TEXT_NODE ? walker.currentNode : walker.nextNode(); node; node = walker.nextNode()) {
            if (!range.intersectsNode(node) || node.parentElement?.closest('math')) continue;
            const start = node === range.startContainer ? range.startOffset : 0;
            const end = node === range.endContainer ? range.endOffset : node.length;
            if (start < end) pieces.push([node, start, end]);
        }
        marks = pieces.map(([node, start, end]) => {
            if (end < node.length) node.splitText(end);
            if (start > 0) node = node.splitText(start);
            const span = document.createElement('span');
            span.className = 'reed-sentence';
            node.parentNode.insertBefore(span, node);
            span.appendChild(node);
            return span;
        });
        const tinted = [...marks, ...tintedFormulas].sort((a, b) => a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1);
        if (!tinted.length) return null;
        const marked = document.createRange();
        marked.setStartBefore(tinted[0]);
        marked.setEndAfter(tinted[tinted.length - 1]);
        return marked;
    };
    const unmark = () => {
        for (const span of marks) {
            const parent = span.parentNode;
            if (!parent) continue;
            while (span.firstChild) parent.insertBefore(span.firstChild, span);
            span.remove();
            parent.normalize();
        }
        marks = [];
        tintedFormulas.forEach(math => math.classList.remove('reed-sentence'));
        tintedFormulas = [];
    };
    const inView = element => {
        const box = element.getBoundingClientRect();
        return box.bottom > 0 && box.top < innerHeight;
    };
    const scrollToCurrent = always => imagesLoaded.then(() => {
        if (!target || detached()) return;
        const box = target.getBoundingClientRect();
        if (!always && box.top >= 0 && box.bottom <= innerHeight * 0.75) return;
        window.scrollTo({top: scrollY + box.top - innerHeight * 0.2, behavior: 'smooth'});
    });
    // Tells the app whether what's being read is above or below the screen, or '' when it's in view or followed.
    const setView = next => {
        const away = next.mode === 'away' ? next.direction : '';
        if (away !== (view.mode === 'away' ? view.direction : '')) window.webkit.messageHandlers.narrationAway.postMessage(away);
        view = next;
    };
    const detached = () => view.mode === 'scrolled' || view.mode === 'away';
    // The scrolled or away view as of `at`, given where what's being read is now.
    const scrolledView = at => target && !inView(target)
        ? {mode: 'away', at, direction: target.getBoundingClientRect().top < 0 ? 'up' : 'down'}
        : view.mode === 'away' ? {mode: 'away', at, direction: ''} : {mode: 'scrolled', at};

    const scrollKeys = ['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End', ' '];
    const scrolledByHand = event => {
        if (view.mode === 'idle' || (event.type === 'keydown' && !scrollKeys.includes(event.key))) return;
        setView(view.mode === 'following' ? {mode: 'scrolled', at: Date.now()} : {...view, at: Date.now()});
    };
    for (const type of ['wheel', 'touchmove', 'keydown']) window.addEventListener(type, scrolledByHand, {passive: true});
    window.addEventListener('scroll', () => {
        if (!detached() || !target) return;
        // Scrolling back to what's being read picks following up again.
        setView(view.mode === 'away' && inView(target) ? {mode: 'following'} : scrolledView(Date.now()));
    }, {passive: true});
    // The passage and sentence at a point on screen, found by where the caret would go there.
    const sentenceAt = (x, y, target) => {
        let element = target ?? document.elementFromPoint(x, y);
        while (element && !passagesOf.has(element)) element = element.parentElement;
        if (!element) return null;
        const indexes = passagesOf.get(element);
        let passage = indexes[0], sentence = 0;
        const caret = document.caretRangeFromPoint?.(x, y);
        if (caret && element.contains(caret.startContainer)) {
            sentenceRanges(element, indexes).forEach((ranges, at) => ranges.forEach((range, number) => {
                if (range && range.comparePoint(caret.startContainer, caret.startOffset) >= 0) [passage, sentence] = [indexes[at], number];
            }));
        }
        return {passage, sentence};
    };
    // Reads from the sentence tapped.
    document.addEventListener('click', event => {
        if (currentIndex === null || event.target.closest('a, button') || !getSelection().isCollapsed) return;
        const found = sentenceAt(event.clientX, event.clientY, event.target);
        if (found && (found.passage !== currentIndex || found.sentence !== currentSentence)) {
            window.webkit.messageHandlers.narrationJump.postMessage(found);
        }
    });

    return {
        // The element holding each passage, or null where it wasn't found.
        get elements() { return elements; },
        // Each passage's sentences, as narration reads them.
        get sentences() { return sentences; },
        sentenceAt,
        // The range of each of the passage's sentences, found afresh since tinting what's read moves the text into new nodes;
        // null where a sentence can't be found.
        ranges(passage) {
            const element = elements[passage];
            if (!element) return [];
            const shared = passagesOf.get(element);
            return sentenceRanges(element, shared)[shared.indexOf(passage)];
        },
        setPassages(passages) {
            sentences = passages;
            elements = locate(passages.map(list => list.join(' ')));
            passagesOf = new Map();
            elements.forEach((element, index) => {
                if (!element) return;
                if (!passagesOf.has(element)) passagesOf.set(element, []);
                passagesOf.get(element).push(index);
                element.classList.add('reed-passage');
            });
        },
        // The first passage at least partly on screen.
        visible() {
            const index = elements.findIndex(element => element && element.getBoundingClientRect().bottom > 4);
            return index < 0 ? null : index;
        },
        show(index, sentence) {
            document.documentElement.classList.add('reed-narration-active');
            currentIndex = index;
            currentSentence = sentence;
            // A scroll that left what was being read on screen, and has settled, didn't mean to stop following it.
            if (view.mode === 'idle' || (detached() && target && inView(target) && Date.now() - view.at > 1000)) {
                setView({mode: 'following'});
            }
            current?.classList.remove('reed-narrating');
            unmark();
            current = elements[index] ?? null;
            const shared = current ? passagesOf.get(current) : [];
            const range = current ? sentenceRanges(current, shared)[shared.indexOf(index)]?.[sentence] : null;
            const marked = range ? mark(range) : null;
            if (!marked) current?.classList.add('reed-narrating');
            target = marked ?? current;
            if (view.mode === 'following') scrollToCurrent(false);
            else setView(scrolledView(view.at));
            window.reedNotes?.refresh();
            window.reedFind?.refresh();
        },
        // Jumping to a section or search match is like scrolling away by hand.
        detach() {
            if (view.mode !== 'idle') setView(scrolledView(Date.now()));
        },
        // Back to what's being read, following it again.
        follow() {
            if (view.mode !== 'idle') setView({mode: 'following'});
            scrollToCurrent(true);
        },
        clear() {
            document.documentElement.classList.remove('reed-narration-active');
            current?.classList.remove('reed-narrating');
            unmark();
            current = null;
            target = null;
            currentIndex = null;
            currentSentence = null;
            setView({mode: 'idle'});
            window.reedNotes?.refresh();
            window.reedFind?.refresh();
        },
    };
})();
