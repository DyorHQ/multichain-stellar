// A Disperse for tests on testnet-qa, before the contract's review: deployed from contracts/dist with a throwaway key
// of its own, funded by Friendbot, and recorded in deployments/testnet-qa-v2.json (contracts.disperse,
// wasmHashes.disperse), which a local stack started with --deployment testnet-qa serves.
//
//   deno run -A --config backend/supabase/functions/deno.json backend/tests/e2e/deploy-disperse-qa.ts [--generation n]
//
// The key is generated into testnet-qa-disperse.env in the secrets directory (mode 600) on the first run and never
// printed; a later run reuses it and finds the contract where it left it. The contract has no admin and no state, so
// the key controls nothing once the contract exists. The owner's deployments go through deploy-contracts-v2.ts
// --disperse and its reviewed-hash list instead; this script refuses any deployment but testnet-qa.
import { Keypair } from "@stellar/stellar-sdk";
import { TESTNET } from "../../supabase/functions/_shared/networks.ts";
import { deployDisperse, planDisperse, recordDisperse, smokeDisperse } from "../../scripts/lib/disperse-deploy.ts";
import { redact, repoRoot, secretFromEnvFile, secretsDir, writeSecretFile } from "../../scripts/lib/owner-files.ts";
import { testnetChain } from "../../scripts/lib/preflight-v2.ts";
import { extendTtl } from "../../scripts/lib/ttl-extend.ts";

const DEPLOYMENT = "testnet-qa";
const KEY_FILE = "testnet-qa-disperse.env";
const KEY_NAME = "DISPERSE_DEPLOYER_SECRET";
/** Past testnet's next reset. */
const TTL_DAYS = 45;

const out = (line: string) => console.log(redact(line));

async function main(args: string[]): Promise<number> {
  let generation = 1;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--generation" && /^[1-9]\d{0,5}$/.test(args[i + 1] ?? "")) generation = Number(args[++i]);
    else throw new Error("usage: deploy-disperse-qa.ts [--generation n]");
  }
  const root = repoRoot();
  const keyPath = `${secretsDir()}/${KEY_FILE}`;
  let key = await secretFromEnvFile(keyPath, KEY_NAME);
  if (!key) {
    key = Keypair.random();
    await writeSecretFile(keyPath, `# A throwaway testnet key: deploys testnet-qa's Disperse (backend/tests/e2e/deploy-disperse-qa.ts).\n${KEY_NAME}=${key.secret()}\n`);
    out(`generated a throwaway deploy key into ${keyPath} (mode 600)`);
  }
  const chain = testnetChain({ rpcUrl: Deno.env.get("STELLAR_RPC_URL")?.trim() || TESTNET.rpcUrl, horizonUrl: TESTNET.horizonUrl, friendbotUrl: TESTNET.friendbotUrl! });
  if (!(await chain.account(key.publicKey()))) {
    await chain.friendbot(key.publicKey());
    for (let i = 0; i < 20 && !(await chain.account(key.publicKey())); i++) await new Promise((r) => setTimeout(r, 1_000));
    out(`funded the deployer ${key.publicKey()} with Friendbot`);
  }
  const plan = await planDisperse(root, DEPLOYMENT, generation, key.publicKey(), TESTNET.passphrase);
  out(`disperse: ${plan.id}\n  deployer ${plan.deployer}\n  salt     ${plan.salt}\n  WASM     ${plan.wasmHash}`);
  const sent = await deployDisperse(chain, key, plan, (l) => out(`  ${l}`));
  const kept = await extendTtl(chain, key, [plan.id], [plan.wasmHash], TTL_DAYS, TTL_DAYS, (l) => out(`  ${l}`), () => "dyor_disperse.wasm");
  const xlm = TESTNET.assets.find((a) => a.id === "XLM")!.contract;
  await smokeDisperse(chain, key, plan.id, xlm, (l) => out(`  ${l}`));
  const file = `${root}backend/supabase/functions/_shared/deployments/${DEPLOYMENT}-v2.json`;
  const before = await Deno.readTextFile(file);
  const after = recordDisperse(before, plan);
  if (after !== before) await Deno.writeTextFile(file, after);
  out(`${after === before ? "already recorded in" : "recorded in"} ${file}`);
  out(`fees: deploy ${(Number(sent.fee) / 1e7).toFixed(4)} XLM, TTL ${(Number(kept.fee) / 1e7).toFixed(4)} XLM`);
  return 0;
}

if (import.meta.main) {
  try {
    Deno.exit(await main(Deno.args));
  } catch (e) {
    console.error(`deploy-disperse-qa: ${redact((e as Error).message)}`);
    Deno.exit(1);
  }
}
