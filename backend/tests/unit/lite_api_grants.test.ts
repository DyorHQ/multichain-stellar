// lite_api's DELETE and TRUNCATE kept in step with the code (migrations/*_lite_api_least_privilege.sql;
// docs/DESIGN-stellar-parity.md §6.15). The migration keeps TRUNCATE on the tables of its truncate_keep list and DELETE
// on those of its delete_keep list, and takes both away everywhere else; a later migration may grant them on tables it
// names. So:
// - TRUNCATE is kept on exactly the tables a reset clears: lite-indexer/jobs/reset.ts INDEXED_TABLES and
//   lite-indexer/v2_events.ts V2_INDEXED_TABLES. A table added to either list without a grant fails here, instead of
//   the next testnet reset failing with permission denied;
// - every table that the functions, the e2e (it connects as lite_api) or a lite function running as its caller (any
//   function a migration defines without SECURITY DEFINER, lite.take_rates among them) deletes from keeps DELETE, and
//   every delete in the code names its table, so none escapes this check; a truncate written out names a table that
//   keeps TRUNCATE;
// - DELETE beyond the reset lists is kept only where something deletes;
// - no later migration gives lite_api DELETE or TRUNCATE on every table, or through default privileges;
// - backend/tests/sql/lite_api_privileges_test.sql, which checks the migrated database table by table, lists what
//   lite_api holds after every migration: the migration's lists, with the tables later migrations grant DELETE or
//   TRUNCATE on, or revoke it from.
// The migration is found by its name's suffix, so it may be renumbered.
import { assert, assertEquals } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { INDEXED_TABLES } = await import("../../supabase/functions/lite-indexer/jobs/reset.ts");
const { V2_INDEXED_TABLES } = await import("../../supabase/functions/lite-indexer/v2_events.ts");

const BACKEND = new URL("../../", import.meta.url);
const MIGRATIONS = new URL("supabase/migrations/", BACKEND);
const SUFFIX = "_lite_api_least_privilege.sql";
/** Where code runs as lite_api: the functions, and the e2e, which connects with LITE_DB_URL. */
const CODE_DIRS = ["supabase/functions/", "tests/e2e/"];

const sorted = (xs: Iterable<string>) => [...new Set(xs)].sort();
/** SQL without its `--` comments. */
const uncommented = (sql: string) => sql.replace(/--[^\n]*/g, "");
/** A table name as lite_api's statements reach it: schema lite unless another is written. */
const qualified = (name: string) => {
  const n = name.replace(/"/g, "").toLowerCase();
  return n.includes(".") ? n : `lite.${n}`;
};

async function filesUnder(dir: URL, ext: string): Promise<URL[]> {
  const out: URL[] = [];
  for await (const e of Deno.readDir(dir)) {
    const url = new URL(e.name + (e.isDirectory ? "/" : ""), dir);
    if (e.isDirectory) out.push(...await filesUnder(url, ext));
    else if (e.isFile && e.name.endsWith(ext)) out.push(url);
  }
  return out.sort((a, b) => a.href.localeCompare(b.href));
}

/** Every migration, in the order they are applied (by file name). */
async function migrations(): Promise<{ name: string; sql: string }[]> {
  const files = await filesUnder(MIGRATIONS, ".sql");
  return Promise.all(files.map(async (f) => ({ name: f.pathname.split("/").pop()!, sql: await Deno.readTextFile(f) })));
}

/** A `name text[] := [truncate_keep ||] array[...]` list's own entries. */
function arrayList(sql: string, name: string): string[] {
  const m = new RegExp(
    `\\b${name}\\s+(?:constant\\s+)?text\\[\\]\\s*:=\\s*(?:truncate_keep\\s*\\|\\|\\s*)?array\\[([^\\]]*)\\]`,
  ).exec(
    uncommented(sql),
  );
  assert(m, `no ${name} list`);
  return [...m[1].matchAll(/'([^']+)'/g)].map((x) => x[1]);
}

/** truncate_keep, and delete_keep with truncate_keep in it, as a file declares them. */
function keepLists(sql: string): { truncate: string[]; delete: string[] } {
  const truncate = arrayList(sql, "truncate_keep");
  return { truncate, delete: [...truncate, ...arrayList(sql, "delete_keep")] };
}

interface Plan {
  truncate: Set<string>;
  delete: Set<string>;
  /** Later migrations' grants of DELETE or TRUNCATE on every table, or by default: "file: statement". */
  wholesale: string[];
}

/** What lite_api may truncate and delete from after every migration: the least-privilege migration's lists, with the
 *  tables later migrations grant DELETE or TRUNCATE on, or revoke it from. */
async function plan(): Promise<Plan> {
  const all = await migrations();
  const at = all.findIndex((m) => m.name.endsWith(SUFFIX));
  assert(at >= 0, `no migration named *${SUFFIX}`);
  assertEquals(all.filter((m) => m.name.endsWith(SUFFIX)).length, 1, `more than one *${SUFFIX}`);
  const lists = keepLists(all[at].sql);
  const out: Plan = { truncate: new Set(lists.truncate), delete: new Set(lists.delete), wholesale: [] };
  for (const m of all.slice(at + 1)) {
    const sql = uncommented(m.sql);
    // Grants and revokes in the order the file makes them. A revoke of the grant option alone leaves the privilege.
    const changes =
      /\b(grant|revoke)\s+(?!grant\s+option\s+for\b)([a-z,\s]+?)\s+on\s+([^;]+?)\s+(to|from)\s+([^;]+);/gi;
    for (const g of sql.matchAll(changes)) {
      if (!/\blite_api\b/i.test(g[5])) continue;
      const privileges = g[2].toLowerCase().split(",").map((x) => x.trim());
      const truncates = privileges.some((x) => x === "truncate" || x.startsWith("all"));
      const deletes = privileges.some((x) => x === "delete" || x.startsWith("all"));
      if (!truncates && !deletes) continue;
      const granted = g[1].toLowerCase() === "grant";
      if (/\ball\s+tables\b/i.test(g[3])) {
        if (granted) out.wholesale.push(`${m.name}: ${g[0].replace(/\s+/g, " ")}`);
        continue;
      }
      for (const target of g[3].replace(/^\s*table\s+/i, "").split(",").map((t) => qualified(t.trim()))) {
        for (const [applies, set] of [[truncates, out.truncate], [deletes, out.delete]] as const) {
          if (!applies) continue;
          if (granted) set.add(target);
          else set.delete(target);
        }
      }
    }
    for (
      const d of sql.matchAll(
        /\balter\s+default\s+privileges\b[^;]*\bgrant\s+([^;]*?)\s+on\s+tables\s+to\s+[^;]*\blite_api\b[^;]*;/gi,
      )
    ) {
      if (/\b(delete|truncate|all)\b/i.test(d[1])) out.wholesale.push(`${m.name}: ${d[0].replace(/\s+/g, " ")}`);
    }
  }
  return out;
}

interface Statement {
  table: string;
  where: string;
}

/** Every `delete from` and written-out `truncate` in `text`. A delete whose table isn't written out keeps what stands
 *  in its place, so the caller can refuse it. In TypeScript (`sqlOnly` false) only a truncate of a lite table counts:
 *  the word has other uses there. */
function statements(text: string, where: string, sqlOnly: boolean): { deletes: Statement[]; truncates: Statement[] } {
  const deletes = [...text.matchAll(/\bdelete\s+from\s+(?:only\s+)?([^\s;`'"(),]+)/gi)].map((m) => ({
    table: /^[A-Za-z_][\w$]*(\.[A-Za-z_][\w$]*)?$/.test(m[1]) ? qualified(m[1]) : m[1],
    where,
  }));
  const truncate = sqlOnly
    ? /\btruncate\s+(?:table\s+)?(?:only\s+)?([A-Za-z_][\w$]*(?:\.[A-Za-z_][\w$]*)?)/gi
    : /\btruncate\s+(?:table\s+)?(?:only\s+)?(lite\.[A-Za-z_][\w$]*)/gi;
  const truncates = [...text.matchAll(truncate)].map((m) => ({ table: qualified(m[1]), where }));
  return { deletes, truncates };
}

/** The deletes and truncates in the TypeScript that connects as lite_api. */
async function codeStatements(): Promise<{ deletes: Statement[]; truncates: Statement[] }> {
  const deletes: Statement[] = [];
  const truncates: Statement[] = [];
  for (const dir of CODE_DIRS) {
    for (const f of await filesUnder(new URL(dir, BACKEND), ".ts")) {
      // Comment lines (//, /* and JSDoc's *) run nothing.
      const text = (await Deno.readTextFile(f)).replace(/^[ \t]*(?:\/\/|\/\*|\*).*$/gm, "");
      const found = statements(text, f.pathname.slice(BACKEND.pathname.length), false);
      deletes.push(...found.deletes);
      truncates.push(...found.truncates);
    }
  }
  return { deletes, truncates };
}

/** The deletes and truncates in every lite function body a migration defines that runs as its caller (no SECURITY
 *  DEFINER), whichever migration defines it: an earlier body a later migration replaced still counts. */
async function functionStatements(): Promise<{ deletes: Statement[]; truncates: Statement[]; bodies: number }> {
  const deletes: Statement[] = [];
  const truncates: Statement[] = [];
  let bodies = 0;
  const fn = /\bcreate\s+(?:or\s+replace\s+)?function\s+([\w."]+)\s*\(([\s\S]*?)\$(\w*)\$([\s\S]*?)\$\3\$([^;]*);/gi;
  for (const m of await migrations()) {
    for (const f of uncommented(m.sql).matchAll(fn)) {
      bodies++;
      if (/\bsecurity\s+definer\b/i.test(f[2] + f[5])) continue;
      const found = statements(f[4], `${m.name} ${qualified(f[1])}`, true);
      deletes.push(...found.deletes);
      truncates.push(...found.truncates);
    }
  }
  return { deletes, truncates, bodies };
}

/** Public profiles' tables (migration 20261122000022): the API deletes from each (_shared/profiles.ts). */
const PROFILE_TABLES = ["lite.profiles", "lite.handle_holds", "lite.profile_reports", "lite.blocks"];

const missingFrom = (found: Statement[], kept: Set<string>) =>
  found.filter((s) => !kept.has(s.table)).map((s) => `${s.table} (${s.where})`);

Deno.test("the least-privilege migration keeps TRUNCATE on exactly the tables a reset clears", async () => {
  const p = await plan();
  assertEquals(sorted(p.truncate), sorted([...INDEXED_TABLES, ...V2_INDEXED_TABLES]));
  // A table keeps DELETE wherever it keeps TRUNCATE, which empties it anyway.
  assertEquals([...p.truncate].filter((t) => !p.delete.has(t)), []);
});

Deno.test("every table the functions and the e2e delete from keeps DELETE, and every delete names its table", async () => {
  const p = await plan();
  const { deletes, truncates } = await codeStatements();
  // The scan sees the code's deletes: the functions' and the e2e's.
  for (const t of ["lite.auth_nonces", "lite.job_runs", "lite.indexer_calls", "lite.keeper_skip", ...PROFILE_TABLES]) {
    assert(deletes.some((d) => d.table === t), `no delete from ${t} found`);
  }
  const unnamed = deletes.filter((d) => !/^lite\.[a-z0-9_]+$/.test(d.table)).map((d) => `${d.table} (${d.where})`);
  assertEquals(unnamed, [], "a delete whose table isn't written out as lite.<table>");
  assertEquals(missingFrom(deletes, p.delete), [], "deleted from, without DELETE");
  assertEquals(missingFrom(truncates, p.truncate), [], "truncated, without TRUNCATE");
});

Deno.test("every table a lite function running as its caller deletes from keeps DELETE", async () => {
  const p = await plan();
  const { deletes, truncates, bodies } = await functionStatements();
  assert(bodies > 10, `only ${bodies} function bodies found`);
  // lite.take_rates (migration 17) removes old request counts as lite_api.
  assert(
    deletes.some((d) => d.table === "lite.rate_counts" && d.where.includes("lite.take_rates")),
    "take_rates' delete not found",
  );
  assertEquals(missingFrom(deletes, p.delete), [], "deleted from by a function, without DELETE");
  assertEquals(missingFrom(truncates, p.truncate), [], "truncated by a function, without TRUNCATE");
});

Deno.test("DELETE beyond the reset lists is kept only on tables something deletes from", async () => {
  const p = await plan();
  const deleted = new Set(
    [...(await codeStatements()).deletes, ...(await functionStatements()).deletes].map((d) => d.table),
  );
  assertEquals([...p.delete].filter((t) => !p.truncate.has(t) && !deleted.has(t)), []);
});

Deno.test("public profiles' tables keep DELETE, which the API uses, and are in neither reset list, so lite_api may truncate none and a reset keeps them", async () => {
  const p = await plan();
  for (const t of PROFILE_TABLES) {
    assert(p.delete.has(t), `${t} lost DELETE`);
    assert(!p.truncate.has(t), `${t} keeps TRUNCATE`);
    assert(!INDEXED_TABLES.includes(t) && !V2_INDEXED_TABLES.includes(t), `${t} is in a reset list`);
  }
});

Deno.test("no later migration gives lite_api DELETE or TRUNCATE on every table, or by default", async () => {
  assertEquals((await plan()).wholesale, []);
});

Deno.test("lite_api_privileges_test.sql checks what lite_api holds after every migration", async () => {
  const p = await plan();
  const test = keepLists(await Deno.readTextFile(new URL("tests/sql/lite_api_privileges_test.sql", BACKEND)));
  assertEquals(sorted(test.truncate), sorted(p.truncate), "the SQL test's truncate_keep");
  assertEquals(sorted(test.delete), sorted(p.delete), "the SQL test's delete_keep");
});
