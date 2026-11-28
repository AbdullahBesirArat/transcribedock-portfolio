# Scope: what this repository is and is not

**Included (copied byte-for-byte from the private repo at `a8becc5`)**
- `workers/ai-worker` (source, tests, configs)
- `transcript-core` modules originally under `apps/web/src/lib/transcripts/` (+ one test helper)
- 62 SQL migrations, `supabase/config.toml`, native PostgreSQL tests and runner
- 13 synthetic evaluation fixtures under `tests/ai-eval`

**Added for standalone use (new in this repo)**: root and `transcript-core` `package.json`,
`tsconfig`, vitest/eslint configs, `.gitignore`, CI, documentation.

**Not included**
- The Next.js web app, auth UI, dashboards, editor UI
- The transcription/media worker (FFmpeg, chunking, provider gate runtime code)
- Billing integration code (only its SQL migrations are present)
- Deployment/ops configuration, environment files, real data, screenshots of the live product
- Binary document exports (DOCX/PDF); only the text export formats (`exports.ts`) ship

**Consequences.** The package name `@transcript-ai/ai-worker` is kept from the source. Some code
comments reference modules that are not in this subset. The AI worker's tests run
against fixtures and fakes; no real OpenAI or local model is called, so model quality is not
demonstrated by this repository. The migrations were exercised on PostgreSQL 15 (the source
project targets 17 in `supabase/config.toml`) with a compatibility shim in
`tests/native-postgres/compat.sql`, not on a full Supabase stack.
