import { describe, expect, it } from "vitest";
import { snapQuote } from "./quote-snap.js";

describe("snapQuote", () => {
  it("restores dropped typographic quotes inside the span", () => {
    const text = "İpek, “İSTANBUL-03” etiketini gördü.";
    expect(snapQuote(text, "İSTANBUL-03 etiketini gördü")).toBe("İSTANBUL-03” etiketini gördü");
  });

  it("accepts a swapped dash and collapsed whitespace, returning a verbatim substring", () => {
    const text = "Seri no: A/B–12.";
    const snapped = snapQuote(text, "Seri no: A/B-12")!;
    expect(text.includes(snapped)).toBe(true);
    expect(snapped).toBe("Seri no: A/B–12");
    expect(snapQuote("Two   events\nwere missing.", "Two events were missing")).toBe(
      "Two   events\nwere missing",
    );
  });

  it("ignores sentence punctuation only at the ends of the quote", () => {
    expect(snapQuote("The budget is 400 credits", "The budget is 400 credits.")).toBe(
      "The budget is 400 credits",
    );
    expect(snapQuote("Seri no: A/B–12.", "Seri no A/B-12")).toBeUndefined();
  });

  it("keeps inner punctuation significant", () => {
    expect(snapQuote("No, access is allowed", "No access is allowed")).toBeUndefined();
    expect(snapQuote("Dose 1, 000 mg", "Dose 1000 mg")).toBeUndefined();
  });

  it("keeps separators between digits", () => {
    const text = "Ölçüm 1.234,5 ms; hedef 900 ms.";
    expect(snapQuote(text, "Ölçüm 1.234,5 ms")).toBe("Ölçüm 1.234,5 ms");
    expect(snapQuote(text, "Ölçüm 12345 ms")).toBeUndefined();
    expect(snapQuote("Range 1-2 units", "Range 12 units")).toBeUndefined();
  });

  it("still rejects a changed word, case, order or an empty quote", () => {
    const text = "The desktop release is Monday.";
    expect(snapQuote(text, "The mobile release is Monday")).toBeUndefined();
    expect(snapQuote(text, "the desktop release")).toBeUndefined();
    expect(snapQuote(text, "Monday is the desktop release")).toBeUndefined();
    expect(snapQuote(text, "...")).toBeUndefined();
  });

  it("keeps the sign of a number, combining marks and invisible characters significant", () => {
    expect(snapQuote("Balance -5", "Balance 5")).toBeUndefined();
    expect(snapQuote("Balance -5", "Balance -5")).toBe("Balance -5");
    expect(snapQuote("Café noir", "Cafe noir")).toBeUndefined();
    expect(snapQuote("Café noir", "Café noir")).toBe("Café noir");
    expect(snapQuote("Read A​B now", "Read AB now")).toBeUndefined();
    expect(snapQuote("Read ‮AB‬ now", "Read AB now")).toBeUndefined();
  });

  it("returns exact offsets around astral characters", () => {
    const text = "Rocket \u{1F680} launch, “go” now.";
    const snapped = snapQuote(text, "launch, go now")!;
    expect(text.includes(snapped)).toBe(true);
    expect(snapped).toBe("launch, “go” now");
  });

  it("matches in linear time on repeated prefixes", () => {
    const n = 20000;
    const started = performance.now();
    expect(snapQuote("a".repeat(2 * n), `${"a".repeat(n)}b`)).toBeUndefined();
    expect(performance.now() - started).toBeLessThan(500);
  });

  it("does not match across a skipped word", () => {
    expect(snapQuote("Log the mismatch for tomorrow.", "Log mismatch")).toBeUndefined();
  });

  it.each([
    ["We can't ship", "We cant ship"],
    ["Enable re-sign", "Enable resign"],
    ["Value A“B", "Value AB"],
    ["Balance −5", "Balance -5"],
    ["Read .5 volts", "Read 5 volts"],
    ["Balance .5", "5."],
    ["Balance 5.2", "Balance 5."],
    ["Balance 50", "Balance 5."],
    ["Balance 5%", "Balance 5."],
    ["Balance (5)", "5."],
    ["Read A\uFEFFB now", "Read A B now"],
    ["Caf\u00e9 noir", "Cafe\u0301 noir"],
  ])("rejects a meaning-changing repair of %s", (text, quote) => {
    expect(snapQuote(text, quote)).toBeUndefined();
  });
});
