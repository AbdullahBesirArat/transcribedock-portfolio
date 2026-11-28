// Speech coverage for the speech map: how much of each slice of the recording
// is covered by a transcript segment. It is drawn from segment timings only —
// not amplitude — so it shows where speech was transcribed and where the
// recording is silent, and it cannot claim anything the data does not hold.

export type TimedSegments = {
  readonly timed: number;
  readonly starts: ArrayLike<number>;
  readonly ends: ArrayLike<number>;
};

/**
 * Fraction (0–1) of each of `bins` equal slices of `[0, durationMs)` covered
 * by a segment. O(segments + bins); overlapping segments are clamped to 1.
 */
export function speechCoverage(
  segments: TimedSegments,
  durationMs: number,
  bins: number,
): Float32Array {
  const out = new Float32Array(Math.max(0, Math.floor(bins)));
  if (!out.length || !(durationMs > 0)) return out;
  const width = durationMs / out.length;
  for (let i = 0; i < segments.timed; i++) {
    const start = Math.max(0, segments.starts[i]!);
    const end = Math.min(durationMs, segments.ends[i]!);
    if (end <= start) continue;
    const first = Math.floor(start / width);
    const last = Math.min(out.length - 1, Math.floor((end - 1e-9) / width));
    for (let bin = first; bin <= last; bin++) {
      const binStart = bin * width;
      const overlap = Math.min(end, binStart + width) - Math.max(start, binStart);
      out[bin] = Math.min(1, out[bin]! + overlap / width);
    }
  }
  return out;
}

/**
 * Position of the active segment's band on the map, in percent of the media
 * duration, clamped to the timeline so a segment that overruns the probed
 * duration can never draw outside the control. Null when there is nothing
 * honest to draw.
 */
export function segmentBand(
  bounds: { start: number; end: number } | null,
  durationMs: number,
): { left: number; width: number } | null {
  if (!bounds || !(durationMs > 0)) return null;
  const start = Math.min(durationMs, Math.max(0, bounds.start));
  const end = Math.min(durationMs, Math.max(start, bounds.end));
  if (start >= durationMs) return null;
  const left = (start / durationMs) * 100;
  // A minimum width keeps very short segments visible on long recordings.
  const width = Math.min(100 - left, Math.max(0.4, ((end - start) / durationMs) * 100));
  return { left, width };
}
