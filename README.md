# TranscribeDock — Engineering Portfolio Subset

> **Scope notice.** This repository is **not** the full TranscribeDock SaaS. It is a curated,
> security-reviewed **source subset** of a private engineering repository, published to show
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
