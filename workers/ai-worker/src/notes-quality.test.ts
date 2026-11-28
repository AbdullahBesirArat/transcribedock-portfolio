import { describe, expect, it } from "vitest";
import { missingChatPrefixes, type Chat } from "./chat.js";
import type { Source } from "./contracts.js";
import { chatClaims, checkClaim, measureQuality, reviewPack, type Claim } from "./notes-quality.js";

const seg = (index: number, text: string, speaker: string | null = null): Source[number] => ({
  id: `00000000-0000-4000-8000-${String(index + 1).padStart(12, "0")}`,
  index,
  text,
  speaker,
  start_ms: index * 1000,
  end_ms: index * 1000 + 900,
});
const tr = [
  seg(0, "Test ekibi ödeme ekranında üç kritik hata buldu."),
  seg(1, "Karar olarak yayın tarihini 20 Ocak'a erteliyoruz."),
  seg(2, "Bütçe için ek ödenek talep etmeyeceğiz."),
  seg(3, "Pazarlama ekibi duyuru metnini önümüzdeki hafta hazırlayacak."),
];
const claim = (text: string, ...at: number[]): Claim => ({
  section: "key_points",
  text,
  evidence: at.map((i) => ({ segment_id: tr[i]!.id, quote: tr[i]!.text })),
});

describe("checkClaim", () => {
  it("accepts a faithful Turkish paraphrase with inflected words", () => {
    const result = checkClaim(claim("Yayın tarihi 20 Ocak'a ertelendi.", 1), tr, "tr");
    expect(result.status).toBe("supported");
  });

  it("flags a changed number", () => {
    const result = checkClaim(claim("Yayın tarihi 25 Ocak'a ertelendi.", 1), tr, "tr");
    expect(result.status).toBe("unsupported");
    expect(result.unsupported_numbers).toContain("25");
  });

  it("flags an inverted Turkish negation and an inverted English one", () => {
    expect(checkClaim(claim("Bütçe için ek ödenek talep edeceğiz.", 2), tr, "tr").status).toBe(
      "unsupported",
    );
    const en = [seg(0, "We will not extend the deadline.")];
    const flipped: Claim = {
      section: "decisions",
      text: "We will extend the deadline.",
      evidence: [{ segment_id: en[0]!.id, quote: en[0]!.text }],
    };
    expect(checkClaim(flipped, en, "en").negation_mismatch).toBe(true);
  });

  it("accepts a Turkish negation paraphrase and consonant-mutated stems", () => {
    const result = checkClaim(claim("Ek ödenek talebi yapılmayacak.", 2), tr, "tr");
    expect(result.negation_mismatch).toBe(false);
    expect(result.status).not.toBe("unsupported");
  });

  it("leaves an abstract chapter title for the reviewer instead of calling it unsupported", () => {
    const title: Claim = { ...claim("Planlanan İşler", 3), section: "chapters" };
    expect(checkClaim(title, tr, "tr").status).toBe("weak");
    const invented: Claim = { ...claim("25 Ocak Planı", 1), section: "chapters" };
    expect(checkClaim(invented, tr, "tr").status).toBe("unsupported");
  });

  it("flags a claim whose words are not in the cited segment", () => {
    const result = checkClaim(claim("Ekip yeni bir sunucu satın aldı.", 3), tr, "tr");
    expect(result.status).toBe("unsupported");
  });

  it("flags an invented name", () => {
    const result = checkClaim(claim("Test ekibi, Mehmet tarafından üç hata buldu.", 0), tr, "tr");
    expect(result.unsupported_names).toContain("mehmet");
    expect(result.status).toBe("weak");
  });

  it("does not let a number match inside a larger number", () => {
    const en = [seg(0, "The budget is 200 credits.")];
    const wrong: Claim = {
      section: "key_points",
      text: "The budget is 20 credits.",
      evidence: [{ segment_id: en[0]!.id, quote: en[0]!.text }],
    };
    expect(checkClaim(wrong, en, "en").unsupported_numbers).toEqual(["20"]);
  });
});

describe("measureQuality", () => {
  it("reports coverage and never marks human review as passed", () => {
    const report = measureQuality([claim("Yayın tarihi 20 Ocak'a ertelendi.", 1)], tr, "tr");
    expect(report.automatic_checks).toBe("PASS");
    expect(report.human_review).toBe("PENDING");
    expect(report.segments_cited_ratio).toBe(0.25);
    expect(report.uncovered_segments).toEqual([0, 2, 3]);
  });

  it("fails automatic checks when any claim is unsupported", () => {
    const report = measureQuality([claim("Yayın tarihi 25 Ocak'a ertelendi.", 1)], tr, "tr");
    expect(report.automatic_checks).toBe("FAIL");
    expect(report.unsupported_claims).toBe(1);
  });
});

describe("reviewPack", () => {
  it("includes fidelity hints without changing the lexical verdict or reviewer columns", () => {
    const source = [seg(0, "The team must repair 3 defects by Friday.")];
    const claims = [
      {
        section: "action_items",
        text: "The team will repair the defects.",
        evidence: [{ segment_id: source[0]!.id, quote: source[0]!.text }],
      },
    ];
    const report = measureQuality(claims, source, "en");
    expect(report.claims[0]?.fidelity_hints).toEqual(["modality", "omitted_number_or_date"]);
    expect(
      reviewPack([{ case_id: "drift", task: "ai_notes", language: "en", source, claims, report }]),
    ).toContain("Fidelity hints: #1 modality, #1 omitted_number_or_date.");
  });

  it("leaves every reviewer column empty", () => {
    const claims = [claim("Yayın tarihi 20 Ocak'a ertelendi.", 1)];
    const pack = reviewPack([
      {
        case_id: "c1",
        task: "ai_notes",
        language: "tr",
        source: tr,
        claims,
        report: measureQuality(claims, tr, "tr"),
      },
    ]);
    expect(pack).toContain("| 1 | key_points | Yayın tarihi 20 Ocak'a ertelendi. |");
    expect(pack).toMatch(/supported \(1\) \| {2}\| {2}\|/);
    expect(pack).not.toMatch(/Reviewer verdict.*PASS/);
  });
});

it("keeps borrowed notice citations out of the exported claim table", () => {
  const [segment, sibling] = tr;
  const answer = {
    text: segment!.text,
    score: 100,
    evidence: [{ segment_id: segment!.id, segment_index: 0, start_ms: 0, quote: segment!.text }],
  };
  const missing = missingChatPrefixes.tr + "sonraki adım";
  const chat: Chat = {
    version: "chat-v1",
    language: "tr",
    items: [
      answer,
      {
        ...answer,
        text: missing,
        evidence: [
          { segment_id: sibling!.id, segment_index: 1, start_ms: 1000, quote: sibling!.text },
        ],
      },
    ],
  };
  const claims = chatClaims(chat);
  expect(claims).toEqual([{ section: "answer", text: answer.text, evidence: answer.evidence }]);
  const pack = reviewPack([
    {
      case_id: "partial-answer",
      task: "ai_chat",
      language: "tr",
      source: tr,
      claims,
      missing_parts: [missing],
      report: measureQuality(claims, tr, "tr"),
    },
  ]);
  expect(pack).toContain("- " + missing);
  expect(pack.split("\n").filter((line) => line.startsWith("| 1 |"))).toHaveLength(1);
  expect(pack).not.toContain("| 2 |");
});
