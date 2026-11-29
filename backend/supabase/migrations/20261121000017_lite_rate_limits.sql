-- Request counters shared by every instance of the lite function (docs/DESIGN-stellar-parity.md §6.15, §6.18;
-- _shared/ratelimit.ts). The API counts each request, per UTC minute, in every bucket it belongs to: per IP group, per
-- account and, on the routes that cost DyorHQ RPC work, builds or uploads, against one ceiling per class over every
-- caller. One call to lite.take_rates counts all of a request's buckets, or names the first one that is full.
--
-- No IP and no address is ever stored: a key is the API's HMAC-SHA256 of one, in hex, or '*' for a class's ceiling;
-- the check below refuses anything else. The table is unlogged: counts last a minute or two, so losing them in a crash
-- or a failover (the limits start again) costs nothing, and they stay out of physical backups and streaming replicas.
--
-- Purely additive: nothing reads it until the functions that call lite.take_rates are deployed, so it is applied
-- first. No begin/commit here: backend/tests/sql/rate_limits_test.sql applies this file a second time inside its own
-- transaction, which proves every statement can run again.

create unlogged table if not exists lite.rate_counts (
  -- The UTC minute the count is for. First in the key, so the cleanup below is a range scan on the primary key.
  window_start timestamptz not null,
  class text not null check (class ~ '^[a-z_]{1,32}$'),
  -- HMAC-SHA256 hex, '*' (a class's ceiling) or '' (the cleanup's marker row).
  key text not null check (key in ('*', '') or key ~ '^[0-9a-f]{64}$'),
  hits int not null check (hits > 0),
  primary key (window_start, class, key)
);

create or replace function lite.take_rates(p_classes text[], p_keys text[], p_limits int[], p_at timestamptz default now(),
                                           out refusal text, out retry_after int)
language plpgsql
security invoker
set search_path = lite, pg_temp
as $$
declare
  n_buckets int := coalesce(array_length(p_classes, 1), 0);
  -- The UTC minute of p_at, whatever the session's time zone.
  w timestamptz := to_timestamp(floor(extract(epoch from p_at) / 60) * 60);
  n int;
begin
  if n_buckets <> coalesce(array_length(p_keys, 1), 0) or n_buckets <> coalesce(array_length(p_limits, 1), 0) then
    raise exception 'lite.take_rates: % classes, % keys and % limits', n_buckets, coalesce(array_length(p_keys, 1), 0),
      coalesce(array_length(p_limits, 1), 0) using errcode = '22023';
  end if;

  -- Once a minute, whoever comes first deletes the windows older than the last two. A caller that doesn't get the lock
  -- at once skips this instead of waiting, and the marker row makes sure only one caller per minute does it.
  -- The delete is best effort and never fails the count: if it errors (DELETE no longer granted to the caller, a lock
  -- timeout, ...), only the delete is undone, with a warning naming its SQLSTATE, and the request is counted as usual.
  -- The marker stays, so the first caller of the next minute tries again. Only this once-a-minute path pays for the
  -- subtransaction the exception block opens. A cancel or a statement timeout still ends the whole statement.
  if pg_try_advisory_xact_lock(hashtextextended('lite.rate_counts.purge', 0)) then
    insert into lite.rate_counts (window_start, class, key, hits) values (w, '_purge', '', 1) on conflict do nothing;
    if found then
      begin
        delete from lite.rate_counts where window_start < w - interval '2 minutes';
      exception when others then
        raise warning 'lite.take_rates: cleanup skipped (%)', sqlstate;
      end;
    end if;
  end if;

  for i in 1 .. n_buckets loop
    continue when p_limits[i] is null;
    n := null;
    if p_limits[i] > 0 then
      insert into lite.rate_counts as r (window_start, class, key, hits) values (w, p_classes[i], p_keys[i], 1)
      on conflict (window_start, class, key) do update set hits = r.hits + 1 where r.hits < p_limits[i]
      returning r.hits into n;
    end if;
    if n is null then
      refusal := p_classes[i] || case when p_keys[i] = '*' then ':global' else '' end;
      retry_after := greatest(1, ceil(extract(epoch from (w + interval '1 minute' - p_at))))::int;
      return;
    end if;
  end loop;
end
$$;

comment on function lite.take_rates(text[], text[], int[], timestamptz) is
  'Counts one request in each bucket (p_classes[i], p_keys[i]) for the UTC minute of p_at, in array order, while the '
  'bucket is below p_limits[i] (a null limit is skipped). The first bucket at its limit, or with a limit of 0 or less, '
  'is the refusal: its class, with '':global'' added when its key is ''*'', and retry_after the seconds until the next '
  'minute; that bucket and the ones after it are not counted. Windows are fixed minutes, and a request refused by a later '
  'bucket still counted in the buckets before it (the API sends per-caller buckets first, then ceilings). Both null: '
  'every bucket counted. Arrays of different lengths raise 22023. Once a minute the first caller also deletes windows '
  'older than two minutes; if that delete fails it is skipped with a warning, and the count goes on.';

-- ------------------------------------------------------------------------------------------------ access

-- Closed to everyone but lite_api, as every lite table and function is (migrations 4, 12 and 15). Granted explicitly,
-- whichever role applies this file: migration 4's default privileges cover only objects its own role creates.
revoke all on lite.rate_counts from public;
revoke all on function lite.take_rates(text[], text[], int[], timestamptz) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on lite.rate_counts from anon';
    execute 'revoke all on function lite.take_rates(text[], text[], int[], timestamptz) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on lite.rate_counts from authenticated';
    execute 'revoke all on function lite.take_rates(text[], text[], int[], timestamptz) from authenticated';
  end if;
end $$;
-- DELETE: lite.take_rates runs as its caller and removes old windows itself. Without it the counts still work, but old
-- windows are never removed.
grant select, insert, update, delete on lite.rate_counts to lite_api;
grant execute on function lite.take_rates(text[], text[], int[], timestamptz) to lite_api;

-- RLS and lite_api's one policy, as 20261013000004's loop gives every lite table, on this file's new table only. Every
-- other lite table has them from the migration that made it, and altering it here would take its strongest lock until
-- this file commits, holding up the running API's statements on all of them.
alter table lite.rate_counts enable row level security;
drop policy if exists lite_api_all on lite.rate_counts;
create policy lite_api_all on lite.rate_counts for all to lite_api using (true) with check (true);
