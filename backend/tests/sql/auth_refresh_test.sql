-- lite.auth_refresh (migration 20261014000012; docs/DESIGN-stellar-parity.md §5.9, §6.18): only token hashes can be
-- stored, each once; the API's statements spend a token once, revoke a family as a whole, clean up expired rows while
-- keeping a family's revocation as long as any of its tokens could still be renewed, and tell a live session from an
-- ended one, a token a renewal in flight left unrevoked included; anon and authenticated can't reach the table,
-- lite_api can. The statements are _shared/auth.ts's as they are sent (backend/tests/unit/session.test.ts checks that
-- this file runs refreshSession's spend, its lookup after a refusal and the cleanup), each parameter written as a
-- variable or a literal, run as lite_api. One transaction, rolled back.
begin;

-- 1. The table holds a hash, never a token: its columns, and a check that admits sha256 hex only.
do $$
declare cols text;
begin
  select string_agg(column_name, ',' order by ordinal_position) into cols
    from information_schema.columns where table_schema = 'lite' and table_name = 'auth_refresh';
  if cols is distinct from 'id,family,address,token_hash,created_at,expires_at,used_at,revoked_at,replaced_by' then
    raise exception 'auth_refresh columns: %', cols;
  end if;
  begin
    insert into lite.auth_refresh (family, address, token_hash, expires_at)
    values (gen_random_uuid(), 'G' || repeat('A', 55), 'lrt_' || repeat('x', 43), now() + interval '30 days');
    raise exception 'a raw refresh token was stored';
  exception when check_violation then null;
  end;
  if not exists (select 1 from pg_indexes where schemaname = 'lite' and tablename = 'auth_refresh' and indexdef like '%(family)%')
     or not exists (select 1 from pg_indexes where schemaname = 'lite' and tablename = 'auth_refresh' and indexdef like '%(address)%') then
    raise exception 'auth_refresh needs its family and address indexes';
  end if;
  raise notice 'ok: auth_refresh stores sha256 hex only';
end $$;

-- 2. anon and authenticated can neither read nor write it; RLS is on.
do $$
declare r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    begin
      execute format('set local role %I', r);
      perform 1 from lite.auth_refresh limit 1;
      raise exception '% could read lite.auth_refresh', r;
    exception when insufficient_privilege then null;
    end;
    execute 'reset role';
    begin
      execute format('set local role %I', r);
      insert into lite.auth_refresh (family, address, token_hash, expires_at)
      values (gen_random_uuid(), 'G' || repeat('A', 55), repeat('a', 64), now());
      raise exception '% could write lite.auth_refresh', r;
    exception when insufficient_privilege then null;
    end;
    execute 'reset role';
  end loop;
  if not (select relrowsecurity from pg_class where oid = 'lite.auth_refresh'::regclass) then
    raise exception 'RLS is off on lite.auth_refresh';
  end if;
  raise notice 'ok: anon and authenticated are refused';
end $$;

-- 3. As lite_api: a hash is unique, a token is spent once, a family is revoked as a whole, and an expired or revoked
--    token can't be spent. After a refused spend, the lookup tells an unknown token (no row), a spent one (reused) and
--    an expired or revoked one (not usable) apart.
do $$
declare
  a constant text := 'G' || repeat('A', 55);
  b constant text := 'G' || repeat('B', 55);
  fam_a constant uuid := gen_random_uuid();
  fam_b constant uuid := gen_random_uuid();
  h1 constant text := encode(sha256('lrt_one'::bytea), 'hex');
  h2 constant text := encode(sha256('lrt_two'::bytea), 'hex');
  h3 constant text := encode(sha256('lrt_three'::bytea), 'hex');
  h4 constant text := encode(sha256('lrt_four'::bytea), 'hex');
  spent uuid;
  spent_id uuid;
  seen_family uuid;
  seen_used timestamptz;
  seen_usable boolean;
  n int;
begin
  execute 'set local role lite_api';
  insert into lite.auth_refresh (family, address, token_hash, expires_at) values
    (fam_a, a, h1, now() + interval '30 days'),
    (fam_a, a, h2, now() + interval '30 days'),
    (fam_b, b, h3, now() + interval '30 days'),
    (fam_b, b, h4, now() - interval '1 second');
  begin
    insert into lite.auth_refresh (family, address, token_hash, expires_at) values (gen_random_uuid(), a, h1, now() + interval '30 days');
    raise exception 'a token hash was stored twice';
  exception when unique_violation then null;
  end;

  -- Spending h1 (auth/refresh's statement) works once.
  update lite.auth_refresh set used_at = now()
   where token_hash = h1 and address = a and used_at is null and revoked_at is null and expires_at > now()
     and not exists (select 1 from lite.auth_refresh f where f.family = auth_refresh.family and f.revoked_at is not null)
  returning id, family into spent_id, spent;
  if spent is distinct from fam_a or spent_id is null then raise exception 'h1 was not spent: %', spent; end if;
  spent := null;
  update lite.auth_refresh set used_at = now()
   where token_hash = h1 and address = a and used_at is null and revoked_at is null and expires_at > now()
     and not exists (select 1 from lite.auth_refresh f where f.family = auth_refresh.family and f.revoked_at is not null)
  returning id, family into spent_id, spent;
  if spent is not null then raise exception 'h1 was spent twice'; end if;
  -- The lookup after that refusal: h1 was spent, so it reads as reused.
  select family, used_at, revoked_at is null and expires_at > now() as usable from lite.auth_refresh where token_hash = h1 and address = a
    into seen_family, seen_used, seen_usable;
  if seen_family is distinct from fam_a or seen_used is null then raise exception 'h1 does not read as spent'; end if;
  -- Another address can't spend a's token, and an expired one can't be spent.
  update lite.auth_refresh set used_at = now()
   where token_hash = h2 and address = b and used_at is null and revoked_at is null and expires_at > now()
     and not exists (select 1 from lite.auth_refresh f where f.family = auth_refresh.family and f.revoked_at is not null)
  returning id, family into spent_id, spent;
  if spent is not null then raise exception 'b spent a''s token'; end if;
  select family, used_at, revoked_at is null and expires_at > now() as usable from lite.auth_refresh where token_hash = h2 and address = b
    into seen_family, seen_used, seen_usable;
  if found then raise exception 'a''s token was found for b'; end if;
  update lite.auth_refresh set used_at = now()
   where token_hash = h4 and address = b and used_at is null and revoked_at is null and expires_at > now()
     and not exists (select 1 from lite.auth_refresh f where f.family = auth_refresh.family and f.revoked_at is not null)
  returning id, family into spent_id, spent;
  if spent is not null then raise exception 'an expired token was spent'; end if;
  select family, used_at, revoked_at is null and expires_at > now() as usable from lite.auth_refresh where token_hash = h4 and address = b
    into seen_family, seen_used, seen_usable;
  if seen_used is not null or seen_usable is distinct from false then raise exception 'an expired token reads as usable'; end if;

  -- Revoking family a (reuse or sign-out) revokes both its tokens and nothing else; h2 can't be spent then, and reads
  -- as neither spent nor usable.
  update lite.auth_refresh set revoked_at = now()
   where family = (select family from lite.auth_refresh where token_hash = h1) and revoked_at is null;
  select count(*) into n from lite.auth_refresh where family = fam_a and revoked_at is not null;
  if n <> 2 then raise exception 'family a: % of 2 tokens revoked', n; end if;
  if exists (select 1 from lite.auth_refresh where family = fam_b and revoked_at is not null) then
    raise exception 'revoking family a touched family b';
  end if;
  update lite.auth_refresh set used_at = now()
   where token_hash = h2 and address = a and used_at is null and revoked_at is null and expires_at > now()
     and not exists (select 1 from lite.auth_refresh f where f.family = auth_refresh.family and f.revoked_at is not null)
  returning id, family into spent_id, spent;
  if spent is not null then raise exception 'a revoked token was spent'; end if;
  select family, used_at, revoked_at is null and expires_at > now() as usable from lite.auth_refresh where token_hash = h2 and address = a
    into seen_family, seen_used, seen_usable;
  if seen_used is not null or seen_usable is distinct from false then raise exception 'a revoked token reads as usable'; end if;

  execute 'reset role';
  raise notice 'ok: unique hash, single use, family revoke';
end $$;

-- 4. The cleanup drops rows that expired more than 7 days ago, at most 500 per run, and nothing else.
do $$
declare
  a constant text := 'G' || repeat('C', 55);
  n int;
begin
  execute 'set local role lite_api';
  insert into lite.auth_refresh (family, address, token_hash, expires_at)
  select gen_random_uuid(), a, encode(sha256(('lrt_old_' || i)::bytea), 'hex'), now() - interval '8 days'
    from generate_series(1, 502) i;
  insert into lite.auth_refresh (family, address, token_hash, expires_at)
  values (gen_random_uuid(), a, encode(sha256('lrt_recent'::bytea), 'hex'), now() - interval '6 days');
  with settled as (
    select e.family
      from (select distinct family from lite.auth_refresh
             where expires_at < now() - interval '7 days' and revoked_at is not null) e
     where not exists (select 1 from lite.auth_refresh f
                        where f.family = e.family and f.revoked_at is null and f.expires_at >= now() - interval '7 days'))
  delete from lite.auth_refresh
   where id in (select id from lite.auth_refresh
                 where expires_at < now() - interval '7 days' and (revoked_at is null or family in (select family from settled))
                 limit 500);
  select count(*) into n from lite.auth_refresh where address = a;
  if n <> 3 then raise exception 'after one cleanup % rows are left, expected 3', n; end if;
  with settled as (
    select e.family
      from (select distinct family from lite.auth_refresh
             where expires_at < now() - interval '7 days' and revoked_at is not null) e
     where not exists (select 1 from lite.auth_refresh f
                        where f.family = e.family and f.revoked_at is null and f.expires_at >= now() - interval '7 days'))
  delete from lite.auth_refresh
   where id in (select id from lite.auth_refresh
                 where expires_at < now() - interval '7 days' and (revoked_at is null or family in (select family from settled))
                 limit 500);
  select count(*) into n from lite.auth_refresh where address = a;
  if n <> 1 then raise exception 'after two cleanups % rows are left, expected 1', n; end if;
  execute 'reset role';
  raise notice 'ok: cleanup';
end $$;

-- 4b. The cleanup keeps a family's revocation while any of its tokens could still be renewed: a revoked row more than
--     7 days past its expiry stays while its family has an unrevoked row that isn't 7 days past its expiry yet (the
--     token a renewal in flight left when the session ended; the week after that token's expiry covers a spend whose
--     transaction began before it expired), and goes once that row is revoked (presenting it revokes the family's
--     rest) or 7 days past its expiry itself. A family ended as a whole loses each row 7 days past its own expiry, and
--     so does one with nothing revoked. Each family has many rows, as a session renewed for a month does; the cleanup
--     finds the rows past the week on the expiry index and looks at each family once on the family index, both of
--     which exist.
do $$
declare
  a constant text := 'G' || repeat('F', 55);
  fam_held constant uuid := gen_random_uuid();
  fam_recent constant uuid := gen_random_uuid();
  fam_lapsed constant uuid := gen_random_uuid();
  fam_ended constant uuid := gen_random_uuid();
  fam_plain constant uuid := gen_random_uuid();
  left_over text[];
  n int;
begin
  execute 'set local role lite_api';
  -- Each family: 40 rows from 8 to 47 days past their expiry and 40 unexpired, revoked as the family is; the held,
  -- recent and lapsed families have one row more, unrevoked, that the sign-out never saw.
  insert into lite.auth_refresh (family, address, token_hash, expires_at, used_at, revoked_at)
  select fam, a, encode(sha256((fam::text || '_' || i)::bytea), 'hex'),
         now() + (case when i <= 40 then -(7 + i) else i - 40 end) * interval '1 day', now() - interval '60 days',
         case when fam = fam_plain then null else now() - interval '1 day' end
    from unnest(array[fam_held, fam_recent, fam_lapsed, fam_ended, fam_plain]) fam, generate_series(1, 80) i;
  -- The held family's leftover is unexpired. The recent family's expired a day ago, after its other rows; the lapsed
  -- family's 8 days ago, after its other rows, so every row of that family is more than a week past its expiry.
  insert into lite.auth_refresh (family, address, token_hash, expires_at) values
    (fam_held, a, encode(sha256('lrt_held_leftover'::bytea), 'hex'), now() + interval '20 days'),
    (fam_recent, a, encode(sha256('lrt_recent_leftover'::bytea), 'hex'), now() - interval '1 day'),
    (fam_lapsed, a, encode(sha256('lrt_lapsed_leftover'::bytea), 'hex'), now() - interval '8 days');
  update lite.auth_refresh set expires_at = now() - interval '2 days'
   where family = fam_recent and expires_at > now() and revoked_at is not null;
  update lite.auth_refresh set expires_at = now() - interval '9 days'
   where family = fam_lapsed and expires_at > now() and revoked_at is not null;

  with settled as (
    select e.family
      from (select distinct family from lite.auth_refresh
             where expires_at < now() - interval '7 days' and revoked_at is not null) e
     where not exists (select 1 from lite.auth_refresh f
                        where f.family = e.family and f.revoked_at is null and f.expires_at >= now() - interval '7 days'))
  delete from lite.auth_refresh
   where id in (select id from lite.auth_refresh
                 where expires_at < now() - interval '7 days' and (revoked_at is null or family in (select family from settled))
                 limit 500);
  get diagnostics n = row_count;
  if n <> 161 then
    raise exception 'the cleanup deleted % rows, expected 161 (the lapsed family''s 81, 40 each of ended and plain)', n;
  end if;
  select array_agg(family::text || ':' || cnt order by family) into left_over
    from (select family, count(*) cnt from lite.auth_refresh where address = a and expires_at < now() - interval '7 days' group by family) x;
  if left_over is distinct from (select array_agg(f::text || ':40' order by f) from unnest(array[fam_held, fam_recent]) f) then
    raise exception 'rows past the week left: %, expected only the held and recent families'' 40 each', left_over;
  end if;

  -- The held family's leftover token is presented: the spend refuses it (its family has a revoked row), and the
  -- family's rest is revoked (section 5 has the lookup in between). Then nothing of it can renew, and its rows past the
  -- week go.
  update lite.auth_refresh set used_at = now()
   where token_hash = encode(sha256('lrt_held_leftover'::bytea), 'hex') and address = a and used_at is null and revoked_at is null
     and expires_at > now()
     and not exists (select 1 from lite.auth_refresh f where f.family = auth_refresh.family and f.revoked_at is not null);
  get diagnostics n = row_count;
  if n <> 0 then raise exception 'a token of a family with a revoked row was spent'; end if;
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
                 limit 500);
  get diagnostics n = row_count;
  if n <> 40 then raise exception 'once the leftover token was revoked the cleanup deleted % rows, expected 40', n; end if;

  -- A week on, the recent family's leftover is 7 days past its expiry as well: it goes, and its family's rows past the
  -- week with it.
  update lite.auth_refresh set expires_at = now() - interval '8 days'
   where token_hash = encode(sha256('lrt_recent_leftover'::bytea), 'hex');
  with settled as (
    select e.family
      from (select distinct family from lite.auth_refresh
             where expires_at < now() - interval '7 days' and revoked_at is not null) e
     where not exists (select 1 from lite.auth_refresh f
                        where f.family = e.family and f.revoked_at is null and f.expires_at >= now() - interval '7 days'))
  delete from lite.auth_refresh
   where id in (select id from lite.auth_refresh
                 where expires_at < now() - interval '7 days' and (revoked_at is null or family in (select family from settled))
                 limit 500);
  get diagnostics n = row_count;
  if n <> 41 then raise exception 'once the recent leftover was a week past its expiry the cleanup deleted % rows, expected 41', n; end if;
  -- Rows not yet 7 days past their expiry stay: 40 unexpired in each of the held, ended and plain families (40 expired
  -- two days ago in the recent one), and the held family's leftover.
  select count(*) into n from lite.auth_refresh where address = a;
  if n <> 161 then raise exception '% rows left, expected 161', n; end if;

  if not exists (select 1 from pg_indexes where schemaname = 'lite' and tablename = 'auth_refresh' and indexdef like '%(expires_at)%')
     or not exists (select 1 from pg_indexes where schemaname = 'lite' and tablename = 'auth_refresh' and indexdef like '%(family)%') then
    raise exception 'auth_refresh needs its expiry and family indexes for the cleanup';
  end if;
  execute 'reset role';
  raise notice 'ok: the cleanup keeps a family''s revocation while any of its tokens could be renewed';
end $$;

-- 5. The session check behind every request whose access token names its family (requireUser): as lite_api, a family
--    whose tokens for that address are all unrevoked is live, a spent (rotated) token included; another address's
--    session and an unknown one are not; once the family is revoked (sign-out's statement) it isn't, and another family
--    stays live. A family with one token revoked is ended even when another of its tokens is not: what sign-out leaves
--    when a renewal of that family, in flight as it ran, inserted its successor after the statement chose its rows.
--    That successor can't be renewed: the spend refuses it, the lookup after the refusal reads it as unspent and still
--    usable, so the family's rest is revoked, and the session stays ended. The session id is sent as the API sends it,
--    an untyped text parameter.
do $$
declare
  a constant text := 'G' || repeat('D', 55);
  b constant text := 'G' || repeat('E', 55);
  fam constant uuid := gen_random_uuid();
  fam_other constant uuid := gen_random_uuid();
  fam_raced constant uuid := gen_random_uuid();
  h1 constant text := encode(sha256('lrt_session_one'::bytea), 'hex');
  h2 constant text := encode(sha256('lrt_session_two'::bytea), 'hex');
  h3 constant text := encode(sha256('lrt_session_other'::bytea), 'hex');
  h4 constant text := encode(sha256('lrt_session_raced_spent'::bytea), 'hex');
  h5 constant text := encode(sha256('lrt_session_raced_successor'::bytea), 'hex');
  check_sql constant text :=
    'select bool_and(revoked_at is null) as live from lite.auth_refresh where family = %L and address = %L';
  live boolean;
  spent uuid;
  spent_id uuid;
  seen_family uuid;
  seen_used timestamptz;
  seen_usable boolean;
begin
  execute 'set local role lite_api';
  insert into lite.auth_refresh (family, address, token_hash, expires_at, used_at, revoked_at) values
    (fam, a, h1, now() + interval '30 days', now(), null),
    (fam, a, h2, now() + interval '30 days', null, null),
    (fam_other, a, h3, now() + interval '30 days', null, null),
    (fam_raced, a, h4, now() + interval '30 days', now(), now()),
    (fam_raced, a, h5, now() + interval '30 days', null, null);
  execute format(check_sql, fam::text, a) into live;
  if live is not true then raise exception 'a live session reads as ended (%)', live; end if;
  execute format(check_sql, fam::text, b) into live;
  if live is not null then raise exception 'another address''s session reads as live (%)', live; end if;
  execute format(check_sql, gen_random_uuid()::text, a) into live;
  if live is not null then raise exception 'an unknown session reads as live (%)', live; end if;
  execute format(check_sql, fam_raced::text, a) into live;
  if live is not false then raise exception 'a session with one token revoked reads as live (%)', live; end if;

  -- The successor that renewal left is presented (auth/refresh's statements): not spent, read as usable, and the
  -- family's rest revoked; the session stays ended, and nothing of it is left to renew.
  update lite.auth_refresh set used_at = now()
   where token_hash = h5 and address = a and used_at is null and revoked_at is null and expires_at > now()
     and not exists (select 1 from lite.auth_refresh f where f.family = auth_refresh.family and f.revoked_at is not null)
  returning id, family into spent_id, spent;
  if spent is not null then raise exception 'the successor a renewal in flight left was spent'; end if;
  select family, used_at, revoked_at is null and expires_at > now() as usable from lite.auth_refresh where token_hash = h5 and address = a
    into seen_family, seen_used, seen_usable;
  if seen_family is distinct from fam_raced or seen_used is not null or seen_usable is not true then
    raise exception 'the leftover successor reads as % / % / %', seen_family, seen_used, seen_usable;
  end if;
  update lite.auth_refresh set revoked_at = now() where family = seen_family and revoked_at is null;
  if exists (select 1 from lite.auth_refresh where family = fam_raced and revoked_at is null) then
    raise exception 'a row of the ended session is still unrevoked';
  end if;
  execute format(check_sql, fam_raced::text, a) into live;
  if live is not false then raise exception 'the ended session reads as live after its leftover was presented (%)', live; end if;
  -- A live session's token still spends.
  update lite.auth_refresh set used_at = now()
   where token_hash = h2 and address = a and used_at is null and revoked_at is null and expires_at > now()
     and not exists (select 1 from lite.auth_refresh f where f.family = auth_refresh.family and f.revoked_at is not null)
  returning id, family into spent_id, spent;
  if spent is distinct from fam then raise exception 'a live session''s token was not spent'; end if;

  -- Sign-out with the spent token ends the session as a whole.
  update lite.auth_refresh set revoked_at = now()
   where family = (select family from lite.auth_refresh where token_hash = h1) and revoked_at is null;
  execute format(check_sql, fam::text, a) into live;
  if live is not false then raise exception 'a signed-out session reads as live (%)', live; end if;
  execute format(check_sql, fam_other::text, a) into live;
  if live is not true then raise exception 'signing out one session ended another (%)', live; end if;

  -- The check is a lookup on the family's index, not a scan of the table.
  if not exists (select 1 from pg_indexes where schemaname = 'lite' and tablename = 'auth_refresh' and indexdef like '%(family)%') then
    raise exception 'auth_refresh has no family index for the session check';
  end if;
  execute 'reset role';
  raise notice 'ok: session check';
end $$;

rollback;
