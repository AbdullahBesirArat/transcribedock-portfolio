import { normalizeText, type EditResult, type Segment } from "./contracts";
export type SaveState = "saved" | "unsaved" | "saving" | "conflict" | "failed";
type Answer = EditResult | { ok: false; code: string };
// One serialized editor; keeping state outside render closures prevents late saves erasing typing.
export class SegmentDraft {
  draft: string;
  state: SaveState = "saved";
  composing = false;
  conflict: Segment | null = null;
  private timer: ReturnType<typeof setTimeout> | undefined;
  private flight: Promise<void> | null = null;
  private disposed = false;
  constructor(
    public saved: Segment,
    private send: (s: Segment, text: string) => Promise<Answer>,
    private reconcile: (s: Segment) => Promise<Segment>,
    private notify: () => void,
  ) {
    this.draft = saved.text;
  }
  get dirty() {
    return (
      normalizeText(this.draft) !== this.saved.text ||
      this.state === "saving" ||
      this.state === "conflict" ||
      this.state === "failed"
    );
  }
  change(text: string) {
    this.draft = text;
    if (this.state !== "conflict" && this.state !== "failed" && this.state !== "saving")
      this.state = this.dirty ? "unsaved" : "saved";
    this.schedule();
    this.notify();
  }
  composition(value: boolean) {
    this.composing = value;
    this.schedule();
  }
  private schedule() {
    clearTimeout(this.timer);
    if (!this.disposed && !this.composing && this.state === "unsaved")
      this.timer = setTimeout(() => void this.flush(), 750);
  }
  async flush(): Promise<void> {
    clearTimeout(this.timer);
    if (this.flight) {
      await this.flight;
      return;
    }
    if (
      this.disposed ||
      this.composing ||
      this.state === "conflict" ||
      this.state === "failed" ||
      normalizeText(this.draft) === this.saved.text
    )
      return;
    const text = normalizeText(this.draft);
    const base = this.saved;
    this.state = "saving";
    this.notify();
    this.flight = (async () => {
      try {
        const answer = await this.send(base, text);
        if ("segment" in answer) {
          if (answer.ok) {
            this.saved = answer.segment;
            this.state = normalizeText(this.draft) === this.saved.text ? "saved" : "unsaved";
          } else {
            this.conflict = answer.segment;
            this.state = "conflict";
          }
        } else {
          this.state = "failed";
        }
      } catch {
        this.state = "failed";
      } finally {
        this.flight = null;
        if (!this.disposed) {
          this.notify();
          this.schedule();
        }
      }
    })();
    await this.flight;
  }
  async retry() {
    if (this.flight || this.composing) return;
    try {
      const current = await this.reconcile(this.saved);
      if (current.text === normalizeText(this.draft)) {
        this.saved = current;
        this.state = "saved";
      } else if (current.version !== this.saved.version) {
        this.conflict = current;
        this.state = "conflict";
      } else {
        this.state = "unsaved";
        await this.flush();
      }
    } catch {
      this.state = "failed";
    }
    this.notify();
  }
  resolve(useDraft: boolean) {
    if (!this.conflict) return;
    this.saved = this.conflict;
    this.conflict = null;
    if (!useDraft) this.draft = this.saved.text;
    this.state = useDraft && normalizeText(this.draft) !== this.saved.text ? "unsaved" : "saved";
    this.notify();
    this.schedule();
  }
  dispose() {
    this.disposed = true;
    clearTimeout(this.timer);
  }
  activate() {
    this.disposed = false;
    this.schedule();
  }
}
