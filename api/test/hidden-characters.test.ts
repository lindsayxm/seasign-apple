import { describe, expect, it } from "vitest";
import { hasNoHiddenCharacters, isCleanAddress } from "../src/lib/hidden-characters.ts";

// The shared hidden-character rule (task 235, src/lib/hidden-characters.ts):
// one rule for the Google create route's title and the sync routes' text.
// The phone's Swift copy (SyncText in ios/Seasign/Sync/SyncRules.swift) is
// pinned to these vectors; a change here is a change there.

const SYNC = { lineBreaks: true, directionMarks: true } as const;
const TITLE = { lineBreaks: false, directionMarks: false } as const;

const LRM = "‎";
const RLM = "‏";
const ALM = "؜";

describe("refused under every allowance", () => {
  const hidden = [
    "\u0000", "\u0007", "\u001b", "\u007f", "\u0085", "\u009b", // controls (C0, DEL, C1)
    " ", " ", // line and paragraph separators
    "‪", "‫", "‬", "‭", "‮", "⁦", "⁧", "⁨", "⁩", // bidi embeddings, overrides, isolates
    "​", "⁠", "﻿", "­", "᠎", // zero-width space, word joiner, BOM, soft hyphen, Mongolian vowel separator
    "\ud800", "\udc00", // lone surrogates
    "\u{E0041}", "\u{E0001}", // tag characters outside a flag
    "‍", "‌", // joiners with a space on both sides
  ];
  for (const allow of [SYNC, TITLE]) {
    it(`refuses each in the middle and at the start (${JSON.stringify(allow)})`, () => {
      for (const character of hidden) {
        const label = `U+${character.codePointAt(0)!.toString(16)}`;
        expect(hasNoHiddenCharacters(`go ${character} outside`, allow), label).toBe(false);
        expect(hasNoHiddenCharacters(`${character}News`, allow), label).toBe(false);
      }
    });
  }

  it("refuses a joiner with nothing, a space, a tab, another joiner or a direction mark before it, or after a symbol with nothing text-like after it", () => {
    for (const value of [
      "‍news",
      "‌news",
      "news ‍",
      "news\t‌",
      "news‍‍",
      "ന്‍‍",
      "\u{1F30A}‍",
      "\u{1F30A}‍ ",
      `שלום${RLM}‍`,
      `${LRM}‌news`,
      `news${ALM}‍ب`,
    ]) {
      for (const allow of [SYNC, TITLE]) expect(hasNoHiddenCharacters(value, allow), `${JSON.stringify(value)} ${JSON.stringify(allow)}`).toBe(false);
    }
  });
});

describe("kept under every allowance", () => {
  const kept = [
    "family \u{1F469}‍\u{1F469}‍\u{1F467} and a heart on fire ❤️‍\u{1F525}",
    "England \u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
    "می‌خواهم",
    "क्‍ष",
    "Crème brûlée, 漢字",
    "\u{1F1FA}\u{1F1F8} 1️⃣ \u{1F44D}\u{1F3FD}",
    "",
    // Task 233, and for the title since task 235: a joiner after a letter or mark, whatever follows.
    "ന്‍ ക",
    "ന്‍",
    "می‌ ر",
    "می‌ ر‌",
  ];
  for (const allow of [SYNC, TITLE]) {
    it(`keeps ordinary text (${JSON.stringify(allow)})`, () => {
      for (const value of kept) expect(hasNoHiddenCharacters(value, allow), JSON.stringify(value)).toBe(true);
    });
  }
});

describe("the allowances", () => {
  it("line breaks: tab, LF and CR only when allowed", () => {
    for (const value of ["line one\nline two", "a\r\nb", "\tindented"]) {
      expect(hasNoHiddenCharacters(value, SYNC), JSON.stringify(value)).toBe(true);
      expect(hasNoHiddenCharacters(value, TITLE), JSON.stringify(value)).toBe(false);
    }
    // Other controls stay refused when line breaks are allowed.
    for (const value of ["a\u000bb", "a\u000cb", "a\u0085b"]) expect(hasNoHiddenCharacters(value, SYNC), JSON.stringify(value)).toBe(false);
  });

  it("direction marks: LRM, RLM and ALM anywhere when allowed, refused otherwise", () => {
    const withMarks = [
      `שלום${RLM} world`,
      `${RLM}עברית (Hebrew)`,
      `Rahaf${LRM} مع`,
      `١٢${ALM}/٣`,
      LRM,
      `${LRM}${RLM}${ALM}`,
      `${RLM}\nline`,
      // A joiner after a letter, then a mark: the joiner is judged first and passes.
      `می‌${RLM} ر`,
    ];
    for (const value of withMarks) {
      expect(hasNoHiddenCharacters(value, SYNC), JSON.stringify(value)).toBe(true);
      expect(hasNoHiddenCharacters(value, TITLE), JSON.stringify(value)).toBe(false);
      expect(hasNoHiddenCharacters(value, { lineBreaks: true, directionMarks: false }), JSON.stringify(value)).toBe(false);
    }
    // Only those three: the other bidi format characters are never allowed.
    for (const character of ["‪", "‫", "‭", "‮", "‬", "⁦", "⁧", "⁨", "⁩"]) {
      expect(hasNoHiddenCharacters(`a${character}b`, SYNC), `U+${character.codePointAt(0)!.toString(16)}`).toBe(false);
    }
  });
});

describe("addresses", () => {
  it("take no exceptions: no control, format (marks and joiners included), surrogate or separator character", () => {
    for (const character of ["\u0085", "​", "‍", "‌", LRM, RLM, ALM, "‮", " ", "﻿", "\ud800", " ", "　", "\t"]) {
      expect(isCleanAddress(`https://news.example.com/a${character}b`), `U+${character.codePointAt(0)!.toString(16)}`).toBe(false);
    }
    expect(isCleanAddress("https://news.example.com/a?b=c#d")).toBe(true);
  });
});
