-- Users pay their own network fees (docs/DESIGN-stellar-native.md §2.4): DyorHQ sponsors an account's setup
-- ('activate': its reserves, and the fee of the setup's own transactions) and, on mainnet, its one starter swap into
-- XLM ('starter'), never another step's fee ('fee', migration 15).
--
-- Order of release: the functions deploy before this migration. From then on nothing reserves a 'fee' sponsorship,
-- and a step built under the earlier rule (reason 'network_fee') is answered 409 stale_step and built again.

-- A 'fee' sponsorship reserved and never sent cost nothing: released first, so no reservation of the old kind stays
-- open.
update lite.sponsorships set status = 'released', updated_at = now() where kind = 'fee' and status = 'reserved';

-- New rows of kind 'fee' are refused (a row is inserted 'reserved'). Rows written before stay as history and still
-- settle: a transaction sent before the functions changed lands or fails after, and its row moves to 'success' or
-- 'failed', which the check allows. NOT VALID: adding it scans nothing.
alter table lite.sponsorships drop constraint if exists sponsorships_kind_check;
alter table lite.sponsorships add constraint sponsorships_kind_check
  check (kind in ('activate', 'starter') or (kind = 'fee' and status <> 'reserved')) not valid;

-- The 'fee' kind's per-address daily lookups. The per-address daily limits of migration 15 were the 'fee' kind's only:
-- nothing passes p_address_per_day or p_address_cap to lite.sponsorship_refusal any more. They stay in its signature,
-- with their defaults, so its grants are unchanged.
drop index if exists lite.sponsorships_address_day;

-- The sponsor's daily ceiling, as migration 15 has it, except that a failed transaction's reserves don't count: it
-- held none (only its fee was paid), so failures can't fill the ceiling and lock new accounts out of setup.
-- (settleSponsorship also resets them.) Same signature: the grants of migrations 15 stay as they are.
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
         and (select coalesce(sum(coalesce(fee_charged, fee_reserved) + case when status = 'failed' then 0 else reserves end), 0) from live)
             + p_fee + coalesce(p_reserves, 0) > p_ceiling then 'ceiling'
  end
$$;

-- A step's fee is the user's unless DyorHQ pays it: a new tx_log row is the user's, as before migration 15. Every step
-- the API sends names its payer anyway (plans.ts).
alter table lite.tx_log alter column fee_payer set default 'user';
