// The hidden-character rule: one rule for text people type that the API
// stores or passes on (task 235; before, the Google create route's title rule
// of task 176 and a wider copy of it in the sync routes of task 233).
//
// WHY: invisible characters can hide or reorder text, so that what a person
// sees is not what is stored: a right-to-left override that turns
// "txt.exe" round, zero-width characters that split or join words unseen, tag
// characters that carry hidden text. So, by Unicode general category, refused
// anywhere in the text:
// - Cc, control characters (C0, DEL, C1); tab, line feed and carriage return
//   only when the caller allows line breaks (synced notes and list lines);
// - Zl and Zp, U+2028 LINE SEPARATOR and U+2029 PARAGRAPH SEPARATOR;
// - Cs, a lone surrogate (half of an emoji, or broken text);
// - Cf, format characters: zero-width space, word joiner, soft hyphen, BOM,
//   the bidi embeddings, overrides and isolates (U+202A-E, U+2066-9), tag
//   characters, and the rest of the category, with these exceptions, which
//   ordinary text needs:
//   - U+200C ZERO WIDTH NON-JOINER and U+200D ZERO WIDTH JOINER directly after
//     a letter or a mark (L, M), whatever follows (a word-final ZWJ spells a
//     legacy Malayalam chillu; Persian puts a ZWNJ before a space or at a
//     word's end), or directly between two characters that are neither Cc,
//     Cf, Cs nor space (emoji ZWJ sequences, whose emoji are symbols). A
//     joiner with nothing before it, or after a space, a control or another
//     format character (a direction mark included), is refused;
//   - tag characters inside a subdivision flag (U+1F3F4, 1 to 6 tag digits or
//     lower-case letters, U+E007F CANCEL TAG, such as the flag of England);
//   - only when the caller allows them: the three implicit direction marks,
//     U+200E LEFT-TO-RIGHT MARK, U+200F RIGHT-TO-LEFT MARK and U+061C ARABIC
//     LETTER MARK. Unlike the embeddings, overrides and isolates they open no
//     directional run, but they are not harmless: each acts as one invisible
//     strong letter of its direction, so it can change the order in which the
//     numbers and punctuation around it are shown (an RLM before "10 20"
//     shows "20 10"; letters within a word keep their order). Mixed Hebrew or
//     Arabic and Latin text uses them for exactly that, to keep punctuation
//     and numbers on the right side. Synced text allows them anyway, because
//     it is the account's own text on its own phones; text from others (feed,
//     page, resolve and AI result titles) reaches the phone through
//     `collapseSpace` in `src/lib/text.ts`, which removes the marks. The
//     Google event title does not (it leaves the account for a calendar other
//     people may see, and the phone's event parser already drops them).
// Variation selectors (U+FE0F) are marks (Mn), not format characters, and the
// country flags are regional indicator symbols (So): both pass untouched.
//
// Addresses take no exceptions at all: `isCleanAddress`.
//
// Checked in code, with `.refine` in the schemas: a `u`-flag regex in `.regex`
// reaches the spec as a broken pattern.

const SUBDIVISION_FLAG = /\u{1F3F4}[\u{E0030}-\u{E0039}\u{E0061}-\u{E007A}]{1,6}\u{E007F}/gu;
/** One pass, so each joiner is judged by the text as sent (a joiner after another joiner has a format character before it). */
const JOINER_IN_TEXT = /(?<=[\p{L}\p{M}])[\u200C\u200D]|(?<=[^\p{Cc}\p{Cf}\p{Cs}\p{Z}\s])[\u200C\u200D](?=[^\p{Cc}\p{Cf}\p{Cs}\p{Z}\s])/gu;
const LINE_BREAKS = /[\t\n\r]/g;
const DIRECTION_MARKS = /[\u200E\u200F\u061C]/g;
const HIDDEN = /[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]/u;

/** What a field allows beyond the rule's fixed exceptions. */
export type HiddenCharacterAllowance = {
  /** Tab, line feed and carriage return. */
  lineBreaks: boolean;
  /** U+200E, U+200F and U+061C, the implicit direction marks. */
  directionMarks: boolean;
};

/** True when `value` has no hidden character by the rule above. */
export function hasNoHiddenCharacters(value: string, allow: HiddenCharacterAllowance): boolean {
  // Joiners are judged first, with the direction marks still in place, so a
  // joiner directly after a mark stays refused.
  let rest = value.replace(SUBDIVISION_FLAG, "\u{1F3F4}").replace(JOINER_IN_TEXT, "");
  if (allow.directionMarks) rest = rest.replace(DIRECTION_MARKS, "");
  if (allow.lineBreaks) rest = rest.replace(LINE_BREAKS, "");
  return !HIDDEN.test(rest);
}

/** An address has no exceptions: no control, format, surrogate or separator character at all (white space is refused by its pattern). */
const HIDDEN_IN_ADDRESS = /[\p{Cc}\p{Cf}\p{Cs}\p{Z}]/u;
export const isCleanAddress = (value: string) => !HIDDEN_IN_ADDRESS.test(value);
