import { MAX_ANNOTATION_NOTE_TEXT, MAX_TRANSCRIPT_ANNOTATIONS } from "./contracts";
import type { Annotation, AnnotationKind } from "./contracts";

// S07 presentation helpers. Pure and synchronous so the panel, the per-segment
// indicator and their tests all share one ordering and one grouping rule.

export type AnnotationFilter = "ALL" | AnnotationKind;

export const ANNOTATION_KINDS: readonly AnnotationKind[] = ["HIGHLIGHT", "BOOKMARK", "NOTE"];

// Colour is never the only cue, so every kind carries a word as well as a
// glyph. These are the words screen readers and the filter both use.
export const ANNOTATION_KIND_LABEL: Record<AnnotationKind, string> = {
  HIGHLIGHT: "Highlight",
  BOOKMARK: "Bookmark",
  NOTE: "Note",
};

export const ANNOTATION_FILTER_LABEL: Record<AnnotationFilter, string> = {
  ALL: "All",
  HIGHLIGHT: "Highlights",
  BOOKMARK: "Bookmarks",
  NOTE: "Notes",
};

// Transcript order. `kind` then `id` make it total, so the panel never reorders
// two annotations on one segment between reads.
//
// `kind` is compared as plain text, which is exactly what the SQL `order by
// a.kind` does. An earlier version ranked the kinds semantically here, which
// silently disagreed with the server and reordered the list on reload; keeping
// one rule in both places is what stops that recurring.
const byText = (a: string, b: string) => (a < b ? -1 : a > b ? 1 : 0);

export function sortAnnotations(annotations: readonly Annotation[]): Annotation[] {
  return [...annotations].sort(
    (a, b) => a.segment_index - b.segment_index || byText(a.kind, b.kind) || byText(a.id, b.id),
  );
}

export function filterAnnotations(
  annotations: readonly Annotation[],
  filter: AnnotationFilter,
): Annotation[] {
  return filter === "ALL" ? [...annotations] : annotations.filter((a) => a.kind === filter);
}

// Built once per load so rendering a segment row is a single map lookup rather
// than a scan of every annotation: the segment list is O(N) and this keeps it
// that way instead of O(N x M).
export function indexAnnotationsBySegment(
  annotations: readonly Annotation[],
): Map<string, Annotation[]> {
  const bySegment = new Map<string, Annotation[]>();
  for (const annotation of sortAnnotations(annotations)) {
    const existing = bySegment.get(annotation.segment_id);
    if (existing) existing.push(annotation);
    else bySegment.set(annotation.segment_id, [annotation]);
  }
  return bySegment;
}

export function countByKind(annotations: readonly Annotation[]): Record<AnnotationKind, number> {
  const counts: Record<AnnotationKind, number> = { HIGHLIGHT: 0, BOOKMARK: 0, NOTE: 0 };
  for (const annotation of annotations) counts[annotation.kind] += 1;
  return counts;
}

export function findAnnotation(
  annotations: readonly Annotation[],
  segmentId: string,
  kind: AnnotationKind,
): Annotation | undefined {
  return annotations.find((a) => a.segment_id === segmentId && a.kind === kind);
}

// A note written before its segment was rewritten still points at the right
// segment, but its wording may no longer describe the text. S07 states that
// rather than inventing a staleness badge, so this only reports whether the
// note was itself edited after it was created.
export function wasEdited(annotation: Annotation): boolean {
  return annotation.kind === "NOTE" && annotation.updated_at !== annotation.created_at;
}

// Every refusal a user can actually reach gets its own sentence, including the
// two the server distinguishes. `not_found` is absent on purpose: the server
// never tells an absent annotation apart from somebody else's, so the client
// has nothing specific to say and falls through to the generic message.
export type AnnotationFailureCode =
  "annotation_limit" | "note_invalid" | "invalid_request" | "not_authenticated" | "request_failed";

export function annotationErrorMessage(code: AnnotationFailureCode): string {
  switch (code) {
    case "annotation_limit":
      return `This transcript already has ${MAX_TRANSCRIPT_ANNOTATIONS} annotations. Delete one before adding another.`;
    case "note_invalid":
      return `Use 1 to ${MAX_ANNOTATION_NOTE_TEXT} characters without control characters.`;
    // Also raised by a malformed job id, an unknown kind and the SQL shape
    // check, so the wording cannot promise the note was the problem.
    case "invalid_request":
      return `That annotation could not be saved as written. Notes allow 1 to ${MAX_ANNOTATION_NOTE_TEXT} characters.`;
    case "not_authenticated":
      return "Your session ended. Sign in again, then retry.";
    default:
      return "That could not be saved. Try again.";
  }
}
