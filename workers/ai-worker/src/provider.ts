import type { LocalNotesBudget } from "./local-attempt.js";
import {
  translationOptionsSchema,
  deterministicTranslation,
  type Translation,
} from "./translation.js";
import {
  AiError,
  providerCapabilities,
  VERSION,
  validateOutput,
  type GenerationRequest,
  type Lease,
  type StructuredOutput,
  type Usage,
} from "./contracts.js";
import { deterministicNotes, notesOptionsSchema, type Notes } from "./notes.js";

import { chatOptionsSchema, deterministicChat, type Chat } from "./chat.js";

export interface AiProvider {
  readonly apiVersion: "structured-v1";
  readonly id: "mock" | "openai" | "local";
  readonly model: string;
  readonly jobTimeoutMs?: number;
  readonly capabilities: {
    structuredGeneration: true;
    segmentEvidence: true;
    cancellation: true;
    usage: true;
    tools: false;
    notes: true;
    chat: true;
    semanticRetrieval: true;
    translation: true;
  };
  generate(
    request: GenerationRequest,
    signal: AbortSignal,
    beforeRequest?: () => Promise<void>,
    notesBudget?: LocalNotesBudget,
  ): Promise<{ output: StructuredOutput | Notes | Chat | Translation; usage: Usage }>;
}
export class MockProvider implements AiProvider {
  readonly id = "mock";
  readonly model = "mock-v1";
  readonly apiVersion = "structured-v1";
  readonly capabilities = providerCapabilities;
  async generate(request: GenerationRequest, signal: AbortSignal) {
    signal.throwIfAborted();
    const output: StructuredOutput | Notes | Chat | Translation =
      request.task === "ai_translation"
        ? deterministicTranslation(
            request.segments,
            translationOptionsSchema.parse(request.options),
          )
        : request.task === "ai_chat"
          ? deterministicChat(request.segments, chatOptionsSchema.parse(request.options))
          : request.task === "ai_notes"
            ? deterministicNotes(request.segments, notesOptionsSchema.parse(request.options))
            : validateOutput(
                {
                  version: VERSION,
                  items: request.segments.slice(0, 3).map((s) => {
                    // Do not split a UTF-16 surrogate pair into invalid JSON evidence.
                    const quote = Array.from(s.text).slice(0, 200).join("");
                    return { text: quote, evidence: [{ segment_id: s.id, quote }] };
                  }),
                },
                request.segments,
              );
    return {
      output,
      usage: {
        input_tokens: Math.ceil(
          Buffer.byteLength(
            JSON.stringify({ segments: request.segments, options: request.options }),
          ) / 4,
        ),
        output_tokens: Math.ceil(Buffer.byteLength(JSON.stringify(output)) / 4),
      },
    };
  }
}
interface ProviderFactories {
  local?: (request: Lease, env: NodeJS.ProcessEnv) => AiProvider;
  openai?: new (model: string, apiKey: string) => AiProvider;
}

export function providerFor(
  request: Lease,
  env: NodeJS.ProcessEnv,
  factories: ProviderFactories = {},
): AiProvider {
  if (request.task === "ai_translation" && env["S13_TRANSLATION_ENABLED"] !== "true")
    throw new AiError("ai_disabled");
  if (env["AI_ENABLED"] !== "true") throw new AiError("ai_disabled");
  if (request.provider === "local") {
    if (!factories.local) throw new AiError("ai_disabled");
    return factories.local(request, env);
  }
  if (request.provider === "mock" && request.model === "mock-v1") return new MockProvider();
  if (
    request.provider === "openai" &&
    (request.task !== "ai_translation" || env["AI_TRANSLATION_PAID_CALLS_ENABLED"] === "true") &&
    (request.task !== "ai_chat" || env["AI_CHAT_PAID_CALLS_ENABLED"] === "true") &&
    env["AI_PAID_CALLS_ENABLED"] === "true" &&
    env["AI_OPENAI_MODEL"] === request.model &&
    env["OPENAI_API_KEY"] &&
    factories.openai
  )
    return new factories.openai(request.model, env["OPENAI_API_KEY"]);
  throw new AiError("ai_disabled");
}
