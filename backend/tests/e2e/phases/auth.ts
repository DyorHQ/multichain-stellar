// auth (docs/DESIGN-stellar-parity.md §1.1 item 6, §4.3, §12.6): sign in, with an invite only where
// config.inviteRequired: on testnet a first sign-in registers the tester, and with LITE_INVITE_REQUIRED=1 one without an
// invite is refused (403) and one with it succeeds; a nonce can't be replayed. Then the account's setup, DyorHQ's
// (docs/DESIGN-stellar-native.md §2.3): the sponsor's activation, the account with 0 XLM and USDC enabled from one
// signature (feePayer sponsor, reason setup, nothing of the user's), Horizon naming the sponsor as the fee account; and
// the first task, Friendbot's one claim of test XLM, paid by Friendbot (`external`).
//
// The helpers below are shared by the fee phases (fees, starter, send, swap).
import { Keypair, Transaction, TransactionBuilder } from "@stellar/stellar-sdk";
import { hex, SEP53_PREFIX, sha256 } from "../../../supabase/functions/_shared/auth.ts";
import { verifyTransaction } from "../../../supabase/functions/_shared/verify.ts";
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

/** The test's account signed in and set up (DyorHQ's setup, USDC enabled, the first task's test XLM): what the auth
 *  phase leaves, for a phase run alone. */
export async function setUp(t: E2E): Promise<void> {
  if (t.token) return;
  t.token = await signIn(t, t.user);
  const act = await t.api("POST", "/account/activate");
  if (act.planId) await t.runPlan(act);
  if ((await t.api("GET", "/account")).firstFunding?.faucet?.claimed === false) await t.api("POST", "/account/faucet");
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

  // Setup (docs/DESIGN-stellar-native.md §2.3): DyorHQ's, once. The sponsor's own transaction creates the account with
  // 0 XLM and enables USDC inside its sponsoring sandwich, one signature of the user's, at no cost to the user.
  const act = await t.api("POST", "/account/activate");
  if (!act.planId) throw new Error(`expected the sponsored setup plan, got ${JSON.stringify(act).slice(0, 200)}`);
  const step = act.steps[0];
  const shape = [act.steps.length, step.stepKind, step.feePayer, step.sponsorReason, step.reserveDelta, act.fees.sponsored, act.fees.newReserves, String(act.fees.userMax)];
  if (JSON.stringify(shape) !== JSON.stringify([1, "activate", "sponsor", "setup", 0, true, 0, "0"])) throw new Error(`the setup step: ${JSON.stringify(shape)}`);
  const built = TransactionBuilder.fromXDR(step.xdr, t.config.passphrase) as Transaction;
  const ops = built.operations.map((op: any) => `${op.type}:${op.source ?? built.source}`);
  const expected = [`createAccount:${t.config.sponsor}`, `beginSponsoringFutureReserves:${t.config.sponsor}`, `changeTrust:${address}`, `endSponsoringFutureReserves:${address}`];
  if (built.source !== t.config.sponsor || JSON.stringify([...ops].sort()) !== JSON.stringify([...expected].sort())) {
    throw new Error(`the setup isn't the sponsor's activation with the user's USDC trustline: ${built.source} ${JSON.stringify(ops)}`);
  }
  const [status] = await t.runPlan(act);
  const fee = BigInt(status.feeCharged);
  if (status.feePayer !== "sponsor") throw new Error(`the setup was paid by ${status.feePayer}`);
  await expectFeePaidBy(t, status.hash, t.config.sponsor, fee);
  const after = await t.api("GET", "/account");
  const usdc = after.balances.find((b: any) => b.asset === "USDC");
  if (!after.exists || !usdc?.enabled || after.xlm.balance !== "0") throw new Error(`the account after its setup: ${JSON.stringify(after.xlm)}, USDC ${JSON.stringify(usdc)}`);
  const row = await logged(t, status.hash);
  if (row.fee_payer !== "sponsor" || row.step_kind !== "activate" || row.section !== "account") throw new Error(`the setup's log row: ${JSON.stringify(row)}`);

  // The first task: Friendbot's one claim of test XLM, which every later phase spends from.
  const claim = await t.api("POST", "/account/faucet");
  const funded = await t.api("GET", "/account");
  if (BigInt(funded.xlm.balance) < 9_999n * t.ONE) throw new Error(`the first task's claim added ${funded.xlm.balance}`);
  if ((await logged(t, claim.hash)).fee_payer !== "external") throw new Error("the claim's row isn't paid by an external account");
  return `signed in ${address.slice(0, 8)}… (${invites}); set up by DyorHQ (fee ${fee} stroops, Horizon fee account the sponsor, 0 XLM and USDC enabled); first task claimed ${Number(funded.xlm.balance) / 1e7} test XLM`;
}
