// The indexer's sponsor watch (lite-indexer/jobs/sponsor_watch.ts): on mainnet, or where LITE_SPONSOR_WATCH=on, it
// alerts on a low hot float, a day's spend near the ceiling, a run of failed or released sponsorships, and any change
// to the signers or thresholds of the hot account or the vault; each alert is sent once while it holds, and never with
// a secret in it.
import { Keypair } from "@stellar/stellar-sdk";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, setTestEnv, SPONSOR } from "../fixtures/routes/harness.ts";

setTestEnv();
const VAULT = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(51) as never).publicKey();
const OWNER_A = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(52) as never).publicKey();
const OWNER_B = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(53) as never).publicKey();
const WEBHOOK = "https://alerts.example/hook";
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { alertsFor, sponsorWatch } = await import("../../supabase/functions/lite-indexer/jobs/sponsor_watch.ts");
type Watch = Exclude<Awaited<ReturnType<typeof sponsorWatch>>, { skipped: string }>;

interface Horizon {
  xlm: string;
  signers: { key: string; weight: number }[];
  thresholds: [number, number, number];
}
let accounts: Record<string, Horizon | "missing" | "down"> = {};
let webhookStatus = 200;
const posted: { url: string; body: { text: string; content: string } }[] = [];

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (req.url === WEBHOOK) {
    posted.push({ url: req.url, body: await req.json() });
    return new Response("ok", { status: webhookStatus });
  }
  if (url.host !== "horizon-testnet.stellar.org" || !url.pathname.startsWith("/accounts/")) return new Response("offline", { status: 503 });
  const id = url.pathname.split("/")[2];
  const a = accounts[id] ?? "missing";
  if (a === "missing") return Response.json({ title: "Resource Missing", status: 404 }, { status: 404 });
  if (a === "down") return Response.json({ title: "Internal Server Error", status: 500 }, { status: 500 });
  return Response.json({
    id,
    account_id: id,
    sequence: "1",
    subentry_count: 0,
    thresholds: { low_threshold: a.thresholds[0], med_threshold: a.thresholds[1], high_threshold: a.thresholds[2] },
    signers: a.signers.map((s) => ({ ...s, type: "ed25519_public_key" })),
    balances: [{ balance: a.xlm, buying_liabilities: "0.0000000", selling_liabilities: "0.0000000", asset_type: "native" }],
  });
}) as typeof fetch;

let lastResult: unknown = null;
let today = { spent: "0", refused: 0 };
replaceSql(fakeSql((q) => {
  if (q === "select to_regclass(?) is not null as present") return [{ present: true }];
  if (q.startsWith("select result from lite.job_runs where job = 'sponsor_watch' and ok")) return lastResult ? [{ result: lastResult }] : [];
  if (q.startsWith("select coalesce(sum(coalesce(fee_charged, fee_reserved) + reserves)")) return [today];
  throw new Error(`unexpected query: ${q}`);
}));

const hotKeys = () => ({ xlm: "800.0000000", signers: [{ key: SPONSOR.publicKey(), weight: 1 }], thresholds: [0, 0, 0] as [number, number, number] });
const vaultKeys = () => ({
  xlm: "50000.0000000",
  signers: [{ key: VAULT, weight: 0 }, { key: OWNER_A, weight: 1 }, { key: OWNER_B, weight: 1 }],
  thresholds: [2, 2, 2] as [number, number, number],
});

/** Runs the watch with these variables set (undefined: unset), console.warn captured. */
async function run(vars: Record<string, string | undefined>): Promise<{ out: Awaited<ReturnType<typeof sponsorWatch>>; warnings: string[] }> {
  const all: Record<string, string | undefined> = { LITE_SPONSOR_WATCH: "on", LITE_ALERT_WEBHOOK: WEBHOOK, LITE_SPONSOR_VAULT: VAULT, ...vars };
  const before = Object.fromEntries(Object.keys(all).map((k) => [k, Deno.env.get(k)]));
  const warnings: string[] = [];
  const warn = console.warn;
  console.warn = (...args: unknown[]) => warnings.push(args.join(" "));
  try {
    for (const [k, v] of Object.entries(all)) v === undefined ? Deno.env.delete(k) : Deno.env.set(k, v);
    const out = await sponsorWatch();
    return { out, warnings };
  } finally {
    console.warn = warn;
    for (const [k, v] of Object.entries(before)) v === undefined ? Deno.env.delete(k) : Deno.env.set(k, v);
  }
}

function reset() {
  accounts = { [SPONSOR.publicKey()]: hotKeys(), [VAULT]: vaultKeys() };
  lastResult = null;
  today = { spent: "0", refused: 0 };
  webhookStatus = 200;
  posted.length = 0;
}

Deno.test("off on testnet unless LITE_SPONSOR_WATCH=on", async () => {
  reset();
  assertEquals((await run({ LITE_SPONSOR_WATCH: undefined })).out, { skipped: "LITE_SPONSOR_WATCH=off" });
  assertEquals(posted.length, 0);
});

Deno.test("all well: the accounts are read and recorded, nothing is sent", async () => {
  reset();
  const { out, warnings } = await run({});
  const w = out as Watch;
  assertEquals(w.alerts, []);
  assertEquals(w.sent, 0);
  assertEquals(w.hot, { address: SPONSOR.publicKey(), keys: { thresholds: [0, 0, 0], signers: [`${SPONSOR.publicKey()}:1`] }, xlm: "800.0000000" });
  assertEquals(w.vault?.keys?.signers, [`${OWNER_A}:1`, `${OWNER_B}:1`, `${VAULT}:0`].sort());
  assertEquals(w.ceiling, "5000");
  assertEquals(warnings, []);
  assertEquals(posted.length, 0);
});

Deno.test("each alert is sent once while it holds, and again once it clears and comes back", async () => {
  reset();
  accounts[SPONSOR.publicKey()] = { ...hotKeys(), xlm: "40.5000000" };
  today = { spent: String(4_100n * 10_000_000n), refused: 25 };
  const first = await run({});
  const w1 = first.out as Watch;
  assertEquals(w1.alerts.map((a) => a.key), ["float", "spend", "refusals"]);
  assertEquals(w1.sent, 3);
  assertEquals(posted.length, 1);
  const text = posted[0].body.text;
  assertEquals(posted[0].body.content, text);
  assert(text.startsWith("DyorHQ sponsor (testnet):\n"));
  assert(text.includes(`${SPONSOR.publicKey()} holds 40.5000000 XLM, under 100 XLM`));
  assert(text.includes("4100 of the 5000 XLM daily ceiling"));
  assert(text.includes("25 sponsorships failed or were released in the last hour"));
  assertEquals(first.warnings.length, 3);
  assert(!text.includes(SPONSOR.secret()) && !text.includes(WEBHOOK));

  // Still low, still near the ceiling: logged, not sent again.
  lastResult = JSON.parse(JSON.stringify(w1));
  today = { spent: String(4_200n * 10_000_000n), refused: 3 };
  const second = (await run({})).out as Watch;
  assertEquals(second.alerts.map((a) => a.key), ["float", "spend"]);
  assertEquals(second.sent, 0);
  assertEquals(posted.length, 1);

  // Topped up, then low again: sent again.
  lastResult = JSON.parse(JSON.stringify(second));
  accounts[SPONSOR.publicKey()] = hotKeys();
  const third = (await run({})).out as Watch;
  assertEquals(third.alerts.map((a) => a.key), ["spend"]);
  lastResult = JSON.parse(JSON.stringify(third));
  accounts[SPONSOR.publicKey()] = { ...hotKeys(), xlm: "1.0000000" };
  const fourth = (await run({})).out as Watch;
  assertEquals(fourth.sent, 1);
  assertEquals(posted.length, 2);
  assert(posted[1].body.text.includes("holds 1.0000000 XLM"));
});

Deno.test("a change to the hot account's or the vault's signers or thresholds is alerted", async () => {
  reset();
  lastResult = JSON.parse(JSON.stringify((await run({})).out));
  accounts[VAULT] = { ...vaultKeys(), signers: [...vaultKeys().signers, { key: SPONSOR.publicKey(), weight: 2 }] };
  accounts[SPONSOR.publicKey()] = { ...hotKeys(), thresholds: [1, 1, 1] };
  const w = (await run({})).out as Watch;
  assertEquals(w.alerts.length, 2);
  assert(w.alerts[0].text.startsWith(`The sponsor's hot account ${SPONSOR.publicKey()} changed: was thresholds 0/0/0`));
  assert(w.alerts[0].text.includes("now thresholds 1/1/1"));
  assert(w.alerts[1].text.startsWith(`The sponsor's vault ${VAULT} changed`));
  assert(w.alerts[1].text.includes(`${SPONSOR.publicKey()}:2`));
  assertEquals(posted.length, 1);
  // The next run compares with what this one read: no change, no alert.
  lastResult = JSON.parse(JSON.stringify(w));
  assertEquals(((await run({})).out as Watch).alerts, []);
  // A vault address that changed in the settings isn't a change of keys.
  lastResult = { ...JSON.parse(JSON.stringify(w)), vault: { address: OWNER_A, keys: null, xlm: null } };
  assertEquals(((await run({})).out as Watch).alerts, []);
});

Deno.test("a hot account the network doesn't know is alerted; one Horizon can't read fails the run", async () => {
  reset();
  delete accounts[SPONSOR.publicKey()];
  const w = (await run({})).out as Watch;
  assertEquals(w.alerts.map((a) => a.key), ["float"]);
  assert(w.alerts[0].text.includes("doesn't exist on the network"));
  accounts[SPONSOR.publicKey()] = "down";
  let failed: unknown = null;
  try {
    await run({});
  } catch (err) {
    failed = err;
  }
  assert(failed instanceof Error && failed.message.startsWith(`couldn't read ${SPONSOR.publicKey()}`));
});

Deno.test("a new alert the webhook didn't take is sent again next run; without a webhook, alerts are logged", async () => {
  reset();
  today = { spent: "0", refused: 99 };
  webhookStatus = 500;
  const { out, warnings } = await run({});
  const w = out as Watch;
  assertEquals([w.sent, w.alerts], [0, []]);
  assert(warnings.some((l) => l === "sponsor_watch: the alert webhook answered 500"));
  assert(warnings.every((l) => !l.includes(WEBHOOK)));
  lastResult = JSON.parse(JSON.stringify(w));
  webhookStatus = 200;
  assertEquals(((await run({})).out as Watch).sent, 1);

  reset();
  today = { spent: "0", refused: 99 };
  const quiet = await run({ LITE_ALERT_WEBHOOK: undefined });
  assertEquals((quiet.out as Watch).alerts.map((a) => a.key), ["refusals"]);
  assertEquals(posted.length, 0);
  assert(quiet.warnings.some((l) => l.includes("99 sponsorships failed or were released")));
});

Deno.test("alertsFor: the thresholds are inclusive where they should be", () => {
  const hot = { address: SPONSOR.publicKey(), keys: { thresholds: [0, 0, 0] as [number, number, number], signers: [] }, xlm: "100.0000000" };
  const limits = { minXlm: 100, refusalAlert: 20 };
  assertEquals(alertsFor({ hot, vault: null, spent: 799n, ceiling: 1000n, refusedLastHour: 19 }, null, limits), []);
  assertEquals(
    alertsFor({ hot: { ...hot, xlm: "99.9999999" }, vault: null, spent: 800n, ceiling: 1000n, refusedLastHour: 20 }, null, limits).map((a) => a.key),
    ["float", "spend", "refusals"],
  );
  assertEquals(alertsFor({ hot, vault: null, spent: 10n, ceiling: 0n, refusedLastHour: 0 }, null, limits), []);
});
