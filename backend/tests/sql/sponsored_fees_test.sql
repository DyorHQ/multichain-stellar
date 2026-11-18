-- Sponsored network fees in the database (migration 20261115000015; docs/DESIGN-stellar-native.md §2.4): what DyorHQ
-- pays for a user's steps (kind `fee`): many a day per address, up to a count and a sum of fees and reserves; a daily
-- cap per hashed IP that counts fees apart from setups; one daily ceiling for everything the sponsor pays; a setup
-- still once per address; and access: lite_api runs it, anon and authenticated don't.
-- One transaction, rolled back.
begin;

-- 1. Fees are sponsored again and again for one address, up to the daily count; a released one frees its place; another
--    address and a new day are unaffected.
do $$
declare r record; a constant text := 'G' || repeat('A', 55); ip constant text := repeat('a', 64);
begin
  execute 'set local role lite_api';
  -- limits: 3 a day per address, 10,000 stroops a day per address, 100 per IP, ceiling 1,000,000
  for i in 1..3 loop
    select * into r from lite.reserve_sponsorship(a, 'fee', ip, 100, null, null, null, 100, 0, 3, 10000, 1000000);
    if r.id is null then raise exception 'fee % of the day: %', i, r.refusal; end if;
  end loop;
  if (select count(*) from lite.sponsorships where address = a and kind = 'fee' and status = 'reserved') <> 3 then
    raise exception 'three reserved fees of one address are three rows';
  end if;
  if lite.sponsorship_refusal(a, 'fee', ip, 100, null, null, null, 100, 0, 3, 10000, 1000000) is distinct from 'address_count' then
    raise exception 'the check missed the daily count';
  end if;
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 100, null, null, null, 100, 0, 3, 10000, 1000000);
  if r.id is not null or r.refusal is distinct from 'address_count' then raise exception 'a fourth fee: % %', r.id, r.refusal; end if;
  select * into r from lite.reserve_sponsorship('G' || repeat('B', 55), 'fee', ip, 100, null, null, null, 100, 0, 3, 10000, 1000000);
  if r.id is null then raise exception 'another address: %', r.refusal; end if;
  update lite.sponsorships set status = 'released' where id = (select id from lite.sponsorships where address = a limit 1);
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 100, null, null, null, 100, 0, 3, 10000, 1000000);
  if r.id is null then raise exception 'after a release: %', r.refusal; end if;
  update lite.sponsorships set day = day - 1 where address = a;
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 100, null, null, null, 100, 0, 3, 10000, 1000000);
  if r.id is null then raise exception 'a new day: %', r.refusal; end if;
  execute 'reset role';
  delete from lite.sponsorships;
  raise notice 'ok: fees per address per day';
end $$;

-- 2. The address's daily sum: reserved fees count until settled, then the fee charged; a trustline's reserve counts in
--    full; failed ones cost their fee; released ones nothing.
do $$
declare r record; first uuid; a constant text := 'G' || repeat('C', 55); ip constant text := repeat('c', 64);
begin
  execute 'set local role lite_api';
  -- limits: 100 a day per address, 1,000 stroops a day per address
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 600, null, null, null, 100, 0, 100, 1000, 1000000);
  if r.id is null then raise exception '600 of 1,000: %', r.refusal; end if;
  first := r.id;
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 500, null, null, null, 100, 0, 100, 1000, 1000000);
  if r.refusal is distinct from 'address_fee' then raise exception '600 + 500 of 1,000: %', r.refusal; end if;
  -- Settled at 100 instead of 600: 900 is free.
  update lite.sponsorships set status = 'success', fee_charged = 100 where id = first;
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 500, null, null, null, 100, 0, 100, 1000, 1000000);
  if r.id is null then raise exception '100 + 500 of 1,000: %', r.refusal; end if;
  update lite.sponsorships set status = 'failed', fee_charged = 500 where id = r.id;
  -- A trustline: a fee of 100 and a reserve of 400 is 500, and 600 are used.
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 100, null, null, null, 100, 400, 100, 1000, 1000000);
  if r.refusal is distinct from 'address_fee' then raise exception '600 + 100 + 400 of 1,000: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 100, null, null, null, 100, 300, 100, 1000, 1000000);
  if r.id is null then raise exception '600 + 100 + 300 of 1,000: %', r.refusal; end if;
  if (select reserves from lite.sponsorships where id = r.id) <> 300 then raise exception 'the reserve is not recorded'; end if;
  -- Settling the fee keeps the reserve counted.
  update lite.sponsorships set status = 'success', fee_charged = 50 where id = r.id;
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 60, null, null, null, 100, 0, 100, 1000, 1000000);
  if r.refusal is distinct from 'address_fee' then raise exception '950 + 60 of 1,000: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 50, null, null, null, 100, 0, 100, 1000, 1000000);
  if r.id is null then raise exception '950 + 50 of 1,000: %', r.refusal; end if;
  update lite.sponsorships set status = 'released' where id = r.id;
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 50, null, null, null, 100, 0, 100, 1000, 1000000);
  if r.id is null then raise exception 'after a release: %', r.refusal; end if;
  -- Another address has its own allowance.
  select * into r from lite.reserve_sponsorship('G' || repeat('D', 55), 'fee', ip, 900, null, null, null, 100, 0, 100, 1000, 1000000);
  if r.id is null then raise exception 'another address: %', r.refusal; end if;
  begin
    insert into lite.sponsorships (address, kind, ip_hash, fee_reserved, reserves) values (a, 'fee', ip, 1, -1);
    raise exception 'a negative reserve was stored';
  exception when check_violation then null;
  end;
  execute 'reset role';
  delete from lite.sponsorships;
  raise notice 'ok: fees and reserves per address per day';
end $$;

-- 3. The daily cap per hashed IP counts fees among fees and setups among setups; without an IP (the check a plan makes
--    when it is built) it isn't counted.
do $$
declare r record; x constant text := repeat('e', 64); y constant text := repeat('f', 64);
begin
  execute 'set local role lite_api';
  -- limits: 2 fees per IP a day; 2 setups per IP a day
  select * into r from lite.reserve_sponsorship('G' || repeat('E', 55), 'fee', x, 1, null, null, null, 2, 0, 100, 1000, 1000000);
  if r.id is null then raise exception 'first fee from x: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship('G' || repeat('F', 55), 'fee', x, 1, null, null, null, 2, 0, 100, 1000, 1000000);
  if r.id is null then raise exception 'second fee from x: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship('G' || repeat('G', 55), 'fee', x, 1, null, null, null, 2, 0, 100, 1000, 1000000);
  if r.refusal is distinct from 'ip' then raise exception 'third fee from x: %', r.refusal; end if;
  if lite.sponsorship_refusal('G' || repeat('G', 55), 'fee', null, 1, null, null, null, 2, 0, 100, 1000, 1000000) is not null then
    raise exception 'a check without an IP counted one';
  end if;
  select * into r from lite.reserve_sponsorship('G' || repeat('G', 55), 'fee', y, 1, null, null, null, 2, 0, 100, 1000, 1000000);
  if r.id is null then raise exception 'first fee from y: %', r.refusal; end if;
  -- Two fees from x leave its setups alone, and its setups leave fees alone.
  select * into r from lite.reserve_sponsorship('G' || repeat('H', 55), 'activate', x, 1, 3, 10, 1000, 2, 0, null, null, 1000000);
  if r.id is null then raise exception 'first setup from x: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship('G' || repeat('I', 55), 'activate', x, 1, 3, 10, 1000, 2, 0, null, null, 1000000);
  if r.id is null then raise exception 'second setup from x: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship('G' || repeat('J', 55), 'activate', x, 1, 3, 10, 1000, 2, 0, null, null, 1000000);
  if r.refusal is distinct from 'ip' then raise exception 'third setup from x: %', r.refusal; end if;
  execute 'reset role';
  delete from lite.sponsorships;
  raise notice 'ok: IP';
end $$;

-- 4. The sponsor's daily ceiling counts every kind and address: fees charged or reserved, and reserves. Yesterday's and
--    released rows don't count.
do $$
declare r record; ip constant text := repeat('1', 64);
begin
  execute 'set local role lite_api';
  -- ceiling: 2,000 stroops a day
  select * into r from lite.reserve_sponsorship('G' || repeat('K', 55), 'activate', ip, 100, 3, 10, 100000, 10, 900, null, null, 2000);
  if r.id is null then raise exception 'a setup of 100 + 900: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship('G' || repeat('L', 55), 'fee', ip, 700, null, null, null, 100, 0, 100, 100000, 2000);
  if r.id is null then raise exception '1,000 + 700 of 2,000: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship('G' || repeat('M', 55), 'fee', ip, 301, null, null, null, 100, 0, 100, 100000, 2000);
  if r.refusal is distinct from 'ceiling' then raise exception '1,700 + 301 of 2,000: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship('G' || repeat('M', 55), 'activate', ip, 1, 3, 10, 100000, 10, 300, null, null, 2000);
  if r.refusal is distinct from 'ceiling' then raise exception 'a setup of 1 + 300 over the ceiling: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship('G' || repeat('M', 55), 'fee', ip, 300, null, null, null, 100, 0, 100, 100000, 2000);
  if r.id is null then raise exception '1,700 + 300 of 2,000: %', r.refusal; end if;
  update lite.sponsorships set status = 'released' where id = r.id;
  update lite.sponsorships set day = day - 1 where kind = 'activate';
  select * into r from lite.reserve_sponsorship('G' || repeat('N', 55), 'fee', ip, 1300, null, null, null, 100, 0, 100, 100000, 2000);
  if r.id is null then raise exception '700 + 1,300 of 2,000 after a release and a day: %', r.refusal; end if;
  -- Without a ceiling, nothing is counted against one.
  select * into r from lite.reserve_sponsorship('G' || repeat('O', 55), 'fee', ip, 5000, null, null, null, 100, 0, 100, 100000, null);
  if r.id is null then raise exception 'no ceiling: %', r.refusal; end if;
  execute 'reset role';
  delete from lite.sponsorships;
  raise notice 'ok: the sponsor''s daily ceiling';
end $$;

-- 5. A setup stays once per address, with its attempts, whatever fees the address has had; called with eight arguments
--    the functions limit as they did.
do $$
declare r record; a constant text := 'G' || repeat('P', 55); ip constant text := repeat('2', 64);
begin
  execute 'set local role lite_api';
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 1, null, null, null, 100, 0, 100, 1000, null);
  if r.id is null then raise exception 'a fee: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship(a, 'activate', ip, 100, 3, 10, 1000, 10);
  if r.id is null then raise exception 'a setup after a fee: %', r.refusal; end if;
  if (select reserves from lite.sponsorships where id = r.id) <> 0 then raise exception 'a setup without reserves stored some'; end if;
  select * into r from lite.reserve_sponsorship(a, 'activate', ip, 100, 3, 10, 1000, 10);
  if r.refusal is distinct from 'once' then raise exception 'a second setup: %', r.refusal; end if;
  select * into r from lite.reserve_sponsorship(a, 'fee', ip, 1, null, null, null, 100, 0, 100, 1000, null);
  if r.id is null then raise exception 'a fee after a setup: %', r.refusal; end if;
  begin
    insert into lite.sponsorships (address, kind, ip_hash, fee_reserved) values (a, 'gift', ip, 1);
    raise exception 'an unknown kind was stored';
  exception when check_violation then null;
  end;
  execute 'reset role';
  delete from lite.sponsorships;
  raise notice 'ok: setups once, fees many';
end $$;

-- 6. A new tx_log row is the sponsor's; anon and authenticated reach neither function.
do $$
declare payer text; r text;
begin
  execute 'set local role lite_api';
  insert into lite.tx_log (hash, inner_hash, address, kind, max_fee, step_kind, section)
  values (repeat('4', 64), repeat('5', 64), 'G' || repeat('Q', 55), 'swap', 153400, 'swap_soroswap', 'spot');
  select fee_payer into payer from lite.tx_log where hash = repeat('4', 64);
  if payer <> 'sponsor' then raise exception 'a new row is paid by %, not the sponsor', payer; end if;
  execute 'reset role';
  foreach r in array array['anon', 'authenticated'] loop
    begin
      execute format('set local role %I', r);
      perform lite.reserve_sponsorship('G' || repeat('R', 55), 'fee', repeat('9', 64), 1, null, null, null, 100, 0, 100, 1000, null);
      raise exception '% could reserve a sponsored fee', r;
    exception when insufficient_privilege then null;
    end;
    execute 'reset role';
    begin
      execute format('set local role %I', r);
      perform lite.sponsorship_refusal('G' || repeat('R', 55), 'fee', repeat('9', 64), 1, null, null, null, 100, 0, 100, 1000, null);
      raise exception '% could check a sponsored fee', r;
    exception when insufficient_privilege then null;
    end;
    execute 'reset role';
  end loop;
  if to_regprocedure('lite.reserve_sponsorship(text, text, text, bigint, int, int, bigint, int)') is not null then
    raise exception 'the eight-argument lite.reserve_sponsorship is still there';
  end if;
  raise notice 'ok: tx_log default and access';
end $$;

rollback;
