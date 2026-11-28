import type { Language } from "./notes.js";

const months = {
  en: "january february march april may june july august september october november december",
  tr: "ocak şubat mart nisan mayıs haziran temmuz ağustos eylül ekim kasım aralık",
};
const weekdays = {
  en: "monday tuesday wednesday thursday friday saturday sunday",
  tr: "pazartesi salı çarşamba perşembe cuma cumartesi pazar",
};
const counts = {
  en: "zero one two three four five six seven eight nine ten",
  tr: "sıfır bir iki üç dört beş altı yedi sekiz dokuz on",
};
const normalized = (text: string, language: Language) =>
  text.normalize("NFC").toLocaleLowerCase(language).replaceAll("’", "'");
const relativeDates = {
  en: /\b(?:(?:this|next|last) (?:week|month|year)|today|tomorrow|yesterday)\b/gu,
  tr: /(?<!\p{L})(?:(?:bu|önümüzdeki|gelecek|geçen) (?:hafta|ay|yıl)|bugün|yarın|dün)(?!\p{L})/gu,
};
const relativeAliases: Record<string, string> = {
  bugün: "today",
  yarın: "tomorrow",
  dün: "yesterday",
  bu: "this",
  önümüzdeki: "next",
  gelecek: "next",
  geçen: "last",
  hafta: "week",
  ay: "month",
  yıl: "year",
};

export function facts(text: string, language: Language): string[] {
  const value = normalized(text, language);
  const days = weekdays[language].replaceAll(" ", "|");
  const month = months[language].replaceAll(" ", "|");
  const date = new RegExp(
    `(?<![\\p{L}\\p{N}])(?:(\\d{1,2})(?:st|nd|rd|th)?\\s+(${month})|(${month})\\s+(\\d{1,2})(?:st|nd|rd|th)?)(?![\\p{L}\\p{N}])`,
    "gu",
  );
  const dates = [...value.matchAll(date)].map(
    (m) => `date:${Number(m[1] ?? m[4])}:${months[language].split(" ").indexOf((m[2] ?? m[3])!)}`,
  );
  const day = new RegExp(`(?<!\\p{L})(?:${days})(?!\\p{L})`, "gu");
  const dayFacts = [...value.matchAll(day)].flatMap((match) => {
    // Turkish pazar also means market. The calendar reading needs a date cue.
    if (
      match[0] === "pazar" &&
      !/^(?:pazar[' ](?:gün|sabah|akşam)|pazar')/u.test(value.slice(match.index)) &&
      !/(?:bu|gelecek|önümüzdeki|geçen)\s+$/u.test(value.slice(0, match.index)) &&
      text[match.index] !== "P"
    )
      return [];
    return [`weekday:${weekdays[language].split(" ").indexOf(match[0])}`];
  });
  const numeric = value.match(/\d+(?:[.,:/-]\d+)*/gu) ?? [];
  const spelled = (value.match(/\p{L}+/gu) ?? []).flatMap((word) => {
    const index = counts[language].split(" ").indexOf(word);
    // 'Bir' and 'one' can function as articles or pronouns.
    return index > 1 || index === 0 ? [String(index)] : [];
  });
  const relative = [...value.matchAll(relativeDates[language])].map(
    ([phrase]) =>
      `relative:${phrase
        .split(" ")
        .map((word) => relativeAliases[word] ?? word)
        .join(" ")}`,
  );
  return [...new Set([...dates, ...dayFacts, ...relative, ...numeric, ...spelled])];
}

// Require inflection at the word boundary. In particular -me/-ma alone can
// nominalize a verb, and a Turkish ability suffix alone can mark permission.
const trNegativeFuture = /\p{L}+(?:me|ma)y[ae]c[ae][kğ](?:s[ıi]n(?:[ıi]z)?|[ıi]m|[ıi]z|l[ae]r)?$/u;
const trFuture = /\p{L}+[ae]c[ae][kğ](?:s[ıi]n(?:[ıi]z)?|[ıi]m|[ıi]z|l[ae]r)?$/u;
const trFiniteNegative =
  /\p{L}+(?:(?:m[ıiuü]yor|m[ae]d[ıi]|m[ae]m[ıi]ş)(?:[ıiuü]?m|[ıiuü]?z|s[ıiuü]n(?:[ıiuü]z)?|l[ae]r|k)?|m[ae]z(?:s[ıi]n(?:[ıi]z)?|l[ae]r)?)$/u;
const trModal = {
  obligation:
    /^(?:gerek(?:ir|iyor|ecek|li|ti|miş)?|zorunda(?:yız|yım|lar)?|\p{L}+(?:meli|malı)(?:y[ıi][mz]|s[ıi]n(?:[ıi]z)?|l[ae]r)?)$/u,
  possibility:
    /^(?:belki|muhtemelen|\p{L}+(?:abil|ebil)(?:ir(?:iz|im|ler|siniz|sin)?|iyor|ecek))$/u,
};

export function markers(text: string, language: Language) {
  const value = normalized(text, language);
  const words = value.match(/\p{L}+/gu) ?? [];
  const tr = language === "tr";
  return {
    negative: tr
      ? words.some(
          (w) =>
            /^(?:değil(?:dir)?|yok(?:tur)?|hayır|asla)$/.test(w) ||
            trNegativeFuture.test(w) ||
            trFiniteNegative.test(w),
        )
      : /\b(?:not|no|never|cannot|without)\b|n't\b/u.test(value),
    obligation: tr
      ? words.some((w) => trModal.obligation.test(w))
      : /\b(?:must|should|(?:has|have|need(?:s)?) to|required|necessary|mandatory)\b/u.test(value),
    possibility: tr
      ? words.some((w) => trModal.possibility.test(w)) || /\bmümkün\b/u.test(value)
      : /\b(?:may|might|could|can|possibly|possible|probably|perhaps|maybe)\b/u.test(
          value.replace(
            /\b(?:on|in|by|until|before|after|during) may\b|\bmay\s+\d|\d\s+may\b/gu,
            "",
          ),
        ),
    future: tr
      ? words.some((w) => trFuture.test(w))
      : /\b(?:will|shall|won't|going to)\b|'ll\b/u.test(value),
  };
}

const settingEvent = {
  en: /\b(?:set\s+(?:to|at)|fixed\s+(?:to|at)|decided|approved|agreed|resolved|established)\b/u,
  tr: /(?<!\p{L})(?:belirlen(?:di|miş)|belirledi(?:k|ler)?|kararlaştır(?:ıldı|dık|dı|mış)|onayla(?:ndı|nmış|dı|dık)|karar ver(?:ildi|di|dik|ilmiş)|sabitle(?:ndi|nmiş|di|dik))(?!\p{L})/u,
};

export type FidelityIssue =
  "number_or_date" | "omitted_number_or_date" | "negation" | "modality" | "claim_strength";

export function checkFidelity(text: string, quotes: readonly string[], language: Language) {
  const rejected: Exclude<FidelityIssue, "omitted_number_or_date">[] = [];
  const hints: FidelityIssue[] = [];
  const claimFacts = facts(text, language);
  // Notes can be requested in a different language from the meeting.
  const citedFacts = new Set(
    quotes.flatMap((quote) => [
      ...facts(quote, language),
      ...facts(quote, language === "tr" ? "en" : "tr").filter((fact) =>
        /^(?:date|weekday|relative):/u.test(fact),
      ),
    ]),
  );
  if (claimFacts.some((fact) => !citedFacts.has(fact))) rejected.push("number_or_date");
  if ([...citedFacts].some((fact) => !claimFacts.includes(fact)))
    hints.push("omitted_number_or_date");

  const claim = markers(text, language);
  if (
    settingEvent[language].test(normalized(text, language)) &&
    !quotes.some((quote) =>
      quote
        .split(/[;!?]|\.(?=\s+\p{L})/u)
        .some((clause) =>
          (["en", "tr"] as const).some(
            (lang) =>
              settingEvent[lang].test(normalized(clause, lang)) &&
              claimFacts.every(
                (fact) =>
                  facts(clause, language).includes(fact) || facts(clause, lang).includes(fact),
              ),
          ),
        ),
    )
  )
    rejected.push("claim_strength");
  const cited = markers(quotes.join(" "), language);
  const uncertain = (m: typeof claim) => m.obligation || m.possibility;
  const singleClause = (value: string) =>
    !/[;!?]|[.]\s+\p{L}|\b(?:and|but|or|if|although|however|ve|ama|ancak|veya|eğer)\b/iu.test(
      value,
    );
  const aligned = quotes.length === 1 && singleClause(quotes[0]!) && singleClause(text);
  if (
    (uncertain(claim) && cited.future && !uncertain(cited)) ||
    (uncertain(cited) && claim.future && !uncertain(claim))
  ) {
    (aligned ? rejected : hints).push("modality");
  }
  if (claim.negative !== cited.negative) {
    // Lexical antonyms can be faithful ("retain" / "will not remove"). Only
    // reject when the explicit negator changes around a shared predicate.
    const predicate = (value: string) => {
      const clause = normalized(value, language);
      if (language === "tr") {
        const stem =
          clause.match(
            /(\p{L}+?)(?:(?:m[ae]y?)?[ae]c[ae][kğ](?:[ıi]m|[ıi]z|l[ae]r)?|m[ıiuü]yor|[ıiuü]yor|m[ae]d[ıi]|d[ıi]|\s+değil)[.!]?\s*$/u,
          )?.[1] ??
          clause.match(/(\p{L}+)\s+var[.!]?\s*$/u)?.[1] ??
          clause.match(/(\p{L}+)\s+yok[.!]?\s*$/u)?.[1];
        // The common auxiliary et- voices its final consonant (etmeyecek / edecek).
        return stem === "ed" ? "et" : stem;
      }
      return clause.match(
        /\b(?:will|won't|shall|can|can't|cannot|must|is|isn't|are|aren't|was|wasn't|were|weren't|do|don't|does|doesn't|did|didn't)\s+(?:(?:not|never)\s+)?([a-z]+)\b/u,
      )?.[1];
    };
    const dropNegator = (value: string) =>
      normalized(value, language)
        .replace(/\b(?:no|never|not(?!\s+only\b))\s+/gu, "")
        .replace(/[.!?]\s*$/u, "")
        .trim();
    const verb = predicate(text);
    const sameExceptNegator =
      language === "en" && quotes.length === 1 && dropNegator(text) === dropNegator(quotes[0]!);
    (aligned && (sameExceptNegator || (verb !== undefined && verb === predicate(quotes[0]!)))
      ? rejected
      : hints
    ).push("negation");
  }
  return { rejected, hints };
}
