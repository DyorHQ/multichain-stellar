// Deploying Disperse (docs/DESIGN-stellar-native.md §3.2). The contract has no constructor, no admin and no state, so a
// deploy is: upload the WASM, create the contract at its planned id, read it back, keep it alive, and write its id and
// WASM hash into the deployment's file (contracts.disperse, wasmHashes.disperse), which the functions serve and
// gen-pinned.ts pins the app to.
//
// Its id is planned like the v2 singletons' (lib/contract-ids.ts): the deployer's address and the salt
// sha256("dyorhq/v2/<deployment>/g<generation>/disperse"). A re-run finds the contract there and skips what is done.
import { Buffer } from "node:buffer";
import { Address, Keypair, nativeToScVal, scValToNative, xdr } from "@stellar/stellar-sdk";
import { contractIdFor, saltFor, saltLabel } from "./contract-ids.ts";
import { type Chain, type ChainReader, createContract, invoke, uploadWasm } from "./preflight-v2.ts";
import { sha256Hex } from "./reviewed-hashes.ts";

export const DISPERSE_NAME = "disperse";
export const DISPERSE_WASM = "contracts/dist/dyor_disperse.wasm";

export interface DispersePlan {
  deployment: string;
  generation: number;
  deployer: string;
  salt: string;
  id: string;
  wasmHash: string;
  wasm: Uint8Array;
}

/** What a deploy would do: the WASM in contracts/dist under `root`, and the id `deployer` creates it at. */
export async function planDisperse(root: string, deployment: string, generation: number, deployer: string, passphrase: string): Promise<DispersePlan> {
  const wasm = await Deno.readFile(`${root}${DISPERSE_WASM}`);
  return {
    deployment,
    generation,
    deployer,
    salt: saltLabel(deployment, generation, DISPERSE_NAME),
    id: contractIdFor(deployer, saltFor(deployment, generation, DISPERSE_NAME), passphrase),
    wasmHash: await sha256Hex(wasm),
    wasm,
  };
}

/** Whether the planned contract is there already: absent, deployed from the planned WASM, or something else (a
 *  conflict: nothing is sent). */
export async function disperseOnChain(chain: ChainReader, plan: DispersePlan): Promise<"absent" | "deployed" | "conflict"> {
  const hash = await chain.contractWasmHash(plan.id);
  return hash === null ? "absent" : hash === plan.wasmHash ? "deployed" : "conflict";
}

/** Uploads the WASM and creates the contract, each unless it is there already, then reads the instance back. Answers
 *  what it sent. */
export async function deployDisperse(chain: Chain, key: Keypair, plan: DispersePlan, log: (line: string) => void): Promise<{ created: boolean; fee: bigint }> {
  if (key.publicKey() !== plan.deployer) throw new Error("the deploy key isn't the planned deployer");
  const state = await disperseOnChain(chain, plan);
  if (state === "conflict") throw new Error(`${plan.id} runs another WASM than ${plan.wasmHash}: nothing was sent (use a new --generation)`);
  let fee = 0n;
  if (state === "absent") {
    const up = await uploadWasm(chain, key, plan.wasm, plan.wasmHash);
    if (up) fee += up.feeCharged;
    log(up ? `uploaded dyor_disperse.wasm: ${up.hash}` : "dyor_disperse.wasm is uploaded already");
    const made = await createContract(chain, key, plan.wasmHash, saltFor(plan.deployment, plan.generation, DISPERSE_NAME), [], plan.id);
    fee += made.feeCharged;
    log(`created disperse at ${plan.id}: ${made.hash}`);
  } else {
    log(`disperse is at ${plan.id} already`);
  }
  const back = await chain.contractWasmHash(plan.id);
  if (back !== plan.wasmHash) throw new Error(`read back ${back} at ${plan.id}, expected ${plan.wasmHash}`);
  const storage = await chain.instanceStorage(plan.id);
  if (storage && storage.length) throw new Error(`${plan.id} holds ${storage.length} storage entries: Disperse keeps none`);
  return { created: state === "absent", fee };
}

/** A payout as the contract takes it. */
const payout = (to: string, amount: bigint) =>
  xdr.ScVal.scvMap([
    new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("amount"), val: nativeToScVal(amount, { type: "i128" }) }),
    new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("to"), val: new Address(to).toScVal() }),
  ]);

/** The smoke: `payer` pays 1 XLM to each of two new addresses through the contract in one transaction (which creates
 *  both accounts), and the call's total and both balances are read back. */
export async function smokeDisperse(chain: Chain, payer: Keypair, contract: string, xlm: string, log: (line: string) => void, newKey: () => Keypair = () => Keypair.random()): Promise<string> {
  const ONE = 10_000_000n;
  const to = [newKey().publicKey(), newKey().publicKey()];
  const out = await invoke(chain, payer, contract, "disperse", [
    new Address(payer.publicKey()).toScVal(),
    new Address(xlm).toScVal(),
    xdr.ScVal.scvVec(to.map((a) => payout(a, ONE))),
  ]);
  const total = out.returnValue ? BigInt(scValToNative(out.returnValue)) : null;
  if (total !== 2n * ONE) throw new Error(`the smoke's dispersal returned ${total}, expected ${2n * ONE}`);
  for (const a of to) {
    const got = (await chain.account(a))?.xlm ?? null;
    if (got !== ONE) throw new Error(`the smoke's recipient ${a} holds ${got}, expected ${ONE}`);
  }
  log(`smoke: paid 1 XLM to each of 2 new accounts in ${out.hash} (fee ${(Number(out.feeCharged) / 1e7).toFixed(4)} XLM)`);
  return out.hash;
}

/** The deployment file's text with Disperse recorded: contracts.disperse and wasmHashes.disperse, the rest as it was.
 *  Throws when the file isn't a v2 deployment record, or records another Disperse. */
export function recordDisperse(text: string, plan: Pick<DispersePlan, "id" | "wasmHash">): string {
  const file = JSON.parse(text) as { contracts?: Record<string, string>; wasmHashes?: Record<string, string> };
  if (!file.contracts || !file.wasmHashes) throw new Error("not a v2 deployment file: no contracts or wasmHashes");
  const there = file.contracts.disperse;
  if (there && there !== plan.id) throw new Error(`the file records Disperse at ${there}, not ${plan.id}: remove it first if this one replaces it`);
  file.contracts.disperse = plan.id;
  file.wasmHashes.disperse = plan.wasmHash;
  return JSON.stringify(file, null, 2) + "\n";
}

