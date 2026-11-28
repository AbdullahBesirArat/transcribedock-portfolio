import { describe, expect, it } from "vitest";
import {
  findInputSchema,
  replaceInputSchema,
  restoreInputSchema,
  replaceResultSchema,
  restoreResultSchema,
  revisionListSchema,
  revisionDetailSchema,
  findResultSchema,
  revisionSchema,
  MAX_FIND_QUERY,
  MAX_REPLACE_SEGMENTS,
} from "./contracts";

const uuid = "11111111-2222-4333-8444-555555555555";

describe("S06 revision token contract", () => {
  it("accepts a decimal string past Number.MAX_SAFE_INTEGER without converting it", () => {
    const big = "9007199254740993";
    expect(revisionSchema.parse(big)).toBe(big);
    // The point of the string contract: the numeric round-trip would lose it.
    expect(String(Number(big))).not.toBe(big);
    expect(revisionSchema.parse("9223372036854775807")).toBe("9223372036854775807");
  });

  it.each(["-1", "1.5", "1e3", "0x10", " 1", "1 ", "", "abc", "+1"])(
    "rejects %j as a revision",
    (value) => {
      expect(revisionSchema.safeParse(value).success).toBe(false);
    },
  );
});

describe("S06 find input", () => {
  it("accepts ordinary text and keeps pattern punctuation verbatim", () => {
    for (const query of ["hello", "100%", "a_b", "c\\d", ".*", "$5", "[a-z]"]) {
      const parsed = findInputSchema.parse({ query, matchCase: false });
      expect(parsed.query).toBe(query);
    }
  });

  it("rejects empty, oversized and control-character queries", () => {
    expect(findInputSchema.safeParse({ query: "", matchCase: false }).success).toBe(false);
    expect(
      findInputSchema.safeParse({ query: "x".repeat(MAX_FIND_QUERY), matchCase: false }).success,
    ).toBe(true);
    expect(
      findInputSchema.safeParse({ query: "x".repeat(MAX_FIND_QUERY + 1), matchCase: false })
        .success,
    ).toBe(false);
    expect(
      findInputSchema.safeParse({ query: `a${String.fromCharCode(7)}b`, matchCase: false }).success,
    ).toBe(false);
    expect(
      findInputSchema.safeParse({ query: `a${String.fromCharCode(127)}b`, matchCase: false })
        .success,
    ).toBe(false);
    // Tab and newline stay legal, matching the segment editor's own rule.
    expect(findInputSchema.safeParse({ query: "a\tb", matchCase: false }).success).toBe(true);
  });

  it("rejects unknown keys so a stray field cannot reach SQL", () => {
    expect(findInputSchema.safeParse({ query: "a", matchCase: false, userId: uuid }).success).toBe(
      false,
    );
  });

  it("counts by code point, so astral characters are not double-charged", () => {
    const emoji = "\u{1F600}".repeat(MAX_FIND_QUERY);
    expect(findInputSchema.safeParse({ query: emoji, matchCase: false }).success).toBe(true);
    expect(
      findInputSchema.safeParse({ query: emoji + "\u{1F600}", matchCase: false }).success,
    ).toBe(false);
  });

  it("rejects a lone surrogate", () => {
    expect(findInputSchema.safeParse({ query: "a\ud800b", matchCase: false }).success).toBe(false);
  });
});

describe("S06 replace input", () => {
  const base = { query: "a", matchCase: false, expectedRevision: "3", segmentIds: null };

  it("allows an empty replacement, which deletes the matched text", () => {
    expect(replaceInputSchema.parse({ ...base, replacement: "" }).replacement).toBe("");
  });

  it("bounds the replacement and the explicit segment list", () => {
    expect(replaceInputSchema.safeParse({ ...base, replacement: "x".repeat(10000) }).success).toBe(
      true,
    );
    expect(replaceInputSchema.safeParse({ ...base, replacement: "x".repeat(10001) }).success).toBe(
      false,
    );
    expect(
      replaceInputSchema.safeParse({
        ...base,
        replacement: "y",
        segmentIds: Array.from({ length: MAX_REPLACE_SEGMENTS }, () => uuid),
      }).success,
    ).toBe(true);
    expect(
      replaceInputSchema.safeParse({
        ...base,
        replacement: "y",
        segmentIds: Array.from({ length: MAX_REPLACE_SEGMENTS + 1 }, () => uuid),
      }).success,
    ).toBe(false);
  });

  it("requires a well-formed expected revision", () => {
    expect(
      replaceInputSchema.safeParse({ ...base, replacement: "y", expectedRevision: "-1" }).success,
    ).toBe(false);
    expect(
      replaceInputSchema.safeParse({ ...base, replacement: "y", expectedRevision: "0" }).success,
    ).toBe(true);
  });

  it("rejects a control character in the replacement", () => {
    expect(
      replaceInputSchema.safeParse({ ...base, replacement: `a${String.fromCharCode(0)}b` }).success,
    ).toBe(false);
  });

  it("rejects a non-uuid segment id", () => {
    expect(
      replaceInputSchema.safeParse({ ...base, replacement: "y", segmentIds: ["not-a-uuid"] })
        .success,
    ).toBe(false);
  });
});

describe("S06 restore input", () => {
  it("requires both revision tokens as decimal strings", () => {
    expect(restoreInputSchema.parse({ revision: "2", expectedRevision: "5" })).toEqual({
      revision: "2",
      expectedRevision: "5",
    });
    expect(restoreInputSchema.safeParse({ revision: 2, expectedRevision: "5" }).success).toBe(
      false,
    );
    expect(restoreInputSchema.safeParse({ revision: "2" }).success).toBe(false);
  });
});

describe("S06 result contracts", () => {
  it("discriminates a successful replace from a conflict", () => {
    const ok = replaceResultSchema.parse({
      ok: true,
      revision: "4",
      changed_segments: 2,
      replacements: 3,
    });
    expect(ok.ok).toBe(true);
    const conflict = replaceResultSchema.parse({ ok: false, code: "conflict", revision: "9" });
    expect(conflict).toEqual({ ok: false, code: "conflict", revision: "9" });
    // A conflict carries no segment payload, so nothing can be applied from it.
    expect("changed_segments" in conflict).toBe(false);
  });

  it("requires restored_from on a successful restore", () => {
    expect(
      restoreResultSchema.safeParse({ ok: true, revision: "4", changed_segments: 1 }).success,
    ).toBe(false);
    const restored = restoreResultSchema.parse({
      ok: true,
      revision: "4",
      changed_segments: 1,
      restored_from: "2",
    });
    // Narrowed through the discriminant, which is the point of the union.
    expect(restored.ok === true && restored.restored_from).toBe("2");
  });

  it("caps a history page and a find page at their server bounds", () => {
    const entry = {
      revision: "1",
      kind: "SEGMENT_EDIT" as const,
      segment_count: 1,
      restored_from: null,
      created_at: "2026-10-08T00:00:00Z",
      first_segment_index: 0,
      preview: "text",
    };
    const list = (n: number) => ({
      revision: "1",
      transcript_id: uuid,
      entries: Array.from({ length: n }, () => entry),
    });
    expect(revisionListSchema.safeParse(list(50)).success).toBe(true);
    expect(revisionListSchema.safeParse(list(51)).success).toBe(false);

    const match = {
      segment_id: uuid,
      segment_index: 0,
      start_ms: 0,
      end_ms: 1,
      version: 0,
      match_count: 1,
      text: "t",
    };
    const found = (n: number) => ({
      revision: "1",
      transcript_id: uuid,
      query: "t",
      match_case: false,
      matches: Array.from({ length: n }, () => match),
    });
    expect(findResultSchema.safeParse(found(MAX_REPLACE_SEGMENTS)).success).toBe(true);
    expect(findResultSchema.safeParse(found(MAX_REPLACE_SEGMENTS + 1)).success).toBe(false);
  });

  it("rejects a match with a zero count, which would be a server bug", () => {
    expect(
      findResultSchema.safeParse({
        revision: "1",
        transcript_id: uuid,
        query: "t",
        match_case: false,
        matches: [
          {
            segment_id: uuid,
            segment_index: 0,
            start_ms: 0,
            end_ms: 1,
            version: 0,
            match_count: 0,
            text: "t",
          },
        ],
      }).success,
    ).toBe(false);
  });

  it("requires a RESTORE detail to name the revision it came from", () => {
    const detail = revisionDetailSchema.parse({
      revision: "3",
      entry_revision: "3",
      kind: "RESTORE",
      created_at: "2026-10-08T00:00:00Z",
      restored_from: "1",
      segments: [
        {
          segment_id: uuid,
          segment_index: 0,
          previous_text: "after",
          new_text: "before",
          segment_version: 2,
        },
      ],
    });
    expect(detail.restored_from).toBe("1");
    expect(revisionDetailSchema.safeParse({ ...detail, kind: "NOPE" }).success).toBe(false);
  });
});
