// Progress runs to the end of the article rather than the page, so what's added after it once it's open,
// such as the cards that follow it, doesn't move a position already saved.
window.reedProgress = {
    // Looking up a passage shouldn't count as reading through it, even at the end of the page.
    jump(top) {
        this.cancelRestore?.();
        clearTimeout(trailing);
        window.scrollTo(0, top);
        this.jumpPosition = window.scrollY;
    },
    distance() {
        const main = document.querySelector('main');
        const end = main ? main.getBoundingClientRect().bottom + window.scrollY : document.documentElement.scrollHeight;
        return end - window.innerHeight;
    },
    // Images change the page's height as they load, so it's restored again once they have, unless you've started
    // scrolling; a slow image only keeps the page hidden briefly.
    restore(progress) {
        const restore = () => window.scrollTo(0, progress * Math.max(0, reedProgress.distance()));
        let moved = false;
        this.cancelRestore = () => { moved = true; };
        for (const type of ['touchstart', 'wheel', 'keydown']) window.addEventListener(type, () => { moved = true; }, {passive: true, once: true});
        const images = Promise.all(Array.from(document.images, img => img.complete ? null
            : new Promise(resolve => { img.addEventListener('load', resolve); img.addEventListener('error', resolve); })));
        const body = document.body;
        body.style.opacity = '0';
        restore();
        Promise.race([images, new Promise(resolve => setTimeout(resolve, 400))]).then(() => {
            if (!moved) restore();
            body.style.transition = 'opacity .25s ease-out';
            body.style.opacity = '';
            body.addEventListener('transitionend', () => { body.style.transition = ''; }, {once: true});
        });
        images.then(() => { if (!moved) restore(); });
    },
};
// Throttled rather than debounced, so progress keeps updating during one long scroll.
let lastReport = 0, trailing;
const report = () => {
    lastReport = Date.now();
    const distance = reedProgress.distance();
    if (distance > 0) window.webkit.messageHandlers.readingProgress.postMessage(Math.min(window.scrollY / distance, 1));
};
window.addEventListener('scroll', () => {
    if (reedProgress.jumpPosition !== undefined) {
        // Closing Find or its keyboard can clamp the scroll position to the new bottom.
        const bottom = Math.max(0, document.documentElement.scrollHeight - innerHeight);
        if (Math.abs(window.scrollY - Math.min(reedProgress.jumpPosition, bottom)) < 1) return;
        reedProgress.jumpPosition = undefined;
    }
    clearTimeout(trailing);
    if (Date.now() - lastReport >= 150) report();
    else trailing = setTimeout(report, 150);
}, {passive:true});
