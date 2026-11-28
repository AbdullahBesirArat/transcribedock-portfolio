// Test-only independent grammar reader; does not import production formatters.
export function parseSubtitles(input: string, format: "srt" | "vtt") {
  const body = format === "vtt" ? input.replace(/^WEBVTT\n\n/, "") : input;
  if (format === "vtt" && !input.startsWith("WEBVTT\n\n")) throw new Error("missing_header");
  const time = (text: string) => {
    const match = /^(\d{2,}):(\d{2}):(\d{2})[.,](\d{3})$/.exec(text);
    if (!match || Number(match[2]) > 59 || Number(match[3]) > 59) throw new Error("invalid_time");
    return (
      Number(match[1]) * 3600000 +
      Number(match[2]) * 60000 +
      Number(match[3]) * 1000 +
      Number(match[4])
    );
  };
  return body.trim()
    ? body
        .trim()
        .split(/\n\n/)
        .map((block, index) => {
          const [number, timing, ...lines] = block.split("\n");
          if (number !== String(index + 1) || !timing) throw new Error("invalid_cue");
          const parts = timing.split(" --> ");
          if (parts.length !== 2) throw new Error("invalid_cue");
          const start = time(parts[0]!);
          const end = time(parts[1]!);
          if (end <= start || !lines.length) throw new Error("invalid_cue");
          const text = lines
            .join("\n")
            .replace(/&lt;/g, "<")
            .replace(/&gt;/g, ">")
            .replace(/&amp;/g, "&");
          return { start, end, text };
        })
    : [];
}
