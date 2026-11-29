// Tickers that imitate another (docs/DESIGN-stellar-parity.md §6.9, §6.11, §12.5): the look-alike fold (0→O, 1/L→I,
// 5→S, 8→B, after accents and Cyrillic and Greek capitals drawn like Latin ones are taken as those); the reserved list
// is the network's own plus every registry code; create and metadata refuse a reserved-looking ticker with 400
// look_alike_symbol, an invalid one with 400 bad_symbol, and with 400 bad_name a name over 32 UTF-8 bytes (counted once
// it is composed, NFC) or one holding a control, format, default-ignorable, noncharacter or other invisible character
// (an emoji's joiners, and a variation selector right after a character of the kind it chooses forms of, aside: a
// digit's, # or *'s only before a keycap's U+20E3, and never one of U+FE00–U+FE0D after an ASCII character); a code
// point the server's Unicode doesn't assign yet, such as an emoji newer than it, passes.
import { assert, assertEquals, assertThrows } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { foldSymbol, imitatedSymbol, imitates, reservedSymbols, symbolLooksReserved } = await import("../../supabase/functions/_shared/symbols.ts");
const { launchName, launchSymbol } = await import("../../supabase/functions/_shared/launch_metadata.ts");
const { MAINNET, TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");

/** The status and code `fn` is refused with; throws when it isn't refused. */
const code = (fn: () => unknown) => {
  try {
    fn();
  } catch (err) {
    assert(err instanceof ApiError);
    return [err.status, err.code];
  }
  throw new Error("not refused");
};

Deno.test("the fold: 0→O, 1→I, L→I, 5→S, 8→B, in upper case", () => {
  assertEquals(foldSymbol("usdc"), "USDC");
  assertEquals(foldSymbol("U5DC"), "USDC");
  assertEquals(foldSymbol("XLM"), "XIM");
  assertEquals(foldSymbol("X1M"), "XIM");
  assertEquals(foldSymbol("M0N"), "MON");
  assertEquals(foldSymbol("8TC"), "BTC");
  assertEquals(foldSymbol("ECAT"), "ECAT");
});

Deno.test("the fold sees through accents, full-width letters and Cyrillic or Greek capitals drawn like Latin ones", () => {
  assertEquals(foldSymbol("USDĆ"), "USDC");
  assertEquals(foldSymbol("ＵＳＤＣ"), "USDC");
  // Cyrillic С (U+0421) and Greek Χ (U+03A7).
  assertEquals(foldSymbol("USD\u0421"), "USDC");
  assertEquals(foldSymbol("\u03A7LM"), "XIM");
});

Deno.test("reserved: the network's list and every registry code, in upper case", () => {
  for (const net of [TESTNET, MAINNET]) {
    const reserved = reservedSymbols(net);
    for (const code of net.assets.map((a) => a.code)) assert(reserved.includes(code), `${net.name} ${code}`);
    for (const s of net.reservedSymbols) assert(reserved.includes(s.toUpperCase()), `${net.name} ${s}`);
    assertEquals(reserved.length, new Set(reserved).size, "no duplicates");
  }
});

Deno.test("a ticker looks reserved when it folds to a reserved one's fold", () => {
  for (const s of ["XLM", "xlm", "XIM", "X1M", "USDC", "U5DC", "USDĆ", "USD\u0421", "EURC", "BTC", "8TC", "MON", "M0N", "DYOR", "DY0R", "AQUA"]) {
    assert(symbolLooksReserved(s, TESTNET), s);
  }
  for (const s of ["ECAT", "CHECK", "XLMM", "USD", "MOON", "DYORX", "GRAD", "FULL", ""]) assert(!symbolLooksReserved(s, TESTNET), s);
});

Deno.test("a look-alike names the reserved ticker it reads as, never its own: what its warning says it isn't", () => {
  const cases: [string, string | null][] = [
    ["U5DC", "USDC"], ["USDĆ", "USDC"], ["USD\u0421", "USDC"], ["usdc", "USDC"], ["USDC", "USDC"], ["X1M", "XLM"], ["XIM", "XLM"],
    ["8TC", "BTC"], ["M0N", "MON"], ["DY0R", "DYOR"], ["ECAT", null], ["XLMM", null], ["", null],
  ];
  for (const [symbol, code] of cases) {
    assertEquals(imitatedSymbol(symbol, TESTNET), code, symbol);
    assertEquals(symbolLooksReserved(symbol, TESTNET), code !== null, symbol);
  }
  // A row says it only when it is a look-alike: the indexer's verdict for a launch.
  assertEquals(imitates("U5DC", true, TESTNET), { imitates: "USDC" });
  assertEquals(imitates("U5DC", false, TESTNET), {}, "a row that isn't a look-alike says nothing");
  assertEquals(imitates("ECAT", true, TESTNET), {}, "flagged under a reserved list that no longer has it: its own code stands");
});

Deno.test("create and metadata: tickers of 2–10 of A–Z and 0–9, refused when they look reserved; names of at most 32 bytes", () => {
  assertEquals(launchSymbol(" ecat "), "ECAT");
  assertEquals(launchSymbol("AB"), "AB");
  assertEquals(launchSymbol("ABCDEFGHIJ"), "ABCDEFGHIJ");
  for (const s of ["A", "ABCDEFGHIJK", "EC-AT", "ÉCAT", "", undefined, 7]) assertEquals(code(() => launchSymbol(s)), [400, "bad_symbol"], String(s));
  for (const s of ["XLM", "U5DC", "x1m", "USDC"]) assertEquals(code(() => launchSymbol(s)), [400, "look_alike_symbol"], s);
  assertEquals(launchName("  E2E Cat "), "E2E Cat");
  assertEquals(launchName("a".repeat(32)), "a".repeat(32));
  // 16 two-byte letters fit; one more byte doesn't. Emoji are four bytes each.
  assertEquals(launchName("é".repeat(16)), "é".repeat(16));
  assertThrows(() => launchName("é".repeat(16) + "x"), ApiError, "at most 32 bytes");
  assertThrows(() => launchName("🐱".repeat(9)), ApiError, "at most 32 bytes");
  assertThrows(() => launchName("   "), ApiError, "Name: 1–32 characters.");
  assertThrows(() => launchName(undefined), ApiError, "Name: 1–32 characters.");
});

Deno.test("names refuse control and invisible formatting characters, keep an emoji's joiners, and are composed (NFC) before their 32 bytes are counted", () => {
  const hidden = [
    "E2E\u202eCat", // a right-to-left override
    "\u2066Cat\u2069", // a left-to-right isolate and its end
    "Cat\u200bx", // a zero-width space
    "Ca\u200dt", // a zero-width joiner between letters
    "Ca\u200ct", // a zero-width non-joiner
    "Cat\u0007", // a control (bell)
    "Cat\tx",
    "Cat\nx", // a name is one line
    "Cat\u0085x", // a C1 control (next line)
    "Cat\u2028x", // the line separator
    "Cat\u2029x", // the paragraph separator
    "C\ufeffat", // a byte-order mark inside the name
    "Cat\u00adx", // a soft hyphen
    "C\ud800at", // a lone surrogate
    "a\u200d🐈", // a joiner before an emoji, but after a letter
    "🐈\u200da", // a joiner after an emoji, but before a letter
    "🐈\u200d\u200d⬛", // two joiners in a row
  ];
  for (const s of hidden) assertEquals(code(() => launchName(s)), [400, "bad_name"], JSON.stringify(s));
  assertThrows(() => launchName("E2E\u202eCat"), ApiError, "Name: no control or invisible characters.");
  // A joiner inside an emoji sequence is part of the emoji: a black cat, a technologist with a skin tone, a rainbow flag.
  for (const s of ["🐈\u200d⬛ Cat", "👩🏽\u200d💻", "🏳\ufe0f\u200d🌈 Pride"]) assert(launchName(s) === s, JSON.stringify(s));
  // Composed: an "e" and a combining accent are stored as one "é", so 16 of them are 32 bytes (48 as typed).
  assert(launchName("Cafe\u0301") === "Café");
  assert(launchName("e\u0301".repeat(16)) === "é".repeat(16));
  // Composing can lengthen text too (U+0958 composes to two characters): the 32 bytes are counted after it. Five fit
  // (30 bytes composed), six don't (36 composed, 18 as typed).
  assert(launchName("\u0958".repeat(5)) === "\u0915\u093c".repeat(5));
  assertThrows(() => launchName("\u0958".repeat(6)), ApiError, "at most 32 bytes");
});

Deno.test("names refuse letters and marks that draw nothing (Hangul fillers, blank braille, the combining grapheme joiner) and a variation selector that follows nothing it can vary, a Latin letter or an ASCII symbol included, and a digit's without its keycap; an emoji's, a keycap's, an ideograph's, a math symbol's or a Mongolian letter's own selector stays", () => {
  const hidden = [
    "\u3164\u3164\u3164", // Hangul fillers only: trim() keeps them, and the name would draw nothing
    "\u115f\u1160", // the Hangul choseong and jungseong fillers
    "USD\u115fCoin", // each filler on its own
    "USD\u1160Coin",
    "\uffa0\uffa0", // the halfwidth Hangul filler
    "\u3164USD Coin\u3164", // a real name padded with fillers
    "USD\u3164Coin", // a filler standing in for a space
    "USD\uffa0Coin",
    "\u2800\u2800", // blank braille only
    "USD\u2800Coin",
    "Cat\u034f", // the combining grapheme joiner
    "C\u034fat",
    "\ufe0f", // a selector alone
    "\ufe0fCat", // at the start
    "Cat \ufe0f", // after a space
    "\u2764\ufe0f\ufe0f", // a second selector after the first
    "\u2764\ufe0e\ufe0f", // a text-style selector, then an emoji-style one
    "Cat\u200b\ufe0f", // after a zero-width space
    "Cafe\u0301\ufe0f", // after a combining mark
    "\u3164\ufe0f", // after a filler
    "\u845b\udb40\udd00\udb40\udd01", // an ideograph with two ideographic selectors
    "Cat \udb40\udd00", // an ideographic selector after a space
    "\u1820\u180b\u180b", // a Mongolian free variation selector twice
    // After a character it has no forms of: one invisible selector after every letter would make two names that read
    // the same differ in bytes.
    "Cat\ufe0f", // a picture-style selector after a Latin letter
    "U\ufe0fS\ufe0fD\ufe0fC\ufe0f",
    "Cat\ufe00", // the first selector after a Latin letter
    "U\ufe00S\ufe00D\ufe00 Coin",
    "Cat\u{e0100}", // an ideographic selector after a Latin letter
    "a\u180b", // a Mongolian selector after a Latin letter
    "\u2764\u180b", // a Mongolian selector after an emoji
    "\u1000\u102d\ufe00", // after a Myanmar vowel sign (a mark), not the letter
    "\ue000\ufe0f", // after a private-use character
    // A digit, # or * takes a style selector only as a keycap's first character, with U+20E3 after it.
    "Coin1\ufe0f", // a picture-style selector after a digit, no keycap
    "Coin#\ufe0e", // a text-style selector after #, no keycap
    "*\ufe0f",
    "1\ufe0f2\ufe0f3\ufe0f", // one after every digit
    "1\ufe0f \u20e3", // the keycap mark not right after it
    // An ASCII symbol has no registered form: + < = > | ~ take no selector of U+FE00–U+FE0D.
    "A+\ufe00B",
    "1<\ufe002",
    "a=\ufe05b",
    "USD|\ufe01Coin",
    "Cat~\ufe00",
  ];
  for (const s of hidden) assertEquals(code(() => launchName(s)), [400, "bad_name"], JSON.stringify(s));
  assertThrows(() => launchName("\u3164\u3164"), ApiError, "Name: no control or invisible characters.");
  // A selector right after the character it varies is how that character is written: a red heart and a sun in their
  // picture style, a keycap, a flag joined from a selector'd emoji, an ideograph in a registered form, a Mongolian
  // letter's variant. The emoji joiners the rule kept before stay too.
  const kept = [
    "\u2764\ufe0f Cat", // ❤️
    "Sun \u2600\ufe0f", // ☀️
    "Cat \u0031\ufe0f\u20e3", // 1️⃣
    "\u{1f3f3}\ufe0f\u200d\u{1f308} Pride", // 🏳️‍🌈
    "\u2764\ufe0f\u200d\u{1f525}", // ❤️‍🔥
    "\u845b\u{e0100}\u57ce", // 葛 in its first registered form, then 城
    "\u1820\u180b", // a Mongolian letter and its first free variation selector
    "\u2764\ufe0e", // the text-style selector after what it varies
    "#\ufe0f\u20e3 Club", // a keycap: the digits, # and * are emoji too
    "A \u2229\ufe00 B", // a math symbol's registered form (an intersection with serifs)
    "\u845b\ufe00", // an ideograph's compatibility form
    "\u1000\ufe00", // a Myanmar letter's registered form
    "\u{1f408}\u200d\u2b1b Cat",
    "\u{1f469}\u{1f3fd}\u200d\u{1f4bb}",
    "*\ufe0f\u20e3 Star", // a keycap of *
    "0\ufe0e\u20e3", // a keycap in its text style
    "A \u222a\ufe00 B", // a union with serifs: a math symbol outside ASCII
    "\u4e00\ufe00\u4e8c", // an ideograph with a selector of its range, the rule not checking which are registered
  ];
  for (const s of kept) assert(launchName(s) === s.normalize("NFC"), JSON.stringify(s));
});

Deno.test("names refuse every default-ignorable code point and every noncharacter, the Khmer inherent vowels and the Khitan filler included, alone or padding a real name; the emoji joiner and the selectors the rule keeps, default-ignorable themselves, still pass, and so does a code point the runtime's Unicode doesn't assign yet, an emoji newer than it included", () => {
  const hidden = [
    "\u17b4", // a Khmer inherent vowel alone: the name would draw nothing
    "Pepe\u17b5\u17b5", // a real name padded with the other
    "Pe\u17b4pe",
    "\u{e0080}", // plane 14's unassigned code points after the tags, default-ignorable
    "Pepe\u{e01f0}", // and after the ideographic selectors
    "Pepe\u{e0fff}",
    "Pepe\u2065", // reserved among the invisible operators
    "Pepe\ufff0", // reserved before the specials, default-ignorable
    "Pepe\ufff8",
    "Pepe\uffff", // a noncharacter, which Unicode never assigns
    "Pepe\ufdd0", // another
    "Pepe\u{1fffe}",
    "Pepe\u{10ffff}",
    "\u{16fe4}", // the Khitan small script filler alone
    "Pepe\u{16fe4}",
    "Pepe\u{1bca0}", // a shorthand format control
    "Pepe\u{1d173}", // a musical format control
    "Pepe\u061c", // the Arabic letter mark
  ];
  for (const s of hidden) assertEquals(code(() => launchName(s)), [400, "bad_name"], JSON.stringify(s));
  assertThrows(() => launchName("\u17b4"), ApiError, "Name: no control or invisible characters.");
  // The joiners and selectors the rule keeps are default-ignorable too: taken out before the test, they pass.
  for (const s of ["\u{1f408}\u200d\u2b1b Cat", "\u2764\ufe0f Love", "\u1820\u180b", "\u845b\u{e0100}"]) {
    assert(launchName(s) === s, JSON.stringify(s));
  }
  // A code point the runtime's Unicode doesn't assign is no invisible character: the phone's keyboard can offer an
  // emoji newer than the edge runtime knows, and a code point never assigned draws as a missing glyph.
  for (
    const s of [
      "Coin \u{1fae9}", // an emoji of Unicode 16
      "Coin \u{1fac8}", // an emoji of Unicode 17, which Deno 2.9's Unicode doesn't assign yet
      "Coin\u0378", // unassigned in every Unicode version so far
    ]
  ) assert(launchName(s) === s, JSON.stringify(s));
});
