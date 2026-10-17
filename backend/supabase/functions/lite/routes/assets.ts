// Asset search: GET /v1/assets?q= (§6.6), for the token picker and Home's search. A viewer route: `held` is about the
// token's account, in the public view about ?address=, and false with neither, or when Horizon can't read the account
// (the search still answers). q is read as `searchText` reads it: an address in capitals, whatever case it was typed in.
// At most 30 results, each found once:
// - registry assets whose code or name contains q (case-insensitively), or whose id, contract, CODE:G… or issuer is q;
// - listed DyorHQ launches (launchpad.ts launchSearch): the token id exactly, or the ticker or name containing q, each
//   with its phase;
// - graduated Moments' coins (`momentCoins`): the coin exactly, or its ticker or the Moment's name or title containing
//   q, each with its Moment;
// - the account's other trustlines whose code, or name as their issuer publishes it (directory.ts), contains q, or
//   whose issuer is q, then an exact CODE:G…, then the assets an issuer q issues as Horizon lists them (`issuedBy`):
//   unverified, named as their issuers publish them or not at all;
// - an exact C… that is none of those: the token's own symbol(), name() and decimals(), read live, unverified. A launch
//   the launchpad lists no more (a deployment's smoke launch) is never found (§9).
// With no q: the registry, and the account's other trustlines.
import { classicAssetInfo, classicSpec, resolveAsset } from "../../_shared/assets.ts";
import type { AssetResult, AssetSearch } from "../../_shared/contract.ts";
import { sql } from "../../_shared/db.ts";
import { directory } from "../../_shared/directory.ts";
import { env } from "../../_shared/env.ts";
import { bad, json, PUBLIC_VIEW_CACHE, Router } from "../../_shared/http.ts";
import { launchSearch } from "../../_shared/launchpad.ts";
import { AssetInfo } from "../../_shared/networks.ts";
import { ClassicAccount, classicBalances, horizon, isAccountId, isContractId, sv, view } from "../../_shared/stellar.ts";
import { viewer } from "./auth.ts";

export const MAX_RESULTS = 30;
/** The longest q: a CODE:G… (12 + 1 + 56 characters). */
const Q_MAX = 69;
/** The assets an issuer issues, as many as Horizon is asked for: the most held of them are kept. */
export const ISSUED_MAX = 50;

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
  return { id: a.id, kind: "registry", code: a.code, name: a.name, contract: a.contract, classic: a.classic, verified: true, held };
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

/** The classic assets `issuer` issues ("CODE:G…"), as Horizon lists them, the most held first (at most ISSUED_MAX
 *  asked for); none when Horizon can't say (logged). */
export async function issuedBy(issuer: string): Promise<string[]> {
  try {
    const page = await horizon().assets().forIssuer(issuer).limit(ISSUED_MAX).call();
    return page.records
      .filter((r) => r.asset_type === "credit_alphanum4" || r.asset_type === "credit_alphanum12")
      .map((r) => ({ asset: `${r.asset_code}:${r.asset_issuer}`, held: Number(r.accounts?.authorized ?? 0) }))
      .sort((a, b) => b.held - a.held)
      .map((r) => r.asset);
  } catch (err) {
    console.warn("assets: the issuer's assets couldn't be read", String((err as Error)?.message ?? err).slice(0, 200));
    return [];
  }
}

/** The coins of graduated Moments (the main Moments v2 stack's, with DyorHQ's metadata: the feed's) whose coin is q, or
 *  whose ticker or Moment's name or title contains it: at most 30, an exact ticker first, then the newest graduation.
 *  A Moment's coin exists on chain only once it graduated. None before Moments v2 is deployed; a read that fails finds
 *  none, logged. */
export async function momentCoins(q: string): Promise<AssetResult[]> {
  const contract = env.network.contracts.momentsV2;
  if (!q || !contract || !env.network.deploymentV2) return [];
  const pattern = `%${q.replace(/[\\%_]/g, (c) => `\\${c}`)}%`;
  try {
    const rows = await sql()`
      select m.coin, m.symbol, m.name, m.nft from lite.moments m
       where m.generation = 2 and m.contract = ${contract} and m.listed and m.title is not null
         and m.state = 'graduated' and m.coin is not null
         and (m.coin = ${q} or m.symbol ilike ${pattern} or m.name ilike ${pattern} or m.title ilike ${pattern})
       order by upper(m.symbol) = upper(${q}) desc, m.graduated_at desc nulls last limit 30`;
    return rows.map((r) => ({
      id: String(r.coin), kind: "moment", code: String(r.symbol), name: String(r.name), contract: String(r.coin), classic: null,
      verified: true, held: false, nft: String(r.nft),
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
  const [acct, launches, heldLaunches, moments, heldCoins, issued] = await Promise.all([
    account ? balancesOf(account) : Promise.resolve(null),
    launchSearch(q),
    account && q ? sql()`select token from lite.token_balances where address = ${account} and balance > 0` : Promise.resolve([]),
    momentCoins(q),
    account && q ? heldMomentCoins(account) : Promise.resolve(new Set<string>()),
    issuer ? issuedBy(issuer) : Promise.resolve([]),
  ]);
  const balance = (classic: string | null) => BigInt(acct?.balances.find((b) => b.asset === classic)?.balance ?? "0");
  const out: AssetResult[] = [];
  const add = (r: AssetResult) => {
    if (out.length < MAX_RESULTS && !out.some((x) => x.id === r.id)) out.push(r);
  };

  for (const a of net.assets) {
    if (!q || a.id === q || a.contract === q || a.classic === q || issuerOf(a.classic) === q || contains(a.code) || contains(a.name)) {
      add(registryResult(a, balance(a.classic) > 0n));
    }
  }
  const held = new Set(heldLaunches.map((t) => String(t.token)));
  for (const l of launches) add({ ...(l as Omit<AssetResult, "held">), held: held.has(String(l.id)) });
  for (const m of moments) add({ ...m, held: heldCoins.has(m.contract) });

  const registered = (asset: string) => net.assets.some((a) => a.classic === asset);
  const lines = (acct?.balances ?? []).map((b) => b.asset).filter((asset) => asset !== "native" && !registered(asset));
  const exact = classicSpec(q) && !registered(q) ? [q] : [];
  const others = issued.filter((asset) => !registered(asset));
  if (lines.length || exact.length || others.length) {
    const names = await directory([...lines, ...exact, ...others], net);
    const name = (asset: string) => names.get(asset)?.name ?? null;
    const found = lines.filter((asset) => !q || contains(asset.split(":")[0]) || contains(name(asset)) || issuerOf(asset) === q);
    for (const asset of new Set([...found, ...exact, ...others])) add(classicResult(asset, name(asset), balance(asset) > 0n));
  }

  if (isContractId(q) && !out.some((r) => r.contract === q)) {
    // A launch is found above when it is listed; resolveAsset names any other contract as it names itself.
    const asset = await resolveAsset(q).catch(() => null);
    if (asset && asset.kind === "sac") {
      add({
        id: asset.id, kind: "contract", code: asset.code, name: asset.name, contract: asset.contract, classic: null, verified: false,
        held: account ? await holdsToken(q, account) : false, decimals: asset.decimals,
      });
    } else if (asset && asset.kind !== "launch") {
      const registry = net.assets.find((a) => a.contract === asset.contract);
      if (registry) add(registryResult(registry, balance(registry.classic) > 0n));
      else add(classicResult(asset.classic!, (await directory([asset.classic!], net)).get(asset.classic!)?.name ?? null, balance(asset.classic) > 0n));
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
