# Engineering evidence

**Tested tree:** this repository's working tree before the initial commit (the initial commit
contains exactly these files; its SHA is recorded in the closeout report). **Source:** private
repository branch `prod-readiness-2026-11-24`, commit `a8becc5`.
**Environment:** Windows 11, Node 24.13.0, vitest 5.1.2, PostgreSQL 15 binaries.

| Check | Command | Exit | Result |
| --- | --- | --- | --- |
| Install | `npm ci --ignore-scripts` | 0 | 155 packages |
| Lint | `npm run lint` | 0 | both workspaces clean |
| Typecheck | `npm run typecheck` | 0 | both workspaces clean |
| Build | `npm run build` | 0 | ai-worker compiled |
| transcript-core tests | `npm test` | 0 | 7 files, 211 tests passed |
| ai-worker tests | `npm test` | 0 | 13 files, 454 tests passed |
| Native PostgreSQL | `npm run test:postgres` | 0 | 229 numbered checks passed, 0 failed |

Counts are for this subset only; they are not the private repository's full suite. The PostgreSQL
run uses a loopback-only disposable cluster created under `.tmp/` and torn down by the runner.
Gitleaks results: see `docs/SECURITY.md`.
