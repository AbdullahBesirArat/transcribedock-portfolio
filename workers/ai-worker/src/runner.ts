import {
  translationOptionsSchema,
  validateTranslation,
  assertTranslationLease,
  type Translation,
} from "./translation.js";
import { randomUUID } from "node:crypto";
import { z } from "zod";
import {
  AiError,
  leaseSchema,
  validateOutput,
  usageSchema,
  type Lease,
  type Source,
} from "./contracts.js";
import { mergeWindows, notesOptionsSchema, validateNotes, type Notes } from "./notes.js";
import { turkishSummaryRank } from "./local-turkish-notes.js";
import {
  attemptSchema,
  LocalOutputError,
  type Attempt,
  type LocalNotesBudget,
} from "./local-attempt.js";
import type { AiProvider } from "./provider.js";

import {
  chatOptionsSchema,
  validateChat,
  isMissingChatItem,
  mergeChatDetails,
  writeChatResult,
  type Chat,
} from "./chat.js";

type FinishOutcome =
  "SUCCEEDED" | "FAILED" | "RATE_LIMITED" | "CANCELLED" | "INVALID_OUTPUT" | "COVERAGE_INCOMPLETE";

export interface Queue {
  acquire(claim: string): Promise<unknown>;
  heartbeat(id: string, claim: string): Promise<boolean>;
  dispatch(id: string, claim: string): Promise<boolean>;
  saveWindow(id: string, claim: string, windowIndex: number, output: unknown): Promise<boolean>;
  finish(
    id: string,
    claim: string,
    outcome: FinishOutcome,
    output?: unknown,
    input?: number,
    outputTokens?: number,
  ): Promise<boolean>;
}
export type Event = {
  job_id: string;
  outcome: "SUCCEEDED" | "FAILED" | "RATE_LIMITED" | "CANCELLED" | "LEASE_LOST";
  duration_ms: number;
  provider_class?: "STUB" | "LOCAL_LLM";
  input_tokens?: number;
  output_tokens?: number;
  attempts?: number;
  attempt_details?: Attempt[];
  retried?: boolean;
  error_code?: AiError["code"];
};
async function abortable<T>(work: Promise<T>, signal: AbortSignal): Promise<T> {
  signal.throwIfAborted();
  let abort: (() => void) | undefined;
  const cancelled = new Promise<never>((_, reject) => {
    abort = () => reject(new AiError("ai_cancelled"));
    signal.addEventListener("abort", abort, { once: true });
  });
  try {
    return await Promise.race([work, cancelled]);
  } finally {
    if (abort) signal.removeEventListener("abort", abort);
  }
}
async function recheck(queue: Queue, job: Lease, claim: string, signal: AbortSignal) {
  signal.throwIfAborted();
  if (!(await queue.heartbeat(job.id, claim))) throw new AiError("ai_cancelled");
  signal.throwIfAborted();
}
async function generateEvidence(
  job: Lease,
  provider: AiProvider,
  signal: AbortSignal,
  queue: Queue,
  claim: string,
  budget?: LocalNotesBudget,
) {
  if (job.segments === null) throw new AiError("ai_invalid_output");
  const result = await abortable(
    provider.generate(
      { ...job, segments: job.segments },
      signal,
      () => recheck(queue, job, claim, signal),
      budget,
    ),
    signal,
  );
  const output = validateOutput(result.output, job.segments);
  const usage = usageSchema.parse(result.usage);
  if (usage.input_tokens > job.max_input_tokens || usage.output_tokens > job.max_output_tokens)
    throw new AiError("ai_invalid_output");
  return { output, usage };
}

/**
 * Windowed map with a deterministic reduce. Each window is generated,
 * validated against its own segments and durably recorded before the next one,
 * so a lost lease never silently drops coverage. The merge is deterministic, so
 * the published result cannot contain a claim no window supported.
 */
async function generateNotes(
  job: Lease,
  queue: Queue,
  claim: string,
  provider: AiProvider,
  signal: AbortSignal,
  notesBudget: LocalNotesBudget | undefined,
  enableChatV2: boolean,
) {
  const windows = job.windows;
  if (windows === null || windows.length !== job.window_count)
    throw new AiError("ai_coverage_incomplete");
  const chatOptions = job.task === "ai_chat" ? chatOptionsSchema.parse(job.options) : null;
  const translation =
    job.task === "ai_translation" ? translationOptionsSchema.parse(job.options) : null;
  const options = chatOptions || translation ? null : notesOptionsSchema.parse(job.options);
  const partials: (Notes | Chat | Translation)[] = [];
  const union: Source = [];
  let input = 0;
  let output = 0;
  for (const window of windows) {
    signal.throwIfAborted();
    // Recheck cancellation, revision and the database kill switch before each
    // external call, including windows completed within one heartbeat interval.
    if (provider.id !== "local") await recheck(queue, job, claim, signal);
    const result = await abortable(
      provider.generate(
        { ...job, segments: window.segments },
        signal,
        () => recheck(queue, job, claim, signal),
        notesBudget,
      ),
      signal,
    ).catch((error: unknown) => {
      if (error instanceof LocalOutputError && error.usage)
        throw new LocalOutputError(
          error.schemaCompliant,
          {
            input_tokens: input + error.usage.input_tokens,
            output_tokens: output + error.usage.output_tokens,
          },
          error.citationInvalid,
        );
      // A later 429 does not make earlier successful windows free. Settle the
      // whole attempt at its reserved ceiling, without replaying billed work.
      if (
        provider.id !== "local" &&
        partials.length > 0 &&
        error instanceof AiError &&
        error.code === "ai_rate_limited"
      )
        throw new AiError("ai_outcome_unknown");
      throw error;
    });
    const notes = translation
      ? validateTranslation(result.output, window.segments, translation)
      : chatOptions
        ? validateChat(result.output, window.segments, chatOptions)
        : validateNotes(result.output, window.segments, options!);
    const usage = usageSchema.parse(result.usage);
    if (usage.input_tokens > job.max_input_tokens || usage.output_tokens > job.max_output_tokens)
      throw new AiError("ai_invalid_output");
    input += usage.input_tokens;
    output += usage.output_tokens;
    if (notes.version === "chat-v1")
      notes.items = notes.items.filter((item) => !isMissingChatItem(item));
    // The database re-validates the partial and owns the progress counter.
    if (!(await queue.saveWindow(job.id, claim, window.window_index, notes)))
      throw new AiError("ai_cancelled");
    partials.push(notes);
    union.push(...window.segments);
  }
  if (union.length !== job.coverage_segments) throw new AiError("ai_coverage_incomplete");
  return {
    output: translation
      ? validateTranslation(
          {
            version: "translation-v1",
            target_language: translation.target_language,
            segments: (partials as Translation[]).flatMap((p) => p.segments),
          },
          union,
          translation,
        )
      : chatOptions
        ? writeChatResult(
            mergeChatDetails(partials as Chat[], union, chatOptions),
            union,
            chatOptions,
            enableChatV2,
          )
        : mergeWindows(
            partials as Notes[],
            union,
            options!,
            provider.id === "local" && options?.language === "tr" ? turkishSummaryRank : undefined,
          ),
    usage: { input_tokens: input, output_tokens: output },
  };
}

export async function runOne(
  queue: Queue,
  signal: AbortSignal,
  resolve: (job: Lease) => AiProvider,
  emit: (event: Event) => void = () => {},
  { enableChatV2 = false }: { enableChatV2?: boolean } = {},
) {
  signal.throwIfAborted();
  const claim = randomUUID(),
    raw = await queue.acquire(claim);
  if (raw === null) return false;
  const job = leaseSchema.parse(raw),
    start = Date.now(),
    cancel = new AbortController();
  const providerMetadata =
    job.provider === "mock"
      ? { provider_class: "STUB" as const }
      : job.provider === "local"
        ? { provider_class: "LOCAL_LLM" as const }
        : {};
  let combined = AbortSignal.any([signal, cancel.signal]);
  const attemptDetails: Attempt[] = [];
  const notesAttempts =
    job.provider === "local" && job.task === "ai_notes" ? { attempts: 0, retried: false } : {};
  let timer: ReturnType<typeof setTimeout> | undefined,
    stopped = false,
    lost = false;
  const heartbeat = async () => {
    try {
      if (!(await queue.heartbeat(job.id, claim))) {
        lost = true;
        cancel.abort();
      }
    } catch {
      lost = true;
      cancel.abort();
    } finally {
      if (!stopped && !lost) timer = setTimeout(() => void heartbeat(), 20000);
    }
  };
  timer = setTimeout(() => void heartbeat(), 20000);
  try {
    assertTranslationLease(job);
    const provider = resolve(job);
    if (
      provider.id !== job.provider ||
      provider.model !== job.model ||
      provider.apiVersion !== job.provider_api_version
    )
      throw new AiError("ai_disabled");
    const jobTimeout = provider.id === "local" ? (provider.jobTimeoutMs ?? 60000) : 60000;
    const notesBudget: LocalNotesBudget | undefined =
      provider.id !== "local"
        ? undefined
        : {
            deadline: performance.now() + jobTimeout,
            onAttempt(retried) {
              if (notesAttempts.attempts === undefined) return;
              notesAttempts.attempts++;
              notesAttempts.retried ||= retried;
            },
            observeAttempt(entry) {
              attemptDetails.push({ attempt: attemptDetails.length + 1, ...entry });
            },
          };
    combined = AbortSignal.any([combined, AbortSignal.timeout(jobTimeout)]);
    combined.throwIfAborted();
    if (!(await queue.dispatch(job.id, claim))) {
      lost = true;
      throw new AiError("ai_cancelled");
    }
    const produced =
      job.task === "ai_notes" || job.task === "ai_chat" || job.task === "ai_translation"
        ? await generateNotes(job, queue, claim, provider, combined, notesBudget, enableChatV2)
        : await generateEvidence(job, provider, combined, queue, claim, notesBudget);
    combined.throwIfAborted();
    const accepted = await queue.finish(
      job.id,
      claim,
      "SUCCEEDED",
      produced.output,
      produced.usage.input_tokens,
      produced.usage.output_tokens,
    );
    emit({
      job_id: job.id,
      ...providerMetadata,
      ...notesAttempts,
      ...(job.provider === "local" ? { attempt_details: attemptDetails } : {}),
      ...(job.provider === "local" ? produced.usage : {}),
      outcome: accepted ? "SUCCEEDED" : "LEASE_LOST",
      duration_ms: Date.now() - start,
    });
  } catch (e) {
    const retryable =
      e instanceof AiError &&
      (e.code === "ai_rate_limited" ||
        (job.provider === "local" && e.code === "ai_provider_failed"));
    const outcome =
      retryable && (job.provider !== "local" || !combined.aborted)
        ? "RATE_LIMITED"
        : combined.aborted ||
            (job.provider === "local" && e instanceof AiError && e.code === "ai_cancelled")
          ? "CANCELLED"
          : "FAILED";
    const finishOutcome: FinishOutcome =
      job.provider === "local" && outcome === "FAILED" && e instanceof AiError
        ? e.code === "ai_invalid_output"
          ? "INVALID_OUTPUT"
          : e.code === "ai_coverage_incomplete"
            ? "COVERAGE_INCOMPLETE"
            : outcome
        : outcome;
    // A lost/unknown finish is never replayed. The durable reaper settles it.
    if (!lost)
      try {
        await queue.finish(job.id, claim, finishOutcome);
      } catch {
        /* Lease expiry is the recovery path. */
      }
    emit({
      job_id: job.id,
      ...providerMetadata,
      ...notesAttempts,
      ...(job.provider === "local" ? { attempt_details: attemptDetails } : {}),
      outcome: lost ? "LEASE_LOST" : outcome,
      duration_ms: Date.now() - start,
      ...(job.provider === "local" && e instanceof LocalOutputError ? e.usage : {}),
      error_code: e instanceof AiError ? e.code : "ai_outcome_unknown",
    });
  } finally {
    stopped = true;
    if (timer) clearTimeout(timer);
  }
  return true;
}
export function safeEvent(event: Event): string {
  return JSON.stringify({
    event: "ai.job.finished",
    ...z
      .strictObject({
        job_id: z.uuid(),
        outcome: z.enum(["SUCCEEDED", "FAILED", "RATE_LIMITED", "CANCELLED", "LEASE_LOST"]),
        duration_ms: z.number().int().nonnegative(),
        provider_class: z.enum(["STUB", "LOCAL_LLM"]).optional(),
        input_tokens: z.number().int().nonnegative().optional(),
        output_tokens: z.number().int().nonnegative().optional(),
        attempt_details: z.array(attemptSchema).optional(),
        attempts: z.number().int().nonnegative().optional(),
        retried: z.boolean().optional(),
        error_code: z
          .enum([
            "ai_disabled",
            "ai_provider_failed",
            "ai_rate_limited",
            "ai_invalid_output",
            "ai_cancelled",
            "ai_outcome_unknown",
            "ai_coverage_incomplete",
          ])
          .optional(),
      })
      .parse(event),
  });
}
