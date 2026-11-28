import { describe, expect, it } from "vitest";

import {
  buildCues,
  CUE_RULES,
  cuesForSegment,
  parseStoredWords,
  wordsMatchSegmentText,
  type CanonicalWord,
  type SubtitleCue,
} from "./cues";

// Cue construction is the Phase 2B fix for a shipping defect: SRT and VTT used
// to emit one cue per provider segment, and provider segments are not cues.
//
// These assert BEHAVIOUR against the subtitle thresholds. The benchmark's
// aggregate percentages (59.6% / 84.4%) are research evidence and deliberately
// appear in no assertion here.

function word(startMs: number, endMs: number, text: string, speaker: string | null = null) {
  return { startMs, endMs, text, speaker };
}

// Evenly paced words, one per `stepMs`, from a sentence. Deterministic.
function speak(text: string, startMs = 0, stepMs = 300): CanonicalWord[] {
  return text.split(" ").map((token, index) => ({
    startMs: startMs + index * stepMs,
    endMs: startMs + index * stepMs + stepMs - 20,
    text: token,
    speaker: null,
  }));
}

const chars = (cue: SubtitleCue) => Array.from(cue.text).length;
const durationOf = (cue: SubtitleCue) => cue.endMs - cue.startMs;

// Every invariant that must hold for any cue list, applied to every case below.
function assertCueInvariants(cues: readonly SubtitleCue[], source: readonly CanonicalWord[]) {
  for (const cue of cues) {
    expect(cue.startMs).toBeGreaterThanOrEqual(0);
    expect(cue.endMs).toBeGreaterThan(cue.startMs);
    expect(cue.text.trim()).not.toBe("");
  }
  for (let i = 1; i < cues.length; i += 1) {
    const previous = cues[i - 1]!;
    const next = cues[i]!;
    expect(next.startMs).toBeGreaterThanOrEqual(previous.endMs);
  }
  // No word dropped, duplicated or reordered: the concatenation of all cue text
  // must be exactly the concatenation of the source words.
  expect(cues.map((cue) => cue.text).join(" ")).toBe(source.map((w) => w.text).join(" "));
}

describe("parseStoredWords", () => {
  it("decodes the compact stored shape", () => {
    expect(parseStoredWords([{ t: "Merhaba", s: 0, e: 320 }])).toEqual([
      { text: "Merhaba", startMs: 0, endMs: 320, speaker: null },
    ]);
  });

  it("carries an optional speaker through", () => {
    expect(parseStoredWords([{ t: "a", s: 0, e: 1, sp: "A" }])?.[0]?.speaker).toBe("A");
  });

  it.each([
    ["null", null],
    ["undefined", undefined],
    ["an empty array", []],
    ["a non-array", { t: "a", s: 0, e: 1 }],
    ["an unknown key", [{ t: "a", s: 0, e: 1, conf: 0.9 }]],
    ["a missing key", [{ t: "a", s: 0 }]],
    ["empty text", [{ t: "", s: 0, e: 1 }]],
    ["a fractional timestamp", [{ t: "a", s: 0.5, e: 1 }]],
    ["a negative timestamp", [{ t: "a", s: -1, e: 1 }]],
    ["end before start", [{ t: "a", s: 10, e: 5 }]],
    [
      "decreasing starts",
      [
        { t: "a", s: 100, e: 200 },
        { t: "b", s: 50, e: 150 },
      ],
    ],
  ])("returns null for %s, routing the segment to the legacy cue", (_label, raw) => {
    expect(parseStoredWords(raw)).toBeNull();
  });
});

describe("buildCues", () => {
  it("returns nothing for no words", () => {
    expect(buildCues([]).cues).toEqual([]);
  });

  it("emits a single cue for a short sentence", () => {
    const words = speak("This is one short line.");
    const { cues } = buildCues(words);
    expect(cues).toHaveLength(1);
    expect(cues[0]?.text).toBe("This is one short line.");
    assertCueInvariants(cues, words);
  });

  it("never exceeds the duration ceiling", () => {
    // 40 words at 400 ms each is 16 s of continuous speech with no punctuation.
    const words = Array.from({ length: 40 }, (_, i) => word(i * 400, i * 400 + 380, "alpha"));
    const { cues } = buildCues(words);
    expect(cues.length).toBeGreaterThan(1);
    for (const cue of cues) expect(durationOf(cue)).toBeLessThanOrEqual(CUE_RULES.maxDurationMs);
    assertCueInvariants(cues, words);
  });

  it("never exceeds the character ceiling, given normal-length words", () => {
    const words = speak(
      "one two three four five six seven eight nine ten eleven twelve thirteen fourteen",
    );
    const { cues } = buildCues(words);
    for (const cue of cues) expect(chars(cue)).toBeLessThanOrEqual(CUE_RULES.maxChars);
    assertCueInvariants(cues, words);
  });

  it("breaks at a sentence boundary rather than mid-thought", () => {
    const first = "This is a complete first sentence with real length.";
    const second = "And this is the second one, also substantial.";
    const words = [...speak(first, 0), ...speak(second, 4000)];
    const { cues } = buildCues(words);
    expect(cues).toHaveLength(2);
    expect(cues[0]?.text).toBe(first);
    expect(cues[1]?.text).toBe(second);
    assertCueInvariants(cues, words);
  });

  it("does not break after a very short sentence, which would flicker", () => {
    // "Yes." on its own would be a sub-second cue. The content guard holds it
    // with what follows, which is why a mis-detected boundary is cheap: the
    // worst case is a slightly long cue, never a two-word flash.
    const words = [...speak("Yes.", 0), ...speak("Let us continue from here.", 600)];
    const { cues } = buildCues(words);
    expect(cues).toHaveLength(1);
    expect(cues[0]?.text).toBe("Yes. Let us continue from here.");
  });

  it("breaks on a real pause so a cue never spans silence", () => {
    const words = [word(0, 400, "before"), word(0 + 400 + CUE_RULES.silenceBreakMs, 5000, "after")];
    const { cues } = buildCues(words);
    expect(cues).toHaveLength(2);
    expect(cues[0]?.endMs).toBe(400);
    assertCueInvariants(cues, words);
  });

  it("does not break on a pause shorter than the threshold", () => {
    const words = [word(0, 400, "before"), word(400 + CUE_RULES.silenceBreakMs - 50, 900, "after")];
    expect(buildCues(words).cues).toHaveLength(1);
  });

  it("never mixes two speakers in one cue", () => {
    const words = [
      word(0, 400, "Hello", "A"),
      word(400, 800, "there", "A"),
      // No pause at all: the speaker change alone must break the cue.
      word(800, 1200, "Hi", "B"),
      word(1200, 1600, "back", "B"),
    ];
    const { cues } = buildCues(words);
    expect(cues).toHaveLength(2);
    expect(cues[0]).toMatchObject({ text: "Hello there", speaker: "A" });
    expect(cues[1]).toMatchObject({ text: "Hi back", speaker: "B" });
    assertCueInvariants(cues, words);
  });

  it("breaks on a speaker change that also has a pause", () => {
    const words = [word(0, 400, "Ready", "A"), word(2000, 2400, "Yes", "B")];
    const { cues } = buildCues(words);
    expect(cues).toHaveLength(2);
    assertCueInvariants(cues, words);
  });

  it("emits an over-budget single token rather than splitting or dropping it", () => {
    const url = `https://example.com/${"a".repeat(120)}`;
    const words = [word(0, 500, "See"), word(500, 3000, url)];
    const { cues } = buildCues(words);
    // Content wins over the character budget; the token is never cut.
    expect(cues.some((cue) => cue.text.includes(url))).toBe(true);
    assertCueInvariants(cues, words);
  });

  it("keeps an email address intact", () => {
    const words = [word(0, 400, "Mail"), word(400, 900, "hello@transcribedock.com")];
    const { cues } = buildCues(words);
    expect(cues.map((c) => c.text).join(" ")).toContain("hello@transcribedock.com");
    assertCueInvariants(cues, words);
  });

  it("handles text with no punctuation at all", () => {
    const words = speak("one two three four five six seven eight nine ten eleven twelve");
    const { cues } = buildCues(words);
    for (const cue of cues) {
      expect(durationOf(cue)).toBeLessThanOrEqual(CUE_RULES.maxDurationMs);
      expect(chars(cue)).toBeLessThanOrEqual(CUE_RULES.maxChars);
    }
    assertCueInvariants(cues, words);
  });

  it("keeps a zero-duration word's content", () => {
    const words = [word(0, 400, "kept"), word(400, 400, "zero"), word(500, 900, "end")];
    const { cues } = buildCues(words);
    expect(cues.map((c) => c.text).join(" ")).toBe("kept zero end");
    assertCueInvariants(cues, words);
  });

  it("clamps a cue end rather than moving an overlapping word", () => {
    // Two sentences whose word timings overlap across the boundary.
    const words = [
      word(0, 1200, "First."),
      word(900, 1500, "Second"),
      word(1500, 2000, "sentence."),
    ];
    const { cues, clampedEnds } = buildCues(words);
    // The source overlap is reported, not hidden.
    if (cues.length > 1) {
      expect(clampedEnds).toBeGreaterThan(0);
      assertCueInvariants(cues, words);
    }
    // Whatever the split, the words themselves were never retimed.
    expect(cues.map((c) => c.text).join(" ")).toBe("First. Second sentence.");
  });

  it("keeps a short final cue short instead of padding it", () => {
    const words = [...speak("A full first sentence here.", 0), word(3000, 3200, "Yes.")];
    const { cues } = buildCues(words);
    const last = cues[cues.length - 1]!;
    // Below the preferred minimum, and deliberately not stretched: padding
    // would invent timing.
    expect(durationOf(last)).toBeLessThan(CUE_RULES.preferredMinMs);
    assertCueInvariants(cues, words);
  });

  it("preserves repeated words", () => {
    const words = [word(0, 300, "aynı"), word(300, 600, "aynı"), word(600, 900, "aynı")];
    expect(
      buildCues(words)
        .cues.map((c) => c.text)
        .join(" "),
    ).toBe("aynı aynı aynı");
  });

  describe("punctuation that is not a sentence end", () => {
    it.each([
      ["an English abbreviation", "Dr."],
      ["a Turkish abbreviation", "vb."],
      ["an academic title", "Prof."],
      ["an ordinal", "1."],
      ["a decimal", "3.14"],
      ["an initial", "A."],
    ])("does not break after %s on its own", (_label, token) => {
      const words = [word(0, 300, token), word(300, 600, "devam"), word(600, 900, "ediyor.")];
      const { cues } = buildCues(words);
      expect(cues).toHaveLength(1);
      expect(cues[0]?.text).toBe(`${token} devam ediyor.`);
    });
  });

  describe("Turkish and Unicode", () => {
    it("preserves every Turkish character and never folds case", () => {
      const words = speak("Çağrı İstanbul'da ğöşü ıİ karakterleri korunur.");
      const { cues } = buildCues(words);
      const text = cues.map((c) => c.text).join(" ");
      expect(text).toBe("Çağrı İstanbul'da ğöşü ıİ karakterleri korunur.");
      for (const character of ["ç", "ğ", "ı", "İ", "ö", "ş", "ü", "Ç"]) {
        expect(text.includes(character) || text.includes(character.toUpperCase())).toBe(true);
      }
    });

    it("does not break at a Turkish suffix apostrophe", () => {
      const words = [word(0, 300, "Ankara'ya"), word(300, 600, "gidiyorum.")];
      expect(buildCues(words).cues).toHaveLength(1);
    });

    it("keeps mixed Turkish and English technical names intact", () => {
      const words = speak("Mert Çakır uses Descript and Premiere daily.");
      const text = buildCues(words)
        .cues.map((c) => c.text)
        .join(" ");
      expect(text).toContain("Mert Çakır");
      expect(text).toContain("Descript");
      expect(text).toContain("Premiere");
    });

    it("counts code points, so an emoji does not inflate the budget", () => {
      const words = Array.from({ length: 12 }, (_, i) => word(i * 200, i * 200 + 180, "🎬🎬🎬"));
      const { cues } = buildCues(words);
      for (const cue of cues) expect(chars(cue)).toBeLessThanOrEqual(CUE_RULES.maxChars);
    });

    it("never splits inside a token carrying combining marks", () => {
      const combining = "é̂̃";
      const words = [word(0, 300, combining), word(300, 600, "son.")];
      const text = buildCues(words)
        .cues.map((c) => c.text)
        .join(" ");
      expect(text).toContain(combining);
    });
  });

  it("is deterministic", () => {
    const words = speak("Determinism matters because exports must be reproducible every time.");
    expect(buildCues(words)).toEqual(buildCues(words));
  });

  describe("very fast speech", () => {
    it("keeps every word rather than deleting content to hit a reading speed", () => {
      // ~33 characters per second: faster than any readability guideline
      // allows. No segmentation can fix that, and dropping words would be worse.
      const words = Array.from({ length: 30 }, (_, i) => word(i * 150, i * 150 + 140, "rapidfire"));
      const { cues } = buildCues(words);
      assertCueInvariants(cues, words);
      expect(cues.flatMap((c) => c.text.split(" "))).toHaveLength(30);
    });
  });
});

describe("wordsMatchSegmentText", () => {
  it("matches when the reconstruction differs only in whitespace", () => {
    const words = [word(0, 1, "Hello"), word(1, 2, ","), word(2, 3, "world.")];
    expect(wordsMatchSegmentText(words, "Hello, world.")).toBe(true);
  });

  it("rejects a content difference, which is how an edit is detected", () => {
    const words = [word(0, 1, "Hello"), word(1, 2, "world.")];
    expect(wordsMatchSegmentText(words, "Goodbye world.")).toBe(false);
  });

  it("does not fold case, so Turkish dotted and dotless i stay distinct", () => {
    const words = [word(0, 1, "İstanbul")];
    expect(wordsMatchSegmentText(words, "istanbul")).toBe(false);
    expect(wordsMatchSegmentText(words, "İstanbul")).toBe(true);
  });
});

describe("cuesForSegment", () => {
  const base = {
    text: "This is one short line.",
    is_edited: false,
    start_ms: 0,
    end_ms: 2000,
    speaker: null,
  };
  const storedWords = speak("This is one short line.").map((w) => ({
    t: w.text,
    s: w.startMs,
    e: w.endMs,
  }));

  it("derives cues from words when they are trustworthy", () => {
    const result = cuesForSegment({ ...base, words: storedWords });
    expect(result.derived).toBe(true);
  });

  it("falls back to the legacy cue when there are no words", () => {
    const result = cuesForSegment({ ...base, words: null });
    expect(result.derived).toBe(false);
    expect(result.cues).toEqual([{ startMs: 0, endMs: 2000, text: base.text, speaker: null }]);
  });

  it("falls back when the words key is absent entirely, as on a legacy row", () => {
    // Not `words: undefined` — the key is genuinely missing, which is the shape
    // a pre-Phase-2B row produces.
    expect(cuesForSegment({ ...base }).derived).toBe(false);
  });

  it("falls back for an edited segment, so an export never shows pre-edit text", () => {
    const result = cuesForSegment({
      ...base,
      text: "This is the corrected line.",
      is_edited: true,
      words: storedWords,
    });
    expect(result.derived).toBe(false);
    expect(result.cues[0]?.text).toBe("This is the corrected line.");
  });

  it("falls back when stored words disagree with the segment text", () => {
    // Belt and braces with is_edited: catches provider inconsistency too.
    const result = cuesForSegment({
      ...base,
      text: "Totally different text here.",
      words: storedWords,
    });
    expect(result.derived).toBe(false);
    expect(result.cues[0]?.text).toBe("Totally different text here.");
  });

  it("falls back when the stored words are malformed", () => {
    expect(cuesForSegment({ ...base, words: [{ t: "x", s: "nope" }] }).derived).toBe(false);
  });

  // Words are grouped into segments by text, and whisper times words and
  // segments with different alignments, so a boundary word can sit outside its
  // segment's own interval.
  it("narrows a cue that spills past the segment window back inside it", () => {
    const spilling = [
      { t: "Early", s: 0, e: 400 },
      { t: "start", s: 450, e: 900 },
      { t: "late", s: 950, e: 1400 },
      { t: "end.", s: 1450, e: 2600 },
    ];
    const result = cuesForSegment({
      ...base,
      text: "Early start late end.",
      start_ms: 200,
      end_ms: 2000,
      words: spilling,
    });
    expect(result.derived).toBe(true);
    expect(result.cues[0]?.startMs).toBe(200);
    expect(result.cues.at(-1)?.endMs).toBe(2000);
    expect(result.clampedEnds).toBeGreaterThan(0);
    for (const cue of result.cues) {
      expect(cue.startMs).toBeGreaterThanOrEqual(200);
      expect(cue.endMs).toBeLessThanOrEqual(2000);
    }
  });

  it("falls back when a cue would lie entirely outside the segment window", () => {
    // A long pause splits the trailing word into its own cue, which starts
    // after the segment has ended: narrowing would leave nothing to show.
    const outside = [
      { t: "Inside", s: 0, e: 500 },
      { t: "the", s: 550, e: 800 },
      { t: "window", s: 850, e: 1500 },
      { t: "outside.", s: 3000, e: 3400 },
    ];
    const result = cuesForSegment({
      ...base,
      text: "Inside the window outside.",
      words: outside,
    });
    expect(result.derived).toBe(false);
    expect(result.cues).toEqual([
      { startMs: 0, endMs: 2000, text: "Inside the window outside.", speaker: null },
    ]);
  });
});

// The Phase 2A defect, as a deterministic fixture.
//
// A single provider segment that is a legitimate transcript and a bad subtitle:
// one long run of speech with internal sentence boundaries. Native segmentation
// emits it as one cue; word timings allow several readable ones.
describe("regression: provider-native segmentation versus word-derived cues", () => {
  const sentences = [
    "Let's talk about the part of content planning nobody mentions.",
    "Everyone wants to know which topics perform well.",
    "Almost nobody asks where the raw material actually comes from.",
    "That is the whole trick, and it is not clever.",
  ];
  const text = sentences.join(" ");
  // ~380 ms per word: ordinary speaking pace, no pauses long enough to break.
  const words = speak(text, 0, 380);
  const segment = {
    text,
    is_edited: false,
    start_ms: 0,
    end_ms: words[words.length - 1]!.endMs,
    speaker: null,
  };

  it("native segmentation violates the subtitle thresholds", () => {
    const legacy = cuesForSegment({ ...segment, words: null });
    expect(legacy.derived).toBe(false);
    expect(legacy.cues).toHaveLength(1);

    const cue = legacy.cues[0]!;
    // Both ceilings breached by a wide margin: this is the shipped defect.
    expect(durationOf(cue)).toBeGreaterThan(CUE_RULES.maxDurationMs);
    expect(chars(cue)).toBeGreaterThan(CUE_RULES.maxChars);
  });

  it("word-derived cues satisfy them, on the same audio and the same text", () => {
    const stored = words.map((w) => ({ t: w.text, s: w.startMs, e: w.endMs }));
    const derived = cuesForSegment({ ...segment, words: stored });

    expect(derived.derived).toBe(true);
    expect(derived.cues.length).toBeGreaterThan(1);
    for (const cue of derived.cues) {
      expect(durationOf(cue)).toBeLessThanOrEqual(CUE_RULES.maxDurationMs);
      expect(chars(cue)).toBeLessThanOrEqual(CUE_RULES.maxChars);
    }
    // And not one word was lost, duplicated or reordered to achieve it.
    assertCueInvariants(derived.cues, words);
  });

  it("improves usability without changing a single character of content", () => {
    const stored = words.map((w) => ({ t: w.text, s: w.startMs, e: w.endMs }));
    const legacy = cuesForSegment({ ...segment, words: null });
    const derived = cuesForSegment({ ...segment, words: stored });

    const joined = (cues: readonly SubtitleCue[]) => cues.map((c) => c.text).join(" ");
    expect(joined(derived.cues)).toBe(joined(legacy.cues));

    const usable = (cues: readonly SubtitleCue[]) =>
      cues.filter(
        (cue) => durationOf(cue) <= CUE_RULES.maxDurationMs && chars(cue) <= CUE_RULES.maxChars,
      ).length / cues.length;
    expect(usable(legacy.cues)).toBe(0);
    expect(usable(derived.cues)).toBe(1);
  });
});
