import type { ExportSegment, TranscriptExportPage } from "./contracts";
import { cuesForSegment, type SubtitleCue } from "./cues";
// The four streaming text formats, which `ExportFormatter` emits.
export type TextExportFormat = "txt" | "srt" | "vtt" | "json";
// S08 added two binary document formats. They share this module's bounds and
// the page walk below, but are assembled by `documents.ts` rather than by
// `ExportFormatter`, because a ZIP and a PDF cannot be produced by appending
// strings.
export type DocumentExportFormat = "docx" | "pdf";
export type ExportFormat = TextExportFormat | DocumentExportFormat;
export const TEXT_EXPORT_FORMATS: readonly TextExportFormat[] = ["txt", "srt", "vtt", "json"];
export const DOCUMENT_EXPORT_FORMATS: readonly DocumentExportFormat[] = ["docx", "pdf"];
export const EXPORT_FORMATS: readonly ExportFormat[] = [
  ...TEXT_EXPORT_FORMATS,
  ...DOCUMENT_EXPORT_FORMATS,
];
export function isDocumentFormat(format: ExportFormat): format is DocumentExportFormat {
  return format === "docx" || format === "pdf";
}
// What each format actually contains, for the unified export dialog. The
// wording claims nothing a format does not carry: no annotations anywhere, and
// speakers only where the data has them.
export const EXPORT_DESCRIPTIONS: Record<ExportFormat, { name: string; summary: string }> = {
  txt: { name: "Plain text", summary: "Transcript text only, no timestamps." },
  srt: { name: "SubRip subtitles", summary: "Timed subtitle cues for video players." },
  vtt: { name: "WebVTT captions", summary: "Timed web captions for HTML video." },
  json: { name: "Segment data", summary: "Every segment with timings and versions." },
  docx: { name: "Word document", summary: "Timestamped paragraphs for Word or Docs." },
  pdf: { name: "PDF document", summary: "Paginated, print-ready transcript." },
};

export const EXPORT_MAX_BYTES = 64 * 1024 * 1024;
export const EXPORT_DEADLINE_MS = 60000;
export const EXPORT_TYPES = {
  txt: "text/plain",
  srt: "application/x-subrip",
  vtt: "text/vtt",
  json: "application/json",
  docx: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  pdf: "application/pdf",
} as const;
export class ExportError extends Error {}
export function timestamp(ms: number, separator = "."): string {
  if (!Number.isInteger(ms) || ms < 0 || ms > 43200000) throw new ExportError("invalid_timestamp");
  const pad = (value: number, length = 2) => String(value).padStart(length, "0");
  return `${pad(Math.floor(ms / 3600000))}:${pad(Math.floor(ms / 60000) % 60)}:${pad(Math.floor(ms / 1000) % 60)}${separator}${pad(ms % 1000, 3)}`;
}
function subtitleText(text: string): string {
  return text
    .replace(/\r\n?/g, "\n")
    .replace(/\n(?:[ \t]*\n)+/g, "\n")
    .replace(/^[ \t\n]+|[ \t\n]+$/g, "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}
export class ExportFormatter {
  private previous: ExportSegment | null = null;
  // Segments consumed. Drives the segment_index completeness check and the
  // footer assertion, and is what `segment_count` is compared against.
  private count = 0;
  // Cues emitted. Separate from `count` because one segment can now produce
  // several subtitle cues, so SRT numbering no longer tracks segment indexes.
  private cueNumber = 0;
  // Observability for the manual quality pass and the tests; not exported data.
  private derivedSegments = 0;
  private clampedCueEnds = 0;
  constructor(
    readonly format: TextExportFormat,
    private metadata: Omit<TranscriptExportPage, "segments">,
  ) {}
  get stats(): { segments: number; cues: number; derivedSegments: number; clampedEnds: number } {
    return {
      segments: this.count,
      cues: this.cueNumber,
      derivedSegments: this.derivedSegments,
      clampedEnds: this.clampedCueEnds,
    };
  }
  header(): string {
    if (this.format === "vtt") return "WEBVTT\n\n";
    if (this.format === "json")
      return (
        JSON.stringify({
          schema_version: 1,
          revision: this.metadata.revision,
          job: { id: this.metadata.job_id },
          media: { duration_ms: this.metadata.duration_ms, has_video: this.metadata.has_video },
          transcript: {
            id: this.metadata.transcript_id,
            language: this.metadata.language,
            created_at: this.metadata.created_at,
            segment_count: this.metadata.segment_count,
          },
        }).slice(0, -1) + ',"segments":['
      );
    return "";
  }
  // One subtitle cue block, in whichever dialect this formatter is emitting.
  private cueBlock(cue: SubtitleCue): string {
    if (cue.endMs <= cue.startMs) throw new ExportError(`${this.format}_zero_duration`);
    const text = subtitleText(cue.text);
    if (!text) throw new ExportError(`${this.format}_empty_cue`);
    this.cueNumber++;
    const separator = this.format === "srt" ? "," : ".";
    return `${this.cueNumber}\n${timestamp(cue.startMs, separator)} --> ${timestamp(cue.endMs, separator)}\n${text}\n\n`;
  }

  segment(s: ExportSegment): string {
    if (s.segment_index !== this.count) throw new ExportError("incomplete_page");
    const previous = this.previous;
    this.previous = s;
    this.count++;
    if (this.format === "txt") {
      const paragraph =
        previous &&
        (s.start_ms - previous.end_ms >= 2000 ||
          (s.speaker !== previous.speaker && (s.speaker !== null || previous.speaker !== null)));
      const prefix =
        s.speaker !== null && (!previous || previous.speaker !== s.speaker) ? `${s.speaker}: ` : "";
      return (previous ? (paragraph ? "\n\n" : " ") : "") + prefix + s.text.replace(/\r\n?/g, "\n");
    }
    if (this.format === "json")
      return (
        (previous ? "," : "") +
        JSON.stringify({
          id: s.id,
          segment_index: s.segment_index,
          start_ms: s.start_ms,
          end_ms: s.end_ms,
          text: s.text,
          speaker: s.speaker,
          is_edited: s.is_edited,
          version: s.version,
          created_at: s.created_at,
          updated_at: s.updated_at,
        })
      );
    // Subtitle formats re-segment from canonical words when this segment has
    // trustworthy ones, and otherwise emit the segment as one cue exactly as
    // before Phase 2B. SRT and VTT share this decision, so they can never
    // disagree about cue boundaries.
    //
    // No cross-segment adjustment happens here. Derived cues are confined to
    // their own segment's window, so they relate to neighbours exactly as the
    // segment does, and a legacy cue must stay byte-identical to the pre-2B
    // export — including the overlapping caption cues a url job legitimately
    // stores, which a cross-segment clamp would shift or reject.
    const { cues, derived, clampedEnds } = cuesForSegment(s);
    if (derived) this.derivedSegments++;
    this.clampedCueEnds += clampedEnds;
    return cues.map((cue) => this.cueBlock(cue)).join("");
  }
  footer(): string {
    if (this.count !== this.metadata.segment_count) throw new ExportError("incomplete_page");
    return this.format === "json" ? "]}\n" : this.format === "txt" && this.count ? "\n" : "";
  }
}

export type ExportPageReader = (from: number, signal: AbortSignal) => Promise<TranscriptExportPage>;

export type ExportBudgetOptions = {
  maxBytes?: number;
  deadlineMs?: number;
  now?: () => number;
  signal?: AbortSignal;
};

/**
 * One deadline-and-abort clock for a whole export.
 */
export function exportBudget(options: ExportBudgetOptions): {
  signal: AbortSignal;
  check: () => void;
  maxBytes: number;
} {
  const now = options.now ?? Date.now;
  const deadlineMs = options.deadlineMs ?? EXPORT_DEADLINE_MS;
  const end = now() + deadlineMs;
  const timeout = AbortSignal.timeout(deadlineMs);
  const signal = options.signal ? AbortSignal.any([timeout, options.signal]) : timeout;
  return {
    signal,
    check: () => {
      if (signal.aborted || now() >= end) throw new ExportError("export_deadline");
    },
    maxBytes: options.maxBytes ?? EXPORT_MAX_BYTES,
  };
}

function sameTranscript(page: TranscriptExportPage, first: TranscriptExportPage): boolean {
  return (
    page.revision === first.revision &&
    page.job_id === first.job_id &&
    page.transcript_id === first.transcript_id &&
    page.segment_count === first.segment_count
  );
}

/**
 * Walks every page of a transcript, yielding segments in order.
 *
 * This is the single implementation of the revision-safety property §16
 * requires: the revision is checked on every page and once again on a tail read
 * after the last one, so a concurrent edit rejects the export instead of
 * returning mixed revisions. Both the text formats and the S08 document formats
 * consume it, so neither can drift from the other on the part that matters.
 */
export async function* walkExportSegments(
  first: TranscriptExportPage,
  read: ExportPageReader,
  budget: { signal: AbortSignal; check: () => void },
): AsyncGenerator<ExportSegment> {
  let page = first;
  let from = 0;
  while (from < first.segment_count) {
    budget.check();
    if (!sameTranscript(page, first)) throw new ExportError("export_changed");
    if (page.segments.length === 0) throw new ExportError("incomplete_page");
    // Rich rows are bounded to the initial page and current page, never all rows.
    for (const segment of page.segments) {
      if (from >= first.segment_count || segment.segment_index !== from)
        throw new ExportError("incomplete_page");
      budget.check();
      yield segment;
      from++;
    }
    if (from < first.segment_count) page = await read(from, budget.signal);
  }
  const final = await read(first.segment_count, budget.signal);
  budget.check();
  if (!sameTranscript(final, first)) throw new ExportError("export_changed");
  if (final.segments.length !== 0) throw new ExportError("incomplete_page");
}

// Encoded output is bounded, not accumulated as an unbounded UTF-16 string.
export async function generateExport(
  first: TranscriptExportPage,
  format: TextExportFormat,
  read: ExportPageReader,
  options: ExportBudgetOptions = {},
): Promise<Blob> {
  const budget = exportBudget(options);
  const formatter = new ExportFormatter(format, first);
  const encoder = new TextEncoder();
  const chunks: Uint8Array<ArrayBuffer>[] = [];
  let bytes = 0;
  const append = (text: string) => {
    budget.check();
    const chunk = encoder.encode(text);
    bytes += chunk.byteLength;
    if (bytes > budget.maxBytes) throw new ExportError("export_too_large");
    if (chunk.length) chunks.push(chunk);
  };
  append(formatter.header());
  for await (const segment of walkExportSegments(first, read, budget))
    append(formatter.segment(segment));
  append(formatter.footer());
  return new Blob(chunks, { type: `${EXPORT_TYPES[format]}; charset=utf-8` });
}
