-- lite_api's privileges in schema lite (migration 20261121000021; docs/DESIGN-stellar-parity.md §6.15): SELECT, INSERT
-- and UPDATE on every table; TRUNCATE exactly on the tables the indexer clears after a reset
-- (lite-indexer/jobs/reset.ts INDEXED_TABLES, lite-indexer/v2_events.ts V2_INDEXED_TABLES); DELETE exactly on those and
-- on the tables something running as lite_api deletes from; REFERENCES and TRIGGER nowhere. A table created later gets
-- SELECT, INSERT and UPDATE by default, never DELETE or TRUNCATE. As lite_api, a reset's truncate and the code's
-- deletes still work, and every other truncate or delete is refused. Every lite function fixes its search_path.
-- Steps 1 to 4 check the database as the migrations leave it, so the two lists below are lite_api's after every
-- migration: the migration's own, with what later migrations grant or revoke
-- (backend/tests/unit/lite_api_grants.test.ts checks that they are). Step 5 then runs the migration again: it gives
-- back what it keeps, and takes DELETE and TRUNCATE out of every role's default privileges in schema lite, not only its
-- own. One transaction, rolled back.
begin;

-- 1. Table by table, each privilege checked on its own (has_table_privilege with a list answers true when any one of
--    them is held), and every listed table exists.
do $$
declare
  truncate_keep constant text[] := array[
    'lite.launch_trades', 'lite.launches', 'lite.pool_swaps', 'lite.creator_claims', 'lite.token_events',
    'lite.token_balances', 'lite.watch_contracts', 'lite.watch_groups', 'lite.indexer_cursors',
    'lite.v2_events', 'lite.launch_rewards', 'lite.reward_releases', 'lite.locker_positions', 'lite.harvests',
    'lite.refunds', 'lite.creator_owed', 'lite.pool_candidates', 'lite.keeper_alerts', 'lite.watch_v2_contracts',
    'lite.watch_v2_groups'];
  delete_keep constant text[] := truncate_keep || array[
    'lite.job_runs', 'lite.ref_candles', 'lite.earn_snapshots', 'lite.ttl_checks', 'lite.media_uploads',
    'lite.auth_refresh', 'lite.auth_nonces', 'lite.plans', 'lite.swap_quotes', 'lite.keeper_skip', 'lite.rate_counts',
    'lite.indexer_calls',
    -- migration 20261122000022: public profiles, their held handles, reports and blocks (_shared/profiles.ts)
    'lite.profiles', 'lite.handle_holds', 'lite.profile_reports', 'lite.blocks'];
  t text;
  p text;
  missing text;
  n int := 0;
begin
  select string_agg(k, ', ') into missing from unnest(delete_keep) as k where to_regclass(k) is null;
  if missing is not null then raise exception 'listed, but not a table: %', missing; end if;
  for t in select format('lite.%I', tablename) from pg_tables where schemaname = 'lite' order by tablename loop
    n := n + 1;
    foreach p in array array['select', 'insert', 'update'] loop
      if not has_table_privilege('lite_api', t, p) then raise exception 'lite_api lacks % on %', upper(p), t; end if;
    end loop;
    foreach p in array array['references', 'trigger'] loop
      if has_table_privilege('lite_api', t, p) then raise exception 'lite_api holds % on %', upper(p), t; end if;
    end loop;
    if has_table_privilege('lite_api', t, 'truncate') and not t = any (truncate_keep) then
      raise exception 'lite_api holds TRUNCATE on %, which the indexer never clears', t;
    end if;
    if not has_table_privilege('lite_api', t, 'truncate') and t = any (truncate_keep) then
      raise exception 'lite_api lacks TRUNCATE on %, which a reset clears', t;
    end if;
    if has_table_privilege('lite_api', t, 'delete') and not t = any (delete_keep) then
      raise exception 'lite_api holds DELETE on %, which nothing deletes from', t;
    end if;
    if not has_table_privilege('lite_api', t, 'delete') and t = any (delete_keep) then
      raise exception 'lite_api lacks DELETE on %, which the code deletes from', t;
    end if;
  end loop;
  raise notice 'ok: % lite tables, SELECT, INSERT and UPDATE on each, TRUNCATE on %, DELETE on %',
    n, cardinality(truncate_keep), cardinality(delete_keep);
end $$;

-- 2. A table the role that applies the migrations creates now: lite_api can read, add and change its rows, and can
--    neither delete nor truncate them. No role's default privileges in schema lite give lite_api DELETE or TRUNCATE.
create table lite.privilege_probe (x int);
do $$
declare p text;
begin
  foreach p in array array['select', 'insert', 'update'] loop
    if not has_table_privilege('lite_api', 'lite.privilege_probe', p) then
      raise exception 'a new lite table doesn''t give lite_api %', upper(p);
    end if;
  end loop;
  foreach p in array array['delete', 'truncate'] loop
    if has_table_privilege('lite_api', 'lite.privilege_probe', p) then
      raise exception 'a new lite table gives lite_api %', upper(p);
    end if;
  end loop;
  if exists (select 1 from pg_default_acl d
               cross join lateral aclexplode(d.defaclacl) a
              where d.defaclnamespace = 'lite'::regnamespace and d.defaclobjtype = 'r'
                and a.grantee = 'lite_api'::regrole and a.privilege_type in ('DELETE', 'TRUNCATE')) then
    raise exception 'a default privilege in schema lite still gives lite_api DELETE or TRUNCATE';
  end if;
  raise notice 'ok: a table created later gives lite_api neither DELETE nor TRUNCATE';
end $$;
drop table lite.privilege_probe;

-- 3. As lite_api: a reset's truncate and the deletes the code makes go through, lite.take_rates' cleanup among them;
--    every other truncate or delete is refused.
insert into lite.rate_counts (window_start, class, key, hits) values ('2026-11-21 15:00:00+00', 'auth', repeat('e', 64), 1);
do $$
declare
  refused text[] := array[
    'truncate lite.auth_nonces', 'truncate lite.sponsorships', 'truncate lite.moments', 'truncate lite.keeper_skip',
    'truncate lite.profiles', 'truncate lite.blocks',
    'delete from lite.tx_log', 'delete from lite.testers', 'delete from lite.sponsorships', 'delete from lite.invites',
    'delete from lite.moments', 'delete from lite.bridge_transfers', 'delete from lite.launch_metadata'];
  q text;
  r record;
begin
  execute 'set local role lite_api';
  truncate lite.indexer_cursors, lite.keeper_alerts;
  delete from lite.auth_nonces where false;
  delete from lite.plans where false;
  delete from lite.indexer_calls where received_at < now() - interval '1 day';
  delete from lite.keeper_skip where false;
  delete from lite.profiles where false;
  delete from lite.handle_holds where false;
  delete from lite.profile_reports where false;
  delete from lite.blocks where false;
  select * into r from lite.take_rates(array['auth'], array[repeat('f', 64)], array[5], '2026-11-21 15:05:20+00');
  foreach q in array refused loop
    begin
      execute q;
      raise exception 'lite_api may: %', q;
    exception when insufficient_privilege then null;
    end;
  end loop;
  execute 'reset role';
  if exists (select 1 from lite.rate_counts where window_start = '2026-11-21 15:00:00+00') then
    raise exception 'lite.take_rates, run as lite_api, left a window five minutes old';
  end if;
  raise notice 'ok: lite_api clears and deletes where the code does, and is refused elsewhere';
end $$;

-- 4. Every lite function fixes its search_path, lite.candles included.
do $$
declare missing text;
begin
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into missing
    from pg_proc p
   where p.pronamespace = 'lite'::regnamespace
     and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) as c where c like 'search_path=%');
  if missing is not null then raise exception 'no fixed search_path: %', missing; end if;
  if to_regprocedure('lite.candles(text, text, integer)') is not null
     and not (select 'search_path=lite, pg_temp' = any (proconfig) from pg_proc
               where oid = 'lite.candles(text, text, integer)'::regprocedure) then
    raise exception 'lite.candles'' search_path is not lite, pg_temp';
  end if;
  raise notice 'ok: every lite function fixes its search_path';
end $$;

-- 5. The migration again, last: running it again takes back a DELETE or TRUNCATE a later migration granted, so this
--    step checks only what the migration itself gives and takes. Before it runs, another role's default privileges in
--    schema lite give lite_api everything, as migration 04's did for the role that applied it, and a table of each kind
--    has lost what it keeps: a reset table its TRUNCATE and DELETE, a table the code deletes from its DELETE.
--    Afterwards both have them again, a table either role creates gives lite_api neither DELETE nor TRUNCATE, and no
--    default privilege in schema lite does.
create role lite_test_table_owner nologin;
grant usage, create on schema lite to lite_test_table_owner;
alter default privileges for role lite_test_table_owner in schema lite
  grant select, insert, update, delete, truncate on tables to lite_api;
revoke delete, truncate on lite.keeper_alerts from lite_api;
revoke delete on lite.job_runs from lite_api;
set local client_min_messages = warning;
\ir ../../supabase/migrations/20261121000021_lite_api_least_privilege.sql
reset client_min_messages;
create table lite.privilege_probe (x int);
set local role lite_test_table_owner;
create table lite.privilege_probe_owned (x int);
reset role;
do $$
declare
  t text;
  p text;
begin
  foreach p in array array['delete', 'truncate'] loop
    if not has_table_privilege('lite_api', 'lite.keeper_alerts', p) then
      raise exception 'run again, the migration didn''t give back % on lite.keeper_alerts, which a reset clears',
        upper(p);
    end if;
  end loop;
  if not has_table_privilege('lite_api', 'lite.job_runs', 'delete') then
    raise exception 'run again, the migration didn''t give back DELETE on lite.job_runs, which the code deletes from';
  end if;
  if has_table_privilege('lite_api', 'lite.job_runs', 'truncate') then
    raise exception 'run again, the migration gave TRUNCATE on lite.job_runs, which no reset clears';
  end if;
  foreach t in array array['lite.privilege_probe', 'lite.privilege_probe_owned'] loop
    foreach p in array array['select', 'insert', 'update'] loop
      if not has_table_privilege('lite_api', t, p) then
        raise exception 'a new lite table (%, owned by %) doesn''t give lite_api %', t,
          (select pg_get_userbyid(relowner) from pg_class where oid = t::regclass), upper(p);
      end if;
    end loop;
    foreach p in array array['delete', 'truncate'] loop
      if has_table_privilege('lite_api', t, p) then
        raise exception 'a new lite table (%, owned by %) gives lite_api %', t,
          (select pg_get_userbyid(relowner) from pg_class where oid = t::regclass), upper(p);
      end if;
    end loop;
  end loop;
  if exists (select 1 from pg_default_acl d
               cross join lateral aclexplode(d.defaclacl) a
              where d.defaclnamespace = 'lite'::regnamespace and d.defaclobjtype = 'r'
                and a.grantee = 'lite_api'::regrole and a.privilege_type in ('DELETE', 'TRUNCATE')) then
    raise exception 'a default privilege in schema lite still gives lite_api DELETE or TRUNCATE';
  end if;
  raise notice 'ok: run again, the migration gives back what it keeps; a table created later, by either role, '
               'gives lite_api neither DELETE nor TRUNCATE';
end $$;
drop table lite.privilege_probe, lite.privilege_probe_owned;

rollback;
