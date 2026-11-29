# Security and publication review

## Secret scanning
- **Source history** (private repo, 387 commits, Gitleaks 8.30.1): 11 findings, all in files
  that are **not** part of this export (billing client/environment tests, logger test, a TLS
  test fixture, an Apify test harness, one planning document). They are test-fixture shaped
  but were not individually proven synthetic; they stay excluded and the source owner should
  review them before ever publishing that repo.
- **This export** (`gitleaks dir` and `gitleaks git` on the initial commit): see the closeout
  report for the final run; first run before commit: 0 leaks.

## Data
`tests/ai-eval` and the worker tests use synthetic transcripts. A pattern scan for emails, URLs,
JWT/`sk-` tokens and 11-digit IDs in the fixtures found none. `supabase/config.toml` holds only
local-dev defaults and `env(...)` references.

## Security properties the tests check
RLS/grant denials for `anon` and `authenticated` on private tables, Paddle
review/adjustment tables, media access rate limiting and provider-gate privileges
(`tests/native-postgres`). These run on a real PostgreSQL 15 cluster, not on mocks.

## Dependency licenses (from `package-lock.json`)
MIT, ISC, BSD-2/3, Apache-2.0, BlueOak-1.0.0, 0BSD, plus `argparse` (Python-2.0) and
`lightningcss` (MPL-2.0, dev-only transitive of vitest tooling, not bundled or modified).
No GPL/AGPL found.

## Project license
MIT (see `LICENSE`), © 2026 Abdullah Beşir Arat. The grant applies only to the files in this public
export. The private source repository has no root LICENSE and is not licensed by this file.

**CI hygiene.** The workflow uses read-only `contents: read` token permissions, needs no secrets,
contacts no external service or database, and ends with `npm audit --audit-level=high` (0
vulnerabilities locally). The PostgreSQL suite targets local PostgreSQL 15 and is not run in CI;
the source project targets PostgreSQL 17.
