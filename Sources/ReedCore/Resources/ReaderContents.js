// Keep the actual headings: names and publisher IDs can repeat, and some headings
// (notably transcript chapters) contain links that should stay untouched.
window.reedContents = (() => {
    const main = document.querySelector('body > main') ?? document.body;
    const targets = [], headings = [], parents = [];
    for (const element of main.querySelectorAll('h1,h2,h3,h4,h5,h6')) {
        if (element.closest('body > header, nav, [hidden], [aria-hidden="true"]') || !element.getClientRects().length) continue;
        const title = element.innerText.replace(/\s+/g, ' ').trim();
        if (!title) continue;
        // A skipped level still makes just one step down from the enclosing section.
        const level = Number(element.localName[1]);
        while (parents.length && parents.at(-1) >= level) parents.pop();
        headings.push({title, depth: parents.length});
        targets.push(element);
        parents.push(level);
    }

    // Measure only when opening the contents or jumping. Images, text size and
    // window width can all have changed since the article loaded.
    const inset = 24;
    let selected;
    return {
        headings,
        current() {
            if (selected && selected.y === scrollY) return selected.index;
            return targets.findLastIndex(element => element.getBoundingClientRect().top <= inset + 1);
        },
        jump(index) {
            if (index !== -1 && !targets[index]) return;
            window.reedNarration?.detach();
            reedProgress.jump(index === -1 ? 0 : scrollY + targets[index].getBoundingClientRect().top - inset);
            // Near the end of the page, several headings can share one scroll position.
            selected = {index, y: scrollY};
        },
    };
})();
