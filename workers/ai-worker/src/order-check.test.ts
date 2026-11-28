import { describe, expect, it } from "vitest";
import type { Chat } from "./chat.js";
import { answersDisagree } from "./order-check.js";

const chat = (...ids: string[][]): Chat => ({
  version: "chat-v1",
  language: "en",
  items: ids.map((group) => ({
    text: `The selected option is ${group.map((id) => `option-${id}xx`).join(" and ")}.`,
    score: 90,
    evidence: group.map((id) => ({ segment_id: id, segment_index: 0, start_ms: 0, quote: "q" })),
  })),
});

const answer = (id: string, text: string, language: Chat["language"] = "en"): Chat => {
  const result = chat([id]);
  result.items[0]!.text = text;
  return { ...result, language };
};

describe("answersDisagree", () => {
  it("flags answers that cite entirely different segments", () => {
    expect(answersDisagree(chat(["a"]), chat(["b"]))).toBe(true);
    expect(answersDisagree(chat(["a", "b"]), chat(["c"]))).toBe(true);
  });

  it("accepts answers that share any cited segment", () => {
    expect(answersDisagree(chat(["a"]), chat(["a"]))).toBe(false);
    expect(answersDisagree(chat(["a"], ["b"]), chat(["b"]))).toBe(false);
    expect(answersDisagree(chat(["a", "b"]), chat(["b", "c"]))).toBe(false);
  });

  it("never treats an empty second answer as disagreement", () => {
    expect(answersDisagree(chat(["a"]), chat())).toBe(false);
    expect(answersDisagree(chat(), chat(["a"]))).toBe(false);
  });

  it("agrees when different citations repeat the same fact", () => {
    expect(
      answersDisagree(
        answer("a", "The desktop release is on Monday."),
        answer("b", "Desktop release is Monday."),
      ),
    ).toBe(false);
  });

  it("distinguishes the desktop and mobile releases", () => {
    expect(
      answersDisagree(
        answer("a", "The desktop release is Monday."),
        answer("b", "The mobile release is Friday."),
      ),
    ).toBe(true);
  });

  it.each([
    ["25", "250"],
    ["-5", "5"],
    ["2.5", "2.50"],
    [".5", "5"],
  ])("distinguishes numeric values %s and %s", (a, b) => {
    expect(
      answersDisagree(
        answer("a", `The budget is ${a} credits.`),
        answer("b", `The budget is ${b} credits.`),
      ),
    ).toBe(true);
  });

  it("agrees across Turkish inflection", () => {
    expect(
      answersDisagree(
        answer("a", "Mobil uygulama yayını 20 Ocak'ta.", "tr"),
        answer("b", "Mobil uygulamanın yayını 20 Ocak'ta.", "tr"),
      ),
    ).toBe(false);
  });
});
