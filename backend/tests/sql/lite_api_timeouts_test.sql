-- lite_api's timeouts (migration 20261121000021; docs/DESIGN-stellar-parity.md §6.15): the role's own settings, which a
-- session takes when it logs in as lite_api (as the pooler's server connections for LITE_DB_URL do), give it a 60 s
-- statement timeout and a 150 s idle-in-transaction timeout in every database, and running the migration again leaves
-- them as they are. A statement lite_api runs past its statement timeout raises 57014 (query_canceled), the code the
-- migration's comment names: here with a short override, since SET ROLE doesn't take a role's login settings and a
-- test can't wait 60 s, so this part shows the cancellation's code, not the role's value (parts 1 and 2 check that).
-- One transaction, rolled back.
begin;

-- 1. The role's settings, for every database (setdatabase 0), as the migrations leave them.
do $$
declare
  settings text[];
begin
  select setconfig into settings from pg_db_role_setting where setrole = 'lite_api'::regrole and setdatabase = 0;
  if settings is null or not ('statement_timeout=60s' = any (settings)) then
    raise exception 'lite_api''s settings are %, without statement_timeout=60s', settings;
  end if;
  if not ('idle_in_transaction_session_timeout=150s' = any (settings)) then
    raise exception 'lite_api''s settings are %, without idle_in_transaction_session_timeout=150s', settings;
  end if;
  raise notice 'ok: lite_api logs in with statement_timeout 60s and idle_in_transaction_session_timeout 150s';
end $$;

-- 2. The migration again: the same two settings, once each.
set local client_min_messages = warning;
\ir ../../supabase/migrations/20261121000021_lite_api_least_privilege.sql
reset client_min_messages;
do $$
declare
  settings text[];
begin
  select setconfig into settings from pg_db_role_setting where setrole = 'lite_api'::regrole and setdatabase = 0;
  if (select count(*) from unnest(settings) c where c in ('statement_timeout=60s', 'idle_in_transaction_session_timeout=150s')) <> 2
     or (select count(*) from unnest(settings) c where c like 'statement_timeout=%' or c like 'idle_in_transaction_session_timeout=%') <> 2 then
    raise exception 'run again, lite_api''s settings are %', settings;
  end if;
  raise notice 'ok: run again, the migration leaves lite_api''s timeouts as they were';
end $$;

-- 3. As lite_api, a statement that runs past its statement timeout raises 57014: the override is short (0.2 s against
--    a 2 s sleep) so the test doesn't wait the role's 60 s. The block below catches the error so that this script can
--    finish; without it, as in the functions, the error ends the statement's transaction. Last, since the override
--    lasts to the end of the transaction.
set local role lite_api;
set local statement_timeout = '200ms';
do $$
begin
  begin
    perform pg_sleep(2);
    raise exception 'a statement past lite_api''s statement timeout ran to its end';
  exception when query_canceled then
    raise notice 'ok: a lite_api statement past its timeout raises %', sqlstate;
  end;
end $$;
reset role;

rollback;
