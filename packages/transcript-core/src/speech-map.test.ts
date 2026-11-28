import { describe, expect, it } from "vitest";

import { TimingIndex } from "./playback";
import { segmentBand, speechCoverage } from "./speech-map";

function index(rows: [number, number][]) {
  const timing = new TimingIndex(rows.length);
  const timed = rows.map(([start_ms, end_ms], segment_index) => ({
    segment_index,
    start_ms,
    end_ms,
  }));
  // Same 1,000-row pages the timing endpoint serves.
  for (let from = 0; from < timed.length; from += 1000)
    timing.append(timed.slice(from, from + 1000));
  return timing;
}

describe("speechCoverage", () => {
  it("measures the fraction of each slice covered by speech", () => {
    const coverage = speechCoverage(
      index([
        [0, 1000],
        [2500, 3000],
      ]),
      4000,
      4,
    );
    expect(Array.from(coverage)).toEqual([1, 0, 0.5, 0]);
  });

  it("spreads one long segment across every slice it touches", () => {
    const coverage = speechCoverage(index([[500, 3500]]), 4000, 4);
    expect(Array.from(coverage)).toEqual([0.5, 1, 1, 0.5]);
  });

  it("ignores zero-length segments and clamps to the media duration", () => {
    // 3000–9000 against a 4000ms file: only 3000–4000 is inside the last slice.
    const coverage = speechCoverage(
      index([
        [100, 100],
        [3000, 9000],
      ]),
      4000,
      2,
    );
    expect(Array.from(coverage)).toEqual([0, 0.5]);
  });

  it("returns an empty map for nonsense input instead of throwing", () => {
    expect(speechCoverage(index([[0, 10]]), 0, 10)).toHaveLength(10);
    expect(Array.from(speechCoverage(index([[0, 10]]), 0, 10)).every((v) => v === 0)).toBe(true);
    expect(speechCoverage(index([]), 1000, 0)).toHaveLength(0);
  });

  // No wall-clock assertion: a timing bound is a flaky test on a slow runner.
  // This checks the 100,000-segment ceiling is handled and summed correctly.
  it("handles the 100,000-segment ceiling", () => {
    const rows: [number, number][] = Array.from({ length: 100000 }, (_, i) => [
      i * 400,
      i * 400 + 300,
    ]);
    const coverage = speechCoverage(index(rows), 40_000_000, 1200);
    expect(coverage).toHaveLength(1200);
    for (const level of coverage) expect(level).toBeCloseTo(0.75, 2);
  });

  it("draws a sparse recording as mostly silence", () => {
    const coverage = speechCoverage(index([[59_000, 60_000]]), 3_600_000, 60);
    expect(coverage[0]).toBeCloseTo(1 / 60, 5);
    expect(Array.from(coverage.slice(1)).every((level) => level === 0)).toBe(true);
  });

  it("ignores a segment that starts after the media ends", () => {
    const coverage = speechCoverage(index([[5000, 6000]]), 4000, 4);
    expect(Array.from(coverage)).toEqual([0, 0, 0, 0]);
  });
});

describe("segmentBand", () => {
  it("places a segment as a percentage of the duration", () => {
    expect(segmentBand({ start: 1000, end: 2000 }, 10_000)).toEqual({ left: 10, width: 10 });
  });

  it("clamps a segment that overruns the media to the end of the timeline", () => {
    expect(segmentBand({ start: 9000, end: 15_000 }, 10_000)).toEqual({ left: 90, width: 10 });
  });

  it("keeps a very short segment visible without leaving the timeline", () => {
    expect(segmentBand({ start: 0, end: 1 }, 3_600_000)).toEqual({ left: 0, width: 0.4 });
    const tail = segmentBand({ start: 9999, end: 10_000 }, 10_000)!;
    expect(tail.left + tail.width).toBeLessThanOrEqual(100);
  });

  it("draws nothing without a segment, a duration, or a segment on the timeline", () => {
    expect(segmentBand(null, 10_000)).toBeNull();
    expect(segmentBand({ start: 0, end: 1000 }, 0)).toBeNull();
    expect(segmentBand({ start: 12_000, end: 13_000 }, 10_000)).toBeNull();
  });
});

describe("TimingIndex lookups for the transport", () => {
  const timing = index([
    [1000, 2000],
    [2000, 2000],
    [3000, 5000],
    [6000, 7000],
  ]);

  it("counts only segments that exist on the timeline", () => {
    expect(timing.timed).toBe(3);
  });

  it("finds a segment's bounds by segment_index", () => {
    expect(timing.bounds(0)).toEqual({ start: 1000, end: 2000 });
    expect(timing.bounds(2)).toEqual({ start: 3000, end: 5000 });
    expect(timing.bounds(1)).toBeNull(); // zero length
    expect(timing.bounds(9)).toBeNull();
  });

  it("steps to the next and previous segment start", () => {
    expect(timing.neighbourStart(0, 1)).toBe(1000);
    expect(timing.neighbourStart(3500, 1)).toBe(6000);
    expect(timing.neighbourStart(6500, 1)).toBeNull();
    expect(timing.neighbourStart(4500, -1)).toBe(3000);
    // Within a second of a start, "previous" walks back past it.
    expect(timing.neighbourStart(3200, -1)).toBe(1000);
    expect(timing.neighbourStart(500, -1)).toBe(1000);
  });

  it("has nothing to step to on a transcript with no timed segments", () => {
    const empty = index([]);
    expect(empty.timed).toBe(0);
    expect(empty.neighbourStart(0, 1)).toBeNull();
    expect(empty.neighbourStart(0, -1)).toBeNull();
    expect(empty.bounds(0)).toBeNull();
  });

  it("handles a single-segment transcript", () => {
    const one = index([[2000, 5000]]);
    expect(one.active(3, false)).toBe(0);
    expect(one.active(6, false)).toBeNull();
    expect(one.neighbourStart(0, 1)).toBe(2000);
    expect(one.neighbourStart(3000, 1)).toBeNull();
  });
});
