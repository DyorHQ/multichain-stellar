// Public profiles' @handles (docs/DESIGN-stellar-parity.md §6.19; docs/API-lite.md §18). A handle is the public name
// shown beside an account's launches, trades and holdings instead of its short G… address, so the server decides what
// may be one; the phone checks the format only, and shows the server's reasons in plain words.
//
// - Written as the user types it, a handle is trimmed and composed (NFC), refused when it holds a control, format or
//   other invisible character (launch_metadata.ts hasHidden, the launches' own check), then lowercased. What is left
//   must be 3 to 20 of a-z, 0-9 and _, with at least one letter or digit (a handle of underscores alone reads as
//   nothing). Anything else is 400 bad_handle with detail.reason "format". While the format is ASCII alone it refuses
//   every invisible character, and every character NFC would change, by itself: the composition and the invisible
//   check are there so the rule stays whole if the format ever takes more than ASCII.
// - Its fold is how it reads: the upper-cased handle with its underscores removed, through symbols.ts foldSymbol (0
//   reads as O, 1 and L as I, 5 as S, 8 as B), so "dy0rhq", "DyorHQ" and "d_y_o_r_h_q" all fold to DYORHQ. Two handles
//   with one fold read alike, and only one account may hold a fold (lite.profiles.handle_fold, unique; the migration
//   checks the fold against the handle). handleFold is the one place it is worked out.
// - Refused as "reserved": a fold equal to one of RESERVED_NAMES' folds (the names staff and the platform answer to),
//   or containing one of RESERVED_PARTS' (so "dyorhq_support" and "the_admin" can't pass for DyorHQ's own accounts,
//   nor "stellar_moderador", in Spanish and Portuguese).
//   RESERVED_NAMES also names compounds that pass for the platform's or the network's own accounts ("stellarhq",
//   "securityteam", "noreply"), and misspellings that sit inside ordinary handles ("offical", "oficial", "suport"),
//   each matched whole, never as a part, so "stellarfan", "koffi_caleb" and "kofi_claire" stay ordinary handles.
//   Refused as "blocked": a fold that contains a word of a short list of slurs and profanity, kept here in ROT13 so the
//   source doesn't spell them out, each folded the same way. Each is 400 bad_handle with that detail.reason. These two
//   checks read the handle wider (readings, lookAlikes): with the other digits people write for letters (2 as Z, 3 as
//   E, 4 as A, 6 and 9 as G, 7 as T), save the year a handle may end with ("kevin_1994"), whose digits stay digits but
//   for its first, which a second reading takes as a letter too ("officia1999"); and letter by letter, with each M of
//   a name or word also found as "rn" or "nn", each W as "vv", each D as "cl" and each Q as "g" (the fold has already
//   made L an I, so "cl", "c1" and "ci" all read as CI there, and 9 reads as G). A name or word of five letters or more
//   also takes its own "rn" and "vv" as the m and w they are drawn like; a reserved name of five letters or more, and a
//   reserved part of six or more, also takes a run of each of its letters ("stelllarhq", "suppport"). So "4dmin",
//   "mod3rator", "st3llar", "clyorhq", "adnnin", "stellarh9", "stellametwork", "stellarnetvvork", "offiicial" and
//   "officia1_999" are reserved too. Only these checks read it so: the fold itself, its uniqueness and the migration's
//   check stay as they are, since "b4" and "ba" are two different handles.
// - Refused as "taken" (409 handle_taken): another account's handle has the fold. As "held" (409 handle_taken): the
//   fold is held for another account, which gave that handle up less than HOLD_DAYS ago and may take it back
//   (lite.handle_holds; profiles.ts).
// The checks a request can make without the database (format, reserved, blocked) are here; taken and held are
// profiles.ts's, under the lock that sets the handle.
import { ApiError, bad } from "./http.ts";
import { hasHidden } from "./launch_metadata.ts";
import { foldSymbol } from "./symbols.ts";

/** A handle once trimmed, composed and lowercased. */
export const HANDLE = /^[a-z0-9_]{3,20}$/;
/** How long after an account's handle is set, changed, cleared or deleted with its profile it may next be set,
 *  changed or cleared: a day. The first handle an account ever sets is never held back (profiles.ts). */
export const HANDLE_COOLDOWN_MS = 24 * 60 * 60 * 1000;
/** How long a handle given up (changed, cleared, or deleted with the profile) stays held for the account that gave it
 *  up. */
export const HOLD_DAYS = 14;
/** The longest text read as a handle at all: anything longer is "format" without being composed or looked at. */
const RAW_MAX = 100;

/** Why a handle can't be had. The first three are the handle's own (400 bad_handle), the last two the database's (409
 *  handle_taken); GET /v1/handle/:handle/available answers each as its `reason`. */
export type HandleRefusal = "format" | "reserved" | "blocked";
export type HandleConflict = "taken" | "held";

/** Names no handle may read as: DyorHQ, its staff and the platform's roles, and words a client could take for no name;
 *  then compounds of them, and of the network's own names (Stellar, the SDF), that read as an account of the platform,
 *  the network or their staff, or as a notice from them. Each is matched whole, by its fold, never as a part of a
 *  longer handle: "stellar" inside a handle ("stellarfan", "stellar_jo") is how people name themselves after the
 *  network, so only the compounds named here are refused. A compound some part already refuses ("teamdyor", by
 *  "dyor") is named all the same, so it stays refused whatever becomes of the parts. */
export const RESERVED_NAMES = [
  "dyorhq",
  "dyor",
  "admin",
  "administrator",
  "support",
  "stellar",
  "official",
  "moderator",
  "mod",
  "help",
  "team",
  "staff",
  "security",
  "system",
  "root",
  "api",
  "null",
  "undefined",
  "everyone",
  // Compounds.
  "stellarhq",
  "stellarorg",
  "stellarfoundation",
  "stellarteam",
  "stellardev",
  "stellarmod",
  "stellarstaff",
  "stellarhelp",
  "stellarsecurity",
  "stellarnetwork",
  "sdf",
  "sdfteam",
  "teamdyor",
  "securityteam",
  "securityalert",
  "securitynotice",
  "helpdesk",
  "helpcenter",
  "helpteam",
  "modteam",
  "staffteam",
  "staffhelp",
  "systemnotice",
  "systemalert",
  "noreply",
  "donotreply",
  // Official and support misspelt, or in Spanish and Portuguese, matched whole: as parts they would refuse ordinary
  // handles that run a name into a word ("koffi_caleb", "kofi_claire", "katsu_port").
  "offical",
  "oficial",
  "suport",
] as const;

/** Names no handle may contain, folded: each passes for DyorHQ's own accounts wherever it stands in a handle. The last
 *  is moderator as it is written in Spanish and Portuguese ("moderador"), which sits inside no English word or name
 *  run into one. */
export const RESERVED_PARTS = [
  "dyorhq",
  "dyor",
  "admin",
  "official",
  "support",
  "moderator",
  "moderador",
] as const;

/** Slurs and profanity no handle may contain, in ROT13 (a↔n, b↔o, …), so the source doesn't spell them out. Each is
 *  folded like a handle and matched anywhere in a handle's fold. The list is short on purpose: a word that sits
 *  inside common names or words (as many short ones do) would refuse handles nobody meant as an insult. */
const BLOCKED_ROT13 = [
  "avttre",
  "avttn",
  "snttbg",
  "ergneq",
  "genaal",
  "jrgonpx",
  "xvxr",
  "puvax",
  "shpx",
  "phag",
  "juber",
  "ovgpu",
  "fyhg",
  "cbea",
  "uvgyre",
  "nffubyr",
  "onfgneq",
  "qvpxurnq",
  "pbpxfhpxre",
  "wvmm",
];

/** `text` with each ASCII letter moved 13 places (ROT13, its own inverse). Tests use it to name a blocked word
 *  without spelling it out. */
export function rot13(text: string): string {
  return text.replace(/[a-z]/gi, (c) => {
    const base = c <= "Z" ? 65 : 97;
    return String.fromCharCode(((c.charCodeAt(0) - base + 13) % 26) + base);
  });
}

/** How `handle` reads (lowercase handle in, upper case out): its underscores removed, then symbols.ts foldSymbol. For a
 *  handle of a-z, 0-9 and _ that is the upper case with 0→O, 1→I, L→I, 5→S and 8→B, which the migration's check
 *  repeats in SQL (translate(upper(replace(handle, '_', '')), '01L58', 'OIISB')). */
export function handleFold(handle: string): string {
  return foldSymbol(handle.toUpperCase().replace(/_/g, ""));
}

/** The digits the fold leaves as they are, read as the letters people write them for to slip a name or a word past a
 *  list ("4dmin", "st3llar", "h1tl3r"). With the fold's own (0, 1, 5, 8), every digit then reads as a letter, save the
 *  last three of a year a handle ends with (TRAILING_YEAR, readings). */
const WIDER_DIGITS: Record<string, string> = { "2": "Z", "3": "E", "4": "A", "6": "G", "7": "T", "9": "G" };

/** A year a handle ends with, its underscores removed: a run of exactly four digits from 1900 to 2099 with no digit
 *  before it ("kevin_1994", "jo_19_94"). People put the year they were born or started after a name, and read as
 *  letters a year's digits can spell a word with the last letters of the name before it. */
const TRAILING_YEAR = /(?<!\d)(?:19|20)\d\d$/;

/** `text` (a handle without its underscores, or a name or word) folded, with WIDER_DIGITS read as their letters, so
 *  letters alone. A name or a word holds no digit (each entry is read this way before it is matched, lookAlikes), so a
 *  digit read as a letter can only stand for one, never be one of a name's own. */
function wide(text: string): string {
  return handleFold(text).replace(/[234679]/g, (d) => WIDER_DIGITS[d]);
}

/** How the reserved and blocked checks read a handle, each reading matched on its own and the handle refused when
 *  either is: every digit as a letter (wide). A handle that ends with a year (TRAILING_YEAR) is read twice: with the
 *  year kept as the four digits it is written with, which are part of no name or word ("kevin_1994"); and with the
 *  year's first digit read as a letter and its other three kept as digits, so a name or word whose last letter is
 *  written as that digit is found all the same ("officia1999", "officia1_999", read as official with 999 after it).
 *  The year's other three digits are never read as letters, so neither reading spells more with the letters before a
 *  year than its first digit can, and a reserved name, matched whole, is no more found in a handle that runs on into a
 *  year than in one that runs on into other digits. */
function readings(handle: string): string[] {
  const joined = handle.replace(/_/g, "");
  const year = TRAILING_YEAR.exec(joined)?.[0];
  if (!year) return [wide(joined)];
  const head = joined.slice(0, joined.length - year.length);
  return [wide(head) + year, wide(head + year[0]) + year.slice(1)];
}

/** What is drawn like a letter of a name, as a handle's readings hold it: m like "rn" and "nn", w like "vv", d like
 *  "cl" (the fold has made every L an I, so "CI" is how "cl", "c1" and "ci" read), and q like g (and like 9, which the
 *  reading makes a G). */
const DRAWN_ALIKE: Record<string, string[]> = { M: ["RN", "NN"], W: ["VV"], D: ["CI"], Q: ["G"] };

/** A pair of a name's own letters drawn like one letter, the other way round: "rn" like m, "vv" like w. A name's own
 *  "cl" stays "cl" (official is not found in "offidal"): the d it would leave sits in more ordinary handles than
 *  look-alikes are written with. */
const PAIR_DRAWN_AS: Record<string, string> = { RN: "M", VV: "W" };

/** The longest name or word whose own pairs stay pairs (PAIR_DRAWN_AS): a form this short with a pair read as one
 *  letter would leave three letters, which many ordinary words hold. */
const SHORT = 4;

/** The fewest letters a reserved name has, and a reserved part, for each of its letters to also match a run of itself
 *  (lookAlikes). A blocked word's never do. */
const NAME_RUNS_FROM = 5;
const PART_RUNS_FROM = 6;

/** A name's or word's pattern, matched against a handle's readings: the name read like a handle, then letter by
 *  letter, each letter as itself and as what is drawn like it (DRAWN_ALIKE); in a name longer than SHORT, each of its
 *  own pairs in PAIR_DRAWN_AS also as the one letter ("stellametwork"); in a name of `runsFrom` letters or more, each
 *  letter also as a run of itself ("stelllarhq", "suppport", "moderattor", and "ste1llarhq", the fold having made i, l
 *  and 1 one letter); the whole reading when `whole`, else anywhere in it.
 *  Runs are for reserved names of NAME_RUNS_FROM letters or more, matched whole, and reserved parts of PART_RUNS_FROM
 *  or more (dyorhq, official, support, moderator, moderador), never for blocked words, the shorter parts (admin, dyor)
 *  or shorter names: a run of a letter is how ordinary names and words run together are spelt, and a short part or
 *  word found through one sits inside them ("brad_milner" would hold admin read so, and "techlink", "phil_tiller" and
 *  "class_holler" a blocked word).
 *  Matching letter by letter is what keeps a name's own letters its own: a pair is read as one letter only where the
 *  name has that letter. Read the other way, the whole handle rewritten first with every pair as its letter, a
 *  look-alike could eat a letter of the name: "clyor_news" reads CIYORNEWS, whose RN would become M (CIYOMEWS) and
 *  hide the "dyor" in front of it, and "stellarnetvvork" would lose stellarnetwork's own RN to an M along with its VV.
 *  A name that holds such a pair as letters of its own (official's CI, stellarnetwork's RN) is still found as it is
 *  written, since each of its letters also matches itself.
 *  What these readings leave to reports and moderation: a blocked word, dyor, or admin inside a longer handle, with a
 *  letter doubled ("dyoor", "the_admiin"); a name with a letter dropped or changed ("stelarhq", "stellerhq"); d
 *  written "ol" ("olyorhq"); official, support and moderator misspelt or in other languages, but for "moderador"
 *  anywhere and "offical", "oficial" and "suport" whole ("the_offical", "suporte"); and a word whose last two letters
 *  or more are written as the digits of a year the handle ends with (only the year's first digit is also read as a
 *  letter). */
function lookAlikes(name: string, whole: boolean, runsFrom: number): RegExp {
  const read = wide(name);
  const pairs = read.length > SHORT;
  const runs = read.length >= runsFrom;
  const letter = (c: string) => {
    const self = runs ? `${c}+` : c;
    return DRAWN_ALIKE[c] ? `(?:${self}|${DRAWN_ALIKE[c].join("|")})` : self;
  };
  let pattern = "";
  for (let i = 0; i < read.length; i++) {
    const pair = read.slice(i, i + 2);
    if (pairs && PAIR_DRAWN_AS[pair]) {
      pattern += `(?:${PAIR_DRAWN_AS[pair]}|${letter(read[i])}${letter(read[i + 1])})`;
      i++;
    } else {
      pattern += letter(read[i]);
    }
  }
  return new RegExp(whole ? `^${pattern}$` : pattern);
}

const RESERVED_NAME_PATTERNS = RESERVED_NAMES.map((n) => lookAlikes(n, true, NAME_RUNS_FROM));
const RESERVED_PART_PATTERNS = RESERVED_PARTS.map((p) => lookAlikes(p, false, PART_RUNS_FROM));
const BLOCKED_PATTERNS = BLOCKED_ROT13.map((w) => lookAlikes(rot13(w), false, Infinity));

/** A handle as typed, trimmed, composed and lowercased, or null when it can't be one (not text, longer than RAW_MAX,
 *  an invisible character, or outside HANDLE once lowercased, or underscores alone). */
export function normalizeHandle(raw: unknown): string | null {
  if (typeof raw !== "string" || raw.length > RAW_MAX) return null;
  const trimmed = raw.trim().normalize("NFC");
  if (hasHidden(trimmed, false)) return null;
  const handle = trimmed.toLowerCase();
  return HANDLE.test(handle) && /[a-z0-9]/.test(handle) ? handle : null;
}

/** Why the handle `handle` (normalized) can't be had whoever asks, or null: "reserved" when one of its readings (every
 *  digit as a letter, but for a year it ends with: its four digits kept, or all but its first) is a reserved name's or
 *  contains a reserved part's, letter by letter with each M, W, D and Q also found as what is drawn like it, a longer
 *  name's own rn and vv as m and w, and in a long reserved name or part each letter also as a run (lookAlikes);
 *  "blocked" when one contains a blocked word's the same way, with no runs. */
export function handleRefusal(handle: string): HandleRefusal | null {
  const reads = readings(handle);
  const found = (patterns: RegExp[]) => reads.some((read) => patterns.some((p) => p.test(read)));
  if (found(RESERVED_NAME_PATTERNS) || found(RESERVED_PART_PATTERNS)) return "reserved";
  if (found(BLOCKED_PATTERNS)) return "blocked";
  return null;
}

/** What the database is asked about a handle that passes its own checks. */
export interface CheckedHandle {
  handle: string;
  fold: string;
}

/** The verdict on `raw` as GET /v1/handle/:handle/available gives it before the database: the handle and its fold, or
 *  why it can't be had. */
export function handleVerdict(raw: unknown): CheckedHandle | { refusal: HandleRefusal } {
  const handle = normalizeHandle(raw);
  if (handle === null) return { refusal: "format" };
  const refusal = handleRefusal(handle);
  return refusal ? { refusal } : { handle, fold: handleFold(handle) };
}

const REFUSALS: Record<HandleRefusal, string> = {
  format: "A handle is 3 to 20 letters, digits or underscores.",
  reserved: "That handle is reserved. Choose another.",
  blocked: "That handle isn't allowed. Choose another.",
};

/** `raw` as a handle a profile may take, or 400 bad_handle with detail.reason format, reserved or blocked. */
export function checkHandle(raw: unknown): CheckedHandle {
  const v = handleVerdict(raw);
  if ("refusal" in v) throw bad("bad_handle", REFUSALS[v.refusal], { reason: v.refusal });
  return v;
}

const CONFLICTS: Record<HandleConflict, string> = {
  taken: "That handle is taken. Choose another.",
  held: "That handle was just given up and is held for its owner for a while. Choose another.",
};

/** 409 handle_taken with detail.reason taken or held. */
export function handleTaken(reason: HandleConflict): ApiError {
  return new ApiError(409, "handle_taken", CONFLICTS[reason], { reason });
}
