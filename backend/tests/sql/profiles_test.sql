-- Public profiles (migration 20261122000022; docs/DESIGN-stellar-parity.md §6.19; supabase/functions/_shared/
-- profiles.ts and handles.ts):
-- 1. The migration runs again on a database that already has it. Each table has RLS with lite_api's one policy and no
--    other, PUBLIC, anon and authenticated hold nothing on it, and lite_api may select, insert, update and delete.
-- 2. lite.profiles, as lite_api: an address that isn't a G… is refused; a handle outside 3 to 20 of a-z, 0-9 and _, or
--    of underscores alone, is refused; the fold must be the handle's (upper case, underscores removed, 0 as O, 1 and L
--    as I, 5 as S, 8 as B) and is set exactly when the handle is; two handles that read alike can't both be held; a
--    photo is pinned to the row's own upload folder and to a JPEG, PNG or WebP named by a uuid.
-- 3. The API's own statements, as lite_api: the profile's upsert sets handle_changed_at only when the handle changes;
--    a report's insert stops at 20 a UTC day per reporter, and a report of the same account for the same reason within
--    24 hours is found; reports and blocks refuse the account itself, a report's reason is one of four and its note 1
--    to 200 characters; a block is one row per pair.
-- 4. Every other statement the API sends about profiles (profiles.ts; media.ts deleteOwnUpload's mark, the ticket's
--    state read under the upload's lock, and clearProfilePhoto), as lite_api, with its parameters, its answer checked;
--    and DyorHQ's moderation SQL from docs/API-lite.md §18.
-- Parts 3 and 4 run each statement with the very text the API sends, its parameters numbered in order:
-- backend/tests/unit/profiles.test.ts checks that each statement its stand-in answers is written here, so a statement
-- changed in the code fails there until it is changed here too.
-- One transaction, rolled back.
begin;

-- 1. Run again; closed to all but lite_api.
set local client_min_messages = warning;
\ir ../../supabase/migrations/20261122000022_lite_profiles.sql
reset client_min_messages;

do $$
declare
  t text;
  r text;
begin
  foreach t in array array['lite.profiles', 'lite.handle_holds', 'lite.profile_reports', 'lite.blocks'] loop
    if not (select relrowsecurity from pg_class where oid = t::regclass) then raise exception 'RLS is off on %', t; end if;
    if (select array_agg(policyname::text order by policyname) from pg_policies
         where format('%I.%I', schemaname, tablename) = t) is distinct from array['lite_api_all'] then
      raise exception '% has policies other than lite_api_all, or none', t;
    end if;
    if (select roles from pg_policies where format('%I.%I', schemaname, tablename) = t) is distinct from array['lite_api']::name[] then
      raise exception '%''s policy is for roles other than lite_api', t;
    end if;
    foreach r in array array['public', 'anon', 'authenticated'] loop
      if exists (select 1 from unnest(array['select', 'insert', 'update', 'delete', 'truncate', 'references', 'trigger']) as p
                  where has_table_privilege(r, t, p)) then
        raise exception '% holds a privilege on %', r, t;
      end if;
    end loop;
    if exists (select 1 from unnest(array['select', 'insert', 'update', 'delete']) as p
                where not has_table_privilege('lite_api', t, p)) then
      raise exception 'lite_api lacks select, insert, update or delete on %', t;
    end if;
    if has_table_privilege('lite_api', t, 'truncate') then raise exception 'lite_api may truncate %', t; end if;
  end loop;
  raise notice 'ok: the profile tables have RLS and lite_api''s policy alone, and only lite_api reaches them';
end $$;

-- 2. lite.profiles' constraints, as lite_api.
do $$
declare
  a constant text := 'G' || repeat('A', 55);
  b constant text := 'G' || repeat('B', 55);
  uuid_file constant text := '3f1c2a9e-0000-4000-8000-000000000002';
  bad record;
begin
  execute 'set local role lite_api';

  insert into lite.profiles (address, handle, handle_fold) values (a, 'dyor_fan_1', 'DYORFANI');
  insert into lite.profiles (address) values (b);

  -- Each of these is refused by a check.
  for bad in
    select * from (values
      ('an address that isn''t a G…', 'GABC', null::text, null::text, null::text),
      ('a lower-case address', lower(a), null, null, null),
      ('a handle in upper case', a, 'Alice', 'AIICE', null),
      ('a handle too short', a, 'ab', 'AB', null),
      ('a handle too long', a, repeat('a', 21), repeat('A', 21), null),
      ('a handle with a hyphen', a, 'al-ice', 'AI-ICE', null),
      ('a handle of underscores alone', a, '___', '', null),
      ('a fold that isn''t the handle''s', a, 'alice', 'ALICE', null),
      ('a fold without a handle', a, null, 'ALICE', null),
      ('a handle without a fold', a, 'alice', null, null),
      ('a photo in another account''s folder', a, null, null, 'uploads/' || b || '/' || uuid_file || '.jpg'),
      ('a GIF photo', a, null, null, 'uploads/' || a || '/' || uuid_file || '.gif'),
      ('a photo outside uploads/', a, null, null, 'launches/' || a || '/' || uuid_file || '.png'),
      ('a photo not named by a uuid', a, null, null, 'uploads/' || a || '/photo.png'),
      ('a photo path that steps out of its folder', a, null, null, 'uploads/' || a || '/../' || uuid_file || '.png')
    ) as v(what, address, handle, fold, photo)
  loop
    begin
      update lite.profiles set address = bad.address, handle = bad.handle, handle_fold = bad.fold, avatar_path = bad.photo
       where address = a;
      raise exception 'not refused: %', bad.what;
    exception when check_violation then null;
    end;
  end loop;

  -- What the checks take: each fold is the handle's.
  update lite.profiles set handle = 'l0_5ub8', handle_fold = 'IOSUBB' where address = a;
  update lite.profiles set handle = 'alice', handle_fold = 'AIICE',
         avatar_path = 'uploads/' || a || '/' || uuid_file || '.webp' where address = a;

  -- A handle that reads like another account's ("a_l_i_c_e" and "alice" both fold to AIICE) is refused by the index.
  begin
    update lite.profiles set handle = 'a_l_i_c_e', handle_fold = 'AIICE' where address = b;
    raise exception 'two accounts hold the fold AIICE';
  exception when unique_violation then
    null;
  end;
  update lite.profiles set handle = 'bob', handle_fold = 'BOB' where address = b;
  execute 'reset role';
  raise notice 'ok: lite.profiles takes only a G…, a handle of the format with its own fold, one account per fold, and a photo in its own folder';
end $$;

-- 3. The API's statements (profiles.ts writeProfile and report), as lite_api.
do $$
declare
  a constant text := 'G' || repeat('C', 55);
  b constant text := 'G' || repeat('D', 55);
  saved record;
  r record;
  changed timestamptz;
  n int;
  i int;
  bad text;
  upsert constant text := $s$
    insert into lite.profiles as p (address, handle, handle_fold, avatar_path, handle_changed_at)
    values ($1, $2, $3, $4, case when $5::boolean then now() end)
    on conflict (address) do update
       set handle = excluded.handle, handle_fold = excluded.handle_fold, avatar_path = excluded.avatar_path,
           handle_changed_at = case when $6::boolean then now() else p.handle_changed_at end,
           updated_at = now()
    returning address, handle, handle_fold, avatar_path, hidden, handle_changed_at$s$;
  report constant text := $s$
    insert into lite.profile_reports (reporter, reported, reason, note)
    select $1, $2, $3, $4
     where (select count(*) from lite.profile_reports
             where reporter = $1 and created_at >= date_trunc('day', now(), 'UTC')) < $5
    returning id$s$;
  -- A report of the same account for the same reason by the same reporter within 24 hours (report's repeat).
  report_repeat constant text := $s$
      select exists (select 1 from lite.profile_reports
                      where reporter = $1 and created_at > now() - make_interval(hours => $2)
                        and reported = $3 and reason = $4) as made$s$;
begin
  execute 'set local role lite_api';

  -- A photo alone: no handle change, so no time is set; a handle: the time is set; a photo again: the time stays.
  execute upsert into saved using a, null::text, null::text, null::text, false, false;
  if saved.handle_changed_at is not null then raise exception 'a profile with no handle change has a change time'; end if;
  execute upsert into saved using a, 'carol', 'CAROI', null::text, true, true;
  if saved.handle_changed_at is null or saved.handle <> 'carol' or saved.hidden then
    raise exception 'setting a handle set no change time, or answered another row: %', saved;
  end if;
  update lite.profiles set handle_changed_at = '2026-11-01 00:00:00+00', hidden = true where address = a;
  execute upsert into saved using a, 'carol', 'CAROI', null::text, false, false;
  changed := saved.handle_changed_at;
  if changed <> '2026-11-01 00:00:00+00' then raise exception 'a write that kept the handle moved its change time'; end if;
  if not saved.hidden then raise exception 'the upsert un-hid a hidden profile'; end if;

  -- 20 reports a UTC day per reporter; the 21st inserts nothing. Yesterday's don't count.
  insert into lite.profile_reports (reporter, reported, reason, created_at)
  select a, b, 'spam', date_trunc('day', now(), 'UTC') - interval '1 hour' from generate_series(1, 5);
  for i in 1 .. 20 loop
    execute report using a, b, 'spam', null::text, 20;
    get diagnostics n = row_count;
    if n <> 1 then raise exception 'report % of the day was refused', i; end if;
  end loop;
  execute report using a, b, 'offensive', 'again', 20;
  get diagnostics n = row_count;
  if n <> 0 then raise exception 'a 21st report of the day was recorded'; end if;

  -- The repeat: a's spam report of b is found; another reason, another reporter, or one older than 24 hours isn't.
  execute report_repeat into r using a, 24, b, 'spam';
  if not r.made then raise exception 'a report made today not found as a repeat'; end if;
  execute report_repeat into r using a, 24, b, 'impersonation';
  if r.made then raise exception 'another reason found as a repeat'; end if;
  execute report_repeat into r using b, 24, a, 'spam';
  if r.made then raise exception 'another reporter''s report found as a repeat'; end if;
  execute 'reset role';
  insert into lite.profile_reports (reporter, reported, reason, created_at) values (a, b, 'impersonation', now() - interval '25 hours');
  execute 'set local role lite_api';
  execute report_repeat into r using a, 24, b, 'impersonation';
  if r.made then raise exception 'a report older than 24 hours found as a repeat'; end if;

  foreach bad in array array[
    format('insert into lite.profile_reports (reporter, reported, reason) values (%L, %L, %L)', a, a, 'spam'),
    format('insert into lite.profile_reports (reporter, reported, reason) values (%L, %L, %L)', a, b, 'rude'),
    format('insert into lite.profile_reports (reporter, reported, reason, note) values (%L, %L, %L, %L)', a, b, 'other', ''),
    format('insert into lite.profile_reports (reporter, reported, reason, note) values (%L, %L, %L, %L)', a, b, 'other', repeat('x', 201)),
    format('insert into lite.blocks (blocker, blocked) values (%L, %L)', a, a),
    format('insert into lite.handle_holds (fold, address, until) values (%L, %L, now())', 'lower', a)
  ] loop
    begin
      execute bad;
      raise exception 'not refused: %', bad;
    exception when check_violation then null;
    end;
  end loop;
  insert into lite.profile_reports (reporter, reported, reason, note) values (b, a, 'other', repeat('é', 200));

  insert into lite.blocks (blocker, blocked) values (a, b);
  begin
    insert into lite.blocks (blocker, blocked) values (a, b);
    raise exception 'one account blocked another twice';
  exception when unique_violation then null;
  end;
  execute 'reset role';
  raise notice 'ok: the upsert sets the change time only with a new handle; 20 reports a day; a repeat found; no self report or block';
end $$;

-- 4. The rest of the API's statements, and DyorHQ's moderation SQL.
do $$
declare
  a constant text := 'G' || repeat('E', 55);
  b constant text := 'G' || repeat('F', 55);
  c constant text := 'G' || repeat('H', 55);
  v constant text := 'G' || repeat('J', 55);
  -- docs/API-lite.md §18's address for a handle taken off: no key signs for it (its checksum is not a G… key's).
  nobody constant text := 'G' || repeat('A', 55);
  base constant text := 'https://m.example/storage/v1/object/public/lite-media/';
  used_pic constant text := 'uploads/' || 'G' || repeat('E', 55) || '/3f1c2a9e-0000-4000-8000-000000000011.jpg';
  unused_pic constant text := 'uploads/' || 'G' || repeat('E', 55) || '/3f1c2a9e-0000-4000-8000-000000000012.png';
  own_pic constant text := 'uploads/' || 'G' || repeat('E', 55) || '/3f1c2a9e-0000-4000-8000-000000000013.webp';
  r record;
  st text;
  n int;
  got text[];
  given_at timestamptz;
  -- profiles.ts profileRow, lastGivenUp, lock, conflictOf, hold and the take-back (writeProfile).
  row_q constant text := $s$
    select address, handle, handle_fold, avatar_path, hidden, handle_changed_at from lite.profiles where address = $1$s$;
  given_up constant text := $s$
    select max(until) - make_interval(days => $1) as given_up from lite.handle_holds where address = $2 and until > now()$s$;
  lock_q constant text := $s$select pg_advisory_xact_lock(hashtextextended($1, 0))$s$;
  conflict constant text := $s$
    select exists (select 1 from lite.profiles where handle_fold = $1 and address is distinct from $2::text) as taken,
           exists (select 1 from lite.handle_holds where fold = $3 and address is distinct from $4::text
                                                   and until > now()) as held$s$;
  hold_q constant text := $s$
    insert into lite.handle_holds (fold, address, until) values ($1, $2, now() + make_interval(days => $3))
    on conflict (fold) do update set address = excluded.address, until = excluded.until$s$;
  other_holds constant text := $s$delete from lite.handle_holds where address = $1 and fold <> $2$s$;
  take_back constant text := $s$delete from lite.handle_holds where fold = $1 and (address = $2 or until <= now())$s$;
  -- profiles.ts publicProfiles, with a viewer and without one (each run inside an array_agg, its text unchanged).
  signed_in constant text := $s$
        select p.address, p.handle, p.avatar_path from lite.profiles p
         where p.address = any($1::text[]) and (not p.hidden or p.address = $2)
           and (p.handle is not null or p.avatar_path is not null)
           and not exists (select 1 from lite.blocks b where b.blocker = $3 and b.blocked = p.address)$s$;
  anonymous constant text := $s$
        select address, handle, avatar_path from lite.profiles
         where address = any($1::text[]) and not hidden and (handle is not null or avatar_path is not null)$s$;
  -- profiles.ts blocksOf, block and unblock.
  blocks_q constant text := $s$
    select blocked from lite.blocks where blocker = $1 order by created_at desc, blocked limit $2$s$;
  block_count constant text := $s$
      select count(*)::int as n, coalesce(bool_or(blocked = $1), false) as already from lite.blocks where blocker = $2$s$;
  block_q constant text := $s$insert into lite.blocks (blocker, blocked) values ($1, $2) on conflict do nothing$s$;
  unblock constant text := $s$delete from lite.blocks where blocker = $1 and blocked = $2$s$;
  -- media.ts deleteOwnUpload's mark, uploadRejected's read (under lockUpload), and clearProfilePhoto.
  mark_unused constant text := $s$
        with in_use as (
          select exists (select 1 from lite.profiles where address = $1 and avatar_path = $2)
              or exists (select 1 from lite.launch_metadata where address = $3 and image = $4)
              or exists (select 1 from lite.launches where creator = $5 and (image_url = $6 or uri = $7)) as used),
        marked as (
          update lite.media_uploads set status = 'rejected', checked_at = now(), deleted_at = null
           where path = $8 and not (select used from in_use)
           returning path)
        select used from in_use$s$;
  upload_status constant text := $s$select status from lite.media_uploads where path = $1$s$;
  no_ticket constant text := 'uploads/' || 'G' || repeat('E', 55) || '/3f1c2a9e-0000-4000-8000-000000000014.jpg';
  clear_photo constant text := $s$
    update lite.profiles set avatar_path = null, updated_at = now() where address = $1 and avatar_path = $2$s$;
  -- profiles.ts deleteProfile.
  delete_read constant text := $s$
    select handle_fold, avatar_path, hidden from lite.profiles where address = $1 for update$s$;
  empty_hidden constant text := $s$
        update lite.profiles
           set handle = null, handle_fold = null, avatar_path = null,
               handle_changed_at = case when handle is null then handle_changed_at else now() end, updated_at = now()
         where address = $1$s$;
  delete_row constant text := $s$delete from lite.profiles where address = $1$s$;
  delete_expired constant text := $s$delete from lite.handle_holds where address = $1 and until <= now()$s$;
  delete_reports constant text := $s$delete from lite.profile_reports where reporter = $1$s$;
  delete_blocks constant text := $s$delete from lite.blocks where blocker = $1$s$;
begin
  -- A launch's metadata of a's shows used_pic (written by the API as its owner, before lite_api's turn).
  insert into lite.launch_metadata (uri, address, name, symbol, image)
  values (base || 'launches/' || a || '/3f1c2a9e-0000-4000-8000-000000000010.json', a, 'N', 'NN', base || used_pic);
  -- The three pictures' tickets, verified an hour ago (unused_pic with a delete recorded, which a mark empties).
  insert into lite.media_uploads (path, address, content_type, bytes, status, actual_bytes, checked_at, deleted_at, created_at)
  values (own_pic, a, 'image/webp', 1000, 'verified', 900, now() - interval '1 hour', null, now() - interval '70 minutes'),
         (used_pic, a, 'image/jpeg', 1000, 'verified', 900, now() - interval '1 hour', null, now() - interval '70 minutes'),
         (unused_pic, a, 'image/png', 1000, 'verified', 900, now() - interval '1 hour', now() - interval '1 hour', now() - interval '70 minutes');

  execute 'set local role lite_api';
  execute lock_q using 'profile:' || a;

  insert into lite.profiles (address, handle, handle_fold, avatar_path) values (a, 'erin', 'ERIN', own_pic);
  insert into lite.profiles (address, handle, handle_fold, hidden) values (b, 'frank', 'FRANK', true);
  insert into lite.profiles (address, handle, handle_fold) values (c, 'gina', 'GINA');
  insert into lite.profiles (address) values (v);
  insert into lite.handle_holds (fold, address, until) values ('HEID', a, now() + make_interval(days => 14));
  insert into lite.handle_holds (fold, address, until) values ('OID', a, now() - interval '1 second');

  -- The row, and the last handle given up: the live hold's until less 14 days; none for an account with no live hold.
  execute row_q into r using a;
  if r.handle <> 'erin' or r.handle_fold <> 'ERIN' or r.avatar_path <> own_pic or r.hidden then raise exception 'row: %', r; end if;
  execute given_up into given_at using 14, a;
  if given_at is distinct from now() then raise exception 'given up: %', given_at; end if;
  execute given_up into given_at using 14, c;
  if given_at is not null then raise exception 'an account that gave nothing up: %', given_at; end if;

  -- Taken and held.
  execute conflict into r using 'ERIN', a, 'ERIN', a;
  if r.taken or r.held then raise exception 'an account''s own fold reads as taken'; end if;
  execute conflict into r using 'ERIN', b, 'ERIN', b;
  if not r.taken then raise exception 'another account''s fold not taken'; end if;
  execute conflict into r using 'ERIN', null::text, 'ERIN', null::text;
  if not r.taken then raise exception 'a fold not taken for no account'; end if;
  execute conflict into r using 'HEID', b, 'HEID', b;
  if r.taken or not r.held then raise exception 'a live hold not held for another account'; end if;
  execute conflict into r using 'HEID', a, 'HEID', a;
  if r.held then raise exception 'an account''s own hold held for it'; end if;
  execute conflict into r using 'OID', b, 'OID', b;
  if r.held then raise exception 'an expired hold held'; end if;

  -- The hold's upsert replaces the expired hold; the take-back leaves another account's live hold, deletes its own.
  execute hold_q using 'OID', b, 14;
  if (select address from lite.handle_holds where fold = 'OID') <> b then raise exception 'the hold upsert'; end if;
  execute take_back using 'OID', a;
  if not exists (select 1 from lite.handle_holds where fold = 'OID') then raise exception 'another''s live hold taken back'; end if;
  execute take_back using 'HEID', a;
  if exists (select 1 from lite.handle_holds where fold = 'HEID') then raise exception 'an own hold not taken back'; end if;

  -- Public reads: b hidden, v shows nothing; v blocked c, a blocked v.
  insert into lite.blocks (blocker, blocked) values (v, c);
  insert into lite.blocks (blocker, blocked) values (a, v);
  execute format('select array_agg(address order by address) from (%s) s', anonymous) into got using array[a, b, c, v];
  if got is distinct from array[a, c] then raise exception 'the public read: %', got; end if;
  execute format('select array_agg(address order by address) from (%s) s', signed_in) into got using array[a, b, c, v], v, v;
  if got is distinct from array[a] then raise exception 'the read as v (c blocked): %', got; end if;
  execute format('select array_agg(address order by address) from (%s) s', signed_in) into got using array[a, b, c, v], b, b;
  if got is distinct from array[a, b, c] then raise exception 'the read as b (its own hidden profile): %', got; end if;

  -- Blocks: the count and whether one is there, the list the latest first, unblocking.
  insert into lite.blocks (blocker, blocked, created_at) values (v, a, now() + interval '1 second');
  execute block_count into r using c, v;
  if r.n <> 2 or not r.already then raise exception 'block count: %', r; end if;
  execute block_count into r using c, b;
  if r.n <> 0 or r.already then raise exception 'block count of an account that blocked none: %', r; end if;
  execute format('select array_agg(blocked) from (%s) s', blocks_q) into got using v, 1000;
  if got is distinct from array[a, c] then raise exception 'blocks list, the latest first: %', got; end if;
  execute block_q using v, c;
  get diagnostics n = row_count;
  if n <> 0 then raise exception 'a block made twice'; end if;
  execute unblock using v, a;
  execute format('select array_agg(blocked) from (%s) s', blocks_q) into got using v, 1000;
  if got is distinct from array[c] then raise exception 'unblock: %', got; end if;

  -- A photo still used (the profile's, a launch metadata's image of the same account) is kept, its ticket as it was;
  -- an unused one is marked rejected, checked now, its delete owed again; a path with no ticket marks nothing; another
  -- account's launch never keeps it. Each under the upload's lock, as deleteOwnUpload takes it.
  execute lock_q using 'upload:' || own_pic;
  execute mark_unused into r using a, own_pic, a, base || own_pic, a, base || own_pic, base || own_pic, own_pic;
  if not r.used then raise exception 'the profile''s own photo not seen as used'; end if;
  execute mark_unused into r using a, used_pic, a, base || used_pic, a, base || used_pic, base || used_pic, used_pic;
  if not r.used then raise exception 'a launch''s picture not seen as used'; end if;
  if (select array_agg(status order by path) from lite.media_uploads where path in (own_pic, used_pic)) is distinct from array['verified', 'verified'] then
    raise exception 'a photo still used was marked';
  end if;
  execute mark_unused into r using a, unused_pic, a, base || unused_pic, a, base || unused_pic, base || unused_pic, unused_pic;
  if r.used then raise exception 'an unused photo seen as used'; end if;
  if not exists (select 1 from lite.media_uploads where path = unused_pic and status = 'rejected' and checked_at = now() and deleted_at is null) then
    raise exception 'an unused photo not marked rejected: %', (select row(status, checked_at, deleted_at) from lite.media_uploads where path = unused_pic);
  end if;
  execute mark_unused into r using a, no_ticket, a, base || no_ticket, a, base || no_ticket, base || no_ticket, no_ticket;
  if r.used or exists (select 1 from lite.media_uploads where path = no_ticket) then raise exception 'a path with no ticket'; end if;
  -- The ticket's state, as a use reads it again under the upload's lock: none for a path with no ticket.
  execute upload_status into st using unused_pic;
  if st is distinct from 'rejected' then raise exception 'the state read: %', st; end if;
  execute upload_status into st using own_pic;
  if st is distinct from 'verified' then raise exception 'the state read: %', st; end if;
  execute upload_status into st using no_ticket;
  if st is not null then raise exception 'a state read for a path with no ticket: %', st; end if;
  execute mark_unused into r using b, used_pic, b, base || used_pic, b, base || used_pic, base || used_pic, used_pic;
  if r.used then raise exception 'another account''s launch keeps the photo'; end if;

  -- A rejected upload taken off its uploader's profile only, and only that path.
  execute clear_photo using a, unused_pic;
  if (select avatar_path from lite.profiles where address = a) <> own_pic then raise exception 'another path cleared'; end if;
  execute clear_photo using b, own_pic;
  if (select avatar_path from lite.profiles where address = a) <> own_pic then raise exception 'another account cleared it'; end if;
  execute clear_photo using a, own_pic;
  if (select avatar_path from lite.profiles where address = a) is not null then raise exception 'the photo not cleared'; end if;

  -- Deletion. a: a row deleted, its handle held and its other holds deleted, its reports and blocks deleted.
  insert into lite.handle_holds (fold, address, until) values ('IVE', a, now() + interval '1 day'), ('GONE', a, now() - interval '1 day');
  insert into lite.profile_reports (reporter, reported, reason) values (a, c, 'spam'), (c, a, 'spam');
  execute delete_read into r using a;
  if r.handle_fold <> 'ERIN' or r.hidden then raise exception 'delete''s read: %', r; end if;
  execute delete_row using a;
  execute hold_q using 'ERIN', a, 14;
  execute other_holds using a, 'ERIN';
  execute delete_expired using a;
  execute delete_reports using a;
  execute delete_blocks using a;
  if exists (select 1 from lite.profiles where address = a) then raise exception 'the row not deleted'; end if;
  -- The handle deleted with the profile is the account's only hold; b's hold on OID stays.
  if (select array_agg(fold order by fold) from lite.handle_holds where address = a) is distinct from array['ERIN'] then
    raise exception 'holds after deletion: %', (select array_agg(fold order by fold) from lite.handle_holds where address = a);
  end if;
  if not exists (select 1 from lite.handle_holds where fold = 'OID' and address = b) then raise exception 'another account''s hold deleted'; end if;
  if exists (select 1 from lite.profile_reports where reporter = a) or not exists (select 1 from lite.profile_reports where reporter = c)
     or exists (select 1 from lite.blocks where blocker = a) or not exists (select 1 from lite.blocks where blocker = v) then
    raise exception 'deletion took the wrong reports or blocks';
  end if;
  execute given_up into given_at using 14, a;
  if given_at is distinct from now() then raise exception 'the deleted handle''s hold isn''t the last given up'; end if;

  -- b, hidden: emptied, its change time moved since it had a handle; v, hidden with no handle: its change time kept.
  update lite.profiles set handle_changed_at = '2026-11-01 00:00:00+00' where address = b;
  execute empty_hidden using b;
  execute row_q into r using b;
  if r.handle is not null or r.handle_fold is not null or r.avatar_path is not null or not r.hidden
     or r.handle_changed_at <> now() then
    raise exception 'a hidden profile emptied: %', r;
  end if;
  update lite.profiles set hidden = true, handle_changed_at = null where address = v;
  execute empty_hidden using v;
  execute row_q into r using v;
  if r.handle_changed_at is not null or not r.hidden then raise exception 'a hidden profile without a handle: %', r; end if;
  execute 'reset role';

  -- DyorHQ's SQL (docs/API-lite.md §18), as the owner. Hiding works on an account with no row (a deleted profile).
  insert into lite.profiles (address, hidden) values (a, true) on conflict (address) do update set hidden = true, updated_at = now();
  insert into lite.profiles (address, hidden) values (c, true) on conflict (address) do update set hidden = true, updated_at = now();
  if (select count(*) from lite.profiles where address in (a, c) and hidden) <> 2 then raise exception 'hiding'; end if;
  if (select handle from lite.profiles where address = c) <> 'gina' then raise exception 'hiding changed the handle'; end if;
  -- A handle taken off and held for no account: held to its former owner too, and not the last handle it gave up.
  insert into lite.handle_holds (fold, address, until)
  select handle_fold, 'G' || repeat('A', 55), 'infinity' from lite.profiles where address = c and handle_fold is not null
  on conflict (fold) do update set address = excluded.address, until = excluded.until;
  update lite.profiles set handle = null, handle_fold = null, updated_at = now() where address = c;
  execute 'set local role lite_api';
  execute conflict into r using 'GINA', c, 'GINA', c;
  if r.taken or not r.held then raise exception 'a handle taken off is free to its former owner: %', r; end if;
  execute given_up into given_at using 14, c;
  if given_at is not null then raise exception 'the hold for no account counts as the former owner''s'; end if;
  execute given_up into given_at using 14, nobody;
  if given_at is distinct from 'infinity' then raise exception 'the hold for no account: %', given_at; end if;
  execute 'reset role';
  raise notice 'ok: the API''s profile statements answer as the code expects, and DyorHQ''s moderation SQL sticks';
end $$;

rollback;
