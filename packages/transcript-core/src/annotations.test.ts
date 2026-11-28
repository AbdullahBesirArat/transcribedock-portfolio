import { describe, expect, it } from "vitest";
import {
  annotationDeleteInputSchema,
  annotationKindSchema,
  annotationListSchema,
  annotationNoteSchema,
  annotationSchema,
  annotationSetInputSchema,
  annotationWriteResultSchema,
  annotationDeleteResultSchema,
  MAX_ANNOTATION_NOTE,
  MAX_TRANSCRIPT_ANNOTATIONS,
  type Annotation,
  type AnnotationKind,
} from "./contracts";
import {
  ANNOTATION_FILTER_LABEL,
  ANNOTATION_KINDS,
  ANNOTATION_KIND_LABEL,
  annotationErrorMessage,
  countByKind,
  filterAnnotations,
  findAnnotation,
  indexAnnotationsBySegment,
  sortAnnotations,
  wasEdited,
} from "./annotations";

const segment = (n: number) => `0000000${n}-2222-4333-8444-555555555555`;
const annotationId = (n: number) => `1111111${n}-2222-4333-8444-555555555555`;

function make(
  n: number,
  kind: AnnotationKind,
  segmentIndex: number,
  overrides: Partial<Annotation> = {},
): Annotation {
  return {
    id: annotationId(n),
    segment_id: segment(segmentIndex),
    segment_index: segmentIndex,
    kind,
    note: kind === "NOTE" ? "a note" : null,
    snippet: `Segment ${segmentIndex}`,
    start_ms: segmentIndex * 100,
    end_ms: segmentIndex * 100 + 80,
    created_at: "2026-10-09T00:00:00.000Z",
    updated_at: "2026-10-09T00:00:00.000Z",
    ...overrides,
  };
}

describe("S07 annotation limits", () => {
  it("pins the two product bounds the SQL also enforces", () => {
    expect(MAX_TRANSCRIPT_ANNOTATIONS).toBe(200);
    expect(MAX_ANNOTATION_NOTE).toBe(1000);
  });
});

describe("S07 annotation kind", () => {
  it("accepts exactly the three kinds", () => {
    for (const kind of ["HIGHLIGHT", "BOOKMARK", "NOTE"])
      expect(annotationKindSchema.parse(kind)).toBe(kind);
    expect(ANNOTATION_KINDS).toEqual(["HIGHLIGHT", "BOOKMARK", "NOTE"]);
  });

  it.each(["highlight", "Highlight", "COMMENT", "MENTION", "REACTION", "", "NOTES"])(
    "rejects %j as a kind",
    (value) => {
      expect(annotationKindSchema.safeParse(value).success).toBe(false);
    },
  );

  it("gives every kind a word, so colour is never the only cue", () => {
    for (const kind of ANNOTATION_KINDS) expect(ANNOTATION_KIND_LABEL[kind]).toMatch(/^[A-Z]/);
    expect(Object.keys(ANNOTATION_FILTER_LABEL)).toEqual(["ALL", "HIGHLIGHT", "BOOKMARK", "NOTE"]);
  });
});

describe("S07 note validation", () => {
  it("accepts ordinary prose and keeps punctuation verbatim", () => {
    for (const note of ["Check this", "100% sure", "a_b", "c\\d", ".*", "$5", "[a-z]", "ünïcode"])
      expect(annotationNoteSchema.parse(note)).toBe(note);
  });

  it("allows tabs and newlines, matching the editor's own rule", () => {
    expect(annotationNoteSchema.parse("a\tb")).toBe("a\tb");
    expect(annotationNoteSchema.parse("a\nb")).toBe("a\nb");
  });

  it("normalizes CRLF and trims the outside", () => {
    expect(annotationNoteSchema.parse("a\r\nb")).toBe("a\nb");
    expect(annotationNoteSchema.parse("  padded  ")).toBe("padded");
    expect(annotationNoteSchema.parse("\n\tkept inside\t\n")).toBe("kept inside");
  });

  it("rejects an empty or whitespace-only note", () => {
    for (const note of ["", " ", "\t", "\n", "  \t\n  "])
      expect(annotationNoteSchema.safeParse(note).success).toBe(false);
  });

  it("enforces the 1,000 code-point bound at the boundary", () => {
    expect(annotationNoteSchema.safeParse("x".repeat(MAX_ANNOTATION_NOTE)).success).toBe(true);
    expect(annotationNoteSchema.safeParse("x".repeat(MAX_ANNOTATION_NOTE + 1)).success).toBe(false);
  });

  it("counts code points, not UTF-16 units, so astral characters are not halved", () => {
    // Each rocket is one code point but two UTF-16 units.
    expect(annotationNoteSchema.safeParse("🚀".repeat(MAX_ANNOTATION_NOTE)).success).toBe(true);
    expect(annotationNoteSchema.safeParse("🚀".repeat(MAX_ANNOTATION_NOTE + 1)).success).toBe(
      false,
    );
  });

  it("rejects control characters and lone surrogates", () => {
    expect(annotationNoteSchema.safeParse(`a${String.fromCharCode(7)}b`).success).toBe(false);
    expect(annotationNoteSchema.safeParse(`a${String.fromCharCode(127)}b`).success).toBe(false);
    expect(annotationNoteSchema.safeParse(`a${String.fromCharCode(0x0b)}b`).success).toBe(false);
    expect(annotationNoteSchema.safeParse(`a${String.fromCharCode(0xd800)}b`).success).toBe(false);
  });
});

describe("S07 set input shape", () => {
  it("requires note text for NOTE", () => {
    expect(
      annotationSetInputSchema.safeParse({ segmentId: segment(1), kind: "NOTE", note: "hello" })
        .success,
    ).toBe(true);
    expect(
      annotationSetInputSchema.safeParse({ segmentId: segment(1), kind: "NOTE", note: null })
        .success,
    ).toBe(false);
    expect(
      annotationSetInputSchema.safeParse({ segmentId: segment(1), kind: "NOTE", note: "   " })
        .success,
    ).toBe(false);
  });

  it("refuses a note payload on HIGHLIGHT and BOOKMARK", () => {
    for (const kind of ["HIGHLIGHT", "BOOKMARK"] as const) {
      expect(
        annotationSetInputSchema.safeParse({ segmentId: segment(1), kind, note: null }).success,
      ).toBe(true);
      expect(
        annotationSetInputSchema.safeParse({ segmentId: segment(1), kind, note: "sneaky" }).success,
      ).toBe(false);
    }
  });

  it("is strict about unknown keys and requires a uuid segment", () => {
    expect(
      annotationSetInputSchema.safeParse({
        segmentId: segment(1),
        kind: "HIGHLIGHT",
        note: null,
        userId: "someone-else",
      }).success,
    ).toBe(false);
    expect(
      annotationSetInputSchema.safeParse({ segmentId: "not-a-uuid", kind: "HIGHLIGHT", note: null })
        .success,
    ).toBe(false);
  });

  it("accepts only a uuid for delete and rejects extra keys", () => {
    expect(annotationDeleteInputSchema.safeParse({ annotationId: annotationId(1) }).success).toBe(
      true,
    );
    expect(annotationDeleteInputSchema.safeParse({ annotationId: "nope" }).success).toBe(false);
    expect(
      annotationDeleteInputSchema.safeParse({ annotationId: annotationId(1), jobId: segment(1) })
        .success,
    ).toBe(false);
  });
});

describe("S07 payload contracts", () => {
  it("parses a well-formed annotation and list", () => {
    const list = {
      revision: "7",
      transcript_id: segment(9),
      annotations: [make(1, "HIGHLIGHT", 0), make(2, "NOTE", 1)],
    };
    expect(annotationListSchema.parse(list).annotations).toHaveLength(2);
    expect(annotationSchema.parse(make(1, "BOOKMARK", 2)).kind).toBe("BOOKMARK");
  });

  it("refuses a list longer than the per-transcript cap", () => {
    const annotations = Array.from({ length: MAX_TRANSCRIPT_ANNOTATIONS + 1 }, (_, i) =>
      make(1, "HIGHLIGHT", i),
    );
    expect(
      annotationListSchema.safeParse({ revision: "1", transcript_id: segment(9), annotations })
        .success,
    ).toBe(false);
  });

  it("keeps the revision a decimal string on write and delete results", () => {
    const big = "9007199254740993";
    expect(
      annotationWriteResultSchema.parse({
        ok: true,
        revision: big,
        annotation: make(1, "NOTE", 0),
      }).revision,
    ).toBe(big);
    expect(
      annotationDeleteResultSchema.parse({ ok: true, revision: big, deleted: annotationId(1) })
        .deleted,
    ).toBe(annotationId(1));
  });
});

describe("S07 ordering and grouping", () => {
  // Kind is compared as text, which is exactly what the SQL `order by a.kind`
  // does, so a reload cannot reorder what the panel already shows.
  it("orders by segment index, then kind as text, then id", () => {
    const shuffled = [
      make(3, "NOTE", 2),
      make(1, "BOOKMARK", 0),
      make(2, "HIGHLIGHT", 0),
      make(4, "HIGHLIGHT", 1),
    ];
    expect(sortAnnotations(shuffled).map((a) => [a.segment_index, a.kind])).toEqual([
      [0, "BOOKMARK"],
      [0, "HIGHLIGHT"],
      [1, "HIGHLIGHT"],
      [2, "NOTE"],
    ]);
  });

  it("is total, so two annotations on one segment never swap between reads", () => {
    const a = make(1, "NOTE", 0);
    const b = make(2, "NOTE", 0);
    expect(sortAnnotations([a, b]).map((x) => x.id)).toEqual(
      sortAnnotations([b, a]).map((x) => x.id),
    );
  });

  it("does not mutate its input", () => {
    const input = [make(2, "NOTE", 5), make(1, "HIGHLIGHT", 0)];
    const copy = [...input];
    sortAnnotations(input);
    expect(input).toEqual(copy);
  });

  it("groups by segment id in sorted order", () => {
    const grouped = indexAnnotationsBySegment([
      make(2, "NOTE", 0),
      make(1, "HIGHLIGHT", 0),
      make(3, "BOOKMARK", 4),
    ]);
    expect(grouped.get(segment(0))?.map((a) => a.kind)).toEqual(["HIGHLIGHT", "NOTE"]);
    expect(grouped.get(segment(4))?.map((a) => a.kind)).toEqual(["BOOKMARK"]);
    expect(grouped.get(segment(9))).toBeUndefined();
    expect(grouped.size).toBe(2);
  });
});

describe("S07 filters and counts", () => {
  const all = [
    make(1, "HIGHLIGHT", 0),
    make(2, "BOOKMARK", 1),
    make(3, "NOTE", 2),
    make(4, "HIGHLIGHT", 3),
  ];

  it("returns everything for ALL and only the kind otherwise", () => {
    expect(filterAnnotations(all, "ALL")).toHaveLength(4);
    expect(filterAnnotations(all, "HIGHLIGHT").map((a) => a.kind)).toEqual([
      "HIGHLIGHT",
      "HIGHLIGHT",
    ]);
    expect(filterAnnotations(all, "NOTE")).toHaveLength(1);
    expect(filterAnnotations([], "BOOKMARK")).toEqual([]);
  });

  it("counts every kind, including zeroes", () => {
    expect(countByKind(all)).toEqual({ HIGHLIGHT: 2, BOOKMARK: 1, NOTE: 1 });
    expect(countByKind([])).toEqual({ HIGHLIGHT: 0, BOOKMARK: 0, NOTE: 0 });
  });

  it("finds one annotation by segment and kind", () => {
    expect(findAnnotation(all, segment(0), "HIGHLIGHT")?.id).toBe(annotationId(1));
    expect(findAnnotation(all, segment(0), "NOTE")).toBeUndefined();
    expect(findAnnotation(all, segment(99), "HIGHLIGHT")).toBeUndefined();
  });
});

describe("S07 edited-note helper", () => {
  it("reports an edited note only when the timestamps differ", () => {
    expect(wasEdited(make(1, "NOTE", 0))).toBe(false);
    expect(wasEdited(make(1, "NOTE", 0, { updated_at: "2026-10-09T01:00:00.000Z" }))).toBe(true);
  });

  it("never reports a highlight or bookmark as edited", () => {
    for (const kind of ["HIGHLIGHT", "BOOKMARK"] as const)
      expect(wasEdited(make(1, kind, 0, { updated_at: "2026-10-09T01:00:00.000Z" }))).toBe(false);
  });
});

describe("S07 error mapping", () => {
  it("names the limit and the note bound so the user knows which rule was hit", () => {
    expect(annotationErrorMessage("annotation_limit")).toContain(
      String(MAX_TRANSCRIPT_ANNOTATIONS),
    );
    expect(annotationErrorMessage("note_invalid")).toContain("1,000");
    expect(annotationErrorMessage("invalid_request")).toContain("1,000");
  });

  it("tells the user to sign in again only for an expired session", () => {
    expect(annotationErrorMessage("not_authenticated")).toMatch(/sign in/i);
    expect(annotationErrorMessage("request_failed")).not.toMatch(/sign in/i);
  });

  it("never leaks a database or provider detail", () => {
    for (const code of [
      "annotation_limit",
      "note_invalid",
      "invalid_request",
      "not_authenticated",
      "request_failed",
    ] as const)
      expect(annotationErrorMessage(code)).not.toMatch(
        /sql|postgres|relation|constraint|P0001|pgrst/i,
      );
  });
});
