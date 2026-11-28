import { describe, expect, it } from "vitest";

import { shortcutFor } from "./shortcuts";

const none = { meta: false, ctrl: false, alt: false };

describe("workspace shortcuts", () => {
  it("maps the documented keys on the page", () => {
    expect(shortcutFor(" ", none, "other")).toBe("toggle");
    expect(shortcutFor("k", none, "other")).toBe("toggle");
    expect(shortcutFor("K", none, "other")).toBe("toggle");
    expect(shortcutFor("j", none, "other")).toBe("back");
    expect(shortcutFor("l", none, "other")).toBe("forward");
    expect(shortcutFor(",", none, "other")).toBe("previous");
    expect(shortcutFor(".", none, "other")).toBe("next");
  });

  it("never fires while typing, so editor text is never swallowed", () => {
    for (const key of [" ", "k", "j", "l", ",", ".", "J", "L"]) {
      expect(shortcutFor(key, none, "text"), key).toBeNull();
    }
  });

  it("leaves Space to buttons, links and sliders but keeps letter shortcuts", () => {
    expect(shortcutFor(" ", none, "control")).toBeNull();
    expect(shortcutFor("k", none, "control")).toBe("toggle");
    expect(shortcutFor(".", none, "control")).toBe("next");
  });

  it("ignores any modified key, so browser and OS shortcuts keep working", () => {
    for (const modifiers of [
      { meta: true, ctrl: false, alt: false },
      { meta: false, ctrl: true, alt: false },
      { meta: false, ctrl: false, alt: true },
    ]) {
      expect(shortcutFor("l", modifiers, "other")).toBeNull();
      expect(shortcutFor(" ", modifiers, "other")).toBeNull();
    }
  });

  it("ignores unrelated keys", () => {
    for (const key of ["a", "Enter", "Escape", "ArrowLeft", ">", "<"]) {
      expect(shortcutFor(key, none, "other"), key).toBeNull();
    }
  });
});
