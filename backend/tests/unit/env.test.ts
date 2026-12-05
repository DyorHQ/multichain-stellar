// The functions' environment (docs/DESIGN-stellar-parity.md §6.14) and the network policy it selects (§4.2), the
// session settings included (§5.9, §6.18); then the indexer: when it may clear its tables, its run's order, budget
// and records (§6.1), and LITE_KEEPER (§6.17).
import { Keypair } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertThrows } from "jsr:@std/assert@1";
import { MAINNET_SPONSOR_ENV, setTestEnv, SIGNER_TOKEN, SPONSOR } from "../fixtures/routes/harness.ts";

setTestEnv();
const { checkEnv, databaseOnThisMachine, env, isLoopbackHost, PG_INT_MAX } = await import("../../supabase/functions/_shared/env.ts");
const { FEE_CLASSES, MAINNET, networkByName, TESTNET, withDeployment } = await import("../../supabase/functions/_shared/networks.ts");
const { DEPLOYMENTS } = await import("../../supabase/functions/_shared/deployments/index.ts");

const KEEPER = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(4) as any);

/** Runs `fn` with these variables set (undefined: unset), then puts every one back. */
function withEnv<T>(vars: Record<string, string | undefined>, fn: () => T): T {
  const before = Object.fromEntries(Object.keys(vars).map((k) => [k, Deno.env.get(k)]));
  const apply = (vs: Record<string, string | undefined>) => {
    for (const [k, v] of Object.entries(vs)) v === undefined ? Deno.env.delete(k) : Deno.env.set(k, v);
  };
  apply(vars);
  try {
    return fn();
  } finally {
    apply(before);
  }
}

// Secrets are compared with ===, never with assertEquals, so a failure prints no key.

Deno.test("testnet without KEEPER_SECRET: the sponsor pays protocol upkeep, with one warning", () => {
  const warn = console.warn;
  const warnings: string[] = [];
  console.warn = (...args: unknown[]) => void warnings.push(args.join(" "));
  try {
    withEnv({ LITE_NETWORK: "testnet", KEEPER_SECRET: undefined }, () => {
      for (let i = 0; i < 3; i++) assert(env.keeperSecret === SPONSOR.secret(), "the keeper is the sponsor");
    });
  } finally {
    console.warn = warn;
  }
  assertEquals(warnings.length, 1);
  assert(warnings[0].includes("KEEPER_SECRET is not set"));
});

Deno.test("testnet with KEEPER_SECRET: the keeper's own key", () => {
  withEnv({ LITE_NETWORK: "testnet", KEEPER_SECRET: KEEPER.secret() }, () => assert(env.keeperSecret === KEEPER.secret()));
});

Deno.test("testnet with KEEPER_SECRET set: never the sponsor's key in its place; the sponsor's own key there is warned about once", () => {
  const warn = console.warn;
  const warnings: string[] = [];
  console.warn = (...args: unknown[]) => void warnings.push(args.join(" "));
  try {
    withEnv({ LITE_NETWORK: "testnet", KEEPER_SECRET: KEEPER.secret() }, () => {
      for (let i = 0; i < 3; i++) assert(env.keeperSecret === KEEPER.secret(), "the keeper's own key");
    });
    assertEquals(warnings.length, 0);
    withEnv({ LITE_NETWORK: "testnet", KEEPER_SECRET: SPONSOR.secret() }, () => {
      for (let i = 0; i < 3; i++) assert(env.keeperSecret === SPONSOR.secret());
    });
  } finally {
    console.warn = warn;
  }
  assertEquals(warnings.length, 1);
  assert(warnings[0].includes("share one sequence number") && !warnings[0].includes(SPONSOR.secret()), "a warning that names no key");
});

Deno.test("the database is the lite_api role's LITE_DB_URL only: without it nothing connects, SUPABASE_DB_URL or not", () => {
  const lite = "postgresql://lite_api@127.0.0.1:55096/lite";
  withEnv({ LITE_DB_URL: undefined, SUPABASE_DB_URL: "postgresql://postgres@127.0.0.1:55096/postgres" }, () => {
    assertThrows(() => env.dbUrl, Error, "LITE_DB_URL is not set");
  });
  withEnv({ LITE_DB_URL: lite, SUPABASE_DB_URL: "postgresql://postgres@127.0.0.1:55096/postgres" }, () => assert(env.dbUrl === lite));
});

/** A made-up pooler URL off this machine, with a made-up password a refusal must never print. */
const HOSTED_DB = "postgresql://lite_api.abcdefghijklmnopqrst:PW0123456789@aws-0-eu-west-1.pooler.supabase.com:6543/postgres";

Deno.test("LITE_DB_URL: a database off this machine over TLS only; this machine's as its URL says; never echoed", () => {
  for (const suffix of ["", "?sslmode=require", "?sslmode=verify-full", "?sslmode=verify-ca", "?sslrootcert=system"]) {
    withEnv({ LITE_DB_URL: HOSTED_DB + suffix }, () => assert(env.dbUrl === HOSTED_DB + suffix, `accepted: ${suffix || "no sslmode"}`));
  }
  const offTls = [
    "?sslmode=disable",
    "?sslmode=allow",
    "?sslmode=prefer",
    "?sslmode=DISABLE",
    "?ssl=false",
    "?ssl=disable",
    "?sslmode=false",
    // postgres.js keeps the last of a repeated parameter.
    "?sslmode=require&sslmode=disable",
  ];
  for (const suffix of offTls) {
    withEnv({ LITE_DB_URL: HOSTED_DB + suffix }, () => {
      const e = assertThrows(() => env.dbUrl, Error, "LITE_DB_URL: a database off this machine is reached over TLS only");
      assert(!e.message.includes("PW0123456789") && !e.message.includes("pooler"), `the refusal names no part of the URL: ${suffix}`);
    });
  }
  for (
    const local of [
      "postgresql://lite_api@127.0.0.1:54329/lite?sslmode=disable",
      "postgres://lite_api@localhost:5432/lite",
      "postgres://lite_api@LOCALHOST:5432/lite?ssl=false",
      "postgresql://lite_api@[::1]:5432/lite?sslmode=prefer",
    ]
  ) {
    withEnv({ LITE_DB_URL: local }, () => assert(env.dbUrl === local, `this machine's database is taken as its URL says: ${local}`));
  }
  // Another scheme (it parses, and is refused for its scheme), and two that don't parse as URLs at all.
  for (const bad of ["mysql://lite_api:PW0123456789@db.example/x", "lite_api:PW0123456789@db.example/x", "postgres://lite_api:PW0123456789@[zz/lite"]) {
    withEnv({ LITE_DB_URL: bad }, () => {
      const e = assertThrows(() => env.dbUrl, Error, "LITE_DB_URL is not a postgres URL");
      assert(!e.message.includes("PW0123456789") && !e.message.includes("db.example"), `the refusal names no part of the URL: ${bad}`);
    });
  }
});

Deno.test("LITE_DB_URL: a URL whose hosts postgres.js reads differently from its hostname counts as off this machine", () => {
  // `new URL` reads localhost as the hostname of each of these. postgres.js reads its hosts from what follows the first
  // @, split on commas, and tries them in turn: db.example.com first in the first, the second in the second.
  const listed = "postgresql://lite_api:PW0123456789@db.example.com,x@localhost:6543/postgres";
  const fragment = "postgresql://lite_api:PW0123456789@localhost#,db.example.com:6543/postgres";
  withEnv({ LITE_DB_URL: `${listed}?sslmode=disable` }, () => {
    const e = assertThrows(() => env.dbUrl, Error, "LITE_DB_URL: a database off this machine is reached over TLS only");
    assert(!e.message.includes("PW0123456789") && !e.message.includes("db.example"), "the refusal names no part of the URL");
  });
  const offMachine = [
    listed,
    fragment,
    // An @ in the host text: postgres.js and `new URL` could split it differently, so it counts as off this machine.
    "postgresql://lite_api:PW0123456789@db.example.com@localhost:6543/postgres",
    // A host text that doesn't decode.
    "postgresql://lite_api@localhost#%zz/lite",
  ];
  for (const value of offMachine) {
    const url = new URL(value);
    assertEquals(url.hostname, "localhost");
    assert(!databaseOnThisMachine(value, url), `off this machine: ${value}`);
  }
  const onMachine = [
    "postgresql://lite_api@127.0.0.1:54329/lite",
    "postgres://lite_api:pw@LocalHost:5432/lite?sslmode=disable",
    "postgresql://lite_api@[::1]:5432/lite",
  ];
  for (const value of onMachine) assert(databaseOnThisMachine(value, new URL(value)), `this machine: ${value}`);
  assert(!databaseOnThisMachine(HOSTED_DB, new URL(HOSTED_DB)));
});

Deno.test("isLoopbackHost: 127.0.0.1, localhost and [::1] in any case are this machine; any other name, or none, isn't", () => {
  for (const host of ["127.0.0.1", "localhost", "LocalHost", "[::1]"]) assert(isLoopbackHost(host), host);
  for (const host of ["", "127.0.0.2", "127.1", "0.0.0.0", "localhost.example.com", "db.example.com", "127.0.0.1,db.example.com", "::1"]) {
    assert(!isLoopbackHost(host), host);
  }
});

/** A made-up provider key in an RPC URL, which a refusal must never print. */
const RPC_KEY = "KEY0123456789";

Deno.test("STELLAR_RPC_URL: https; http only for a testnet RPC on this machine; no user name or password off testnet; never echoed", () => {
  const taken = (network: string, url: string) =>
    withEnv({ LITE_NETWORK: network, STELLAR_RPC_URL: url }, () => assert(env.network.rpcUrl === url, `${network} takes it`));
  const refused = (network: string, url: string, why: string) =>
    withEnv({ LITE_NETWORK: network, STELLAR_RPC_URL: url }, () => {
      const e = assertThrows(() => env.network, Error, why);
      assert(e.message.startsWith("STELLAR_RPC_URL "), "the refusal names the variable");
      assert(!e.message.includes(RPC_KEY) && !e.message.includes("rpc.provider"), "the refusal names no part of the URL");
    });
  // Unset, the network's own.
  withEnv({ LITE_NETWORK: "testnet", STELLAR_RPC_URL: undefined }, () => assertEquals(env.network.rpcUrl, TESTNET.rpcUrl));
  // Testnet: any https URL, a key in its path or as a user name and password included; plain http to this machine.
  const testnetTaken = [
    `https://rpc.provider.example/v1/${RPC_KEY}`,
    `https://user:${RPC_KEY}@rpc.provider.example/`,
    "http://127.0.0.1:8000/rpc",
    "http://localhost:8000/soroban/rpc",
    "http://LocalHost:8000/rpc",
    "http://[::1]:8000/rpc",
  ];
  for (const url of testnetTaken) taken("testnet", url);
  // Plain http anywhere else, a name that only starts like this machine's included, and any other scheme, to this
  // machine as well: only http is let through for a local RPC, since the SDK would refuse anything else on every call.
  const notHttps = [
    `http://rpc.provider.example/${RPC_KEY}`,
    "http://localhost.rpc.provider.example:8000/rpc",
    "http://127.0.0.2:8000/rpc",
    "ftp://rpc.provider.example/",
    `ws://rpc.provider.example/${RPC_KEY}`,
    "ws://127.0.0.1:8000/rpc",
    "ftp://localhost/",
  ];
  for (const url of notHttps) refused("testnet", url, "STELLAR_RPC_URL must be https (http only for a testnet RPC on this machine)");
  // No scheme, and a host that doesn't parse.
  for (const url of [`rpc.provider.example/${RPC_KEY}`, `https://user:${RPC_KEY}@[zz/v2`]) refused("testnet", url, "STELLAR_RPC_URL is not a URL");
  // Mainnet: https, a key in its path included; plain http refused even to this machine; no user name or password.
  taken("mainnet", `https://rpc.provider.example/v1/${RPC_KEY}`);
  for (const url of ["http://127.0.0.1:8000/rpc", `http://rpc.provider.example/${RPC_KEY}`]) refused("mainnet", url, "STELLAR_RPC_URL must be https");
  for (const url of [`https://user:${RPC_KEY}@rpc.provider.example/`, `https://:${RPC_KEY}@rpc.provider.example/`, `https://${RPC_KEY}@rpc.provider.example/`]) {
    refused("mainnet", url, "STELLAR_RPC_URL must carry no user name or password off testnet");
  }
});

Deno.test("LITE_MIN_BUILD: a whole build number, 1 when unset; anything else refuses, naming the variable", () => {
  withEnv({ LITE_MIN_BUILD: undefined }, () => assertEquals(env.minBuild, 1));
  withEnv({ LITE_MIN_BUILD: "" }, () => assertEquals(env.minBuild, 1));
  for (const [value, build] of [["34", 34], [" 34 ", 34], ["1", 1], ["999999999", 999_999_999]] as const) {
    withEnv({ LITE_MIN_BUILD: value }, () => assertEquals(env.minBuild, build, JSON.stringify(value)));
  }
  // What Number() would read as NaN, a fraction, a negative, 0 or another number: each refuses instead of letting in
  // every build, or the wrong ones.
  const refused = ["abc", "34.5", "34.0", "-1", "+34", "0", "034", "1e3", "0x22", "Infinity", "34 build", "3 4", "1000000000", "١٢"];
  for (const value of refused) {
    withEnv({ LITE_MIN_BUILD: value }, () => {
      assertThrows(() => env.minBuild, Error, "LITE_MIN_BUILD must be a whole number", JSON.stringify(value));
    });
  }
});

Deno.test("the functions refuse to start on a missing LITE_DB_URL, one that turns TLS off for a database off this machine, an unknown network, an unsafe STELLAR_RPC_URL, or a LITE_MIN_BUILD that isn't a whole build number; the API checks its session key too", async () => {
  withEnv({ LITE_DB_URL: "postgresql://lite_api@127.0.0.1:55096/lite" }, () => checkEnv());
  withEnv({ LITE_DB_URL: HOSTED_DB }, () => checkEnv());
  withEnv({ LITE_DB_URL: HOSTED_DB, LITE_MIN_BUILD: "34" }, () => checkEnv());
  withEnv({ LITE_DB_URL: HOSTED_DB, STELLAR_RPC_URL: `https://rpc.provider.example/v1/${RPC_KEY}` }, () => checkEnv());
  withEnv({ LITE_DB_URL: HOSTED_DB, STELLAR_RPC_URL: "http://127.0.0.1:8000/rpc" }, () => checkEnv());
  withEnv({ LITE_NETWORK: "mainnet", LITE_DB_URL: HOSTED_DB, STELLAR_RPC_URL: `https://rpc.provider.example/v1/${RPC_KEY}` }, () => checkEnv());
  // The network and its RPC: an unknown name, an RPC reached in the clear, and off testnet one with a user name and
  // password, each refused, the URL never quoted.
  withEnv({ LITE_NETWORK: "devnet", LITE_DB_URL: HOSTED_DB }, () => assertThrows(() => checkEnv(), Error, 'Unknown network "devnet"'));
  const unsafeRpc = [
    { LITE_NETWORK: "testnet", STELLAR_RPC_URL: `http://rpc.provider.example/${RPC_KEY}` },
    { LITE_NETWORK: "testnet", STELLAR_RPC_URL: "ws://127.0.0.1:8000/rpc" },
    { LITE_NETWORK: "testnet", STELLAR_RPC_URL: `https://user:${RPC_KEY}@[zz/v2` },
    { LITE_NETWORK: "mainnet", STELLAR_RPC_URL: "http://127.0.0.1:8000/rpc" },
    { LITE_NETWORK: "mainnet", STELLAR_RPC_URL: `https://user:${RPC_KEY}@rpc.provider.example/` },
  ];
  for (const vars of unsafeRpc) {
    withEnv({ ...vars, LITE_DB_URL: HOSTED_DB }, () => {
      const e = assertThrows(() => checkEnv(), Error, "STELLAR_RPC_URL", `${vars.LITE_NETWORK}: refused`);
      assert(!e.message.includes(RPC_KEY) && !e.message.includes("rpc.provider"), "the refusal names no part of the URL");
    });
  }
  for (const value of ["abc", "0", "1e3", "34.5"]) {
    withEnv({ LITE_DB_URL: HOSTED_DB, LITE_MIN_BUILD: value }, () => assertThrows(() => checkEnv(), Error, "LITE_MIN_BUILD", value));
  }
  withEnv({ LITE_DB_URL: undefined }, () => assertThrows(() => checkEnv(), Error, "LITE_DB_URL is not set"));
  withEnv({ LITE_DB_URL: `${HOSTED_DB}?sslmode=disable` }, () => {
    const e = assertThrows(() => checkEnv(), Error, "LITE_DB_URL");
    assert(!e.message.includes("PW0123456789"));
  });
  withEnv({ LITE_DB_URL: "mysql://x@db.example/x" }, () => assertThrows(() => checkEnv(), Error, "LITE_DB_URL is not a postgres URL"));
  // Both functions check them before serving: their startup block calls checkEnv ahead of Deno.serve, the API's with
  // the session key too (it signs sessions; the indexer reads no session key).
  for (const [entry, call] of [["lite/index.ts", "checkEnv({ sessions: true });"], ["lite-indexer/index.ts", "checkEnv();"]]) {
    const text = await Deno.readTextFile(new URL(`../../supabase/functions/${entry}`, import.meta.url));
    const start = text.slice(text.indexOf("if (import.meta.main) {"));
    assert(start.length < text.length, `${entry} has a startup block`);
    const checked = start.indexOf(call);
    assert(checked > 0 && checked < start.indexOf("Deno.serve("), `${entry} calls ${call} before it serves`);
  }
});

Deno.test("the API refuses to start on a missing LITE_JWT_SECRET or one under 32 characters, naming the variable but neither its value nor its length; the indexer, which reads no session key, starts without one", () => {
  // Made up here, never a real key; compared with ===, never printed.
  const long = "k".repeat(31) + "Z" + "q".repeat(16);
  for (const secret of [long, "s".repeat(32)]) {
    withEnv({ LITE_JWT_SECRET: secret, LITE_DB_URL: HOSTED_DB }, () => {
      checkEnv({ sessions: true });
      assert(env.jwtSecret === secret, "taken as set");
    });
  }
  for (const secret of [undefined, "", "short-secret", "s".repeat(31)]) {
    withEnv({ LITE_JWT_SECRET: secret, LITE_DB_URL: HOSTED_DB }, () => {
      const e = assertThrows(() => checkEnv({ sessions: true }), Error, "LITE_JWT_SECRET", `${secret?.length ?? "unset"}: refused`);
      // One of two fixed texts: the variable and the rule, never the value or its length.
      assert(
        e.message === "LITE_JWT_SECRET is not set" || e.message === "LITE_JWT_SECRET must be at least 32 characters",
        "the refusal quotes neither the value nor its length",
      );
      // Every reader of the key refuses it the same way, not only the start.
      assertThrows(() => env.jwtSecret, Error, "LITE_JWT_SECRET");
      // The indexer checks only its own settings.
      checkEnv();
    });
  }
});

Deno.test("the functions refuse to start on a rate ceiling or a daily media budget that isn't a whole number, naming the variable but not the value; unset or whole numbers start", () => {
  const ceilings = {
    LITE_RATE_AUTH_GLOBAL: "50",
    LITE_RATE_QUOTE_GLOBAL: "70",
    LITE_RATE_BUILD_GLOBAL: "80",
    LITE_RATE_UPLOAD_GLOBAL: "0",
    LITE_RATE_METADATA_GLOBAL: "40",
    LITE_RATE_STATE_GLOBAL: "900",
    LITE_RATE_STATE_PUBLIC_GLOBAL: "450",
    LITE_RATE_LIVE_GLOBAL: "2000",
    LITE_RATE_LIVE_PUBLIC_GLOBAL: "0",
    LITE_RATE_PROFILE_READ_GLOBAL: "1500",
    LITE_MEDIA_UPLOADS_PER_DAY: "300",
    LITE_MEDIA_BYTES_PER_DAY: "5368709120",
  };
  const unset = Object.fromEntries(Object.keys(ceilings).map((name) => [name, undefined]));
  for (const network of ["testnet", "mainnet"]) {
    withEnv({ ...unset, LITE_NETWORK: network, LITE_DB_URL: HOSTED_DB }, () => checkEnv());
    withEnv({ ...ceilings, LITE_NETWORK: network, LITE_DB_URL: HOSTED_DB }, () => checkEnv());
  }
  // Each malformed on its own, the others valid: what count() refuses would otherwise pass here and fail every request
  // on its routes.
  for (const name of Object.keys(ceilings)) {
    for (const value of ["600/min", "60.5", "600 x", "lots", "-1"]) {
      withEnv({ ...ceilings, [name]: value, LITE_DB_URL: HOSTED_DB }, () => {
        const e = assertThrows(() => checkEnv(), Error, `${name} must be a whole number`, `${name}=${value}`);
        assert(!e.message.includes(value), `the refusal doesn't quote the value: ${e.message}`);
      });
    }
  }
});

Deno.test("the functions refuse to start on a rate ceiling or the daily ticket budget above a Postgres int, which they are sent as, naming the variable but not the value; the daily bytes, sent as a bigint, take any whole number", () => {
  const ints = [
    "LITE_RATE_AUTH_GLOBAL",
    "LITE_RATE_QUOTE_GLOBAL",
    "LITE_RATE_BUILD_GLOBAL",
    "LITE_RATE_UPLOAD_GLOBAL",
    "LITE_RATE_METADATA_GLOBAL",
    "LITE_RATE_STATE_GLOBAL",
    "LITE_RATE_STATE_PUBLIC_GLOBAL",
    "LITE_RATE_LIVE_GLOBAL",
    "LITE_RATE_LIVE_PUBLIC_GLOBAL",
    "LITE_RATE_PROFILE_READ_GLOBAL",
    "LITE_MEDIA_UPLOADS_PER_DAY",
  ];
  const unset = Object.fromEntries([...ints, "LITE_MEDIA_BYTES_PER_DAY"].map((name) => [name, undefined]));
  assertEquals(PG_INT_MAX, 2_147_483_647);
  for (const name of ints) {
    // The largest int starts, and is what the setting reads.
    withEnv({ ...unset, [name]: "2147483647", LITE_DB_URL: HOSTED_DB }, () => checkEnv());
    for (const value of ["2147483648", "3000000000", "9007199254740991"]) {
      withEnv({ ...unset, [name]: value, LITE_DB_URL: HOSTED_DB }, () => {
        const e = assertThrows(() => checkEnv(), Error, `${name} must be a whole number, at most 2147483647`, `${name}=${value}`);
        assert(!e.message.includes(value), `the refusal doesn't quote the value: ${e.message}`);
      });
    }
  }
  withEnv({ ...unset, LITE_RATE_STATE_GLOBAL: "2147483647", LITE_MEDIA_UPLOADS_PER_DAY: "2147483647" }, () => {
    assertEquals([env.rateStateGlobal, env.mediaUploadsPerDay], [2_147_483_647, 2_147_483_647]);
  });
  withEnv({ ...unset, LITE_RATE_METADATA_GLOBAL: "2147483647", LITE_RATE_LIVE_GLOBAL: "2147483647", LITE_RATE_LIVE_PUBLIC_GLOBAL: "2147483647" }, () => {
    assertEquals([env.rateMetadataGlobal, env.rateLiveGlobal, env.rateLivePublicGlobal], [2_147_483_647, 2_147_483_647, 2_147_483_647]);
  });
  for (const value of ["3000000000", "9007199254740991"]) {
    withEnv({ ...unset, LITE_MEDIA_BYTES_PER_DAY: value, LITE_DB_URL: HOSTED_DB }, () => {
      checkEnv();
      assertEquals(env.mediaBytesPerDay, BigInt(value));
    });
  }
});

Deno.test("mainnet needs a keeper key of its own", () => {
  withEnv({ LITE_NETWORK: "mainnet", KEEPER_SECRET: undefined }, () => {
    assertThrows(() => env.keeperSecret, Error, "KEEPER_SECRET is not set");
  });
  withEnv({ LITE_NETWORK: "mainnet", KEEPER_SECRET: SPONSOR.secret() }, () => {
    assertThrows(() => env.keeperSecret, Error, "must differ from SPONSOR_SECRET");
  });
  withEnv({ LITE_NETWORK: "mainnet", KEEPER_SECRET: KEEPER.secret() }, () => assert(env.keeperSecret === KEEPER.secret()));
});

Deno.test("mainnet's sponsor signs through its signing service, never with a key in the functions; testnet keeps its key", () => {
  // Testnet: SPONSOR_SECRET, here, as before.
  withEnv({ LITE_NETWORK: "testnet", SPONSOR_SIGNER_URL: undefined }, () => {
    assertEquals(env.sponsorSigning, { kind: "local" });
    assert(env.sponsorSecret === SPONSOR.secret());
  });
  // Mainnet: the service's URL, token and the sponsor's address; SPONSOR_SECRET refused, alone or beside them.
  withEnv({ LITE_NETWORK: "mainnet", ...MAINNET_SPONSOR_ENV }, () => {
    const s = env.sponsorSigning;
    assert(s.kind === "remote" && s.url === "https://sponsor-signer.example" && s.token === SIGNER_TOKEN && s.publicKey === SPONSOR.publicKey());
    assertThrows(() => env.sponsorSecret, Error, "not used on mainnet");
  });
  withEnv({ LITE_NETWORK: "mainnet", ...MAINNET_SPONSOR_ENV, SPONSOR_SIGNER_URL: "https://sponsor-signer.example/" }, () => {
    const s = env.sponsorSigning;
    assert(s.kind === "remote" && s.url === "https://sponsor-signer.example", "a trailing slash is dropped");
  });
  withEnv({ LITE_NETWORK: "mainnet", SPONSOR_SIGNER_URL: undefined }, () => {
    assertThrows(() => env.sponsorSigning, Error, "SPONSOR_SIGNER_URL is not set");
    assertThrows(() => env.sponsorSecret, Error, "not used on mainnet");
  });
  withEnv({ LITE_NETWORK: "mainnet", ...MAINNET_SPONSOR_ENV, SPONSOR_SECRET: SPONSOR.secret() }, () => {
    const e = assertThrows(() => env.sponsorSigning, Error, "SPONSOR_SECRET must not be set");
    assert(!e.message.includes(SPONSOR.secret()));
  });
  // A testnet stack may rehearse the service, on this machine over http; never with both.
  withEnv({ LITE_NETWORK: "testnet", ...MAINNET_SPONSOR_ENV, SPONSOR_SIGNER_URL: "http://127.0.0.1:8788" }, () => {
    assertEquals(env.sponsorSigning.kind, "remote");
  });
  withEnv({ LITE_NETWORK: "testnet", ...MAINNET_SPONSOR_ENV, SPONSOR_SIGNER_URL: "http://127.0.0.1:8788", SPONSOR_SECRET: SPONSOR.secret() }, () => {
    assertThrows(() => env.sponsorSigning, Error, "SPONSOR_SECRET must not be set");
  });
  // The URL, the token and the address, each checked, no value quoted.
  const refused: [Record<string, string>, string][] = [
    [{ SPONSOR_SIGNER_URL: "http://127.0.0.1:8788" }, "must be https"],
    [{ SPONSOR_SIGNER_URL: "http://sponsor-signer.example" }, "must be https"],
    [{ SPONSOR_SIGNER_URL: "https://user:pass@sponsor-signer.example" }, "no user name or password"],
    [{ SPONSOR_SIGNER_URL: "sponsor-signer" }, "is not a URL"],
    [{ SPONSOR_SIGNER_TOKEN: "short-token" }, "at least 32 characters"],
    [{ SPONSOR_PUBLIC_KEY: "GABC" }, "must be a Stellar account address"],
    [{ SPONSOR_PUBLIC_KEY: SPONSOR.secret() }, "must be a Stellar account address"],
  ];
  for (const [vars, message] of refused) {
    withEnv({ LITE_NETWORK: "mainnet", ...MAINNET_SPONSOR_ENV, ...vars }, () => {
      const e = assertThrows(() => env.sponsorSigning, Error, message, JSON.stringify(Object.keys(vars)));
      for (const v of Object.values(vars)) assert(!e.message.includes(v), `the refusal doesn't quote ${Object.keys(vars)}`);
    });
  }
  withEnv({ LITE_NETWORK: "mainnet", ...MAINNET_SPONSOR_ENV, SPONSOR_SIGNER_TOKEN: undefined }, () => {
    assertThrows(() => env.sponsorSigning, Error, "SPONSOR_SIGNER_TOKEN is not set");
  });
  withEnv({ LITE_NETWORK: "mainnet", ...MAINNET_SPONSOR_ENV, SPONSOR_PUBLIC_KEY: undefined }, () => {
    assertThrows(() => env.sponsorSigning, Error, "SPONSOR_PUBLIC_KEY is not set");
  });
});

Deno.test("LITE_ALERT_WEBHOOK: https only, never quoted; unset, alerts are only logged", () => {
  withEnv({ LITE_ALERT_WEBHOOK: undefined }, () => assertEquals(env.alertWebhook, undefined));
  withEnv({ LITE_ALERT_WEBHOOK: "https://hooks.example/T000/B000/abc" }, () => assertEquals(env.alertWebhook, "https://hooks.example/T000/B000/abc"));
  for (const [value, message] of [["http://hooks.example/abc", "must be https"], ["hooks", "is not a URL"]]) {
    withEnv({ LITE_ALERT_WEBHOOK: value }, () => {
      const e = assertThrows(() => env.alertWebhook, Error, message);
      assert(!e.message.includes(value));
    });
  }
});

Deno.test("SOROSWAP_API_KEY: optional, checked for shape, never quoted", () => {
  withEnv({ SOROSWAP_API_KEY: undefined }, () => assertEquals(env.soroswapApiKey, undefined));
  withEnv({ SOROSWAP_API_KEY: undefined, LITE_NETWORK: "mainnet" }, () => assertEquals(env.soroswapApiKey, undefined));
  const good = "env-test-soroswap-".repeat(2);
  withEnv({ SOROSWAP_API_KEY: good }, () => assert(env.soroswapApiKey === good));
  for (const value of ["short-key", "env-test soroswap with spaces"]) {
    withEnv({ SOROSWAP_API_KEY: value }, () => {
      const e = assertThrows(() => env.soroswapApiKey, Error, "doesn't look like an API key");
      assert(!e.message.includes(value));
    });
  }
});

Deno.test("the sponsor watch: on by default on mainnet only; the refusal alert defaults to 20", () => {
  withEnv({ LITE_SPONSOR_WATCH: undefined, LITE_NETWORK: undefined }, () => assertEquals(env.sponsorWatchEnabled, false));
  withEnv({ LITE_SPONSOR_WATCH: undefined, LITE_NETWORK: "mainnet" }, () => assertEquals(env.sponsorWatchEnabled, true));
  withEnv({ LITE_SPONSOR_WATCH: "on" }, () => assertEquals(env.sponsorWatchEnabled, true));
  withEnv({ LITE_SPONSOR_WATCH: "off", LITE_NETWORK: "mainnet" }, () => assertEquals(env.sponsorWatchEnabled, false));
  withEnv({ LITE_SPONSOR_WATCH: "yes" }, () => assertThrows(() => env.sponsorWatchEnabled, Error, "LITE_SPONSOR_WATCH is on or off"));
  withEnv({ LITE_SPONSOR_REFUSAL_ALERT: undefined }, () => assertEquals(env.sponsorRefusalAlert, 20));
  withEnv({ LITE_SPONSOR_REFUSAL_ALERT: "5" }, () => assertEquals(env.sponsorRefusalAlert, 5));
});

Deno.test("an unknown LITE_NETWORK throws instead of meaning testnet", () => {
  for (const name of ["Testnet", "mainnett", "public", "futurenet"]) {
    withEnv({ LITE_NETWORK: name }, () => assertThrows(() => env.network, Error, `Unknown network "${name}"`));
    assertThrows(() => networkByName(name), Error, "testnet or mainnet");
  }
  withEnv({ LITE_NETWORK: undefined }, () => assertEquals(env.network.name, "testnet"));
  withEnv({ LITE_NETWORK: "mainnet" }, () => assertEquals(env.network.name, "mainnet"));
});

Deno.test("LITE_ACTIVATION: sponsored by default on every network, friendbot on a testnet stack that asks; mainnet is always sponsored", () => {
  withEnv({ LITE_NETWORK: "testnet", LITE_ACTIVATION: undefined }, () => assertEquals(env.network.activation, "sponsored"));
  withEnv({ LITE_NETWORK: "testnet", LITE_ACTIVATION: "friendbot" }, () => assertEquals(env.network.activation, "friendbot"));
  withEnv({ LITE_NETWORK: "mainnet", LITE_ACTIVATION: undefined }, () => assertEquals(env.network.activation, "sponsored"));
  withEnv({ LITE_NETWORK: "mainnet", LITE_ACTIVATION: "friendbot" }, () => assertThrows(() => env.network, Error, "always sponsored"));
  withEnv({ LITE_NETWORK: "testnet", LITE_ACTIVATION: "free" }, () => assertThrows(() => env.network, Error, "friendbot or sponsored"));
});

Deno.test("LITE_DEPLOYMENT picks the contracts: the network's own by default, never another network's", () => {
  withEnv({ LITE_NETWORK: "testnet", LITE_DEPLOYMENT: undefined }, () => {
    const net = env.network;
    assertEquals(net.deployment?.id, "testnet");
    assertEquals(net.contracts.launchpad, DEPLOYMENTS.testnet!.launchpad);
  });
  withEnv({ LITE_NETWORK: "testnet", LITE_DEPLOYMENT: "staging" }, () => assertThrows(() => env.network, Error, 'Unknown deployment "staging"'));
  withEnv({ LITE_NETWORK: "mainnet", LITE_DEPLOYMENT: undefined }, () => {
    assertEquals([env.network.deployment, env.network.contracts.launchpad], [null, null]);
  });
  withEnv({ LITE_NETWORK: "mainnet", LITE_DEPLOYMENT: "testnet" }, () => assertThrows(() => env.network, Error, "is on testnet, not mainnet"));
  // The testnet registry entry and the TESTNET constant (gen-pinned.ts, gen-vectors.ts) agree.
  assertEquals(TESTNET.contracts.launchpad, DEPLOYMENTS.testnet!.launchpad);
});

Deno.test("sponsorship limits: §6.14 defaults per network, and a number when set", () => {
  const unset = {
    LITE_SPONSOR_ACTIVATIONS_PER_DAY: undefined,
    LITE_SPONSOR_STARTERS_PER_DAY: undefined,
    LITE_SPONSOR_PER_IP_PER_DAY: undefined,
    LITE_SPONSOR_DAILY_FEE_CAP: undefined,
    LITE_SPONSOR_MAX_ATTEMPTS: undefined,
    LITE_SPONSOR_MIN_XLM: undefined,
    LITE_KEEPER_MIN_XLM: undefined,
    LITE_SPONSOR_DAILY_CEILING: undefined,
  };
  const read = () => [env.sponsorActivationsPerDay, env.sponsorStartersPerDay, env.sponsorPerIpPerDay, env.sponsorDailyFeeCap, env.sponsorMaxAttempts, env.sponsorMinXlm, env.keeperMinXlm];
  // The sponsor account's own daily ceiling over everything it pays (setups and starter swaps): a default per network,
  // a whole number of stroops when set, refused otherwise.
  withEnv({ ...unset, LITE_NETWORK: "testnet" }, () => assertEquals(env.sponsorDailyCeiling, 50_000_000_000n));
  withEnv({ ...unset, LITE_NETWORK: "mainnet" }, () => assertEquals(env.sponsorDailyCeiling, 5_000_000_000n));
  withEnv({ ...unset, LITE_SPONSOR_DAILY_CEILING: "70000000000" }, () => assertEquals(env.sponsorDailyCeiling, 70_000_000_000n));
  withEnv({ ...unset, LITE_SPONSOR_DAILY_CEILING: "-1" }, () => assertThrows(() => env.sponsorDailyCeiling, Error, "whole number"));
  withEnv({ ...unset, LITE_SPONSOR_DAILY_CEILING: "lots" }, () => assertThrows(() => env.sponsorDailyCeiling, Error, "whole number"));
  withEnv({ ...unset, LITE_NETWORK: "testnet" }, () => assertEquals(read(), [1000, 1000, 5, 1_000_000_000n, 3, 100, 100]));
  withEnv({ ...unset, LITE_NETWORK: "mainnet" }, () => assertEquals(read(), [200, 200, 3, 200_000_000n, 3, 100, 100]));
  withEnv({ ...unset, LITE_SPONSOR_PER_IP_PER_DAY: "7" }, () => assertEquals(env.sponsorPerIpPerDay, 7));
  withEnv({ ...unset, LITE_SPONSOR_PER_IP_PER_DAY: "lots" }, () => assertThrows(() => env.sponsorPerIpPerDay, Error, "whole number"));
});

Deno.test("rate ceilings over every caller: §6.14 defaults per network, a number when set, 0 closes the class", () => {
  const unset = {
    LITE_RATE_AUTH_GLOBAL: undefined,
    LITE_RATE_QUOTE_GLOBAL: undefined,
    LITE_RATE_BUILD_GLOBAL: undefined,
    LITE_RATE_UPLOAD_GLOBAL: undefined,
    LITE_RATE_METADATA_GLOBAL: undefined,
    LITE_RATE_STATE_GLOBAL: undefined,
    LITE_RATE_STATE_PUBLIC_GLOBAL: undefined,
    LITE_RATE_LIVE_GLOBAL: undefined,
    LITE_RATE_LIVE_PUBLIC_GLOBAL: undefined,
    LITE_RATE_PROFILE_READ_GLOBAL: undefined,
  };
  const read = () => [
    env.rateAuthGlobal,
    env.rateQuoteGlobal,
    env.rateBuildGlobal,
    env.rateUploadGlobal,
    env.rateMetadataGlobal,
    env.rateStateGlobal,
    env.rateStatePublicGlobal,
    env.rateLiveGlobal,
    env.rateLivePublicGlobal,
    env.rateProfileReadGlobal,
  ];
  withEnv({ ...unset, LITE_NETWORK: "testnet" }, () => assertEquals(read(), [600, 600, 600, 120, 120, 1200, 600, 2400, 1200, 3000]));
  withEnv({ ...unset, LITE_NETWORK: "mainnet" }, () => assertEquals(read(), [300, 600, 600, 60, 60, 1200, 600, 2400, 1200, 3000]));
  const set = {
    LITE_RATE_AUTH_GLOBAL: "50",
    LITE_RATE_QUOTE_GLOBAL: "70",
    LITE_RATE_BUILD_GLOBAL: "80",
    LITE_RATE_UPLOAD_GLOBAL: "9",
    LITE_RATE_METADATA_GLOBAL: "11",
    LITE_RATE_STATE_GLOBAL: "900",
    LITE_RATE_STATE_PUBLIC_GLOBAL: "450",
    LITE_RATE_LIVE_GLOBAL: "3000",
    LITE_RATE_LIVE_PUBLIC_GLOBAL: "300",
    LITE_RATE_PROFILE_READ_GLOBAL: "700",
  };
  withEnv({ ...unset, ...set }, () => assertEquals(read(), [50, 70, 80, 9, 11, 900, 450, 3000, 300, 700]));
  withEnv({ ...unset, LITE_RATE_UPLOAD_GLOBAL: "0" }, () => assertEquals(env.rateUploadGlobal, 0));
  withEnv({ ...unset, LITE_RATE_METADATA_GLOBAL: "0" }, () => assertEquals(env.rateMetadataGlobal, 0));
  withEnv({ ...unset, LITE_RATE_STATE_GLOBAL: "0" }, () => assertEquals(env.rateStateGlobal, 0));
  withEnv({ ...unset, LITE_RATE_STATE_PUBLIC_GLOBAL: "0" }, () => assertEquals(env.rateStatePublicGlobal, 0));
  withEnv({ ...unset, LITE_RATE_LIVE_GLOBAL: "0" }, () => assertEquals(env.rateLiveGlobal, 0));
  withEnv({ ...unset, LITE_RATE_LIVE_PUBLIC_GLOBAL: "0" }, () => assertEquals(env.rateLivePublicGlobal, 0));
  withEnv({ ...unset, LITE_RATE_PROFILE_READ_GLOBAL: "0" }, () => assertEquals(env.rateProfileReadGlobal, 0));
  for (const name of Object.keys(unset)) {
    for (const value of ["lots", "-1", "2.5"]) {
      withEnv({ ...unset, [name]: value }, () => assertThrows(() => read(), Error, `${name} must be a whole number`));
    }
  }
});

Deno.test("lite-media's daily limits over every address: 1000 tickets and 2 GiB on both networks, a number when set", () => {
  const unset = { LITE_MEDIA_UPLOADS_PER_DAY: undefined, LITE_MEDIA_BYTES_PER_DAY: undefined };
  const read = () => [env.mediaUploadsPerDay, env.mediaBytesPerDay];
  withEnv({ ...unset, LITE_NETWORK: "testnet" }, () => assertEquals(read(), [1000, 2_147_483_648n]));
  withEnv({ ...unset, LITE_NETWORK: "mainnet" }, () => assertEquals(read(), [1000, 2_147_483_648n]));
  withEnv({ ...unset, LITE_MEDIA_UPLOADS_PER_DAY: "300", LITE_MEDIA_BYTES_PER_DAY: "5368709120" }, () => assertEquals(read(), [300, 5_368_709_120n]));
  for (const name of Object.keys(unset)) {
    for (const value of ["lots", "-1", "2.5"]) {
      withEnv({ ...unset, [name]: value }, () => assertThrows(() => read(), Error, `${name} must be a whole number`));
    }
  }
});

Deno.test("the local stack's settings are refused off testnet", () => {
  withEnv({ LITE_NETWORK: "testnet", LITE_LOCAL_STORAGE_DIR: "/tmp/lite-media", LITE_PUBLIC_BASE: "http://127.0.0.1:20200/lite" }, () => {
    assertEquals([env.localStorageDir, env.publicBase], ["/tmp/lite-media", "http://127.0.0.1:20200/lite"]);
  });
  withEnv({ LITE_NETWORK: "mainnet", LITE_LOCAL_STORAGE_DIR: "/tmp/lite-media" }, () => assertThrows(() => env.localStorageDir, Error, "local testnet stack only"));
  withEnv({ LITE_NETWORK: "mainnet", LITE_PUBLIC_BASE: "http://127.0.0.1" }, () => assertThrows(() => env.publicBase, Error, "local testnet stack only"));
});

/** Runs `fn` and answers what it warned. */
function warnings(fn: () => void): string[] {
  const warn = console.warn;
  const seen: string[] = [];
  console.warn = (...args: unknown[]) => void seen.push(args.join(" "));
  try {
    fn();
  } finally {
    console.warn = warn;
  }
  return seen;
}

Deno.test("session lifetimes (§5.9, §6.14): an hour and 30 days; testnet QA overrides them, down to 60 and 120 s", () => {
  const unset = { LITE_JWT_TTL_S: undefined, LITE_REFRESH_TTL_S: undefined };
  for (const net of ["testnet", "mainnet"]) {
    withEnv({ ...unset, LITE_NETWORK: net }, () => assertEquals([env.jwtTtlS, env.refreshTtlS], [3600, 2_592_000]));
  }
  withEnv({ LITE_NETWORK: "testnet", LITE_JWT_TTL_S: "120", LITE_REFRESH_TTL_S: "600" }, () => assertEquals([env.jwtTtlS, env.refreshTtlS], [120, 600]));
  withEnv({ LITE_NETWORK: "testnet", LITE_JWT_TTL_S: "60", LITE_REFRESH_TTL_S: "120" }, () => assertEquals([env.jwtTtlS, env.refreshTtlS], [60, 120]));
  for (const v of ["59", "0", "-5", "90.5", "an hour"]) {
    withEnv({ LITE_NETWORK: "testnet", LITE_JWT_TTL_S: v }, () => assertThrows(() => env.jwtTtlS, Error, "LITE_JWT_TTL_S must be a whole number of seconds, at least 60"));
  }
  withEnv({ LITE_NETWORK: "testnet", LITE_REFRESH_TTL_S: "119" }, () => assertThrows(() => env.refreshTtlS, Error, "at least 120"));
});

Deno.test("mainnet ignores the session overrides, with one warning per variable", () => {
  const seen = warnings(() =>
    withEnv({ LITE_NETWORK: "mainnet", LITE_JWT_TTL_S: "120", LITE_REFRESH_TTL_S: "5" }, () => {
      for (let i = 0; i < 3; i++) assertEquals([env.jwtTtlS, env.refreshTtlS], [3600, 2_592_000]);
    })
  );
  assertEquals(seen, ["LITE_JWT_TTL_S is set but ignored: it applies on testnet only.", "LITE_REFRESH_TTL_S is set but ignored: it applies on testnet only."]);
});

Deno.test("the invite gate: none on testnet, always on mainnet; LITE_INVITE_REQUIRED sets it on testnet only", () => {
  withEnv({ LITE_NETWORK: "testnet", LITE_INVITE_REQUIRED: undefined }, () => assertEquals(env.inviteRequired, false));
  withEnv({ LITE_NETWORK: "mainnet", LITE_INVITE_REQUIRED: undefined }, () => assertEquals(env.inviteRequired, true));
  for (const [v, required] of [["1", true], ["true", true], ["0", false], ["false", false]] as const) {
    withEnv({ LITE_NETWORK: "testnet", LITE_INVITE_REQUIRED: v }, () => assertEquals(env.inviteRequired, required, v));
  }
  withEnv({ LITE_NETWORK: "testnet", LITE_INVITE_REQUIRED: "yes" }, () => assertThrows(() => env.inviteRequired, Error, "LITE_INVITE_REQUIRED is 1 or 0"));
  const seen = warnings(() => withEnv({ LITE_NETWORK: "mainnet", LITE_INVITE_REQUIRED: "0" }, () => assertEquals(env.inviteRequired, true)));
  assertEquals(seen, ["LITE_INVITE_REQUIRED is set but ignored: it applies on testnet only."]);
});

Deno.test("LITE_KEEPER: on unless set off", () => {
  withEnv({ LITE_KEEPER: undefined }, () => assertEquals(env.keeperEnabled, true));
  withEnv({ LITE_KEEPER: "on" }, () => assertEquals(env.keeperEnabled, true));
  withEnv({ LITE_KEEPER: "off" }, () => assertEquals(env.keeperEnabled, false));
  withEnv({ LITE_KEEPER: "0" }, () => assertThrows(() => env.keeperEnabled, Error, "LITE_KEEPER is on or off"));
});

Deno.test("the old fee knobs are gone: the cap is the network's maxFee, and nothing reads a per-user budget", () => {
  withEnv({ LITE_NETWORK: "testnet", LITE_MAX_FEE_PER_TX: "1", LITE_DAILY_FEE_BUDGET: "1" }, () => {
    assertEquals(env.network.feePolicy.maxFee, 6_000_000n);
    assert(!("maxFeePerTx" in env) && !("dailyFeeBudget" in env));
  });
  assert(!("soroswapApiKey" in env) && !("monadRelayerKey" in env));
});

Deno.test("fee policy (§4.2): testnet has no user fee ceilings; mainnet's are testnet's measurement, copied", () => {
  const { userCaps, planMaxFee, ...scalars } = TESTNET.feePolicy;
  const stroops = (p: Record<string, bigint>) => Object.fromEntries(Object.entries(p).map(([k, v]) => [k, v.toString()]));
  assertEquals(stroops(scalars), {
    maxFee: "6000000",
    maxInclusionPerOp: "10000",
    starterInnerFeeMax: "1000000",
    activationMaxFee: "100000",
    starterThreshold: "500000",
    baseReserve: "5000000",
    starterMinXlmOut: "10000000",
    fundingFloor: "1000000",
  });
  // Testnet: a user-paid step is checked for what it calls, never for its fee.
  assertEquals([userCaps, planMaxFee], [null, null]);
  // Mainnet: a user-paid transaction's ceiling by what it calls (DESIGN-stellar-native §2.4): every class, its resource
  // fee under its fee, each within maxFee, and the plan total under ten of the largest; the rest as testnet's.
  const { userCaps: caps, planMaxFee: planMax, ...mainnetScalars } = MAINNET.feePolicy;
  assertEquals(mainnetScalars, scalars);
  assertEquals(Object.keys(caps!).sort(), [...FEE_CLASSES].sort());
  for (const [cls, cap] of Object.entries(caps!)) {
    assert(cap.maxResourceFee <= cap.maxFee && cap.maxFee <= scalars.maxFee, cls);
  }
  assert(planMax! < 10n * scalars.maxFee);
  assertEquals(caps!.classic, { maxFee: 20_000n, maxResourceFee: 0n });
  // A testnet stack or test can hold user steps to mainnet's ceilings; elsewhere the override is ignored.
  withEnv({ LITE_NETWORK: "testnet", LITE_FEE_CEILINGS: "mainnet" }, () => {
    assertEquals([env.network.feePolicy.userCaps, env.network.feePolicy.planMaxFee], [caps, planMax]);
  });
  withEnv({ LITE_NETWORK: "testnet", LITE_FEE_CEILINGS: "testnet" }, () => {
    assertThrows(() => env.network, Error, "LITE_FEE_CEILINGS must be mainnet");
  });
  assertEquals(TESTNET.ttlPolicy, { thresholdDays: 10, extendToDays: 30, perRun: 400, idleDays: 90 });
  assertEquals(MAINNET.ttlPolicy, { thresholdDays: 30, extendToDays: 150, perRun: 400, idleDays: 90 });
  assertEquals([TESTNET.phoneRpcUrl, TESTNET.explorer, TESTNET.faucet], ["https://soroban-testnet.stellar.org", "https://stellar.expert/explorer/testnet", { amount: "10000" }]);
  assertEquals([MAINNET.faucet, MAINNET.pricing.kind, MAINNET.pricing.note, MAINNET.explorer], [null, "market", null, "https://stellar.expert/explorer/public"]);
  assertEquals(TESTNET.reference, { provider: "Kraken", markets: { XLM: "XLMUSD", USDC: "USDCUSD" } });
  for (const net of [TESTNET, MAINNET]) {
    for (const a of net.assets) assert(a.priceRef === "XLM" || a.priceRef === "USDC", `${net.name} ${a.id} priceRef`);
    for (const code of net.assets.map((a) => a.code)) assert(net.reservedSymbols.includes(code), `${code} reserved`);
  }
  assertEquals(TESTNET.assets.filter((a) => !a.listed).map((a) => a.id), ["BUSDC"]);
});

// ------------------------------------------------------------------------------------------------ the indexer
// Whether it may clear its tables follows LITE_NETWORK and LITE_INDEXER_ALLOW_RESET (lite-indexer/jobs/reset.ts), as
// its main_events job runs it: both generations, each from its own cursor (lite-indexer/v2_events.ts
// indexGenerations); its run follows the order and the budget of §6.1 (lite-indexer/index.ts).

const { fakeSql } = await import("../fixtures/routes/harness.ts");
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { rpcAllowsHttp, rpcServer } = await import("../../supabase/functions/_shared/stellar.ts");
const { deploymentKey } = await import("../../supabase/functions/lite-indexer/jobs/main_events.ts");
const { indexGenerations, V1_CURSOR, V2_CURSOR, v2Key } = await import("../../supabase/functions/lite-indexer/v2_events.ts");
const { resetAllowed } = await import("../../supabase/functions/lite-indexer/jobs/reset.ts");
const { BUDGET_MS, JOBS, LATE_MS, runJobs } = await import("../../supabase/functions/lite-indexer/index.ts");

type Row = Record<string, unknown>;

async function withEnvAsync<T>(vars: Record<string, string | undefined>, fn: () => Promise<T>): Promise<T> {
  const before = Object.fromEntries(Object.keys(vars).map((k) => [k, Deno.env.get(k)]));
  const apply = (vs: Record<string, string | undefined>) => {
    for (const [k, v] of Object.entries(vs)) v === undefined ? Deno.env.delete(k) : Deno.env.set(k, v);
  };
  apply(vars);
  try {
    return await fn();
  } finally {
    apply(before);
  }
}

/** Stellar RPC at ledger `latest`, with no events: the API's RPC client answers without a network. */
function rpcAt(latest: number): void {
  const server = rpcServer() as any;
  server.getLatestLedger = () => Promise.resolve({ id: "l", protocolVersion: 23, sequence: latest });
  server.getEvents = () => Promise.resolve({ events: [], latestLedger: latest, cursor: "" });
}

Deno.test("rpcAllowsHttp: plain http only to an RPC on this machine; never to another host, never for a URL that doesn't parse", async () => {
  for (const url of ["http://127.0.0.1:8000/rpc", "http://localhost:8000/rpc", "http://LocalHost:8000/rpc", "http://[::1]:8000/rpc"]) {
    assert(rpcAllowsHttp(url), url);
  }
  const elsewhere = [
    "http://rpc.provider.example/",
    "http://localhost.rpc.provider.example/",
    "http://127.0.0.2:8000/rpc",
    // https needs no allowance; neither does anything that isn't http.
    "https://rpc.provider.example/",
    "https://127.0.0.1:8000/rpc",
    "not a url",
    "",
  ];
  for (const url of elsewhere) assert(!rpcAllowsHttp(url), url);
  // The API's RPC client and Blend's (Earn) both take their allowance from it.
  for (const file of ["stellar.ts", "earn.ts"]) {
    const text = await Deno.readTextFile(new URL(`../../supabase/functions/_shared/${file}`, import.meta.url));
    assert(text.includes("allowHttp: rpcAllowsHttp(net.rpcUrl)"), `${file} asks rpcAllowsHttp`);
    assert(!text.includes('startsWith("http://")'), `${file} never allows http by the scheme alone`);
  }
});

/** The main_events job (indexGenerations) with these rows in lite.indexer_cursors, on a database with contracts v2's
 *  tables, and RPC at `latest`; the queries it sent. */
async function indexWith(cursors: Row[], latest: number): Promise<{ result?: Row; error?: string; queries: string[] }> {
  const queries: string[] = [];
  replaceSql(fakeSql((q, p) => {
    queries.push(q);
    if (q === "select to_regclass(?) is not null as present") return [{ present: true }];
    if (q.startsWith("select name, ledger, cursor, network_id from lite.indexer_cursors")) return cursors;
    if (q.startsWith("select t from unnest")) return (p[0] as string[]).slice(0, 4).map((t) => ({ t }));
    if (/^(truncate|delete from|insert into lite\.indexer_cursors) /.test(q)) return [];
    throw new Error(`unexpected query: ${q}`);
  }));
  rpcAt(latest);
  try {
    return { result: await indexGenerations() as unknown as Row, queries };
  } catch (err) {
    return { error: (err as Error).message, queries };
  }
}

const v1Cursor = (ledger: number, key: string): Row => ({ name: V1_CURSOR, ledger, cursor: "c", network_id: key });
const truncates = (queries: string[]) => queries.filter((q) => q.startsWith("truncate "));
const deletes = (queries: string[]) => queries.filter((q) => q.startsWith("delete from "));
/** What another v1 deployment clears: v1's rows only, v2's stay (v2_events.ts clearV1). */
const V1_ROWS_CLEARED = [
  "delete from lite.launches where generation = 1",
  "delete from lite.watch_groups g where not exists (select 1 from lite.watch_contracts w where w.group_id = g.id)",
];
const quiet = async <T>(fn: () => Promise<T>): Promise<T> => {
  const warn = console.warn;
  console.warn = () => {};
  try {
    return await fn();
  } finally {
    console.warn = warn;
  }
};

Deno.test("indexer resets: testnet for either reason; mainnet only for new contracts, and only when allowed", () => {
  for (const allow of [false, true]) {
    assert(resetAllowed("ledger_backwards", "testnet", allow));
    assert(resetAllowed("new_deployment", "testnet", allow));
    assert(!resetAllowed("ledger_backwards", "mainnet", allow));
  }
  assert(!resetAllowed("new_deployment", "mainnet", false));
  assert(resetAllowed("new_deployment", "mainnet", true));
});

Deno.test("the indexer never wipes off testnet without LITE_INDEXER_ALLOW_RESET", async () => {
  const mainnet = { LITE_NETWORK: "mainnet", STELLAR_RPC_URL: "https://rpc.invalid", LITE_INDEXER_ALLOW_RESET: undefined };
  const key = deploymentKey(MAINNET);
  // An RPC behind the indexed ledger is waited for, flag or not.
  for (const allow of [undefined, "1"]) {
    const lagging = await withEnvAsync({ ...mainnet, LITE_INDEXER_ALLOW_RESET: allow }, () => quiet(() => indexWith([v1Cursor(5_000, key)], 1_000)));
    assertEquals([truncates(lagging.queries), deletes(lagging.queries)], [[], []]);
    assertEquals(lagging.result, { v1: { skipped: "rpc behind" }, v2: { skipped: "rpc behind" }, latest: 1_000, reset: false });
  }
  // Other v1 contracts: refused without the flag; with it, v1's rows go and v2's stay.
  const refused = await withEnvAsync(mainnet, () => indexWith([v1Cursor(990, "other")], 1_000));
  assertEquals([truncates(refused.queries), deletes(refused.queries)], [[], []]);
  assert(refused.error?.includes("LITE_INDEXER_ALLOW_RESET=1"), refused.error);
  const allowed = await withEnvAsync({ ...mainnet, LITE_INDEXER_ALLOW_RESET: "1" }, () => quiet(() => indexWith([v1Cursor(990, "other")], 1_000)));
  assertEquals([truncates(allowed.queries), deletes(allowed.queries)], [[], V1_ROWS_CLEARED]);
  assertEquals(allowed.result, { v1: { events: 0, restarted: true }, v2: { skipped: "no v2 deployment" }, latest: 1_000, reset: false });
});

Deno.test("on testnet the indexer starts over after a reset (both generations) or a v1 redeploy (v1's rows only)", async () => {
  const testnet = { LITE_NETWORK: "testnet", STELLAR_RPC_URL: "https://rpc.invalid", LITE_INDEXER_ALLOW_RESET: undefined };
  const v1Key = deploymentKey(TESTNET);
  const v2Cursor = (ledger: number): Row => ({ name: V2_CURSOR, ledger, cursor: "c2", network_id: v2Key(withDeployment(TESTNET, "testnet")) });
  // The ledger went backwards: every indexed table of both generations is cleared, the ones that exist only.
  const backwards = await withEnvAsync(testnet, () => quiet(() => indexWith([v1Cursor(5_000, v1Key), v2Cursor(5_000)], 1_000)));
  assertEquals(truncates(backwards.queries).length, 2);
  assertEquals(backwards.result, { v1: { skipped: "reset" }, v2: { skipped: "reset" }, latest: 1_000, reset: true });
  // Other v1 contracts: v1's rows go, v2's stay, and both read on.
  const redeployed = await withEnvAsync(testnet, () => quiet(() => indexWith([v1Cursor(990, "other"), v2Cursor(990)], 1_000)));
  assertEquals([truncates(redeployed.queries), deletes(redeployed.queries)], [[], V1_ROWS_CLEARED]);
  assert(redeployed.queries.some((q) => q.startsWith("insert into lite.indexer_cursors")), "indexes again");
  assertEquals(redeployed.result, { v1: { events: 0, restarted: true }, v2: { events: 0, restarted: false }, latest: 1_000, reset: false });
  // The same contracts: nothing cleared.
  const same = await withEnvAsync(testnet, () => indexWith([v1Cursor(990, v1Key), v2Cursor(990)], 1_000));
  assertEquals([truncates(same.queries), deletes(same.queries), same.result?.reset], [[], [], false]);
});

Deno.test("indexer jobs run in §6.1's order; the ones after graduation are late", () => {
  assertEquals(JOBS.map((j) => j.name), ["main_events", "watch", "refprices", "settle", "graduate", "ttl", "reconcile", "earn", "ops", "sponsor_watch", "media", "purge", "housekeeping"]);
  assertEquals(JOBS.filter((j) => j.late).map((j) => j.name), ["ttl", "reconcile", "earn", "ops", "sponsor_watch", "media", "purge", "housekeeping"]);
  assertEquals(JOBS.filter((j) => j.every).map((j) => [j.name, j.every! / 60_000]), [["reconcile", 10], ["earn", 10], ["ops", 10], ["sponsor_watch", 10], ["media", 10], ["purge", 1440], ["housekeeping", 60]]);
});

/** A clock the jobs move, from midnight UTC (the start of every period). */
function clock(): { now: () => number; advance: (ms: number) => void } {
  let t = Date.UTC(2026, 9, 14);
  return { now: () => t, advance: (ms) => void (t += ms) };
}

/** The database behind runJobs: job_runs exists when `recording`, its last runs are `last`; inserts are collected. */
function jobRunsDb(recording: boolean, last: Record<string, Date> = {}): unknown[][] {
  const inserted: unknown[][] = [];
  replaceSql(fakeSql((q, params) => {
    if (q.startsWith("select to_regclass(?) is not null as present")) return [{ present: recording }];
    if (q.startsWith("select max(started_at) as last from lite.job_runs")) return [{ last: last[params[0] as string] ?? null }];
    if (q.startsWith("insert into lite.job_runs")) {
      inserted.push(params);
      return [];
    }
    throw new Error(`unexpected query: ${q}`);
  }));
  return inserted;
}

Deno.test("the indexer's keeper jobs are graduation and TTL upkeep", () => {
  assertEquals(JOBS.filter((j) => j.keeper).map((j) => j.name), ["graduate", "ttl"]);
});

Deno.test("LITE_KEEPER=off: the indexer skips every keeper job and runs the rest", async () => {
  const run = async (keeper: string | undefined) => {
    jobRunsDb(false);
    const ran: string[] = [];
    const job = (name: string, signs = false) => ({ name, keeper: signs, run: () => (ran.push(name), Promise.resolve(name)) });
    const out = await withEnvAsync({ LITE_KEEPER: keeper }, () => runJobs([job("index"), job("graduate", true), job("settle"), job("ttl", true)], clock().now));
    return { ran, out };
  };
  const off = await run("off");
  assertEquals(off.ran, ["index", "settle"]);
  assertEquals([off.out.graduate, off.out.ttl], [{ skipped: "LITE_KEEPER=off" }, { skipped: "LITE_KEEPER=off" }]);
  assertEquals((await run(undefined)).ran, ["index", "graduate", "settle", "ttl"]);
  assertEquals((await run("on")).ran, ["index", "graduate", "settle", "ttl"]);
});

Deno.test("indexer budget: nothing starts after 45 s, nothing late after 40 s; a job not written yet is skipped", async () => {
  jobRunsDb(false);
  const c = clock();
  const ran: string[] = [];
  const job = (name: string, ms: number, late = false) => ({ name, late, run: () => (ran.push(name), c.advance(ms), Promise.resolve(name)) });
  const out = await runJobs([job("a", LATE_MS + 1_000), { name: "unwritten", run: null }, job("b", 0, true), job("c", 4_000), job("d", 0)], c.now);
  assertEquals(ran, ["a", "c"]);
  assertEquals(out, { a: "a", b: { skipped: "out of time after 41 s" }, c: "c", d: { skipped: "out of time after 45 s" }, ms: BUDGET_MS });
});

Deno.test("indexer cadence before migration 05: a periodic job runs in its period's first minute", async () => {
  jobRunsDb(false);
  const c = clock();
  const periodic = [{ name: "p", every: 10 * 60_000, run: () => Promise.resolve("ran") }];
  assertEquals((await runJobs(periodic, c.now)).p, "ran");
  c.advance(2 * 60_000);
  assertEquals((await runJobs(periodic, c.now)).p, undefined);
  c.advance(8 * 60_000);
  assertEquals((await runJobs(periodic, c.now)).p, "ran");
});

Deno.test("indexer with lite.job_runs: each run is recorded; a periodic job waits for its period", async () => {
  const c = clock();
  const recent = { p: new Date(c.now() - 5 * 60_000), q: new Date(c.now() - 9.6 * 60_000) };
  const inserted = jobRunsDb(true, recent);
  const out = await quiet(() =>
    runJobs([
      { name: "ok", run: () => Promise.resolve({ n: 2n }) },
      { name: "fails", run: () => Promise.reject(new Error("RPC down")) },
      { name: "p", every: 10 * 60_000, run: () => Promise.resolve("p") },
      { name: "q", every: 10 * 60_000, run: () => Promise.resolve("q") },
    ], c.now)
  );
  assertEquals([out.ok, out.fails, out.p, out.q], [{ n: 2n }, { error: "RPC down" }, undefined, "q"]);
  assertEquals(inserted.map(([job, , , ok, result]) => [job, ok, result]), [["ok", true, { n: "2" }], ["fails", false, { error: "RPC down" }], ["q", true, "q"]]);
});

Deno.test("the indexer records and answers each job's error, and every text a job returns, with its URLs stripped", async () => {
  // A job's error, or text it returns (the keeper's simulations, the reference prices' providers), can quote an RPC's,
  // a provider's or the database's URL, key or password included; lite.job_runs and the cron call's answer never keep one.
  const keyed = "https://user:FAKEKEY0123456789@rpc.example/v1";
  const inserted = jobRunsDb(true);
  const out = await quiet(() =>
    runJobs([
      { name: "rpc", run: () => Promise.reject(Object.assign(new Error(`error sending request for url (${keyed})`), { config: { url: keyed } })) },
      { name: "db", run: () => Promise.reject(new Error("connect ECONNREFUSED (postgres://lite_api:not-a-password@db.example.test:5432/postgres)")) },
      { name: "parts", run: () => Promise.resolve({ v2: { error: `${keyed} failed` }, errors: [`quotes: ${keyed}`], n: 2n }) },
      { name: "plain", run: () => Promise.reject(new Error("RPC down")) },
    ], clock().now)
  );
  // The errors runJobs answers: each one's message, URLs stripped; one without a URL as it was.
  assertEquals([out.rpc, out.db, out.plain], [
    { error: "error sending request for url (<url>" },
    { error: "connect ECONNREFUSED (<url>" },
    { error: "RPC down" },
  ]);
  assertEquals(inserted.map(([job, , , ok, result]) => [job, ok, result]), [
    ["rpc", false, { error: "error sending request for url (<url>" }],
    ["db", false, { error: "connect ECONNREFUSED (<url>" }],
    ["parts", true, { v2: { error: "<url> failed" }, errors: ["quotes: <url>"], n: "2" }],
    ["plain", false, { error: "RPC down" }],
  ]);
  const stored = Deno.inspect(inserted, { depth: 10 });
  for (const leak of ["FAKEKEY", "rpc.example", "not-a-password", "db.example.test"]) assert(!stored.includes(leak), `${leak} is not recorded`);
});

Deno.test("LITE_PRIVY_WALLETS: on by default on testnet, off on mainnet; anything but on or off reads as off, with one warning", () => {
  const warn = console.warn;
  const warnings: string[] = [];
  console.warn = (...args: unknown[]) => void warnings.push(args.join(" "));
  try {
    const read = (network: string, setting: string | undefined) =>
      withEnv({ LITE_NETWORK: network, LITE_PRIVY_WALLETS: setting }, () => env.privyWallets);
    assertEquals([read("testnet", undefined), read("mainnet", undefined)], [true, false]);
    assertEquals([read("mainnet", "on"), read("testnet", "off")], [true, false]);
    assertEquals([read("testnet", "yes"), read("testnet", "ON"), read("mainnet", "1")], [false, false, false]);
    assertEquals(warnings, ["LITE_PRIVY_WALLETS is on or off: read as off."]);
  } finally {
    console.warn = warn;
  }
});
