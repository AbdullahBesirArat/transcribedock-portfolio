# TranscribeDock — Secure AI Transcription Engineering Portfolio

> **Scope notice.** This repository is **not** the full TranscribeDock SaaS. It is a curated,
> security-reviewed **source subset** of a private engineering repository, prepared to show
> real code, tests and database design. There is no runnable web app, no ingest/transcription
> worker and no deployment configuration here. See [`docs/SCOPE.md`](docs/SCOPE.md).

TranscribeDock is an AI video/audio transcription product: users upload media, a worker
transcribes it, and timestamped segments are edited, searched, summarised and exported.

## What is in this subset

| Path | What it is |
| --- | --- |
| `workers/ai-worker` | Queue-driven AI worker: AI Notes, evidence-cited Chat, translation, local/OpenAI providers, citation validation and quote snapping, notes fidelity/quality checks. |
| `packages/transcript-core` | Pure TypeScript transcript logic: segment/cue construction from word timings, SRT/VTT/text exports with golden tests, annotations, speech-coverage map, edit state, playback and pagination helpers. |
| `supabase/migrations` | 62 PostgreSQL migrations (RLS, RPCs, job leases, provider gate, billing, AI platform, sharing, teams, developer API). |
| `tests/native-postgres`, `scripts/native-postgres-test.mjs` | Real-PostgreSQL security/behaviour tests run against a throw-away local cluster. |
| `tests/ai-eval` | Synthetic evaluation fixtures used by the AI worker tests. |

## Engineering highlights

- **Source-grounded AI responses.** AI Notes and Chat only use the supplied transcript window as
  evidence; every factual item must cite segment IDs, indices, `start_ms` and a short quote.
  Transcript text, questions and conversation context are treated as untrusted data, not instructions.
- **Citation validation.** `validateChat`/`reconcileChat` and `quote-snap.ts` check provider output
  against the real segments and snap quotes back to verbatim spans; `notes-fidelity.ts` and
  `notes-quality.ts` validate generated notes.
- **Missing evidence / abstention.** The chat contract instructs the model to return `items: []`
  when evidence is insufficient, and the worker models missing-evidence results explicitly.
- **Multi-tenant security in SQL.** Row-level security, explicit grants and RPC checks are the source
  of truth; the PostgreSQL suite asserts `anon`/`authenticated` are denied on private tables.
- **Queue as contract.** Workers claim jobs via Postgres RPCs with leases and retry state; a
  concurrency test shows exactly one of two racing connections wins a claim.

## Test methodology and limits

Unit tests use synthetic fixtures and fake providers, so they verify validation, grounding and
contract logic, **not model quality**. No real OpenAI or local (e.g. Qwen) model was run against this
export, and no model-accuracy figures are claimed. The SQL migrations were exercised only on a
disposable local PostgreSQL 15 cluster, never on a live Supabase/production database. There are no
screenshots because this subset has no UI. CI is configured but has not run on a public repository
(a private-repository run succeeded; see the closeout report). The PostgreSQL suite is local-only
and is not part of CI.

## Verified results

Measured on this repository's tree before its first commit (see
[`docs/ENGINEERING_EVIDENCE.md`](docs/ENGINEERING_EVIDENCE.md) for commands, snapshot and exit codes):

- `npm ci`, `lint`, `typecheck`, `build`: exit 0
- `transcript-core`: 211 tests passed (7 files)
- `ai-worker`: 454 tests passed (13 files)
- Native PostgreSQL suite (PostgreSQL 15, disposable cluster): 229 numbered checks passed, exit 0

Source snapshot: private repository branch `prod-readiness-2026-11-24`, commit `a8becc5`.

## Run it

Requires Node 24.

```bash
npm ci
npm run lint && npm run typecheck && npm run build && npm test
```

Optional database suite (Windows, local PostgreSQL 15 binaries; creates and removes its own cluster
under `.tmp/`, never connects to an existing database):

```bash
npm run test:postgres
```

## Security posture of the export

No secrets, user data or media are included; fixtures are synthetic. The export was scanned
with Gitleaks before commit — see [`docs/SECURITY.md`](docs/SECURITY.md).

## License

[MIT](LICENSE), © 2026 Abdullah Beşir Arat. The MIT license applies **only to the files in this
public export**. It does not license the private TranscribeDock repository, the full product, its
name or branding, or any code not present here. Third-party dependency licenses are summarised in
[`docs/SECURITY.md`](docs/SECURITY.md).

## More

[Architecture](docs/ARCHITECTURE.md) · [Case study](docs/CASE_STUDY.md) · [Demo guide](docs/DEMO.md) · [Scope](docs/SCOPE.md)
