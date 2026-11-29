// Disperse (docs/DESIGN-stellar-native.md §3): pay many recipients of one asset in one confirmation, through the
// Disperse contract (contracts/disperse). The contract transfers the token from the user straight to every payout's
// address and never holds it, so one signature authorizes the call and exactly one transfer per recipient.
//
// - POST /v1/disperse/check answers, for up to 100 addresses, what GET /v1/recipient answers for one: whether each
//   exists and, for a classic asset, has its trustline. Read from the ledger, 200 entries a call.
// - POST /v1/disperse plans 2 to 100 payouts as steps of 50 (a transaction's events may total 16,384 bytes, and each
//   transfer emits the token's own), paid in the order given. Each step is all or nothing, and is built when the one
//   before it has confirmed. Refused before anyone signs (§3.3): XLM under 1 XLM to an account that doesn't exist, a
//   classic asset to an account without its trustline or that doesn't exist, an M… address, and a total above the
//   user's balance.
import { Asset, Keypair, xdr } from "@stellar/stellar-sdk";
import type { DisperseCheck, Payout, PlanView, Recipient } from "./contract.ts";
import { muxedUnsupported } from "./account.ts";
import { ResolvedAsset, resolveAsset } from "./assets.ts";
import { env } from "./env.ts";
import { ApiError, bad } from "./http.ts";
import type { NetworkConfig } from "./networks.ts";
import { createPlan, registerBuilder } from "./plans.ts";
import { classicAsset, classicBalances, fromStroops, invoke, isAccountId, isContractId, isMuxedId, requireAccount, rpcServer, sv, view } from "./stellar.ts";
import { instanceKey } from "./ttl.ts";
import type { Intent } from "./verify.ts";

/** The most an amount, and a dispersal's total, may be: what both verifiers read (an i64). */
const MAX_AMOUNT = 2n ** 63n - 1n;
/** A new account's minimum balance: 1 XLM, in stroops. */
const NEW_ACCOUNT_MIN = 10_000_000n;
/** getLedgerEntries takes at most this many keys a call. */
const KEYS_PER_CALL = 200;
/** How many addresses a refusal names. */
const NAMED = 20;

/** The Disperse contract on `net`; 503 not_deployed until its deployment has one. */
export function disperseContract(net: NetworkConfig = env.network): string {
  const id = net.contracts.disperse;
  if (!id) throw new ApiError(503, "not_deployed", "Disperse isn't available on this network yet.");
  return id;
}

/** A payout as the contract takes it (contracts/disperse Payout): a struct is a map of its fields, by name in order. */
export function payoutVal(p: { to: string; amount: bigint | string }): xdr.ScVal {
  return xdr.ScVal.scvMap([
    new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("amount"), val: sv.i128(p.amount) }),
    new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("to"), val: sv.addr(p.to) }),
  ]);
}

/** A step's label: how many it pays, and which batch it is when there are several. */
export function batchLabel(count: number, batch: number, batches: number): string {
  const label = `Send to ${count} ${count === 1 ? "recipient" : "recipients"}`;
  return batches > 1 ? `${label} (${batch} of ${batches})` : label;
}

/** One batch (§3.4): disperse(from, token, payouts). The intent carries the payouts the user confirmed, which the
 *  verifiers hold the call's list and the authorized transfers to, and spends exactly their total. */
registerBuilder("disperse", async (user, spec) => {
  const contract = disperseContract();
  const asset = await resolveAsset(String(spec.asset));
  const payouts = (spec.payouts as Payout[]).map((p) => ({ to: String(p.to), amount: String(p.amount) }));
  // A plan made before the least a dispersal pays was 2: its one batch of one is refused too.
  const min = env.network.limits.disperseMin;
  if (Number(spec.batches ?? 1) === 1 && payouts.length < min) {
    throw new ApiError(422, "too_few_payouts", `A dispersal pays at least ${min} recipients.`, { min });
  }
  const total = payouts.reduce((sum, p) => sum + BigInt(p.amount), 0n);
  const acct = await requireAccount(user);
  const tx = await invoke(acct, contract, "disperse", [sv.addr(user), sv.addr(asset.contract), sv.vec(payouts.map(payoutVal))]);
  const amount = fromStroops(total, asset.decimals);
  const intent: Intent = {
    kind: "disperse",
    summary: `Send ${amount} ${asset.code} to ${payouts.length} ${payouts.length === 1 ? "recipient" : "recipients"}`,
    spend: { [asset.contract]: total.toString() },
    calls: [{ contract, fn: "disperse" }],
    payouts,
    display: { asset: asset.code, total: amount, count: payouts.length, batch: Number(spec.batch ?? 1), batches: Number(spec.batches ?? 1) },
  };
  return { tx, intent, stepKind: "disperse" };
});

// ------------------------------------------------------------------------------------------------ recipients

function accountKey(address: string): xdr.LedgerKey {
  return xdr.LedgerKey.account(new xdr.LedgerKeyAccount({ accountId: Keypair.fromPublicKey(address).xdrAccountId() }));
}

function trustlineKey(address: string, asset: Asset): xdr.LedgerKey {
  return xdr.LedgerKey.trustline(new xdr.LedgerKeyTrustLine({ accountId: Keypair.fromPublicKey(address).xdrAccountId(), asset: asset.toTrustLineXDRObject() }));
}

/** The classic asset whose trustline an account needs to receive `asset`; null for XLM and for a contract token. */
function trustedAsset(asset: ResolvedAsset): Asset | null {
  return asset.classic && asset.classic !== "native" ? classicAsset(asset.classic) : null;
}

/** Which of `keys` are on the ledger, read 200 a call. */
async function onLedger(keys: xdr.LedgerKey[]): Promise<Set<string>> {
  const found = new Set<string>();
  const calls: Promise<void>[] = [];
  for (let i = 0; i < keys.length; i += KEYS_PER_CALL) {
    const chunk = keys.slice(i, i + KEYS_PER_CALL);
    calls.push(
      rpcServer().getLedgerEntries(...chunk).then((r) => {
        for (const e of r.entries) found.add(e.key.toXDR("base64"));
      }),
    );
  }
  try {
    await Promise.all(calls);
  } catch (err) {
    throw new ApiError(502, "rpc_unavailable", "Stellar RPC didn't answer. Try again.", { raw: String((err as Error)?.message ?? err).slice(0, 300) });
  }
  return found;
}

/** Each of `addresses` (G… or C…, already checked) as GET /v1/recipient answers it for `asset`, by address. */
async function recipients(asset: ResolvedAsset, addresses: string[]): Promise<Map<string, Recipient>> {
  const line = trustedAsset(asset);
  const distinct = [...new Set(addresses)];
  const keys: xdr.LedgerKey[] = [];
  const keyOf = new Map<string, { exists: string; trusts: string | null }>();
  for (const a of distinct) {
    if (isContractId(a)) {
      const k = instanceKey(a);
      keys.push(k);
      keyOf.set(a, { exists: k.toXDR("base64"), trusts: null });
    } else {
      const k = accountKey(a);
      const t = line ? trustlineKey(a, line) : null;
      keys.push(k, ...(t ? [t] : []));
      keyOf.set(a, { exists: k.toXDR("base64"), trusts: t ? t.toXDR("base64") : null });
    }
  }
  const found = await onLedger(keys);
  const out = new Map<string, Recipient>();
  for (const a of distinct) {
    const k = keyOf.get(a)!;
    out.set(a, { kind: isContractId(a) ? "contract" : "account", exists: found.has(k.exists), trusts: k.trusts === null ? null : found.has(k.trusts) });
  }
  return out;
}

/** An address a dispersal may pay: a G… or a C…; an M… address is refused, as in a send. */
function recipientAddress(v: unknown): string {
  if (typeof v !== "string" || v.length === 0 || v.length > 69) throw bad("bad_address", "That isn't a Stellar address.");
  if (isMuxedId(v)) throw muxedUnsupported();
  if (!isAccountId(v) && !isContractId(v)) throw bad("bad_address", "That isn't a Stellar address.", { address: v });
  return v;
}

function listOf(v: unknown, what: string, max: number): unknown[] {
  if (!Array.isArray(v) || v.length === 0) throw bad("bad_payouts", `${what} must list at least one recipient.`);
  if (v.length > max) throw bad("too_many_payouts", `At most ${max} recipients at a time.`, { max });
  return v;
}

/** POST /v1/disperse/check. */
export async function disperseCheck(input: { asset: string; recipients: unknown }): Promise<DisperseCheck> {
  const addresses = listOf(input.recipients, "recipients", env.network.limits.disperseMax).map(recipientAddress);
  const asset = await resolveAsset(input.asset);
  const known = await recipients(asset, addresses);
  return { asset: asset.id, recipients: addresses.map((address) => ({ address, ...known.get(address)! })) };
}

// ------------------------------------------------------------------------------------------------ the plan

function refusal(code: "recipient_missing" | "recipient_no_trust" | "too_small" | "recipient_no_contract" | "recipient_lost", asset: ResolvedAsset,
  addresses: string[]): ApiError {
  const several = addresses.length > 1;
  const message = code === "recipient_lost"
    ? `${asset.code} sent to the token's own contract or to Disperse itself can never come back. Remove ${several ? "those recipients" : "that recipient"}.`
    : code === "recipient_no_contract"
    ? `No contract exists at ${several ? "some recipients' addresses" : "a recipient's address"}, so nothing sent there could come back.`
    : code === "too_small"
    ? `${several ? "Some recipients don't" : "A recipient doesn't"} have an account yet. A new account needs at least 1 XLM.`
    : code === "recipient_missing"
    ? `${several ? "Some recipients don't" : "A recipient doesn't"} have an account yet, so ${several ? "they" : "it"} can't receive ${asset.code}.`
    : `${several ? "Some recipients haven't" : "A recipient hasn't"} enabled ${asset.code}, so ${several ? "they" : "it"} can't receive it.`;
  const status = code === "too_small" || code === "recipient_lost" ? 400 : 409;
  return new ApiError(status, code, message, { asset: asset.id, assetCode: asset.code, recipients: addresses.slice(0, NAMED), count: addresses.length });
}

/** The user's balance of `asset`, in base units: a classic asset's from the account (0 without its trustline), a
 *  contract token's from its balance(). */
async function balanceOf(user: string, asset: ResolvedAsset): Promise<bigint> {
  if (asset.classic) {
    const acct = await classicBalances(user);
    return BigInt(acct?.balances.find((b) => b.asset === asset.classic)?.balance ?? "0");
  }
  return BigInt((await view(asset.contract, "balance", [sv.addr(user)])) ?? 0n);
}

/** POST /v1/disperse: the payouts, checked, as a plan of one step per 50. */
export async function dispersePlan(user: string, input: { asset: string; payouts: unknown }): Promise<PlanView> {
  const limits = env.network.limits;
  const disperse = disperseContract();
  const listed = listOf(input.payouts, "payouts", limits.disperseMax);
  if (listed.length < limits.disperseMin) {
    throw new ApiError(422, "too_few_payouts", `A dispersal pays at least ${limits.disperseMin} recipients.`, { min: limits.disperseMin });
  }
  const payouts = listed.map((p): { to: string; amount: bigint } => {
    const row = (p !== null && typeof p === "object" && !Array.isArray(p) ? p : {}) as Record<string, unknown>;
    const to = recipientAddress(row.to);
    if (typeof row.amount !== "string" || !/^[0-9]{1,19}$/.test(row.amount)) throw bad("bad_amount", "amount must be a whole number of base units, as a string.");
    const amount = BigInt(row.amount);
    if (amount <= 0n || amount > MAX_AMOUNT) throw bad("bad_amount", "amount must be positive.");
    return { to, amount };
  });
  const total = payouts.reduce((sum, p) => sum + p.amount, 0n);
  if (total > MAX_AMOUNT) throw bad("bad_amount", "The total is too large.");
  const asset = await resolveAsset(input.asset);
  // Nothing paid to the token's own contract or to Disperse itself ever comes back: the contracts hold no way out.
  const lost = [...new Set(payouts.map((p) => p.to).filter((to) => to === disperse || to === asset.contract))];
  if (lost.length) throw refusal("recipient_lost", asset, lost);

  // What each recipient needs (§3.3), for all of them at once, before anything is built.
  const known = await recipients(asset, payouts.map((p) => p.to));
  // A contract that doesn't exist can never send anything back.
  const noContract = [...new Set(payouts.map((p) => p.to).filter((to) => known.get(to)!.kind === "contract" && !known.get(to)!.exists))];
  if (noContract.length) throw refusal("recipient_no_contract", asset, noContract);
  const native = asset.classic === "native";
  const missing = new Set<string>(), noTrust = new Set<string>(), tooSmall = new Set<string>(), created = new Set<string>();
  for (const p of payouts) {
    const r = known.get(p.to)!;
    if (r.kind !== "account" || !asset.classic) continue;
    if (!r.exists) {
      // XLM creates the account with its first payout, which must cover the account's minimum balance.
      if (!native) missing.add(p.to);
      else if (!created.has(p.to) && p.amount < NEW_ACCOUNT_MIN) tooSmall.add(p.to);
      created.add(p.to);
    } else if (r.trusts === false) {
      noTrust.add(p.to);
    }
  }
  if (tooSmall.size) throw refusal("too_small", asset, [...tooSmall]);
  if (missing.size) throw refusal("recipient_missing", asset, [...missing]);
  if (noTrust.size) throw refusal("recipient_no_trust", asset, [...noTrust]);

  // XLM is checked against what the account can spend above its minimum balance (createPlan); any other asset here.
  if (!native) {
    const balance = await balanceOf(user, asset);
    if (balance < total) {
      throw new ApiError(409, "not_enough_balance", `Not enough ${asset.code}. This sends ${fromStroops(total, asset.decimals)} ${asset.code} in all.`, {
        asset: asset.id,
        assetCode: asset.code,
        need: total.toString(),
        balance: balance.toString(),
      });
    }
  }

  const size = limits.disperseBatch;
  const batches = Math.ceil(payouts.length / size);
  const steps = Array.from({ length: batches }, (_, i) => {
    const chunk = payouts.slice(i * size, (i + 1) * size).map((p) => ({ to: p.to, amount: p.amount.toString() }));
    return { label: batchLabel(chunk.length, i + 1, batches), spec: { kind: "disperse", asset: asset.id, payouts: chunk, batch: i + 1, batches } };
  });
  return await createPlan(user, "disperse", steps);
}
