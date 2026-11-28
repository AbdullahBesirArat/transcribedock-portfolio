import type { z } from "zod";
import type { timingSchema } from "./contracts";
import { assertPage } from "./pagination";

// Fixed-capacity typed arrays. No retained rich timing rows or per-frame allocations.
export class TimingIndex {
  readonly indexes: Uint32Array;
  readonly starts: Uint32Array;
  readonly ends: Uint32Array;
  loaded = 0;
  private positive = 0;
  constructor(readonly total: number) {
    if (!Number.isInteger(total) || total < 0 || total > 100000) throw new Error("invalid_count");
    this.indexes = new Uint32Array(total);
    this.starts = new Uint32Array(total);
    this.ends = new Uint32Array(total);
  }
  get byteLength() {
    return this.indexes.byteLength + this.starts.byteLength + this.ends.byteLength;
  }
  append(rows: readonly z.infer<typeof timingSchema>[]) {
    assertPage(
      this.loaded,
      Math.min(1000, this.total - this.loaded),
      this.total,
      rows.map((r) => r.segment_index),
    );
    for (const row of rows) {
      if (row.end_ms < row.start_ms || row.end_ms > 43200000) throw new Error("invalid_timing");
      if (row.end_ms > row.start_ms) {
        if (this.positive && row.start_ms < this.ends[this.positive - 1]!)
          throw new Error("invalid_timing");
        this.indexes[this.positive] = row.segment_index;
        this.starts[this.positive] = row.start_ms;
        this.ends[this.positive] = row.end_ms;
        this.positive++;
      }
      this.loaded++;
    }
  }
  active(seconds: number, ended = false): number | null {
    if (ended || !Number.isFinite(seconds) || seconds < 0) return null;
    const ms = Math.floor(seconds * 1000);
    let low = 0,
      high = this.positive;
    while (low < high) {
      const mid = (low + high) >>> 1;
      if (this.starts[mid]! <= ms) low = mid + 1;
      else high = mid;
    }
    const position = low - 1;
    return position >= 0 && ms < this.ends[position]! ? this.indexes[position]! : null;
  }
  /** Segments with a positive duration — the ones that exist on the timeline. */
  get timed() {
    return this.positive;
  }
  /** Start/end of a timed segment, by segment_index. Null for zero-length or unknown. */
  bounds(segmentIndex: number): { start: number; end: number } | null {
    let low = 0,
      high = this.positive;
    while (low < high) {
      const mid = (low + high) >>> 1;
      if (this.indexes[mid]! < segmentIndex) low = mid + 1;
      else high = mid;
    }
    return low < this.positive && this.indexes[low] === segmentIndex
      ? { start: this.starts[low]!, end: this.ends[low]! }
      : null;
  }
  /**
   * Start of the next segment after `ms`, or of the previous one, for
   * segment-by-segment navigation. "Previous" skips the segment that began in
   * the last second, so pressing it twice walks back rather than sticking.
   */
  neighbourStart(ms: number, direction: 1 | -1): number | null {
    if (!this.positive) return null;
    let low = 0,
      high = this.positive;
    const pivot = direction === 1 ? ms : ms - 1000;
    while (low < high) {
      const mid = (low + high) >>> 1;
      if (this.starts[mid]! <= pivot) low = mid + 1;
      else high = mid;
    }
    if (direction === 1) return low < this.positive ? this.starts[low]! : null;
    return low > 0 ? this.starts[low - 1]! : this.starts[0]!;
  }
}
export const SIGNED_URL_SECONDS = 300;
export function needsMediaRefresh(expiresAt: number, now = Date.now()) {
  return expiresAt - now <= 60000;
}
