import { EventEmitter } from "node:events";
import { expect, it, vi } from "vitest";
import { installShutdownHandlers, parseStartupEnv, startupEnvSchema } from "./startup.js";

it("allows disabled startup without credentials and uses exact opt-in", () => {
  expect(startupEnvSchema.parse({ AI_ENABLED: "TRUE" })).toMatchObject({ enabled: false });
});

it("validates enabled startup and reports field names without environment values", () => {
  expect(() => parseStartupEnv({ AI_ENABLED: "true", SUPABASE_URL: "sensitive-value" }))
    .toThrow(/^Invalid AI worker configuration: SUPABASE_URL, SUPABASE_SECRET_KEY$/);
  expect(parseStartupEnv({
    AI_ENABLED: "true", SUPABASE_URL: "http://localhost:55321",
    SUPABASE_SECRET_KEY: "secret", AI_CHAT_V2_ENABLED: "true",
  })).toMatchObject({ enabled: true, enableChatV2: true });
});

it.each([["SIGTERM", "SIGTERM", 143], ["SIGTERM", "SIGINT", 130]] as const)(
  "drains on %s and forces exit on a second %s",
  (first, second, code) => {
    const signals = new EventEmitter();
    const stop = new AbortController();
    const exit = vi.fn();
    const cleanup = installShutdownHandlers(stop, signals, exit);
    signals.emit(first);
    expect(stop.signal.aborted).toBe(true);
    expect(exit).not.toHaveBeenCalled();
    signals.emit(second);
    expect(exit).toHaveBeenCalledWith(code);
    cleanup();
    expect(signals.listenerCount(first)).toBe(0);
  },
);
