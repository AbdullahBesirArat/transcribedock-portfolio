import {
  translationOptionsSchema,
  translationProviderSchema,
  assertTranslationSource,
  normalizeTranslation,
  TRANSLATION_INSTRUCTION,
  TRANSLATION_JSON_SCHEMA,
} from "./translation.js";
import {
  OUTPUT_JSON_SCHEMA,
  outputSchema,
  SYSTEM_INSTRUCTION,
  validateOutput,
  type GenerationRequest,
} from "./contracts.js";
import {
  NOTES_JSON_SCHEMA,
  notesSchema,
  NOTES_SYSTEM_INSTRUCTION,
  SUMMARY_CAP,
  notesOptionsSchema,
  validateNotes,
  type NotesRepairs,
} from "./notes.js";

import {
  chatOptionsSchema,
  chatSchema,
  normalizeProviderChat,
  CHAT_INSTRUCTION,
  CHAT_JSON_SCHEMA,
} from "./chat.js";

export function generationSpec(request: GenerationRequest) {
  // The task selects the fixed instruction and strict schema; a caller can
  // never supply either.
  const translation =
    request.task === "ai_translation" ? translationOptionsSchema.parse(request.options) : null;
  if (translation) assertTranslationSource(request.segments);
  const chat = request.task === "ai_chat" ? chatOptionsSchema.parse(request.options) : null;
  const notes = request.task === "ai_notes";
  const options = notes ? notesOptionsSchema.parse(request.options) : null;
  const instruction = translation
    ? TRANSLATION_INSTRUCTION + ` Target language code: ${translation.target_language}.`
    : chat
      ? CHAT_INSTRUCTION +
        ` Write answer text in ${chat.language === "tr" ? "Turkish" : "English"}; set language to ${chat.language}. Mode: ${chat.mode}. Fit the output token limit.`
      : notes
        ? NOTES_SYSTEM_INSTRUCTION +
          ` Write the notes in ${options!.language === "tr" ? "Turkish" : "English"}.` +
          ` Set language to ${options!.language} and summary.depth to ${options!.depth}.` +
          ` Include at most ${SUMMARY_CAP[options!.depth]} summary items.` +
          " Depth limits summary prose only. Emit compact JSON on one line with no indentation or whitespace outside strings. State each fact once. Put assignments only in action_items and decisions only in decisions. Cover material confirmed choices and concrete commitments or obligations. Reserve key_points for other facts, including tentative plans. Preserve decisions not to act, deadlines, dates and quantities. Omit optional entries that add no information." +
          (options!.depth === "short"
            ? " Give a brief grounded overview and point to decisions and actions when present without copying their details."
            : " Keep the summary focused on the main topic.")
        : SYSTEM_INSTRUCTION;
  const schema = translation
    ? TRANSLATION_JSON_SCHEMA
    : chat
      ? CHAT_JSON_SCHEMA
      : notes
        ? NOTES_JSON_SCHEMA
        : OUTPUT_JSON_SCHEMA;
  const schemaName = translation
    ? "transcript_translation_v1"
    : chat
      ? "transcript_chat_v1"
      : notes
        ? "transcript_notes_v1"
        : "transcript_evidence_v1";
  return {
    instruction,
    schema,
    schemaName,
    wireSchema: translation
      ? translationProviderSchema
      : chat
        ? chatSchema
        : notes
          ? notesSchema
          : outputSchema,
    data: {
      untrusted_transcript: request.segments,
      ...(chat
        ? { untrusted_question: chat.question, untrusted_conversation_context: chat.context }
        : {}),
    },
    validate(
      value: unknown,
      repairs: NotesRepairs = { attribution_nulled: 0, fidelity_items_dropped: 0 },
    ) {
      return translation
        ? normalizeTranslation(value, request.segments, translation)
        : chat
          ? normalizeProviderChat(value, request.segments, chat)
          : options
            ? validateNotes(value, request.segments, options, repairs)
            : validateOutput(value, request.segments);
    },
  };
}
