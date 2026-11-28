import { z } from "zod";

export const revisionSchema = z.string().regex(/^[0-9]+$/);
export const timingSchema = z.object({
  segment_index: z.number().int().nonnegative(),
  start_ms: z.number().int().nonnegative(),
  end_ms: z.number().int().nonnegative(),
});
export const segmentSchema = timingSchema.extend({
  id: z.uuid(),
  text: z.string(),
  speaker: z.string().nullable(),
  version: z.number().int().nonnegative(),
  is_edited: z.boolean(),
  created_at: z.string(),
  updated_at: z.string(),
});
export type Segment = z.infer<typeof segmentSchema>;
const metadata = z.object({
  revision: revisionSchema,
  transcript_id: z.uuid(),
  job_id: z.uuid(),
  segment_count: z.number().int().min(0).max(100000),
  language: z.string().nullable(),
  created_at: z.string(),
  duration_ms: z.number().int().positive(),
  has_video: z.boolean(),
});
export const pageSchema = metadata.extend({ segments: z.array(segmentSchema).max(100) });
export const timingPageSchema = metadata.extend({ segments: z.array(timingSchema).max(1000) });
export type TranscriptPage = z.infer<typeof pageSchema>;
// The export page alone carries canonical word timings. `words` stays
// `unknown` here and is parsed by cues.ts, so one module owns the word contract
// and a malformed array degrades to the legacy cue instead of rejecting the
// whole page. The editor reads pageSchema, which has no words at all.
export const exportSegmentSchema = segmentSchema.extend({ words: z.unknown().nullish() });
export const exportPageSchema = metadata.extend({
  segments: z.array(exportSegmentSchema).max(100),
});
export type ExportSegment = z.infer<typeof exportSegmentSchema>;
export type TranscriptExportPage = z.infer<typeof exportPageSchema>;
export const editResultSchema = z.discriminatedUnion("ok", [
  z.object({ ok: z.literal(true), revision: revisionSchema, segment: segmentSchema }),
  z.object({
    ok: z.literal(false),
    code: z.literal("conflict"),
    revision: revisionSchema,
    segment: segmentSchema,
  }),
]);
export type EditResult = z.infer<typeof editResultSchema>;
export function normalizeText(text: string): string {
  return text.replace(/\r\n?/g, "\n").replace(/^[ \t\n]+|[ \t\n]+$/g, "");
}
export const editInputSchema = z
  .object({
    segmentId: z.uuid(),
    version: z.number().int().min(0).max(2147483647),
    text: z
      .string()
      .max(20000)
      .transform(normalizeText)
      .refine((t) => {
        const length = Array.from(t).length;
        return (
          length >= 1 &&
          length <= 10000 &&
          !Array.from(t).some((c) => {
            const code = c.codePointAt(0)!;
            return (
              (code < 32 && code !== 9 && code !== 10) ||
              code === 127 ||
              (code >= 0xd800 && code <= 0xdfff)
            );
          })
        );
      }, "Text must contain 1–10,000 characters without control characters."),
  })
  .strict();

// S06. Revisions stay decimal strings on every boundary, including values above
// Number.MAX_SAFE_INTEGER, so nothing here converts one to a number.
export const MAX_FIND_QUERY = 200;
export const MAX_REPLACE_SEGMENTS = 200;

export const revisionKindSchema = z.enum(["SEGMENT_EDIT", "REPLACE", "RESTORE"]);
export type RevisionKind = z.infer<typeof revisionKindSchema>;

export const revisionEntrySchema = z.object({
  revision: revisionSchema,
  kind: revisionKindSchema,
  segment_count: z.number().int().min(1).max(MAX_REPLACE_SEGMENTS),
  restored_from: revisionSchema.nullable(),
  created_at: z.string(),
  first_segment_index: z.number().int().nonnegative().nullable(),
  preview: z.string().nullable(),
});
export type RevisionEntry = z.infer<typeof revisionEntrySchema>;

export const revisionListSchema = z.object({
  revision: revisionSchema,
  transcript_id: z.uuid(),
  entries: z.array(revisionEntrySchema).max(50),
});
export type RevisionList = z.infer<typeof revisionListSchema>;

export const revisionDetailSchema = z.object({
  revision: revisionSchema,
  entry_revision: revisionSchema,
  kind: revisionKindSchema,
  created_at: z.string(),
  restored_from: revisionSchema.nullable(),
  segments: z
    .array(
      z.object({
        segment_id: z.uuid(),
        segment_index: z.number().int().nonnegative(),
        previous_text: z.string(),
        new_text: z.string(),
        segment_version: z.number().int().nonnegative(),
      }),
    )
    .max(MAX_REPLACE_SEGMENTS),
});
export type RevisionDetail = z.infer<typeof revisionDetailSchema>;

export const findMatchSchema = timingSchema.extend({
  segment_id: z.uuid(),
  version: z.number().int().nonnegative(),
  match_count: z.number().int().positive(),
  text: z.string(),
});
export type FindMatch = z.infer<typeof findMatchSchema>;

export const findResultSchema = z.object({
  revision: revisionSchema,
  transcript_id: z.uuid(),
  query: z.string(),
  match_case: z.boolean(),
  matches: z.array(findMatchSchema).max(MAX_REPLACE_SEGMENTS),
});
export type FindResult = z.infer<typeof findResultSchema>;

const writeOk = {
  ok: z.literal(true),
  revision: revisionSchema,
  changed_segments: z.number().int().min(0).max(MAX_REPLACE_SEGMENTS),
};
const writeConflict = z.object({
  ok: z.literal(false),
  code: z.literal("conflict"),
  revision: revisionSchema,
});

export const replaceResultSchema = z.discriminatedUnion("ok", [
  z.object({ ...writeOk, replacements: z.number().int().min(0) }),
  writeConflict,
]);
export type ReplaceResult = z.infer<typeof replaceResultSchema>;

export const restoreResultSchema = z.discriminatedUnion("ok", [
  z.object({ ...writeOk, restored_from: revisionSchema }),
  writeConflict,
]);
export type RestoreResult = z.infer<typeof restoreResultSchema>;

// The find query is literal everywhere, so the only constraints are length and
// the same control-character rule the editor already enforces.
const safeLiteral = (max: number) =>
  z
    .string()
    .max(max * 2)
    .refine((t) => {
      const chars = Array.from(t);
      return (
        chars.length <= max &&
        !chars.some((c) => {
          const code = c.codePointAt(0)!;
          return (
            (code < 32 && code !== 9 && code !== 10) ||
            code === 127 ||
            (code >= 0xd800 && code <= 0xdfff)
          );
        })
      );
    }, "Must not contain control characters.");

export const findInputSchema = z
  .object({
    query: safeLiteral(MAX_FIND_QUERY).refine(
      (t) => Array.from(t).length >= 1,
      "Enter text to find.",
    ),
    matchCase: z.boolean(),
  })
  .strict();
export type FindInput = z.infer<typeof findInputSchema>;

export const replaceInputSchema = findInputSchema
  .extend({
    // An empty replacement deletes the matched text, which is legitimate.
    replacement: safeLiteral(10000),
    expectedRevision: revisionSchema,
    segmentIds: z.array(z.uuid()).max(MAX_REPLACE_SEGMENTS).nullable(),
  })
  .strict();
export type ReplaceInput = z.infer<typeof replaceInputSchema>;

export const restoreInputSchema = z
  .object({ revision: revisionSchema, expectedRevision: revisionSchema })
  .strict();
export type RestoreInput = z.infer<typeof restoreInputSchema>;

// S07. Annotations are anchored to segment identity, never to a text offset, so
// nothing here carries a character range. `revision` rides along on every
// payload for display only: annotating deliberately does not change it.
export const MAX_ANNOTATION_NOTE = 1000;
export const MAX_TRANSCRIPT_ANNOTATIONS = 200;
// Written out rather than formatted at runtime: `toLocaleString()` renders
// "1.000" under a European system locale, so the same copy would differ between
// a server action and a browser. The editor's own copy is hard-coded too.
export const MAX_ANNOTATION_NOTE_TEXT = "1,000";

export const annotationKindSchema = z.enum(["HIGHLIGHT", "BOOKMARK", "NOTE"]);
export type AnnotationKind = z.infer<typeof annotationKindSchema>;

export const annotationSchema = timingSchema.extend({
  id: z.uuid(),
  segment_id: z.uuid(),
  kind: annotationKindSchema,
  note: z.string().nullable(),
  snippet: z.string(),
  created_at: z.string(),
  updated_at: z.string(),
});
export type Annotation = z.infer<typeof annotationSchema>;

export const annotationListSchema = z.object({
  revision: revisionSchema,
  transcript_id: z.uuid(),
  annotations: z.array(annotationSchema).max(MAX_TRANSCRIPT_ANNOTATIONS),
});
export type AnnotationList = z.infer<typeof annotationListSchema>;

export const annotationWriteResultSchema = z.object({
  ok: z.literal(true),
  revision: revisionSchema,
  annotation: annotationSchema,
});
export type AnnotationWriteResult = z.infer<typeof annotationWriteResultSchema>;

export const annotationDeleteResultSchema = z.object({
  ok: z.literal(true),
  revision: revisionSchema,
  deleted: z.uuid(),
});
export type AnnotationDeleteResult = z.infer<typeof annotationDeleteResultSchema>;

// Shared so the note rule cannot drift from the editor's. The two schemas above
// keep their own inline copies deliberately: they are S06-verified and changing
// them is not S07's business.
function hasForbiddenCharacter(text: string): boolean {
  return Array.from(text).some((c) => {
    const code = c.codePointAt(0)!;
    return (
      (code < 32 && code !== 9 && code !== 10) || code === 127 || (code >= 0xd800 && code <= 0xdfff)
    );
  });
}

// A note is bounded plain text. It is never HTML and is never rendered as
// Markdown, so no escaping contract is implied here.
//
// Normalization runs BEFORE validation, exactly as the segment editor does it,
// so a note pasted from a Windows editor with CRLF line endings is folded to LF
// and accepted. `safeLiteral` is not reused here because it validates first,
// which is right for a find query but would reject every pasted CRLF note.
export const annotationNoteSchema = z
  .string()
  .max(MAX_ANNOTATION_NOTE * 2)
  .transform(normalizeText)
  .refine((t) => {
    const length = Array.from(t).length;
    return length >= 1 && length <= MAX_ANNOTATION_NOTE && !hasForbiddenCharacter(t);
  }, `Notes allow 1 to ${MAX_ANNOTATION_NOTE_TEXT} characters without control characters.`);

// The shape rule mirrors the SQL constraint exactly: a NOTE carries text and
// the other two kinds carry none, so neither side can drift.
export const annotationSetInputSchema = z
  .object({
    segmentId: z.uuid(),
    kind: annotationKindSchema,
    note: annotationNoteSchema.nullable(),
  })
  .strict()
  .refine(
    (value) => (value.kind === "NOTE") === (value.note !== null),
    "Only a note carries text.",
  );
export type AnnotationSetInput = z.infer<typeof annotationSetInputSchema>;

export const annotationDeleteInputSchema = z.object({ annotationId: z.uuid() }).strict();
export type AnnotationDeleteInput = z.infer<typeof annotationDeleteInputSchema>;
