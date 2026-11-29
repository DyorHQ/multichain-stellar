-- lite_api keeps only the privileges the functions use (docs/DESIGN-stellar-parity.md §6.15).
--
-- TRUNCATE stays only on the tables the indexer clears after a testnet reset or a new deployment:
-- lite-indexer/jobs/reset.ts INDEXED_TABLES and lite-indexer/v2_events.ts V2_INDEXED_TABLES. DELETE stays on those
-- (TRUNCATE empties them anyway) and on the tables something running as lite_api deletes from: the functions, the
-- testnet-qa e2e (its keeper_skip rows), and lite.take_rates, which runs as its caller and removes old request counts.
-- Every other lite table keeps SELECT, INSERT and UPDATE and loses DELETE and TRUNCATE.
-- backend/tests/unit/lite_api_grants.test.ts keeps the two lists below, with what later migrations grant or revoke, in
-- step with the reset lists and with every delete in the code and in the migrations' functions;
-- backend/tests/sql/lite_api_privileges_test.sql checks the migrated database table by table.
--
-- Migration 04's default privileges gave lite_api DELETE and TRUNCATE on every table created after it. From here on
-- they give SELECT, INSERT and UPDATE only, so a table a later migration adds gets neither DELETE nor TRUNCATE unless
-- that migration grants it; a table added to a reset list, or a new delete in the code, needs that grant.
--
-- lite.candles sets its search_path like every other lite function. Indexes for the indexer's hourly housekeeping
-- (lite-indexer/jobs/housekeeping.ts) and a new challenge's cleanup (_shared/auth.ts createChallenge): sign-in
-- challenges by address, plans and swap quotes by expiry, and transactions by plan, which a deleted plan's `on delete
-- set null` looks up.
--
-- lite_api's sessions get a statement timeout and an idle-in-transaction timeout (the last section says why each is
-- what it is); backend/tests/sql/lite_api_timeouts_test.sql checks them.
--
-- The functions deployed before this migration delete only from tables that keep DELETE, and truncate only the two
-- reset lists, so it can be applied before the functions that ship with it. Every statement can run again, but running
-- it again after a later migration that grants lite_api DELETE or TRUNCATE on a table outside these lists takes that
-- grant back (and gives back one a later migration revoked), so that later migration is then applied again after it. No
-- begin/commit and no CREATE INDEX CONCURRENTLY: the local stack applies every migration in one transaction. No new
-- table, so no RLS loop.

-- ------------------------------------------------------------------------------------------------ table privileges

-- Table by table, from pg_tables, so a database without one of the later tables works too. A REVOKE removes only the
-- grants its own role made (a superuser's count as the owner's): whatever lite_api still holds afterwards that it
-- shouldn't, because another role granted it, is named with its grantor in one warning.
do $$
declare
  truncate_keep constant text[] := array[
    -- lite-indexer/jobs/reset.ts INDEXED_TABLES
    'lite.launch_trades', 'lite.launches', 'lite.pool_swaps', 'lite.creator_claims', 'lite.token_events',
    'lite.token_balances', 'lite.watch_contracts', 'lite.watch_groups', 'lite.indexer_cursors',
    -- lite-indexer/v2_events.ts V2_INDEXED_TABLES
    'lite.v2_events', 'lite.launch_rewards', 'lite.reward_releases', 'lite.locker_positions', 'lite.harvests',
    'lite.refunds', 'lite.creator_owed', 'lite.pool_candidates', 'lite.keeper_alerts', 'lite.watch_v2_contracts',
    'lite.watch_v2_groups'];
  delete_keep constant text[] := truncate_keep || array[
    -- lite-indexer/jobs/ops.ts, purge.ts and housekeeping.ts; _shared/earn.ts, ttl.ts, media.ts and auth.ts
    'lite.job_runs', 'lite.ref_candles', 'lite.earn_snapshots', 'lite.ttl_checks', 'lite.media_uploads',
    'lite.auth_refresh', 'lite.auth_nonces', 'lite.plans', 'lite.swap_quotes',
    -- the testnet-qa e2e removes the keeper_skip rows it added (backend/tests/e2e/lite_e2e_v2.ts)
    'lite.keeper_skip',
    -- lite.take_rates (migration 17) removes old request counts as its caller
    'lite.rate_counts',
    -- lite-indexer/index.ts removes signed calls' moments older than a day (migration 19)
    'lite.indexer_calls'];
  t text;
  left_over text;
begin
  for t in select format('lite.%I', tablename) from pg_tables where schemaname = 'lite' order by tablename loop
    if t = any (truncate_keep) then
      execute format('grant truncate on %s to lite_api', t);
    else
      execute format('revoke truncate on %s from lite_api', t);
    end if;
    if t = any (delete_keep) then
      execute format('grant delete on %s to lite_api', t);
    else
      execute format('revoke delete on %s from lite_api', t);
    end if;
  end loop;

  select string_agg(format('%s %s (granted by %s)', c.oid::regclass, a.privilege_type, pg_get_userbyid(a.grantor)), ', '
                    order by c.relname, a.privilege_type)
    into left_over
    from pg_class c
    cross join lateral aclexplode(c.relacl) a
   where c.relnamespace = 'lite'::regnamespace and c.relkind in ('r', 'p')
     and a.grantee = 'lite_api'::regrole
     and ((a.privilege_type = 'TRUNCATE' and format('lite.%I', c.relname) <> all (truncate_keep))
       or (a.privilege_type = 'DELETE' and format('lite.%I', c.relname) <> all (delete_keep)));
  if left_over is not null then
    raise warning 'lite_api still holds, granted by another role, which alone can revoke it: %', left_over;
  end if;
end $$;

-- ------------------------------------------------------------------------------------------------ default privileges

-- Default privileges belong to the role that set them, and a role changes only its own (or one it is a member of).
-- Each role whose defaults in schema lite give lite_api DELETE or TRUNCATE loses those two; one this role may not
-- change is named in a warning and keeps them. SELECT, INSERT and UPDATE stay in the defaults. Only schema lite and
-- only lite_api.
do $$
declare r text;
begin
  for r in
    select distinct pg_get_userbyid(d.defaclrole)
      from pg_default_acl d
      cross join lateral aclexplode(d.defaclacl) a
     where d.defaclnamespace = 'lite'::regnamespace and d.defaclobjtype = 'r'
       and a.grantee = 'lite_api'::regrole and a.privilege_type in ('DELETE', 'TRUNCATE')
     order by 1
  loop
    begin
      execute format('alter default privileges for role %I in schema lite revoke delete, truncate on tables from lite_api',
                     r);
    exception when insufficient_privilege then
      raise warning 'tables % creates in schema lite still give lite_api DELETE and TRUNCATE: only % or a member of it '
                    'can change that', r, r;
    end;
  end loop;
end $$;
-- The applying role's own defaults, whether or not it set any.
alter default privileges in schema lite revoke delete, truncate on tables from lite_api;

-- ------------------------------------------------------------------------------------------------ lite.candles

-- The only lite function without a fixed search_path. Its body already names lite.launch_trades, so what it answers is
-- the same. Nothing calls it since token_candles replaced it; the guard covers a database where it was dropped.
do $$
begin
  if to_regprocedure('lite.candles(text, text, integer)') is not null then
    alter function lite.candles(text, text, integer) set search_path = lite, pg_temp;
  end if;
end $$;

-- ------------------------------------------------------------------------------------------------ indexes

-- createChallenge deletes the address's unusable challenges before it adds one.
create index if not exists auth_nonces_address on lite.auth_nonces (address);
-- The housekeeping's sweeps: plans a day after they expired, swap quotes an hour after.
create index if not exists plans_expiry on lite.plans (expires_at);
create index if not exists swap_quotes_expiry on lite.swap_quotes (expires_at);
-- A plan is deleted only when none of its transactions is pending, and deleting it sets plan_id null on the rest: both
-- look transactions up by plan. A transaction without a plan is left out: nothing looks it up by plan.
create index if not exists tx_log_plan on lite.tx_log (plan_id) where plan_id is not null;

-- ------------------------------------------------------------------------------------------------ timeouts

-- lite_api's statements have a time limit, so a slow or abusive statement can't hold one of the pool's connections
-- without end. These are the role's own settings, which a session takes when it logs in as lite_api: the pooler opens
-- its server connections for lite_api as lite_api (LITE_DB_URL names that role), so each of them, and every statement
-- the functions send through it, has them. A server connection the pooler opened before this migration keeps the old
-- defaults until the pooler replaces it. A session could still change them (SET), and nothing in the functions does;
-- SET ROLE lite_api (as the SQL tests use) doesn't take them, only a login does.
--
-- statement_timeout, 60 s. Every statement the functions send is an indexed lookup, a write of a few rows, one batch of
-- at most 1000 deletes (the hourly housekeeping), or a read an API request answers, and each takes milliseconds at
-- today's sizes. The longest legitimate ones wait rather than work:
-- - a testnet faucet tap or Friendbot activation waits on its address's advisory lock while another request for the
--   same address holds it through Friendbot's round (_shared/account.ts: Friendbot's answer, then up to 20 one-second
--   checks that the account exists and up to 6 reads of Horizon's record of the funding), which ends within 30 s
--   (FRIENDBOT_ROUND_MS: Friendbot's request and each Horizon read carry a time limit, the checks stop at it, and a
--   round that runs out answers 504 friendbot_slow), so that wait is about half of this limit at most (the round and
--   the few short statements around it);
-- - the indexer's truncate after a testnet reset or a new deployment (lite-indexer/jobs/reset.ts) waits for the reads
--   in flight on those tables, each a fraction of a second.
-- The functions' own limits are of the same order: the indexer starts no job after 45 s and the cron call gives up
-- after 55 s (lite-indexer/index.ts), and the gateway answers an API request that has sent nothing for 150 s with 504.
-- So 60 s: twice the longest Friendbot round, longer than the indexer's whole budget, well inside the gateway's limit.
-- A statement past it fails with 57014 (query_canceled): its request answers 500 and its transaction rolls back; a job
-- records the error and its next run tries again.
--
-- idle_in_transaction_session_timeout, 150 s. A faucet tap and a Friendbot activation keep a transaction (and their
-- address's lock) open while Friendbot answers, 30 s at most by the functions' own limit. An instance that stops
-- mid-transaction (or one deployed before that limit, whose Friendbot request had none) would otherwise keep that
-- transaction, its locks and the server connection until the pooler noticed. 150 s is the gateway's limit, so no
-- request is still waiting on a transaction idle that long. When it fires, Postgres ends that session: the transaction
-- rolls back and the pooler opens another connection.
--
-- Each runs again unchanged. Setting a role's defaults takes CREATEROLE with ADMIN OPTION on lite_api, or a superuser;
-- a role without them changes nothing, and a warning names it and says who can.
do $$
begin
  alter role lite_api set statement_timeout = '60s';
  alter role lite_api set idle_in_transaction_session_timeout = '150s';
exception when insufficient_privilege then
  raise warning 'lite_api''s statement_timeout and idle_in_transaction_session_timeout are unchanged: % may not set them; '
                'only a role with CREATEROLE and ADMIN OPTION on lite_api, or a superuser, can', current_user;
end $$;
