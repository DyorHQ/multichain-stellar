// Tests for soroswap-check.ts with the API answered in memory: it prints the contract the built transaction calls, its
// function and arguments and what the user would authorize, with each contract's pinned role; it never prints the key,
// and it refuses to run without --from or a key.
import { assert, assertEquals } from "jsr:@std/assert@1";
import { Buffer } from "node:buffer";
import { Account, Address, Keypair, nativeToScVal, Operation, StrKey, TransactionBuilder, xdr } from "@stellar/stellar-sdk";

Deno.env.set("LITE_NETWORK", "testnet");
const { main, render, baseUnits } = await import("./soroswap-check.ts");
const { replaceSoroswapFetch } = await import("../supabase/functions/_shared/soroswap.ts");
const { TESTNET } = await import("../supabase/functions/_shared/networks.ts");

const KEY = "soroswap-check-test-".repeat(2);
const user = Keypair.fromRawEd25519Seed(Buffer.alloc(32, 71)).publicKey();
const AGG = StrKey.encodeContract(Buffer.alloc(32, 0x44));
const XLM = TESTNET.assets.find((a) => a.id === "XLM")!.contract;
const USDC = TESTNET.assets.find((a) => a.id === "USDC")!.contract;

function built(): string {
  const args = [
    new Address(XLM).toScVal(),
    new Address(USDC).toScVal(),
    nativeToScVal(10_000_000n, { type: "i128" }),
    nativeToScVal(2_475_000n, { type: "i128" }),
    xdr.ScVal.scvVec([]),
    new Address(user).toScVal(),
    nativeToScVal(1_800_000_000n, { type: "u64" }),
  ];
  const call = new xdr.InvokeContractArgs({ contractAddress: new Address(AGG).toScAddress(), functionName: "swap_exact_tokens_for_tokens", args });
  const op = Operation.invokeHostFunction({
    func: xdr.HostFunction.hostFunctionTypeInvokeContract(call),
    auth: [
      new xdr.SorobanAuthorizationEntry({
        credentials: xdr.SorobanCredentials.sorobanCredentialsSourceAccount(),
        rootInvocation: new xdr.SorobanAuthorizedInvocation({ function: xdr.SorobanAuthorizedFunction.sorobanAuthorizedFunctionTypeContractFn(call), subInvocations: [] }),
      }),
    ],
  });
  return new TransactionBuilder(new Account(user, "1"), { fee: "100", networkPassphrase: TESTNET.passphrase, timebounds: { minTime: 0, maxTime: 1_800_000_300 } })
    .addOperation(op).build().toEnvelope().toXDR("base64");
}

function api(): void {
  replaceSoroswapFetch(((url: string | URL | Request) => {
    const u = String(url);
    const body = u.includes("/quote/build") ? { xdr: built() } : { amountIn: "10000000", amountOut: "2500000", otherAmountThreshold: "2475000", platform: "aggregator" };
    return Promise.resolve(new Response(JSON.stringify(body), { status: 200 }));
  }) as typeof fetch);
}

Deno.test("it prints what the built transaction calls, and never the key", async () => {
  Deno.env.set("SOROSWAP_API_KEY", KEY);
  api();
  const out: string[] = [];
  const code = await main(["--from", user, "--amount", "1"], (l) => out.push(l));
  const text = out.join("\n");
  assertEquals(code, 0, text);
  assert(!text.includes(KEY), "the key was printed");
  assert(out.includes(`calls ${AGG} (not pinned)`), text);
  assert(out.includes("function swap_exact_tokens_for_tokens"), text);
  assert(out.includes(`  arg 2: i128 10000000`), text);
  assert(out.includes(`  arg 5: ${user}`), text);
  assert(out.includes("authorizes (sorobanCredentialsSourceAccount):"), text);
  assert(out.includes("Nothing was signed or sent. This output holds no secret."), text);
  replaceSoroswapFetch(null);
  Deno.env.delete("SOROSWAP_API_KEY");
});

Deno.test("it needs --from and a key, and reads amounts as whole units", async () => {
  const out: string[] = [];
  assertEquals(await main([], (l) => out.push(l)), 2);
  Deno.env.delete("SOROSWAP_API_KEY");
  assertEquals(await main(["--from", user], (l) => out.push(l)), 2);
  assertEquals(out.at(-1), "SOROSWAP_API_KEY is not set in this shell (see the comment at the top of this script)");
  assertEquals([baseUnits("1"), baseUnits("0.5"), baseUnits("0"), baseUnits("1.12345678"), baseUnits("x")], [10_000_000n, 5_000_000n, null, null, null]);
  assertEquals(render(nativeToScVal(-5n, { type: "i128" })), "i128 -5");
});
