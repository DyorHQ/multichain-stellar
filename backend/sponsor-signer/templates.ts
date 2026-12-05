// The only three transactions the sponsor signs for (sponsor_protocol.ts), each checked operation by operation before
// anything is signed. Whatever the API asks, the sponsor's key never signs:
//   - an operation of the sponsor's other than a setup's beginSponsoringFutureReserves and its createAccount of the
//     user's account with 0 XLM (so it never pays anything out, changes its own account or trusts anything);
//   - a transaction of the sponsor's other than an account's setup;
//   - a fee-bump above its kind's cap, of a transaction that isn't one of the user's setup trustline or starter swap;
//   - anything without the user's own valid signature, on another network, or valid for longer than maxValiditySec.
import {
  Address,
  Asset,
  BASE_FEE,
  FeeBumpTransaction,
  Keypair,
  Memo,
  Operation,
  Transaction,
  TransactionBuilder,
  xdr,
} from "@stellar/stellar-sdk";
import { Buffer } from "node:buffer";
import type { SignKind, SignRequest } from "../supabase/functions/_shared/sponsor_protocol.ts";
import type { SignerConfig } from "./config.ts";

/** A request the service won't sign: `code` is answered to the API (a-z and _), `message` only logged. */
export class Refusal extends Error {
  constructor(readonly code: string, message: string, readonly status = 403) {
    super(message);
  }
}

const refuse = (code: string, message: string): never => {
  throw new Refusal(code, message);
};

/** A request that passed: what to sign, and what it commits the sponsor to. */
export interface Checked {
  kind: SignKind;
  user: string;
  /** The user's transaction as received. */
  tx: Transaction;
  /** Its hash, hex: the plan step's. */
  stepHash: string;
  /** setup_trustline and starter: the fee-bump's bid per operation. */
  rate: bigint;
  /** The most the sponsor pays in fees for it: the setup's own fee, or the fee-bump's. */
  fee: bigint;
  /** The reserves the sponsor holds for it from now on. */
  reserves: bigint;
}

/** The request's body read, its fields checked for shape. */
export function readRequest(body: string): SignRequest {
  let r: Record<string, unknown>;
  try {
    r = JSON.parse(body);
  } catch {
    return refuse("bad_request", "the body isn't JSON");
  }
  if (!r || typeof r !== "object" || Array.isArray(r)) refuse("bad_request", "the body isn't an object");
  const text = (k: string, pattern: RegExp) => {
    const v = r[k];
    if (typeof v !== "string" || !pattern.test(v)) refuse("bad_request", `${k} is missing or malformed`);
    return v as string;
  };
  const kind = text("kind", /^(activate|setup_trustline|starter)$/) as SignKind;
  return {
    network: text("network", /^(testnet|mainnet)$/) as "testnet" | "mainnet",
    kind,
    envelope: text("envelope", /^[A-Za-z0-9+/=]{1,60000}$/),
    ...(kind === "activate" ? {} : { feeRate: text("feeRate", /^\d{1,12}$/) }),
    maxFee: text("maxFee", /^\d{1,15}$/),
    user: text("user", /^G[A-Z2-7]{55}$/),
    planId: text("planId", /^[0-9a-f-]{36}$/),
    stepId: text("stepId", /^[A-Za-z0-9_-]{1,64}$/),
    sponsorship: text("sponsorship", /^[0-9a-f-]{36}$/),
  };
}

function signedBy(tx: Transaction, address: string): boolean {
  const kp = Keypair.fromPublicKey(address);
  const hint = kp.signatureHint();
  const hash = tx.hash();
  return tx.signatures.some((s) => Buffer.from(s.hint()).equals(Buffer.from(hint)) && kp.verify(hash, s.signature()));
}

/** One of a transaction's operations as the SDK reads it. */
type Op = Transaction["operations"][number];

/** Whose an operation is: its own source, or the transaction's. */
const sourceOf = (op: Op, tx: Transaction) => op.source ?? tx.source;

function isUsdc(asset: unknown, cfg: SignerConfig): boolean {
  return asset instanceof Asset && !asset.isNative() && asset.getCode() === cfg.usdc.code && asset.getIssuer() === cfg.usdc.issuer;
}

/** The user's trustline to the setup's USDC, its reserve sponsored: changeTrust of USDC by the user. */
function checkSetupChangeTrust(op: Op, tx: Transaction, user: string, cfg: SignerConfig): void {
  if (op.type !== "changeTrust") refuse("not_a_setup", "the setup's trustline isn't a changeTrust");
  if (sourceOf(op, tx) !== user) refuse("not_a_setup", "the trustline isn't the user's");
  if (!isUsdc((op as Operation.ChangeTrust).line, cfg)) refuse("not_a_setup", "the trustline isn't the setup's USDC");
}

function checkBegin(op: Op, tx: Transaction, sponsor: string, user: string): void {
  if (op.type !== "beginSponsoringFutureReserves") refuse("not_a_setup", "the setup doesn't begin with the sponsorship");
  if (sourceOf(op, tx) !== sponsor) refuse("not_a_setup", "the sponsorship isn't the sponsor's");
  if ((op as Operation.BeginSponsoringFutureReserves).sponsoredId !== user) refuse("not_a_setup", "the sponsorship is for another account");
}

function checkEnd(op: Op, tx: Transaction, user: string): void {
  if (op.type !== "endSponsoringFutureReserves") refuse("not_a_setup", "the sponsorship isn't ended");
  if (sourceOf(op, tx) !== user) refuse("not_a_setup", "the sponsorship isn't ended by the user");
}

/** The starter swap's one operation: an SDEX path payment into the user's own XLM, or a call to an allowed router whose
 *  authorization asks nothing of the sponsor. */
function checkStarterOp(op: Op, tx: Transaction, user: string, sponsor: string, cfg: SignerConfig): void {
  if (sourceOf(op, tx) !== user) refuse("not_a_starter", "the swap isn't the user's");
  if (op.type === "pathPaymentStrictSend") {
    const p = op as Operation.PathPaymentStrictSend;
    if (p.destination !== user) refuse("not_a_starter", "the swap pays someone else");
    if (!p.destAsset.isNative()) refuse("not_a_starter", "the swap doesn't buy XLM");
    return;
  }
  if (op.type === "invokeHostFunction") {
    const fn = (op as Operation.InvokeHostFunction).func;
    if (fn.switch() !== xdr.HostFunctionType.hostFunctionTypeInvokeContract()) refuse("not_a_starter", "the swap isn't a contract call");
    const contract = Address.fromScAddress(fn.invokeContract().contractAddress()).toString();
    if (!cfg.starterContracts.has(contract)) refuse("not_a_starter", "the swap calls a contract the starter doesn't allow");
    for (const entry of (op as Operation.InvokeHostFunction).auth ?? []) {
      const creds = entry.credentials();
      if (creds.switch() !== xdr.SorobanCredentialsType.sorobanCredentialsAddress()) continue;
      if (Address.fromScAddress(creds.address().address()).toString() === sponsor) {
        refuse("not_a_starter", "the swap asks the sponsor to authorize something");
      }
    }
    return;
  }
  refuse("not_a_starter", "the swap is neither a path payment nor a router call");
}

/** Checks `req` against the shape of its kind, and answers what to sign. `nowS`: Unix seconds. */
export function checkRequest(req: SignRequest, cfg: SignerConfig, nowS: number): Checked {
  const sponsor = cfg.key.publicKey();
  if (req.network !== cfg.network) refuse("wrong_network", `asked for ${req.network}, this service signs for ${cfg.network}`);
  if (req.user === sponsor) refuse("bad_request", "the user is the sponsor");
  let parsed: Transaction | FeeBumpTransaction;
  try {
    parsed = TransactionBuilder.fromXDR(req.envelope, cfg.passphrase);
  } catch {
    return refuse("bad_request", "the envelope doesn't parse");
  }
  if (parsed instanceof FeeBumpTransaction) return refuse("bad_request", "a fee-bump was sent to be signed");
  const tx = parsed;
  if (tx.memo.type !== Memo.none().type) refuse("bad_request", "the transaction carries a memo");
  const bounds = tx.timeBounds;
  const maxTime = bounds ? Number(bounds.maxTime) : 0;
  if (!bounds || maxTime === 0 || maxTime > nowS + cfg.maxValiditySec) refuse("bad_request", "the transaction stays valid too long");
  if (maxTime <= nowS) refuse("expired", "the transaction has expired");
  if (!signedBy(tx, req.user)) refuse("unsigned", "the user's signature is missing");
  // The sponsor's own operations are those its shapes allow, nowhere else.
  const ops = tx.operations;
  const requestCap = BigInt(req.maxFee);
  const cap = requestCap < cfg.maxFee[req.kind] ? requestCap : cfg.maxFee[req.kind];
  const stepHash = tx.hash().toString("hex");

  if (req.kind === "activate") {
    if (tx.source !== sponsor) refuse("not_a_setup", "a setup is the sponsor's own transaction");
    if (ops.length !== 4) refuse("not_a_setup", "a setup has four operations");
    checkBegin(ops[0], tx, sponsor, req.user);
    const create = ops[1];
    if (create.type !== "createAccount" || sourceOf(create, tx) !== sponsor) refuse("not_a_setup", "the setup doesn't create the account");
    const c = create as Operation.CreateAccount;
    if (c.destination !== req.user) refuse("not_a_setup", "the setup creates another account");
    if (Number(c.startingBalance) !== 0) refuse("not_a_setup", "the setup funds the account with XLM");
    checkSetupChangeTrust(ops[2], tx, req.user, cfg);
    checkEnd(ops[3], tx, req.user);
    const fee = BigInt(tx.fee);
    if (fee > cap) refuse("fee_too_high", "the setup declares more than its cap");
    return { kind: req.kind, user: req.user, tx, stepHash, rate: 0n, fee, reserves: 3n * cfg.baseReserve };
  }

  // The user's own transaction, its fee 0 for the sponsor's fee-bump.
  if (tx.source !== req.user) refuse("bad_request", "the transaction isn't the user's");
  if (tx.fee !== "0") refuse("bad_request", "the user's transaction declares a fee of its own");
  let reserves = 0n;
  if (req.kind === "setup_trustline") {
    if (ops.length !== 3) refuse("not_a_setup", "a setup trustline has three operations");
    checkBegin(ops[0], tx, sponsor, req.user);
    checkSetupChangeTrust(ops[1], tx, req.user, cfg);
    checkEnd(ops[2], tx, req.user);
    reserves = cfg.baseReserve;
  } else {
    if (ops.length !== 1) refuse("not_a_starter", "a starter swap has one operation");
    checkStarterOp(ops[0], tx, req.user, sponsor, cfg);
  }
  const bid = BigInt(req.feeRate ?? "0");
  const rate = bid > BigInt(BASE_FEE) ? bid : BigInt(BASE_FEE);
  const soroban = tx.toEnvelope().v1().tx().ext();
  const resourceFee = soroban.switch() === 1 ? BigInt(soroban.sorobanData().resourceFee().toString()) : 0n;
  const fee = rate * BigInt(ops.length + 1) + resourceFee;
  if (fee > cap) refuse("fee_too_high", "the fee-bump would declare more than its cap");
  return { kind: req.kind, user: req.user, tx, stepHash, rate, fee, reserves };
}

/** Signs what checkRequest passed: the setup itself, or the setup trustline (the sponsor's sponsoring operation) and the
 *  fee-bump that carries it, or the starter swap's fee-bump. Answers the envelope to send, base64 XDR. */
export function sign(c: Checked, cfg: SignerConfig): string {
  if (c.kind === "activate") {
    c.tx.sign(cfg.key);
    return c.tx.toEnvelope().toXDR("base64");
  }
  if (c.kind === "setup_trustline") c.tx.sign(cfg.key);
  const fb = TransactionBuilder.buildFeeBumpTransaction(cfg.key, c.rate.toString(), c.tx, cfg.passphrase);
  if (BigInt(fb.fee) !== c.fee) throw new Refusal("fee_mismatch", `the fee-bump declares ${fb.fee}, not ${c.fee}`, 500);
  fb.sign(cfg.key);
  return fb.toEnvelope().toXDR("base64");
}
