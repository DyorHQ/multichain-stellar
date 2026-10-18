// Asset search: GET /v1/assets?q= (§6.6), for the token picker and Home's search. A viewer route: `held` is about the
// token's account, in the public view about ?address=, and false with neither, or when Horizon can't read the account
// (the search still answers). q is read as `searchText` reads it: an address in capitals, whatever case it was typed in.
// At most 30 results of each kind, so that no kind's matches leave another's out, each found once:
// - registry assets whose code or name contains q (case-insensitively), or whose id, contract, CODE:G… or issuer is q;
//   one DyorHQ doesn't list (Blend's test USDC) says so (`badges`, as its market row does);
// - listed DyorHQ launches (launchpad.ts launchSearch): the token id exactly, or the ticker or name containing q, each
//   with its phase, its creator and its launchpad's generation;
// - graduated Moments' coins (`momentCoins`): the coin or its Moment (the NFT's address) exactly, or its ticker or the
//   Moment's name or title containing q, each with its Moment and its Moment's picture; one whose ticker reads as a
//   reserved one is not verified, as a launch's isn't;
// - the account's other trustlines whose code, or name as their issuer publishes it (directory.ts), contains q, or
//   whose issuer is q, then an exact CODE:G…, then the assets an issuer q issues (`issuedBy`): unverified, named as
//   their issuers publish them or not at all. Outside the account's own trustlines, a classic asset is found only once
//   its issuer put some in circulation (`issuedSupply`): any account can open a trustline to any code under any issuer,
//   so a code nobody issued, a real issuer's name on it, is never shown. An issuer's assets are those among the first
//   600 codes Horizon lists for it and, past those, up to 30 it names itself (its stellar.toml's, then those its first
//   and latest 200 operations name), however many codes nobody issued come first; an asset named nowhere the search
//   reads (anyone's payments to the issuer count among its latest operations) is found by its CODE:G… or its contract;
// - an exact C… that is none of those: the token's own symbol(), name() and decimals(), read live, unverified (a
//   classic asset's SAC as that asset, by the same rule). A launch the launchpad lists no more (a deployment's smoke
//   launch) is never found (§9).
// With no q: the registry, and the account's other trustlines.
import type { Horizon } from "@stellar/stellar-sdk";
import { classicAssetInfo, classicSpec, resolveAsset } from "../../_shared/assets.ts";
import type { AssetResult, AssetSearch } from "../../_shared/contract.ts";
import { sql } from "../../_shared/db.ts";
import { directory, publishedBy } from "../../_shared/directory.ts";
import { env } from "../../_shared/env.ts";
import { bad, json, PUBLIC_VIEW_CACHE, Router } from "../../_shared/http.ts";
import { launchSearch } from "../../_shared/launchpad.ts";
import { AssetInfo } from "../../_shared/networks.ts";
import { ClassicAccount, classicBalances, horizon, isAccountId, isContractId, sv, toStroops, view } from "../../_shared/stellar.ts";
import { symbolLooksReserved } from "../../_shared/symbols.ts";
import { viewer } from "./auth.ts";

export const MAX_RESULTS = 30;
/** The longest q: a CODE:G… (12 + 1 + 56 characters). */
const Q_MAX = 69;
/** The assets an issuer issues are read in pages of Horizon's largest (200), at most this many pages. */
export const ISSUED_PAGE = 200;
export const ISSUED_PAGES = 3;

/** q as the search reads it: trimmed, and an address in capitals, as Stellar writes one (a contract, an account, or a
 *  classic asset's issuer), so a pasted address is found in any case. A code keeps the case it was typed in: Stellar
 *  tells "usdc" and "USDC" apart. */
export function searchText(raw: string): string {
  const q = raw.trim();
  const upper = q.toUpperCase();
  if (isContractId(upper) || isAccountId(upper)) return upper;
  const colon = q.indexOf(":");
  const spec = colon > 0 ? classicSpec(`${q.slice(0, colon)}:${q.slice(colon + 1).toUpperCase()}`) : null;
  return spec ? `${spec.code}:${spec.issuer}` : q;
}

/** The account that issues a classic asset ("CODE:G…"); null for XLM and anything else. */
const issuerOf = (classic: string | null): string | null => (classic && classicSpec(classic) ? classic.split(":")[1] : null);

function registryResult(a: AssetInfo, held: boolean): AssetResult {
  const result: AssetResult = { id: a.id, kind: "registry", code: a.code, name: a.name, contract: a.contract, classic: a.classic, verified: true, held };
  return a.listed === true ? result : { ...result, badges: ["testAsset"] };
}

function classicResult(asset: string, name: string | null, held: boolean): AssetResult {
  const info = classicAssetInfo(asset);
  return { id: info.id, kind: "classic", code: info.code, name, contract: info.contract, classic: info.classic, verified: false, held };
}

/** `account`'s balances and trustlines, or null when it doesn't exist or Horizon can't read it (logged): nothing is
 *  held then. */
async function balancesOf(account: string): Promise<ClassicAccount | null> {
  try {
    return await classicBalances(account);
  } catch (err) {
    console.warn("assets: the account couldn't be read", String((err as Error)?.message ?? err).slice(0, 200));
    return null;
  }
}

/** Whether `account` holds some of a token contract, read live; false when that read fails. */
async function holdsToken(contract: string, account: string): Promise<boolean> {
  try {
    return BigInt(await view(contract, "balance", [sv.addr(account)])) > 0n;
  } catch {
    return false;
  }
}

/** What an issuer put in circulation of one classic asset, in stroops, as Horizon's /assets record counts it: on
 *  trustlines (authorized or not), in claimable balances, in liquidity pools and in contracts. 0 for a code nobody
 *  issued: any account may open a trustline to CODE:<any issuer>, and Horizon lists that code under the issuer, held by
 *  nobody. */
export function issuedSupply(r: Horizon.ServerApi.AssetRecord): bigint {
  const b = r.balances;
  return [b?.authorized, b?.authorized_to_maintain_liabilities, b?.unauthorized, r.claimable_balances_amount, r.liquidity_pools_amount, r.contracts_amount]
    .reduce((sum, amount) => sum + BigInt(toStroops(amount ?? "0")), 0n);
}

/** The classic assets `issuer` issues ("CODE:G…"), each with some in circulation (`issuedSupply`), the largest supply
 *  first: those Horizon lists it as issuing, from at most ISSUED_PAGES pages of ISSUED_PAGE, and, when those pages
 *  didn't reach the list's end, up to NAMED_MAX more it names itself (`namedBy`). Horizon lists them by code, and anyone
 *  can add a code to that list with a trustline, so the pages read can be codes nobody issued: an asset the issuer names
 *  is found past them all the same. An asset past those pages that `namedBy` doesn't name isn't found. What was read
 *  before a read failed, or none when Horizon can't say (logged). */
export async function issuedBy(issuer: string): Promise<string[]> {
  const listed = await listedBy(issuer);
  const supply = new Map(
    listed.records
      .filter((r) => r.asset_type === "credit_alphanum4" || r.asset_type === "credit_alphanum12")
      .map((r) => [`${r.asset_code}:${r.asset_issuer}`, issuedSupply(r)]),
  );
  // The whole list holds every asset the issuer has in circulation: a trustline, a claimable balance, a pool or a
  // contract holding it makes its record.
  const named = listed.complete ? [] : await namedBy(issuer);
  const unread = named.filter((asset) => !supply.has(asset)).slice(0, NAMED_MAX);
  (await Promise.all(unread.map(supplyOf))).forEach((amount, i) => supply.set(unread[i], amount));
  return [...supply]
    .filter(([, amount]) => amount > 0n)
    .sort(([, a], [, b]) => (a === b ? 0 : a > b ? -1 : 1))
    .map(([asset]) => asset);
}

/** Horizon's records of the assets it lists `issuer` as issuing, in its order (by code), from at most ISSUED_PAGES pages
 *  of ISSUED_PAGE, and whether they are the whole list (the last page read was short): what was read before a page
 *  failed (logged), not the whole list then. */
async function listedBy(issuer: string): Promise<{ records: Horizon.ServerApi.AssetRecord[]; complete: boolean }> {
  const records: Horizon.ServerApi.AssetRecord[] = [];
  try {
    let page = await horizon().assets().forIssuer(issuer).limit(ISSUED_PAGE).call();
    records.push(...page.records);
    for (let n = 1; n < ISSUED_PAGES && page.records.length === ISSUED_PAGE; n++) {
      page = await page.next();
      records.push(...page.records);
    }
    return { records, complete: page.records.length < ISSUED_PAGE };
  } catch (err) {
    console.warn("assets: the issuer's assets couldn't be read", String((err as Error)?.message ?? err).slice(0, 200));
    return { records, complete: false };
  }
}

/** The most assets an issuer's own word (`namedBy`) brings to its search beside those its pages read, each read on its
 *  own: as many as the search lists of a kind, so that an issuer naming no more than that many past its pages has each
 *  of them listed, however many codes nobody issued fill those pages. */
const NAMED_MAX = MAX_RESULTS;

/** The classic assets ("CODE:G…") `issuer` names as its own where nobody else can add a code, in that order: those
 *  its stellar.toml publishes (directory.ts `publishedBy`), then those of its own that its first ISSUED_PAGE operations
 *  and its latest ISSUED_PAGE name (`ownAssets`: an account's first operations stay its first, however many come after).
 *  Another account can make an operation the issuer takes part in (a payment to it), but never one that names a code
 *  of the issuer's that nobody issued: only an issued asset moves, and only the issuer offers, claws back or puts its
 *  own asset in a claimable balance. Others' operations count among its latest, though, so an asset that only an
 *  operation between its first and latest pages names isn't among these. Whether each is in circulation is read after;
 *  none from a read that failed (logged). */
async function namedBy(issuer: string): Promise<string[]> {
  const operations = async (order: "asc" | "desc"): Promise<string[]> => {
    try {
      const page = await horizon().operations().forAccount(issuer).order(order).limit(ISSUED_PAGE).call();
      return page.records.flatMap((record) => ownAssets(record as unknown as Record<string, unknown>, issuer));
    } catch (err) {
      console.warn("assets: the issuer's operations couldn't be read", String((err as Error)?.message ?? err).slice(0, 200));
      return [];
    }
  };
  const [published, first, latest] = await Promise.all([publishedBy(issuer), operations("asc"), operations("desc")]);
  return [...new Set([...published, ...first, ...latest])].filter((asset) => classicSpec(asset) !== null);
}

/** The assets of `issuer` ("CODE:G…") one of Horizon's operation records names: a payment's, both of a path payment's,
 *  both of an offer's, a claimable balance's ("CODE:G…" as Horizon writes it), a clawback's, a trustline
 *  authorization's, and what a contract call minted, clawed back or sent from the issuer (its asset balance changes;
 *  never what another account sent through a SAC, which may move nothing). */
export function ownAssets(record: Record<string, unknown>, issuer: string): string[] {
  const changes = (Array.isArray(record.asset_balance_changes) ? record.asset_balance_changes as Record<string, unknown>[] : [])
    .filter((change) => change?.type === "mint" || change?.type === "clawback" || change?.from === issuer);
  const pairs: unknown[][] = [
    [record.asset_code, record.asset_issuer],
    [record.source_asset_code, record.source_asset_issuer],
    [record.selling_asset_code, record.selling_asset_issuer],
    [record.buying_asset_code, record.buying_asset_issuer],
    ...(typeof record.asset === "string" ? [record.asset.split(":")] : []),
    ...changes.map((change) => [change.asset_code, change.asset_issuer]),
  ];
  return pairs.filter(([code, by]) => typeof code === "string" && by === issuer).map(([code]) => `${code}:${issuer}`);
}

/** What is in circulation of the classic asset `asset` ("CODE:G…") (`issuedSupply`), as Horizon's record of it says: 0
 *  for a code nobody issued, and when Horizon can't say (logged), so that a code the search couldn't check is never
 *  shown under a real issuer's name. */
async function supplyOf(asset: string): Promise<bigint> {
  const spec = classicSpec(asset);
  if (!spec) return 0n;
  try {
    const page = await horizon().assets().forCode(spec.code).forIssuer(spec.issuer).limit(1).call();
    const record = page.records.find((r) => r.asset_code === spec.code && r.asset_issuer === spec.issuer);
    return record ? issuedSupply(record) : 0n;
  } catch (err) {
    console.warn("assets: the asset's supply couldn't be read", String((err as Error)?.message ?? err).slice(0, 200));
    return 0n;
  }
}

/** Whether some of the classic asset `asset` ("CODE:G…") is in circulation (`supplyOf`). */
export async function isIssued(asset: string): Promise<boolean> {
  return (await supplyOf(asset)) > 0n;
}

/** Every Moment's coin's decimals (moment-coin DECIMALS). */
const MOMENT_COIN_DECIMALS = 7;

/** The picture a Moment's coin wears for a logo, as its market row's (moments_v2_feed.ts): its Moment's poster (the
 *  photo, or the video's poster), else its photo, never a video itself; null without one. */
function momentPicture(r: Record<string, unknown>): string | null {
  if (r.poster_url !== null && r.poster_url !== undefined) return String(r.poster_url);
  return r.media_type === "image" && r.media_url !== null && r.media_url !== undefined ? String(r.media_url) : null;
}

/** The coins of graduated Moments (the main Moments v2 stack's, with DyorHQ's metadata: the feed's) whose coin or
 *  Moment (its NFT's address, the Moment page's Collection) is q, or whose ticker or Moment's name or title contains it:
 *  at most 30, an exact ticker first, then the newest graduation, each with its Moment, its decimals, its creator and
 *  its Moment's picture (`momentPicture`). A Moment's coin exists on chain only once it graduated. One whose ticker
 *  reads as a reserved one (symbols.ts) is not verified, as a launch's isn't (launchpad.ts launchSearch): the contract
 *  takes any ticker of 2 to 10 letters or digits, so a Moment published on it directly can be called USDC. None before
 *  Moments v2 is deployed; a read that fails finds none, logged. */
export async function momentCoins(q: string): Promise<AssetResult[]> {
  const contract = env.network.contracts.momentsV2;
  if (!q || !contract || !env.network.deploymentV2) return [];
  const pattern = `%${q.replace(/[\\%_]/g, (c) => `\\${c}`)}%`;
  try {
    const rows = await sql()`
      select m.coin, m.symbol, m.name, m.nft, m.creator, m.poster_url, m.media_url, m.media_type from lite.moments m
       where m.generation = 2 and m.contract = ${contract} and m.listed and m.title is not null
         and m.state = 'graduated' and m.coin is not null
         and (m.coin = ${q} or m.nft = ${q} or m.symbol ilike ${pattern} or m.name ilike ${pattern} or m.title ilike ${pattern})
       order by upper(m.symbol) = upper(${q}) desc, m.graduated_at desc nulls last limit 30`;
    return rows.map((r) => ({
      id: String(r.coin), kind: "moment", code: String(r.symbol), name: String(r.name), contract: String(r.coin), classic: null,
      image: momentPicture(r), verified: !symbolLooksReserved(String(r.symbol)), held: false, nft: String(r.nft),
      decimals: MOMENT_COIN_DECIMALS, creator: String(r.creator),
    }));
  } catch (err) {
    console.warn("assets: no Moment coins found", String((err as Error)?.message ?? err).slice(0, 200));
    return [];
  }
}

/** The Moment coins `account` holds, as the index of their transfers has them; none when that read fails. */
async function heldMomentCoins(account: string): Promise<Set<string>> {
  try {
    const rows = await sql()`select coin from lite.moment_coin_balances where address = ${account} and balance > 0`;
    return new Set(rows.map((r) => String(r.coin)));
  } catch {
    return new Set();
  }
}

export async function searchAssets(raw: string, account: string | null): Promise<AssetResult[]> {
  const net = env.network;
  const q = searchText(raw);
  const lower = q.toLowerCase();
  const contains = (s: string | null) => s !== null && s.toLowerCase().includes(lower);
  const issuer = isAccountId(q) ? q : null;
  const registered = (asset: string) => net.assets.some((a) => a.classic === asset);
  const exactClassic = classicSpec(q) && !registered(q) ? q : null;
  const [acct, launches, heldLaunches, moments, heldCoins, issued, exactIssued] = await Promise.all([
    account ? balancesOf(account) : Promise.resolve(null),
    launchSearch(q),
    account && q ? sql()`select token from lite.token_balances where address = ${account} and balance > 0` : Promise.resolve([]),
    momentCoins(q),
    account && q ? heldMomentCoins(account) : Promise.resolve(new Set<string>()),
    issuer ? issuedBy(issuer) : Promise.resolve([]),
    exactClassic ? isIssued(exactClassic) : Promise.resolve(false),
  ]);
  const balance = (classic: string | null) => BigInt(acct?.balances.find((b) => b.asset === classic)?.balance ?? "0");
  const out: AssetResult[] = [];
  // Each kind up to MAX_RESULTS of its own: a launch the search matches by part of its name never takes a Moment coin's
  // place, whose ticker may be exactly q.
  const add = (r: AssetResult) => {
    if (out.filter((x) => x.kind === r.kind).length < MAX_RESULTS && !out.some((x) => x.id === r.id)) out.push(r);
  };

  for (const a of net.assets) {
    if (!q || a.id === q || a.contract === q || a.classic === q || issuerOf(a.classic) === q || contains(a.code) || contains(a.name)) {
      add(registryResult(a, balance(a.classic) > 0n));
    }
  }
  const held = new Set(heldLaunches.map((t) => String(t.token)));
  for (const l of launches) add({ ...(l as Omit<AssetResult, "held">), held: held.has(String(l.id)) });
  for (const m of moments) add({ ...m, held: heldCoins.has(m.contract) });

  const lines = (acct?.balances ?? []).map((b) => b.asset).filter((asset) => asset !== "native" && !registered(asset));
  const exact = exactClassic && (exactIssued || lines.includes(exactClassic)) ? [exactClassic] : [];
  const others = issued.filter((asset) => !registered(asset));
  if (lines.length || exact.length || others.length) {
    const names = await directory([...lines, ...exact, ...others], net);
    const name = (asset: string) => names.get(asset)?.name ?? null;
    const found = lines.filter((asset) => !q || contains(asset.split(":")[0]) || contains(name(asset)) || issuerOf(asset) === q);
    for (const asset of new Set([...found, ...exact, ...others])) add(classicResult(asset, name(asset), balance(asset) > 0n));
  }

  if (isContractId(q) && !out.some((r) => r.contract === q || r.nft === q)) {
    // A launch is found above when it is listed, a Moment's coin by its Moment too; resolveAsset names any other contract
    // as it names itself.
    const asset = await resolveAsset(q).catch(() => null);
    if (asset && asset.kind === "sac") {
      add({
        id: asset.id, kind: "contract", code: asset.code, name: asset.name, contract: asset.contract, classic: null, verified: false,
        held: account ? await holdsToken(q, account) : false, decimals: asset.decimals,
      });
    } else if (asset && asset.kind !== "launch") {
      const registry = net.assets.find((a) => a.contract === asset.contract);
      const classic = asset.classic!;
      if (registry) add(registryResult(registry, balance(registry.classic) > 0n));
      else if (lines.includes(classic) || await isIssued(classic)) {
        add(classicResult(classic, (await directory([classic], net)).get(classic)?.name ?? null, balance(classic) > 0n));
      }
    }
  }
  return out;
}

export function register(router: Router): void {
  router.on("GET /v1/assets", async ({ req, url }) => {
    const v = await viewer(req);
    const q = (url.searchParams.get("q") ?? "").trim();
    if (q.length > Q_MAX) throw bad("bad_arg", `q is at most ${Q_MAX} characters.`);
    const body: AssetSearch = { results: await searchAssets(q, v.address), view: v.scope };
    return v.scope === "public" ? json(body, 200, PUBLIC_VIEW_CACHE) : json(body);
  });
}
