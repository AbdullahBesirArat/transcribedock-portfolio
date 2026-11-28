import type { Chat } from "./chat.js";
import { contentWords, hasNegation, type Language } from "./notes-quality.js";

// A question that has two equally supported answers (for example "when is the release?" with a
// desktop and a mobile release) is answered by a small model from whichever source it weighs
// first, so the answer follows the source order. A question with one supported answer is answered
// from either occurrence of a repeated fact. Compare wording as well as citations to recognize
// those repetitions. This is a lexical heuristic, and the second answer is advisory.
export function citedIds(chat: Chat) {
  return new Set(chat.items.flatMap((item) => item.evidence.map((e) => e.segment_id)));
}

export function answersDisagree(first: Chat, second: Chat) {
  const a = citedIds(first);
  const b = citedIds(second);
  if (a.size === 0 || b.size === 0) return false;
  if ([...a].some((id) => b.has(id))) {
    // A lower-ranked alternative can mask a change in the primary answer.
    // Compare only unambiguous leaders when the two runs return different
    // evidence sets. Returning the same evidence in a new order is agreement.
    if (a.size === b.size && [...a].every((id) => b.has(id))) return false;
    const left = soleLeader(first);
    const right = soleLeader(second);
    return (
      !!left &&
      !!right &&
      !left.evidence.some((e) =>
        right.evidence.some((other) => other.segment_id === e.segment_id),
      ) &&
      !sameContent(left.text, right.text, first.language)
    );
  }
  const aText = first.items.map(({ text }) => text).join(" ");
  const bText = second.items.map(({ text }) => text).join(" ");
  return !sameContent(aText, bText, first.language);
}

function soleLeader(chat: Chat) {
  const best = Math.max(...chat.items.map(({ score }) => score));
  const leaders = chat.items.filter(({ score }) => score === best);
  return leaders.length === 1 ? leaders[0] : undefined;
}

// Keep signed values and numeric separators, and preserve their order.
const numbers = (text: string) =>
  (text.match(/[+\-−]?(?:[.,]\p{N}+|\p{N}+(?:[.,:/-]\p{N}+)*)/gu) ?? []).join(" ");

function sameContent(a: string, b: string, language: Language) {
  if (numbers(a) !== numbers(b) || hasNegation(a, language) !== hasNegation(b, language))
    return false;
  if (a.trim() === b.trim()) return true;
  const tokens = (text: string) =>
    new Set(
      contentWords(text, language)
        .filter((word) => !/^\p{N}+$/u.test(word))
        .map((word) => (language === "tr" ? word.slice(0, 5) : word)),
    );
  const left = tokens(a);
  const right = tokens(b);
  const shared = [...left].filter((word) => right.has(word)).length;
  // A little extra context is fine, but different content words on both sides can change the fact.
  return (
    shared > 0 &&
    shared === Math.min(left.size, right.size) &&
    shared / Math.max(left.size, right.size) >= 0.85
  );
}
