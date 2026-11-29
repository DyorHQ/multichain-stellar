-- Runs the lite-indexer Edge Function every minute (pg_cron + pg_net), with a signed call (_shared/cron.ts). Each call
-- carries the moment it was made, x-cron-at (unix seconds, from the database clock), and x-cron-signature, the
-- HMAC-SHA256 of 'lite-indexer:' and that moment under the Vault secret lite_cron_secret, in hex. The secret itself is
-- never sent, so it is never in pg_net's queue either. The indexer answers each signed moment once, within two minutes.
--
-- The URL and the cron secret come from Vault, created once per project (new-testnet-secrets.ts --vault-sql writes
-- both, hosted-deploy.sh vault applies them):
--   select vault.create_secret('https://<ref>.supabase.co/functions/v1/lite-indexer', 'lite_indexer_url');
--   select vault.create_secret('<random>', 'lite_cron_secret');   -- same value as the LITE_CRON_SECRET function secret
-- Without the lite_cron_secret entry the call's headers are null: the call fails, or the indexer refuses it, and it shows
-- in cron.job_run_details; nothing the indexer accepts is ever sent unsigned.
--
-- The signature is pgcrypto's hmac in schema extensions, where Supabase installs pgcrypto. Without it this file raises
-- and schedules nothing, rather than a job that would fail every minute.
--
-- This file is the job's definition and can run again (unschedule, then schedule): hosted-deploy.sh cron applies it
-- after every other migration, then 20261121000020_lite_net_grants.sql. After a change here, run that step again.
--
-- The job and the indexer change together: this job sends only signed calls, and the indexer answers only those
-- (lite-indexer/index.ts, _shared/cron.ts). Apply this file right after the functions that verify signed calls are
-- deployed (hosted-deploy.sh functions, vault, then cron), never before them: between the two steps the indexer
-- refuses each call and indexing waits. Rolling the functions back to an earlier version means applying that
-- version's copy of this file as well.
-- Skipped where pg_cron and pg_net aren't available (plain Postgres in CI and the local stack), unless cron.schedule
-- exists already (the stand-ins of backend/tests/sql/indexer_cron_test.sql).
do $outer$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron')
     and exists (select 1 from pg_available_extensions where name = 'pg_net') then
    create extension if not exists pg_cron;
    create extension if not exists pg_net;
  elsif to_regprocedure('cron.schedule(text, text, text)') is null then
    raise notice 'pg_cron/pg_net not available: lite-indexer schedule skipped';
    return;
  end if;
  if to_regprocedure('extensions.hmac(text, text, text)') is null then
    raise exception 'pgcrypto in schema extensions signs the indexer''s calls (extensions.hmac): lite-indexer not scheduled';
  end if;
  perform cron.unschedule(jobid) from cron.job where jobname = 'lite-indexer';
  perform cron.schedule('lite-indexer', '* * * * *', $job$
    select net.http_post(
      url := (select decrypted_secret from vault.decrypted_secrets where name = 'lite_indexer_url'),
      headers := (
        select jsonb_build_object(
          'content-type', 'application/json',
          'x-cron-at', c.at,
          'x-cron-signature', encode(extensions.hmac('lite-indexer:' || c.at, s.decrypted_secret, 'sha256'), 'hex'))
          from (select floor(extract(epoch from clock_timestamp()))::bigint::text as at) as c,
               vault.decrypted_secrets as s
         where s.name = 'lite_cron_secret'),
      body := '{}'::jsonb,
      timeout_milliseconds := 55000)
  $job$);
end
$outer$;
