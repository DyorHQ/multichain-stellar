// Proves on testnet what DyorHQ's fee sponsorship rests on (docs/DESIGN-stellar-native.md §2.3, §2.4), with throwaway
// keys made in this process and never printed:
//
//   deno run -A --config backend/supabase/functions/deno.json backend/scripts/prove-sponsored-fees.ts
//
//   1. An account created with 0 XLM inside a sponsored-reserves sandwich (its trustline sponsored too) exists.
//   2. A classic payment from it whose own fee is 0 succeeds inside a fee-bump, and is refused without one.
//   3. A contract call from it succeeds inside a fee-bump when its own fee is exactly its resource fee (an inclusion
//      bid of 0), is refused without one, and what the network answers when its own fee is 0.
//   4. The account still holds 0 XLM afterwards: the fee-bump's source paid everything, refunds included.
//
// It prints each transaction's hash and outcome and exits 1 when a step the design relies on fails. Testnet only.
import {
  Account,
  Address,
  Asset,
  Contract,
  FeeBumpTransaction,
  Horizon,
  Keypair,
  nativeToScVal,
  Operation,
  rpc,
  Transaction,
  TransactionBuilder,
  xdr,
} from "@stellar/stellar-sdk";
import { TESTNET } from "../supabase/functions/_shared/networks.ts";

const net = TESTNET;
const server = new rpc.Server(net.rpcUrl);
const horizon = new Horizon.Server(net.horizonUrl);
const BASE = 100n;

interface Outcome {
  hash: string;
  status: string;
  feeCharged?: string;
  code?: string;
}

function codeOf(result: xdr.TransactionResult | undefined): string | undefined {
  if (!result) return undefined;
  const r = result.result();
  const name = r.switch().name;
  if (name === "txFeeBumpInnerFailed" || name === "txFeeBumpInnerSuccess") {
    return `${name}/${r.innerResultPair().result().result().switch().name}`;
  }
  return name;
}

/** Sends `tx` and waits for it: its hash, how it settled (or the refusal's code), and the fee charged. */
async function send(tx: Transaction | FeeBumpTransaction): Promise<Outcome> {
  const hash = tx.hash().toString("hex");
  const res = await server.sendTransaction(tx);
  if (res.status === "ERROR") return { hash, status: "REFUSED", code: codeOf(res.errorResult) };
  if (res.status === "TRY_AGAIN_LATER") return { hash, status: "TRY_AGAIN_LATER" };
  for (let i = 0; i < 40; i++) {
    const got = await server.getTransaction(hash);
    if (got.status !== rpc.Api.GetTransactionStatus.NOT_FOUND) {
      const result = (got as { resultXdr?: xdr.TransactionResult }).resultXdr;
      return { hash, status: got.status, feeCharged: result?.feeCharged().toString(), code: codeOf(result) };
    }
    await new Promise((r) => setTimeout(r, 1_500));
  }
  return { hash, status: "TIMEOUT" };
}

/** `tx` with its fee field set to exactly `fee` stroops (the SDK's builder always adds the resource fee). */
function withFee(tx: Transaction, fee: bigint): Transaction {
  const envelope = tx.toEnvelope();
  envelope.v1().tx().fee(Number(fee));
  envelope.v1().signatures([]);
  return new Transaction(envelope, net.passphrase);
}

/** The sponsor's fee-bump of `inner`: `rate` per operation (one more than the inner's) plus `resourceFee`. */
function bump(sponsor: Keypair, inner: Transaction, resourceFee: bigint): FeeBumpTransaction {
  const envelope = inner.toEnvelope();
  const fee = BASE * BigInt(inner.operations.length + 1) + resourceFee;
  const fb = new xdr.FeeBumpTransaction({
    feeSource: xdr.MuxedAccount.keyTypeEd25519(sponsor.rawPublicKey()),
    fee: xdr.Int64.fromString(fee.toString()),
    innerTx: xdr.FeeBumpTransactionInnerTx.envelopeTypeTx(envelope.v1()),
    ext: new xdr.FeeBumpTransactionExt(0),
  });
  const out = new FeeBumpTransaction(
    xdr.TransactionEnvelope.envelopeTypeTxFeeBump(new xdr.FeeBumpTransactionEnvelope({ tx: fb, signatures: [] })),
    net.passphrase,
  );
  out.sign(sponsor);
  return out;
}

async function nativeBalance(address: string): Promise<{ balance: string; sponsored: number }> {
  const a = await horizon.loadAccount(address);
  const line = (a.balances as { asset_type: string; balance: string }[]).find((b) => b.asset_type === "native");
  return { balance: line?.balance ?? "?", sponsored: (a as unknown as { num_sponsored?: number }).num_sponsored ?? 0 };
}

const failures: string[] = [];
function expect(label: string, ok: boolean, o: Outcome) {
  console.log(`${ok ? "ok  " : "FAIL"} ${label}: ${o.status}${o.code ? ` (${o.code})` : ""} ${o.hash}${o.feeCharged ? ` fee charged ${o.feeCharged}` : ""}`);
  if (!ok) failures.push(label);
}

const sponsor = Keypair.random();
const user = Keypair.random();
console.log(`sponsor (throwaway) ${sponsor.publicKey()}`);
console.log(`user    (throwaway) ${user.publicKey()}`);

const fb = await fetch(`${net.friendbotUrl}?addr=${encodeURIComponent(sponsor.publicKey())}`);
await fb.body?.cancel();
if (!fb.ok) throw new Error(`Friendbot answered ${fb.status}`);
let sponsorAcct: Account | null = null;
for (let i = 0; i < 20 && !sponsorAcct; i++) {
  sponsorAcct = await server.getAccount(sponsor.publicKey()).catch(() => null);
  if (!sponsorAcct) await new Promise((r) => setTimeout(r, 1_000));
}
if (!sponsorAcct) throw new Error("the sponsor's account didn't appear");

const asset = new Asset("PROOF", sponsor.publicKey());
const builder = (source: Account, fee = BASE.toString()) => new TransactionBuilder(source, { fee, networkPassphrase: net.passphrase }).setTimeout(120);

// 1. The sponsored account: 0 XLM, its two base reserves and its trustline paid by the sponsor. One signature each.
{
  const tx = builder(sponsorAcct)
    .addOperation(Operation.beginSponsoringFutureReserves({ sponsoredId: user.publicKey(), source: sponsor.publicKey() }))
    .addOperation(Operation.createAccount({ destination: user.publicKey(), startingBalance: "0", source: sponsor.publicKey() }))
    .addOperation(Operation.changeTrust({ asset, source: user.publicKey() }))
    .addOperation(Operation.endSponsoringFutureReserves({ source: user.publicKey() }))
    .build();
  tx.sign(sponsor, user);
  const o = await send(tx);
  expect("1  account created with 0 XLM (sponsored reserves)", o.status === "SUCCESS", o);
  const b = await nativeBalance(user.publicKey());
  console.log(`    balance ${b.balance} XLM, ${b.sponsored} sponsored reserves`);
  if (b.balance !== "0.0000000") failures.push("1 balance");
}

// Something to send: 100 PROOF from its issuer, and the asset's contract for the Soroban call.
{
  const tx = builder(await server.getAccount(sponsor.publicKey()))
    .addOperation(Operation.payment({ destination: user.publicKey(), asset, amount: "100" }))
    .build();
  tx.sign(sponsor);
  const o = await send(tx);
  expect("   (setup) 100 PROOF to the account", o.status === "SUCCESS", o);
}
{
  const draft = builder(await server.getAccount(sponsor.publicKey())).addOperation(Operation.createStellarAssetContract({ asset })).build();
  const tx = await server.prepareTransaction(draft);
  tx.sign(sponsor);
  const o = await send(tx);
  expect("   (setup) the asset's contract deployed", o.status === "SUCCESS", o);
}

// 2. A classic payment whose own fee is 0.
{
  const make = async () => {
    const tx = builder(await server.getAccount(user.publicKey()), "0")
      .addOperation(Operation.payment({ destination: sponsor.publicKey(), asset, amount: "1" }))
      .build();
    tx.sign(user);
    return tx;
  };
  const alone = await make();
  console.log(`    inner fee ${alone.fee}`);
  const refused = await send(alone);
  expect("2a classic, fee 0, sent as signed: refused", refused.status === "REFUSED", refused);
  const inner = await make();
  const o = await send(bump(sponsor, inner, 0n));
  expect("2b classic, fee 0, inside the sponsor's fee-bump", o.status === "SUCCESS", o);
}

// 3. A contract call (the asset contract's transfer, authorized by the source account).
const contract = new Contract(asset.contractId(net.passphrase));
const call = () =>
  contract.call("transfer", new Address(user.publicKey()).toScVal(), new Address(sponsor.publicKey()).toScVal(), nativeToScVal(10_000_000n, { type: "i128" }));
async function sorobanInner(): Promise<{ tx: Transaction; resourceFee: bigint }> {
  const draft = builder(await server.getAccount(user.publicKey())).addOperation(call()).build();
  const tx = await server.prepareTransaction(draft);
  const data = tx.toEnvelope().v1().tx().ext().sorobanData();
  return { tx, resourceFee: BigInt(data.resourceFee().toString()) };
}
let sorobanZeroAccepted = false;
{
  const { tx, resourceFee } = await sorobanInner();
  const inner = withFee(tx, 0n);
  inner.sign(user);
  console.log(`    inner fee ${inner.fee}, resource fee ${resourceFee}`);
  const o = await send(bump(sponsor, inner, resourceFee));
  sorobanZeroAccepted = o.status === "SUCCESS";
  console.log(`info 3a contract call, fee 0, inside a fee-bump: ${o.status}${o.code ? ` (${o.code})` : ""} ${o.hash}`);
}
{
  const first = await sorobanInner();
  const alone = withFee(first.tx, first.resourceFee);
  alone.sign(user);
  console.log(`    inner fee ${alone.fee} = resource fee ${first.resourceFee} (inclusion bid 0)`);
  const refused = await send(alone);
  expect("3b contract call, fee = resource fee, sent as signed: refused", refused.status === "REFUSED", refused);
  const { tx, resourceFee } = await sorobanInner();
  const inner = withFee(tx, resourceFee);
  inner.sign(user);
  const o = await send(bump(sponsor, inner, resourceFee));
  expect("3c contract call, fee = resource fee, inside the sponsor's fee-bump", o.status === "SUCCESS", o);
}

// 4. The account never paid.
{
  const b = await nativeBalance(user.publicKey());
  const ok = b.balance === "0.0000000";
  console.log(`${ok ? "ok  " : "FAIL"} 4  the account's balance afterwards: ${b.balance} XLM`);
  if (!ok) failures.push("4 balance");
}

console.log(`\nA contract call whose own fee is 0 is ${sorobanZeroAccepted ? "accepted" : "refused"} inside a fee-bump.`);
if (failures.length) {
  console.error(`FAILED: ${failures.join("; ")}`);
  Deno.exit(1);
}
console.log("Proved.");
