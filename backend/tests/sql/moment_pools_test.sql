-- A graduated Moment's pool in the schema (migration 20261018000014; lite-indexer/v2_events.ts): the watch takes the role
-- 'pool' and still no other; anon and authenticated can't reach lite.moment_pool_prices, RLS is on and lite_api reads
-- and writes it; it keeps one row per event and no negative price; lite.moments keeps the latest price; the take-up
-- (watchMomentPools) watches a graduated Moment's pool from its coin's first ledger, once. One transaction, rolled back.
begin;

do $$
declare
  r text;
  v_nft text := 'C' || repeat('N', 55);
  v_coin text := 'C' || repeat('K', 55);
  v_pool text := 'C' || repeat('P', 55);
  added int;
begin
  -- The role 'pool', and still no other.
  insert into lite.watch_v2_contracts (contract, role, ref, from_ledger) values ('C' || repeat('Q', 55), 'pool', v_nft, 7);
  begin
    insert into lite.watch_v2_contracts (contract, role, ref, from_ledger) values ('C' || repeat('R', 55), 'pair', v_nft, 7);
    raise exception 'a role other than the four was kept';
  exception when check_violation then null;
  end;
  delete from lite.watch_v2_contracts where contract = 'C' || repeat('Q', 55);

  -- Closed to anon and authenticated; RLS on with lite_api's policy.
  foreach r in array array['anon', 'authenticated'] loop
    begin
      execute format('set local role %I', r);
      perform 1 from lite.moment_pool_prices limit 1;
      raise exception '% could read lite.moment_pool_prices', r;
    exception when insufficient_privilege then null;
    end;
    execute 'reset role';
  end loop;
  if not (select relrowsecurity from pg_class where oid = 'lite.moment_pool_prices'::regclass) then
    raise exception 'RLS is off on lite.moment_pool_prices';
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'lite' and tablename = 'moment_pool_prices' and policyname = 'lite_api_all') then
    raise exception 'lite_api has no policy on lite.moment_pool_prices';
  end if;

  -- lite_api writes a price once per event, never a negative one.
  set local role lite_api;
  insert into lite.moment_pool_prices (event_id, nft, pool, price, coin_reserve, usdc_reserve, tx_hash, ledger, ts)
  values ('0001-1', v_nft, v_pool, 0.000000291666666666, 360000000000000, 105000000, null, 9, now());
  insert into lite.moment_pool_prices (event_id, nft, pool, price, coin_reserve, usdc_reserve, tx_hash, ledger, ts)
  values ('0001-1', v_nft, v_pool, 1, 1, 1, null, 9, now()) on conflict (event_id) do nothing;
  if (select price from lite.moment_pool_prices where event_id = '0001-1') <> 0.000000291666666666 then
    raise exception 'an event was recorded twice';
  end if;
  begin
    insert into lite.moment_pool_prices (event_id, nft, pool, price, coin_reserve, usdc_reserve, ledger, ts)
    values ('0001-2', v_nft, v_pool, -1, 1, 1, 9, now());
    raise exception 'a negative price was kept';
  exception when check_violation then null;
  end;
  reset role;

  -- The take-up: a graduated Moment's pool joins from its coin's first ledger, once.
  insert into lite.moments (id, nft, generation, contract, creator, uri, name, symbol, coin, pool, state, price, quote, max_editions,
                            deadline, created_ledger)
  values (null, v_nft, 2, 'C' || repeat('M', 55), 'G' || repeat('A', 55), 'u1', 'Dusk', 'DUSK', v_coin, v_pool, 'graduated', 10000000,
          'CQ', 0, now(), 5);
  insert into lite.watch_v2_contracts (contract, role, ref, from_ledger) values (v_coin, 'coin', v_nft, 8);
  -- The latest price beside the Moment.
  update lite.moments set pool_price = 0.000000291666666666, pool_event = '0001-1' where nft = v_nft;
  begin
    update lite.moments set pool_price = -1 where nft = v_nft;
    raise exception 'a Moment kept a negative pool price';
  exception when check_violation then null;
  end;
  for i in 1..2 loop
    insert into lite.watch_v2_contracts (contract, role, ref, from_ledger)
    select m.pool, 'pool', m.nft, w.from_ledger
      from lite.moments m join lite.watch_v2_contracts w on w.contract = m.coin and w.role = 'coin'
     where m.generation = 2 and m.state = 'graduated' and m.pool is not null
       and not exists (select 1 from lite.watch_v2_contracts p where p.contract = m.pool)
    on conflict (contract) do nothing;
    get diagnostics added = row_count;
    if added <> (case when i = 1 then 1 else 0 end) then raise exception 'take-up % added % pools', i, added; end if;
  end loop;
  if (select from_ledger from lite.watch_v2_contracts where contract = v_pool and role = 'pool' and ref = v_nft) <> 8 then
    raise exception 'the pool is not watched from its coin''s first ledger';
  end if;
  raise notice 'ok: a graduated Moment''s pool is watched and priced';
end $$;

rollback;
