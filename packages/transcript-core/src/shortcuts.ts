// Workspace keyboard shortcuts, decided without the DOM so the rules can be
// unit-tested: what a key does depends only on the key, the modifiers held,
// and what kind of element has focus.

export type ShortcutAction = "toggle" | "back" | "forward" | "previous" | "next";

/**
 * - `text`: anything that takes typing (inputs, textareas, selects,
 *   contenteditable). Shortcuts never fire there, so typing "j", "l", "," or
 *   "." into the editor stays text.
 * - `control`: buttons, links, sliders, summaries. Space keeps its native
 *   meaning (activate / nothing), but letter shortcuts still work.
 * - `other`: the page itself.
 */
export type FocusKind = "text" | "control" | "other";

export function shortcutFor(
  key: string,
  modifiers: { meta: boolean; ctrl: boolean; alt: boolean },
  focus: FocusKind,
): ShortcutAction | null {
  if (modifiers.meta || modifiers.ctrl || modifiers.alt) return null;
  if (focus === "text") return null;
  switch (key) {
    case " ":
      return focus === "control" ? null : "toggle";
    case "k":
    case "K":
      return "toggle";
    case "j":
    case "J":
      return "back";
    case "l":
    case "L":
      return "forward";
    case ",":
      return "previous";
    case ".":
      return "next";
    default:
      return null;
  }
}
