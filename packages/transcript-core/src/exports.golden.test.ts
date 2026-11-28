import { createHash } from "node:crypto";
import { describe, expect, it } from "vitest";
import type { ExportSegment, TranscriptExportPage } from "./contracts";
import { generateExport, EXPORT_TYPES, type TextExportFormat } from "./exports";

// S08 moved the page walk and the revision checks out of `generateExport` into
// a generator the document formats share. These goldens are the evidence that
// the move changed nothing a user receives.
//
// Every value below was captured from main's pre-refactor `exports.ts` using
// this exact fixture, then confirmed byte-for-byte against the refactored
// version. If a future change alters any of the four text exports, this file
// fails loudly rather than letting the drift ship.

const seg = (
  index: number,
  startMs: number,
  endMs: number,
  text: string,
  speaker: string | null = null,
): ExportSegment => ({
  id: `00000000-0000-4000-8000-${String(index).padStart(12, "0")}`,
  segment_index: index,
  start_ms: startMs,
  end_ms: endMs,
  text,
  speaker,
  version: 0,
  is_edited: false,
  created_at: "2026-10-09T00:00:00Z",
  updated_at: "2026-10-09T00:00:00Z",
});

// Chosen to exercise the behaviour each format is specified to have: a
// sub-2,000 ms gap that TXT joins with a space, an 8,000 ms gap that TXT turns
// into a paragraph break, Turkish characters, and an ampersand that the
// subtitle formats must escape but TXT and JSON must not.
const SEGMENTS = [
  seg(0, 0, 1500, "Merhaba dünya"),
  seg(1, 1500, 3000, "İkinci satır"),
  seg(2, 8000, 9500, "Üçüncü & son"),
];

const page = (rows: ExportSegment[]): TranscriptExportPage => ({
  revision: "7",
  job_id: "00000000-0000-4000-8000-000000000002",
  transcript_id: "00000000-0000-4000-8000-000000000003",
  segment_count: SEGMENTS.length,
  duration_ms: 600000,
  has_video: false,
  language: "tr",
  created_at: "2026-10-09T00:00:00Z",
  segments: rows,
});

const run = (format: TextExportFormat) =>
  generateExport(page(SEGMENTS), format, async (from) => page(SEGMENTS.slice(from, from + 100)));

const GOLDEN: Record<
  TextExportFormat,
  { bytes: number; sha256: string; type: string; text: string }
> = {
  txt: {
    bytes: 48,
    sha256: "fef5381ad82339243a191ff2fdf5dba04a3b2718ea4c009fcc060aa8f7337f5e",
    type: "text/plain; charset=utf-8",
    text: "Merhaba dünya İkinci satır\n\nÜçüncü & son\n",
  },
  srt: {
    bytes: 150,
    sha256: "78fc6eae33d0c582e4c370a3ab18b085e5d0503a6eef4d8f6edd622f445a772d",
    type: "application/x-subrip; charset=utf-8",
    text:
      "1\n00:00:00,000 --> 00:00:01,500\nMerhaba dünya\n\n" +
      "2\n00:00:01,500 --> 00:00:03,000\nİkinci satır\n\n" +
      "3\n00:00:08,000 --> 00:00:09,500\nÜçüncü &amp; son\n\n",
  },
  vtt: {
    bytes: 158,
    sha256: "13b7dd6d49837f38c81d94095476bcfee0ad3755338d44dff06a4c902edd05f3",
    type: "text/vtt; charset=utf-8",
    text:
      "WEBVTT\n\n" +
      "1\n00:00:00.000 --> 00:00:01.500\nMerhaba dünya\n\n" +
      "2\n00:00:01.500 --> 00:00:03.000\nİkinci satır\n\n" +
      "3\n00:00:08.000 --> 00:00:09.500\nÜçüncü &amp; son\n\n",
  },
  json: {
    bytes: 983,
    sha256: "6eda1d611b6965fa838ce1307934d2f37b163c556221f07a4fb3460b88a99ee6",
    type: "application/json; charset=utf-8",
    text:
      '{"schema_version":1,"revision":"7","job":{"id":"00000000-0000-4000-8000-000000000002"},' +
      '"media":{"duration_ms":600000,"has_video":false},' +
      '"transcript":{"id":"00000000-0000-4000-8000-000000000003","language":"tr",' +
      '"created_at":"2026-10-09T00:00:00Z","segment_count":3},"segments":[' +
      '{"id":"00000000-0000-4000-8000-000000000000","segment_index":0,"start_ms":0,"end_ms":1500,' +
      '"text":"Merhaba dünya","speaker":null,"is_edited":false,"version":0,' +
      '"created_at":"2026-10-09T00:00:00Z","updated_at":"2026-10-09T00:00:00Z"},' +
      '{"id":"00000000-0000-4000-8000-000000000001","segment_index":1,"start_ms":1500,"end_ms":3000,' +
      '"text":"İkinci satır","speaker":null,"is_edited":false,"version":0,' +
      '"created_at":"2026-10-09T00:00:00Z","updated_at":"2026-10-09T00:00:00Z"},' +
      '{"id":"00000000-0000-4000-8000-000000000002","segment_index":2,"start_ms":8000,"end_ms":9500,' +
      '"text":"Üçüncü & son","speaker":null,"is_edited":false,"version":0,' +
      '"created_at":"2026-10-09T00:00:00Z","updated_at":"2026-10-09T00:00:00Z"}]}\n',
  },
};

describe("S08 golden: existing text exports are unchanged", () => {
  for (const format of ["txt", "srt", "vtt", "json"] as const) {
    const golden = GOLDEN[format];

    it(`${format} is byte-identical to the pre-S08 output`, async () => {
      const blob = await run(format);
      const bytes = new Uint8Array(await blob.arrayBuffer());
      expect(bytes.length, `${format} byte length`).toBe(golden.bytes);
      expect(createHash("sha256").update(Buffer.from(bytes)).digest("hex")).toBe(golden.sha256);
    });

    it(`${format} content and MIME type are unchanged`, async () => {
      const blob = await run(format);
      expect(blob.type).toBe(golden.type);
      expect(await blob.text()).toBe(golden.text);
    });
  }

  it("still declares the original MIME type for every text format", () => {
    expect(EXPORT_TYPES.txt).toBe("text/plain");
    expect(EXPORT_TYPES.srt).toBe("application/x-subrip");
    expect(EXPORT_TYPES.vtt).toBe("text/vtt");
    expect(EXPORT_TYPES.json).toBe("application/json");
  });

  it("still carries no annotation data in any text format", async () => {
    for (const format of ["txt", "srt", "vtt", "json"] as const) {
      const text = await (await run(format)).text();
      for (const forbidden of ["annotation", "HIGHLIGHT", "BOOKMARK", "highlight", "bookmark"])
        expect(text, `${format} must not mention ${forbidden}`).not.toContain(forbidden);
    }
  });

  it("still rejects a transcript that changes mid-export", async () => {
    await expect(
      generateExport(page(SEGMENTS), "txt", async (from) => ({
        ...page(SEGMENTS.slice(from, from + 100)),
        revision: "8",
      })),
    ).rejects.toThrow("export_changed");
  });

  it("still re-checks the revision on the tail read after the last page", async () => {
    // Every page is consistent; only the final verification read disagrees, so
    // this fails only if the post-walk check survived the refactor.
    await expect(
      generateExport(page(SEGMENTS), "txt", async (from) =>
        from >= SEGMENTS.length
          ? { ...page([]), revision: "8" }
          : page(SEGMENTS.slice(from, from + 100)),
      ),
    ).rejects.toThrow("export_changed");
  });

  it("rejects out-of-order segments and excess rows before formatting", async () => {
    for (const segments of [[SEGMENTS[1]!], [...SEGMENTS, SEGMENTS[0]!]]) {
      await expect(generateExport(page(segments), "txt", async () => page([]))).rejects.toThrow(
        "incomplete_page",
      );
    }
  });

  it("rejects a foreign identity and an unexpected nonempty tail", async () => {
    await expect(
      generateExport(page(SEGMENTS), "txt", async () => ({
        ...page([]),
        job_id: "00000000-0000-4000-8000-000000000099",
      })),
    ).rejects.toThrow("export_changed");
    await expect(
      generateExport(page(SEGMENTS), "txt", async () => page([SEGMENTS[0]!])),
    ).rejects.toThrow("incomplete_page");
  });
});
