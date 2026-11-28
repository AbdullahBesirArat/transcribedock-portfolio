# Case study: grounding AI over transcripts

**Problem.** A transcription product that adds AI notes and chat must not invent content. Small
(including local) models paraphrase quotes, change punctuation, and answer from whichever source
they read first.

**Approach in this code**
1. Every note/answer cites segments; citations are validated against the transcript.
2. `quote-snap.ts` returns the exact source span when a model's quote differs only by approved
   typographic changes, so stored evidence stays a verbatim substring.
3. `order-check.ts` detects answers whose content depends on source order (advisory).
4. Notes pass fidelity and quality checks; Turkish-specific cases are in `tests/ai-eval/tr`.
5. Authorization and quotas live in the database (RLS + RPCs) and are tested on real PostgreSQL.

**Evidence.** 454 worker tests, 211 core tests and 229 database checks pass on this subset
(see `ENGINEERING_EVIDENCE.md`). **Limits:** tests use fixtures and fakes; no live model quality
claim is made, and the full product (UI, media worker, deployment) is not in this repository.
