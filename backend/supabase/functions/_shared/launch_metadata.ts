// A launch's metadata (docs/DESIGN-stellar-parity.md §6.9): its name, ticker, description, image and links.
// - POST /v1/launches/metadata checks them, writes the JSON {name, symbol, description, image, links} to the media
//   bucket under launches/<address>/ and records it in lite.launch_metadata, by the URI it answers. Create then takes
//   that URI, and only from the address that wrote it.
// - The indexer joins a launch to its metadata by the URI it carries on chain, under create's rule: only metadata its
//   creator wrote for its name and ticker (a launch made on the contract directly may carry anyone's URI). A launch
//   whose URI is an image its creator uploaded (as an older app created them) has that image and nothing else, and
//   only once that upload is verified against its ticket, or at once when it has no ticket (uploaded before tickets
//   were recorded, or its ticket deleted by housekeeping a week after it settled): such an upload is shown without a
//   check (metadataFor).
// The image must be one this address uploaded through DyorHQ (media.ts): exactly uploads/<address>/<file>, so a launch
// never shows someone else's file or one from outside our storage, and what was stored there must fit its upload
// ticket (media.ts checkUpload: the type and size the ticket allowed, and an image's first bytes). An upload that
// doesn't is deleted and refused, and a launch whose URI is such a picture, or one never stored before its upload URL
// expired, isn't its creator's own. Links are https, and only to the sites they name. Names and descriptions hold no
// control, format, default-ignorable, noncharacter or other invisible character (a description's line breaks, an
// emoji's joiners and a variation selector right after a character of the kind it chooses forms of aside), and names
// are composed (NFC) before their bytes are counted.
import type postgres from "postgres";
import type { LaunchMetadataRequest, MetadataUri } from "./contract.ts";
import { sql } from "./db.ts";
import { bad } from "./http.ts";
import { checkUpload, lockUpload, publicUrl, putPublicObject, uploadRejected, type UploadState } from "./media.ts";
import { symbolLooksReserved } from "./symbols.ts";

/** A launch's name: at most 32 UTF-8 bytes (the contract counts bytes). */
export const NAME_MAX_BYTES = 32;
/** A ticker: 2 to 10 of A–Z and 0–9. */
export const TICKER = /^[A-Z0-9]{2,10}$/;
export const DESCRIPTION_MAX = 500;
export const LINK_MAX = 200;

/** The links a launch may carry, by name: https, to these hosts only (none: any host). */
const LINK_HOSTS = { website: null, x: ["x.com", "twitter.com"], telegram: ["t.me"] } as const;
export type LinkName = keyof typeof LINK_HOSTS;
export type Links = Record<LinkName, string | null>;

/** An uploaded image's file name: media.ts names an upload <uuid>.<ext>, one path segment. */
const IMAGE_FILE = /^[A-Za-z0-9-]{1,64}\.(jpe?g|png|webp|gif)$/i;

const enc = new TextEncoder();

/** Characters a name or description may not hold, since they draw nothing or change how the text around them reads:
 *  - controls (C0 and C1, tab and line breaks included), format characters (bidirectional embeddings, overrides and
 *    isolates, zero-width spaces, joiners and non-joiners, the soft hyphen, the byte-order mark, tag characters), lone
 *    surrogates, and the line and paragraph separators;
 *  - every default-ignorable code point (Unicode's Default_Ignorable_Code_Point: what a renderer draws nothing for
 *    when it has no glyph of its own), among them the Khmer inherent vowels (U+17B4, U+17B5), the reserved U+2065 and
 *    U+FFF0–U+FFF8, and plane 14's unassigned U+E0080–U+E00FF and U+E01F0–U+E0FFF;
 *  - the noncharacters (Noncharacter_Code_Point: U+FDD0–U+FDEF and the last two code points of every plane, U+FFFE and
 *    U+FFFF up to U+10FFFE and U+10FFFF), which Unicode never assigns. Other unassigned code points pass: the
 *    runtime's Unicode can be older than the phone's, and a character assigned since (a new emoji the keyboard offers)
 *    would otherwise be refused as invisible though it draws;
 *  - letters and marks that draw nothing, which trim() leaves in place: the Hangul fillers (U+115F, U+1160, U+3164 and
 *    the halfwidth U+FFA0), the blank braille pattern (U+2800), the combining grapheme joiner (U+034F) and the Khitan
 *    small script filler (U+16FE4), so a name of fillers alone, or a real name padded with them, is refused (most of
 *    them are default-ignorable too; each is named here so the rule doesn't hang on the runtime's Unicode version);
 *  - variation selectors (U+FE00–U+FE0F, U+E0100–U+E01EF, and Mongolian's U+180B–U+180D and U+180F).
 *  A description's line breaks are taken out before the test (hasHidden), and so are a zero-width joiner inside an
 *  emoji sequence (EMOJI_JOINER) and a variation selector right after a character of the kind it varies (SELECTOR):
 *  joiners and selectors are default-ignorable, so only the ones kept pass. */
const HIDDEN =
  /[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}\p{Variation_Selector}\p{Default_Ignorable_Code_Point}\p{Noncharacter_Code_Point}\u034f\u115f\u1160\u3164\uffa0\u2800\u{16fe4}]/u;

/** A zero-width joiner that joins two emoji into one, as in the black cat, a technologist with a skin tone or the
 *  rainbow flag: after a pictograph or a skin tone (with an optional emoji-style selector, U+FE0F), and before another
 *  pictograph. A joiner anywhere else, between letters included, is refused like every other format character. */
const EMOJI_JOINER = /(?<=[\p{Extended_Pictographic}\p{Emoji_Modifier}]\ufe0f?)\u200d(?=\p{Extended_Pictographic})/u;

/** A variation selector right after a character of the kind it chooses forms of, each range after its own kind:
 *  - U+FE0E and U+FE0F (text and picture style) after an emoji (Unicode's Emoji property), as in U+2764 U+FE0F, a red
 *    heart; after a digit, # or * (Emoji too, as a keycap's first character) only when the keycap's U+20E3 follows,
 *    as in 1 U+FE0F U+20E3, so a plain "Coin1" can't carry an invisible one;
 *  - U+E0100–U+E01EF (ideographic variation sequences) after an ideograph, as in U+845B U+E0100;
 *  - U+FE00–U+FE0D after a character outside ASCII that is an ideograph (its compatibility forms), a mathematical
 *    symbol (U+2229 U+FE00), or a letter of the scripts Unicode registers such forms for: Myanmar, Phags-pa,
 *    Manichaean and Egyptian hieroglyphs. Never after an ASCII character: none of + < = > | ~ has a registered form;
 *  - Mongolian's free variation selectors (U+180B–U+180D, U+180F) after a Mongolian character.
 *  Never after a mark, though a script's own marks are of its kind: a selector is a mark, so never a second in a row,
 *  and a Myanmar vowel sign takes none. A selector anywhere else selects nothing and draws nothing, so it is refused:
 *  at the start, after whitespace, a control or format character (HIDDEN refuses those as well) or an invisible letter
 *  (HIDDEN's fillers), and after a character outside these kinds, so a Latin name can't carry one invisible selector
 *  after each letter (U+FE00 after every letter of "USD Coin"), nor an ASCII symbol one ("USD|" U+FE01 "Coin"). Within
 *  these kinds the rule doesn't check which characters Unicode registers a form for: an ideograph, a math symbol
 *  outside ASCII or a letter of those scripts may carry one selector of its range whether or not that pair is
 *  registered, after each such character (U+4E00 U+FE00 U+4E8C U+FE00), and any emoji its text or picture style. The
 *  few other forms registered for single characters (positioning forms of CJK punctuation, for instance) are refused
 *  too: a name never needs them. */
const SELECTOR = new RegExp(
  "(?<!\\p{M})(?:" + [
    "(?<=[0-9#*])[\\ufe0e\\ufe0f](?=\\u20e3)",
    "(?<![0-9#*])(?<=\\p{Emoji})[\\ufe0e\\ufe0f]",
    "(?<=\\p{Ideographic})[\\u{e0100}-\\u{e01ef}]",
    "(?<![\\u0000-\\u007f])(?<=[\\p{Ideographic}\\p{Sm}\\p{Script=Myanmar}\\p{Script=Phags_Pa}\\p{Script=Manichaean}\\p{Script=Egyptian_Hieroglyphs}])[\\ufe00-\\ufe0d]",
    "(?<=\\p{Script=Mongolian})[\\u180b-\\u180d\\u180f]",
  ].join("|") + ")",
  "u",
);

/** What hasHidden takes out before HIDDEN's test, found in one pass over the text as written: an emoji sequence's
 *  joiners and the selectors SELECTOR keeps, and in a description its line breaks as well. */
const KEPT = new RegExp(`${EMOJI_JOINER.source}|${SELECTOR.source}`, "gu");
const KEPT_WITH_BREAKS = new RegExp(`${EMOJI_JOINER.source}|${SELECTOR.source}|\\n`, "gu");

/** Whether `text` holds a character HIDDEN refuses, besides an emoji sequence's joiners, the selectors SELECTOR keeps
 *  and, when `lineBreaks`, "\n". Each is found in the text as written, before anything is taken out: a joiner or a
 *  selector beside a line break joins or varies nothing, so it is refused even when an emoji stands across the break.
 *  Public profiles use it too: a handle is refused with it before its format is checked, and a report's note
 *  (_shared/handles.ts, _shared/profiles.ts). */
export function hasHidden(text: string, lineBreaks: boolean): boolean {
  return HIDDEN.test(text.replace(lineBreaks ? KEPT_WITH_BREAKS : KEPT, ""));
}

/** A launch's name, trimmed and composed (Unicode NFC, so "e" and a combining accent become "é"): 400 bad_name when it
 *  is empty, holds a control or invisible character (HIDDEN; a joiner inside an emoji, and a selector right after
 *  a character of the kind it chooses forms of, are fine), or is longer than 32 bytes once composed. Create (v1 and v2) and metadata both take
 *  their name through here, so when create's URI check (checkLaunchUri) compares the name metadata recorded with
 *  create's, the two match however the app spelled it. */
export function launchName(raw: unknown): string {
  const trimmed = typeof raw === "string" ? raw.trim() : "";
  if (!trimmed) throw bad("bad_name", "Name: 1–32 characters.");
  if (hasHidden(trimmed, false)) throw bad("bad_name", "Name: no control or invisible characters.");
  const name = trimmed.normalize("NFC");
  if (enc.encode(name).length > NAME_MAX_BYTES) {
    throw bad("bad_name", "Name: at most 32 bytes. Accented letters and emoji count as more than one.");
  }
  return name;
}

/** A launch's ticker, in upper case: 400 bad_symbol unless it is 2–10 of A–Z and 0–9, and 400 look_alike_symbol when
 *  it reads as a reserved one (symbols.ts). */
export function launchSymbol(raw: unknown): string {
  const symbol = typeof raw === "string" ? raw.trim().toUpperCase() : "";
  if (!TICKER.test(symbol)) throw bad("bad_symbol", "Ticker: 2–10 letters (A–Z) or digits.");
  if (symbolLooksReserved(symbol)) throw bad("look_alike_symbol", "That ticker looks like another token's. Choose another.");
  return symbol;
}

/** Where media lives: the bucket's public base, ending in "/". */
export function mediaBase(): string {
  return publicUrl("");
}

/** Whether `url` is an image `address` uploaded through DyorHQ: exactly <media base>uploads/<address>/<file>, the file
 *  one segment with an image's extension (nothing like "../" that would reach another folder). */
export function isOwnImage(url: string, address: string): boolean {
  const folder = `${mediaBase()}uploads/${address}/`;
  return url.startsWith(folder) && IMAGE_FILE.test(url.slice(folder.length));
}

/** The storage path (`uploads/<creator>/<file>`) of the picture a launch's URI is, when that URI is an image its
 *  creator uploaded (isOwnImage: metadataFor then answers for the upload itself, never for metadata, whose URIs are
 *  under launches/), else null. */
export function ownUploadPath(uri: string, creator: string): string | null {
  return isOwnImage(uri, creator) ? uri.slice(mediaBase().length) : null;
}

/** An optional text field: null when absent or blank. */
function optional(raw: unknown, name: string): string | null {
  if (raw === undefined || raw === null) return null;
  if (typeof raw !== "string") throw bad("bad_arg", `${name} must be text.`);
  const v = raw.trim();
  return v === "" ? null : v;
}

/** A link of kind `kind`, or null when absent: https, at most 200 characters, no user name or password, and for x and
 *  telegram a page on their own site. */
export function launchLink(kind: LinkName, raw: unknown): string | null {
  const v = optional(raw, kind);
  if (v === null) return null;
  const hosts = LINK_HOSTS[kind];
  const refuse = () => {
    const what = kind === "website" ? "Website: an https link" : kind === "x" ? "X: a link to a profile on x.com or twitter.com" : "Telegram: a t.me link";
    return bad("bad_arg", `${what}, at most ${LINK_MAX} characters.`);
  };
  if (v.length > LINK_MAX) throw refuse();
  let url: URL;
  try {
    url = new URL(v);
  } catch {
    throw refuse();
  }
  if (url.protocol !== "https:" || !url.hostname || url.username || url.password) throw refuse();
  if (hosts !== null && (!(hosts as readonly string[]).includes(url.hostname) || url.pathname.length < 2)) throw refuse();
  return url.href;
}

/** The metadata JSON's links, as stored and served: every name, null where absent. */
export function linksOf(raw: unknown): Links {
  const v = (raw !== null && typeof raw === "object" ? raw : {}) as Record<string, unknown>;
  const pick = (k: LinkName) => (typeof v[k] === "string" ? v[k] as string : null);
  return { website: pick("website"), x: pick("x"), telegram: pick("telegram") };
}

/** POST /v1/launches/metadata: checks the request, writes the JSON and records it. Answers its URI. The image is
 *  checked against its upload ticket before anything is written: one that doesn't fit is deleted and refused (400
 *  bad_media), as is one with no ticket (one the hourly housekeeping deleted a week on included) or nothing stored;
 *  Storage that can't answer is 502 storage_error. A metadata with an image is recorded under the upload's lock, its
 *  ticket read once more first (media.ts lockUpload, uploadRejected): a picture its owner gave up as their profile
 *  photo while this request wrote the JSON (media.ts deleteOwnUpload, which marks it rejected under the same lock) is
 *  refused then, 400 bad_media, and nothing is recorded (the JSON written stays unused: create takes only a recorded
 *  URI); otherwise the row is in before that mark, which then finds the picture used and leaves it. */
export async function writeLaunchMetadata(user: string, input: Partial<LaunchMetadataRequest>): Promise<MetadataUri> {
  const name = launchName(input.name);
  const symbol = launchSymbol(input.symbol);
  // The description keeps its line breaks, each one stored as "\n" however the app wrote it ("\r\n" or "\r"); any other
  // control or invisible character is refused (HIDDEN), before its length is counted.
  const description = optional(input.description, "description")?.replace(/\r\n?/g, "\n") ?? null;
  if (description !== null && hasHidden(description, true)) {
    throw bad("bad_arg", "Description: no control or invisible characters. Line breaks are fine.");
  }
  if (description !== null && [...description].length > DESCRIPTION_MAX) throw bad("bad_arg", `Description: at most ${DESCRIPTION_MAX} characters.`);
  const image = optional(input.imageUrl, "imageUrl");
  if (image !== null && !isOwnImage(image, user)) throw bad("bad_media", "Upload the image through DyorHQ first.");
  const links: Links = { website: launchLink("website", input.website), x: launchLink("x", input.x), telegram: launchLink("telegram", input.telegram) };
  if (image !== null) {
    const state = await checkUpload(image.slice(mediaBase().length));
    if (state === "rejected") throw bad("bad_media", "That picture didn't upload as a picture. Choose it again.");
    if (state !== "ok") throw bad("bad_media", "Upload the image through DyorHQ first.");
  }
  const uri = await putPublicObject(
    `launches/${user}/${crypto.randomUUID()}.json`,
    JSON.stringify({ name, symbol, description, image, links }),
    "application/json",
  );
  const record = async (q: postgres.Sql | postgres.TransactionSql) => {
    await q`
      insert into lite.launch_metadata (uri, address, name, symbol, description, image, links)
      values (${uri}, ${user}, ${name}, ${symbol}, ${description}, ${image}, ${sql().json(links)})`;
  };
  if (image === null) {
    await record(sql());
  } else {
    const path = image.slice(mediaBase().length);
    await sql().begin(async (tx) => {
      await lockUpload(tx, path);
      if (await uploadRejected(tx, path)) {
        throw bad("bad_media", "That picture didn't upload as a picture. Choose it again.");
      }
      await record(tx);
    });
  }
  return { uri };
}

/** Create's rule for a launch's URI (§6.9): empty, or metadata this address wrote for this name and ticker. */
export async function checkLaunchUri(user: string, uri: string, name: string, symbol: string): Promise<void> {
  if (uri === "") return;
  const rows = await sql()`select address, name, symbol from lite.launch_metadata where uri = ${uri}`;
  if (rows.length === 0 || rows[0].address !== user) throw bad("bad_uri", "Write the coin's details through DyorHQ first.");
  if (rows[0].name !== name || rows[0].symbol !== symbol) throw bad("bad_uri", "Those details are for another name or ticker.");
}

/** What a launch shows from its URI, under create's rule (checkLaunchUri) whoever made it: the metadata recorded for it
 *  when the launch's creator wrote it for the launch's name and ticker; for an image the creator uploaded, that image
 *  alone; nothing for any other URI (someone else's metadata or image included). `own` says which: true for the
 *  creator's own metadata or image, the only launches the board lists (lite-indexer handlers/launchpad.ts).
 *  The metadata's own image was checked against its upload ticket before the metadata was written
 *  (writeLaunchMetadata: only a verified one), so it is shown as recorded.
 *  An image URI (a launch made on the contract directly, or by an older app) is checked against its upload ticket
 *  (checkUpload), and its image is shown only once that check has verified it:
 *  - verified, or with no ticket (uploaded before tickets were recorded, or its ticket deleted by housekeeping, below):
 *    the creator's own, with that image, shown without a check when there is no ticket;
 *  - still waiting for its upload (nothing stored yet, and its upload URL may still store a file): the creator's own,
 *    so the launch stays listed (an unlisting is for good, so only a final answer may cause one), but with no image.
 *    Whatever is stored there later is never shown before it is checked, and the check that verifies it sets it on the
 *    listed launch (media.ts settle), whichever check that is: the media job's every 10 minutes, a later take-up's
 *    (lite-indexer/jobs/watch.ts, every minute where a v1 launchpad is watched), on any network;
 *  - Storage or the ticket can't be read right now: the same, with `imageUnknown` set, since whether the picture is
 *    verified isn't known: a launch recorded now shows none until the media job's next run gives it the picture once
 *    verified (media.ts repairLaunchImages, on every network), and a launch's event read again and the take-up leave
 *    the image a listed launch already has as it is (a verified picture never disappears for a failed read);
 *  - rejected, or with nothing stored by the time its upload URL expired: nothing, so the launch isn't listed.
 *  The indexer reads that ticket once more as it writes the launch's row, under the upload's lock (lite-indexer
 *  handlers/launchpad.ts underUploadLock): one marked rejected since this check (its owner gave it up as their profile
 *  photo meanwhile, media.ts deleteOwnUpload) is recorded as rejected is here, not listed and with no image.
 *  A ticket the hourly housekeeping deleted reads as no ticket (lite-indexer/jobs/housekeeping.ts): it deletes one only
 *  once it is over a week old and settled for good (verified; missing; or rejected with its file deleted once its
 *  upload URL could no longer store one), so nothing is stored behind a refusal it deletes. */
export async function metadataFor(
  uri: string,
  launch: { creator: string; name: string; symbol: string },
): Promise<{ own: boolean; image: string | null; description: string | null; links: Links | null; imageUnknown: boolean }> {
  const none = { own: false, image: null, description: null, links: null, imageUnknown: false };
  if (uri === "") return none;
  const rows = await sql()`select address, name, symbol, image, description, links from lite.launch_metadata where uri = ${uri}`;
  if (rows.length) {
    const m = rows[0];
    if (m.address !== launch.creator || m.name !== launch.name || m.symbol !== launch.symbol) return none;
    return { ...none, own: true, image: m.image as string | null, description: m.description as string | null, links: linksOf(m.links) };
  }
  const path = ownUploadPath(uri, launch.creator);
  if (path === null) return none;
  const state: UploadState | "unknown" = await checkUpload(path).catch(() => "unknown" as const);
  if (state === "ok" || state === "legacy") return { ...none, own: true, image: uri };
  if (state === "pending") return { ...none, own: true };
  if (state === "unknown") return { ...none, own: true, imageUnknown: true };
  return none;
}
