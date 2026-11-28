import { z } from "zod";

// Subtitle cue construction from canonical word timings.
//
// Why this exists: SRT and VTT used to emit one cue per persisted provider
// segment, 1:1. Provider segments are not subtitle cues — the Phase 2A
// benchmark measured whisper-1's own segments at 59.6% usable as captions
// against 84.4% for the same audio re-segmented from its word stream, and found
// no provider whose native segments were caption-ready. This module is the
// re-segmentation, and SRT and VTT both consume its output so the two formats
// can never disagree about where a cue begins.
//
// Two rules govern everything here:
//
//   1. Timing is never invented. Every cue boundary comes from a word the
//      provider actually measured. The only permitted adjustment is narrowing:
//      a cue's end so the emitted list stays monotonic, and a cue's edges to
//      its own segment's window (see clampedEnds and cuesForSegment).
//   2. Content is never sacrificed to a readability score. A token longer than
//      the character budget is emitted over budget rather than split or
//      dropped, and genuinely fast speech yields fast cues. Deleting words to
//      hit a target would be the wrong trade.
//
// Written independently of tools/transcription-benchmark, which is research
// evidence and must never be a runtime dependency.

// --- stored word contract ---------------------------------------------------

// Mirrors private.canonical_words_valid and the worker's StoredWord. Short keys
// are a storage decision: this is persisted once per word on every segment row.
export const storedWordSchema = z
  .object({
    t: z.string().min(1),
    s: z.number().int().nonnegative(),
    e: z.number().int().nonnegative(),
    sp: z.string().nullish(),
  })
  .strict();

export const storedWordsSchema = z.array(storedWordSchema).min(1).max(2000);

export type CanonicalWord = {
  text: string;
  startMs: number;
  endMs: number;
  speaker: string | null;
};

export type SubtitleCue = {
  startMs: number;
  endMs: number;
  text: string;
  speaker: string | null;
};

// A DB row's `words` is `Json | null`, so it crossed a process boundary and is
// untrusted until parsed. Anything that fails returns null, which routes the
// segment to the legacy single-cue path rather than failing the export.
export function parseStoredWords(raw: unknown): CanonicalWord[] | null {
  if (raw === null || raw === undefined) return null;
  const parsed = storedWordsSchema.safeParse(raw);
  if (!parsed.success) return null;
  const words: CanonicalWord[] = [];
  for (const word of parsed.data) {
    if (word.e < word.s) return null;
    words.push({
      text: word.t,
      startMs: word.s,
      endMs: word.e,
      speaker: word.sp ?? null,
    });
  }
  for (let i = 1; i < words.length; i += 1) {
    if (words[i]!.startMs < words[i - 1]!.startMs) return null;
  }
  return words;
}

// --- thresholds -------------------------------------------------------------

// Validated against common broadcast and streaming conventions (Netflix TTSG,
// BBC subtitle guidelines, EBU-TT) rather than copied from the benchmark.
export const CUE_RULES = {
  // The widely applied hard limit is 7 s. Building to 6 s leaves margin so a
  // long trailing word can never push a finished cue past the standard.
  maxDurationMs: 6000,
  // 42 characters per line and 2 lines are both standard maxima.
  maxChars: 84,
  // A preference, never enforced by padding: a genuinely short final cue stays
  // short, because stretching it would invent timing.
  preferredMinMs: 1000,
  // Longer than a typical intra-sentence pause, shorter than a typical sentence
  // boundary, so cues stop at real breaths instead of spanning silence.
  silenceBreakMs: 700,
  // Content thresholds that stop a punctuation break from emitting a flicker.
  sentenceBreakMinChars: 24,
  sentenceBreakMinMs: 1500,
  clauseBreakMinChars: 56,
} as const;

// Abbreviations whose trailing period is not a sentence end. Deliberately short
// and deterministic: a long list would be a locale project, and the
// substantive-content guard already bounds the cost of a wrong guess.
const ABBREVIATIONS = new Set([
  // English
  "mr.",
  "mrs.",
  "ms.",
  "dr.",
  "prof.",
  "st.",
  "jr.",
  "sr.",
  "vs.",
  "etc.",
  "e.g.",
  "i.e.",
  "no.",
  "fig.",
  "approx.",
  // Turkish
  "dr.",
  "doç.",
  "prof.",
  "av.",
  "sn.",
  "vb.",
  "vs.",
  "bkz.",
  "örn.",
  "yy.",
  "bld.",
  "cad.",
  "sok.",
  "apt.",
  "no.",
]);

// Trailing closing punctuation is allowed after the terminator: `word."` and
// `word.)` still end a sentence.
const SENTENCE_END = /[.!?…]["'”’)\]]*$/u;
const CLAUSE_END = /[,;:]["'”’)\]]*$/u;
// A token that is only digits and separators, e.g. an ordinal `12.` or a
// decimal `3.14`. Its period is never a sentence end.
const NUMERIC_TOKEN = /^[0-9]+(?:[.,][0-9]+)*[.,]?$/u;

function graphemeish(text: string): number {
  // Code points, not UTF-16 units, so an emoji or a surrogate pair counts once.
  // Combining marks still count separately, which overstates width slightly —
  // acceptable, and never splits a token.
  return Array.from(text).length;
}

function isSentenceEnd(token: string): boolean {
  if (!SENTENCE_END.test(token)) return false;
  if (NUMERIC_TOKEN.test(token)) return false;
  // Case-insensitive lookup WITHOUT toLowerCase on the token itself would be
  // wrong for Turkish dotted/dotless i, so compare against both forms the
  // abbreviation set stores and the locale-free lower form.
  const lowered = token.toLowerCase();
  if (ABBREVIATIONS.has(lowered)) return false;
  // A single letter plus a period is an initial ("A.", "İ."), not a sentence.
  if (Array.from(token).length <= 2 && token.endsWith(".")) return false;
  return true;
}

function isClauseEnd(token: string): boolean {
  return CLAUSE_END.test(token) && !NUMERIC_TOKEN.test(token);
}

// --- builder ----------------------------------------------------------------

export type BuildCuesResult = {
  cues: SubtitleCue[];
  // Cues whose end was narrowed to keep the list monotonic, because the source
  // words overlapped. Surfaced rather than hidden: it means the provider's word
  // timings overlapped, which is worth knowing.
  clampedEnds: number;
};

/**
 * Builds subtitle cues from one segment's canonical words.
 *
 * Single forward pass, no backtracking, no quadratic string building, so cost
 * is linear in the number of words. Pure and deterministic: no clock, no
 * locale, no environment.
 */
export function buildCues(words: readonly CanonicalWord[]): BuildCuesResult {
  const cues: SubtitleCue[] = [];
  let clampedEnds = 0;

  let current: CanonicalWord[] = [];
  let chars = 0;

  const flush = () => {
    if (current.length === 0) return;
    const first = current[0]!;
    const last = current[current.length - 1]!;
    // Text is joined on a single space. Words carry their own punctuation, so
    // no spacing repair is needed or attempted; the export separately verifies
    // this reconstruction against the segment text before trusting it.
    cues.push({
      startMs: first.startMs,
      endMs: Math.max(last.endMs, first.startMs),
      text: current.map((word) => word.text).join(" "),
      speaker: first.speaker,
    });
    current = [];
    chars = 0;
  };

  for (const word of words) {
    const previous = current[current.length - 1];

    if (previous !== undefined) {
      // A known speaker change always breaks: a cue must never mix two voices.
      if ((previous.speaker ?? null) !== (word.speaker ?? null)) flush();
      // A real pause breaks, so a cue never spans silence.
      else if (word.startMs - previous.endMs >= CUE_RULES.silenceBreakMs) flush();
    }

    if (current.length > 0) {
      const projectedChars = chars + 1 + graphemeish(word.text);
      const projectedMs = word.endMs - current[0]!.startMs;
      if (projectedChars > CUE_RULES.maxChars || projectedMs > CUE_RULES.maxDurationMs) {
        flush();
      }
    }

    current.push(word);
    chars += (chars === 0 ? 0 : 1) + graphemeish(word.text);

    // Prefer breaking where the text itself breaks, but only once the cue holds
    // enough content that a mis-detected boundary cannot emit a two-word
    // flicker. A single over-budget token (URL, email, long compound) is
    // emitted on its own rather than split or dropped.
    const elapsed = word.endMs - current[0]!.startMs;
    if (chars > CUE_RULES.maxChars) {
      flush();
    } else if (
      isSentenceEnd(word.text) &&
      (chars >= CUE_RULES.sentenceBreakMinChars || elapsed >= CUE_RULES.sentenceBreakMinMs)
    ) {
      flush();
    } else if (isClauseEnd(word.text) && chars >= CUE_RULES.clauseBreakMinChars) {
      flush();
    }
  }
  flush();

  // Monotonicity pass. Source words may overlap slightly; words are never
  // moved, so the earlier cue's END is narrowed instead. Narrowing only ever
  // shortens display time, never shows a word before it was spoken.
  for (let i = 1; i < cues.length; i += 1) {
    const previous = cues[i - 1]!;
    const next = cues[i]!;
    if (previous.endMs > next.startMs) {
      previous.endMs = Math.max(previous.startMs, next.startMs);
      clampedEnds += 1;
    }
  }

  return { cues, clampedEnds };
}

// --- trust gate -------------------------------------------------------------

// Whitespace-insensitive comparison of the words' reconstruction against the
// segment text.
//
// This is the integrity guarantee that matters most: an exported caption must
// never show text that differs from the transcript the user sees. It catches a
// user edit (the stored words predate it) and any provider inconsistency
// between its own `text` and `words` fields. Case is never folded, so Turkish
// dotted and dotless i are compared exactly as stored.
export function wordsMatchSegmentText(
  words: readonly CanonicalWord[],
  segmentText: string,
): boolean {
  const strip = (value: string) => value.normalize("NFC").replace(/\s+/gu, "");
  return strip(words.map((word) => word.text).join(" ")) === strip(segmentText);
}

export type CueSource = {
  // Optional and unknown: a legacy row has no `words` key at all, and anything
  // present crossed a process boundary, so parseStoredWords validates it.
  words?: unknown;
  text: string;
  is_edited: boolean;
  start_ms: number;
  end_ms: number;
  speaker: string | null;
};

/**
 * The per-segment decision: word-derived cues, or the segment itself as one
 * cue exactly as before Phase 2B.
 *
 * Degradation is per segment and never silent at the type level — the caller
 * sees which branch ran. All three conditions must hold to use words, and any
 * failure is a correctness-preserving fallback rather than an error.
 */
export function cuesForSegment(segment: CueSource): {
  cues: SubtitleCue[];
  derived: boolean;
  clampedEnds: number;
} {
  const legacy = () => ({
    cues: [
      {
        startMs: segment.start_ms,
        endMs: segment.end_ms,
        text: segment.text,
        speaker: segment.speaker,
      },
    ],
    derived: false,
    clampedEnds: 0,
  });

  // An edited segment's stored words describe the text before the edit.
  if (segment.is_edited) return legacy();

  const words = parseStoredWords(segment.words);
  if (words === null) return legacy();
  if (!wordsMatchSegmentText(words, segment.text)) return legacy();

  const built = buildCues(words);
  if (built.cues.length === 0) return legacy();

  // Confine the cues to the segment's own window. Words are grouped into
  // segments by text, and whisper's word and segment timings come from
  // different alignments, so a boundary word can start before its segment or
  // end after it. Left alone, that cue would overlap the neighbouring segment's
  // cues. Narrowing to the window keeps every derived cue inside the interval a
  // legacy cue would have occupied, so derived and legacy segments interleave
  // exactly as segments always have. A cue that would vanish means the words do
  // not describe this window, so the segment keeps its single legacy cue.
  let clampedEnds = built.clampedEnds;
  const cues: SubtitleCue[] = [];
  for (const cue of built.cues) {
    const startMs = Math.max(cue.startMs, segment.start_ms);
    const endMs = Math.min(cue.endMs, segment.end_ms);
    if (endMs <= startMs) return legacy();
    if (startMs !== cue.startMs || endMs !== cue.endMs) clampedEnds += 1;
    cues.push({ ...cue, startMs, endMs });
  }
  return { cues, derived: true, clampedEnds };
}
