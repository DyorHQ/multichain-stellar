-- A graduated v2 Moment's Soroswap pool, read by the indexer from its own events as its coin is (docs/DESIGN-stellar-
-- parity.md §6.6; docs/DESIGN-stellar-contracts-v2.md §20.5; lite-indexer/v2_events.ts): each change of the pool's
-- reserves (its sync, deposit and withdraw events) is a price of the coin, so the coin's page charts every trade and the
-- Moments board gives a graduated coin's FDV without reading the chain.
-- - lite.watch_v2_contracts takes the role 'pool' (`ref`: the Moment's NFT). The indexer watches the pool of every
--   graduated Moment from its graduation, the ledger its coin is watched from, those graduated before this migration
--   included.
-- - lite.moment_pool_prices: one row per reserve change, the coin's price after it in USDC a coin, and the reserves.
-- - lite.moments.pool_price and pool_event: the latest of them, as lite.launches keeps its pool's.
-- Additive: no existing row or reader changes.

alter table lite.watch_v2_contracts drop constraint if exists watch_v2_contracts_role_check;
alter table lite.watch_v2_contracts add constraint watch_v2_contracts_role_check
  check (role in ('launch_token', 'nft', 'coin', 'pool'));

create table if not exists lite.moment_pool_prices (
  event_id text primary key,
  nft text not null,
  pool text not null,
  -- USDC a coin after the event, in whole units of each.
  price numeric not null check (price >= 0),
  coin_reserve numeric not null check (coin_reserve >= 0),
  usdc_reserve numeric not null check (usdc_reserve >= 0),
  tx_hash text,
  ledger int not null,
  ts timestamptz not null
);
create index if not exists moment_pool_prices_nft on lite.moment_pool_prices (nft, ts desc);

alter table lite.moments add column if not exists pool_price numeric check (pool_price >= 0);
alter table lite.moments add column if not exists pool_event text;

-- ------------------------------------------------------------------------------------------------ access

-- Closed to everyone but lite_api, as every lite table is (migrations 1, 4 and 20261015000012).
revoke all on lite.moment_pool_prices from public;
do $$
declare r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    if exists (select 1 from pg_roles where rolname = r) then
      execute format('revoke all on lite.moment_pool_prices from %I', r);
    end if;
  end loop;
end $$;
-- TRUNCATE: the testnet reset clears the indexed tables (lite-indexer/v2_events.ts V2_INDEXED_TABLES).
grant select, insert, update, delete, truncate on lite.moment_pool_prices to lite_api;
alter table lite.moment_pool_prices enable row level security;
drop policy if exists lite_api_all on lite.moment_pool_prices;
create policy lite_api_all on lite.moment_pool_prices for all to lite_api using (true) with check (true);
