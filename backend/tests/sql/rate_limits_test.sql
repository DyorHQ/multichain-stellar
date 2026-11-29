-- The API's shared request counters (migration 20261121000017; docs/DESIGN-stellar-parity.md §6.18): the migration
-- applies twice; lite.rate_counts is unlogged, keyed by (minute, class, key), closed to anon and authenticated, and
-- stores no raw IP or address; lite.take_rates counts a request in each bucket while it is below its limit, refuses at
-- the limit (counting nothing in that bucket or after it), starts again each UTC minute, names a ceiling's refusal
-- ':global', refuses a limit of 0, rejects arrays of different lengths, and deletes windows older than two minutes once a
-- minute, a cleanup that never fails a count (not even without DELETE). One transaction, rolled back.
begin;

-- 0. The migration runs again on a database that already has it.
set local client_min_messages = warning;
\ir ../../supabase/migrations/20261121000017_lite_rate_limits.sql
reset client_min_messages;

-- 1. Shape: unlogged, the primary key, RLS on with lite_api's policy, and no raw IP or address as a key.
do $$
declare k text;
begin
  if (select relpersistence from pg_class where oid = 'lite.rate_counts'::regclass) <> 'u' then
    raise exception 'lite.rate_counts is not unlogged';
  end if;
  if (select array_agg(a.attname::text order by k.ord)
        from pg_index i
        cross join lateral unnest(i.indkey) with ordinality as k(attnum, ord)
        join pg_attribute a on a.attrelid = i.indrelid and a.attnum = k.attnum
       where i.indrelid = 'lite.rate_counts'::regclass and i.indisprimary) is distinct from array['window_start', 'class', 'key'] then
    raise exception 'the primary key is not (window_start, class, key)';
  end if;
  if not (select relrowsecurity from pg_class where oid = 'lite.rate_counts'::regclass) then raise exception 'RLS is off'; end if;
  if not exists (select 1 from pg_policies where schemaname = 'lite' and tablename = 'rate_counts' and policyname = 'lite_api_all') then
    raise exception 'no lite_api_all policy';
  end if;
  foreach k in array array['198.51.100.7', 'G' || repeat('A', 55), '2001:db8::1', repeat('A', 64), repeat('0', 63)] loop
    begin
      insert into lite.rate_counts (window_start, class, key, hits) values (now(), 'auth', k, 1);
      raise exception 'the key % was stored', k;
    exception when check_violation then null;
    end;
  end loop;
  raise notice 'ok: unlogged, keyed by minute, class and key, RLS on, only HMAC keys';
end $$;

-- 2. Access: anon and authenticated reach neither the table nor the function, and nor does PUBLIC; lite_api does.
do $$
declare r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    begin
      execute format('set local role %I', r);
      perform 1 from lite.rate_counts limit 1;
      raise exception '% could read lite.rate_counts', r;
    exception when insufficient_privilege then null;
    end;
    execute 'reset role';
    begin
      execute format('set local role %I', r);
      insert into lite.rate_counts (window_start, class, key, hits) values (now(), 'auth', '*', 1);
      raise exception '% could write lite.rate_counts', r;
    exception when insufficient_privilege then null;
    end;
    execute 'reset role';
    begin
      execute format('set local role %I', r);
      perform * from lite.take_rates(array['auth'], array['*'], array[5]);
      raise exception '% could run lite.take_rates', r;
    exception when insufficient_privilege then null;
    end;
    execute 'reset role';
    if has_function_privilege(r, 'lite.take_rates(text[], text[], int[], timestamptz)', 'execute') then
      raise exception '% may execute lite.take_rates', r;
    end if;
  end loop;
  if has_function_privilege('public', 'lite.take_rates(text[], text[], int[], timestamptz)', 'execute') then
    raise exception 'PUBLIC may execute lite.take_rates';
  end if;
  if not has_function_privilege('lite_api', 'lite.take_rates(text[], text[], int[], timestamptz)', 'execute') then
    raise exception 'lite_api may not execute lite.take_rates';
  end if;
  if (select prosecdef from pg_proc where oid = 'lite.take_rates(text[], text[], int[], timestamptz)'::regprocedure) then
    raise exception 'lite.take_rates runs as its owner';
  end if;
  raise notice 'ok: access';
end $$;

-- 3. Per key, as lite_api: three takes of a limit of 3 pass, the fourth is refused with the seconds left in the minute,
--    and the refused take isn't counted.
do $$
declare r record; k constant text := repeat('a', 64); at constant timestamptz := '2026-11-21 10:00:30+00';
begin
  execute 'set local role lite_api';
  for i in 1 .. 3 loop
    select * into r from lite.take_rates(array['auth'], array[k], array[3], at);
    if r.refusal is not null or r.retry_after is not null then raise exception 'take % of 3: %', i, r; end if;
  end loop;
  select * into r from lite.take_rates(array['auth'], array[k], array[3], at);
  if r.refusal is distinct from 'auth' or r.retry_after is distinct from 30 then raise exception 'the fourth take: %', r; end if;
  if (select hits from lite.rate_counts where class = 'auth' and key = k) <> 3 then raise exception 'the refused take was counted'; end if;
  execute 'reset role';
  delete from lite.rate_counts;
  raise notice 'ok: per key';
end $$;

-- 4. Each UTC minute starts again, whatever the session's time zone: full at 10:00:59.999, counted afresh at 10:01:00.
do $$
declare r record; k constant text := repeat('b', 64);
begin
  set local timezone = 'Asia/Kolkata';
  execute 'set local role lite_api';
  for i in 1 .. 2 loop
    select * into r from lite.take_rates(array['submit'], array[k], array[2], '2026-11-21 10:00:00+00');
    if r.refusal is not null then raise exception 'take % of 2: %', i, r; end if;
  end loop;
  select * into r from lite.take_rates(array['submit'], array[k], array[2], '2026-11-21 10:00:59.999+00');
  if r.refusal is distinct from 'submit' or r.retry_after is distinct from 1 then raise exception 'at 10:00:59.999: %', r; end if;
  select * into r from lite.take_rates(array['submit'], array[k], array[2], '2026-11-21 10:01:00+00');
  if r.refusal is not null then raise exception 'at 10:01:00: %', r; end if;
  if (select hits from lite.rate_counts where key = k and window_start = '2026-11-21 10:01:00+00') <> 1 then
    raise exception 'the new minute doesn''t start at 1';
  end if;
  if (select hits from lite.rate_counts where key = k and window_start = '2026-11-21 10:00:00+00') <> 2 then
    raise exception 'the last minute changed';
  end if;
  execute 'reset role';
  delete from lite.rate_counts;
  raise notice 'ok: minutes';
end $$;

-- 5. A ceiling over every key: three different keys pass, a fourth is refused as 'auth:global'; a take refused on its own
--    key never reaches the ceiling; a take refused by the ceiling stays counted in its own key, as the comment says.
do $$
declare r record; at constant timestamptz := '2026-11-21 11:00:10+00';
begin
  execute 'set local role lite_api';
  for i in 1 .. 3 loop
    select * into r from lite.take_rates(array['auth', 'auth'], array[repeat(i::text, 64), '*'], array[20, 3], at);
    if r.refusal is not null then raise exception 'key % of 3 under the ceiling: %', i, r; end if;
  end loop;
  select * into r from lite.take_rates(array['auth', 'auth'], array[repeat('4', 64), '*'], array[20, 3], at);
  if r.refusal is distinct from 'auth:global' or r.retry_after is distinct from 50 then raise exception 'a fourth key: %', r; end if;
  if (select hits from lite.rate_counts where key = repeat('4', 64)) <> 1 then
    raise exception 'the per-key bucket before the ceiling wasn''t counted';
  end if;
  select * into r from lite.take_rates(array['auth', 'auth'], array[repeat('1', 64), '*'], array[1, 3], at);
  if r.refusal is distinct from 'auth' then raise exception 'a full key: %', r; end if;
  if (select hits from lite.rate_counts where key = '*') <> 3 then raise exception 'a take refused on its key reached the ceiling'; end if;
  execute 'reset role';
  delete from lite.rate_counts;
  raise notice 'ok: ceilings';
end $$;

-- 6. A limit of 0 refuses the first take; a null limit is skipped; arrays of different lengths are refused.
do $$
declare r record;
begin
  execute 'set local role lite_api';
  select * into r from lite.take_rates(array['upload', 'upload'], array[repeat('c', 64), '*'], array[10, 0], '2026-11-21 12:00:00+00');
  if r.refusal is distinct from 'upload:global' then raise exception 'a closed class: %', r; end if;
  select * into r from lite.take_rates(array['quote'], array[repeat('d', 64)], array[null]::int[], '2026-11-21 12:00:00+00');
  if r.refusal is not null then raise exception 'a null limit: %', r; end if;
  if exists (select 1 from lite.rate_counts where key = repeat('d', 64)) then raise exception 'a null limit was counted'; end if;
  begin
    perform * from lite.take_rates(array['quote', 'quote'], array[repeat('d', 64)], array[5, 5]);
    raise exception 'arrays of different lengths were taken';
  exception when invalid_parameter_value then null;
  end;
  execute 'reset role';
  delete from lite.rate_counts;
  raise notice 'ok: closed classes, skipped buckets and bad arrays';
end $$;

-- 7. Cleanup: the first take of a new minute deletes windows older than two minutes, keeping the last two and the
--    minute's marker; the next take in the same minute deletes nothing.
do $$
declare r record; now_ constant timestamptz := '2026-11-21 13:05:20+00';
begin
  insert into lite.rate_counts (window_start, class, key, hits) values
    ('2026-11-21 13:02:00+00', 'auth', repeat('e', 64), 1),
    ('2026-11-21 13:03:00+00', 'auth', repeat('e', 64), 1),
    ('2026-11-21 13:04:00+00', 'auth', repeat('e', 64), 1);
  execute 'set local role lite_api';
  select * into r from lite.take_rates(array['auth'], array[repeat('f', 64)], array[5], now_);
  execute 'reset role';
  if exists (select 1 from lite.rate_counts where window_start = '2026-11-21 13:02:00+00') then raise exception 'three minutes back is kept'; end if;
  if (select count(*) from lite.rate_counts where window_start in ('2026-11-21 13:03:00+00', '2026-11-21 13:04:00+00')) <> 2 then
    raise exception 'the last two minutes are gone';
  end if;
  if not exists (select 1 from lite.rate_counts where window_start = '2026-11-21 13:05:00+00' and class = '_purge' and key = '') then
    raise exception 'no marker for the minute';
  end if;
  insert into lite.rate_counts (window_start, class, key, hits) values ('2026-11-21 13:01:00+00', 'auth', repeat('e', 64), 1);
  execute 'set local role lite_api';
  select * into r from lite.take_rates(array['auth'], array[repeat('f', 64)], array[5], now_ + interval '10 seconds');
  execute 'reset role';
  if not exists (select 1 from lite.rate_counts where window_start = '2026-11-21 13:01:00+00') then
    raise exception 'a second take in the same minute cleaned up again';
  end if;
  delete from lite.rate_counts;
  raise notice 'ok: cleanup';
end $$;

-- 8. Cleanup never fails a count: with DELETE taken away from lite_api, the first take of a new minute still counts and
--    refuses nothing; the old window stays and the minute's marker is kept. With DELETE back, the next minute's first
--    take cleans up.
do $$
declare r record; k constant text := repeat('9', 64);
begin
  insert into lite.rate_counts (window_start, class, key, hits) values ('2026-11-21 14:00:00+00', 'auth', repeat('e', 64), 1);
  revoke delete on lite.rate_counts from lite_api;
  -- The skipped cleanup's warning, expected here, stays out of the test's output.
  perform set_config('client_min_messages', 'error', true);
  execute 'set local role lite_api';
  select * into r from lite.take_rates(array['auth'], array[k], array[5], '2026-11-21 14:05:20+00');
  execute 'reset role';
  perform set_config('client_min_messages', 'notice', true);
  if r.refusal is not null or r.retry_after is not null then raise exception 'without DELETE the take was refused: %', r; end if;
  if (select hits from lite.rate_counts where key = k and window_start = '2026-11-21 14:05:00+00') is distinct from 1 then
    raise exception 'without DELETE the take wasn''t counted';
  end if;
  if not exists (select 1 from lite.rate_counts where window_start = '2026-11-21 14:00:00+00') then
    raise exception 'an old window was deleted without DELETE';
  end if;
  if not exists (select 1 from lite.rate_counts where window_start = '2026-11-21 14:05:00+00' and class = '_purge' and key = '') then
    raise exception 'the skipped cleanup undid the minute''s marker';
  end if;
  grant delete on lite.rate_counts to lite_api;
  execute 'set local role lite_api';
  select * into r from lite.take_rates(array['auth'], array[k], array[5], '2026-11-21 14:06:10+00');
  execute 'reset role';
  if exists (select 1 from lite.rate_counts where window_start = '2026-11-21 14:00:00+00') then
    raise exception 'the next minute didn''t clean up';
  end if;
  delete from lite.rate_counts;
  raise notice 'ok: cleanup never fails a count';
end $$;

rollback;
