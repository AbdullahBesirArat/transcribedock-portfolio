# Architecture (as represented in this subset)

Design invariants of the full product that this code follows:

- **The queue is the contract.** The web app enqueues; workers claim jobs through Postgres RPCs
  (leases, heartbeats, retry state, execution records). State transitions are the only channel.
- **Media never blocks HTTP.** Heavy work runs in workers, not request handlers.
- **Server-authoritative security.** Row-level security and explicit grants in SQL are the source
  of truth; the native PostgreSQL tests assert `anon`/`authenticated` are denied on private tables
  (SQLSTATE 42501).
- **Segment-based transcripts.** Ordered segments (`start_ms`, `end_ms`, `text`, `speaker?`,
  `segment_index`), never a single text blob.
- **Provider independence.** AI generation sits behind a provider interface
  (`provider.ts`, with `openai-provider.ts` and `local-provider.ts` implementations).

## AI worker (`workers/ai-worker`)

`main.ts` → `startup.ts` → `runner.ts` poll and process AI jobs. `notes.ts`/`generation.ts` produce
structured notes; `chat.ts` answers questions over a transcript with citations; `translation.ts`
translates segments. Grounding checks: `quote-snap.ts` snaps a model's quote back to a verbatim
span of the cited segment, `notes-fidelity.ts`/`notes-quality.ts` validate outputs, and
`order-check.ts` flags answers whose result depends on source order.

## Transcript core (`packages/transcript-core`)

Pure, synchronous functions with no I/O: cue construction from word timings (`cues.ts`),
streaming SRT/VTT/text exports (`exports.ts`) pinned by golden tests, annotation grouping,
speech-coverage mapping, editor state and playback helpers.

## Database (`supabase/migrations`)

62 forward-only migrations covering profiles, jobs and leases, media-access policies, transcripts
and revisions, annotations, AI platform tables, sharing, teams, developer API, quotas and billing
ledger tables. `tests/native-postgres` applies the whole chain to a fresh PostgreSQL cluster and
checks privileges, RPC behaviour and concurrency (e.g. two connections racing for one job claim:
exactly one wins).
