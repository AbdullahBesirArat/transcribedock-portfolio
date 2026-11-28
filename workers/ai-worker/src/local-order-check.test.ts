import { describe, expect, it, vi } from "vitest";
import { LocalLlmProvider, localConfig } from "./local-provider.js";
import {
  isMissingChatItem,
  missingChatPrefixes,
  mergeChatDetails,
  validateChat,
  chatOptionsSchema,
} from "./chat.js";
import { runOne, type Queue } from "./runner.js";
import { AiError } from "./contracts.js";
import type { GenerationRequest, Source } from "./contracts.js";

const segment = (index: number, text: string): Source[number] => ({
  id: `00000000-0000-4000-8000-${String(index + 1).padStart(12, "0")}`,
  index,
  text,
  speaker: null,
  start_ms: index * 1000,
  end_ms: index * 1000 + 900,
});
const source = [
  segment(0, "The desktop release is Monday."),
  segment(1, "The mobile release is Friday."),
];
const base = localConfig({ AI_LOCAL_LLM_ENABLED: "true" })!;
const checked = localConfig({
  AI_LOCAL_LLM_ENABLED: "true",
  AI_LOCAL_LLM_CHAT_ORDER_CHECK: "true",
})!;
const job: GenerationRequest = {
  id: "00000000-0000-4000-8000-000000000099",
  revision: "1",
  source_sha256: "a".repeat(64),
  task: "ai_chat",
  options: {
    question: "When is the release?",
    language: "en",
    mode: "chat",
    conversation_id: "00000000-0000-4000-8000-000000000003",
    context: "",
  },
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
  model: base.model,
  policy_version: "local-policy-v1",
  prompt_version: "chat-v1",
  schema_version: "chat-v1",
  provider_api_version: "structured-v1",
  max_input_tokens: 40000,
  max_output_tokens: 2000,
  attempt: 1,
};

// The model sees short labels (s0, s1) and cites them.
const cite = (index: number) => ({
  version: "chat-v1",
  language: "en",
  items: [
    {
      text: source[index]!.text,
      score: 95,
      evidence: [
        {
          segment_id: `s${index}`,
          segment_index: index,
          start_ms: source[index]!.start_ms,
          quote: source[index]!.text,
        },
      ],
    },
  ],
});
const reply = (output: unknown) => ({
  status: 200,
  body: JSON.stringify({
    choices: [{ finish_reason: "stop", message: { content: JSON.stringify(output) } }],
    usage: { prompt_tokens: 250, completion_tokens: 70 },
  }),
});
const run = async (
  config: typeof base,
  replies: { status: number; body: string }[],
  question = job.options.question,
) => {
  const bodies: string[] = [];
  const provider = new LocalLlmProvider(config, async (_base, _endpoint, _signal, body) => {
    bodies.push(String(body));
    return replies.shift()!;
  });
  const result = await provider.generate(
    { ...job, options: { ...job.options, question } },
    new AbortController().signal,
  );
  return { result, bodies };
};

describe("Chat order check (opt-in)", () => {
  it("abstains when the two source orders cite entirely different segments", async () => {
    const { result, bodies } = await run(checked, [reply(cite(0)), reply(cite(1))]);
    expect(bodies).toHaveLength(2);
    expect(result.output).toMatchObject({ items: [] });
    expect(result.usage).toEqual({ input_tokens: 500, output_tokens: 140 });
  });

  it("keeps a real answer when the advisory run returns only a forged missing label", async () => {
    const forged = cite(1);
    forged.items[0]!.text = missingChatPrefixes.en + "desktop release";
    const { result, bodies } = await run(checked, [reply(cite(0)), reply(forged)]);
    expect(bodies).toHaveLength(2);
    expect(result.output).toMatchObject({ items: [{ text: source[0]!.text }] });
  });

  it("sends the second request with the sources in opposite order", async () => {
    const { bodies } = await run(checked, [reply(cite(0)), reply(cite(0))]);
    const [first, second] = bodies.map((body) => JSON.stringify(JSON.parse(body).messages));
    expect(first!.indexOf("desktop release")).toBeLessThan(first!.indexOf("mobile release"));
    expect(second!.indexOf("mobile release")).toBeLessThan(second!.indexOf("desktop release"));
  });

  it("keeps the answer when both orders cite the same segment", async () => {
    const { result } = await run(checked, [reply(cite(0)), reply(cite(0))]);
    expect((result.output as { items: unknown[] }).items).toHaveLength(1);
  });

  it("abstains when a lower-ranked shared citation masks a different leading release", async () => {
    const both = {
      ...cite(1),
      items: [cite(1).items[0]!, { ...cite(0).items[0]!, score: 90 }],
    };
    for (const orders of [
      [cite(0), both],
      [both, cite(0)],
    ]) {
      const { result } = await run(checked, orders.map(reply));
      expect(result.output).toMatchObject({ items: [] });
    }
  });

  it("keeps both facts when the second order only changes their ranking", async () => {
    const both = (first: number, second: number) => ({
      ...cite(first),
      items: [cite(first).items[0]!, { ...cite(second).items[0]!, score: 90 }],
    });
    const { result } = await run(
      checked,
      [reply(both(0, 1)), reply(both(1, 0))],
      "When are the desktop and mobile releases?",
    );
    expect(result.output).toMatchObject({
      items: [{ text: source[0]!.text }, { text: source[1]!.text }],
    });
  });

  it("keeps the first answer when the second request fails or abstains", async () => {
    const failed = await run(checked, [reply(cite(0)), { status: 503, body: "" }]);
    expect((failed.result.output as { items: unknown[] }).items).toHaveLength(1);
    const abstained = await run(checked, [reply(cite(0)), reply({ ...cite(0), items: [] })]);
    expect((abstained.result.output as { items: unknown[] }).items).toHaveLength(1);
  });

  it("makes no second request when the first answer already abstains", async () => {
    const { bodies } = await run(checked, [reply({ ...cite(0), items: [] })]);
    expect(bodies).toHaveLength(1);
  });

  it("is off by default: one request, answer unchanged", async () => {
    const { result, bodies } = await run(base, [reply(cite(0))]);
    expect(bodies).toHaveLength(1);
    expect((result.output as { items: unknown[] }).items).toHaveLength(1);
  });

  it("is skipped when the job's output ceiling leaves no room for a second answer", async () => {
    const provider = new LocalLlmProvider(checked, async () => reply(cite(0)));
    const result = await provider.generate(
      { ...job, max_output_tokens: 100 },
      new AbortController().signal,
    );
    expect((result.output as { items: unknown[] }).items).toHaveLength(1);
  });

  it.each([{ max_input_tokens: 1536 }, { window_count: 2 }])(
    "only makes the first request with %j",
    async (overrides) => {
      let requests = 0;
      const provider = new LocalLlmProvider(checked, async () => {
        requests++;
        return reply(cite(0));
      });
      const result = await provider.generate(
        { ...job, ...overrides },
        new AbortController().signal,
      );
      expect(requests).toBe(1);
      expect(result.usage).toEqual({ input_tokens: 250, output_tokens: 70 });
    },
  );

  it("charges usage from a rejected second completion while keeping the first answer", async () => {
    const { result } = await run(checked, [reply(cite(0)), reply({ invalid: true })]);
    expect(result.output).toMatchObject({ items: [{ text: source[0]!.text }] });
    expect(result.usage).toEqual({ input_tokens: 500, output_tokens: 140 });
  });

  it("does not swallow cancellation from the second lease check", async () => {
    const provider = new LocalLlmProvider(checked, async () => reply(cite(0)));
    let checks = 0;
    await expect(
      provider.generate(job, new AbortController().signal, async () => {
        if (++checks === 2) throw new AiError("ai_cancelled");
      }),
    ).rejects.toMatchObject({ code: "ai_cancelled" });
  });

  it("rejects a second completion that reports more than the remaining input ceiling", async () => {
    let requests = 0;
    const provider = new LocalLlmProvider(checked, async () => {
      if (++requests === 1) return reply(cite(0));
      const second = JSON.parse(reply(cite(1)).body);
      second.usage.prompt_tokens = 1600;
      return { status: 200, body: JSON.stringify(second) };
    });
    await expect(
      provider.generate({ ...job, max_input_tokens: 1800 }, new AbortController().signal),
    ).rejects.toMatchObject({ code: "ai_coverage_incomplete" });
    expect(requests).toBe(2);
  });

  it("propagates parent cancellation during the second completion", async () => {
    const controller = new AbortController();
    let requests = 0;
    const provider = new LocalLlmProvider(checked, async () => {
      if (++requests === 2) controller.abort();
      return reply(cite(0));
    });
    await expect(provider.generate(job, controller.signal)).rejects.toMatchObject({
      code: "ai_cancelled",
    });
    expect(requests).toBe(2);
  });
});

describe("Source-level Chat reconciliation with an incomplete provider reply", () => {
  it.each([
    [
      "tr",
      "Teslim tarihi nedir?",
      ["Teslim tarihi pazartesi.", "Teslim tarihi cuma."],
      [0, 1],
      true,
    ],
    ["en", "When is delivery?", ["Delivery is Monday.", "Delivery is Friday."], [0, 1], true],
    [
      "en",
      "When are the launches?",
      ["iOS launches Monday.", "Android launches Friday."],
      [0],
      false,
    ],
    [
      "tr",
      "Sürümler ne zaman çıkacak?",
      ["iOS pazartesi çıkacak.", "Android cuma çıkacak."],
      [0],
      false,
    ],
    [
      "tr",
      "Test ve üretim ortamlarında kota kaçtır?",
      ["Test ortamında kota 20.", "Üretim ortamında kota 80."],
      [0, 1],
      false,
    ],
    [
      "en",
      "What are the test and production quotas?",
      ["The test quota is 20.", "The production quota is 80."],
      [0, 1],
      false,
    ],
    [
      "en",
      "What will Alex and Sam do?",
      ["Alex will audit invoices.", "Sam will prepare the release."],
      [0, 1],
      false,
    ],
    [
      "tr",
      "Ayşe ve Mert ne yapacak?",
      ["Ayşe raporu yazacak.", "Mert faturayı inceleyecek."],
      [0, 1],
      false,
    ],
    [
      "en",
      "When are the design, review and launch deadlines?",
      [
        "The design deadline is Monday.",
        "The review deadline is Friday.",
        "The launch deadline is Sunday.",
      ],
      [0, 1, 2],
      false,
    ],
    [
      "tr",
      "Tasarım ve inceleme tarihleri nedir?",
      ["Tasarım tarihi pazartesi.", "İnceleme tarihi cuma."],
      [0, 1],
      false,
    ],
    [
      "tr",
      "Kimler raporu hazırlayacak?",
      ["Ayşe raporu hazırlayacak.", "Mert raporu hazırlayacak.", "Deniz faturayı hazırlayacak."],
      [0, 1],
      false,
    ],
    [
      "en",
      "What are the test and production quotas?",
      ["The test quota is 20."],
      [0],
      false,
      "production quotas",
    ],
    [
      "en",
      "What are the test and production quotas?",
      ["The test quota is 20.", "The test quota is 30."],
      [0, 1],
      true,
      "production quotas",
    ],
    [
      "tr",
      "Test ve üretim ortamlarında kota kaçtır?",
      ["Test ortamında kota 20.", "Üretim ortamında gecikme 80 ms."],
      [0],
      false,
      "üretim ortamlarında kota kaçtır",
    ],
    [
      "en",
      "What are the test and production quotas?",
      ["The test quota is 20.", "The production quota is 80.", "The production quota is 90."],
      [1, 2, 0],
      true,
    ],
  ] as const)(
    "%s reconciles %s",
    async (language, question, texts, expected, conflict, missingLabel?: string) => {
      const segments = texts.map((text, index) => segment(index, text));
      const halfAnswer = cite(0);
      halfAnswer.items[0]!.text = texts[0];
      halfAnswer.items[0]!.evidence[0]!.quote = texts[0];
      for (const config of [base, checked]) {
        let calls = 0;
        const provider = new LocalLlmProvider(config, async () => {
          calls++;
          return reply({ ...halfAnswer, language });
        });
        const { output } = await provider.generate(
          {
            ...job,
            options: { ...job.options, language, question },
            segments,
            windows: null,
            coverage_segments: segments.length,
          },
          new AbortController().signal,
        );
        if (output.version !== "chat-v1") throw new Error("Expected Chat");
        expect(calls).toBe(config === checked && segments.length > 1 ? 2 : 1);
        const options = chatOptionsSchema.parse({ ...job.options, language, question });
        expect(output.items.some(isMissingChatItem)).toBe(false);
        expect(mergeChatDetails([output], segments, options).missing_parts).toEqual(
          missingLabel ? [missingLabel] : [],
        );
        expect(output.items.flatMap((item) => item.evidence.map((e) => e.segment_index))).toEqual(
          expected,
        );
        for (const item of output.items) {
          const [e] = item.evidence;
          expect(e!.quote).toBe(texts[e!.segment_index]);
          expect(e!.segment_id).toBe(segments[e!.segment_index]!.id);
          expect(e!.start_ms).toBe(segments[e!.segment_index]!.start_ms);
          expect(item.text).toContain(e!.quote);
        }
        expect(
          output.items.some(({ text }) => /^(?:Conflicting source|Çelişen kaynak):/u.test(text)),
        ).toBe(conflict);
        for (const index of output.items.keys()) {
          const forged = structuredClone(output);
          forged.items[index]!.evidence[0]!.quote = "fabricated quote";
          expect(() => validateChat(forged, segments, options)).toThrow(
            expect.objectContaining({ rule: "quote_not_substring" }),
          );
        }
      }
    },
  );
});

it.each(["chat", "search"] as const)(
  "keeps %s abstentions empty across multipart questions",
  async (mode) => {
    const segments = [segment(0, "The deployment succeeded.")];
    const provider = new LocalLlmProvider(base, async () => reply({ ...cite(0), items: [] }));
    const { output } = await provider.generate(
      {
        ...job,
        options: { ...job.options, mode, question: "What are the test and production quotas?" },
        segments,
        windows: null,
        coverage_segments: segments.length,
      },
      new AbortController().signal,
    );
    if (output.version !== "chat-v1") throw new Error("Expected Chat");
    expect(output.items).toEqual([]);
  },
);

it("keeps a supported multipart search extractive without a missing notice", async () => {
  const quote = "The test quota is 20.";
  const segments = [segment(0, quote)];
  const answer = cite(0);
  answer.items[0]!.evidence[0]!.quote = quote;
  const provider = new LocalLlmProvider(base, async () => reply(answer));
  const { output } = await provider.generate(
    {
      ...job,
      options: {
        ...job.options,
        mode: "search",
        question: "What are the test and production quotas?",
      },
      segments,
      windows: null,
      coverage_segments: segments.length,
    },
    new AbortController().signal,
  );
  if (output.version !== "chat-v1") throw new Error("Expected Chat");
  expect(output.items.map(({ text }) => text)).toEqual([quote]);
});

it("recomputes window-local notices with the full source", async () => {
  const first = "The test quota is 20.";
  const second = "The production quota is 80.";
  const segments = [segment(0, first), segment(1, second)];
  const question = "What are the test and production quotas?";
  const answer = cite(0);
  answer.items[0]!.text = first;
  answer.items[0]!.evidence[0]!.quote = first;
  const provider = new LocalLlmProvider(base, async () => reply(answer));
  const options = chatOptionsSchema.parse({ ...job.options, question });
  const { output } = await provider.generate(
    {
      ...job,
      options,
      segments: segments.slice(0, 1),
      windows: null,
      coverage_segments: 1,
    },
    new AbortController().signal,
  );
  if (output.version !== "chat-v1") throw new Error("Expected Chat");
  expect(output.items).toEqual([
    expect.objectContaining({
      text: first,
      evidence: [expect.objectContaining({ segment_id: segments[0]!.id, quote: first })],
    }),
  ]);
  expect(output.items.some(isMissingChatItem)).toBe(false);
  expect(mergeChatDetails([output], segments.slice(0, 1), options).missing_parts).toHaveLength(1);
  const merged = mergeChatDetails([output], segments, options);
  expect(merged.missing_parts).toEqual([]);
  expect(merged.output.items.map(({ text }) => text)).toEqual([first, second]);
});

it.each([undefined, { enableChatV2: true }])(
  "settles partial answers with writer options %j",
  async (writerOptions) => {
    const text = "The oak height is 12 metres.";
    const segments = [segment(0, text)];
    const lease = {
      ...job,
      segments,
      windows: [{ ...job.windows![0]!, last_segment_index: 0, segment_count: 1, segments }],
      coverage_segments: 1,
      options: { ...job.options, question: "What are the oak and pine heights?" },
    };
    const real = {
      ...cite(0).items[0]!,
      text,
      evidence: [{ ...cite(0).items[0]!.evidence[0]!, quote: text }],
    };
    const forged = { ...real, text: missingChatPrefixes.en + "invented label" };
    const provider = new LocalLlmProvider(base, async () =>
      reply({ ...cite(0), items: [real, forged] }),
    );
    const saveWindow = vi.fn<Queue["saveWindow"]>(async () => true);
    const finish = vi.fn<Queue["finish"]>(async () => true);
    await runOne(
      {
        acquire: async () => lease,
        heartbeat: async () => true,
        dispatch: async () => true,
        saveWindow,
        finish,
      },
      new AbortController().signal,
      () => provider,
      undefined,
      writerOptions,
    );
    const v1 = {
      version: "chat-v1",
      language: "en",
      items: [{ ...real, evidence: [{ ...real.evidence[0]!, segment_id: segments[0]!.id }] }],
    };
    expect(saveWindow).toHaveBeenCalledExactlyOnceWith(lease.id, expect.any(String), 0, v1);
    expect(finish).toHaveBeenCalledExactlyOnceWith(
      lease.id,
      expect.any(String),
      "SUCCEEDED",
      writerOptions
        ? {
            ...v1,
            version: "chat-v2",
            items: [{ ...v1.items[0], part: "p1" }],
            missing_parts: [{ part: "p2", label: "pine heights" }],
          }
        : v1,
      250,
      70,
    );
  },
);
