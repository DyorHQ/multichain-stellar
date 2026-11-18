-- DyorHQ pays every network fee (docs/DESIGN-stellar-native.md §2.3, §2.4). A user's transaction declares a fee of 0
-- and the sponsor's fee-bump carries it; a trustline's reserve is the sponsor's too. Each one is reserved in
-- lite.sponsorships first, as an account's setup already is, against limits that live here, never in memory:
--   kind `fee`     per address per UTC day (a count, and the stroops of fees and reserves), per hashed IP per day;
--   every kind     one daily ceiling for everything the sponsor account pays.
-- lite.sponsorship_refusal and lite.reserve_sponsorship take four more arguments for it; called as before (eight
-- arguments), they limit as before.

-- ------------------------------------------------------------------------------------------------ sponsorships

-- `fee`: one user step whose network fee (and, for a trustline, base reserve) the sponsor pays. `starter` stays for the
-- rows of the starter swap, which nothing reserves any more.
alter table lite.sponsorships drop constraint if exists sponsorships_kind_check;
alter table lite.sponsorships add constraint sponsorships_kind_check check (kind in ('activate', 'starter', 'fee'));

-- The base reserves the sponsor holds for it, in stroops: an account's two and its USDC trustline's for a setup, one for
-- a trustline. They come back to the sponsor only if the entry is removed, so the caps count them in full.
alter table lite.sponsorships add column if not exists reserves bigint not null default 0;
alter table lite.sponsorships drop constraint if exists sponsorships_reserves;
alter table lite.sponsorships add constraint sponsorships_reserves check (reserves >= 0);

-- Once per address and kind, for a setup: fees are sponsored many times a day.
drop index if exists lite.sponsorships_once;
create unique index sponsorships_once on lite.sponsorships (address, kind)
  where status in ('reserved', 'sent', 'success') and kind <> 'fee';
create index if not exists sponsorships_address_day on lite.sponsorships (address, day) where kind = 'fee';
create index if not exists sponsorships_by_day on lite.sponsorships (day);

drop function if exists lite.reserve_sponsorship(text, text, text, bigint, int, int, bigint, int);
drop function if exists lite.sponsorship_refusal(text, text, text, bigint, int, int, bigint, int);

-- Why DyorHQ wouldn't sponsor `p_kind` for this address and IP now, or null when it would. A limit that is null isn't
-- checked. In this order:
--   'once'           a setup of this kind is already reserved, sent or successful for the address (never for `fee`);
--   'attempts'       p_max_attempts rows of this kind for the address already, released ones included (never for `fee`);
--   'address_count'  p_address_per_day of this kind for the address today;
--   'address_fee'    today's fees and reserves of this kind for the address, plus this one's, above p_address_cap;
--   'daily_count'    p_per_day of this kind today, any address;
--   'daily_fee'      today's fees of this kind plus p_fee above p_fee_cap;
--   'ip'             p_per_ip today from this IP: fees count among fees, setups among setups (p_ip_hash null: not
--                    checked, for a check made before the request's IP matters);
--   'ceiling'        everything the sponsor pays today, any kind and address, plus this one, above p_ceiling.
-- A fee counts as reserved until its transaction settles, then as charged. Released rows cost nothing, so they count
-- only as attempts. Read-only: the API asks it before it offers a sponsored plan, and lite.reserve_sponsorship asks it
-- again under its lock.
create or replace function lite.sponsorship_refusal(
  p_address text, p_kind text, p_ip_hash text, p_fee bigint,
  p_max_attempts int, p_per_day int, p_fee_cap bigint, p_per_ip int,
  p_reserves bigint default 0, p_address_per_day int default null, p_address_cap bigint default null,
  p_ceiling bigint default null)
returns text
language sql stable
set search_path = lite, pg_temp
as $$
  with today as (select (now() at time zone 'utc')::date as day),
       live as (select s.* from lite.sponsorships s, today where s.day = today.day and s.status <> 'released')
  select case
    when p_kind <> 'fee' and exists (select 1 from lite.sponsorships
                  where address = p_address and kind = p_kind and status in ('reserved', 'sent', 'success')) then 'once'
    when p_kind <> 'fee' and p_max_attempts is not null
         and (select count(*) from lite.sponsorships where address = p_address and kind = p_kind) >= p_max_attempts then 'attempts'
    when p_address_per_day is not null
         and (select count(*) from live where address = p_address and kind = p_kind) >= p_address_per_day then 'address_count'
    when p_address_cap is not null
         and (select coalesce(sum(coalesce(fee_charged, fee_reserved) + reserves), 0) from live
               where address = p_address and kind = p_kind) + p_fee + coalesce(p_reserves, 0) > p_address_cap then 'address_fee'
    when p_per_day is not null
         and (select count(*) from live where kind = p_kind) >= p_per_day then 'daily_count'
    when p_fee_cap is not null
         and (select coalesce(sum(coalesce(fee_charged, fee_reserved)), 0) from live where kind = p_kind) + p_fee > p_fee_cap then 'daily_fee'
    when p_ip_hash is not null and p_per_ip is not null
         and (select count(*) from live where ip_hash = p_ip_hash and (kind = 'fee') = (p_kind = 'fee')) >= p_per_ip then 'ip'
    when p_ceiling is not null
         and (select coalesce(sum(coalesce(fee_charged, fee_reserved) + reserves), 0) from live)
             + p_fee + coalesce(p_reserves, 0) > p_ceiling then 'ceiling'
  end
$$;

-- Reserves one sponsorship: (the new row's id, null), or (null, the refusal of lite.sponsorship_refusal). One
-- reservation at a time, so the counts and sums it checks are the ones it acts on, whatever runs alongside.
create or replace function lite.reserve_sponsorship(
  p_address text, p_kind text, p_ip_hash text, p_fee bigint,
  p_max_attempts int, p_per_day int, p_fee_cap bigint, p_per_ip int,
  p_reserves bigint default 0, p_address_per_day int default null, p_address_cap bigint default null,
  p_ceiling bigint default null,
  out id uuid, out refusal text)
language plpgsql
set search_path = lite, pg_temp
as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('lite.sponsorships', 0));
  refusal := lite.sponsorship_refusal(p_address, p_kind, p_ip_hash, p_fee, p_max_attempts, p_per_day, p_fee_cap, p_per_ip,
                                      p_reserves, p_address_per_day, p_address_cap, p_ceiling);
  if refusal is null then
    insert into lite.sponsorships (address, kind, ip_hash, fee_reserved, reserves)
    values (p_address, p_kind, p_ip_hash, p_fee, coalesce(p_reserves, 0))
    returning sponsorships.id into id;
  end if;
end
$$;

-- ------------------------------------------------------------------------------------------------ tx_log

-- A user's step is paid by the sponsor's fee-bump from now on; rows written before stay as they were.
alter table lite.tx_log alter column fee_payer set default 'sponsor';

-- ------------------------------------------------------------------------------------------------ access

-- Closed to everyone but lite_api, as every lite function is (migrations 4 and 5).
revoke all on function lite.sponsorship_refusal(text, text, text, bigint, int, int, bigint, int, bigint, int, bigint, bigint) from public;
revoke all on function lite.reserve_sponsorship(text, text, text, bigint, int, int, bigint, int, bigint, int, bigint, bigint) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function lite.sponsorship_refusal(text, text, text, bigint, int, int, bigint, int, bigint, int, bigint, bigint) from anon';
    execute 'revoke all on function lite.reserve_sponsorship(text, text, text, bigint, int, int, bigint, int, bigint, int, bigint, bigint) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function lite.sponsorship_refusal(text, text, text, bigint, int, int, bigint, int, bigint, int, bigint, bigint) from authenticated';
    execute 'revoke all on function lite.reserve_sponsorship(text, text, text, bigint, int, int, bigint, int, bigint, int, bigint, bigint) from authenticated';
  end if;
end $$;
grant execute on function lite.sponsorship_refusal(text, text, text, bigint, int, int, bigint, int, bigint, int, bigint, bigint) to lite_api;
grant execute on function lite.reserve_sponsorship(text, text, text, bigint, int, int, bigint, int, bigint, int, bigint, bigint) to lite_api;
