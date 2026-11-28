# Demo guide

There is no UI in this subset, so there are **no screenshots** (status: BLOCKED — a real
application screenshot needs the private web app, which is not exported).

What a reviewer can do in five minutes:

```bash
npm ci
npm test                      # 211 + 454 tests
npm run test:postgres         # optional, Windows + PostgreSQL 15 binaries
```

Suggested reading order: `workers/ai-worker/src/quote-snap.ts` and its test →
`packages/transcript-core/src/cues.ts` and `exports.golden.test.ts` →
`tests/native-postgres/provider-gate.mjs` and the matching migrations.
