import { describe, expect, it, vi } from "vitest";
import { randomUUID } from "node:crypto";
import { AiError, type Source, type GenerationRequest } from "./contracts.js";
import {
  deterministicTranslation,
  normalizeTranslation,
  translationOptionsSchema,
  validateTranslation,
  TARGET_LANGUAGES,
  assertTranslationLease,
} from "./translation.js";
import { runOne, type Queue } from "./runner.js";
import { OpenAiProvider } from "./openai-provider.js";
import { providerFor as selectProvider } from "./provider.js";

function providerFor(request: Parameters<typeof selectProvider>[0], env: NodeJS.ProcessEnv) {
  return selectProvider(request, env, { openai: OpenAiProvider });
}

const source: Source = [
  { id: randomUUID(), index: 0, start_ms: 100, end_ms: 1100, text: "Hello world", speaker: "Elif" },
  {
    id: randomUUID(),
    index: 1,
    start_ms: 1100,
    end_ms: 2100,
    text: "Merhaba dünya",
    speaker: null,
  },
];
const options = { target_language: "tr" as const, source_language: "en" };
const request: GenerationRequest = {
  id: randomUUID(),
  revision: "1",
  source_sha256: "a".repeat(64),
  task: "ai_translation",
  options,
  segments: source,
  windows: null,
  window_count: 1,
  coverage_segments: 2,
  provider: "openai",
  model: "gpt-4.1-mini-2025-04-14",
  policy_version: "fixture",
  prompt_version: "translation-v1",
  schema_version: "translation-v1",
  provider_api_version: "structured-v1",
  max_input_tokens: 40000,
  max_output_tokens: 2000,
  attempt: 1,
};
describe("S13 text-only translation contract", () => {
  it("rejects malformed translation leases before dispatch or provider resolution", async () => {
    const dispatch = vi.fn(async () => true),
      resolve = vi.fn(() => new OpenAiProvider(request.model, "fake"));
    const queue: Queue = {
      acquire: async () => request,
      heartbeat: async () => true,
      dispatch,
      saveWindow: async () => true,
      finish: async () => true,
    };
    expect(await runOne(queue, new AbortController().signal, resolve)).toBe(true);
    expect(dispatch).not.toHaveBeenCalled();
    expect(resolve).not.toHaveBeenCalled();
  });
  it.each(["version", "attempt", "coverage"])("refuses inconsistent lease %s", (boundary) => {
    const job = {
      ...request,
      windows: [
        {
          window_index: 0,
          first_segment_index: 0,
          last_segment_index: 1,
          segment_count: 2,
          segments: source,
        },
      ],
    };
    if (boundary === "version") job.schema_version = "chat-v1";
    if (boundary === "attempt") job.attempt = 2;
    if (boundary === "coverage") job.coverage_segments = 3;
    expect(() => assertTranslationLease(job)).toThrow();
  });
  it("refuses oversized source before fake HTTP is reached", async () => {
    const fake = vi.fn<typeof fetch>();
    const provider = new OpenAiProvider(request.model, "fake", fake);
    await expect(
      provider.generate(
        { ...request, segments: [{ ...source[0]!, text: "x".repeat(2001) }] },
        new AbortController().signal,
      ),
    ).rejects.toMatchObject({ code: "ai_invalid_output" });
    expect(fake).not.toHaveBeenCalled();
  });
  it.each(TARGET_LANGUAGES)(
    "supports bounded target %s without changing source structure",
    (target_language) => {
      const before = structuredClone(source),
        o = { ...options, target_language };
      const result = deterministicTranslation(source, o);
      expect(source).toEqual(before);
      expect(
        result.segments.map((s) => ({
          id: s.id,
          index: s.index,
          start_ms: s.start_ms,
          end_ms: s.end_ms,
          speaker: s.speaker,
        })),
      ).toEqual(
        source.map((s) => ({
          id: s.id,
          index: s.index,
          start_ms: s.start_ms,
          end_ms: s.end_ms,
          speaker: s.speaker,
        })),
      );
      expect(result.target_language).toBe(target_language);
    },
  );
  it.each(["EN", "en-US", "", "xx", "<script>", "tr;do stuff"])(
    "refuses unapproved code %s",
    (target_language) => {
      expect(translationOptionsSchema.safeParse({ ...options, target_language }).success).toBe(
        false,
      );
    },
  );
  it.each(["id", "index", "start_ms", "end_ms", "speaker"] as const)(
    "rejects altered %s",
    (field) => {
      const r = deterministicTranslation(source, options);
      Object.assign(r.segments[0]!, {
        [field]: field === "id" ? randomUUID() : field === "speaker" ? "Invented" : 99,
      });
      expect(() => validateTranslation(r, source, options)).toThrow(AiError);
    },
  );
  it("rejects missing/reordered segments, wrong targets, empty text and extra provider fields", () => {
    const values = [
      { segments: [] },
      { segments: source.map((s) => ({ id: s.id, text: s.text })).reverse() },
      { segments: source.map((s) => ({ id: s.id, text: " " })) },
      { segments: source.map((s) => ({ id: s.id, text: s.text, speaker: "Invented" })) },
    ];
    for (const v of values) expect(() => normalizeTranslation(v, source, options)).toThrow(AiError);
    expect(() =>
      validateTranslation(
        { ...deterministicTranslation(source, options), target_language: "en" },
        source,
        options,
      ),
    ).toThrow(AiError);
  });
  it("requires independent worker and paid-call gates before any provider creation", () => {
    const env = {
      AI_ENABLED: "true",
      AI_PAID_CALLS_ENABLED: "true",
      AI_OPENAI_MODEL: request.model,
      OPENAI_API_KEY: "fake",
    };
    expect(() => providerFor(request, env)).toThrow(AiError);
    expect(() => providerFor(request, { ...env, S13_TRANSLATION_ENABLED: "true" })).toThrow(
      AiError,
    );
    expect(
      providerFor(request, {
        ...env,
        S13_TRANSLATION_ENABLED: "true",
        AI_TRANSLATION_PAID_CALLS_ENABLED: "true",
      }),
    ).toBeInstanceOf(OpenAiProvider);
    expect(() =>
      providerFor({ ...request, provider: "mock", model: "mock-v1" }, { AI_ENABLED: "true" }),
    ).toThrow(AiError);
  });
  it("uses fixed strict text-only schema, no storage/tools, and exact usage with fake HTTP", async () => {
    const fake = vi.fn<typeof fetch>(async (_url, init) => {
      const body = JSON.parse(String(init?.body));
      expect(body).toMatchObject({
        model: request.model,
        store: false,
        stream: false,
        background: false,
        tools: [],
        max_output_tokens: 2000,
      });
      expect(body.instructions).toContain("Target language code: tr");
      expect(body.text.format).toMatchObject({
        type: "json_schema",
        strict: true,
        name: "transcript_translation_v1",
      });
      expect(body.text.format.schema.properties.segments.items.required).toEqual(["id", "text"]);
      return Response.json({
        status: "completed",
        model: request.model,
        usage: { input_tokens: 100, output_tokens: 50 },
        output: [
          {
            type: "message",
            content: [
              {
                type: "output_text",
                text: JSON.stringify({
                  segments: source.map((s) => ({ id: s.id, text: "Çeviri" })),
                }),
              },
            ],
          },
        ],
      });
    });
    const result = await new OpenAiProvider(request.model, "fake", fake).generate(
      request,
      new AbortController().signal,
    );
    expect(fake).toHaveBeenCalledTimes(1);
    expect(result.usage).toEqual({ input_tokens: 100, output_tokens: 50 });
    expect(validateTranslation(result.output, source, options).segments[0]?.speaker).toBe("Elif");
  });
  it("never silently retries uncertain transport", async () => {
    const fake = vi.fn<typeof fetch>(async () => {
      throw Error("network lost");
    });
    await expect(
      new OpenAiProvider(request.model, "fake", fake).generate(
        request,
        new AbortController().signal,
      ),
    ).rejects.toMatchObject({ code: "ai_outcome_unknown" });
    expect(fake).toHaveBeenCalledTimes(1);
  });
});
