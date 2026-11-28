import type { Language } from "./notes.js";

// Restrict extraction to overt subjects in simple clauses. A speaker label,
// addressee, object or pronoun cannot resolve who actually owns the work.
export function explicitActor(text: string, language: Language): string | null {
  const value = text.trim();
  if (language === "en") {
    const passive = value.match(
      /\b(?:will be|must be|was|were|is|are)\s+\p{L}+ed(?:\s+by\s+(\p{Lu}[\p{L}-]*(?:\s+\p{Lu}[\p{L}-]*)*)(?=[.,;!?]|$))?/u,
    );
    const actor = passive
      ? passive[1]
      : value.match(
          /^(?:[Tt]he\s+)?(\p{Lu}[\p{L}-]*(?:\s+\p{Lu}[\p{L}-]*)*|(?:[\p{L}-]+\s+){0,4}(?:team|committee|board))\s+(?:will|shall|must|should|needs? to|has to|is responsible for|decided|approved|agreed|resolved)\b/u,
        )?.[1];
    return actor &&
      !/^(?:I|We|You|They|He|She|It|Someone|Everyone|Nobody|No One|Nothing|Something|This|That)$/iu.test(
        actor,
      )
      ? actor
      : null;
  }
  const predicate = value.match(/(\p{L}+)[.!]?$/u)?.[1]?.toLocaleLowerCase("tr") ?? "";
  if (
    !/(?:[ae]c[ae]k|m[ae]l[ıi]|onayladı|kararlaştırdı)$/u.test(predicate) &&
    !/\bkarar verdi[.!]?$/iu.test(value)
  )
    return null;
  const agent = value.match(
    /(?<!\p{L})(\p{Lu}[\p{Ll}-]+(?:\s+\p{Lu}[\p{Ll}-]+)*)\s+tarafından\s+/u,
  )?.[1];
  if (agent) return agent;
  // The grammatical subject of a passive clause is typically the work itself.
  if (/(?:[ıiuü][ln]|[ae]n)(?:[ae]c[ae]k|m[ae]l[ıi])$/u.test(predicate)) return null;
  const team = value.match(
    /^([\p{L}-]+(?:\s+[\p{L}-]+){0,3}?\s+(?:ekibi|kurulu|komitesi|departmanı))(?=[,\s])/u,
  )?.[1];
  if (team) return team;
  const person = value.match(/^(\p{Lu}[\p{Ll}-]+(?:\s+\p{Lu}[\p{Ll}-]+)*)(?=[,\s])/u)?.[1];
  if (!person || /^(?:Bu|Şu|O|Biz|Siz|Ben|Onlar|Birisi|Herkes|Kimse|Karar)$/u.test(person))
    return null;
  // Initial capitalization alone does not distinguish a common noun from a
  // name. Look for a separate object or a subject followed by a comma.
  const remainder = value.slice(person.length);
  if (!/^(?:,|\s+[\p{L}\s]+[ıiuü]\s)/u.test(remainder)) return null;
  return person;
}

export function isAdoptedDecision(text: string): boolean {
  const en = text.toLocaleLowerCase("en");
  const tr = text.toLocaleLowerCase("tr");
  return (
    (!/\?|\b(?:if|whether|suggest(?:ed)?|propos(?:e|ed))\b/u.test(en) &&
      /\b(?:decided\s+(?:not\s+)?(?:to|that|on)|agreed\s+(?:not\s+)?(?:to|that|on)|resolved\s+(?:not\s+)?(?:to|that)|approved)\b/u.test(
        en,
      ) &&
      !/\b(?:be|been|get|not|never)\s+(?:decided|approved|agreed|resolved)\b|n't\s+(?:decided|approved|agreed|resolved)\b/u.test(
        en,
      )) ||
    (!/\?|(?<!\p{L})(?:eğer|öner\p{L}*|planla\p{L}*)(?!\p{L})/u.test(tr) &&
      /(?<!\p{L})(?:karar (?:olarak|verdi(?:k|m|n|ler)?|verildi)|kararlaştır(?:dı(?:k|m|n|lar)?|ıldı)|onayla(?:dı(?:k|m|n|lar)?|ndı)|anlaştı(?:k|m|n|lar)?)(?!\p{L})/u.test(
        tr,
      ))
  );
}

export function hasDecisionCue(text: string, language: Language): boolean {
  return language === "tr"
    ? /karar (?:olarak|verd)|kararlaştır|onayladı/u.test(text.toLocaleLowerCase("tr"))
    : /\b(?:decided|approved|resolved|agreed)\b/iu.test(text);
}

const deadlinePattern = {
  en: /\b(?:(?:(?:by|before|until|no later than|on)\s+)?(?:(?:this|next)\s+(?:week|month|year)|tomorrow|today|(?:next\s+)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)|(?:january|february|march|april|may|june|july|august|september|october|november|december)\s+\d{1,2}(?:st|nd|rd|th)?)|(?:by|before|until|no later than|on)\s+\d+(?:[:/-]\d+)+|within\s+\d+\s+(?:hours?|days?|weeks?|months?|years?))\b/iu,
  tr: /(?<!\p{L})(?:(?:önümüzdeki|gelecek|bu)\s+(?:hafta|ay|yıl)|(?:bugün|yarın|\d{1,2}\s+(?:ocak|şubat|mart|nisan|mayıs|haziran|temmuz|ağustos|eylül|ekim|kasım|aralık)|pazartesi|salı|çarşamba|perşembe|cuma|cumartesi|pazar|\d+\s+(?:gün|hafta|ay|yıl|saat))(?:(?:['’](?:y?[ae])|[ae])?\s+(?:gününe\s+)?kadar|\s+içinde)?)(?![\p{L}\p{N}])/iu,
};

export function deadline(text: string, language: Language): string | null {
  return text.match(deadlinePattern[language])?.[0] ?? null;
}

export function statedDeadline(text: string, due: string, language: Language): boolean {
  const pattern = deadlinePattern[language];
  return [...text.matchAll(new RegExp(pattern.source, pattern.flags + "g"))].some(
    ([span]) => span === due || (span.includes(due) && deadline(due, language) === due),
  );
}

// A purpose phrase can describe what the task is for instead of when it is due.
function actionDeadlines(text: string, language: Language): string[] {
  const pattern = deadlinePattern[language];
  return [...text.matchAll(new RegExp(pattern.source, pattern.flags + "g"))]
    .filter(({ 0: span, index: start }) => {
      return language === "en"
        ? !/\bfor\s+$/iu.test(text.slice(0, start))
        : !/^\s+için(?!\p{L})/iu.test(text.slice(start + span.length));
    })
    .map(([span]) => span);
}

export function actionDeadline(text: string, language: Language): string | null {
  return actionDeadlines(text, language)[0] ?? null;
}

export function statedActionDeadline(text: string, due: string, language: Language): boolean {
  return actionDeadlines(text, language).some(
    (span) => span === due || (span.includes(due) && deadline(due, language) === due),
  );
}
