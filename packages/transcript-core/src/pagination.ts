import type { Segment } from "./contracts";
export const TEXT_PAGE_SIZE = 100;
export const TIMING_PAGE_SIZE = 1000;
export function assertPage(from: number, count: number, total: number, indexes: readonly number[]) {
  if (
    indexes.length !== Math.min(count, Math.max(0, total - from)) ||
    indexes.some((n, i) => n !== from + i)
  ) {
    throw new Error("incomplete_page");
  }
}
export class TextPages {
  private pages = new Map<number, Segment[]>();
  get size() {
    return this.pages.size;
  }
  get(from: number) {
    return this.pages.get(from);
  }
  put(from: number, segments: Segment[]) {
    this.pages.delete(from);
    this.pages.set(from, segments);
    while (this.pages.size > 3) this.pages.delete(this.pages.keys().next().value!);
  }
  clear() {
    this.pages.clear();
  }
}
