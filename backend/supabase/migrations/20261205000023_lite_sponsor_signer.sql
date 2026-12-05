-- lite_sponsor_signer: the sponsor signing service's read-only role (backend/sponsor-signer/records.ts). Before the
-- service signs an account's setup, a setup trustline or a starter swap's fee-bump, it finds the request here: the plan
-- step holding the transaction's hash, and the sponsorship the API reserved for it. It reads those columns of those two
-- tables and nothing else, and writes nothing.
--
-- NOLOGIN and without a password here (log_statement = ddl would log it): the owner gives it a login and a password out
-- of band, in the project's SQL editor, only for a project whose signing service needs it (mainnet):
--   alter role lite_sponsor_signer login password '...';
-- A project that never runs the service keeps a role that can't connect.
--
-- RLS stays on: one select policy per table for this role, beside lite_api's. Every statement can run again.
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'lite_sponsor_signer') then
    create role lite_sponsor_signer nologin noinherit nocreatedb nocreaterole nobypassrls connection limit 4;
  end if;
end $$;

grant usage on schema lite to lite_sponsor_signer;
grant select (id, address, steps, expires_at) on lite.plans to lite_sponsor_signer;
grant select (id, address, kind, status, fee_reserved, created_at) on lite.sponsorships to lite_sponsor_signer;

drop policy if exists lite_sponsor_signer_read on lite.plans;
create policy lite_sponsor_signer_read on lite.plans for select to lite_sponsor_signer using (true);
drop policy if exists lite_sponsor_signer_read on lite.sponsorships;
create policy lite_sponsor_signer_read on lite.sponsorships for select to lite_sponsor_signer using (true);

-- A request waits on these reads, and the API waits on the request (sponsor_signer.ts SIGNER_TIMEOUT_MS, 10 s).
alter role lite_sponsor_signer set statement_timeout = '3s';
alter role lite_sponsor_signer set idle_in_transaction_session_timeout = '5s';
