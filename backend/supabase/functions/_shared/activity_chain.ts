// The account's own record on the ledger, beside DyorHQ's log (docs/DESIGN-stellar-parity.md §6.10, §8.12.3): every
// payment Horizon lists into or out of the account, as Recent Activity items, so a deposit from another wallet shows,
// linked to its transaction, and so does anything the account did outside DyorHQ (a send from another wallet app, a
// swap on a DEX's own site). Horizon's payments are a classic payment or path payment, an account created or merged
// into another, and a Soroban call that moved a classic asset's contract (SAC) to or from the account.
// - A deposit (`deposit`, in the account's section) brought assets in from someone else; a send (`payment`, Spot's, as
//   DyorHQ's sends) took them out; a swap (`swap`, Spot's) did both: a path payment to itself, a pool's swap.
// - A transaction DyorHQ logged for the account, or a bridge transfer's, is DyorHQ's item (activity.ts): its Horizon
//   record is left out there, so each transaction shows once.
// - Assets are named as the registry names them; another issuer's asset by its code, and one whose code reads as a
//   reserved one (symbols.ts, "USDC" from an issuer that isn't the registry's) by its code and its issuer's short
//   address, so a look-alike never passes for the real one.
// - Horizon lists the account's payments newest first and pages them by its own cursor (`paging_token`).
import type { ActivityItem, DisplayValue } from "./contract.ts";
import { assetById, AssetInfo, NetworkConfig, PriceRef } from "./networks.ts";
import { RefPrice, usdOf } from "./refprices.ts";
import { fromStroops, isAccountId, isContractId } from "./stellar.ts";
import { symbolLooksReserved } from "./symbols.ts";

/** A payment as Horizon's `/accounts/{id}/payments` writes it: the fields read here. */
export interface HorizonPayment {
  id: string;
  paging_token: string;
  type: string;
  created_at: string;
  transaction_hash: string;
  source_account?: string;
  /** payment, path payments. */
  from?: string;
  to?: string;
  amount?: string;
  asset_type?: string;
  asset_code?: string;
  asset_issuer?: string;
  source_amount?: string;
  source_asset_type?: string;
  source_asset_code?: string;
  source_asset_issuer?: string;
  /** create_account. */
  account?: string;
  funder?: string;
  starting_balance?: string;
  /** account_merge: `account` merged into `into`. */
  into?: string;
  /** invoke_host_function: what it moved of classic assets' contracts. */
  asset_balance_changes?: HorizonBalanceChange[] | null;
}

export interface HorizonBalanceChange {
  asset_type: string;
  asset_code?: string;
  asset_issuer?: string;
  /** transfer, mint, burn or clawback. */
  type: string;
  from?: string;
  to?: string;
  amount: string;
}

/** One asset a payment moved for the account: in "native" or "CODE:ISSUER", in stroops (null when Horizon's record
 *  doesn't say: a merge), from or to whom (`party`). */
export interface ChainFlow {
  asset: string;
  units: bigint | null;
  party: string | null;
}

/** What one payment did for the account. */
export interface ChainMove {
  kind: "deposit" | "payment" | "swap";
  ins: ChainFlow[];
  outs: ChainFlow[];
}

/** The kinds a payment of the ledger is listed as, and the section each counts in. */
export const CHAIN_KINDS: Record<ChainMove["kind"], "account" | "spot"> = { deposit: "account", payment: "spot", swap: "spot" };

const short = (address: string) => `${address.slice(0, 4)}…${address.slice(-4)}`;
const address = (v: unknown): string | null => (typeof v === "string" && (isAccountId(v) || isContractId(v)) ? v : null);

/** A Horizon amount ("12.5000000", 7 decimals) in stroops; null for anything else. */
export function stroopsOf(v: unknown): bigint | null {
  if (typeof v !== "string") return null;
  const m = /^([0-9]{1,12})(?:\.([0-9]{1,7}))?$/.exec(v);
  return m ? BigInt(m[1]) * 10_000_000n + BigInt((m[2] ?? "").padEnd(7, "0")) : null;
}

/** A Horizon asset as "native" or "CODE:ISSUER"; null when it names neither. */
function assetOf(type: unknown, code: unknown, issuer: unknown): string | null {
  if (type === "native") return "native";
  if ((type !== "credit_alphanum4" && type !== "credit_alphanum12") || typeof code !== "string" || !/^[A-Za-z0-9]{1,12}$/.test(code)) return null;
  return typeof issuer === "string" && isAccountId(issuer) ? `${code}:${issuer}` : null;
}

/** `flows` with each asset once, from or to the first party named, its amounts added (unknown when one isn't known). */
function merged(flows: ChainFlow[]): ChainFlow[] {
  const out = new Map<string, ChainFlow>();
  for (const f of flows) {
    const seen = out.get(f.asset);
    out.set(f.asset, seen ? { asset: f.asset, units: seen.units === null || f.units === null ? null : seen.units + f.units, party: seen.party ?? f.party } : f);
  }
  return [...out.values()];
}

/** What the payment `r` did for `user`'s account: brought assets in, took them out, or both; null when it moved
 *  nothing of the account's (a payment to itself of one asset, a record this reads nothing from). */
export function chainMove(r: HorizonPayment, user: string): ChainMove | null {
  const ins: ChainFlow[] = [];
  const outs: ChainFlow[] = [];
  switch (r.type) {
    case "payment": {
      const asset = assetOf(r.asset_type, r.asset_code, r.asset_issuer);
      const units = stroopsOf(r.amount);
      if (!asset || r.from === r.to) return null;
      if (r.to === user) ins.push({ asset, units, party: address(r.from) });
      if (r.from === user) outs.push({ asset, units, party: address(r.to) });
      break;
    }
    case "path_payment_strict_send":
    case "path_payment_strict_receive": {
      const got = assetOf(r.asset_type, r.asset_code, r.asset_issuer);
      const paid = assetOf(r.source_asset_type, r.source_asset_code, r.source_asset_issuer);
      if (!got || !paid) return null;
      const self = r.from === r.to;
      if (r.to === user) ins.push({ asset: got, units: stroopsOf(r.amount), party: self ? null : address(r.from) });
      if (r.from === user) outs.push({ asset: paid, units: stroopsOf(r.source_amount), party: self ? null : address(r.to) });
      break;
    }
    case "create_account":
      if (r.account === user) ins.push({ asset: "native", units: stroopsOf(r.starting_balance), party: address(r.funder) });
      else if (r.funder === user) outs.push({ asset: "native", units: stroopsOf(r.starting_balance), party: address(r.account) });
      break;
    case "account_merge":
      // The merged balance isn't in the payment's record: an amount unknown.
      if (r.into === user && r.account !== user) ins.push({ asset: "native", units: null, party: address(r.account) });
      break;
    case "invoke_host_function":
      for (const c of r.asset_balance_changes ?? []) {
        const asset = assetOf(c.asset_type, c.asset_code, c.asset_issuer);
        if (!asset || c.from === c.to) continue;
        const units = stroopsOf(c.amount);
        if (c.to === user && (c.type === "transfer" || c.type === "mint")) ins.push({ asset, units, party: address(c.from) });
        if (c.from === user && (c.type === "transfer" || c.type === "burn" || c.type === "clawback")) outs.push({ asset, units, party: address(c.to) });
      }
      break;
    default:
      return null;
  }
  // A path payment to itself in one asset, or a call that gave back what it took, changed nothing of the account's.
  const i = merged(ins);
  const o = merged(outs);
  if (i.length === 1 && o.length === 1 && i[0].asset === o[0].asset && i[0].units === o[0].units) return null;
  if (i.length && o.length) return { kind: "swap", ins: i, outs: o };
  if (i.length) return { kind: "deposit", ins: i, outs: [] };
  if (o.length) return { kind: "payment", ins: [], outs: o };
  return null;
}

/** An asset a payment moved, as an item names and values it. */
interface ChainAsset {
  code: string;
  name: string | null;
  /** USD per whole unit today, or null. */
  usd: number | null;
}

/** "native" or "CODE:ISSUER" as the registry names it; another issuer's asset by its code, or, when that code reads as
 *  a reserved one, by its code and its issuer's short address. */
export function chainAsset(asset: string, net: NetworkConfig, refs: Record<PriceRef, RefPrice> | null): ChainAsset {
  const registry: AssetInfo | undefined = asset === "native" ? assetById(net, "XLM") : net.assets.find((a) => a.classic === asset);
  if (registry) return { code: registry.code, name: registry.name, usd: refs ? usdOf(registry, refs) : null };
  const [code, issuer] = asset.split(":");
  return { code: symbolLooksReserved(code, net) ? `${code}:${short(issuer)}` : code, name: null, usd: null };
}

/** `flow`'s USD value at today's price, to the cent; null when the asset or the amount has none. */
function usdOfFlow(flow: ChainFlow, a: ChainAsset): number | null {
  if (a.usd === null || flow.units === null) return null;
  return Math.round((Number(flow.units) / 1e7) * a.usd * 100) / 100 || 0;
}

/** "12.5 XLM", or the code alone when the amount isn't known. */
const amountOf = (flow: ChainFlow, a: ChainAsset) => (flow.units === null ? a.code : `${fromStroops(flow.units)} ${a.code}`);

/** The payment `r` as `user`'s Recent Activity item (type `chain`), or null when it moved nothing of the account's.
 *  Its words are the server's English, as every item's; the phone words the kinds it knows itself. */
export function chainItem(r: HorizonPayment, user: string, net: NetworkConfig, refs: Record<PriceRef, RefPrice> | null): ActivityItem | null {
  const move = chainMove(r, user);
  if (!move || !/^[0-9a-f]{64}$/.test(r.transaction_hash)) return null;
  const base = {
    type: "chain" as const,
    id: String(r.id),
    kind: move.kind,
    status: "success",
    at: new Date(r.created_at).toISOString(),
    section: CHAIN_KINDS[move.kind],
    hash: r.transaction_hash,
    // Horizon's payment records carry no fee: StellarExpert shows it. A deposit's was paid by whoever sent it.
    feeCharged: null,
    feePayer: r.source_account === user ? "user" as const : "external" as const,
    ref: null,
  };
  const names = (flows: ChainFlow[]) => flows.map((f) => ({ flow: f, asset: chainAsset(f.asset, net, refs) }));
  if (move.kind === "swap") {
    const [paid] = names(move.outs);
    const [got] = names(move.ins);
    const display: Record<string, DisplayValue> = {
      sell: paid.asset.code,
      buy: got.asset.code,
      amountIn: paid.flow.units === null ? null : paid.flow.units.toString(),
    };
    return {
      ...base,
      summary: `Swapped ${amountOf(paid.flow, paid.asset)} for ${amountOf(got.flow, got.asset)}`,
      display,
      result: { amountOut: got.flow.units === null ? null : got.flow.units.toString() },
      symbol: got.asset.code,
      name: got.asset.name,
      title: "Swapped",
      subtitle: `${paid.asset.code} → ${got.asset.code}`,
      usd: usdOfFlow(paid.flow, paid.asset) ?? usdOfFlow(got.flow, got.asset),
    };
  }
  const deposit = move.kind === "deposit";
  const moved = names(deposit ? move.ins : move.outs);
  const [first] = moved;
  const party = first.flow.party;
  const amounts = moved.map((m) => amountOf(m.flow, m.asset)).join(" + ");
  const display: Record<string, DisplayValue> = {
    asset: first.asset.code,
    amount: first.flow.units === null ? null : fromStroops(first.flow.units),
    [deposit ? "from" : "to"]: party,
  };
  return {
    ...base,
    summary: `${deposit ? "Received" : "Sent"} ${amounts}`,
    display,
    result: null,
    symbol: first.asset.code,
    name: first.asset.name,
    title: `${deposit ? "Received" : "Sent"} ${first.asset.code}`,
    subtitle: party ? `${amounts} ${deposit ? "from" : "to"} ${short(party)}` : amounts,
    usd: moved.length === 1 ? usdOfFlow(first.flow, first.asset) : null,
  };
}

// ------------------------------------------------------------------------------------------------ Horizon

/** The most payments one read of Horizon asks for (Horizon's own limit is 200). */
export const CHAIN_PAGE = 100;
/** How long a read of Horizon may take. */
const TIMEOUT_MS = 6_000;

/** `user`'s payments on Horizon, newest first: up to `limit`, after `cursor` (a record's `paging_token`) when given.
 *  An account Horizon doesn't know (never funded) has none. Throws when Horizon doesn't answer. */
export async function horizonPayments(user: string, cursor: string | null, limit: number, net: NetworkConfig): Promise<HorizonPayment[]> {
  const url = new URL(`${net.horizonUrl}/accounts/${user}/payments`);
  url.searchParams.set("order", "desc");
  url.searchParams.set("limit", String(limit));
  if (cursor) url.searchParams.set("cursor", cursor);
  const res = await fetch(url, { signal: AbortSignal.timeout(TIMEOUT_MS) });
  if (res.status === 404) {
    await res.body?.cancel();
    return [];
  }
  if (!res.ok) {
    await res.body?.cancel();
    throw new Error(`Horizon answered ${res.status}`);
  }
  const body = await res.json() as { _embedded?: { records?: unknown } };
  const records = body?._embedded?.records;
  if (!Array.isArray(records)) throw new Error("Horizon's answer isn't a page of payments");
  return records.filter((r): r is HorizonPayment =>
    typeof r?.id === "string" && typeof r?.paging_token === "string" && /^[0-9]{1,20}$/.test(r.paging_token) &&
    typeof r?.type === "string" && typeof r?.created_at === "string" && !Number.isNaN(Date.parse(r.created_at)) &&
    typeof r?.transaction_hash === "string"
  );
}
