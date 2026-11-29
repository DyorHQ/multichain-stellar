// Public profiles' @handles, as the server checks them before the database (_shared/handles.ts; docs/API-lite.md §18):
// - a handle is trimmed, composed (NFC) and lowercased, then must be 3 to 20 of a-z, 0-9 and _ with a letter or digit;
//   an invisible character anywhere refuses it, and so does anything else: 400 bad_handle, reason "format";
// - its fold (upper case, underscores removed, 0 as O, 1 and L as I, 5 as S, 8 as B) is how it reads, so look-alikes
//   fold together, and the migration's SQL check works the fold out the same way for every character a handle may hold;
// - a fold equal to a reserved name's, or containing a reserved part's, is "reserved"; one containing a blocked word's
//   (the list is kept in ROT13, and so are the words named here) is "blocked"; both checks also read the handle with
//   the other digits written for letters (2 Z, 3 E, 4 A, 6 and 9 G, 7 T), save a year 1900 to 2099 it ends with,
//   whose four digits stay digits in one reading and all but the first in another, and match each name or word letter
//   by letter with its m also found as rn or nn, its w as vv, its d as cl (c1, ci) and its q as g, which the stored
//   fold doesn't, so a pair beside a name never eats one of its letters, and ordinary handles with digits or those
//   pairs still pass; a name that holds such a pair as letters of its own is still found, spelled with digits or with
//   its other letters written as pairs; a name or word of five letters or more also has its own rn and vv read as m
//   and w; a reserved name of five letters or more, and a reserved part of six or more, also takes a run of each of
//   its letters, while a blocked word, admin, dyor and a shorter name count their letters exactly;
// - moderador (Spanish and Portuguese) is a reserved part; offical, oficial and suport (misspelt, or Spanish and
//   Portuguese) are reserved names, matched whole;
// - compounds that read as the platform's or the network's own accounts are reserved as whole names, never as parts,
//   so handles named after the network still pass;
// - the verdict for the availability check names the same reasons, and the conflicts (taken, held) are 409
//   handle_taken with that reason.
import { assert, assertEquals, assertThrows } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const h = await import("../../supabase/functions/_shared/handles.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");

/** The bad_handle refusal's reason for `raw`, or null when it passes. */
function refusalOf(raw: unknown): string | null {
  try {
    h.checkHandle(raw);
    return null;
  } catch (err) {
    assert(err instanceof ApiError, String(err));
    assertEquals([err.status, err.code], [400, "bad_handle"]);
    return (err.detail as { reason: string }).reason;
  }
}

Deno.test("a handle is 3 to 20 of a-z, 0-9 and _ once trimmed and lowercased, with at least one letter or digit; anything else is bad_handle, reason format", () => {
  for (const ok of ["abc", "crypto_fan", "a_b", "x".repeat(20), "007", "_bob_"]) assertEquals(refusalOf(ok), null, ok);
  for (const bad of ["ab", "", "   ", "x".repeat(21), "al-ice", "al ice", "al.ice", "alice!", "___", "__", "\u00e9mile", "ali\u00dfe", "\u043c\u0430\u0440\u0438\u044f", 7, null, {}, ["alice"]]) {
    assertEquals(refusalOf(bad), "format", JSON.stringify(bad));
  }
  // Text far longer than a handle is refused before it is composed or read further.
  assertEquals(refusalOf("a".repeat(10_000)), "format");
});

Deno.test("a handle is composed, trimmed and lowercased before its checks: the stored handle is the plain one", () => {
  assertEquals(h.checkHandle("  Alice_01 ").handle, "alice_01");
  assertEquals(h.checkHandle("BOB").handle, "bob");
  // The Kelvin sign (U+212A) reads as the letter it is drawn as: NFC composes it to a plain K, and lowercasing alone
  // would give k too. (No other character becomes a-z, 0-9 or _ by NFC, so the format refuses whatever NFC changes.)
  assertEquals(h.checkHandle("\u212aate").handle, "kate");
  assertEquals(h.normalizeHandle("CaRoL"), "carol");
  // A combining accent composes with its letter into one outside a-z.
  assertEquals(h.normalizeHandle("carol\u0301"), null);
  assertEquals(h.normalizeHandle("e\u0301mile"), null);
});

Deno.test("an invisible or direction-changing character anywhere refuses a handle, whatever is around it", () => {
  for (const hidden of ["\u200b", "\u200d", "\u202e", "\u2066", "\u00ad", "\u{e0041}", "\u0007", "\u3164", "\ufe0f"]) {
    for (const raw of [`alice${hidden}`, `${hidden}alice`, `al${hidden}ice`]) {
      assertEquals(refusalOf(raw), "format", JSON.stringify(raw));
    }
  }
  // A byte-order mark is whitespace to trim(), so one at either end is trimmed away; inside, it refuses the handle.
  assertEquals(refusalOf("al\ufeffice"), "format");
});

Deno.test("look-alikes share one fold: digits drawn like letters, L drawn like I, underscores and case ignored", () => {
  for (const alike of ["dyorhq", "DyorHQ", "dy0rhq", "d_y_o_r_h_q", "DY0R_HQ"]) assertEquals(h.handleFold(alike.toLowerCase()), "DYORHQ", alike);
  assertEquals(h.handleFold("alice1"), h.handleFold("a_l_i_c_e_i"));
  assertEquals(h.handleFold("bob_58"), "BOBSB");
  assertEquals(h.handleFold("hello"), h.handleFold("he11o"));
  assert(h.handleFold("alice") !== h.handleFold("alicf"));
});

Deno.test("the migration's SQL fold (translate(upper(replace(handle, '_', '')), '01L58', 'OIISB')) is the server's for every character a handle may hold", () => {
  const sqlFold = (handle: string) => [...handle.replace(/_/g, "").toUpperCase()].map((c) => ({ "0": "O", "1": "I", L: "I", "5": "S", "8": "B" } as Record<string, string>)[c] ?? c).join("");
  const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789_";
  for (const c of alphabet) assertEquals(h.handleFold(`${c}${c}${c}`), sqlFold(`${c}${c}${c}`), c);
  assertEquals(h.handleFold("l0_5ub8"), "IOSUBB");
});

Deno.test("a handle whose fold is a reserved name, or a look-alike of one, is reserved", () => {
  for (const name of h.RESERVED_NAMES) {
    // Split with underscores, letter by letter where that fits 20 characters, else once.
    const spaced = name.split("").join("_");
    for (const raw of [name, name.toUpperCase(), spaced.length <= 20 ? spaced : `${name.slice(0, 4)}_${name.slice(4)}`]) {
      if (raw.replace(/_/g, "").length < 3) continue;
      assertEquals(refusalOf(raw), "reserved", raw);
    }
  }
  for (const alike of ["dy0rhq", "d_y_o_r_h_q", "DyorHQ", "adm1n", "supp0rt", "he1p", "r00t", "nu11", "ap1", "m0d", "5taff", "0fficia1"]) {
    assertEquals(refusalOf(alike), "reserved", alike);
  }
  // Names close to a reserved one but reading otherwise pass.
  for (const fine of ["helpful_hand"]) assertEquals(refusalOf(fine), null, fine);
});

Deno.test("a handle containing a reserved part anywhere, a look-alike of it included, is reserved", () => {
  for (const raw of ["dyorhq_support", "real_dyor", "the_admin", "official_bob", "support_desk", "chat_moderator", "x_dy0r_x"]) {
    assertEquals(refusalOf(raw), "reserved", raw);
  }
  // A part made of the fold's look-alikes: "adm1n" inside, "0ffic1al" inside.
  assertEquals(refusalOf("xadm1nx"), "reserved");
  assertEquals(refusalOf("0ffic1al_news"), "reserved");
});

Deno.test("a handle containing a blocked word anywhere, a look-alike or a split with underscores included, is blocked; the list is kept in ROT13", async () => {
  // The words, named in ROT13 here as in the source.
  const word = h.rot13("shpx");
  const slur = h.rot13("avttre");
  for (const raw of [word, `${word}_you`, `x${word}x`, word.split("").join("_"), word.toUpperCase(), slur, `the_${slur}s`, h.rot13("fyhg")]) {
    assertEquals(refusalOf(raw), "blocked", h.rot13(raw));
  }
  // Look-alikes through the fold: 1 for i, 0 for o.
  assertEquals(refusalOf(h.rot13("ovgpu").replace("i", "1")), "blocked");
  assertEquals(refusalOf(h.rot13("cbea").replace("o", "0")), "blocked");
  // A reserved handle that also holds a blocked word is refused as reserved, the first check.
  assertEquals(refusalOf(`admin_${word}`), "reserved");
  // The source never spells a blocked word out: none of the plain words appears in handles.ts.
  const source = await Deno.readTextFile(new URL("../../supabase/functions/_shared/handles.ts", import.meta.url));
  for (const plain of [word, slur, h.rot13("phag"), h.rot13("ovgpu")]) assert(!source.toLowerCase().includes(plain), "a blocked word in plain text");
  // ROT13 is its own inverse.
  assertEquals(h.rot13(h.rot13("Hello_World")), "Hello_World");
});

Deno.test("the reserved and blocked checks also read other digits as the letters written with them, and rn as m, vv as w: 4dmin, mod3rator and st3llar are reserved", () => {
  for (const raw of ["4dmin", "4dministrator", "mod3rator", "st3llar", "h3lp", "t3am", "7eam", "syst3m", "s3curity", "3veryone", "4pi", "r007", "adrnin", "rnoderator", "x_4dm1n_x", "5upp0r7"]) {
    assertEquals(refusalOf(raw), "reserved", raw);
  }
  // Blocked words spelled with digits or letter pairs (each built from its ROT13 form, so none is spelled out here).
  const spelled = [
    h.rot13("avttre").replace("e", "3"),
    h.rot13("avttre").replace("gg", "99"),
    h.rot13("snttbg").replace("a", "4").replace("gg", "66"),
    h.rot13("uvgyre").replace("i", "1").replace("e", "3"),
    h.rot13("phag").replace("t", "7"),
    h.rot13("juber").replace("w", "vv"),
  ];
  for (const raw of spelled) assertEquals(refusalOf(raw), "blocked", h.rot13(raw));
  // Only these checks read so: the stored fold, and so uniqueness, keeps digits the fold doesn't take as letters.
  assertEquals([h.handleFold("4dmin_fan"), h.handleFold("b4"), h.handleFold("ba")], ["4DMINFAN", "B4", "BA"]);
  assertEquals(h.handleVerdict("bob_2024"), { handle: "bob_2024", fold: "BOB2O24" });
});

Deno.test("the reserved and blocked checks read cl, c1 and ci as d: clyorhq, c1yorhq, cly0r and rnoclerator are reserved, and ordinary handles with cl or ci pass", () => {
  for (const raw of ["clyorhq", "c1yorhq", "ciyorhq", "cly0r", "rnoclerator", "x_clyor_x", "CLYORHQ"]) assertEquals(refusalOf(raw), "reserved", raw);
  // A blocked word spelled with cl for its d (built from its ROT13 form, so it isn't spelled out here).
  const spelled = h.rot13("qvpxurnq").replace("d", "cl");
  assertEquals(refusalOf(spelled), "blocked", h.rot13(spelled));
  for (const ok of ["clara", "cloud", "uncle", "cyclist", "click", "social", "circle", "decimal", "classic", "cinema", "clever_cat", "civic_1"]) {
    assertEquals(refusalOf(ok), null, ok);
  }
  // The stored fold keeps them as they are: "cl" and "d" are two different handles.
  assertEquals([h.handleFold("clyorhq"), h.handleFold("dyorhq")], ["CIYORHQ", "DYORHQ"]);
});

Deno.test("a reserved name that holds one of the pairs read wider (official's ci, stellarnetwork's rn) is still found when it is spelled with digits", () => {
  for (const raw of ["0ffici4l", "0ffici4l_news", "st3llarnetwork", "0ff1c14l"]) assertEquals(refusalOf(raw), "reserved", raw);
});

Deno.test("names are matched letter by letter: a pair beside a reserved name never eats one of its letters, and a name's own rn stays its own while its w is written vv", () => {
  // "clyor_news" reads CIYORNEWS: read as a whole, its RN would become an M first (CIYOMEWS) and hide the dyor in front
  // of it. Letter by letter, the CI is dyor's D and the RN is left as it is. The same after moderator's R, before its
  // own N, and with digits.
  for (const raw of ["clyor_news", "cly0r_nft", "c1yornation", "clyor_now", "clyorn", "rnoclerator_news", "rnoderatornyc", "rnoderat0r_n"]) {
    assertEquals(refusalOf(raw), "reserved", raw);
  }
  // stellarnetwork, a compound matched whole, holds its own RN: its W written as vv is found all the same.
  for (const raw of ["stellarnetvvork", "5tellarnetvvork", "st3llarnetvvork", "stellar_netvvork"]) assertEquals(refusalOf(raw), "reserved", raw);
  // A pair in a run of its letter: a blocked word's w written vv right after another v (built from its ROT13 form).
  const spelled = h.rot13("juber").replace("w", "vvv");
  assertEquals(refusalOf(spelled), "blocked", h.rot13(spelled));
  assertEquals(refusalOf(`x_${spelled}`), "blocked", h.rot13(spelled));
  // The cases read before stay refused, and ordinary handles with those letters still pass.
  for (const raw of ["clyorhq", "c1yorhq", "cly0r", "rnoclerator", "0ffici4l", "st3llarnetwork", "dy0r_hq"]) assertEquals(refusalOf(raw), "reserved", raw);
  for (const ok of ["clara", "cloud", "uncle", "cyclist", "click", "social", "circle", "decimal", "stellarfan", "stellar_jo", "helpme", "modern", "warn", "corn", "journal"]) {
    assertEquals(refusalOf(ok), null, ok);
  }
});

Deno.test("a reserved name of five letters or more, and a reserved part of six or more, takes a run of each of its letters: stelllarhq, offiicial, suppport and moderattor are reserved", () => {
  for (const raw of [
    "stelllarhq", "ste1llarhq", "stel1lar_hq", "stelllarteam", "stellarhqq", "offiicial", "officiial", "offficial_news", "suppport",
    "dyorhq_suppport", "moderattor", "the_moderattor", "dyoorhq", "x_dyorrhq", "admiin", "adm1in", "stafff",
  ]) {
    assertEquals(refusalOf(raw), "reserved", raw);
  }
  // A blocked word, the parts admin and dyor, and a name under five letters count their letters exactly, so ordinary
  // handles with a letter run beside them pass.
  for (const ok of [
    "techlink", "launch_link", "matchlink", "chill_ink", "phil_tiller", "class_holler", "brad_milner", "conrad_milling", "booklike",
    "desklike", "milling", "chilling", "illinois", "billie", "lilly", "hello", "balloon", "mood", "teammate",
  ]) {
    assertEquals(refusalOf(ok), null, ok);
  }
});

Deno.test("nn reads as m, and g or 9 as q: adnnin, nnod, systenn and stellarh9 are reserved; ol is not read as d", () => {
  for (const raw of ["adnnin", "nnoderator", "nnod", "stellarnnod", "stellarteann", "systenn", "the_adnnin"]) assertEquals(refusalOf(raw), "reserved", raw);
  for (const raw of ["stellarh9", "ste11arh9", "stellar_hg", "5tellarh9", "dyorh9"]) assertEquals(refusalOf(raw), "reserved", raw);
  // Ordinary handles with nn, ol or g pass, and so do words ending in ol or oly run into york or a word starting with
  // or.
  for (const ok of ["summer", "dinner", "banner", "tunnel", "connor", "annie", "gold", "bold", "cold", "mold", "solid", "fold", "hold", "hq_fan"]) {
    assertEquals(refusalOf(ok), null, ok);
  }
  for (const ok of ["holy_order", "carol_york", "cool_york", "school_york", "polyorama", "mool", "soif"]) assertEquals(refusalOf(ok), null, ok);
});

Deno.test("a name of five letters or more also has its own rn and vv read as m and w: stellametwork is reserved; its own cl stays cl, and a shorter word keeps its pairs", () => {
  for (const raw of ["stellametwork", "stella_metwork", "5tellametwork"]) assertEquals(refusalOf(raw), "reserved", raw);
  for (const ok of ["kofi_daily", "lofi_daily"]) assertEquals(refusalOf(ok), null, ok);
  // A four-letter word's own pair is left a pair, so the three letters it would leave refuse nothing.
  for (const ok of ["pompom", "pom_fan", "pomegranate", "pompous"]) assertEquals(refusalOf(ok), null, ok);
});

Deno.test("moderator in Spanish and Portuguese is a reserved part (moderador); official and support misspelt or in Spanish and Portuguese are reserved names, matched whole (offical, oficial, suport)", () => {
  for (const raw of ["offical", "0ffica1", "offiical", "moderador", "stellar_moderador", "oficial", "0fic1al", "suport", "su_port", "admln"]) {
    assertEquals(refusalOf(raw), "reserved", raw);
  }
  // Every reserved part is refused wherever it stands.
  for (const part of h.RESERVED_PARTS) assertEquals(refusalOf(`x_${part}_x`), "reserved", part);
  // offical, oficial and suport inside a longer handle are ordinary names and words run together; "the_offical" passes
  // with them.
  for (const ok of ["koffi_caleb", "koffi_calvin", "koffi_cairo", "koffical", "kofi_claire", "katsu_port", "jitsu_portal", "su_porter", "the_offical"]) {
    assertEquals(refusalOf(ok), null, ok);
  }
});

Deno.test("a year 1900 to 2099 a handle ends with keeps its four digits as digits: a name and the year it was born pass", () => {
  // Read as letters, these years' digits would spell a blocked word with the name's last letter.
  for (const ok of ["kevin1994", "brian_1994", "susan1994", "jordan_19_94", "allen_1994", "dean1994"]) assertEquals(refusalOf(ok), null, ok);
  // The fold, and so uniqueness, reads the year as ever.
  assertEquals(h.handleVerdict("kevin_1994"), { handle: "kevin_1994", fold: "KEVINI994" });
  // A year doesn't hide what comes before it.
  for (const raw of ["admin1994", "dyor_2024", "4dmin_2001", "the_official_1999"]) assertEquals(refusalOf(raw), "reserved", raw);
  // Anywhere else, and in a run of other than four digits, the same digits read as letters (built from the ROT13 form).
  const spelled = h.rot13("avttn").replace("i", "1").replace("gg", "99").replace(/a$/, "4");
  for (const raw of [`${spelled}_fan`, `${spelled}5`, `x_${spelled}0`]) assertEquals(refusalOf(raw), "blocked", h.rot13(raw));
});

Deno.test("a year's first digit is also read as a letter, its other three never: a name's last letter written as it is found, and a name and its year still pass", () => {
  // official's l written as the 1 of 19xx, with or without an underscore after it ("officia1_999" folds as
  // "official_999" does).
  for (const raw of ["officia1999", "officia1_999", "the_off1cia1_999", "0fficia1999"]) assertEquals(refusalOf(raw), "reserved", raw);
  assertEquals(h.handleFold("officia1_999"), h.handleFold("official_999"));
  // Blocked words with their last d written c1, that 1 the first digit of 19xx, and with their last z written as the 2
  // of 20xx (each built from its ROT13 form, so none is spelled out here).
  const spelled = [
    h.rot13("ergneq").replace(/d$/, "c1999"),
    h.rot13("ergneq").replace(/d$/, "c1_999"),
    h.rot13("onfgneq").replace(/d$/, "c1985"),
    h.rot13("qvpxurnq").replace(/d$/, "c1_990"),
    h.rot13("wvmm").replace(/z$/, "2000"),
    `x_${h.rot13("wvmm").replace(/z$/, "2_024")}`,
  ];
  for (const raw of spelled) assertEquals(refusalOf(raw), "blocked", h.rot13(raw));
  // The other three digits stay digits, so the names whose year read as letters would spell a word still pass.
  for (const ok of ["kevin1994", "brian_1994", "susan1994", "jordan_19_94", "allen_1994", "dean1994", "eric_1999", "marc2001"]) {
    assertEquals(refusalOf(ok), null, ok);
  }
  // A reserved name is matched whole, so it is no more found in a handle that runs on into a year than in one that runs
  // on into other digits ("api_999", "oficial_1999").
  for (const ok of ["ap1999", "api_999", "oficia1999", "oficial_1999", "mod_1999"]) assertEquals(refusalOf(ok), null, ok);
});

Deno.test("ordinary handles with the letters these readings look at still pass", () => {
  const ordinary = [
    "clara", "cloud", "uncle", "cyclist", "click", "social", "circle", "decimal", "stellarfan", "stellar_jo", "helpme", "modern", "warn",
    "corn", "journal", "teammate", "summer", "dinner", "banner", "tunnel", "connor", "annie", "gold", "bold", "cold", "mold", "solid", "fold",
    "hold", "hello", "coffee", "letter", "apple", "balloon", "assistant", "hq_fan", "mood", "superficial", "artificial", "sport", "passport",
    "milling", "illinois", "holy_order", "carol_york", "cool_york", "school_york", "techlink", "launch_link", "chill_ink", "phil_tiller",
    "class_holler", "brad_milner", "conrad_milling", "kofi_daily", "kofi_claire", "katsu_port", "su_porter",
  ];
  for (const ok of ordinary) assertEquals(refusalOf(ok), null, ok);
  // "team" is a reserved name matched whole, so a longer handle that starts with it is no look-alike of it.
  assertEquals(refusalOf("team"), "reserved");
});

Deno.test("compounds that read as the platform's or the network's own accounts are reserved whole, look-alikes included; stellar inside another handle is not a part", () => {
  const compounds = [
    "stellarhq", "stellarorg", "stellarfoundation", "sdf", "securityteam", "helpdesk", "helpcenter", "modteam", "staffteam", "teamdyor",
    "systemnotice", "stellarteam", "stellardev", "stellarmod", "stellarnetwork", "stellarstaff", "stellarhelp", "stellarsecurity", "sdfteam",
    "helpteam", "staffhelp", "noreply", "donotreply", "systemalert", "securityalert", "securitynotice",
  ];
  for (const raw of compounds) {
    assert((h.RESERVED_NAMES as readonly string[]).includes(raw), `${raw} is named`);
    assertEquals(refusalOf(raw), "reserved", raw);
  }
  for (const raw of ["stellar_hq", "St3llarHQ", "5df", "s_d_f", "n0_reply", "help_desk", "he1pdesk"]) assertEquals(refusalOf(raw), "reserved", raw);
  // Whole names only: handles named after the network, or holding a compound's words in another order, pass.
  for (const ok of ["stellarfan", "stellar_jo", "helpme", "stellar_lumens_fan", "my_stellar_bag", "team_stellar", "sdf_fan", "help_wanted"]) {
    assertEquals(refusalOf(ok), null, ok);
  }
});

Deno.test("ordinary handles pass every check: names, numbers, words that merely contain short letters", () => {
  for (const ok of ["alice", "bob_the_builder", "satoshi_8", "classic", "assets_fan", "grape_juice", "therapist", "peacock", "dickens_fan", "mr_hancock", "cocoa", "scuba"]) {
    assertEquals(refusalOf(ok), null, ok);
  }
  // Digits and the letter pairs read wider change nothing for these.
  for (const ok of ["bob_2024", "corn_dog", "savvy_7", "turner_42", "learn2code", "born_in_99", "user_4567", "modern_art", "pomegranate", "agent_007", "web3_dev", "k9_unit"]) {
    assertEquals(refusalOf(ok), null, ok);
  }
});

Deno.test("the availability verdict names the same reasons before the database, and the conflicts are 409 handle_taken with theirs", () => {
  assertEquals(h.handleVerdict("Alice"), { handle: "alice", fold: "AIICE" });
  assertEquals(h.handleVerdict("a"), { refusal: "format" });
  assertEquals(h.handleVerdict("dy0rhq"), { refusal: "reserved" });
  assertEquals(h.handleVerdict(h.rot13("shpx_vg")), { refusal: "blocked" });
  for (const reason of ["taken", "held"] as const) {
    const e = h.handleTaken(reason);
    assertEquals([e.status, e.code, e.detail], [409, "handle_taken", { reason }]);
  }
  const e = assertThrows(() => h.checkHandle("dyorhq"), ApiError);
  assertEquals(e.detail, { reason: "reserved" });
});
