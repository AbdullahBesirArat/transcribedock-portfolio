import { describe, expect, it } from "vitest";
import { randomUUID } from "node:crypto";
import { AiError, sourceSchema, type Source } from "./contracts.js";
import {
  chatOptionsSchema,
  deterministicChat,
  mergeChat,
  validateChat,
  type ChatOptions,
} from "./chat.js";

const segment = (index: number, over: Partial<Source[number]> = {}): Source[number] => ({
  id: randomUUID(),
  index,
  start_ms: index * 1000,
  end_ms: (index + 1) * 1000,
  speaker: null,
  text: `budget passage ${index}`,
  ...over,
});
const opts = (question: string): ChatOptions =>
  chatOptionsSchema.parse({
    question,
    language: "en",
    mode: "chat",
    context: "",
    conversation_id: randomUUID(),
  });

describe("source geometry", () => {
  it("accepts ordered adjacent segments up to the window cap", () => {
    expect(sourceSchema.safeParse([segment(0), segment(1), segment(2)]).success).toBe(true);
    expect(sourceSchema.safeParse(Array.from({ length: 100 }, (_, i) => segment(i))).success).toBe(
      true,
    );
    expect(sourceSchema.safeParse(Array.from({ length: 101 }, (_, i) => segment(i))).success).toBe(
      false,
    );
  });
  it.each([
    ["zero-length span", [segment(0, { start_ms: 1000, end_ms: 1000 })]],
    ["reversed span", [segment(0, { start_ms: 1000, end_ms: 400 })]],
  ] as const)("rejects a %s", (_name, value) => {
    const result = sourceSchema.safeParse(value);
    expect(result.success).toBe(false);
    if (!result.success) expect(result.error.issues[0]?.message).toBe("invalid_source_geometry");
  });
  it("rejects a duplicate segment id or a duplicate segment index", () => {
    const first = segment(0);
    const duplicateId = sourceSchema.safeParse([first, { ...segment(1), id: first.id }]);
    const duplicateIndex = sourceSchema.safeParse([first, segment(0)]);
    expect(duplicateId.success).toBe(false);
    expect(duplicateIndex.success).toBe(false);
    if (!duplicateId.success)
      expect(duplicateId.error.issues[0]?.message).toBe("invalid_source_geometry");
    if (!duplicateIndex.success)
      expect(duplicateIndex.error.issues[0]?.message).toBe("invalid_source_geometry");
  });
  // Pinned on purpose: the schema checks per-segment spans and identity only. It
  // is NOT a timeline-ordering check, and callers must not read it as one.
  // Tightening any of these is a deliberate contract change, not a silent fix.
  it.each([
    ["overlapping spans", [segment(0), segment(1, { start_ms: 500, end_ms: 1500 })]],
    ["descending index order", [segment(1), segment(0)]],
    ["non-contiguous indices", [segment(0), segment(5)]],
    ["a later index that starts earlier", [segment(0), segment(1, { start_ms: 0, end_ms: 100 })]],
  ] as const)("does not currently reject %s", (_name, value) => {
    expect(sourceSchema.safeParse(value).success).toBe(true);
  });
});

describe("deterministicChat input handling", () => {
  it.each([
    ["negative", [segment(0, { start_ms: -1 })]],
    ["NaN", [segment(0, { end_ms: NaN })]],
    ["fractional", [segment(0, { index: 0.5 })]],
    ["oversized", [segment(0, { text: "x".repeat(10001) })]],
    ["wrong type", "unexpected source"],
  ])("classifies %s sources without exposing their contents", (_name, value) => {
    let caught: unknown;
    try {
      deterministicChat(value as Source, opts("budget"));
    } catch (error) {
      caught = error;
    }
    expect(caught).toBeInstanceOf(AiError);
    expect((caught as AiError).code).toBe("ai_invalid_output");
    expect((caught as Error).message).toBe("ai_invalid_output");
  });
  it("rejects another transcript's citation even when text, index and time match", () => {
    // Source-set isolation only: the DB owns user/transcript identity and RLS.
    const authorized = [segment(0)];
    const foreign = [{ ...authorized[0]!, id: randomUUID() }];
    const options = opts("budget");
    const output = deterministicChat(foreign, options);
    expect(() => validateChat(output, authorized, options)).toThrow(AiError);
  });
  it("merges 120 segments through bounded windows deterministically and abstains", () => {
    const source = Array.from({ length: 120 }, (_, i) => segment(i));
    const options = opts("budget");
    const windows = [source.slice(0, 100), source.slice(100)];
    const partials = windows.map((window) => deterministicChat(window, options));
    const merged = mergeChat(partials.reverse(), source, options);
    expect(merged.items.map((item) => item.evidence[0]!.segment_index)).toEqual([
      0, 1, 2, 3, 4, 5, 6, 7,
    ]);
    expect(deterministicChat(source.slice(0, 100), opts("astronauts")).items).toEqual([]);
  });
  it("ranks tied scores by canonical segment index, independent of input order", () => {
    const a = segment(0, { text: "budget" });
    const b = segment(1, { text: "budget" });
    const o = opts("budget");
    const forward = deterministicChat([a, b], o);
    const reversed = deterministicChat([b, a], o);
    expect(forward).toEqual(reversed);
    expect(forward.items.map((i) => i.evidence[0]?.segment_index)).toEqual([0, 1]);
  });
  it("caps answers at the top-k ceiling", () => {
    const many = Array.from({ length: 30 }, (_, i) => segment(i, { text: `budget ${i}` }));
    expect(deterministicChat(many, opts("budget")).items).toHaveLength(8);
  });
  it("reports an invalid source or options as ai_invalid_output, not a raw ZodError", () => {
    const first = segment(0);
    expect(() =>
      deterministicChat([first, { ...segment(1), id: first.id }], opts("budget")),
    ).toThrow("ai_invalid_output");
    expect(() =>
      deterministicChat([segment(0)], { ...opts("budget"), question: "" } as ChatOptions),
    ).toThrow("ai_invalid_output");
  });
});
