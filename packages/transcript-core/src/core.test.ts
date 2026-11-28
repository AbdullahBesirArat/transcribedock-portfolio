import { describe, expect, it, vi, afterEach } from "vitest";
import {
  revisionSchema,
  editInputSchema,
  type ExportSegment,
  type Segment,
  type TranscriptExportPage,
} from "./contracts";
import { ExportFormatter, ExportError, generateExport, timestamp } from "./exports";
import { TimingIndex, needsMediaRefresh } from "./playback";
import { TextPages, assertPage } from "./pagination";
import { SegmentDraft } from "./edit-state";
import { parseSubtitles } from "@/test/subtitle-parsers";
const segment = (i = 0, text = "Hello"): Segment => ({
  id: `00000000-0000-4000-8000-${String(i).padStart(12, "0")}`,
  segment_index: i,
  start_ms: i * 100,
  end_ms: i * 100 + 100,
  text,
  speaker: null,
  version: 0,
  is_edited: false,
  created_at: "2026-09-18T00:00:00Z",
  updated_at: "2026-09-18T00:00:00Z",
});
// Typed as the export page, which is a superset: a segment may carry `words`.
// The editor's own page type is exercised through pageSchema in the integration
// suite, so widening here loses no coverage.
const page = (
  segments: ExportSegment[] = [segment()],
  revision = "9007199254740993",
): TranscriptExportPage => ({
  revision,
  transcript_id: segment().id,
  job_id: segment(1).id,
  segment_count: segments.length,
  language: "en",
  created_at: segment().created_at,
  duration_ms: 10000,
  has_video: false,
  segments,
});
const exportText = async (p: TranscriptExportPage, format: "txt" | "srt" | "vtt" | "json") =>
  (await generateExport(p, format, async () => ({ ...p, segments: [] }))).text();
afterEach(() => vi.useRealTimers());
describe("contracts", () => {
  it("bigint revision remains an exact decimal string beyond Number.MAX_SAFE_INTEGER", async () => {
    expect(revisionSchema.parse("9007199254740993")).toBe("9007199254740993");
    expect(revisionSchema.safeParse(9007199254740992).success).toBe(false);
    const json = JSON.parse(await exportText(page(), "json"));
    expect(json.revision).toBe("9007199254740993");
  });
  it.each(["-1", "1.0", "1e10", "", "NaN"])("rejects invalid revision %s", (input) =>
    expect(revisionSchema.safeParse(input).success).toBe(false),
  );
  it("counts Unicode codepoints and normalizes SQL-compatible edge whitespace", () => {
    const input = { segmentId: segment().id, version: 0, text: ` \t${"😀".repeat(10000)}\r\n` };
    expect(editInputSchema.parse(input).text).toHaveLength(20000);
  });
  it.each([" ", "\u0000", "\u0001", "\u007f", "\ud800", "x".repeat(10001)])(
    "rejects invalid edit text",
    (text) => {
      expect(editInputSchema.safeParse({ segmentId: segment().id, version: 0, text }).success).toBe(
        false,
      );
    },
  );
});
describe("timing and bounded pages", () => {
  it("half-open intervals, gaps, zeros and ended state", () => {
    const index = new TimingIndex(4);
    index.append([
      { segment_index: 0, start_ms: 0, end_ms: 100 },
      { segment_index: 1, start_ms: 100, end_ms: 100 },
      { segment_index: 2, start_ms: 100, end_ms: 200 },
      { segment_index: 3, start_ms: 300, end_ms: 400 },
    ]);
    expect(index.active(0)).toBe(0);
    expect(index.active(0.1)).toBe(2);
    expect(index.active(0.2)).toBeNull();
    expect(index.active(0.3)).toBe(3);
    expect(index.active(0.35, true)).toBeNull();
    expect(index.active(NaN)).toBeNull();
  });
  it.each([1001, 20000, 100000])("compact index %i entries and far seek", (total) => {
    const index = new TimingIndex(total);
    for (let from = 0; from < total; from += 1000)
      index.append(
        Array.from({ length: Math.min(1000, total - from) }, (_, i) => ({
          segment_index: from + i,
          start_ms: (from + i) * 100,
          end_ms: (from + i) * 100 + 80,
        })),
      );
    expect(index.byteLength).toBe(total * 12);
    expect(index.loaded).toBe(total);
    expect(index.active((total - 1) / 10)).toBe(total - 1);
  });
  it("rejects incomplete pages and evicts to three pages", () => {
    expect(() => assertPage(0, 100, 101, [0, 1])).toThrow("incomplete_page");
    const cache = new TextPages();
    for (let i = 0; i < 10; i++) cache.put(i * 100, [segment(i)]);
    expect(cache.size).toBe(3);
    expect(cache.get(0)).toBeUndefined();
    expect(cache.get(900)).toHaveLength(1);
  });
  it("refresh threshold", () => {
    expect(needsMediaRefresh(100000, 40000)).toBe(true);
    expect(needsMediaRefresh(100000, 39999)).toBe(false);
  });
});
describe("export formatting", () => {
  it.each(["srt", "vtt"] as const)(
    "%s collapses blank cue lines without losing text",
    async (format) => {
      const p = page([segment(0, "\nFirst\n \n \nSecond\n")]);
      expect(parseSubtitles(await exportText(p, format), format)[0]?.text).toBe("First\nSecond");
    },
  );
  it.each(["srt", "vtt"] as const)("independent %s parser round-trip", async (format) => {
    const text = "Türkçe < > & -->\nsecond line";
    const p = page([{ ...segment(0, text), start_ms: 3600000, end_ms: 3601234 }]);
    expect(parseSubtitles(await exportText(p, format), format)).toEqual([
      { start: 3600000, end: 3601234, text },
    ]);
  });
  it.each([
    [0, "00:00:00.000"],
    [59999, "00:00:59.999"],
    [3600000, "01:00:00.000"],
    [43200000, "12:00:00.000"],
  ] as const)("timestamp %i", (ms, expected) => expect(timestamp(ms)).toBe(expected));
  it("TXT paragraph breaks across page boundaries", () => {
    const a = segment();
    const b = { ...segment(1), start_ms: 2100, end_ms: 2200 };
    const c = { ...segment(2), speaker: "A" };
    const formatter = new ExportFormatter("txt", page([a, b, c]));
    expect(
      formatter.header() +
        formatter.segment(a) +
        formatter.segment(b) +
        formatter.segment(c) +
        formatter.footer(),
    ).toBe("Hello\n\nHello\n\nA: Hello\n");
  });
  it.each(["txt", "srt", "vtt", "json"] as const)("deterministic Unicode %s", async (format) => {
    const p = page([segment(0, "Türkçe 😀 <tag> & -->\n\nline")]);
    const a = await exportText(p, format);
    expect(await exportText(p, format)).toBe(a);
    if (format === "srt" || format === "vtt") {
      expect(a).toContain("&lt;tag&gt; &amp; --&gt;\nline");
      expect(a).not.toContain("<tag>");
    }
  });
  it.each(["srt", "vtt"] as const)("zero duration rejects only %s", async (format) => {
    const p = page([{ ...segment(), end_ms: 0 }]);
    await expect(exportText(p, format)).rejects.toThrow(`${format}_zero_duration`);
    expect(await exportText(p, "txt")).toBe("Hello\n");
    expect(JSON.parse(await exportText(p, "json")).segments).toHaveLength(1);
  });
  it("empty transcript produces valid empty formats", async () => {
    expect(await exportText(page([]), "txt")).toBe("");
    expect(await exportText(page([]), "srt")).toBe("");
    expect(await exportText(page([]), "vtt")).toBe("WEBVTT\n\n");
    expect(JSON.parse(await exportText(page([]), "json")).segments).toEqual([]);
  });
  it("mixed revision, size and deadline errors precede download", async () => {
    const p = page();
    await expect(
      generateExport(p, "txt", async () => ({ ...p, revision: "9007199254740994", segments: [] })),
    ).rejects.toThrow("export_changed");
    await expect(generateExport(p, "txt", async () => p, { maxBytes: 1 })).rejects.toThrow(
      "export_too_large",
    );
    let clock = 0;
    await expect(
      generateExport(p, "txt", async () => p, { deadlineMs: 1, now: () => clock++ }),
    ).rejects.toThrow("export_deadline");
    expect(new ExportError("x")).toBeInstanceOf(Error);
  });
});
// Phase 2B. SRT and VTT now re-segment from canonical words when a segment has
// trustworthy ones. These assert the integration: that words are actually used,
// that both formats agree, that TXT and JSON are untouched, and that a legacy
// row still exports exactly as before.
describe("subtitle cues from canonical words", () => {
  // One segment that is a fine transcript and a bad subtitle: 12 s of speech
  // in a single cue, well past every readability ceiling.
  const sentences = [
    "This first sentence carries enough length to stand alone.",
    "The second one follows it directly and is also long.",
    "A third closes the thought and keeps the pace steady.",
  ];
  const longText = sentences.join(" ");
  const spoken = longText.split(" ").map((token, i) => ({
    t: token,
    s: i * 400,
    e: i * 400 + 380,
  }));
  const lastWord = spoken[spoken.length - 1]!;

  it("exports an edited legacy cue followed by unedited derived cues without stale words", async () => {
    const stale = "ORIGINAL_STALE_WORDS_MARKER_7F2B";
    const corrected = "SYNTHETIC: Düzeltilmiş karar metni.";
    const secondStart = 5000;
    const segments: ExportSegment[] = [
      {
        ...segment(0, corrected),
        start_ms: 0,
        end_ms: 4000,
        is_edited: true,
        words: [{ t: stale, s: 500, e: 1500 }],
      },
      {
        ...segment(1, longText),
        start_ms: secondStart,
        end_ms: secondStart + lastWord.e,
        words: spoken.map((w) => ({ ...w, s: w.s + secondStart, e: w.e + secondStart })),
      },
    ];
    const p = { ...page(segments), duration_ms: segments[1]!.end_ms };
    const outputs = [];
    for (const format of ["srt", "vtt"] as const) {
      const text = await exportText(p, format);
      const cues = parseSubtitles(text, format);
      expect(cues[0]).toEqual({ start: 0, end: 4000, text: corrected });
      expect(cues.length).toBeGreaterThan(2);
      expect(
        cues
          .slice(1)
          .map((cue) => cue.text)
          .join(" "),
      ).toBe(longText);
      expect(text).not.toContain(stale);
      expect(text.match(/^\d+$/gm)?.map(Number)).toEqual(cues.map((_, i) => i + 1));
      for (const [i, cue] of cues.entries()) {
        const owner = segments[i === 0 ? 0 : 1]!;
        expect(cue.start).toBeGreaterThanOrEqual(owner.start_ms);
        expect(cue.end).toBeLessThanOrEqual(owner.end_ms);
        expect(cue.end).toBeGreaterThan(cue.start);
        if (i > 0) expect(cue.start).toBeGreaterThanOrEqual(cues[i - 1]!.end);
      }
      const formatter = new ExportFormatter(format, p);
      formatter.header();
      segments.forEach((s) => formatter.segment(s));
      expect(formatter.stats.derivedSegments).toBe(1);
      expect(formatter.stats.cues).toBe(cues.length);
      outputs.push(cues);
    }
    expect(outputs[0]).toEqual(outputs[1]);
  });

  const wordy = (overrides: Partial<Segment> = {}) => ({
    ...segment(0, longText),
    start_ms: 0,
    end_ms: lastWord.e,
    words: spoken,
    ...overrides,
  });

  it("emits several cues for one segment, numbered sequentially from 1", async () => {
    const text = await exportText(page([wordy()]), "srt");
    const cues = parseSubtitles(text, "srt");
    expect(cues.length).toBeGreaterThan(1);
    // SRT indexes must still run 1..n with no gap, now that they no longer
    // track segment_index.
    const indexes = text.match(/^\d+$/gm)?.map(Number);
    expect(indexes).toEqual(Array.from({ length: cues.length }, (_, i) => i + 1));
  });

  it("produces identical cue boundaries in SRT and VTT", async () => {
    const p = page([wordy()]);
    const srt = parseSubtitles(await exportText(p, "srt"), "srt");
    const vtt = parseSubtitles(await exportText(p, "vtt"), "vtt");
    // The two formats must never re-segment independently.
    expect(vtt).toEqual(srt);
  });

  it("loses no content relative to the segment text", async () => {
    const cues = parseSubtitles(await exportText(page([wordy()]), "srt"), "srt");
    expect(cues.map((cue) => cue.text).join(" ")).toBe(longText);
  });

  it("keeps cues monotonic and non-overlapping across segment boundaries", async () => {
    const second = {
      ...segment(1, longText),
      start_ms: lastWord.e + 500,
      end_ms: lastWord.e + 500 + lastWord.e,
      words: spoken.map((w) => ({ ...w, s: w.s + lastWord.e + 500, e: w.e + lastWord.e + 500 })),
    };
    const cues = parseSubtitles(await exportText(page([wordy(), second]), "srt"), "srt");
    for (let i = 1; i < cues.length; i += 1) {
      expect(cues[i]!.start).toBeGreaterThanOrEqual(cues[i - 1]!.end);
      expect(cues[i]!.end).toBeGreaterThan(cues[i]!.start);
    }
  });

  it("keeps a boundary word that spills into the next segment from overlapping it", async () => {
    // Whisper's segment and word timings come from different alignments: the
    // first segment's last word runs 300 ms past its end, into the second
    // segment, whose first cue is a single short word.
    const first = {
      ...segment(0, "First part ends."),
      start_ms: 0,
      end_ms: 2000,
      words: [
        { t: "First", s: 0, e: 600 },
        { t: "part", s: 650, e: 1200 },
        { t: "ends.", s: 1250, e: 2300 },
      ],
    };
    const second = {
      ...segment(1, "Yes."),
      start_ms: 2000,
      end_ms: 2200,
      words: [{ t: "Yes.", s: 2000, e: 2200 }],
    };
    const p = page([first, second]);
    const srt = parseSubtitles(await exportText(p, "srt"), "srt");
    expect(srt).toEqual([
      { start: 0, end: 2000, text: "First part ends." },
      { start: 2000, end: 2200, text: "Yes." },
    ]);
    expect(parseSubtitles(await exportText(p, "vtt"), "vtt")).toEqual(srt);
  });

  it("exports overlapping url caption segments exactly as before Phase 2B", async () => {
    // A url job stores caption cues verbatim, and caption cues overlap — one
    // here is nested entirely inside its predecessor. Neither carries words, so
    // both must take the legacy path untouched: not shifted, not rejected.
    const captions = [
      { ...segment(0, "rolling caption one"), start_ms: 0, end_ms: 5000 },
      { ...segment(1, "nested inside it"), start_ms: 1000, end_ms: 4000 },
      { ...segment(2, "overlapping the tail"), start_ms: 3500, end_ms: 7000 },
    ];
    const p = page(captions);
    expect(await exportText(p, "srt")).toBe(
      "1\n00:00:00,000 --> 00:00:05,000\nrolling caption one\n\n" +
        "2\n00:00:01,000 --> 00:00:04,000\nnested inside it\n\n" +
        "3\n00:00:03,500 --> 00:00:07,000\noverlapping the tail\n\n",
    );
    expect(await exportText(p, "vtt")).toBe(
      "WEBVTT\n\n" +
        "1\n00:00:00.000 --> 00:00:05.000\nrolling caption one\n\n" +
        "2\n00:00:01.000 --> 00:00:04.000\nnested inside it\n\n" +
        "3\n00:00:03.500 --> 00:00:07.000\noverlapping the tail\n\n",
    );
  });

  it("falls back to one cue per segment when a row has no words", async () => {
    const legacy = { ...segment(0, longText), start_ms: 0, end_ms: lastWord.e };
    const cues = parseSubtitles(await exportText(page([legacy]), "srt"), "srt");
    // Exactly today's behaviour for a pre-Phase-2B transcript.
    expect(cues).toEqual([{ start: 0, end: lastWord.e, text: longText }]);
  });

  it("falls back for an edited segment so the export shows the edited text", async () => {
    const edited = wordy({ text: "The user corrected this line.", is_edited: true });
    const cues = parseSubtitles(await exportText(page([edited]), "srt"), "srt");
    expect(cues).toHaveLength(1);
    expect(cues[0]?.text).toBe("The user corrected this line.");
  });

  it("leaves TXT byte-identical whether or not words are present", async () => {
    const withWords = await exportText(page([wordy()]), "txt");
    const withoutWords = await exportText(
      page([{ ...segment(0, longText), start_ms: 0, end_ms: lastWord.e }]),
      "txt",
    );
    expect(withWords).toBe(withoutWords);
    expect(withWords).toBe(`${longText}\n`);
  });

  it("keeps the JSON export on schema_version 1 and free of word data", async () => {
    const parsed = JSON.parse(await exportText(page([wordy()]), "json"));
    expect(parsed.schema_version).toBe(1);
    expect(Object.keys(parsed.segments[0]).sort()).toEqual([
      "created_at",
      "end_ms",
      "id",
      "is_edited",
      "segment_index",
      "speaker",
      "start_ms",
      "text",
      "updated_at",
      "version",
    ]);
    expect(JSON.stringify(parsed)).not.toContain('"words"');
  });

  it("formats hour and multi-hour cue timestamps correctly", async () => {
    const base = 3_600_000 + 2_000;
    const late = {
      ...segment(0, "Bir saat sonra konuşuyoruz burada."),
      start_ms: base,
      end_ms: base + 2400,
      words: "Bir saat sonra konuşuyoruz burada.".split(" ").map((t, i) => ({
        t,
        s: base + i * 480,
        e: base + i * 480 + 460,
      })),
    };
    const srt = await exportText(page([late]), "srt");
    expect(srt).toContain("01:00:02,000");
    expect(parseSubtitles(srt, "srt")[0]?.start).toBe(base);

    // 11 hours: still inside the 12-hour export ceiling.
    const veryLate = { ...late, start_ms: 39_600_000, end_ms: 39_602_400, words: undefined };
    expect(await exportText(page([veryLate]), "srt")).toContain("11:00:00,000");
  });

  it("preserves Turkish characters through the subtitle escape path", async () => {
    const turkish = "Çağrı İstanbul'da ğöşü karakterleri korunur burada tamam.";
    const words = turkish.split(" ").map((t, i) => ({ t, s: i * 400, e: i * 400 + 380 }));
    const seg = {
      ...segment(0, turkish),
      start_ms: 0,
      end_ms: words[words.length - 1]!.e,
      words,
    };
    const cues = parseSubtitles(await exportText(page([seg]), "srt"), "srt");
    expect(cues.map((cue) => cue.text).join(" ")).toBe(turkish);
  });

  it("still rejects a zero-duration legacy segment for subtitles only", async () => {
    // The pre-existing contract, re-asserted now that cues are built, not copied.
    const p = page([{ ...segment(), end_ms: 0 }]);
    await expect(exportText(p, "srt")).rejects.toThrow("srt_zero_duration");
    expect(await exportText(p, "txt")).toBe("Hello\n");
  });

  it("ignores malformed stored words and exports the legacy cue", async () => {
    const broken = wordy({ text: longText });
    const cues = parseSubtitles(
      await exportText(page([{ ...broken, words: [{ t: "x", s: "bad" }] }]), "srt"),
      "srt",
    );
    expect(cues).toHaveLength(1);
    expect(cues[0]?.text).toBe(longText);
  });

  it("reports how many segments were derived and how many ends were clamped", () => {
    const p = page([wordy()]);
    const formatter = new ExportFormatter("srt", p);
    formatter.header();
    formatter.segment(wordy());
    expect(formatter.stats.derivedSegments).toBe(1);
    expect(formatter.stats.cues).toBeGreaterThan(1);
    expect(formatter.stats.segments).toBe(1);
  });
});

describe("serialized autosave", () => {
  const success = (s: Segment, text: string) => ({
    ok: true as const,
    revision: "1",
    segment: { ...s, text, version: s.version + 1, is_edited: true },
  });
  it("debounce and blur flush", async () => {
    vi.useFakeTimers();
    const send = vi.fn(async (s: Segment, t: string) => success(s, t));
    const draft = new SegmentDraft(
      segment(),
      send,
      async (s) => s,
      () => {},
    );
    draft.change("First");
    await vi.advanceTimersByTimeAsync(749);
    expect(send).not.toHaveBeenCalled();
    await vi.advanceTimersByTimeAsync(1);
    expect(send).toHaveBeenCalledTimes(1);
    draft.change("Second");
    await draft.flush();
    expect(send).toHaveBeenCalledTimes(2);
    expect(draft.dirty).toBe(false);
    draft.dispose();
  });
  it("IME suppresses saves until composition ends", async () => {
    vi.useFakeTimers();
    const send = vi.fn(async (s: Segment, t: string) => success(s, t));
    const draft = new SegmentDraft(
      segment(),
      send,
      async (s) => s,
      () => {},
    );
    draft.composition(true);
    draft.change("日本語");
    await vi.advanceTimersByTimeAsync(1000);
    await draft.flush();
    expect(send).not.toHaveBeenCalled();
    draft.composition(false);
    await vi.advanceTimersByTimeAsync(750);
    expect(send).toHaveBeenCalledOnce();
    draft.dispose();
  });
  it("lost response reconciles saved text without replaying", async () => {
    const send = vi.fn(async () => {
      throw new Error("network");
    });
    const draft = new SegmentDraft(
      segment(),
      send,
      async (s) => ({ ...s, text: "New", version: 1 }),
      () => {},
    );
    draft.change("New");
    await draft.flush();
    expect(draft.state).toBe("failed");
    await draft.retry();
    expect(draft.state).toBe("saved");
    expect(send).toHaveBeenCalledOnce();
    draft.dispose();
  });
  it("conflicts preserve draft and explicit resolution uses current version", async () => {
    const current = { ...segment(), text: "Other tab", version: 2 };
    const draft = new SegmentDraft(
      segment(),
      async () => ({ ok: false, code: "conflict", revision: "2", segment: current }),
      async () => current,
      () => {},
    );
    draft.change("Mine");
    await draft.flush();
    expect(draft.state).toBe("conflict");
    expect(draft.draft).toBe("Mine");
    draft.resolve(true);
    expect(draft.saved.version).toBe(2);
    expect(draft.draft).toBe("Mine");
    draft.dispose();
  });
  it("late responses do not erase newer typing", async () => {
    let resolve!: (value: ReturnType<typeof success>) => void;
    const draft = new SegmentDraft(
      segment(),
      () =>
        new Promise((r) => {
          resolve = r;
        }),
      async (s) => s,
      () => {},
    );
    draft.change("First");
    const saving = draft.flush();
    draft.change("Second");
    expect(draft.state).toBe("saving");
    resolve(success(segment(), "First"));
    await saving;
    expect(draft.draft).toBe("Second");
    expect(draft.state).toBe("unsaved");
    draft.dispose();
  });
});
