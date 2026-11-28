import { renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const path = join(tmpdir(), ".ai-worker-health");
const staleAfterMs = 120_000;

export function clearHealth() {
  rmSync(path, { force: true });
}

export function beatHealth() {
  // Publish a complete file in one rename. Its mtime is the heartbeat.
  writeFileSync(path + ".tmp", "", { mode: 0o600 });
  renameSync(path + ".tmp", path);
}

export function isHealthy(now = Date.now()) {
  try {
    const age = now - statSync(path).mtimeMs;
    return age >= 0 && age <= staleAfterMs;
  } catch {
    return false;
  }
}
