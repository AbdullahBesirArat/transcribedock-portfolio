import { createLocalProvider } from "./local-provider.js";
import { createClient } from "@supabase/supabase-js";
import { setTimeout as sleep } from "node:timers/promises";
import { z } from "zod";
import { runOne, safeEvent, type Queue } from "./runner.js";
import { AiError, type Lease } from "./contracts.js";
import { OpenAiProvider } from "./openai-provider.js";
import { providerFor } from "./provider.js";
import { installShutdownHandlers, parseStartupEnv, StartupConfigError } from "./startup.js";
import { beatHealth, clearHealth } from "./health.js";

async function main() {
  const config = parseStartupEnv(process.env);
  if (!config.enabled) {
    process.stdout.write('{"event":"ai.disabled","reason":"AI_ENABLED_not_true"}\n');
    return;
  }
  clearHealth();
  const client = createClient(config.url, config.secret, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const stop = new AbortController();
  let healthWriteFailed = false;
  function beat() {
    try {
      beatHealth();
      healthWriteFailed = false;
    } catch {
      if (!healthWriteFailed) {
        process.stderr.write('{"event":"ai.health.write_failed"}\n');
      }
      healthWriteFailed = true;
    }
  }
  async function rpc(name: string, args: Record<string, unknown>) {
    const { data, error } = await client.rpc(name, args).abortSignal(AbortSignal.timeout(10000));
    if (error) throw new AiError("ai_provider_failed");
    return data as unknown;
  }
  const bool = async (name: string, args: Record<string, unknown>) =>
    z.boolean().parse(await rpc(name, args));
  const queue: Queue = {
    acquire: (claim) => rpc("acquire_ai_job", { p_claim_token: claim }),
    heartbeat: (id, claim) => {
      beat();
      return bool("heartbeat_ai_job", { p_job_id: id, p_claim_token: claim });
    },
    dispatch: (id, claim) => bool("open_ai_dispatch", { p_job_id: id, p_claim_token: claim }),
    saveWindow: (id, claim, windowIndex, output) =>
      bool("save_ai_window", {
        p_job_id: id,
        p_claim_token: claim,
        p_window_index: windowIndex,
        p_output: output,
      }),
    finish: (id, claim, outcome, output, input, outputTokens) =>
      bool("finish_ai_job", {
        p_job_id: id,
        p_claim_token: claim,
        p_outcome: outcome,
        p_output: output ?? null,
        p_input_tokens: input ?? null,
        p_output_tokens: outputTokens ?? null,
      }),
  };
  const factories = { local: createLocalProvider, openai: OpenAiProvider };
  const resolve = (job: Lease) => providerFor(job, process.env, factories);
  const cleanup = installShutdownHandlers(stop);
  try {
    while (!stop.signal.aborted) {
      beat();
      try {
        await runOne(queue, stop.signal, resolve, (e) => process.stdout.write(safeEvent(e) + "\n"), {
          enableChatV2: config.enableChatV2,
        });
      } catch {
        if (!stop.signal.aborted)
          process.stderr.write('{"event":"ai.poll.failed","code":"ai_request_failed"}\n');
      }
      try {
        await sleep(1000, undefined, { signal: stop.signal });
      } catch {
        break;
      }
    }
  } finally {
    cleanup();
    clearHealth();
  }
}
void main().catch((error: unknown) => {
  const failure = {
    event: "ai.start.failed",
    code: "ai_configuration_invalid",
    ...(error instanceof StartupConfigError ? { fields: error.fields } : {}),
  };
  process.stderr.write(JSON.stringify(failure) + "\n");
  process.exitCode = 1;
});
