import { z } from "zod";
import { AiError, providerCapabilities, usageSchema, type GenerationRequest } from "./contracts.js";
import { generationSpec } from "./generation.js";
import type { AiProvider } from "./provider.js";

const responseSchema = z.object({
  status: z.literal("completed"),
  model: z.string(),
  usage: usageSchema.loose(),
  output: z.array(
    z.object({
      type: z.string(),
      content: z.array(z.object({ type: z.string(), text: z.string().optional() })).optional(),
    }),
  ),
});

export class OpenAiProvider implements AiProvider {
  readonly id = "openai";
  readonly apiVersion = "structured-v1";
  readonly capabilities = providerCapabilities;
  constructor(
    readonly model: string,
    private readonly apiKey: string,
    private readonly transport: typeof fetch = fetch,
  ) {
    if (!/^[a-zA-Z0-9._-]{1,100}$/.test(model) || !apiKey) throw new AiError("ai_disabled");
  }
  async generate(request: GenerationRequest, signal: AbortSignal) {
    if (request.provider !== this.id || request.model !== this.model)
      throw new AiError("ai_disabled");
    const { instruction, schema, schemaName, data, validate } = generationSpec(request);
    let r: Response;
    try {
      r = await this.transport("https://api.openai.com/v1/responses", {
        method: "POST",
        redirect: "error",
        signal,
        headers: { Authorization: `Bearer ${this.apiKey}`, "Content-Type": "application/json" },
        body: JSON.stringify({
          model: this.model,
          store: false,
          stream: false,
          background: false,
          instructions: instruction,
          input: [
            {
              role: "user",
              content: [
                {
                  type: "input_text",
                  text: JSON.stringify(data),
                },
              ],
            },
          ],
          tools: [],
          max_output_tokens: request.max_output_tokens,
          text: {
            format: {
              type: "json_schema",
              name: schemaName,
              strict: true,
              schema,
            },
          },
        }),
      });
    } catch {
      throw new AiError(signal.aborted ? "ai_cancelled" : "ai_outcome_unknown");
    }
    if (r.status === 429) {
      await r.body?.cancel();
      throw new AiError("ai_rate_limited");
    }
    if (!r.ok) {
      await r.body?.cancel();
      throw new AiError("ai_outcome_unknown");
    }
    // Read bounded bytes; never retain a raw provider body or log parse errors.
    const reader = r.body?.getReader();
    if (!reader) throw new AiError("ai_outcome_unknown");
    const chunks: Uint8Array[] = [];
    let size = 0;
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        size += value.byteLength;
        if (size > 128000) {
          await reader.cancel();
          throw new AiError("ai_invalid_output");
        }
        chunks.push(value);
      }
    } catch {
      throw new AiError(signal.aborted ? "ai_cancelled" : "ai_outcome_unknown");
    } finally {
      reader.releaseLock();
    }
    try {
      const parsed = responseSchema.parse(JSON.parse(Buffer.concat(chunks).toString("utf8")));
      if (
        parsed.model !== this.model ||
        parsed.usage.input_tokens > request.max_input_tokens ||
        parsed.usage.output_tokens > request.max_output_tokens
      )
        throw new AiError("ai_invalid_output");
      const content = parsed.output
        .filter((x) => x.type === "message")
        .flatMap((x) => x.content ?? []);
      if (content.length !== 1 || content[0]?.type !== "output_text" || !content[0].text)
        throw new AiError("ai_invalid_output");
      return {
        output: validate(JSON.parse(content[0].text)),
        usage: usageSchema.parse({
          input_tokens: parsed.usage.input_tokens,
          output_tokens: parsed.usage.output_tokens,
        }),
      };
    } catch {
      throw new AiError("ai_invalid_output");
    }
  }
}
