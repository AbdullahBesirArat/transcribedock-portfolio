// A small model often alters typographic punctuation when it copies a quote: it drops curly
// quotation marks or swaps a dash for a hyphen. When a quote equals a run of the cited segment
// except for those approved differences, return that exact source span so the stored evidence is
// still a verbatim substring.
//
// Fold visible whitespace and typographic dash variants without deleting hyphens. Only
// typographic double quotes at word boundaries may disappear inside the span. Apostrophes,
// signs, digits, case, combining marks and invisible format characters stay significant.
const digit = /\p{N}/u;
const alnum = /[\p{L}\p{N}\p{M}]/u;
const space = /[ \t\r\n\p{Zs}]/u;
const quoteMark = /[“”„‟«»]/u;
const dash = /[-‐‑–]/u;
const edge = /[."“”„‟«»]/u;
const numericPrefix = /[.,:/+\-‐‑–−(]/u;
const numericSuffix = /[%‰+\-‐‑–−)]/u;
const numericSeparator = /[.,:/]/u;

type Item = { char: string; start: number; end: number };

function stream(text: string): Item[] {
  const chars = [...text];
  const kept: Item[] = [];
  let offset = 0;
  let closingQuote = "";
  chars.forEach((char, index) => {
    const start = offset;
    offset += char.length;
    const before = chars[index - 1] ?? "";
    const after = chars[index + 1] ?? "";
    const betweenDigits = digit.test(before) && digit.test(after);
    if (space.test(char)) {
      const last = kept.at(-1);
      if (last?.char === " " && last.end === start) last.end = offset;
      else kept.push({ char: " ", start, end: offset });
      return;
    }
    const paired = char === closingQuote;
    if (paired) closingQuote = "";
    if (
      quoteMark.test(char) &&
      !(alnum.test(before) && alnum.test(after)) &&
      (!digit.test(before) || paired) &&
      !digit.test(after)
    ) {
      if (char === "“" || char === "„") closingQuote = "”";
      if (char === "«") closingQuote = "»";
      return;
    }
    const sign = digit.test(after) && !alnum.test(before);
    kept.push({
      char: dash.test(char) && !betweenDigits && !sign ? "-" : char,
      start,
      end: offset,
    });
  });
  return kept;
}

function trimEdges(quote: string) {
  const chars = [...quote];
  let from = 0;
  let to = chars.length;
  while (
    from < to &&
    (space.test(chars[from]!) || (edge.test(chars[from]!) && !digit.test(chars[from + 1] ?? "")))
  )
    from++;
  while (to > from && (space.test(chars[to - 1]!) || edge.test(chars[to - 1]!))) to--;
  return chars.slice(from, to).join("");
}

function find(source: readonly string[], wanted: readonly string[]): number {
  const fail = new Array<number>(wanted.length).fill(0);
  for (let i = 1, k = 0; i < wanted.length; i++) {
    while (k > 0 && wanted[i] !== wanted[k]) k = fail[k - 1]!;
    if (wanted[i] === wanted[k]) k++;
    fail[i] = k;
  }
  for (let i = 0, k = 0; i < source.length; i++) {
    while (k > 0 && source[i] !== wanted[k]) k = fail[k - 1]!;
    if (source[i] === wanted[k]) k++;
    if (k === wanted.length) return i - k + 1;
  }
  return -1;
}

export function snapQuote(text: string, quote: string): string | undefined {
  const wanted = stream(trimEdges(quote)).map(({ char }) => char);
  if (wanted.length === 0) return undefined;
  const source = stream(text);
  const at = find(
    source.map(({ char }) => char),
    wanted,
  );
  if (at < 0) return undefined;
  const start = source[at]!.start;
  const end = source[at + wanted.length - 1]!.end;
  // Folding punctuation must not create a match inside a word or clip a signed/decimal value.
  const before = source[at - 1];
  const after = source[at + wanted.length];
  if (
    (before?.end === start &&
      ((alnum.test(before.char) && alnum.test(wanted[0]!)) ||
        (numericPrefix.test(before.char) && digit.test(wanted[0]!)))) ||
    (after?.start === end &&
      ((alnum.test(after.char) && alnum.test(wanted.at(-1)!)) ||
        after.char === "?" ||
        (digit.test(wanted.at(-1)!) &&
          (numericSuffix.test(after.char) ||
            (numericSeparator.test(after.char) && digit.test(text[after.end] ?? ""))))))
  )
    return undefined;
  return text.slice(start, end);
}
