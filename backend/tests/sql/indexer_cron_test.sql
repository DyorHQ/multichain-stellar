-- Signed indexer calls and pg_net's grants (migrations 20261011000002, 20261121000019 and 20261121000020;
-- supabase/functions/_shared/cron.ts; docs/DESIGN-stellar-parity.md §6.1, §6.15):
-- 1. lite.indexer_calls records each signed moment once, deletes moments older than a day, and is closed to everyone
--    but lite_api; migration 20 skips where schema net doesn't exist.
-- 2. The cron job, scheduled against stand-ins for pg_cron, pg_net and Vault (and the real pgcrypto in schema
--    extensions), sends the moment and its HMAC under the Vault secret, never the secret, signed as the indexer checks it
--    (one vector, shared with backend/tests/unit/indexer_auth.test.ts); scheduling it again leaves one job.
-- 3. With pg_net's objects owned by the applying role, PUBLIC, anon, authenticated and lite_api are left nothing on
--    schema net, and the applying role still queues the cron job's call; the file runs again.
-- 4. With pg_net's objects owned by another role that granted their privileges, the applying role (no superuser)
--    revokes what it can: a REVOKE it may not make skips that object, the rest still runs, and the privileges the
--    owner granted stay.
-- One transaction, rolled back: the roles, schemas and rows made here are all undone.
begin;

-- 0. Migration 19 runs again on a database that already has it; migration 20 skips: there is no schema net yet.
set local client_min_messages = warning;
\ir ../../supabase/migrations/20261121000019_lite_indexer_calls.sql
\ir ../../supabase/migrations/20261121000020_lite_net_grants.sql
reset client_min_messages;

-- 1. lite.indexer_calls: RLS with lite_api's policy, nothing for PUBLIC, anon or authenticated; as lite_api, the
-- indexer's own statement (lite-indexer/index.ts firstCall) records a moment the first time only, and deletes moments
-- recorded more than a day ago.
do $$
declare
  r text;
  got bigint;
  claim constant text := $s$with expired as (delete from lite.indexer_calls where received_at < now() - interval '1 day')
    insert into lite.indexer_calls (at) values ($1) on conflict (at) do nothing returning at$s$;
begin
  if to_regnamespace('net') is not null then raise exception 'schema net exists before the stand-ins'; end if;
  if not (select relrowsecurity from pg_class where oid = 'lite.indexer_calls'::regclass) then
    raise exception 'RLS is off on lite.indexer_calls';
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'lite' and tablename = 'indexer_calls' and policyname = 'lite_api_all') then
    raise exception 'no lite_api_all policy on lite.indexer_calls';
  end if;
  foreach r in array array['public', 'anon', 'authenticated'] loop
    if exists (select 1 from unnest(array['select', 'insert', 'update', 'delete', 'truncate', 'references', 'trigger']) as p
                where has_table_privilege(r, 'lite.indexer_calls', p)) then
      raise exception '% holds a privilege on lite.indexer_calls', r;
    end if;
  end loop;
  if exists (select 1 from unnest(array['select', 'insert', 'update', 'delete']) as p
              where not has_table_privilege('lite_api', 'lite.indexer_calls', p)) then
    raise exception 'lite_api lacks select, insert, update or delete on lite.indexer_calls';
  end if;

  execute 'set local role lite_api';
  insert into lite.indexer_calls (at, received_at) values (1000000000, now() - interval '2 days');
  execute claim into got using 1795219200::bigint;
  if got is distinct from 1795219200 then raise exception 'the first call for a moment was not recorded'; end if;
  if exists (select 1 from lite.indexer_calls where at = 1000000000) then
    raise exception 'a moment recorded two days ago was not deleted';
  end if;
  got := null;
  execute claim into got using 1795219200::bigint;
  if got is not null then raise exception 'the same moment was recorded twice'; end if;
  begin
    insert into lite.indexer_calls (at) values (0);
    raise exception 'a moment of 0 was recorded';
  exception when check_violation then null;
  end;
  execute 'reset role';
  raise notice 'ok: lite.indexer_calls records a moment once, for lite_api only';
end $$;

-- 2. The cron job, against stand-ins: pgcrypto (the real extension) in schema extensions; Vault's decrypted_secrets
-- with the indexer's URL and the cron secret; pg_cron's job table with schedule and unschedule; pg_net's queue,
-- responses and http_post (running as its owner, as pg_net's does) and one more function, granted as the platform
-- grants them: everything to PUBLIC, usage and execute to anon and authenticated. lite_api also gets one direct grant,
-- so that its revoke below has something to remove.
create schema extensions;
create extension pgcrypto with schema extensions;
create schema vault;
create table vault.decrypted_secrets (name text primary key, decrypted_secret text);
insert into vault.decrypted_secrets values
  ('lite_indexer_url', 'https://lite.example.test/functions/v1/lite-indexer'),
  ('lite_cron_secret', 'test-cron-secret-0123456789abcdef');
create schema cron;
create table cron.job (jobid bigserial primary key, jobname text not null, schedule text not null, command text not null);
create function cron.schedule(p_name text, p_schedule text, p_command text) returns bigint language sql as $$
  insert into cron.job (jobname, schedule, command) values (p_name, p_schedule, p_command) returning jobid
$$;
create function cron.unschedule(p_jobid bigint) returns boolean language sql as $$
  with gone as (delete from cron.job where jobid = p_jobid returning 1) select exists (select 1 from gone)
$$;

-- pg_net's objects in schema net, made by the current role, with the platform's grants. Section 4 makes them again
-- under another owner.
create function pg_temp.net_stand_ins() returns void language plpgsql as $f$
begin
  create table net.http_request_queue (id bigserial primary key, method text not null, url text not null, headers jsonb,
                                       body bytea, timeout_milliseconds integer not null);
  create table net._http_response (id bigint, status_code integer, content text, created timestamptz not null default now());
  create function net.http_post(url text, body jsonb default '{}', params jsonb default '{}',
                                headers jsonb default '{"Content-Type": "application/json"}', timeout_milliseconds integer default 5000)
    returns bigint language sql security definer set search_path = net, pg_temp as $p$
      insert into net.http_request_queue (method, url, headers, body, timeout_milliseconds)
      values ('POST', url, headers, convert_to(body::text, 'UTF8'), timeout_milliseconds) returning id
    $p$;
  create function net.worker_restart() returns boolean language sql as $p$ select true $p$;
  grant usage on schema net to public;
  grant all on all tables in schema net to public;
  grant all on all sequences in schema net to public;
  grant execute on all functions in schema net to public;
  grant usage on schema net to anon, authenticated;
  grant execute on all functions in schema net to anon, authenticated;
end
$f$;
create schema net;
do $$ begin perform pg_temp.net_stand_ins(); end $$;
grant select on net._http_response to lite_api;

set local client_min_messages = warning;
\ir ../../supabase/migrations/20261011000002_lite_cron.sql
reset client_min_messages;

-- The job, run once as pg_cron would: one queued request, signed, with neither the secret nor its header.
do $$
declare
  secret constant text := 'test-cron-secret-0123456789abcdef';
  job record;
  q record;
  at text;
begin
  if (select count(*) from cron.job where jobname = 'lite-indexer') <> 1 then raise exception 'not exactly one lite-indexer job'; end if;
  select * into strict job from cron.job where jobname = 'lite-indexer';
  if job.schedule <> '* * * * *' then raise exception 'the job runs on %, not every minute', job.schedule; end if;
  if position(secret in job.command) > 0 then raise exception 'the job''s command holds the secret'; end if;
  if position('x-cron-secret' in job.command) > 0 then raise exception 'the job still sends x-cron-secret'; end if;
  execute job.command;
  if (select count(*) from net.http_request_queue) <> 1 then raise exception 'the job queued no request, or more than one'; end if;
  select * into strict q from net.http_request_queue;
  if (select array_agg(k order by k) from jsonb_object_keys(q.headers) as k) is distinct from
     array['content-type', 'x-cron-at', 'x-cron-signature'] then
    raise exception 'the call''s headers are %', (select array_agg(k order by k) from jsonb_object_keys(q.headers) as k);
  end if;
  if exists (select 1 from jsonb_each_text(q.headers) as h where h.value = secret) then
    raise exception 'a header carries the secret';
  end if;
  at := q.headers->>'x-cron-at';
  if at !~ '^[1-9][0-9]{9,10}$' then raise exception 'x-cron-at is not unix seconds: %', at; end if;
  if abs(at::bigint - extract(epoch from clock_timestamp())) > 5 then raise exception 'x-cron-at is not now: %', at; end if;
  if q.headers->>'x-cron-signature' is distinct from encode(extensions.hmac('lite-indexer:' || at, secret, 'sha256'), 'hex') then
    raise exception 'x-cron-signature is not the HMAC of the moment under the Vault secret';
  end if;
  if q.headers->>'x-cron-signature' !~ '^[0-9a-f]{64}$' then raise exception 'x-cron-signature is not lowercase hex'; end if;
  if (q.method, q.url, q.timeout_milliseconds, convert_from(q.body, 'UTF8'))
     is distinct from ('POST', 'https://lite.example.test/functions/v1/lite-indexer', 55000, '{}') then
    raise exception 'the call is %', row(q.method, q.url, q.timeout_milliseconds, convert_from(q.body, 'UTF8'));
  end if;
  -- The vector backend/tests/unit/indexer_auth.test.ts checks _shared/cron.ts against: the same message and hex.
  if encode(extensions.hmac('lite-indexer:1795219200', secret, 'sha256'), 'hex')
     <> '42a28845c4f113a9208ea5985d1b9d367305c463dc44fd613b3d29b3ad7d9539' then
    raise exception 'the SQL signature differs from the indexer''s vector';
  end if;
  raise notice 'ok: the cron job sends the moment and its HMAC, never the secret';
end $$;

-- Scheduled again: still one job.
set local client_min_messages = warning;
\ir ../../supabase/migrations/20261011000002_lite_cron.sql
reset client_min_messages;
do $$ begin
  if (select count(*) from cron.job where jobname = 'lite-indexer') <> 1 then raise exception 'scheduling again left more than one job'; end if;
end $$;

-- 3. pg_net's grants, applied by the owner of its objects (the CI superuser): PUBLIC, anon, authenticated and lite_api
-- are left nothing on schema net, its tables, its sequence and its functions; the applying role still queues the cron
-- job's call. Applied twice.
set local client_min_messages = warning;
\ir ../../supabase/migrations/20261121000020_lite_net_grants.sql
\ir ../../supabase/migrations/20261121000020_lite_net_grants.sql
reset client_min_messages;
do $$
declare
  r text;
  before int := (select count(*) from net.http_request_queue);
begin
  foreach r in array array['public', 'anon', 'authenticated', 'lite_api'] loop
    if has_schema_privilege(r, 'net', 'usage') then raise exception '% may use schema net', r; end if;
    if has_table_privilege(r, 'net.http_request_queue', 'select') or has_table_privilege(r, 'net.http_request_queue', 'insert') then
      raise exception '% may read or write net.http_request_queue', r;
    end if;
    if has_table_privilege(r, 'net._http_response', 'select') or has_table_privilege(r, 'net._http_response', 'insert') then
      raise exception '% may read or write net._http_response', r;
    end if;
    if has_sequence_privilege(r, 'net.http_request_queue_id_seq', 'usage') then raise exception '% may use the queue''s sequence', r; end if;
    if has_function_privilege(r, 'net.http_post(text, jsonb, jsonb, jsonb, integer)', 'execute')
       or has_function_privilege(r, 'net.worker_restart()', 'execute') then
      raise exception '% may execute a net function', r;
    end if;
  end loop;
  if not has_function_privilege(current_user, 'net.http_post(text, jsonb, jsonb, jsonb, integer)', 'execute') then
    raise exception 'the applying role lost net.http_post';
  end if;
  execute (select command from cron.job where jobname = 'lite-indexer');
  if (select count(*) from net.http_request_queue) <> before + 1 then raise exception 'the cron job no longer queues its call'; end if;
  raise notice 'ok: PUBLIC, anon, authenticated and lite_api hold nothing in schema net; the cron job still queues';
end $$;

-- 4. pg_net owned by another role, as on the hosted project: lite_test_net_owner makes the objects and grants them,
-- the runner (no superuser) gets usage on schema net and execute on http_post with grant option, and nothing at all on
-- net.worker_restart, so revoking that one is refused. The runner has granted execute on http_post to lite_api itself.
-- Applied as the runner, the file finishes: the refused REVOKE skips its object, the runner's own grant to lite_api is
-- revoked after it, and the owner's grants stay, which the file's warning and hosted-deploy.sh verify then name.
create role lite_test_net_owner nologin;
create role lite_test_net_runner nologin;
set local client_min_messages = warning;
drop schema net cascade;
reset client_min_messages;
create schema net authorization lite_test_net_owner;
set local role lite_test_net_owner;
do $$ begin perform pg_temp.net_stand_ins(); end $$;
revoke all on function net.worker_restart() from public, anon, authenticated;
grant usage on schema net to lite_test_net_runner;
grant execute on function net.http_post(text, jsonb, jsonb, jsonb, integer) to lite_test_net_runner with grant option;
set local role lite_test_net_runner;
grant execute on function net.http_post(text, jsonb, jsonb, jsonb, integer) to lite_api;
-- The REVOKEs that find no grant of the runner's own to remove each warn; only errors are shown here.
set local client_min_messages = error;
\ir ../../supabase/migrations/20261121000020_lite_net_grants.sql
reset client_min_messages;
reset role;
do $$
declare runner oid := 'lite_test_net_runner'::regrole;
begin
  if exists (select 1 from aclexplode((select proacl from pg_proc where oid = 'net.http_post(text, jsonb, jsonb, jsonb, integer)'::regprocedure)) as a
              where a.grantor = runner and a.grantee = 'lite_api'::regrole) then
    raise exception 'the runner''s own grant to lite_api was not revoked';
  end if;
  if not has_table_privilege('public', 'net.http_request_queue', 'select') then
    raise exception 'the owner''s grant to PUBLIC was revoked by a role that did not make it';
  end if;
  if not (has_schema_privilege('lite_test_net_runner', 'net', 'usage')
          and has_function_privilege('lite_test_net_runner', 'net.http_post(text, jsonb, jsonb, jsonb, integer)', 'execute')) then
    raise exception 'the runner lost its own use of pg_net';
  end if;
  execute 'set local role lite_test_net_runner';
  perform net.http_post('https://lite.example.test/functions/v1/lite-indexer', '{}'::jsonb);
  execute 'reset role';
  raise notice 'ok: a REVOKE the runner may not make skips its object; the owner''s grants stay, the runner still queues';
end $$;

rollback;
