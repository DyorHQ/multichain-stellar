// The end-to-end phase that makes a coin (backend/tests/e2e/phases/launch.ts) runs on the testnet-qa deployment only
// (docs/DESIGN-stellar-parity.md §6.16, qa_only.ts): on a stack of the live deployment, the one every phone's board
// reads, it is skipped before it asks anything of the stack or the network.
import { Keypair } from "@stellar/stellar-sdk";
import { assertEquals } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { notOnTestnetQa } = await import("../e2e/phases/qa_only.ts");
const { default: launch } = await import("../e2e/phases/launch.ts");

/** The live testnet deployment's v1 contracts, as its /v1/config names them (2026-10-19). */
const LIVE = {
  deployment: { id: "testnet", launchpad: "CDZD53SNMXM4H7GUHHCCMCCS3W3VRNSG63NXB4OPVK7OELYYIGKC5I6I" },
  contracts: { launchpad: "CDZD53SNMXM4H7GUHHCCMCCS3W3VRNSG63NXB4OPVK7OELYYIGKC5I6I" },
};

/** A phase's E2E on a stack whose /v1/config is `config`: every request it would make, to the API or the network, is
 *  counted and refused. */
function stack(config: unknown) {
  const asked: string[] = [];
  const refuse = (what: string) => {
    asked.push(what);
    return Promise.reject(new Error(`asked ${what}`));
  };
  const fetch = globalThis.fetch;
  globalThis.fetch = ((input: string | URL | Request) => refuse(String(input instanceof Request ? input.url : input))) as typeof fetch;
  const t = {
    API: "http://127.0.0.1:1/lite",
    db: (() => refuse("the database")) as any,
    user: Keypair.random(),
    ONE: 10_000_000n,
    token: "",
    config,
    api: (method: string, path: string) => refuse(`${method} ${path}`),
    runPlan: () => refuse("a plan"),
    indexer: () => refuse("the indexer"),
    bal: () => 0n,
  };
  return { t: t as any, asked, restore: () => void (globalThis.fetch = fetch) };
}

Deno.test("on the live deployment, the launch phase is skipped before it asks anything", async () => {
  for (const [name, phase] of [["launch", launch]] as const) {
    const { t, asked, restore } = stack(LIVE);
    try {
      assertEquals(await phase(t), null, name);
      assertEquals(asked, [], `${name} asked nothing`);
    } finally {
      restore();
    }
  }
});

Deno.test("only testnet-qa, with the contract the phase uses, runs them", () => {
  assertEquals(notOnTestnetQa(LIVE, LIVE.deployment.launchpad, "test coins"),
    "not on testnet: test coins are made on testnet-qa only, never on the live contracts every phone reads");
  assertEquals(notOnTestnetQa({ deployment: null }, "C", "test coins"),
    "not on this network: test coins are made on testnet-qa only, never on the live contracts every phone reads");
  assertEquals(notOnTestnetQa({ deployment: { id: "testnet-qa" } }, null, "test coins"), "testnet-qa has no contract for test coins here");
  assertEquals(notOnTestnetQa({ deployment: { id: "testnet-qa" } }, "CQA", "test coins"), null);
});
