import { isMissingChatItem, type Chat } from "./chat.js";
import type { Source } from "./contracts.js";
import type { Notes } from "./notes.js";
import { checkFidelity, type FidelityIssue } from "./notes-fidelity.js";

// Deterministic, offline quality checks for generated Notes and Chat answers. They are lexical
// proxies: a claim is "supported" when its numbers, names and content words are found in the
// segments it cites, and nothing here reads meaning. A pass is therefore evidence against
// invented facts, not proof the note is faithful or complete, so every result carries
// `human_review: "PENDING"` and the review pack (reviewPack) is what a person signs off.

export type Language = "tr" | "en";
type Evidence = { segment_id: string; quote: string };
export type Claim = { section: string; text: string; evidence: Evidence[] };

const STOP: Record<Language, ReadonlySet<string>> = {
  tr: new Set(
    "ve bir bu şu o için ile de da ki mi mı gibi ama veya olarak daha çok en ise ne bütün her".split(
      " ",
    ),
  ),
  en: new Set(
    "the an and of to in on for is are was were be been that this with as at by it its or but from".split(
      " ",
    ),
  ),
};
const NEGATION_WORDS: Record<Language, ReadonlySet<string>> = {
  tr: new Set(["değil", "yok", "hayır", "asla", "hiç"]),
  en: new Set(["not", "no", "never", "cannot", "without", "nor"]),
};
// Negated Turkish verb stems: -me/-ma followed by a tense suffix (etmeyeceğiz, yapılmayacak, gelmiyor).
const TR_NEGATED_VERB = /(?:me|ma)(?:y[ae]c[ae][kğg]|yor|d[ıiuü]|z|m[ae]k|m[ıiuü]ş)/u;

const locale = (language: Language) => (language === "tr" ? "tr" : "en");
export function words(text: string, language: Language): string[] {
  return (text.normalize("NFC").match(/[\p{L}\p{N}]+/gu) ?? []).map((word) =>
    word.toLocaleLowerCase(locale(language)),
  );
}
// Turkish is agglutinative ("etiket", "etiketini"); a 5-letter stem treats them as one word for
// both languages. Numbers stay whole so "20" never matches "200".
// Turkish also mutates final consonants (talep, talebi), so its stem is one letter shorter.
const stemOf = (word: string, language: Language) =>
  /^\p{N}+$/u.test(word) ? word : word.slice(0, language === "tr" ? 4 : 5);
export const contentWords = (text: string, language: Language) =>
  words(text, language)
    .filter((word) => word.length >= 3 || /^\p{N}+$/u.test(word))
    .filter((word) => !STOP[language].has(word));
const contentStems = (text: string, language: Language) =>
  contentWords(text, language).map((word) => stemOf(word, language));
export const hasNegation = (text: string, language: Language) =>
  words(text, language).some(
    (word) =>
      NEGATION_WORDS[language].has(word) || (language === "tr" && TR_NEGATED_VERB.test(word)),
  ) ||
  (language === "en" && /n['’]t\b/iu.test(text));

export type ClaimResult = {
  section: string;
  text: string;
  support_ratio: number;
  unsupported_numbers: string[];
  unsupported_names: string[];
  negation_mismatch: boolean;
  fidelity_hints: FidelityIssue[];
  status: "supported" | "weak" | "unsupported";
};

export function checkClaim(claim: Claim, source: Source, language: Language): ClaimResult {
  const byId = new Map(source.map((segment) => [segment.id, segment.text]));
  const cited = claim.evidence.map((e) => byId.get(e.segment_id) ?? "").join(" ");
  const citedStems = new Set(contentStems(cited, language));
  const claimWords = words(claim.text, language);
  const stems = contentStems(claim.text, language);
  const found = stems.filter((stem) => citedStems.has(stem));
  const numbers = claimWords.filter((word) => /^\p{N}+$/u.test(word) && !citedStems.has(word));
  // Capitalized words after the first are names or acronyms; they must come from the source.
  const names = (claim.text.normalize("NFC").match(/[\p{L}\p{N}]+/gu) ?? [])
    .slice(1)
    .filter((word) => /^\p{Lu}/u.test(word))
    .map((word) => word.toLocaleLowerCase(locale(language)))
    .filter((word) => !citedStems.has(stemOf(word, language)));
  const ratio = stems.length === 0 ? 1 : found.length / stems.length;
  const negation = hasNegation(claim.text, language) !== hasNegation(cited, language);
  // A chapter title is a short label ("Action Required"), not a statement: word overlap and
  // negation say little about it, so only an invented number marks it unsupported. Anything else
  // that does not match lexically is left as "weak" for the human reviewer.
  const label = claim.section === "chapters";
  const fidelity =
    label || claim.section === "answer"
      ? { rejected: [], hints: [] }
      : checkFidelity(
          claim.text,
          claim.evidence.map((e) => e.quote),
          language,
        );
  const status =
    numbers.length > 0 || (!label && (negation || ratio < 0.25))
      ? "unsupported"
      : names.length > 0 || negation || ratio < 0.75
        ? "weak"
        : "supported";
  return {
    section: claim.section,
    text: claim.text,
    support_ratio: Number(ratio.toFixed(2)),
    unsupported_numbers: numbers,
    unsupported_names: names,
    negation_mismatch: negation,
    fidelity_hints: [...fidelity.rejected, ...fidelity.hints],
    status,
  };
}

export function notesClaims(notes: Notes): Claim[] {
  const grounded = (section: string, items: { text: string; evidence: Evidence[] }[]) =>
    items.map((item) => ({ section, text: item.text, evidence: item.evidence }));
  return [
    ...grounded("summary", notes.summary.items),
    ...grounded("key_points", notes.key_points),
    ...grounded("decisions", notes.decisions),
    ...grounded("action_items", notes.action_items),
    ...notes.chapters.map((c) => ({ section: "chapters", text: c.title, evidence: c.evidence })),
  ];
}

export function chatClaims(chat: Chat): Claim[] {
  return chat.items
    .filter((item) => !isMissingChatItem(item))
    .map((item) => ({
      section: "answer",
      text: item.text,
      evidence: item.evidence,
    }));
}

export type QualityReport = {
  claims: ClaimResult[];
  unsupported_claims: number;
  weak_claims: number;
  segments_cited_ratio: number;
  content_recall: number;
  uncovered_segments: number[];
  automatic_checks: "PASS" | "FAIL";
  human_review: "PENDING";
};

export function measureQuality(claims: Claim[], source: Source, language: Language): QualityReport {
  const results = claims.map((claim) => checkClaim(claim, source, language));
  const citedIds = new Set(claims.flatMap((claim) => claim.evidence.map((e) => e.segment_id)));
  const noteStems = new Set(claims.flatMap((claim) => contentStems(claim.text, language)));
  const sourceStems = new Set(source.flatMap((s) => contentStems(s.text, language)));
  const covered = [...sourceStems].filter((stem) => noteStems.has(stem)).length;
  const uncovered = source
    .filter((segment) => {
      if (citedIds.has(segment.id)) return false;
      const own = new Set(contentStems(segment.text, language));
      return [...own].filter((stem) => noteStems.has(stem)).length / Math.max(own.size, 1) < 0.3;
    })
    .map((segment) => segment.index);
  const unsupported = results.filter((r) => r.status === "unsupported").length;
  return {
    claims: results,
    unsupported_claims: unsupported,
    weak_claims: results.filter((r) => r.status === "weak").length,
    segments_cited_ratio: Number((citedIds.size / Math.max(source.length, 1)).toFixed(2)),
    content_recall: Number((covered / Math.max(sourceStems.size, 1)).toFixed(2)),
    uncovered_segments: uncovered,
    automatic_checks: unsupported === 0 ? "PASS" : "FAIL",
    human_review: "PENDING",
  };
}

export type ReviewCase = {
  case_id: string;
  task: string;
  language: Language;
  question?: string;
  missing_parts?: string[];
  source: Source;
  claims: Claim[];
  report: QualityReport;
};

const cell = (text: string) => text.replaceAll("|", "\\|").replaceAll("\n", " ");

// A person fills the empty verdict columns; nothing here is ever marked as passed on their behalf.
export function reviewPack(cases: ReviewCase[]): string {
  const lines = [
    "# Human review pack (synthetic data)",
    "",
    "For each claim, mark exactly one verdict: `supported` (the cited text says it), `partial`",
    "(true but overstated or missing a condition) or `unsupported` (not in the cited text).",
    "Then note important source content the notes leave out. Automatic columns are lexical hints only.",
    "",
  ];
  for (const item of cases) {
    lines.push(`## ${item.case_id} (${item.task}, ${item.language})`, "");
    if (item.question) lines.push(`Question: ${item.question}`, "");
    if (item.missing_parts?.length)
      lines.push(...item.missing_parts.map((part) => "- " + cell(part)), "");
    lines.push("Source:", "");
    for (const s of item.source)
      lines.push(`${s.index}. ${s.speaker ? `[${s.speaker}] ` : ""}${s.text}`);
    lines.push(
      "",
      `Automatic checks: ${item.report.automatic_checks}; unsupported ${item.report.unsupported_claims}, weak ${item.report.weak_claims}; ` +
        `segments cited ${item.report.segments_cited_ratio}; content recall ${item.report.content_recall}; ` +
        `uncovered segments: ${item.report.uncovered_segments.join(", ") || "none"}.`,
      "",
      "| # | Section | Claim | Cited quote(s) | Auto | Reviewer verdict | Reviewer note |",
      "|---|---|---|---|---|---|---|",
    );
    item.claims.forEach((claim, index) => {
      const result = item.report.claims[index]!;
      lines.push(
        `| ${index + 1} | ${claim.section} | ${cell(claim.text)} | ${cell(claim.evidence.map((e) => e.quote).join(" / "))} | ${result.status} (${result.support_ratio}) |  |  |`,
      );
    });
    const fidelityHints = item.report.claims.flatMap((claim, index) =>
      claim.fidelity_hints.map((hint) => `#${index + 1} ${hint}`),
    );
    if (fidelityHints.length) lines.push("", `Fidelity hints: ${fidelityHints.join(", ")}.`);
    lines.push(
      "",
      "Missing important content (reviewer):",
      "",
      "Overall reviewer verdict (accept / revise / reject):",
      "",
    );
  }
  return lines.join("\n");
}
