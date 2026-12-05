// The functions' environment (docs/DESIGN-stellar-parity.md §6.14). Numeric defaults come in pairs, testnet / mainnet.
import { NetworkConfig, networkByName, withDeployment } from "./networks.ts";

function read(name: string): string | undefined {
  const v = Deno.env.get(name);
  return v && v.trim() !== "" ? v.trim() : undefined;
}

function required(name: string): string {
  const v = read(name);
  if (!v) throw new Error(`${name} is not set`);
  return v;
}

/** This machine's names: 127.0.0.1, localhost and [::1], in any case. */
const LOOPBACK = new Set(["127.0.0.1", "localhost", "[::1]"]);

/** True when `hostname` (a URL's, as `new URL` gives it) is this machine: a local stack's Postgres or RPC, a test's
 *  stand-in. Any other name, an empty one included, is off this machine. */
export function isLoopbackHost(hostname: string): boolean {
  return LOOPBACK.has(hostname.toLowerCase());
}

/** True when the database URL `value` (`url`, as `new URL` parsed it) is on this machine: its hostname is
 *  (isLoopbackHost), and postgres.js dials that host and no other. postgres.js (3.4.7, src/index.js parseUrl) reads
 *  its hosts from the text after `://` up to the first `/` or `?`: what follows the first `@`, decoded, split on commas
 *  into the hosts it tries in turn. `new URL` reads its hostname after the last `@` and stops at a `#` too, so the two
 *  agree only when that host text holds no comma, `@` or `#`. Any of those, or a host text that doesn't decode, counts
 *  as off this machine. Used by both the LITE_DB_URL check (env.dbUrl) and the pool's TLS (db.ts tlsOption). */
export function databaseOnThisMachine(value: string, url: URL): boolean {
  if (!isLoopbackHost(url.hostname)) return false;
  const authority = value.slice(value.indexOf("://") + 3).split(/[?/]/)[0];
  let hosts: string;
  try {
    hosts = decodeURIComponent(authority.slice(authority.indexOf("@") + 1));
  } catch {
    return false;
  }
  return !/[,@#]/.test(hosts);
}

/** The sslmode and ssl values that let a connection go without TLS: postgres.js reads `sslmode` as `ssl` and
 *  connects in plain text on disable or false, and on prefer whenever the server declines TLS; allow is refused too,
 *  since libpq tools (psql) try plain text first with it. */
const NO_TLS = new Set(["disable", "allow", "prefer", "false"]);

/** LITE_DB_URL checked: a postgres URL, and one that leaves TLS on unless it is this machine's. No message includes
 *  the URL, which holds the role's password. */
function databaseUrl(): string {
  const value = required("LITE_DB_URL");
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    throw new Error("LITE_DB_URL is not a postgres URL");
  }
  if (url.protocol !== "postgres:" && url.protocol !== "postgresql:") throw new Error("LITE_DB_URL is not a postgres URL");
  if (databaseOnThisMachine(value, url)) return value;
  const modes = [...url.searchParams.getAll("sslmode"), ...url.searchParams.getAll("ssl")];
  if (modes.some((m) => NO_TLS.has(m.trim().toLowerCase()))) {
    throw new Error("LITE_DB_URL: a database off this machine is reached over TLS only (sslmode require or verify-full, or none)");
  }
  return value;
}

function networkName(): string {
  return read("LITE_NETWORK") ?? "testnet";
}

/** STELLAR_RPC_URL checked, or undefined when it is unset: the API's own RPC in place of the network's, often a
 *  provider's, whose key can sit in its path or as a user name and password. It must parse as a URL and be https, since
 *  every request to it (and any key in it) would otherwise cross the network in the clear: plain http only for a
 *  testnet RPC on this machine (isLoopbackHost: a local stack's, a test's stand-in). Off testnet it carries no user
 *  name or password. No message includes the value, which can hold the provider's key. It is the API's alone:
 *  /v1/config answers the network's keyless public RPC (phoneRpcUrl), never this one. */
function rpcOverride(): string | undefined {
  const value = read("STELLAR_RPC_URL");
  if (value === undefined) return undefined;
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    throw new Error("STELLAR_RPC_URL is not a URL");
  }
  const testnet = networkName() === "testnet";
  const localHttp = url.protocol === "http:" && testnet && isLoopbackHost(url.hostname);
  if (url.protocol !== "https:" && !localHttp) throw new Error("STELLAR_RPC_URL must be https (http only for a testnet RPC on this machine)");
  if (!testnet && (url.username !== "" || url.password !== "")) throw new Error("STELLAR_RPC_URL must carry no user name or password off testnet");
  return value;
}

/** How DyorHQ's sponsor signs (DyorHQ on Stellar, plan step 2): `local`, with SPONSOR_SECRET in these functions, as
 *  testnet always has; or `remote`, through the sponsor signing service (backend/sponsor-signer), which holds the hot
 *  key outside Supabase and signs only setups and starter swaps within its own limits. */
export type SponsorSigning =
  | { kind: "local" }
  | { kind: "remote"; url: string; token: string; publicKey: string };

/** The least length of SPONSOR_SIGNER_TOKEN, the secret the API and the signing service share (32 random bytes, hex,
 *  is 64). */
export const SIGNER_TOKEN_MIN = 32;

/** SPONSOR_SIGNER_URL and its companions, checked. Mainnet always signs through the service: SPONSOR_SIGNER_URL,
 *  SPONSOR_SIGNER_TOKEN and SPONSOR_PUBLIC_KEY are required there, and SPONSOR_SECRET is refused, so no sponsor key
 *  ever sits in Supabase. Testnet signs with SPONSOR_SECRET unless SPONSOR_SIGNER_URL is set (a stack rehearsing the
 *  service), and then never with both. The URL is https, plain http only for a testnet service on this machine, with
 *  no user name or password. No message quotes a value. */
function sponsorSigning(): SponsorSigning {
  const mainnet = networkName() === "mainnet";
  const value = read("SPONSOR_SIGNER_URL");
  if (value === undefined) {
    if (mainnet) throw new Error("SPONSOR_SIGNER_URL is not set (mainnet's sponsor signs through its signing service, never with a key in these functions)");
    return { kind: "local" };
  }
  if (read("SPONSOR_SECRET")) throw new Error("SPONSOR_SECRET must not be set with SPONSOR_SIGNER_URL: the sponsor's key stays in its signing service");
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    throw new Error("SPONSOR_SIGNER_URL is not a URL");
  }
  const localHttp = url.protocol === "http:" && !mainnet && isLoopbackHost(url.hostname);
  if (url.protocol !== "https:" && !localHttp) throw new Error("SPONSOR_SIGNER_URL must be https (http only for a testnet service on this machine)");
  if (url.username !== "" || url.password !== "") throw new Error("SPONSOR_SIGNER_URL must carry no user name or password");
  const token = required("SPONSOR_SIGNER_TOKEN");
  if (token.length < SIGNER_TOKEN_MIN) throw new Error(`SPONSOR_SIGNER_TOKEN must be at least ${SIGNER_TOKEN_MIN} characters`);
  const publicKey = required("SPONSOR_PUBLIC_KEY");
  if (!/^G[A-Z2-7]{55}$/.test(publicKey)) throw new Error("SPONSOR_PUBLIC_KEY must be a Stellar account address (G...)");
  return { kind: "remote", url: url.toString().replace(/\/$/, ""), token, publicKey };
}

/** A whole number from `name`, or the network's default. */
function count(name: string, testnet: number, mainnet: number): number {
  const v = read(name);
  if (v === undefined) return networkName() === "mainnet" ? mainnet : testnet;
  const n = Number(v);
  if (!Number.isSafeInteger(n) || n < 0) throw new Error(`${name} must be a whole number`);
  return n;
}

/** The largest value a Postgres int holds. */
export const PG_INT_MAX = 2_147_483_647;

/** count() for a setting that reaches Postgres as an int (a rate ceiling sent as `::int[]` to lite.take_rates, the
 *  daily ticket budget sent as `::int` to lite.reserve_media_upload): above PG_INT_MAX it throws too, naming the
 *  variable and the bound but never the value, so checkEnv refuses it at start. Otherwise Postgres would refuse every
 *  statement that carries it (22003 integer out of range): a ceiling's class would answer 429 rate_limited on every
 *  request for as long as the setting stays, and every upload ticket 500. */
function intCount(name: string, testnet: number, mainnet: number): number {
  const n = count(name, testnet, mainnet);
  if (n > PG_INT_MAX) throw new Error(`${name} must be a whole number, at most ${PG_INT_MAX}`);
  return n;
}

function activation(): "friendbot" | "sponsored" {
  const net = networkName();
  const v = read("LITE_ACTIVATION") ?? "sponsored";
  if (v !== "friendbot" && v !== "sponsored") throw new Error("LITE_ACTIVATION is friendbot or sponsored");
  if (net === "mainnet" && v !== "sponsored") throw new Error("LITE_ACTIVATION: mainnet accounts are always sponsored");
  return v;
}

/** Off testnet, settings meant for the local stack are refused. */
function localOnly(name: string): string | undefined {
  const v = read(name);
  if (v !== undefined && networkName() !== "testnet") throw new Error(`${name} is for the local testnet stack only`);
  return v;
}

let keeperWarned = false;
let keeperSharedWarned = false;
const ignoredWarned = new Set<string>();

/** A QA override, which only testnet takes: off testnet it is ignored, with one warning per variable. */
function testnetOverride(name: string): string | undefined {
  const v = read(name);
  if (v === undefined || networkName() === "testnet") return v;
  if (!ignoredWarned.has(name)) {
    ignoredWarned.add(name);
    console.warn(`${name} is set but ignored: it applies on testnet only.`);
  }
  return undefined;
}

/** A session lifetime in seconds: `fallback`, or on testnet `name` when set, which must be at least `min`. */
function lifetime(name: string, fallback: number, min: number): number {
  const v = testnetOverride(name);
  if (v === undefined) return fallback;
  const n = Number(v);
  if (!Number.isSafeInteger(n) || n < min) throw new Error(`${name} must be a whole number of seconds, at least ${min}`);
  return n;
}

/** The shortest LITE_JWT_SECRET taken (env.jwtSecret). */
export const JWT_SECRET_MIN = 32;

/** Lazy, so importing a module never needs secrets that its code path doesn't use (tests, scripts). */
export const env = {
  /** LITE_NETWORK (default testnet; any other name throws), with LITE_DEPLOYMENT's contracts, LITE_ACTIVATION and
   *  STELLAR_RPC_URL applied. A STELLAR_RPC_URL that isn't a URL, isn't https (plain http is taken only for a testnet
   *  RPC on this machine) or, off testnet, carries a user name or password throws, naming the variable but never its
   *  value (rpcOverride), so the functions refuse to start (checkEnv). */
  get network(): NetworkConfig {
    const base = networkByName(networkName());
    const net = { ...withDeployment(base, this.deployment), activation: activation() };
    // On testnet a local stack can lower the starter's cap (local-stack.sh --starter-fallback), so its Soroswap route's
    // fee-bump doesn't fit and the build takes its SDEX route, as a surge would on mainnet.
    const starterCap = testnetOverride("LITE_STARTER_INNER_FEE_MAX");
    if (starterCap !== undefined) {
      if (!/^[1-9][0-9]{0,8}$/.test(starterCap)) throw new Error("LITE_STARTER_INNER_FEE_MAX must be a whole number of stroops");
      net.feePolicy = { ...net.feePolicy, starterInnerFeeMax: BigInt(starterCap) };
    }
    // Testnet has no user fee ceilings; a test can hold user-paid steps to mainnet's (LITE_FEE_CEILINGS=mainnet), to
    // exercise that path before mainnet. local-stack.sh doesn't pass it, so a local stack can't yet.
    const ceilings = testnetOverride("LITE_FEE_CEILINGS");
    if (ceilings !== undefined) {
      if (ceilings !== "mainnet") throw new Error("LITE_FEE_CEILINGS must be mainnet");
      const mainnet = networkByName("mainnet").feePolicy;
      net.feePolicy = { ...net.feePolicy, userCaps: mainnet.userCaps, planMaxFee: mainnet.planMaxFee };
    }
    const rpc = rpcOverride();
    return rpc ? { ...net, rpcUrl: rpc } : net;
  },
  /** The contracts' deployment (deployments/index.ts): the network's own, or testnet-qa. */
  get deployment(): string {
    return read("LITE_DEPLOYMENT") ?? networkName();
  },
  /** sponsored (the default on every network): DyorHQ sets an account up with 0 XLM, its reserves and USDC's paid once;
   *  or on testnet friendbot: Friendbot funds a new account instead. */
  get activation(): "friendbot" | "sponsored" {
    return activation();
  },
  /** Whether DyorHQ offers a mainnet account its one starter swap into XLM (DESIGN-stellar-native §2.4): always on
   *  mainnet; on testnet only where a local stack rehearses it (LITE_STARTER_SWAP=1), since testnet has Friendbot. */
  get starterSwap(): boolean {
    if (this.network.name === "mainnet") return true;
    return read("LITE_STARTER_SWAP") === "1";
  },
  /** The key the API signs access tokens (auth.ts) and local upload tokens (localmedia.ts) with, and keys its per-IP
   *  and per-account rate counts (ratelimit.ts) and per-IP daily sponsorship count (sponsor.ts) by (rotating it
   *  restarts those; the ceilings over every caller and the other sponsorship limits keep counting): at least 32
   *  characters, so that none of those is signed or keyed with a short one. Missing or shorter throws, naming the
   *  variable but never its value or its length, so the API refuses to start (checkEnv).
   *  backend/scripts/new-testnet-secrets.ts writes and rotates (--rotate-jwt) one of 48 characters. */
  get jwtSecret(): string {
    const secret = required("LITE_JWT_SECRET");
    if (secret.length < JWT_SECRET_MIN) throw new Error(`LITE_JWT_SECRET must be at least ${JWT_SECRET_MIN} characters`);
    return secret;
  },
  /** The access token's lifetime: an hour (§5.9). LITE_JWT_TTL_S shortens it on testnet, for QA of renewal
   *  (local-stack.sh --short-sessions): at least 60 s. */
  get jwtTtlS(): number {
    return lifetime("LITE_JWT_TTL_S", 3600, 60);
  },
  /** A refresh token's lifetime: 30 days from issue, a refresh's successor 30 days of its own (§5.9).
   *  LITE_REFRESH_TTL_S shortens it on testnet: at least 120 s. */
  get refreshTtlS(): number {
    return lifetime("LITE_REFRESH_TTL_S", 30 * 86_400, 120);
  },
  /** Whether a first sign-in needs an invite code: never on testnet (owner decision 2026-10-14), always on mainnet.
   *  LITE_INVITE_REQUIRED (1 or 0) sets it on testnet, for QA of either mode. */
  get inviteRequired(): boolean {
    const v = testnetOverride("LITE_INVITE_REQUIRED");
    if (v === undefined) return networkName() !== "testnet";
    if (v === "1" || v === "true") return true;
    if (v === "0" || v === "false") return false;
    throw new Error("LITE_INVITE_REQUIRED is 1 or 0");
  },
  /** LITE_KEEPER (on, the default, or off): off, the indexer skips every job that signs with the keeper's or the
   *  sponsor's key, so a package's local stack never races the shared keys (§6.17). */
  get keeperEnabled(): boolean {
    const v = read("LITE_KEEPER") ?? "on";
    if (v !== "on" && v !== "off") throw new Error("LITE_KEEPER is on or off");
    return v === "on";
  },
  /** The sponsor's key, where these functions sign for it (sponsorSigning `local`: testnet). Mainnet never holds it. */
  get sponsorSecret(): string {
    if (networkName() === "mainnet") throw new Error("SPONSOR_SECRET is not used on mainnet: the sponsor signs through its signing service (SPONSOR_SIGNER_URL)");
    return required("SPONSOR_SECRET");
  },
  /** How the sponsor signs: in these functions (testnet) or through its signing service (mainnet). */
  get sponsorSigning(): SponsorSigning {
    return sponsorSigning();
  },
  /** Where the sponsor alerts go (lite-indexer/jobs/sponsor_watch.ts): an https webhook that takes a JSON POST of {text}, such as
   *  a Slack or Discord incoming webhook. Unset, alerts are only logged. Never quoted. */
  get alertWebhook(): string | undefined {
    const value = read("LITE_ALERT_WEBHOOK");
    if (value === undefined) return undefined;
    let url: URL;
    try {
      url = new URL(value);
    } catch {
      throw new Error("LITE_ALERT_WEBHOOK is not a URL");
    }
    if (url.protocol !== "https:") throw new Error("LITE_ALERT_WEBHOOK must be https");
    return value;
  },
  /** SOROSWAP_API_KEY: the Soroswap aggregator API's key (soroswap.ts), an Edge Function secret of the Supabase project
   *  that runs these functions; DyorHQ's partner fee is set on it in Soroswap's console. Unset, Swap uses its own
   *  venues only (mainnet-env-check.ts lists it as needed on mainnet). Never logged, returned or quoted in an error. */
  get soroswapApiKey(): string | undefined {
    const value = read("SOROSWAP_API_KEY");
    if (value === undefined) return undefined;
    if (value.length < 16 || value.length > 512 || /\s/.test(value)) throw new Error("SOROSWAP_API_KEY doesn't look like an API key (16 to 512 characters, no spaces)");
    return value;
  },
  /** LITE_SPONSOR_WATCH (on or off): whether the indexer watches the sponsor (lite-indexer/jobs/sponsor_watch.ts). On
   *  unless set on mainnet, off unless set on testnet. */
  get sponsorWatchEnabled(): boolean {
    const v = read("LITE_SPONSOR_WATCH") ?? (networkName() === "mainnet" ? "on" : "off");
    if (v !== "on" && v !== "off") throw new Error("LITE_SPONSOR_WATCH is on or off");
    return v === "on";
  },
  /** Sponsorships failed or released in the last hour at which the sponsor watch alerts (a run of refusals or failed
   *  sends: something on the sponsor's side is wrong, or someone is probing it). */
  get sponsorRefusalAlert(): number {
    return count("LITE_SPONSOR_REFUSAL_ALERT", 20, 20);
  },
  /** Pays protocol upkeep: graduation and TTL (§4.7). Set, it is always the keeper's key: never the
   *  sponsor's in its place, and on testnet a KEEPER_SECRET equal to SPONSOR_SECRET is warned about (keeper sends and
   *  sponsored activations would share one sequence number). Unset, testnet falls back to the sponsor with one warning;
   *  mainnet needs its own key. */
  get keeperSecret(): string {
    const keeper = read("KEEPER_SECRET");
    if (networkName() === "mainnet") {
      if (!keeper) throw new Error("KEEPER_SECRET is not set (mainnet needs a keeper key of its own)");
      if (keeper === read("SPONSOR_SECRET")) throw new Error("KEEPER_SECRET must differ from SPONSOR_SECRET on mainnet");
      return keeper;
    }
    if (keeper) {
      if (!keeperSharedWarned && keeper === read("SPONSOR_SECRET")) {
        keeperSharedWarned = true;
        console.warn("KEEPER_SECRET is the sponsor's key: keeper sends and sponsored activations share one sequence number (testnet only).");
      }
      return keeper;
    }
    if (!keeperWarned) {
      keeperWarned = true;
      console.warn("KEEPER_SECRET is not set: the sponsor pays protocol upkeep (testnet only). Set a keeper key of its own.");
    }
    return this.sponsorSecret;
  },
  /** The lite_api role's connection (migration 20261013000004), and nothing else: never the project's full-access
   *  SUPABASE_DB_URL, which bypasses RLS and reaches every schema. A database off this machine is reached over TLS
   *  only: a URL whose sslmode (or ssl) is disable, allow, prefer or false is refused there, and the pool asks for TLS
   *  whatever the URL says (db.ts tlsOption). This machine's database (a local stack's) is reached as its URL says.
   *  Missing, not a postgres URL, or turning TLS off, the functions refuse to start (checkEnv). */
  get dbUrl(): string {
    return databaseUrl();
  },
  get supabaseUrl(): string | undefined {
    return read("SUPABASE_URL");
  },
  get serviceRoleKey(): string | undefined {
    return read("SUPABASE_SERVICE_ROLE_KEY");
  },
  /** The key the cron job and the local stack's loop sign their calls to lite-indexer with, and the indexer checks them
   *  with (_shared/cron.ts): the same value as the Vault secret lite_cron_secret. It is never sent in a request.
   *  Unset, the indexer refuses every call. */
  get cronSecret(): string | undefined {
    return read("LITE_CRON_SECRET");
  },
  /** Whether accounts that sign in with Privy (Apple, Google, an email code, a Privy passkey) may use Stellar: their
   *  phone makes and signs with a Privy wallet of their own, talking to Privy itself; this API only says whether
   *  (`/v1/config` `privyWallets`). LITE_PRIVY_WALLETS on or off, the owner's switch: on by default on testnet, off on
   *  mainnet until the owner turns it on. Any other value reads as off, with one warning, so a typo never opens it. */
  get privyWallets(): boolean {
    const v = read("LITE_PRIVY_WALLETS");
    if (v === undefined) return networkName() !== "mainnet";
    if (v === "on" || v === "off") return v === "on";
    if (!ignoredWarned.has("LITE_PRIVY_WALLETS")) {
      ignoredWarned.add("LITE_PRIVY_WALLETS");
      console.warn("LITE_PRIVY_WALLETS is on or off: read as off.");
    }
    return false;
  },
  /** Sponsored activations per UTC day. */
  get sponsorActivationsPerDay(): number {
    return count("LITE_SPONSOR_ACTIVATIONS_PER_DAY", 1000, 200);
  },
  /** Sponsored starter swaps per UTC day. */
  get sponsorStartersPerDay(): number {
    return count("LITE_SPONSOR_STARTERS_PER_DAY", 1000, 200);
  },
  /** Sponsorships per hashed IP per UTC day. */
  get sponsorPerIpPerDay(): number {
    return count("LITE_SPONSOR_PER_IP_PER_DAY", 5, 3);
  },
  /** The sponsor's fees per kind per UTC day, in stroops. */
  get sponsorDailyFeeCap(): bigint {
    return BigInt(count("LITE_SPONSOR_DAILY_FEE_CAP", 1_000_000_000, 200_000_000));
  },
  /** Everything the sponsor account pays per UTC day (setups and starter swaps), any address, in stroops: 5,000 XLM on
   *  testnet, 500 on mainnet. Above it, nothing more is sponsored until tomorrow. */
  get sponsorDailyCeiling(): bigint {
    return BigInt(count("LITE_SPONSOR_DAILY_CEILING", 50_000_000_000, 5_000_000_000));
  },
  /** Attempts per address and kind. */
  get sponsorMaxAttempts(): number {
    return count("LITE_SPONSOR_MAX_ATTEMPTS", 3, 3);
  },
  /** The ops job warns below these balances, in XLM. */
  get sponsorMinXlm(): number {
    return count("LITE_SPONSOR_MIN_XLM", 100, 100);
  },
  get keeperMinXlm(): number {
    return count("LITE_KEEPER_MIN_XLM", 100, 100);
  },
  /** Ceilings per UTC minute over every caller and every instance together (ratelimit.ts RATE_CLASSES), on top of each
   *  caller's own limit: sign-in's challenges and verifies, quotes (and previews), plan builds, upload tickets,
   *  metadata writes, the reads of a v2 launch's live state that simulate (signed in, and not), and five other reads
   *  when they reach the RPC or Horizon (the asset search, holdings, account, Earn positions and My Launchpad; signed
   *  in, and not), and public profile reads. 0 closes that class of route until it is raised again (each answers 429 rate_limited; a
   *  launch's state, that side of the route; the live reads, the requests that would reach the chain). A value that
   *  isn't a whole number, or is above a Postgres int (PG_INT_MAX: each is sent to lite.take_rates as an int), refuses
   *  to start (checkEnv), naming the variable but never the value. */
  get rateAuthGlobal(): number {
    return intCount("LITE_RATE_AUTH_GLOBAL", 600, 300);
  },
  get rateQuoteGlobal(): number {
    return intCount("LITE_RATE_QUOTE_GLOBAL", 600, 600);
  },
  get rateBuildGlobal(): number {
    return intCount("LITE_RATE_BUILD_GLOBAL", 600, 600);
  },
  get rateUploadGlobal(): number {
    return intCount("LITE_RATE_UPLOAD_GLOBAL", 120, 60);
  },
  /** POST /v1/launches/metadata's writes over every caller, beside each account's own 10 a minute (ratelimit.ts
   *  `metadata`). Each write puts one public JSON object in lite-media (launches/<address>/<uuid>.json, about 3 KB at
   *  most: a 500-character description, three links of 200 and the image's URL) and one lite.launch_metadata row,
   *  outside the bucket's daily ticket and byte budgets (LITE_MEDIA_*_PER_DAY count upload tickets only). A launch
   *  writes its metadata once, before its create, and again only when the user goes back and changes it or the write
   *  is retried; it takes at most one upload ticket for its picture beside it. So it is sized as upload tickets are:
   *  120 a minute on testnet and 60 on mainnet, each far above how many coins an invited beta launches a minute, and at
   *  most about 170,000 objects (some 500 MB) a day on testnet, 86,000 on mainnet, if something fills it every minute.
   *  When it is full, every metadata write answers 429 rate_limited until the UTC minute ends; it is refused the same
   *  way when the counter can't answer. 0 closes the route. */
  get rateMetadataGlobal(): number {
    return intCount("LITE_RATE_METADATA_GLOBAL", 120, 60);
  },
  /** GET /v1/launches/:token/state's requests with a session that simulate, over every caller: every one of them, since
   *  each has a viewer (the session's account), whose own reads run every time (launchpad_v2.ts launchStateV2). A
   *  counted request runs 3 simulations when the launch's launch-wide reads are kept (15 s per launch, shared by every
   *  caller) and up to 11 when they are read anew (7 or 8, and the viewer's 3), so a full minute runs at most 11 times
   *  the ceiling. 1,200 a minute on both networks: at most about 13,200 simulations a minute (220 a second) from this
   *  class, far fewer when people watch the same launches. Each simulation can reach the RPC twice: one that hasn't
   *  answered within 2 s is sent again (stellar.ts hedged), so when the RPC is slow the worst case in RPC calls is up
   *  to twice those figures, about 26,400 a minute (440 a second). Size the ceiling against that, within what the
   *  API's RPC allows: a throttled RPC fails every quote and build too.
   *
   *  What the phone asks for: it sends its session whenever it holds one, so nearly every read it makes counts here. A
   *  coin's page reads it every 20 s while the page is open and the app active (StellarLaunchDetailView's refresh), 3 a
   *  minute, and once more for a pull to refresh or after an action; My Launchpad, each time it opens or is pulled
   *  down, reads one per v2 coin held or created, within seconds (StellarLaunchpadProfileView's readStates, 4 at a
   *  time; launchpad/me lists up to 200 of each); an account's own 120 a minute (the session class) keeps one account
   *  below 120. So 1,200 covers about 40 people active at once who each open My Launchpad once a minute with 25 v2
   *  coins and keep a coin's page open (28 a minute each), or 10 accounts at their own 120: well above an invited
   *  beta's use, on testnet and at mainnet's invited start. 600 covered half that, and 5 accounts with 120 v2 coins
   *  each pulling My Launchpad down filled it.
   *
   *  A request is counted before anything is read, so one over the ceiling costs nothing; when it is full, every
   *  signed-in read answers 429 rate_limited until the UTC minute ends. 0 closes the route to requests with a session,
   *  before anything is read. Requests without a session count against LITE_RATE_STATE_PUBLIC_GLOBAL instead, so they
   *  can't fill this one. Raise it as use grows, within the RPC's allowance. */
  get rateStateGlobal(): number {
    return intCount("LITE_RATE_STATE_GLOBAL", 1_200, 1_200);
  },
  /** GET /v1/launches/:token/state's requests without a session that simulate, over every caller: those with ?address=
   *  (the viewer's own reads run every time), and those without one whose launch's launch-wide reads aren't kept (15 s
   *  per launch in each isolate, shared by every caller, the owner's reads included) or being read. One without
   *  ?address= answered from what was kept counts nothing. The same simulations per counted request as
   *  LITE_RATE_STATE_GLOBAL (3, or up to 11 when the launch-wide reads are read anew), so 600 a minute on both networks
   *  runs at most about 6,600 simulations a minute (110 a second), on top of that class's; each can reach the RPC twice
   *  when it holds past 2 s (stellar.ts hedged), so up to about 13,200 RPC calls a minute (220 a second) when the RPC
   *  is slow. Size it against that, as the signed-in one.
   *
   *  Who reads without a session: the phone sends one whenever it holds one, so these are phones signed out (with
   *  ?address= when they had signed in on that phone: counted on every read, 3 a minute for an open coin's page) and
   *  anyone reading the API directly. 600 covers about 200 signed-out phones each keeping a coin's page open, or, for
   *  views without ?address=, about 150 launches watched at once by one isolate: a launch's reads are read anew at most
   *  4 times a minute in each isolate, however many watch it there, so with N isolates serving the API up to 4 × N
   *  times a minute, and the launches covered divide by N.
   *
   *  Its own ceiling, apart from the signed-in one, so anonymous traffic can't use up signed-in users' share: when it is
   *  full, the public reads that simulate answer 429 rate_limited until the UTC minute ends, while signed-in requests
   *  and public views answered from what was kept go on answering. 0 closes the public view: every request without a
   *  session answers 429 rate_limited before anything is read, one that would be answered from what was kept included
   *  (ratelimit.ts refuseIfClosed); so does a value that can't be read when a request comes (one changed after start). */
  get rateStatePublicGlobal(): number {
    return intCount("LITE_RATE_STATE_PUBLIC_GLOBAL", 600, 600);
  },
  /** Five reads that reach the RPC or Horizon for their answer, with a session, over every caller (ratelimit.ts `live`,
   *  liveCount): the asset search, holdings, account, Earn positions and My Launchpad, each counted once, just before
   *  its first read that reaches the chain, never for an answer given entirely from what the API kept. What counts,
   *  and the most one counted request can cost (each simulation can reach the RPC twice: one that hasn't answered
   *  within 2 s is sent again, stellar.ts hedged; Horizon's reads and Blend's ledger-entry reads are sent once):
   *  - GET /v1/holdings, every request: Horizon's account read (and the RPC's account entry when Horizon can't answer);
   *    for each Blend pool, the pool read anew and the account's positions (a few ledger-entry reads, the pool's
   *    metadata at most once a minute); one balance() simulation per launch token the account holds or traded, up to
   *    500 of them, 50 at once (up to 1,000 RPC calls); and up to 5 issuers' stellar.toml for trustlines
   *    lite.asset_directory doesn't hold yet (kept a week).
   *  - GET /v1/account, every request: Horizon's account read and one balance() simulation per launch token held or
   *    traded, up to 50 (up to 100 RPC calls).
   *  - GET /v1/earn/positions, where the network has Blend pools (testnet's one; mainnet has none, so it counts
   *    nothing there): each pool read anew and the account's positions.
   *  - GET /v1/launchpad/me, when a coin the user created has no curve this isolate read in the last 30 s: one
   *    get_curve simulation per created coin not kept, up to 200 (up to 400 RPC calls).
   *  - GET /v1/assets, every search that reads the chain (with a session, every search: the account's balances and
   *    trustlines on Horizon each time): for a contract id the registry, the listed launches and the launch index don't
   *    answer, the token's symbol(), name() and decimals() (3 simulations) unless this isolate kept them, then, for a
   *    token contract, the account's balance() of it (a fourth), or for a classic asset's contract its supply on
   *    Horizon (one read): up to 8 RPC calls; for an issuer's G…, up to 3 pages of its listing and past those its own
   *    word of its assets (its account and stellar.toml, 2 pages of operations, up to 30 assets' supply); for an exact
   *    CODE:G…, its supply; and up to 5 issuers' stellar.toml for names lite.asset_directory doesn't hold (kept a
   *    week): about 50 Horizon and stellar.toml requests at most, for an issuer search.
   *  An account holding a few launch tokens costs a handful of calls a request; the large figures are for accounts
   *  that hold or created hundreds (anyone can send a launch token to any account, so size against them too). The
   *  other GET routes that read the chain are not counted here, nor against any ceiling over every caller: they count
   *  in their base class alone and go through when the counter can't answer (GET /v1/portfolio's Earn positions, an
   *  owner's launch page and its fresh curve, recipient checks, transaction status, on-chain activity).
   *
   *  What the phone asks for: it sends its session whenever it holds one, so these are owner's views, each counted.
   *  Home reads the account and the holdings every 30 s while it is on screen and the app active
   *  (StellarHomeModel.poll: 4 a minute); Earn reads Blend's markets (public, not counted), the positions, the holdings
   *  and the account every 30 s (StellarEarnModel.poll: 6 a minute on testnet, 4 on mainnet); a settled action reads
   *  the account, the holdings and the positions once (LiteStore.refreshAfterSettle: 3); a pull reads Home's or Earn's
   *  again; Portfolio reads the holdings when it opens without them or is pulled, and My Launchpad (each open or pull)
   *  and Portfolio (once a session, and each pull) read launchpad/me, counted only when a created coin's curve is older
   *  than 30 s. A busy minute for one person (Earn open, an action, a pull, My Launchpad) is about 15; an account's own
   *  120 a minute (the session class) keeps one account below 120. 2,400 a minute on both networks covers about 160
   *  people in such a busy minute at once, about 400 keeping Earn open or 600 keeping Home open, or 20 accounts at
   *  their own 120: an invited beta's 40 people active at once ask about 600 at their busiest (a quarter of it) and 240
   *  while they watch (a tenth), on testnet and at mainnet's invited start. Full, it lets through 2,400 such requests a
   *  minute: for accounts holding five launch tokens each, about 12,000 simulations a minute (up to about 24,000 RPC
   *  calls when each is sent again), about as much as a full LITE_RATE_STATE_GLOBAL, and more only for accounts that
   *  hold or created hundreds. Size it against that, within what the API's RPC allows (a throttled RPC fails every
   *  quote and build too). When signed-in Home or Earn reads start answering 429 rate_limited, this is the setting to
   *  raise first.
   *
   *  When it is full, the signed-in reads that would reach the chain answer 429 rate_limited until the UTC minute ends,
   *  with nothing read there (the phone keeps the figures it showed, marks that read failed and reads again on its next
   *  poll), while answers given entirely from what the API kept still answer and requests without a session count
   *  against LITE_RATE_LIVE_PUBLIC_GLOBAL instead. They are refused the same way when the counter can't answer,
   *  migration 20261121000017 not yet applied included. 0 refuses every signed-in read that would reach the chain. */
  get rateLiveGlobal(): number {
    return intCount("LITE_RATE_LIVE_GLOBAL", 2_400, 2_400);
  },
  /** The same five reads without a session, over every caller (ratelimit.ts `live_public`): a public view of
   *  GET /v1/holdings or GET /v1/account whose 15 s copy (per address, in each isolate) this isolate doesn't hold,
   *  every public view of GET /v1/earn/positions where the network has Blend pools, and a GET /v1/assets search that
   *  reads the chain: every one with ?address= (the account's trustlines), and without it a G…, an exact CODE:G… or a
   *  contract id as above (launchpad/me needs a session). The public views read no launch token's balance live (the
   *  indexed ones), so a public holdings or account view costs at most Horizon's account read, up to 5 issuers'
   *  stellar.toml (kept a week) and, per Blend pool, the account's positions (the pool's own copy is kept a minute). A
   *  contract search costs its 3 simulations and then either one more, the balance() of a token contract for the
   *  account ?address= names (a caller that names one; the phone's search sheet names none), or, for a classic asset's
   *  contract or without ?address=, one Horizon read: up to 8 RPC calls with ?address=, up to 6 and a Horizon read
   *  without. Full, that is about 1,200 Horizon reads a minute, or, if every request were a contract search, 4,800
   *  simulations (up to 9,600 RPC calls) with ?address= and 3,600 (up to 7,200) without.
   *
   *  Who reads without a session: a passkey account that holds none (its reads never prompt: the phone asks for the
   *  public view of its own address), a phone signed out that keeps its address, the search sheet (which always asks
   *  the public view with no account: only a pasted contract id, G… or CODE:G… counts, never text), and anyone reading
   *  the API directly. Home's 30 s poll misses the 15 s copy every time, so such a phone counts like a signed-in one: 4
   *  a minute on Home, 6 on Earn on testnet. 1,200 a minute on both networks covers about 200 of them keeping Earn
   *  open, or 300 keeping Home open: far more than an invited beta's phones without a session.
   *
   *  Its own ceiling, apart from the signed-in one, so anonymous traffic can't use up signed-in users' share: when it
   *  is full, the public reads that would reach the chain answer 429 rate_limited until the UTC minute ends, while
   *  signed-in requests and public views answered entirely from the 15 s copy, the isolate's copy of a contract's name
   *  or the index (an asset search with no account) go on answering. Refused the same way when the counter can't
   *  answer. 0 refuses every public read that would reach the chain. */
  get rateLivePublicGlobal(): number {
    return intCount("LITE_RATE_LIVE_PUBLIC_GLOBAL", 1_200, 1_200);
  },
  /** GET /v1/profiles' batched reads of public profiles over every caller, with a session or without one (ratelimit.ts
   *  `profile_read`), beside each caller's own base class (120 a minute per IP without a token, 120 per account with
   *  one) and, without a token, 60 a minute per IP group (`profile_read_public`). Each read is one database statement
   *  over at most 50 addresses by their key, never the chain. The phone keeps each profile 5 minutes and asks for the
   *  ones it lacks together, one request per 50 addresses within a short window, so a person browsing the board, a
   *  launch's trades and its holders asks a few a minute. 3,000 a minute on both networks covers some 300 people
   *  browsing at once, far above an invited beta's. Counted before the read; when it is full, every profile read
   *  answers 429 rate_limited until the UTC minute ends, and the phone shows short addresses meanwhile. Refused the
   *  same way when the counter can't answer. 0 closes the route. */
  get rateProfileReadGlobal(): number {
    return intCount("LITE_RATE_PROFILE_READ_GLOBAL", 3_000, 3_000);
  },
  /** lite-media's upload tickets per UTC day over every address together, on top of each address's own 50 and its 10
   *  open at once (media.ts). Each ticket of the day counts once it is issued, except one that ended missing (its URL
   *  expired with nothing stored), which gives its place back. Past it, POST /v1/media/upload-url answers 429
   *  upload_budget with detail.reason 'bucket' until a place comes back or the next UTC day. Sent to
   *  lite.reserve_media_upload as an int, so above PG_INT_MAX it refuses to start (checkEnv). */
  get mediaUploadsPerDay(): number {
    return intCount("LITE_MEDIA_UPLOADS_PER_DAY", 1000, 1000);
  },
  /** The bytes those tickets may hold per UTC day over every address together: 2 GiB. Each ticket counts what it holds
   *  or may still hold: one still issued, or rejected, what it declared or what was stored, whichever is more; one
   *  verified, the bytes stored; one that ended missing, nothing. (Each address's own 200 MB counts every ticket of its
   *  day at what it declared or stored, whatever became of it.) Past it, 429 upload_budget with detail.reason 'bucket'.
   *  A BigInt, sent as a bigint, since 2 GiB is past a Postgres int: any whole number up to 2^53 is taken. */
  get mediaBytesPerDay(): bigint {
    return BigInt(count("LITE_MEDIA_BYTES_PER_DAY", 2_147_483_648, 2_147_483_648));
  },
  /** Lets the indexer clear its tables off testnet when the contracts change (lite-indexer/jobs/reset.ts). */
  get indexerAllowReset(): boolean {
    return read("LITE_INDEXER_ALLOW_RESET") === "1";
  },
  /** The local stack's stand-in for Storage: where uploads are kept, and the public base they are served from. */
  get localStorageDir(): string | undefined {
    return localOnly("LITE_LOCAL_STORAGE_DIR");
  },
  get publicBase(): string | undefined {
    return localOnly("LITE_PUBLIC_BASE");
  },
  get mediaBucket(): string {
    return read("LITE_MEDIA_BUCKET") ?? "lite-media";
  },
  /** The oldest app build /v1/config lets in (`minBuild`; older builds are asked to update): LITE_MIN_BUILD, a build
   *  number written as plain digits (1 to 999999999, no sign, decimal point, exponent, leading zero or other text),
   *  or 1 when unset. Anything else throws, naming the variable, so a typo refuses to start (checkEnv) instead of
   *  reading as no minimum: the general count() would take "1e3" or "0x22", and Number() reads "abc" as NaN. */
  get minBuild(): number {
    const v = read("LITE_MIN_BUILD");
    if (v === undefined) return 1;
    if (!/^[1-9][0-9]{0,8}$/.test(v)) throw new Error("LITE_MIN_BUILD must be a whole number (a build number, at least 1)");
    return Number(v);
  },
};

/** The settings the functions check before serving (lite and lite-indexer, when run): a missing, unsafe or malformed
 *  one throws here, naming the variable, so the function refuses to start instead of failing request by request. With
 *  `sessions` (the API, lite/index.ts; the indexer reads no session key): LITE_JWT_SECRET, set and at least 32
 *  characters (env.jwtSecret), named but never its value or length. For both: the database URL: the lite_api role's, a
 *  postgres URL, over TLS off this machine (env.dbUrl); the network and its RPC: a known LITE_NETWORK and deployment,
 *  and a STELLAR_RPC_URL that is https, plain http only for a testnet RPC on this machine, with no user name or password
 *  off testnet (env.network); the minimum app build, a whole number
 *  (env.minBuild); and every ceiling, each a whole number when set: the rate ceilings over every caller
 *  (LITE_RATE_AUTH_GLOBAL, _QUOTE_GLOBAL, _BUILD_GLOBAL, _UPLOAD_GLOBAL, _METADATA_GLOBAL, _STATE_GLOBAL,
 *  _STATE_PUBLIC_GLOBAL, _LIVE_GLOBAL, _LIVE_PUBLIC_GLOBAL and _PROFILE_READ_GLOBAL), read when a request is counted,
 *  and lite-media's daily budgets over every user (LITE_MEDIA_UPLOADS_PER_DAY and _BYTES_PER_DAY), read when an upload
 *  ticket is issued. Those
 *  sent to Postgres as an int (the rate ceilings and LITE_MEDIA_UPLOADS_PER_DAY) are also at most PG_INT_MAX. A value
 *  such as "600/min", "60.5", "600 x" or "3000000000" would otherwise pass here and make every request on those routes
 *  fail. A rate ceiling that still can't be read when a request is counted (one changed after start) is handled there,
 *  as a counter that can't answer is (ratelimit.ts takeRates); the state ceilings are also read at the start of their
 *  route's handler (ratelimit.ts refuseIfClosed), where one that can't be read, or 0, closes its side of the route. */
export function checkEnv(opts: { sessions?: boolean } = {}): void {
  if (opts.sessions) env.jwtSecret;
  env.dbUrl;
  env.network;
  env.minBuild;
  env.rateAuthGlobal;
  env.rateQuoteGlobal;
  env.rateBuildGlobal;
  env.rateUploadGlobal;
  env.rateMetadataGlobal;
  env.rateStateGlobal;
  env.rateStatePublicGlobal;
  env.rateLiveGlobal;
  env.rateLivePublicGlobal;
  env.rateProfileReadGlobal;
  env.mediaUploadsPerDay;
  env.mediaBytesPerDay;
}
