import { z } from "zod";
import { AiError, validationRuleSchema, type Usage } from "./contracts.js";

export class LocalOutputError extends AiError {
  constructor(
    readonly schemaCompliant: boolean,
    readonly usage?: Usage,
    readonly citationInvalid = false,
  ) {
    super("ai_invalid_output");
  }
}

export const attemptSchema = z.strictObject({
  attempt: z.number().int().positive(),
  retry: z.boolean(),
  finish_reason: z
    .enum(["stop", "length", "tool_calls", "content_filter", "function_call", "unknown"])
    .nullable(),
  prompt_tokens: z.number().int().nonnegative().nullable(),
  completion_tokens: z.number().int().nonnegative().nullable(),
  max_output_tokens: z.number().int().nonnegative(),
  duration_ms: z.number().int().nonnegative(),
  timed_out: z.boolean(),
  outcome: z.enum([
    "ok",
    "http_error",
    "timeout",
    "truncated",
    "json_parse_error",
    "schema_error",
    "unknown_segment_label",
    "citation_rejected",
    "quote_not_in_segment",
    "other_validation",
  ]),
  rule: validationRuleSchema.optional(),
  attribution_nulled: z.number().int().positive().optional(),
  fidelity_items_dropped: z.number().int().positive().optional(),
});
export type Attempt = z.infer<typeof attemptSchema>;
export type AttemptObserver = (entry: Omit<Attempt, "attempt">) => void;

export type LocalNotesBudget = {
  deadline: number;
  onAttempt?: (retried: boolean) => void;
  observeAttempt?: AttemptObserver;
};
