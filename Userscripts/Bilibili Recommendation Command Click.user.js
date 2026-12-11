// ==UserScript==
// @name        Bilibili Recommendation Command Click
// @namespace   BetterGestures
// @version     1.0.0
// @description Let Safari open a Command-clicked video recommendation in a tab.
// @match       https://www.bilibili.com/video/*
// @run-at      document-start
// @inject-into content
// @noframes
// @grant       none
// ==/UserScript==

(() => {
    "use strict";

    document.addEventListener("click", event => {
        if (!event.metaKey || event.button !== 0 || event.detail === 0 || event.shiftKey ||
            event.ctrlKey || event.altKey || event.defaultPrevented || !location.pathname.startsWith("/video/")) return;

        const target = event.target;
        const element = target instanceof Element ? target : target?.parentElement;
        const link = element?.closest("a[href], button, input, [role=button]");
        if (link?.localName !== "a" || link.origin !== location.origin || !link.pathname.startsWith("/video/")) return;

        const cover = link.classList.contains("video-awesome-img");
        const title = link.parentElement?.classList.contains("info");
        if (!(cover || title) || !link.closest(".video-page-card-small")?.closest(".next-play, .rec-list")) return;

        // The image and title have their own click handlers that switch the original player.
        // Let Safari perform the anchor's default Command-click with the user's tab preferences.
        event.stopPropagation();
    }, { capture: true, passive: true });
})();
