import { EventEmitter } from "node:events";
import { randomUUID } from "node:crypto";
import { beforeEach, expect, it, vi } from "vitest";
import { LocalLlmProvider, localConfig } from "./local-provider.js";
import { deterministicNotes } from "./notes.js";
import { runOne, type Queue } from "./runner.js";
import type { ChatOptions } from "./chat.js";
import type { GenerationRequest, Source } from "./contracts.js";

const send = vi.hoisted(() => vi.fn<(payload: { max_tokens: number; seed: number }) => string>());
vi.mock("node:http", () => ({
  request: (_url: URL, _options: object, receive: (response: EventEmitter) => void) =>
    Object.assign(new EventEmitter(), {
      end(body: string) {
        const response = Object.assign(new EventEmitter(), { statusCode: 200 });
        receive(response);
        response.emit("data", Buffer.from(send(JSON.parse(body))));
        response.emit("end");
      },
    }),
}));

beforeEach(() => send.mockReset());

const config = localConfig({ AI_LOCAL_LLM_ENABLED: "true" })!;
const provider = new LocalLlmProvider(config);
const signal = () => new AbortController().signal;
const segment = (index: number, text: string): Source[number] => ({
  id: randomUUID(),
  index,
  text,
  speaker: null,
  start_ms: index * 1000,
  end_ms: index * 1000 + 900,
});
const source = [
  segment(0, "The art class is in Room Oak."),
  segment(1, "The music class is in Room Pine."),
];
const chatOptions: ChatOptions = {
  question: "Where is the class?",
  context: "",
  conversation_id: randomUUID(),
  language: "en",
  mode: "chat",
};
const job: GenerationRequest = {
  id: randomUUID(),
  revision: "1",
  source_sha256: "a".repeat(64),
  task: "ai_chat",
  options: chatOptions,
  segments: source,
  windows: [
    {
      window_index: 0,
      first_segment_index: 0,
      last_segment_index: 1,
      segment_count: 2,
      segments: source,
    },
  ],
  window_count: 1,
  coverage_segments: 2,
  provider: "local",
  model: config.model,
  policy_version: "local-policy-v1",
  prompt_version: "chat-v1",
  schema_version: "chat-v1",
  provider_api_version: "structured-v1",
  max_input_tokens: 40000,
  max_output_tokens: 2000,
  attempt: 1,
};

function completion(content: string, finish_reason = "stop", completion_tokens = 100) {
  return JSON.stringify({
    choices: [{ finish_reason, message: { content } }],
    usage: { prompt_tokens: 300, completion_tokens },
  });
}

const labelCitation = { segment_id: "s0", segment_index: 0, start_ms: 0, quote: source[0]!.text };
function answer(evidence = labelCitation) {
  return {
    version: "chat-v1",
    language: "en",
    items: [{ text: "It's in Room Oak.", score: 90, evidence: [evidence] }],
  };
}

it("accepts empty Chat items as abstention for an underspecified question", async () => {
  const abstention = { ...answer(), items: [] };
  send.mockReturnValue(completion(JSON.stringify(abstention)));
  await expect(provider.generate(job, signal())).resolves.toMatchObject({ output: abstention });
});

it("accepts valid Chat evidence even when the question leaves the referent unresolved", async () => {
  // Choosing to abstain is a semantic requirement on generation. The validator
  // can verify this citation, but it cannot tell which class the user meant.
  send.mockReturnValue(completion(JSON.stringify(answer())));
  const restored = answer({ ...labelCitation, segment_id: source[0]!.id });
  await expect(provider.generate(job, signal())).resolves.toMatchObject({ output: restored });
});

it.each([
  ["unknown label", { segment_id: "s42" }],
  ["foreign ID", { segment_id: segment(0, labelCitation.quote).id }],
  ["mismatched index", { segment_index: 1 }],
  ["mismatched time", { start_ms: 1000 }],
  ["quote from another segment", { quote: source[1]!.text }],
  ["changed wording", { quote: "The art class is in Room Birch." }],
])("rejects a Chat citation with %s", async (_kind, change) => {
  send.mockReturnValue(completion(JSON.stringify(answer({ ...labelCitation, ...change }))));
  await expect(provider.generate(job, signal())).rejects.toMatchObject({
    code: "ai_invalid_output",
  });
  expect(send).toHaveBeenCalledTimes(1);
});

const notesOptions = { depth: "short", language: "en" } as const;
const notesJob: GenerationRequest = {
  ...job,
  task: "ai_notes",
  options: notesOptions,
  prompt_version: "notes-v1",
  schema_version: "notes-v1",
};
const notes = deterministicNotes(source, notesOptions);
const truncatedNotes = JSON.stringify(notes).slice(0, -1);

it.each([
  ["length", 512, 2000],
  ["stop", 100, 512],
])(
  "rejects truncated Notes with finish_reason=%s without saving or publishing",
  async (reason, tokens, budget) => {
    send.mockReturnValue(completion(truncatedNotes, reason, tokens));
    const finish = vi.fn<Queue["finish"]>(async () => true);
    const saveWindow = vi.fn<Queue["saveWindow"]>(async () => true);
    const emit = vi.fn();

    await runOne(
      {
        acquire: async () => ({ ...notesJob, max_output_tokens: budget }),
        dispatch: async () => true,
        heartbeat: async () => true,
        saveWindow,
        finish,
      },
      signal(),
      () => provider,
      emit,
    );

    // A length finish is terminal even with headroom. A malformed stop response
    // can be retried only when another full attempt fits the remaining budget.
    expect(send.mock.calls).toEqual([[expect.objectContaining({ max_tokens: 512, seed: 42 })]]);
    expect(saveWindow).not.toHaveBeenCalled();
    expect(finish.mock.calls).toEqual([[notesJob.id, expect.any(String), "INVALID_OUTPUT"]]);
    expect(emit).toHaveBeenCalledWith(
      expect.objectContaining({
        attempts: 1,
        retried: false,
        error_code: "ai_invalid_output",
        output_tokens: tokens,
      }),
    );
  },
);

it("retries malformed Notes marked stop once when a full retry fits", async () => {
  send
    .mockReturnValueOnce(completion(truncatedNotes))
    .mockReturnValueOnce(completion(JSON.stringify(notes)));
  await expect(provider.generate(notesJob, signal())).resolves.toEqual({
    output: notes,
    usage: { input_tokens: 600, output_tokens: 200 },
  });
  expect(send.mock.calls).toEqual([
    [expect.objectContaining({ max_tokens: 512, seed: 42 })],
    [expect.objectContaining({ max_tokens: 512, seed: 43 })],
  ]);
});

it.each([
  ["exact dotted and dotless letters", "İşık, “Ölçüğü düşün.”", "İşık, “Ölçüğü düşün.”", true],
  ["case-only span with curly quotes", "Yanıt: “Ölçüğü düşün.”", "“ölçüğü düşün.”", true],
  ["straight instead of curly quotes", "Yanıt: “Ölçüğü düşün.”", '"ölçüğü düşün."', false],
  ["changed Turkish wording", "Yanıt: “Ölçüğü düşün.”", "“Ölçüyü düşün.”", false],
  ["dotless letter replaced by dotted", "Işık söndü.", "işik söndü.", false],
  ["lowercasing expands the segment", "İşık, “Ölçüğü düşün.”", "“ölçüğü düşün.”", false],
  ["lowercasing expands the quote", "i\u0307şık söndü.", "İşık söndü.", false],
  ["case folding changes the letter", "Seri numarası kayıtlı.", "ſeri numarası kayıtlı.", false],
])("checks Turkish Notes evidence with %s", async (_kind, text, quote, accepted) => {
  const segments = [segment(0, text)];
  const options = { ...notesOptions, language: "tr" } as const;
  send.mockReturnValue(
    completion(
      JSON.stringify({
        title: "Toplantı",
        sum: [{ s: "s0", q: quote, t: text }],
        key: [],
        dec: [],
        act: [],
        tags: [],
      }),
    ),
  );

  const result = provider.generate({ ...notesJob, segments, options }, signal());
  if (accepted) {
    // Return the original source span, including its original punctuation and case.
    const exact = text.includes(quote) ? quote : "“Ölçüğü düşün.”";
    const evidence = [{ segment_id: segments[0]!.id, segment_index: 0, quote: exact }];
    await expect(result).resolves.toMatchObject({
      output: { summary: { items: [{ text: exact, evidence }] }, chapters: [{ evidence }] },
    });
    expect(send).toHaveBeenCalledTimes(1);
  } else {
    await expect(result).rejects.toMatchObject({
      code: "ai_invalid_output",
      citationInvalid: true,
    });
    expect(send).toHaveBeenCalledTimes(2);
  }
});

it("discards an earlier valid provider chunk when a later chunk reaches the cap", async () => {
  const segments = Array.from({ length: 3 }, (_, index) =>
    segment(index, "Venue details remain available. ".repeat(36)),
  );
  const firstChunk = deterministicNotes([segments[0]!], notesOptions);
  send
    .mockReturnValueOnce(completion(JSON.stringify(firstChunk)))
    .mockReturnValueOnce(completion(truncatedNotes, "length", 512));
  const finish = vi.fn<Queue["finish"]>(async () => true);
  const saveWindow = vi.fn<Queue["saveWindow"]>(async () => true);
  const lease = {
    ...notesJob,
    segments,
    coverage_segments: segments.length,
    windows: [
      {
        window_index: 0,
        first_segment_index: 0,
        last_segment_index: 2,
        segment_count: segments.length,
        segments,
      },
    ],
  };

  await runOne(
    {
      acquire: async () => lease,
      dispatch: async () => true,
      heartbeat: async () => true,
      saveWindow,
      finish,
    },
    signal(),
    () => provider,
  );

  // Provider chunks form one queue window. The first valid chunk cannot be
  // saved as that window or published as the final Notes.
  expect(send).toHaveBeenCalledTimes(2);
  expect(saveWindow).not.toHaveBeenCalled();
  expect(finish.mock.calls).toEqual([[notesJob.id, expect.any(String), "INVALID_OUTPUT"]]);
});
