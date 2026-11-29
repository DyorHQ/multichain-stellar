-- The indexer's hourly housekeeping (lite-indexer/jobs/housekeeping.ts; docs/DESIGN-stellar-parity.md §6.1) and a new
-- challenge's cleanup (_shared/auth.ts createChallenge; §6.18): each statement deletes only rows past their retention
-- and keeps every row something can still read. The statements are the job's and createChallenge's as they send them
-- (backend/tests/unit/housekeeping.test.ts checks that this file runs them), each parameter written as its value, run
-- as lite_api with the grants it holds; the indexes they find their rows by exist. One transaction, rolled back; now()
-- is the transaction's start throughout.
begin;

-- 1. Sign-in challenges: used ones and expired ones go, at most 1000 a delete; unused ones before their expiry stay.
do $$
declare
  a constant text := 'G' || repeat('H', 55);
  counts int[] := '{}';
  n int;
begin
  execute 'set local role lite_api';
  insert into lite.auth_nonces (nonce, address, message, expires_at, created_at)
  select 'expired-' || i, a, 'm', now() - interval '1 hour', now() - interval '65 minutes' from generate_series(1, 1003) i;
  insert into lite.auth_nonces (nonce, address, message, expires_at, used_at)
  select 'used-' || i, a, 'm', now() + interval '4 minutes', now() from generate_series(1, 2) i;
  insert into lite.auth_nonces (nonce, address, message, expires_at)
  select 'live-' || i, a, 'm', now() + interval '4 minutes' from generate_series(1, 3) i;
  for i in 1..3 loop
    delete from lite.auth_nonces
     where nonce in (select nonce from lite.auth_nonces where used_at is not null or expires_at < now() limit 1000);
    get diagnostics n = row_count;
    counts := counts || n;
  end loop;
  if counts is distinct from array[1000, 5, 0] then raise exception 'challenges deleted per batch: %, expected {1000,5,0}', counts; end if;
  if (select array_agg(nonce order by nonce) from lite.auth_nonces where address = a) is distinct from array['live-1', 'live-2', 'live-3'] then
    raise exception 'an unused challenge before its expiry was deleted';
  end if;
  execute 'reset role';
  raise notice 'ok: used and expired challenges go, in batches of 1000';
end $$;

-- 2. A new challenge's cleanup for one address: its spent and expired challenges go; every unused one within its 5
--    minutes stays, one issued four minutes ago included (a slow sign-in still under way), and so do another address's
--    spent and expired ones.
do $$
declare
  addr constant text := 'G' || repeat('X', 55);
  other constant text := 'G' || repeat('Y', 55);
begin
  execute 'set local role lite_api';
  insert into lite.auth_nonces (nonce, address, message, expires_at, created_at, used_at) values
    ('x-spent', addr, 'm', now() + interval '4 minutes', now() - interval '10 seconds', now()),
    ('x-expired', addr, 'm', now() - interval '1 second', now() - interval '5 minutes 1 second', null),
    ('x-slow', addr, 'm', now() + interval '1 minute', now() - interval '4 minutes', null),
    ('x-recent', addr, 'm', now() + interval '4 minutes', now() - interval '10 seconds', null),
    ('y-spent', other, 'm', now() + interval '3 minutes', now() - interval '2 minutes', now()),
    ('y-expired', other, 'm', now() - interval '1 second', now() - interval '5 minutes 1 second', null);
  delete from lite.auth_nonces
   where address = addr and (used_at is not null or expires_at < now());
  if (select array_agg(nonce order by nonce) from lite.auth_nonces where address in (addr, other))
       is distinct from array['x-recent', 'x-slow', 'y-expired', 'y-spent'] then
    raise exception 'after the cleanup the challenges left are %, expected {x-recent,x-slow,y-expired,y-spent}',
      (select array_agg(nonce order by nonce) from lite.auth_nonces where address in (addr, other));
  end if;
  execute 'reset role';
  raise notice 'ok: a new challenge drops the address''s spent and expired ones only';
end $$;

-- 3. Swap quotes: one that expired two hours ago goes; one that expired half an hour ago, and a live one, stay.
do $$
declare
  g constant text := 'G' || repeat('Q', 55);
  n int;
begin
  execute 'set local role lite_api';
  insert into lite.swap_quotes (address, request, best, created_at, expires_at) values
    (g, '{"t": "old"}', '{}', now() - interval '2 hours 1 minute', now() - interval '2 hours'),
    (g, '{"t": "recent"}', '{}', now() - interval '31 minutes', now() - interval '30 minutes'),
    (g, '{"t": "live"}', '{}', now(), now() + interval '60 seconds');
  delete from lite.swap_quotes
   where id in (select id from lite.swap_quotes where expires_at < now() - interval '1 hour' limit 1000);
  get diagnostics n = row_count;
  if n <> 1 then raise exception 'deleted % swap quotes, expected 1', n; end if;
  if (select array_agg(request->>'t' order by request->>'t') from lite.swap_quotes where address = g) is distinct from array['live', 'recent'] then
    raise exception 'a swap quote within the hour after its expiry was deleted';
  end if;
  execute 'reset role';
  raise notice 'ok: swap quotes go an hour after they expired';
end $$;

-- 4. Plans a day past their expiry go, with or without settled transactions, whose rows stay with plan_id null; one with
--    a transaction still pending stays, and so does one that expired an hour ago.
do $$
declare
  g constant text := 'G' || repeat('P', 55);
  p_none uuid;
  p_pending uuid;
  p_settled uuid;
  p_recent uuid;
  n int;
begin
  execute 'set local role lite_api';
  insert into lite.plans (address, kind, steps, created_at, expires_at)
  values (g, 'swap', '[]', now() - interval '2 days 30 minutes', now() - interval '2 days') returning id into p_none;
  insert into lite.plans (address, kind, steps, created_at, expires_at)
  values (g, 'swap', '[]', now() - interval '2 days 30 minutes', now() - interval '2 days') returning id into p_pending;
  insert into lite.plans (address, kind, steps, created_at, expires_at)
  values (g, 'swap', '[]', now() - interval '2 days 30 minutes', now() - interval '2 days') returning id into p_settled;
  insert into lite.plans (address, kind, steps, created_at, expires_at)
  values (g, 'swap', '[]', now() - interval '90 minutes', now() - interval '1 hour') returning id into p_recent;
  insert into lite.tx_log (hash, inner_hash, address, plan_id, step_id, kind, intent, max_fee, fee_payer, step_kind, section) values
    (repeat('a', 64), repeat('b', 64), g, p_pending, 's1', 'swap', '{"kind": "swap"}', 1000, 'user', 'swap_soroswap', 'spot'),
    (repeat('c', 64), repeat('d', 64), g, p_settled, 's1', 'swap', '{"kind": "swap"}', 1000, 'user', 'swap_soroswap', 'spot');
  update lite.tx_log set status = 'success' where hash = repeat('c', 64);
  delete from lite.plans
   where id in (select p.id from lite.plans p
                 where p.expires_at < now() - interval '1 day'
                   and not exists (select 1 from lite.tx_log t where t.plan_id = p.id and t.status = 'pending')
                 limit 1000);
  get diagnostics n = row_count;
  if n <> 2 then raise exception 'deleted % plans, expected 2', n; end if;
  if exists (select 1 from lite.plans where id in (p_none, p_settled)) then raise exception 'an expired plan was kept'; end if;
  if not exists (select 1 from lite.plans where id = p_pending) then raise exception 'a plan with a pending transaction was deleted'; end if;
  if not exists (select 1 from lite.plans where id = p_recent) then raise exception 'a plan an hour past its expiry was deleted'; end if;
  if (select plan_id from lite.tx_log where hash = repeat('c', 64)) is not null then
    raise exception 'a deleted plan''s transaction still names it';
  end if;
  if (select plan_id from lite.tx_log where hash = repeat('a', 64)) is distinct from p_pending then
    raise exception 'a pending transaction lost its plan';
  end if;
  execute 'reset role';
  raise notice 'ok: plans go a day after they expired, unless a transaction of theirs is pending';
end $$;

-- 5. Refresh tokens: one that expired eight days ago goes; one that expired six days ago stays, so its reuse is still
--    recognised. A revoked one eight days past its expiry stays while its family has an unrevoked token that isn't
--    seven days past its expiry yet (the one a renewal in flight left when the session ended, which could otherwise
--    renew once the revocation was gone; the week after its expiry covers a spend begun just before it expired), and
--    goes once that token is revoked or seven days past its expiry too; one of a family ended as a whole goes as any
--    other. The statement is a refresh's own cleanup too (_shared/auth.ts deleteExpiredRefresh), with its own batch.
do $$
declare
  a constant text := 'G' || repeat('R', 55);
  fam_held constant uuid := gen_random_uuid();
  fam_recent constant uuid := gen_random_uuid();
  fam_lapsed constant uuid := gen_random_uuid();
  fam_ended constant uuid := gen_random_uuid();
  n int;
begin
  execute 'set local role lite_api';
  insert into lite.auth_refresh (family, address, token_hash, created_at, expires_at, used_at, revoked_at) values
    (gen_random_uuid(), a, encode(sha256('old'::bytea), 'hex'), now() - interval '38 days', now() - interval '8 days', now() - interval '37 days', null),
    (gen_random_uuid(), a, encode(sha256('recent'::bytea), 'hex'), now() - interval '36 days', now() - interval '6 days', now() - interval '35 days', null),
    (fam_held, a, encode(sha256('held-revoked'::bytea), 'hex'), now() - interval '38 days', now() - interval '8 days', now() - interval '20 days', now() - interval '20 days'),
    (fam_held, a, encode(sha256('held-leftover'::bytea), 'hex'), now() - interval '20 days', now() + interval '10 days', null, null),
    (fam_recent, a, encode(sha256('recent-revoked'::bytea), 'hex'), now() - interval '38 days', now() - interval '8 days', now() - interval '31 days', now() - interval '31 days'),
    (fam_recent, a, encode(sha256('recent-leftover'::bytea), 'hex'), now() - interval '31 days', now() - interval '1 day', null, null),
    (fam_lapsed, a, encode(sha256('lapsed-revoked'::bytea), 'hex'), now() - interval '39 days', now() - interval '9 days', now() - interval '38 days', now() - interval '38 days'),
    (fam_lapsed, a, encode(sha256('lapsed-leftover'::bytea), 'hex'), now() - interval '38 days', now() - interval '8 days', null, null),
    (fam_ended, a, encode(sha256('ended-old'::bytea), 'hex'), now() - interval '38 days', now() - interval '8 days', now() - interval '20 days', now() - interval '20 days'),
    (fam_ended, a, encode(sha256('ended-recent'::bytea), 'hex'), now() - interval '20 days', now() + interval '10 days', null, now() - interval '20 days');
  with settled as (
    select e.family
      from (select distinct family from lite.auth_refresh
             where expires_at < now() - interval '7 days' and revoked_at is not null) e
     where not exists (select 1 from lite.auth_refresh f
                        where f.family = e.family and f.revoked_at is null and f.expires_at >= now() - interval '7 days'))
  delete from lite.auth_refresh
   where id in (select id from lite.auth_refresh
                 where expires_at < now() - interval '7 days' and (revoked_at is null or family in (select family from settled))
                 limit 1000);
  get diagnostics n = row_count;
  if n <> 4 then raise exception 'deleted % refresh tokens, expected 4', n; end if;
  if (select array_agg(token_hash order by token_hash) from lite.auth_refresh where address = a) is distinct from
     (select array_agg(encode(sha256(k::bytea), 'hex') order by encode(sha256(k::bytea), 'hex'))
        from unnest(array['recent', 'held-revoked', 'held-leftover', 'recent-revoked', 'recent-leftover', 'ended-recent']) k) then
    raise exception 'refresh tokens left: a revoked one was deleted while its family could still renew, or one past its week was kept';
  end if;
  -- The held leftover token is presented, and refused: its family's rest is revoked. Its revoked row past the week goes
  -- then.
  update lite.auth_refresh set revoked_at = now() where family = fam_held and revoked_at is null;
  with settled as (
    select e.family
      from (select distinct family from lite.auth_refresh
             where expires_at < now() - interval '7 days' and revoked_at is not null) e
     where not exists (select 1 from lite.auth_refresh f
                        where f.family = e.family and f.revoked_at is null and f.expires_at >= now() - interval '7 days'))
  delete from lite.auth_refresh
   where id in (select id from lite.auth_refresh
                 where expires_at < now() - interval '7 days' and (revoked_at is null or family in (select family from settled))
                 limit 1000);
  get diagnostics n = row_count;
  if n <> 1 or exists (select 1 from lite.auth_refresh where token_hash = encode(sha256('held-revoked'::bytea), 'hex')) then
    raise exception 'once nothing of its family could renew, % refresh tokens were deleted, expected the revoked one', n;
  end if;
  -- A week on, the recent leftover is seven days past its expiry too: it goes, and its family's revoked row with it.
  update lite.auth_refresh set expires_at = now() - interval '8 days' where token_hash = encode(sha256('recent-leftover'::bytea), 'hex');
  with settled as (
    select e.family
      from (select distinct family from lite.auth_refresh
             where expires_at < now() - interval '7 days' and revoked_at is not null) e
     where not exists (select 1 from lite.auth_refresh f
                        where f.family = e.family and f.revoked_at is null and f.expires_at >= now() - interval '7 days'))
  delete from lite.auth_refresh
   where id in (select id from lite.auth_refresh
                 where expires_at < now() - interval '7 days' and (revoked_at is null or family in (select family from settled))
                 limit 1000);
  get diagnostics n = row_count;
  if n <> 2 or exists (select 1 from lite.auth_refresh where family = fam_recent) then
    raise exception 'once the recent leftover was a week past its expiry, % refresh tokens were deleted, expected its family''s 2', n;
  end if;
  execute 'reset role';
  raise notice 'ok: refresh tokens go a week after they expired, a revoked one only once its family can''t renew';
end $$;

-- 6. Upload tickets issued more than a week ago go once settled for good: verified, missing, or rejected with its file
--    deleted once its upload URL could no longer store one (2 hours and 5 minutes after the ticket, the margin after
--    which the media job reads nothing stored as missing). A ticket still issued stays, and so does a rejected one whose
--    file wasn't deleted, or was deleted while its URL could still store a file or within those 5 minutes (the media
--    job deletes it again once 2 hours and 5 minutes have passed since the ticket, and housekeeping waits for that
--    delete), whatever its age; a settled ticket under a week old stays too.
do $$
declare
  a constant text := 'G' || repeat('M', 55);
  eight_days_ago constant timestamptz := now() - interval '8 days';
  n int;
begin
  execute 'set local role lite_api';
  insert into lite.media_uploads (path, address, content_type, bytes, day, created_at, status, deleted_at) values
    ('uploads/hk/verified-old.png', a, 'image/png', 1, eight_days_ago::date, eight_days_ago, 'verified', null),
    ('uploads/hk/missing-old.png', a, 'image/png', 1, eight_days_ago::date, eight_days_ago, 'missing', null),
    ('uploads/hk/rejected-deleted-old.png', a, 'image/png', 1, eight_days_ago::date, eight_days_ago, 'rejected', eight_days_ago + interval '3 hours'),
    ('uploads/hk/rejected-undeleted-old.png', a, 'image/png', 1, eight_days_ago::date, eight_days_ago, 'rejected', null),
    ('uploads/hk/rejected-owed-old.png', a, 'image/png', 1, eight_days_ago::date, eight_days_ago, 'rejected', eight_days_ago + interval '1 hour'),
    ('uploads/hk/rejected-margin-old.png', a, 'image/png', 1, eight_days_ago::date, eight_days_ago, 'rejected', eight_days_ago + interval '2 hours 1 minute'),
    ('uploads/hk/issued-old.png', a, 'image/png', 1, eight_days_ago::date, eight_days_ago, 'issued', null),
    ('uploads/hk/verified-recent.png', a, 'image/png', 1, (now() - interval '6 days')::date, now() - interval '6 days', 'verified', null),
    ('uploads/hk/missing-today.png', a, 'image/png', 1, now()::date, now(), 'missing', null);
  delete from lite.media_uploads
   where path in (select path from lite.media_uploads
                   where created_at < now() - interval '7 days'
                     and (status in ('verified', 'missing')
                          or (status = 'rejected' and deleted_at is not null
                              and deleted_at >= created_at + make_interval(secs => 7500)))
                   limit 1000);
  get diagnostics n = row_count;
  if n <> 3 then raise exception 'deleted % upload tickets, expected 3', n; end if;
  if (select array_agg(path order by path) from lite.media_uploads where address = a) is distinct from array[
       'uploads/hk/issued-old.png', 'uploads/hk/missing-today.png', 'uploads/hk/rejected-margin-old.png',
       'uploads/hk/rejected-owed-old.png', 'uploads/hk/rejected-undeleted-old.png', 'uploads/hk/verified-recent.png'] then
    raise exception 'upload tickets left: %', (select array_agg(path order by path) from lite.media_uploads where address = a);
  end if;
  execute 'reset role';
  raise notice 'ok: upload tickets go a week after they were issued, once settled for good';
end $$;

-- 7. The indexes the sweeps and the cleanup find their rows by (migration 20261121000021): challenges by address, plans
--    and swap quotes by expiry, transactions by plan (a plan's pending check, and the `on delete set null` a deleted
--    plan sets off); upload tickets by day, from migration 20261121000018.
do $$
declare
  want constant text[][] := array[
    array['auth_nonces_address', 'CREATE INDEX auth_nonces_address ON lite.auth_nonces USING btree (address)'],
    array['plans_expiry', 'CREATE INDEX plans_expiry ON lite.plans USING btree (expires_at)'],
    array['swap_quotes_expiry', 'CREATE INDEX swap_quotes_expiry ON lite.swap_quotes USING btree (expires_at)'],
    array['tx_log_plan', 'CREATE INDEX tx_log_plan ON lite.tx_log USING btree (plan_id) WHERE (plan_id IS NOT NULL)'],
    array['media_uploads_bucket_day', 'CREATE INDEX media_uploads_bucket_day ON lite.media_uploads USING btree (day)']];
  got text;
begin
  for i in 1 .. array_length(want, 1) loop
    select indexdef into got from pg_indexes where schemaname = 'lite' and indexname = want[i][1];
    if got is distinct from want[i][2] then
      raise exception 'index %: %, expected %', want[i][1], coalesce(got, 'missing'), want[i][2];
    end if;
  end loop;
  raise notice 'ok: the sweeps and the cleanup have their indexes';
end $$;

rollback;
