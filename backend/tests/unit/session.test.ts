// Sessions without gating (docs/DESIGN-stellar-parity.md §5.9, §6.18; §12.5): a new challenge drops the address's
// spent and expired challenges, but every unused one within its 5 minutes still signs in; verify hands out a refresh
// token that starts a family; a refresh spends it and hands out its successor; presenting a spent token revokes the
// family, its successor included; unknown, expired and revoked tokens get refresh_invalid and revoke nothing; a revoked
// tester gets 403 and the family goes; sign-out revokes a family and answers 204 for any token and any body; the access
// token lives an hour and names its family (sid), so a family that ends (sign-out, a reused refresh token) ends its
// access tokens at once while another family's keep working, and a token without one is accepted until it expires; a
// session stays ended: a token a renewal in flight left unrevoked gets refresh_invalid (403 for a tester turned off)
// and is revoked then, and a refresh's cleanup, the same statement as the hourly housekeeping's, keeps a family's
// revoked rows while it has an unrevoked row not yet a week past its expiry; a normal renewal sends no statement for
// the family check; before migration 12 a refresh is refused and a sign-out changes nothing. Then the invite gate: none
// on testnet (a first sign-in registers the tester), required with LITE_INVITE_REQUIRED=1 as on mainnet, an invite
// that is given is still checked and used, and an existing tester's is ignored.
//
// The database is a stand-in that answers _shared/auth.ts's own statements from rows held here, as Postgres would, a
// transaction that throws rolled back (the statements themselves run on Postgres in
// backend/tests/sql/auth_refresh_test.sql, a new challenge's cleanup in backend/tests/sql/housekeeping_test.sql, and in
// the e2e session phase).
import { Keypair } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { fakeSql, goOffline, type Row, setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
for (const name of ["LITE_INVITE_REQUIRED", "LITE_JWT_TTL_S", "LITE_REFRESH_TTL_S"]) Deno.env.delete(name);
goOffline();
const { replaceSql, sql } = await import("../../supabase/functions/_shared/db.ts");
const auth = await import("../../supabase/functions/_shared/auth.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
const { guard, handle } = await import("../../supabase/functions/lite/index.ts");
const { BATCH, housekeeping } = await import("../../supabase/functions/lite-indexer/jobs/housekeeping.ts");

const DAY = 86_400_000;

/** refreshSession's spend, its lookup after a refusal, and the cleanup a refresh runs, as they are sent (whitespace
 *  collapsed, parameters as "?"); backend/tests/sql/auth_refresh_test.sql runs them on Postgres (checked below). */
const SPEND =
  "update lite.auth_refresh set used_at = now() where token_hash = ? and address = ? and used_at is null and revoked_at is null " +
  "and expires_at > now() and not exists (select 1 from lite.auth_refresh f where f.family = auth_refresh.family and f.revoked_at is not null) " +
  "returning id, family";
const SEEN =
  "select family, used_at, revoked_at is null and expires_at > now() as usable from lite.auth_refresh where token_hash = ? and address = ?";
const CLEANUP =
  "with settled as ( select e.family from (select distinct family from lite.auth_refresh where expires_at < now() - interval '7 days' " +
  "and revoked_at is not null) e where not exists (select 1 from lite.auth_refresh f where f.family = e.family and f.revoked_at is null " +
  "and f.expires_at >= now() - interval '7 days')) delete from lite.auth_refresh where id in (select id from lite.auth_refresh " +
  "where expires_at < now() - interval '7 days' and (revoked_at is null or family in (select family from settled)) limit ?)";

interface RefreshRow {
  id: string;
  family: string;
  address: string;
  token_hash: string;
  created_at: Date;
  expires_at: Date;
  used_at: Date | null;
  revoked_at: Date | null;
  replaced_by: string | null;
}

interface Tester {
  address: string;
  invite_id: string | null;
  label: string | null;
  revoked_at: Date | null;
}

interface Invite {
  id: string;
  code_hash: string;
  label: string;
  max_uses: number;
  uses: number;
  expires_at: Date;
}

/** lite.auth_nonces, testers, invites and auth_refresh, answering the statements below. A transaction (sql.begin)
 *  commits what it wrote when its function returns and rolls every table back when it throws, as Postgres does, so a
 *  write that must last through a refusal (refreshSession's revoke of an ended family) is only kept when the refusal is
 *  returned from the transaction, not thrown inside it. */
class Tables {
  nonces = new Map<string, { address: string; message: string; used: boolean; created: Date; expires: Date }>();
  testers = new Map<string, Tester>();
  invites: Invite[] = [];
  refresh: RefreshRow[] = [];
  /** Whether migration 12 has created lite.auth_refresh. */
  migrated = true;
  /** Every statement and every parameter the code sent. */
  queries: string[] = [];
  sent: unknown[] = [];
  /** The row limit of each cleanup that ran. */
  cleanups: number[] = [];

  constructor() {
    const sql = fakeSql((q, ps) => {
      this.queries.push(q);
      this.sent.push(...ps);
      return this.answer(q, ps);
    });
    const begin = sql.begin.bind(sql) as (fn: (tx: unknown) => unknown) => Promise<unknown>;
    Object.assign(sql, {
      begin: async (fn: (tx: unknown) => unknown) => {
        const undo = this.snapshot();
        try {
          return await begin(fn);
        } catch (err) {
          undo();
          throw err;
        }
      },
    });
    replaceSql(sql);
  }

  /** Puts every table back as it is now when called: each row object keeps its identity (a test holding one sees it
   *  rolled back), rows added since go and rows deleted since come back. */
  private snapshot(): () => void {
    const rows = <T extends object>(list: T[]) => list.map((row) => [row, { ...row }] as const);
    const entries = <T extends object>(map: Map<string, T>) => [...map].map(([key, row]) => [key, row, { ...row }] as const);
    const [nonces, testers, invites, refresh] = [entries(this.nonces), entries(this.testers), rows(this.invites), rows(this.refresh)];
    return () => {
      this.nonces = new Map(nonces.map(([key, row, copy]) => [key, Object.assign(row, copy)]));
      this.testers = new Map(testers.map(([key, row, copy]) => [key, Object.assign(row, copy)]));
      this.invites = invites.map(([row, copy]) => Object.assign(row, copy));
      this.refresh = refresh.map(([row, copy]) => Object.assign(row, copy));
    };
  }

  private live = (r: RefreshRow, now: Date) => r.used_at === null && r.revoked_at === null && r.expires_at > now;

  private revokeFamily(family: string | undefined): void {
    for (const r of this.refresh) if (r.family === family && r.revoked_at === null) r.revoked_at = new Date();
  }

  private answer(q: string, ps: unknown[]): Row[] {
    const now = new Date();
    const p = ps as any[];
    if (!this.migrated && q.includes("lite.auth_refresh")) throw new Error('relation "lite.auth_refresh" does not exist');
    switch (q) {
      case "delete from lite.auth_nonces where address = ? and (used_at is not null or expires_at < now())":
        for (const [nonce, n] of this.nonces) {
          if (n.address === p[0] && (n.used || n.expires < now)) this.nonces.delete(nonce);
        }
        return [];
      case "insert into lite.auth_nonces (nonce, address, message, expires_at) values (?, ?, ?, ?)":
        this.nonces.set(p[0], { address: p[1], message: p[2], used: false, created: now, expires: p[3] });
        return [];
      case "update lite.auth_nonces set used_at = now() where nonce = ? and address = ? and used_at is null and expires_at > now() returning message": {
        const n = this.nonces.get(p[0]);
        if (!n || n.address !== p[1] || n.used || n.expires <= now) return [];
        n.used = true;
        return [{ message: n.message }];
      }
      case "select address, label, revoked_at from lite.testers where address = ?": {
        const t = this.testers.get(p[0]);
        return t ? [{ address: t.address, label: t.label, revoked_at: t.revoked_at }] : [];
      }
      case "select 1 from lite.testers where address = ? and revoked_at is null":
        return this.testers.get(p[0])?.revoked_at === null ? [{ "?column?": 1 }] : [];
      case "select 1 from lite.testers where address = ?":
        return this.testers.has(p[0]) ? [{ "?column?": 1 }] : [];
      case "select bool_and(revoked_at is null) as live from lite.auth_refresh where family = ? and address = ?": {
        // An aggregate over no rows is one row of null, as Postgres answers.
        const rows = this.refresh.filter((r) => r.family === p[0] && r.address === p[1]);
        return [{ live: rows.length === 0 ? null : rows.every((r) => r.revoked_at === null) }];
      }
      case "select label from lite.testers where address = ? and revoked_at is null": {
        const t = this.testers.get(p[0]);
        return t && t.revoked_at === null ? [{ label: t.label }] : [];
      }
      case "insert into lite.testers (address) values (?) on conflict (address) do nothing":
        if (!this.testers.has(p[0])) this.testers.set(p[0], { address: p[0], invite_id: null, label: null, revoked_at: null });
        return [];
      case "update lite.invites set uses = uses + 1 where code_hash = ? and uses < max_uses and expires_at > now() returning id, label": {
        const inv = this.invites.find((i) => i.code_hash === p[0] && i.uses < i.max_uses && i.expires_at > now);
        if (!inv) return [];
        inv.uses++;
        return [{ id: inv.id, label: inv.label }];
      }
      case "insert into lite.testers (address, invite_id, label) values (?, ?, ?)":
        this.testers.set(p[0], { address: p[0], invite_id: p[1], label: p[2], revoked_at: null });
        return [];
      case "select to_regclass(?) is not null as present":
        return [{ present: p[0] !== "lite.auth_refresh" || this.migrated }];
      case "insert into lite.auth_refresh (family, address, token_hash, expires_at) values (?, ?, ?, ?)":
      case "insert into lite.auth_refresh (family, address, token_hash, expires_at) values (?, ?, ?, ?) returning id": {
        if (this.refresh.some((r) => r.token_hash === p[2])) throw new Error("duplicate key value violates unique constraint");
        const row: RefreshRow = { id: crypto.randomUUID(), family: p[0], address: p[1], token_hash: p[2], created_at: now, expires_at: p[3], used_at: null, revoked_at: null, replaced_by: null };
        this.refresh.push(row);
        return q.endsWith("returning id") ? [{ id: row.id }] : [];
      }
      case SPEND: {
        // Only a token whose family has no row revoked.
        const r = this.refresh.find((r) => r.token_hash === p[0] && r.address === p[1] && this.live(r, now));
        if (!r || this.refresh.some((x) => x.family === r.family && x.revoked_at !== null)) return [];
        r.used_at = now;
        return [{ id: r.id, family: r.family }];
      }
      case SEEN:
        return this.refresh.filter((r) => r.token_hash === p[0] && r.address === p[1])
          .map((r) => ({ family: r.family, used_at: r.used_at, usable: r.revoked_at === null && r.expires_at > now }));
      case "update lite.auth_refresh set revoked_at = now() where family = ? and revoked_at is null":
        this.revokeFamily(p[0]);
        return [];
      case "update lite.auth_refresh set revoked_at = now() where family = (select family from lite.auth_refresh where token_hash = ?) and revoked_at is null":
        this.revokeFamily(this.refresh.find((r) => r.token_hash === p[0])?.family);
        return [];
      case "update lite.auth_refresh set replaced_by = ? where id = ?":
        for (const r of this.refresh) if (r.id === p[1]) r.replaced_by = p[0];
        return [];
      case CLEANUP: {
        // A week past its expiry, unless it is revoked and its family still has an unrevoked row that isn't.
        this.cleanups.push(p[0]);
        const pastWeek = (r: RefreshRow) => r.expires_at.getTime() < now.getTime() - 7 * DAY;
        const held = (family: string) => this.refresh.some((x) => x.family === family && x.revoked_at === null && !pastWeek(x));
        const old = this.refresh
          .filter((r) => pastWeek(r) && (r.revoked_at === null || !held(r.family)))
          .slice(0, p[0]);
        this.refresh = this.refresh.filter((r) => !old.includes(r));
        return Object.assign([], { count: old.length });
      }
    }
    throw new Error(`unexpected query: ${q}`);
  }

  tester(address: string, label: string | null = "Internal QA"): void {
    this.testers.set(address, { address, invite_id: null, label, revoked_at: null });
  }
}

async function hashOf(token: string): Promise<string> {
  return auth.hex(await auth.sha256(token));
}

async function rowOf(db: Tables, token: string): Promise<RefreshRow> {
  const hash = await hashOf(token);
  const row = db.refresh.find((r) => r.token_hash === hash);
  assert(row, "no row for that token");
  return row;
}

async function signIn(kp: Keypair, inviteCode?: string) {
  const ch = await auth.createChallenge(kp.publicKey());
  const signature = kp.sign(Buffer.from(await auth.sha256(auth.SEP53_PREFIX + ch.message))).toString("base64");
  return await auth.verifyChallenge({ address: kp.publicKey(), nonce: ch.nonce, signature, inviteCode });
}

/** The ApiError `fn` throws: [status, code]. */
async function refusal(fn: () => Promise<unknown>): Promise<[number, string]> {
  const err = await assertRejects(fn, ApiError);
  return [err.status, err.code];
}

const claimsOf = (jwt: string) => JSON.parse(atob(jwt.split(".")[1].replace(/-/g, "+").replace(/_/g, "/")));
const lifetimeOf = (jwt: string) => {
  const claims = claimsOf(jwt);
  return claims.exp - claims.iat;
};
/** A session route's request carrying `token`. */
const bearer = (token: string) => new Request("http://127.0.0.1/lite/v1/activity", { headers: { authorization: `Bearer ${token}` } });
const near = (at: Date | string, ms: number) => Math.abs(new Date(at).getTime() - (Date.now() + ms)) < 5_000;
const fixture = async (name: string) => JSON.parse(await Deno.readTextFile(new URL(`../fixtures/api/${name}.json`, import.meta.url)));

// ------------------------------------------------------------------------------------------------ challenges

Deno.test("a new challenge drops the address's spent and expired challenges; an unused one within its 5 minutes, even minutes old, survives it and still signs in", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  const other = Keypair.random();
  db.tester(kp.publicKey());
  const verify = async (ch: { nonce: string; message: string }) => {
    const signature = kp.sign(Buffer.from(await auth.sha256(auth.SEP53_PREFIX + ch.message))).toString("base64");
    return await auth.verifyChallenge({ address: kp.publicKey(), nonce: ch.nonce, signature });
  };
  const ago = (ms: number) => new Date(Date.now() - ms);
  // Two challenges back to back: the second leaves the first, and the first still signs in.
  const spent = await auth.createChallenge(kp.publicKey());
  const slow = await auth.createChallenge(kp.publicKey());
  assertEquals(db.nonces.size, 2);
  assertEquals((await verify(spent)).tester.address, kp.publicKey());
  // A sign-in under way for two minutes (a slow passkey or wallet prompt), still within its 5 minutes.
  db.nonces.get(slow.nonce)!.created = ago(2 * 60_000);
  // Issued half a minute ago and expired since.
  const expired = await auth.createChallenge(kp.publicKey());
  Object.assign(db.nonces.get(expired.nonce)!, { created: ago(30_000), expires: ago(1_000) });
  // Another address's challenge, used: someone else's challenges are never touched.
  const theirs = await auth.createChallenge(other.publicKey());
  db.nonces.get(theirs.nonce)!.used = true;

  // Anyone may ask for a challenge for this public address: it drops the spent and the expired one, never the one
  // still under way, which then signs in.
  const fresh = await auth.createChallenge(kp.publicKey());
  assertEquals([...db.nonces.keys()].sort(), [slow.nonce, theirs.nonce, fresh.nonce].sort());
  assertEquals(await refusal(() => verify(spent)), [401, "unauthorized"]);
  assertEquals(await refusal(() => verify(expired)), [401, "unauthorized"]);
  assertEquals((await verify(slow)).tester.address, kp.publicKey());
  assertEquals((await verify(fresh)).tester.address, kp.publicKey());
});

// ------------------------------------------------------------------------------------------------ refresh tokens

Deno.test("verify starts a family with one refresh token, stored as its hash; the access token lives an hour", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  assertEquals(lifetimeOf(v.token), 3600);
  assert(/^lrt_[A-Za-z0-9_-]{43}$/.test(v.refreshToken!));
  const row = await rowOf(db, v.refreshToken!);
  assertEquals([row.address, row.used_at, row.revoked_at, row.replaced_by], [kp.publicKey(), null, null, null]);
  assert(near(row.expires_at, 30 * DAY) && row.expires_at.toISOString() === v.refreshExpiresAt);
  assert(!db.sent.some((p) => typeof p === "string" && p.includes(v.refreshToken!.slice(4))), "the token reached the database");
});

Deno.test("refresh rotates: the token is spent, its successor joins the family, and both tokens are new", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey(), "Internal QA");
  const v = await signIn(kp);
  db.queries.length = 0;
  const r = await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  // A renewal sends these statements and no other: the check on the family's revoked rows is inside the spend, and the
  // lookup that tells refusals apart is sent only after one.
  assertEquals(db.queries, [
    "select to_regclass(?) is not null as present",
    SPEND,
    "select label from lite.testers where address = ? and revoked_at is null",
    "insert into lite.auth_refresh (family, address, token_hash, expires_at) values (?, ?, ?, ?) returning id",
    "update lite.auth_refresh set replaced_by = ? where id = ?",
    CLEANUP,
  ]);
  assertEquals(Object.keys(r), Object.keys(await fixture("auth-refresh")));
  assertEquals(r.tester, { address: kp.publicKey(), label: "Internal QA" });
  // The refresh token is new. The access token is a fresh one too, though within the same second its claims, and so
  // its bytes, equal the last one's.
  assert(r.refreshToken !== v.refreshToken);
  assert(new Date(r.expiresAt).getTime() >= new Date(v.expiresAt).getTime());
  assertEquals(lifetimeOf(r.token), 3600);
  assertEquals((await auth.verifyJwt(r.token)).sub, kp.publicKey());
  const spent = await rowOf(db, v.refreshToken!);
  const successor = await rowOf(db, r.refreshToken!);
  assert(spent.used_at !== null && spent.revoked_at === null);
  assertEquals([spent.replaced_by, successor.family, successor.used_at], [successor.id, spent.family, null]);
  // A sliding lifetime: 30 days from this refresh.
  assert(near(successor.expires_at, 30 * DAY) && successor.expires_at.toISOString() === r.refreshExpiresAt);
  // The successor refreshes in turn.
  const again = await auth.refreshSession({ address: kp.publicKey(), refreshToken: r.refreshToken! });
  assertEquals((await rowOf(db, again.refreshToken!)).family, spent.family);
});

Deno.test("a spent token presented again revokes its family: 401 refresh_reused, and its successor stops working", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const other = await signIn(kp); // another device's family
  const r = await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  assertEquals(await refusal(() => auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! })), [401, "refresh_reused"]);
  const family = (await rowOf(db, v.refreshToken!)).family;
  assert(db.refresh.filter((x) => x.family === family).every((x) => x.revoked_at !== null), "the family is revoked");
  assertEquals(await refusal(() => auth.refreshSession({ address: kp.publicKey(), refreshToken: r.refreshToken! })), [401, "refresh_invalid"]);
  // The other family is untouched.
  assertEquals((await rowOf(db, other.refreshToken!)).revoked_at, null);
  await auth.refreshSession({ address: kp.publicKey(), refreshToken: other.refreshToken! });
});

Deno.test("unknown, malformed, expired, revoked and another address's tokens get refresh_invalid and revoke nothing", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  const someone = Keypair.random();
  db.tester(kp.publicKey());
  db.tester(someone.publicKey());
  const v = await signIn(kp);
  const refresh = (refreshToken: unknown, address = kp.publicKey()) => refusal(() => auth.refreshSession({ address, refreshToken: refreshToken as string }));
  for (const token of [`lrt_${"A".repeat(43)}`, "lrt_short", v.refreshToken!.slice(4), "", undefined, 42]) {
    assertEquals(await refresh(token), [401, "refresh_invalid"], String(token));
  }
  // Presented for another address: refused, and kp's token still works afterwards.
  assertEquals(await refresh(v.refreshToken!, someone.publicKey()), [401, "refresh_invalid"]);
  assertEquals((await rowOf(db, v.refreshToken!)).revoked_at, null);
  assertEquals(await refusal(() => auth.refreshSession({ address: "GNOPE", refreshToken: v.refreshToken! })), [400, "bad_address"]);
  // Expired.
  const e = await signIn(kp);
  (await rowOf(db, e.refreshToken!)).expires_at = new Date(Date.now() - 1_000);
  assertEquals(await refresh(e.refreshToken!), [401, "refresh_invalid"]);
  // Its own family isn't revoked either: only an unexpired token of a family with a revoked row ends the rest of it.
  assertEquals((await rowOf(db, e.refreshToken!)).revoked_at, null);
  // Revoked by a sign-out.
  const s = await signIn(kp);
  await auth.revokeSession(s.refreshToken);
  assertEquals(await refresh(s.refreshToken!), [401, "refresh_invalid"]);
  // None of these revoked v's family.
  await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
});

Deno.test("a tester turned off gets 403 access_revoked on refresh, and the family goes", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  db.testers.get(kp.publicKey())!.revoked_at = new Date();
  assertEquals(await refusal(() => auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! })), [403, "access_revoked"]);
  const family = (await rowOf(db, v.refreshToken!)).family;
  assert(db.refresh.filter((x) => x.family === family).every((x) => x.revoked_at !== null));
  assertEquals(db.refresh.length, 1, "no successor");
});

Deno.test("sign-out revokes the token's family and nothing else; any other token changes nothing", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const r = await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  const other = await signIn(kp);
  // Signing out with the spent token ends the family all the same.
  await auth.revokeSession(v.refreshToken);
  assertEquals(await refusal(() => auth.refreshSession({ address: kp.publicKey(), refreshToken: r.refreshToken! })), [401, "refresh_invalid"]);
  const before = JSON.stringify(db.refresh);
  for (const token of [`lrt_${"B".repeat(43)}`, "nope", undefined, null, 7]) await auth.revokeSession(token);
  assertEquals(JSON.stringify(db.refresh), before);
  assertEquals((await rowOf(db, other.refreshToken!)).revoked_at, null);
});

Deno.test("a refresh deletes at most 500 tokens that expired more than a week ago", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const old = (i: number, days: number): RefreshRow => ({
    id: crypto.randomUUID(),
    family: crypto.randomUUID(),
    address: kp.publicKey(),
    token_hash: `${i}`.padStart(64, "0"),
    created_at: new Date(Date.now() - (days + 30) * DAY),
    expires_at: new Date(Date.now() - days * DAY),
    used_at: null,
    revoked_at: null,
    replaced_by: null,
  });
  db.refresh.push(...Array.from({ length: 502 }, (_, i) => old(i, 8)), old(999, 6));
  const v = await signIn(kp);
  await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  assertEquals(db.refresh.filter((r) => r.expires_at.getTime() < Date.now() - 7 * DAY).length, 2);
  assertEquals(db.refresh.length, 2 + 1 + 2);
});

/** A refresh token and its row: `family`, expiring `days` from now (negative: that many days ago), revoked or not. */
async function storedToken(address: string, family: string, days: number, revoked: boolean): Promise<[string, RefreshRow]> {
  const token = `lrt_${btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(32)))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")}`;
  const expires = new Date(Date.now() + days * DAY);
  return [token, {
    id: crypto.randomUUID(),
    family,
    address,
    token_hash: await hashOf(token),
    created_at: new Date(expires.getTime() - 30 * DAY),
    expires_at: expires,
    used_at: null,
    revoked_at: revoked ? new Date(expires.getTime() - 20 * DAY) : null,
    replaced_by: null,
  }];
}

Deno.test("the stand-in database keeps what a transaction wrote when it returns and rolls it back when it throws, rows it added included", async () => {
  const db = new Tables();
  const a = Keypair.random().publicKey();
  const family = crypto.randomUUID();
  const [, row] = await storedToken(a, family, 20, false);
  db.refresh.push(row);
  const revoke = (tx: any) => tx`update lite.auth_refresh set revoked_at = now() where family = ${family} and revoked_at is null`;
  const add = (tx: any) => tx`insert into lite.auth_refresh (family, address, token_hash, expires_at) values (${family}, ${a}, ${"f".repeat(64)}, ${new Date(Date.now() + DAY)})`;
  await assertRejects(() =>
    sql().begin(async (tx) => {
      await revoke(tx);
      await add(tx);
      throw new Error("refused inside the transaction");
    }), Error, "refused inside the transaction");
  assertEquals([row.revoked_at, db.refresh.length], [null, 1], "rolled back");
  await sql().begin(async (tx) => {
    await revoke(tx);
    return "refused, returned";
  });
  assert(row.revoked_at !== null, "kept");
});

Deno.test("a refresh's cleanup keeps a revoked row past its week while its family has an unrevoked row not yet a week past its expiry, and drops it once none is left", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  const a = kp.publicKey();
  db.tester(a);
  const [held, recent, lapsed, ended, plain] = Array.from({ length: 5 }, () => crypto.randomUUID());
  // Three families a sign-out ended while a renewal was in flight: a revoked row 8 days past its expiry and the token
  // that renewal left, unexpired in one, expired a day ago in the next (still within its week: a spend begun before it
  // expired must still find the revoked row), expired 8 days ago in the last. A family ended as a whole, and one with
  // nothing revoked, each with a row 8 days past its expiry.
  const [leftoverToken, leftover] = await storedToken(a, held, 20, false);
  const recentLeftover = (await storedToken(a, recent, -1, false))[1];
  const rows: Record<string, RefreshRow> = {
    heldRevoked: (await storedToken(a, held, -8, true))[1],
    leftover,
    recentRevoked: (await storedToken(a, recent, -8, true))[1],
    recentLeftover,
    lapsedRevoked: (await storedToken(a, lapsed, -9, true))[1],
    lapsedLeftover: (await storedToken(a, lapsed, -8, false))[1],
    endedOld: (await storedToken(a, ended, -8, true))[1],
    endedRecent: (await storedToken(a, ended, 10, true))[1],
    plainOld: (await storedToken(a, plain, -8, false))[1],
    plainRecent: (await storedToken(a, plain, -6, false))[1],
  };
  db.refresh.push(...Object.values(rows));
  const left = () => Object.keys(rows).filter((k) => db.refresh.includes(rows[k])).sort();
  const v = await signIn(kp);
  const r = await auth.refreshSession({ address: a, refreshToken: v.refreshToken! });
  assertEquals(db.cleanups, [500]);
  assertEquals(left(), ["endedRecent", "heldRevoked", "leftover", "plainRecent", "recentLeftover", "recentRevoked"]);
  // The leftover token is presented: refused, and revoked. Nothing of that family can renew any more, so the next
  // refresh's cleanup drops its revoked row past the week; the leftover row itself waits for its own week.
  assertEquals(await refusal(() => auth.refreshSession({ address: a, refreshToken: leftoverToken })), [401, "refresh_invalid"]);
  assert(leftover.revoked_at !== null);
  const r2 = await auth.refreshSession({ address: a, refreshToken: r.refreshToken! });
  assertEquals(db.cleanups, [500, 500]);
  assertEquals(left(), ["endedRecent", "leftover", "plainRecent", "recentLeftover", "recentRevoked"]);
  // A week on, the other leftover is a week past its expiry too: it goes, and its family's revoked row with it.
  recentLeftover.expires_at = new Date(Date.now() - 8 * DAY);
  await auth.refreshSession({ address: a, refreshToken: r2.refreshToken! });
  assertEquals(db.cleanups, [500, 500, 500]);
  assertEquals(left(), ["endedRecent", "leftover", "plainRecent"]);
});

Deno.test("a refresh's cleanup and the hourly housekeeping send the same statement, at most 500 and BATCH rows a delete", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  // The stand-in answers only CLEANUP; a cleanup that failed would have been skipped, and recorded nothing.
  assertEquals(db.cleanups, [500]);
  const sent: [string, unknown[]][] = [];
  replaceSql(fakeSql((q, ps) => {
    sent.push([q, ps]);
    return Object.assign([{ present: true }], { count: 0 });
  }));
  const out = await housekeeping();
  assertEquals(out.authRefresh, 0);
  assertEquals(sent.filter(([q]) => q.includes("delete from lite.auth_refresh")), [[CLEANUP, [BATCH]]]);
});

Deno.test("auth_refresh_test.sql runs refreshSession's spend, its lookup after a refusal and the cleanup as they are sent", async () => {
  const file = await Deno.readTextFile(new URL("../sql/auth_refresh_test.sql", import.meta.url));
  const text = file.replace(/--[^\n]*/g, "").replace(/\s+/g, " ");
  for (const statement of [SPEND, SEEN, CLEANUP]) {
    // Each parameter is a literal or a variable there.
    const pattern = statement.split("?").map((part) => part.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("[A-Za-z0-9_]+");
    assertEquals(new RegExp(pattern).test(text), true, `auth_refresh_test.sql doesn't run: ${statement}`);
  }
});

// ------------------------------------------------------------------------------------------------ the access token's session

Deno.test("verify and refresh name the session's family in the access token; before migration 12 none is named", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const family = (await rowOf(db, v.refreshToken!)).family;
  assertEquals(claimsOf(v.token).sid, family);
  // A renewal stays in the session.
  const r = await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  assertEquals(claimsOf(r.token).sid, family);
  assertEquals(await auth.requireUser(bearer(r.token)), kp.publicKey());
  // Without lite.auth_refresh there is no family: the token names none, and the session check asks nothing of the table.
  const legacy = new Tables();
  legacy.migrated = false;
  legacy.tester(kp.publicKey());
  const old = await signIn(kp);
  assert(!("sid" in claimsOf(old.token)), old.token);
  assertEquals(await auth.requireUser(bearer(old.token)), kp.publicKey());
  assert(!legacy.queries.some((q) => q.includes("lite.auth_refresh")), "lite.auth_refresh was queried");
});

Deno.test("sign-out ends that session's access tokens at once; another session's keep working", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const r = await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  const other = await signIn(kp); // another device's session
  for (const token of [v.token, r.token, other.token]) assertEquals(await auth.requireUser(bearer(token)), kp.publicKey());
  await auth.revokeSession(r.refreshToken);
  // The signed-out session's tokens, the first one and the renewal's, are refused well before they expire.
  for (const token of [v.token, r.token]) {
    const err = await assertRejects(() => auth.requireUser(bearer(token)), ApiError);
    assertEquals([err.status, err.code, err.message], [401, "unauthorized", "This session has ended. Sign in again."]);
  }
  assertEquals(await auth.requireUser(bearer(other.token)), kp.publicKey());
});

Deno.test("a reused refresh token ends every access token of its family, and no other", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const r = await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  const other = await signIn(kp);
  assertEquals(await refusal(() => auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! })), [401, "refresh_reused"]);
  for (const token of [v.token, r.token]) assertEquals(await refusal(() => auth.requireUser(bearer(token))), [401, "unauthorized"]);
  assertEquals(await auth.requireUser(bearer(other.token)), kp.publicKey());
});

Deno.test("a family with any token revoked is ended, though a successor a renewal inserted meanwhile was left unrevoked", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const r = await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  const other = await signIn(kp);
  // What sign-out leaves when a renewal of the same family was in flight: the statement revoked the token it found,
  // and the successor that renewal inserted after the statement chose its rows stayed unrevoked.
  const spent = await rowOf(db, v.refreshToken!);
  const successor = await rowOf(db, r.refreshToken!);
  assertEquals([spent.family, successor.revoked_at], [successor.family, null]);
  spent.revoked_at = new Date();
  // Neither the first access token nor the renewal's passes, and the account's other session does.
  for (const token of [v.token, r.token]) assertEquals(await refusal(() => auth.requireUser(bearer(token))), [401, "unauthorized"]);
  assertEquals(await auth.requireUser(bearer(other.token)), kp.publicKey());
});

Deno.test("a token a renewal in flight left unrevoked when its session ended can't be renewed: refresh_invalid, and what is left of the family is revoked", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const r = await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  const r2 = await auth.refreshSession({ address: kp.publicKey(), refreshToken: r.refreshToken! });
  const other = await signIn(kp);
  // What sign-out leaves when renewals of the same family were in flight: the statement revoked the token the first
  // renewal spent. That renewal's successor was spent in turn by a second renewal that started before the sign-out
  // committed, and the second renewal's successor came after the statement chose its rows, so both stayed unrevoked.
  const ended = await rowOf(db, v.refreshToken!);
  const spentLeftover = await rowOf(db, r.refreshToken!);
  const leftover = await rowOf(db, r2.refreshToken!);
  ended.revoked_at = new Date();
  assertEquals([spentLeftover.used_at !== null, spentLeftover.revoked_at, leftover.used_at, leftover.revoked_at], [true, null, null, null]);
  const rows = db.refresh.length;
  assertEquals(await refusal(() => auth.refreshSession({ address: kp.publicKey(), refreshToken: r2.refreshToken! })), [401, "refresh_invalid"]);
  // No successor; the leftover token is revoked, not spent, and so is the rest of the family, so nothing of it can renew.
  assertEquals(db.refresh.length, rows);
  assertEquals([leftover.used_at, leftover.revoked_at !== null, spentLeftover.revoked_at !== null], [null, true, true]);
  assertEquals(await refusal(() => auth.refreshSession({ address: kp.publicKey(), refreshToken: r2.refreshToken! })), [401, "refresh_invalid"]);
  // A spent token of it still reads as reused.
  assertEquals(await refusal(() => auth.refreshSession({ address: kp.publicKey(), refreshToken: r.refreshToken! })), [401, "refresh_reused"]);
  // Every access token of the family stays refused; the account's other session still passes and renews.
  for (const token of [v.token, r.token, r2.token]) assertEquals(await refusal(() => auth.requireUser(bearer(token))), [401, "unauthorized"]);
  assertEquals(await auth.requireUser(bearer(other.token)), kp.publicKey());
  assertEquals((await rowOf(db, other.refreshToken!)).revoked_at, null);
  await auth.refreshSession({ address: kp.publicKey(), refreshToken: other.refreshToken! });
});

Deno.test("a tester turned off who presents a token a renewal in flight left unrevoked gets 403 access_revoked, and what is left of the family is revoked", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const r = await auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! });
  // The sign-out revoked the token the renewal spent; the renewal's successor stayed unrevoked. Then the tester was
  // turned off.
  const ended = await rowOf(db, v.refreshToken!);
  const leftover = await rowOf(db, r.refreshToken!);
  ended.revoked_at = new Date();
  db.testers.get(kp.publicKey())!.revoked_at = new Date();
  const rows = db.refresh.length;
  // The tester hears that access was turned off, as requireUser answers this family's access tokens, not 401.
  assertEquals(await refusal(() => auth.refreshSession({ address: kp.publicKey(), refreshToken: r.refreshToken! })), [403, "access_revoked"]);
  assertEquals([db.refresh.length, leftover.used_at, leftover.revoked_at !== null], [rows, null, true]);
  assertEquals(await refusal(() => auth.requireUser(bearer(r.token))), [403, "access_revoked"]);
});

Deno.test("a tester turned off gets 403 access_revoked, not 401, even when the session has ended too", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  db.testers.get(kp.publicKey())!.revoked_at = new Date();
  // The renewal that finds the tester turned off ends the family as well.
  assertEquals(await refusal(() => auth.refreshSession({ address: kp.publicKey(), refreshToken: v.refreshToken! })), [403, "access_revoked"]);
  assert(db.refresh.every((r) => r.revoked_at !== null));
  assertEquals(await refusal(() => auth.requireUser(bearer(v.token))), [403, "access_revoked"]);
});

Deno.test("a session id that isn't one is 401 before any statement; a token without one is accepted until it expires", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  const someone = Keypair.random();
  db.tester(kp.publicKey());
  db.tester(someone.publicKey());
  const now = Math.floor(Date.now() / 1000);
  const claims = { sub: kp.publicKey(), net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: now + 3600, iat: now };
  const id = crypto.randomUUID();
  for (const sid of ["x", "", 7, null, true, {}, [], id.toUpperCase(), ` ${id}`, `${id.slice(0, -1)}g`, `'${id}'`]) {
    db.queries.length = 0;
    const token = await auth.signJwt({ ...claims, sid });
    assertEquals(await refusal(() => auth.requireUser(bearer(token))), [401, "unauthorized"], JSON.stringify(sid));
    assertEquals(db.queries, [], `${JSON.stringify(sid)} reached the database`);
  }
  // The transition: a token issued before sessions were named in it passes on the tester check alone, and asks nothing
  // of lite.auth_refresh. It lapses at its exp, as before.
  db.queries.length = 0;
  assertEquals(await auth.requireUser(bearer(await auth.signJwt(claims))), kp.publicKey());
  assert(!db.queries.some((q) => q.includes("lite.auth_refresh")), db.queries.join("\n"));
  // A well-formed session id this database never stored, and another address's live session: 401, as an ended one.
  assertEquals(await refusal(async () => auth.requireUser(bearer(await auth.signJwt({ ...claims, sid: crypto.randomUUID() })))), [401, "unauthorized"]);
  const theirs = await signIn(someone);
  const family = (await rowOf(db, theirs.refreshToken!)).family;
  assertEquals(await refusal(async () => auth.requireUser(bearer(await auth.signJwt({ ...claims, sid: family })))), [401, "unauthorized"]);
  assertEquals(await auth.requireUser(bearer(theirs.token)), someone.publicKey());
});

// ------------------------------------------------------------------------------------------------ the invite gate

Deno.test("testnet: a first sign-in needs no invite and registers the tester, who can still be revoked", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  const v = await signIn(kp);
  assertEquals(v.tester, { address: kp.publicKey(), label: null });
  assertEquals(db.testers.get(kp.publicKey()), { address: kp.publicKey(), invite_id: null, label: null, revoked_at: null });
  assert(!db.queries.some((q) => q.includes("lite.invites")), "no invite was looked at");
  // Signed in like any tester: the session check passes, and a revocation still applies at once.
  const req = () => new Request("http://127.0.0.1/lite/v1/activity", { headers: { authorization: `Bearer ${v.token}` } });
  assertEquals(await auth.requireUser(req()), kp.publicKey());
  db.testers.get(kp.publicKey())!.revoked_at = new Date();
  assertEquals(await refusal(() => auth.requireUser(req())), [403, "access_revoked"]);
  assertEquals(await refusal(() => signIn(kp)), [403, "access_revoked"]);
});

Deno.test("a valid token for an address this database has no tester for signs in again; a revoked one stays refused", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  const v = await signIn(kp);
  const req = () => new Request("http://127.0.0.1/lite/v1/activity", { headers: { authorization: `Bearer ${v.token}` } });
  // Signed before this database lost its tester rows (a local stack's database rebuilt while its env file stayed): 401,
  // so the phone signs in again, and that sign-in registers the tester here.
  db.testers.delete(kp.publicKey());
  assertEquals(await refusal(() => auth.requireUser(req())), [401, "unauthorized"]);
  const again = await signIn(kp);
  const req2 = new Request("http://127.0.0.1/lite/v1/activity", { headers: { authorization: `Bearer ${again.token}` } });
  assertEquals(await auth.requireUser(req2), kp.publicKey());
  // Turned off: refused at once, and for good.
  db.testers.get(kp.publicKey())!.revoked_at = new Date();
  assertEquals(await refusal(() => auth.requireUser(req2)), [403, "access_revoked"]);
});

Deno.test("testnet: an invite that is given is still checked, and used", async () => {
  const db = new Tables();
  db.invites.push({ id: crypto.randomUUID(), code_hash: await hashOf("DYOR-ABCDE-FGHJK"), label: "Jay", max_uses: 1, uses: 0, expires_at: new Date(Date.now() + DAY) });
  assertEquals(await refusal(() => signIn(Keypair.random(), "DYOR-WRONG-CODE0")), [403, "bad_invite"]);
  // A code that isn't a string is no code either.
  for (const code of [5, true, { code: "DYOR-ABCDE-FGHJK" }]) {
    assertEquals(await refusal(() => signIn(Keypair.random(), code as unknown as string)), [403, "bad_invite"], JSON.stringify(code));
  }
  assertEquals([db.testers.size, db.invites[0].uses], [0, 0]);
  const kp = Keypair.random();
  const v = await signIn(kp, " dyor-abcde-fghjk ");
  assertEquals([v.tester.label, db.invites[0].uses, db.testers.get(kp.publicKey())?.invite_id], ["Jay", 1, db.invites[0].id]);
});

Deno.test("LITE_INVITE_REQUIRED=1, as on mainnet: a first sign-in without an invite is refused as before", async () => {
  Deno.env.set("LITE_INVITE_REQUIRED", "1");
  try {
    const db = new Tables();
    db.invites.push({ id: crypto.randomUUID(), code_hash: await hashOf("DYOR-ABCDE-FGHJK"), label: "Jay", max_uses: 1, uses: 0, expires_at: new Date(Date.now() + DAY) });
    const kp = Keypair.random();
    assertEquals(await refusal(() => signIn(kp)), [403, "not_invited"]);
    assertEquals(db.testers.size, 0);
    const v = await signIn(kp, "DYOR-ABCDE-FGHJK");
    assertEquals([v.tester.label, db.invites[0].uses], ["Jay", 1]);
    assert(v.refreshToken);
  } finally {
    Deno.env.delete("LITE_INVITE_REQUIRED");
  }
});

Deno.test("an existing tester's invite code is ignored, not used", async () => {
  for (const required of [undefined, "1"]) {
    if (required) Deno.env.set("LITE_INVITE_REQUIRED", required);
    try {
      const db = new Tables();
      const kp = Keypair.random();
      db.tester(kp.publicKey(), "Early tester");
      db.invites.push({ id: crypto.randomUUID(), code_hash: await hashOf("DYOR-ABCDE-FGHJK"), label: "Jay", max_uses: 1, uses: 0, expires_at: new Date(Date.now() + DAY) });
      const v = await signIn(kp, "DYOR-ABCDE-FGHJK");
      assertEquals([v.tester.label, db.invites[0].uses], ["Early tester", 0]);
      assert(!db.queries.some((q) => q.includes("lite.invites")), "the invite was looked at");
    } finally {
      Deno.env.delete("LITE_INVITE_REQUIRED");
    }
  }
});

// ------------------------------------------------------------------------------------------------ over HTTP

function post(path: string, body: unknown, ip = "192.0.2.10"): Promise<Response> {
  return handle(new Request(`http://127.0.0.1/functions/v1/lite/v1${path}`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-forwarded-for": ip },
    body: typeof body === "string" ? body : JSON.stringify(body),
  }));
}

Deno.test("POST /v1/auth/refresh answers a sign-in's fields; a reused token gets the contract's error body", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const ok = await post("/auth/refresh", { address: kp.publicKey(), refreshToken: v.refreshToken });
  assertEquals([ok.status, ok.headers.get("cache-control")], [200, "no-store"]);
  assertEquals(Object.keys(await ok.json()), Object.keys(await fixture("auth-refresh")));
  const reused = await post("/auth/refresh", { address: kp.publicKey(), refreshToken: v.refreshToken });
  assertEquals([reused.status, await reused.json()], [401, await fixture("error-refresh-reused")]);
  const invalid = await post("/auth/refresh", { address: kp.publicKey(), refreshToken: "nope" });
  assertEquals([invalid.status, (await invalid.json()).error.code], [401, "refresh_invalid"]);
});

Deno.test("POST /v1/auth/signout answers 204 with no body, for any token and any body", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const bodies = [{ refreshToken: v.refreshToken }, { refreshToken: `lrt_${"C".repeat(43)}` }, {}, { refreshToken: 123 }, "null", "[]", '"x"', "7", "not json", ""];
  for (const body of bodies) {
    const res = await post("/auth/signout", body);
    assertEquals([res.status, await res.text()], [204, ""], JSON.stringify(body));
  }
  assert(db.refresh.every((r) => r.revoked_at !== null));
});

Deno.test("after POST /v1/auth/signout, that session's access token gets 401 from the guard; another session's passes", async () => {
  const db = new Tables();
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  const other = await signIn(kp);
  const activity = (token: string) =>
    new Request("http://127.0.0.1/functions/v1/lite/v1/activity", { headers: { authorization: `Bearer ${token}`, "x-forwarded-for": "192.0.2.13" } });
  await guard(activity(v.token), "GET /v1/activity");
  const out = await post("/auth/signout", { refreshToken: v.refreshToken }, "192.0.2.13");
  assertEquals(out.status, 204);
  // The guard refuses before the route's handler runs, so the stand-in needs no activity of its own.
  const res = await handle(activity(v.token));
  assertEquals([res.status, (await res.json()).error], [401, { code: "unauthorized", message: "This session has ended. Sign in again.", detail: null }]);
  await guard(activity(other.token), "GET /v1/activity");
  assertEquals((await rowOf(db, other.refreshToken!)).revoked_at, null);
});

Deno.test("a JSON body that isn't an object counts as one with no fields: 400 on challenge, verify and refresh", async () => {
  new Tables();
  for (const path of ["/auth/challenge", "/auth/verify", "/auth/refresh"]) {
    for (const body of ["null", "[]", '"x"', "7"]) {
      const res = await post(path, body, "192.0.2.11");
      assertEquals([res.status, (await res.json()).error.code], [400, "bad_address"], `${path} ${body}`);
    }
  }
});

Deno.test("before migration 12: verify hands out no refresh token, a refresh gets refresh_invalid and sign-out 204", async () => {
  const db = new Tables();
  db.migrated = false;
  const kp = Keypair.random();
  db.tester(kp.publicKey());
  const v = await signIn(kp);
  assertEquals([v.refreshToken, v.refreshExpiresAt], [undefined, undefined]);
  const token = `lrt_${"D".repeat(43)}`;
  const out = await post("/auth/signout", { refreshToken: token }, "192.0.2.12");
  assertEquals([out.status, await out.text()], [204, ""]);
  const refreshed = await post("/auth/refresh", { address: kp.publicKey(), refreshToken: token }, "192.0.2.12");
  assertEquals([refreshed.status, (await refreshed.json()).error.code], [401, "refresh_invalid"]);
  assert(!db.queries.some((q) => q.includes("lite.auth_refresh")), "lite.auth_refresh was queried");
});

Deno.test("refresh is limited to 30 and sign-out to 20 a minute per IP", async () => {
  new Tables();
  for (const [path, limit] of [["/auth/refresh", 30], ["/auth/signout", 20]] as const) {
    const ip = `198.51.100.${limit}`;
    for (let i = 0; i < limit; i++) assert((await post(path, { refreshToken: "nope" }, ip)).status !== 429, `${path} ${i + 1}`);
    const over = await post(path, { refreshToken: "nope" }, ip);
    assertEquals([over.status, (await over.json()).error.code], [429, "rate_limited"], path);
  }
});
