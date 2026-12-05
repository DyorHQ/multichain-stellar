// The sponsor signing service (DyorHQ on Stellar, plan step 2): holds the sponsor's hot key outside Supabase and signs
// only an account's setup, a setup trustline and a starter swap's fee-bump, each within its own daily limits. README.md
// says what it needs and how it runs.
//
//   deno run --config backend/supabase/functions/deno.json --allow-net --allow-env --allow-read --allow-write \
//     backend/sponsor-signer/main.ts
import "../supabase/functions/_shared/node_globals.ts";
import { loadConfig } from "./config.ts";
import { Ledger } from "./ledger.ts";
import { databaseRecords } from "./records.ts";
import { createHandler } from "./service.ts";

if (import.meta.main) {
  const cfg = loadConfig();
  const ledger = await Ledger.open(cfg.statePath, cfg);
  const records = cfg.dbUrl ? databaseRecords(cfg.dbUrl) : null;
  if (!records) console.warn("sponsor-signer: SIGNER_DB_URL is not set, so requests aren't checked against the API's records (testnet only)");
  const today = ledger.today();
  console.log(`sponsor-signer: ${cfg.network}, sponsor ${cfg.key.publicKey()}, today ${today.setups} setups, ${today.starters} starters`);
  Deno.serve({ port: cfg.port, hostname: "0.0.0.0" }, createHandler({ cfg, ledger, records }));
}
