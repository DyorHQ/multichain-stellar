// auth (docs/DESIGN-stellar-parity.md §1.1 item 6, §12.6; docs/DESIGN-stellar-native.md §2.3): sign in, with an invite
// only where config.inviteRequired: on testnet a first sign-in registers the tester, and with LITE_INVITE_REQUIRED=1 one
// without an invite is refused (403) and one with it succeeds; a nonce can't be replayed. Then the account's setup:
// DyorHQ's sponsored account, one signature of the user's: it exists with 0 XLM and USDC enabled, nothing held back on
// its balance, three reserves sponsored, the fee the sponsor's. Then the one claim of Friendbot's test XLM, which lands
// whole: nothing of it pays a fee.
//
// The helpers below are shared by the fee phases (fees, send, swap).
import { Keypair, Transaction, TransactionBuilder } from "@stellar/stellar-sdk";
import { hex, SEP53_PREFIX, sha256 } from "../../../supabase/functions/_shared/auth.ts";
import { verifyFeePayer, verifyTransaction } from "../../../supabase/functions/_shared/verify.ts";
import type { E2E } from "../lite_e2e.ts";

/** An answer whatever its status. */
export interface Answer {
  status: number;
  body: any;
  headers: Headers;
}

/** Requests as the holder of `token` (none: no Authorization header), with any `headers` besides. `api` throws unless
 *  the answer is 2xx. */
export function client(t: E2E, token: string | null, headers: Record<string, string> = {}) {
  async function call(method: string, path: string, body?: unknown): Promise<Answer> {
    const res = await fetch(`${t.API}/v1${path}`, {
      method,
      headers: { "content-type": "application/json", ...headers, ...(token ? { authorization: `Bearer ${token}` } : {}) },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const text = await res.text();
    return { status: res.status, body: text ? JSON.parse(text) : null, headers: res.headers };
  }
  async function api(method: string, path: string, body?: unknown): Promise<any> {
    const a = await call(method, path, body);
    if (a.status < 200 || a.status > 299) throw new Error(`${method} ${path} → ${a.status} ${JSON.stringify(a.body?.error ?? a.body)}`);
    return a.body;
  }
  return { call, api };
}

/** Throws unless `a` is the refusal `status` `code`. */
export function expectRefusal(a: Answer, status: number, code: string, what: string): void {
  if (a.status !== status || a.body?.error?.code !== code) throw new Error(`${what}: expected ${status} ${code}, got ${a.status} ${JSON.stringify(a.body)}`);
}

/** Signs `kp` in (SEP-53) and answers the access token. Where config.inviteRequired, a single-use invite is written into
 *  the database first. */
export async function signIn(t: E2E, kp: Keypair): Promise<string> {
  t.config ??= await client(t, null).api("GET", "/config");
  const { api } = client(t, null);
  let inviteCode: string | undefined;
  if (t.config.inviteRequired !== false) {
    inviteCode = `E2E-${crypto.randomUUID().slice(0, 8).toUpperCase()}`;
    await t.db`insert into lite.invites (code_hash, label, max_uses) values (${hex(await sha256(inviteCode))}, 'e2e', 1)`;
  }
  const ch = await api("POST", "/auth/challenge", { address: kp.publicKey() });
  const signature = kp.sign(Buffer.from(await sha256(SEP53_PREFIX + ch.message))).toString("base64");
  const v = await api("POST", "/auth/verify", { address: kp.publicKey(), nonce: ch.nonce, signature, ...(inviteCode ? { inviteCode } : {}) });
  return v.token;
}

/** The phone's loop, as `kp` with `token` (and any `headers`): for each step, build if needed, verify against the
 *  pinned allowlist, sign, submit, wait. Answers each step's settled status. */
export async function runAs(t: E2E, kp: Keypair, token: string, plan: any, extraContracts: string[] = [], headers: Record<string, string> = {}): Promise<any[]> {
  const { api } = client(t, token, headers);
  const outs: any[] = [];
  for (let i = 0; i < plan.steps.length; i++) {
    let step = plan.steps[i];
    if (!step.xdr) step = (await api("POST", `/plans/${plan.planId}/steps/${step.id}/build`)).steps[i];
    const tx = TransactionBuilder.fromXDR(step.xdr, t.config.passphrase) as Transaction;
    const allowed = new Set<string>([...Object.values(t.config.allowlist as Record<string, string[]>).flat(), ...extraContracts]);
    verifyTransaction(tx, step.intent, { user: kp.publicKey(), sponsor: t.config.sponsor, passphrase: t.config.passphrase, allowedContracts: allowed });
    expectSponsored(tx, step, t.config.sponsor);
    tx.sign(kp);
    const sent = await api("POST", "/tx/submit", { planId: plan.planId, stepId: step.id, signedXdr: tx.toEnvelope().toXDR("base64") });
    let status = sent;
    for (let k = 0; k < 40 && status.status === "pending"; k++) {
      await new Promise((r) => setTimeout(r, 1_500));
      status = await api("GET", `/tx/${sent.hash}`);
    }
    if (status.status !== "success") throw new Error(`step ${step.id} (${step.label}) ${status.status} ${status.error ?? ""}`);
    outs.push(status);
    console.log(`    ✓ ${step.label} ${sent.hash.slice(0, 12)}…`);
  }
  return outs;
}

/** Throws unless the step is DyorHQ's to pay as the phone reads it from the transaction itself: the sponsor's own
 *  setup, or a fee of 0 (verifyFeePayer; PlanFees on the phone). */
export function expectSponsored(tx: Transaction, step: any, sponsor: string): void {
  const payer = verifyFeePayer(tx, step.intent, step, { sponsor });
  if (payer === "user") throw new Error(`step ${step.id} (${step.label}) would cost its signer ${tx.fee} stroops`);
  if (step.feePayer !== "sponsor" || step.sponsorReason !== payer) throw new Error(`step ${step.id} (${step.label}) is marked ${step.feePayer}/${step.sponsorReason}, the transaction says ${payer}`);
}

/** A transaction as Horizon reports it (it may trail RPC by a few seconds). */
export async function horizonTx(t: E2E, hash: string): Promise<{ feeAccount: string; feeCharged: bigint; memoType: string; memo: string | null }> {
  for (let i = 0; i < 20; i++) {
    const res = await fetch(`${t.config.horizonUrl}/transactions/${hash}`);
    if (res.ok) {
      const tx = await res.json();
      return { feeAccount: tx.fee_account, feeCharged: BigInt(tx.fee_charged), memoType: tx.memo_type, memo: tx.memo ?? null };
    }
    await res.body?.cancel();
    await new Promise((r) => setTimeout(r, 1_500));
  }
  throw new Error(`Horizon doesn't know ${hash}`);
}

/** Throws unless Horizon says `payer` paid `hash`'s fee, `fee` stroops of it when given. */
export async function expectFeePaidBy(t: E2E, hash: string, payer: string, fee?: bigint): Promise<void> {
  const h = await horizonTx(t, hash);
  if (h.feeAccount !== payer) throw new Error(`${hash.slice(0, 12)}…: Horizon's fee account is ${h.feeAccount}, not ${payer}`);
  if (fee !== undefined && h.feeCharged !== fee) throw new Error(`${hash.slice(0, 12)}…: Horizon charged ${h.feeCharged}, the API says ${fee}`);
}

/** The logged transaction's row. */
export async function logged(t: E2E, hash: string): Promise<any> {
  const [row] = await t.db`select fee_payer, step_kind, section, max_fee, fee_charged, result, status from lite.tx_log where hash = ${hash}`;
  if (!row) throw new Error(`no tx_log row for ${hash}`);
  return row;
}

/** The test's account signed in, set up (DyorHQ's sponsored account, USDC enabled) and holding Friendbot's test XLM:
 *  what the auth phase leaves, for a phase run alone. */
export async function setUp(t: E2E): Promise<void> {
  if (t.token) return;
  t.token = await signIn(t, t.user);
  const act = await t.api("POST", "/account/activate");
  if (act.planId) await t.runPlan(act);
  const account = await t.api("GET", "/account");
  if (account.firstFunding?.faucet?.claimed === false) await t.api("POST", "/account/faucet");
}

export default async function auth(t: E2E): Promise<string> {
  const { API, api, db, user } = t;
  t.config = await api("GET", "/config");
  const address = user.publicKey();
  const sign = async () => {
    const ch = await api("POST", "/auth/challenge", { address });
    return { nonce: ch.nonce, signature: user.sign(Buffer.from(await sha256(SEP53_PREFIX + ch.message))).toString("base64") };
  };
  const verify = (body: unknown) => fetch(`${API}/v1/auth/verify`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
  let invites: string;
  let last: { nonce: string; signature: string };
  if (t.config.inviteRequired === false) {
    // No invite on testnet: the first sign-in registers the address as a tester (still revocable).
    last = await sign();
    const v = await verify({ address, ...last });
    if (v.status !== 200) throw new Error(`a first sign-in without an invite: ${v.status} ${await v.text()}`);
    t.token = (await v.json()).token;
    const [tester] = await db`select invite_id, revoked_at from lite.testers where address = ${address}`;
    if (!tester || tester.invite_id !== null || tester.revoked_at !== null) throw new Error(`the tester wasn't registered: ${JSON.stringify(tester)}`);
    invites = "no invite needed, the tester registered";
  } else {
    // Invites required (mainnet, or LITE_INVITE_REQUIRED=1): refused without one.
    const refused = await verify({ address, ...(await sign()) });
    if (refused.status !== 403) throw new Error(`expected 403 without an invite, got ${refused.status}`);
    await refused.body?.cancel();
    const code = `E2E-${crypto.randomUUID().slice(0, 8).toUpperCase()}`;
    await db`insert into lite.invites (code_hash, label, max_uses) values (${hex(await sha256(code))}, 'e2e', 1)`;
    last = await sign();
    const v = await verify({ address, ...last, inviteCode: code });
    if (v.status !== 200) throw new Error(`sign-in with an invite: ${v.status} ${await v.text()}`);
    t.token = (await v.json()).token;
    invites = "an invite required, refused without one";
  }
  // A nonce can't be replayed.
  const replay = await verify({ address, ...last });
  if (replay.status !== 401) throw new Error(`expected 401 on replay, got ${replay.status}`);
  await replay.body?.cancel();

  // Setup: DyorHQ's sponsored account. One plan, one step, one signature of the user's.
  if (t.config.activation !== "sponsored" || t.config.fees.payer !== "sponsor") throw new Error(`this journey is for a stack where DyorHQ sets accounts up and pays the fees; config says ${t.config.activation}, payer ${t.config.fees.payer}`);
  const missing = await t.api("GET", "/account");
  if (missing.exists || missing.xlm !== null) throw new Error(`a new key's account already exists: ${JSON.stringify(missing.xlm)}`);
  const act = await t.api("POST", "/account/activate");
  if (!act.planId || act.steps.length !== 1) throw new Error(`expected the setup plan, got ${JSON.stringify(act).slice(0, 200)}`);
  const step = act.steps[0];
  const shape = [act.kind, step.stepKind, step.feePayer, step.sponsorReason, step.reserveDelta, act.fees.sponsored, act.fees.newReserves, act.fees.userMax];
  if (JSON.stringify(shape) !== JSON.stringify(["activate", "activate", "sponsor", "setup", 0, true, 0, "0"])) throw new Error(`the setup step: ${JSON.stringify(shape)}`);
  const built = TransactionBuilder.fromXDR(step.xdr, t.config.passphrase) as Transaction;
  if (built.source !== t.config.sponsor || built.signatures.length !== 0 || built.operations.length !== 4) throw new Error("the setup isn't the sponsor's unsigned four-operation transaction");
  const [status] = await t.runPlan(act);
  const fee = BigInt(status.feeCharged);
  if (status.feePayer !== "sponsor") throw new Error(`the setup was paid by ${status.feePayer}`);
  await expectFeePaidBy(t, status.hash, t.config.sponsor, fee);
  const after = await t.api("GET", "/account");
  const usdc = after.balances.find((b: any) => b.asset === "USDC");
  if (!after.exists || !usdc?.enabled) throw new Error("account not active with USDC");
  const x = after.xlm;
  if (x.balance !== "0" || x.minBalance !== "0" || x.spendable !== "0" || after.reserves.sponsoredByDyorHQ !== 3) {
    throw new Error(`a sponsored account holds ${x.balance} XLM, ${x.minBalance} held back, ${after.reserves.sponsoredByDyorHQ} reserves sponsored`);
  }
  const row = await logged(t, status.hash);
  if (row.fee_payer !== "sponsor" || row.step_kind !== "activate" || row.section !== "account" || String(row.fee_charged) !== String(fee)) {
    throw new Error(`the setup's log row: ${JSON.stringify(row)}`);
  }
  const [sponsorship] = await db`select kind, status, reserves::text as reserves from lite.sponsorships where tx_hash = ${status.hash}`;
  if (sponsorship?.kind !== "activate" || sponsorship.status !== "success" || BigInt(sponsorship.reserves) !== 3n * BigInt(x.baseReserve)) {
    throw new Error(`the setup's sponsorship: ${JSON.stringify(sponsorship)}`);
  }
  // Nothing more to set up.
  const again = await t.api("POST", "/account/activate");
  if (again.status !== "active") throw new Error(`a second activation: ${JSON.stringify(again).slice(0, 200)}`);

  // The one claim of test XLM: Friendbot's grant, merged in whole.
  if (after.firstFunding.faucet?.claimed !== false || after.firstFunding.needsXlm !== true) throw new Error(`before the claim: ${JSON.stringify(after.firstFunding)}`);
  await t.api("POST", "/account/faucet");
  const funded = await t.api("GET", "/account");
  const grant = BigInt(funded.xlm.balance);
  if (grant < 9_999n * t.ONE || funded.xlm.spendable !== funded.xlm.balance || funded.firstFunding.faucet?.claimed !== true) {
    throw new Error(`after the claim: ${JSON.stringify(funded.xlm)} ${JSON.stringify(funded.firstFunding)}`);
  }
  return `signed in ${address.slice(0, 8)}… (${invites}); set up by DyorHQ with one signature: 0 XLM, USDC enabled, 3 reserves sponsored, fee ${fee} stroops the sponsor's; claimed ${Number(grant) / 1e7} test XLM, all of it spendable`;
}
