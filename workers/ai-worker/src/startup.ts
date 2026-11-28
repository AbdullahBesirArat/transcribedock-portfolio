import type { EventEmitter } from "node:events";
import { z } from "zod";
import { localConfig } from "./local-provider.js";

export const startupEnvSchema = z.looseObject({
  AI_ENABLED: z.string().optional(),
  AI_CHAT_V2_ENABLED: z.string().optional(),
}).transform((env, ctx) => {
  if (env.AI_ENABLED !== "true") return { enabled: false } as const;

  const credentials = z.object({
    SUPABASE_URL: z.url({ protocol: /^https?$/ }),
    SUPABASE_SECRET_KEY: z.string().refine((value) => value.trim().length > 0),
  }).safeParse(env);
  if (!credentials.success) {
    for (const issue of credentials.error.issues) {
      ctx.addIssue({ code: "custom", path: issue.path, message: "Missing or invalid" });
    }
  }

  try {
    localConfig(env as NodeJS.ProcessEnv);
  } catch {
    ctx.addIssue({
      code: "custom",
      path: ["AI_LOCAL_LLM_*"],
      message: "Invalid local provider configuration",
    });
  }

  if (!credentials.success) return z.NEVER;
  return {
    enabled: true,
    enableChatV2: env.AI_CHAT_V2_ENABLED === "true",
    url: credentials.data.SUPABASE_URL,
    secret: credentials.data.SUPABASE_SECRET_KEY,
  } as const;
});

export class StartupConfigError extends Error {
  constructor(readonly fields: string[]) {
    super("Invalid AI worker configuration: " + fields.join(", "));
  }
}

export function parseStartupEnv(env: NodeJS.ProcessEnv) {
  const result = startupEnvSchema.safeParse(env);
  if (!result.success) {
    const fields = result.error.issues.map((issue) => issue.path.join("."));
    throw new StartupConfigError([...new Set(fields)]);
  }
  return result.data;
}

export function installShutdownHandlers(
  stop: AbortController,
  signals: Pick<EventEmitter, "on" | "off"> = process,
  exit: (code: number) => void = process.exit,
) {
  function shutdown(code: number) {
    if (stop.signal.aborted) exit(code);
    else stop.abort();
  }
  const term = () => shutdown(143);
  const interrupt = () => shutdown(130);
  signals.on("SIGTERM", term);
  signals.on("SIGINT", interrupt);
  return () => {
    signals.off("SIGTERM", term);
    signals.off("SIGINT", interrupt);
  };
}
