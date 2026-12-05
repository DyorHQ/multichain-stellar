-- lite_sponsor_signer (migration 20261205000023): it can't log in until the owner gives it a login; it reads the
-- columns of lite.plans and lite.sponsorships the signing service looks up, through RLS, and nothing else; it writes
-- nothing; and the migration runs again. One transaction, rolled back.
begin;

set local client_min_messages = warning;
\ir ../../supabase/migrations/20261205000023_lite_sponsor_signer.sql
reset client_min_messages;

do $$
begin
  if (select rolcanlogin or rolbypassrls or rolsuper from pg_roles where rolname = 'lite_sponsor_signer') then
    raise exception 'lite_sponsor_signer can log in, bypass RLS or is a superuser';
  end if;
  if not has_column_privilege('lite_sponsor_signer', 'lite.plans', 'steps', 'select') then raise exception 'cannot read plans.steps'; end if;
  if has_column_privilege('lite_sponsor_signer', 'lite.plans', 'kind', 'select') then raise exception 'reads plans.kind'; end if;
  if not has_column_privilege('lite_sponsor_signer', 'lite.sponsorships', 'fee_reserved', 'select') then raise exception 'cannot read sponsorships.fee_reserved'; end if;
  if has_column_privilege('lite_sponsor_signer', 'lite.sponsorships', 'ip_hash', 'select') then raise exception 'reads sponsorships.ip_hash'; end if;
  if has_table_privilege('lite_sponsor_signer', 'lite.sponsorships', 'insert') or has_table_privilege('lite_sponsor_signer', 'lite.sponsorships', 'update')
     or has_table_privilege('lite_sponsor_signer', 'lite.plans', 'update') or has_table_privilege('lite_sponsor_signer', 'lite.plans', 'delete') then
    raise exception 'lite_sponsor_signer can write';
  end if;
  if has_table_privilege('lite_sponsor_signer', 'lite.tx_log', 'select') then raise exception 'reads lite.tx_log'; end if;
end $$;

-- As the role, the lookup records.ts makes finds a reserved sponsorship and its plan step.
insert into lite.plans (id, address, kind, steps)
values ('3f1c2a9e-0000-4000-8000-0000000000aa', 'G' || repeat('A', 55), 'activate',
        '[{"id": "s1", "hash": "abcd"}]'::jsonb);
insert into lite.sponsorships (id, address, kind, ip_hash, fee_reserved)
values ('3f1c2a9e-0000-4000-8000-0000000000bb', 'G' || repeat('A', 55), 'activate',
        repeat('a', 64), 100);

set local role lite_sponsor_signer;
do $$
declare found boolean;
begin
  select exists (
    select 1 from lite.sponsorships s
     where s.id = '3f1c2a9e-0000-4000-8000-0000000000bb' and s.status = 'reserved'
       and exists (select 1 from lite.plans p, jsonb_array_elements(p.steps) st
                    where p.id = '3f1c2a9e-0000-4000-8000-0000000000aa' and st ->> 'hash' = 'abcd')
  ) into found;
  if not found then raise exception 'the role does not see the sponsorship and its plan step'; end if;
  begin
    update lite.sponsorships set status = 'sent' where id = '3f1c2a9e-0000-4000-8000-0000000000bb';
    raise exception 'the role updated a sponsorship';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;

do $$ begin raise notice 'ok: lite_sponsor_signer reads what the signing service looks up, and nothing else'; end $$;
rollback;
