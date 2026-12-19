import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const script = readFileSync(new URL("../../Userscripts/Bilibili Recommendation Command Click.user.js", import.meta.url), "utf8");
const location = new URL("https://www.bilibili.com/video/example-video/");

// Model only the element and click properties the script reads. Native tab
// creation and the behavior of a trusted mouse click require Safari acceptance.
class Element {
    constructor(localName, parentElement, classes = []) {
        this.localName = localName;
        this.parentElement = parentElement;
        this.classList = { contains: name => classes.includes(name) };
    }

    closest(selector) {
        const matches = part => {
            if (part.startsWith(".")) return this.classList.contains(part.slice(1));
            if (part === "a[href]") return this.localName === "a" && this.href !== undefined;
            if (part === "[role=button]") return this.role === "button";
            return this.localName === part;
        };
        return selector.split(", ").some(matches) ? this : this.parentElement?.closest(selector);
    }

    get origin() { return new URL(this.href, location).origin; }
    get pathname() { return new URL(this.href, location).pathname; }
}

function install(page = new URL(location)) {
    let handler;
    const document = { addEventListener(type, listener, options) {
        assert.equal(handler, undefined);
        assert.equal(type, "click");
        assert.equal(options.capture, true);
        assert.equal(options.passive, true);
        handler = listener;
    } };
    runInNewContext(script, { document, location: page, Element });
    assert.ok(handler);
    return (target, overrides = {}) => {
        let stopped = false;
        handler({ target, metaKey: true, button: 0, detail: 1, ...overrides,
            stopPropagation() { stopped = true; },
            preventDefault() { assert.fail("Cancelling the default action breaks Safari's native tab opening"); }
        });
        return stopped;
    };
}

function recommendation(section = "rec-list", cardClass = "video-page-card-small") {
    const card = new Element("div", new Element("div", null, [section]), [cardClass]);
    const anchor = (parent, classes) => Object.assign(new Element("a", parent, classes), {
        href: "/video/second-example/"
    });
    const coverLink = anchor(new Element("div", card, ["framepreview-box"]), ["video-awesome-img"]);
    const titleLink = anchor(new Element("div", card, ["info"]));
    return { cover: new Element("img", coverLink), title: new Element("p", titleLink), titleLink, card };
}

test("only the modified click is intercepted, including after recommendation cards are replaced", () => {
    const click = install();
    for (const section of ["next-play", "rec-list"]) {
        const { cover, title } = recommendation(section);
        assert.equal(click(cover), true);
        assert.equal(click(title, { metaKey: false }), false);
        assert.equal(click(title), true);
        for (const other of [{ shiftKey: true }, { ctrlKey: true }, { altKey: true }, { button: 1 },
            { button: 2 }, { detail: 0 }, { defaultPrevented: true }]) {
            assert.equal(click(title, other), false);
        }
    }
});

test("other links, controls, surfaces and SPA routes keep their handlers", () => {
    const page = new URL(location);
    const click = install(page);
    const { cover, titleLink, card } = recommendation();
    const nestedControl = new Element("span", cover.parentElement);
    nestedControl.role = "button";
    const uploaderLink = Object.assign(new Element("a", new Element("div", card, ["upname"])), {
        href: "https://space.bilibili.com/123/"
    });
    for (const other of [nestedControl, uploaderLink, new Element("button", card), card,
        recommendation("unrelated-list").cover, recommendation("rec-list", "other-card").title]) {
        assert.equal(click(other), false);
    }
    titleLink.href = "/bangumi/";
    assert.equal(click(titleLink), false);
    titleLink.href = "https://example.com/video/second-example/";
    assert.equal(click(titleLink), false);
    page.pathname = "/";
    assert.equal(click(cover), false);
});
