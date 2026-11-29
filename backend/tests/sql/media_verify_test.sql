-- Uploads checked against their ticket (migration 20261121000018; docs/DESIGN-stellar-parity.md §6.9, §6.15): the
-- migration applies twice, drops the 8-argument signature an earlier version of it created, puts lite-media's bucket
-- settings back (only that bucket; on a stand-in storage.buckets, since CI's plain Postgres has none), and indexes the
-- listed launches with no image by URI; anon and authenticated can't call the 10-argument lite.reserve_media_upload,
-- lite_api can (by the file's own grants); a ticket's state is one of four and starts 'issued'; the address's budget
-- counts every ticket of its day at what it declared, or stored when that is more, whatever became of it; the
-- bucket-wide limits of tickets and bytes per UTC day hold over every address, record nothing past them, and count each
-- ticket at what it holds or may still hold (a missing one nothing, a verified one its stored bytes, a rejected or
-- issued one the larger of declared and stored); an address holds at most its open cap of tickets whose URL may still
-- store a file, and gets a slot back when one settles or its window passes; the limits are checked open, then address,
-- then bucket; yesterday's tickets don't count toward today's budgets; each refusal names its reason and records
-- nothing; and migration 09's 6-argument signature still answers true or false under the default limits. One
-- transaction, rolled back.
begin;

-- 0. A stand-in storage.buckets (created here, rolled back with the rest) whose lite-media has drifted: private, 50 MiB,
--    and SVG and HTML allowed. Another bucket holds the same. The 8-argument signature an earlier version of the
--    migration created is there too, and lite_api has lost execute on both signatures the file grants it (as on a
--    database where another role applied the file, so migration 04's default privileges never covered them). Then the
--    migration runs again on a database that already has it.
do $$
begin
  if to_regclass('storage.buckets') is null then
    create schema if not exists storage;
    create table storage.buckets (
      id text primary key,
      name text not null,
      public boolean not null default false,
      file_size_limit bigint,
      allowed_mime_types text[]
    );
  end if;
  insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('lite-media', 'lite-media', false, 52428800, array['image/jpeg', 'image/svg+xml', 'text/html']),
         ('avatars', 'avatars', false, 52428800, array['image/svg+xml', 'text/html'])
  on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit,
                                 allowed_mime_types = excluded.allowed_mime_types;
  create or replace function lite.reserve_media_upload(p_address text, p_path text, p_content_type text, p_bytes bigint,
                                                       p_max_uploads int, p_max_bytes bigint,
                                                       p_bucket_uploads int, p_bucket_bytes bigint)
  returns boolean language sql as 'select true';
  grant execute on function lite.reserve_media_upload(text, text, text, bigint, int, bigint, int, bigint) to lite_api;
  revoke execute on function lite.reserve_media_upload(text, text, text, bigint, int, int, int, bigint, int, bigint) from lite_api;
  revoke execute on function lite.reserve_media_upload(text, text, text, bigint, int, bigint) from lite_api;
  if has_function_privilege('lite_api', 'lite.reserve_media_upload(text, text, text, bigint, int, int, int, bigint, int, bigint)', 'execute')
     or has_function_privilege('lite_api', 'lite.reserve_media_upload(text, text, text, bigint, int, bigint)', 'execute') then
    raise exception 'lite_api kept execute on lite.reserve_media_upload before the file runs again';
  end if;
end $$;
set local client_min_messages = warning;
\ir ../../supabase/migrations/20261121000018_lite_media_verify.sql
reset client_min_messages;

do $$
begin
  if (select (public, file_size_limit, allowed_mime_types) from storage.buckets where id = 'lite-media')
     is distinct from (true, 26214400::bigint,
                       array['image/jpeg','image/png','image/webp','image/gif','application/json']) then
    raise exception 'lite-media''s settings were not put back: %', (select row(public, file_size_limit, allowed_mime_types) from storage.buckets where id = 'lite-media');
  end if;
  if (select (public, file_size_limit, allowed_mime_types) from storage.buckets where id = 'avatars')
     is distinct from (false, 52428800::bigint, array['image/svg+xml', 'text/html']) then
    raise exception 'another bucket''s settings were changed';
  end if;
  if to_regclass('lite.media_uploads_bucket_day') is null or to_regclass('lite.media_uploads_open') is null then
    raise exception 'an index is missing';
  end if;
  if coalesce(pg_get_indexdef(to_regclass('lite.launches_without_image')), '')
     not like '%ON lite.launches USING btree (uri) WHERE (listed AND (image_url IS NULL))' then
    raise exception 'the listed launches with no image have no index by URI: %', pg_get_indexdef(to_regclass('lite.launches_without_image'));
  end if;
  if to_regprocedure('lite.reserve_media_upload(text,text,text,bigint,int,bigint,int,bigint)') is not null then
    raise exception 'the 8-argument lite.reserve_media_upload is still there';
  end if;
  if pg_get_function_result('lite.reserve_media_upload(text,text,text,bigint,int,int,int,bigint,int,bigint)'::regprocedure) <> 'text'
     or pg_get_function_result('lite.reserve_media_upload(text,text,text,bigint,int,bigint)'::regprocedure) <> 'boolean' then
    raise exception 'lite.reserve_media_upload answers the wrong types';
  end if;
  raise notice 'ok: the migration applies again, drops the 8-argument signature, and puts lite-media alone back';
end $$;

-- 1. Access: anon and authenticated can't call the 10-argument function, nor can PUBLIC; lite_api can call both again,
--    by the grants the file makes itself.
do $$
declare r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    begin
      execute format('set local role %I', r);
      perform lite.reserve_media_upload('GAAA', 'uploads/x', 'image/png', 1::bigint, 5, 7500, 50, 1000::bigint, 1000, 1000::bigint);
      raise exception '% could call the 10-argument lite.reserve_media_upload', r;
    exception when insufficient_privilege then null;
    end;
    execute 'reset role';
  end loop;
  if has_function_privilege('public', 'lite.reserve_media_upload(text, text, text, bigint, int, int, int, bigint, int, bigint)', 'execute')
     or has_function_privilege('public', 'lite.reserve_media_upload(text, text, text, bigint, int, bigint)', 'execute') then
    raise exception 'PUBLIC can execute lite.reserve_media_upload';
  end if;
  if not has_function_privilege('lite_api', 'lite.reserve_media_upload(text, text, text, bigint, int, int, int, bigint, int, bigint)', 'execute')
     or not has_function_privilege('lite_api', 'lite.reserve_media_upload(text, text, text, bigint, int, bigint)', 'execute') then
    raise exception 'lite_api cannot call lite.reserve_media_upload';
  end if;
  raise notice 'ok: only lite_api calls lite.reserve_media_upload';
end $$;

-- 2. A ticket's state: one of issued, verified, rejected or missing, 'issued' when recorded; a stored size is never
--    negative.
do $$
declare g text := 'GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH';
begin
  begin
    insert into lite.media_uploads (path, address, content_type, bytes, status) values ('uploads/state-a', g, 'image/png', 1, 'bogus');
    raise exception 'a ticket in an unknown state was stored';
  exception when check_violation then null;
  end;
  begin
    insert into lite.media_uploads (path, address, content_type, bytes, actual_bytes) values ('uploads/state-b', g, 'image/png', 1, -1);
    raise exception 'a negative stored size was stored';
  exception when check_violation then null;
  end;
  insert into lite.media_uploads (path, address, content_type, bytes) values ('uploads/state-c', g, 'image/png', 1);
  if (select (status, actual_bytes, checked_at, deleted_at) from lite.media_uploads where path = 'uploads/state-c')
     is distinct from ('issued'::text, null::bigint, null::timestamptz, null::timestamptz) then
    raise exception 'a new ticket is not issued and unchecked';
  end if;
  delete from lite.media_uploads;
  raise notice 'ok: a ticket''s state';
end $$;

-- 3. The address's budget, as lite_api runs it, counts every ticket of its day at what it declared, or stored when
--    that is more, whatever became of it: eight rejected uploads that declared 1 byte and stored 25 MiB each fill A's
--    200 MiB, while B's eight 1-byte tickets with nothing stored leave room; eight missing tickets that declared 25 MiB
--    each fill C's 200 MiB, and fifty missing tickets fill its count, though the bucket counts none of them. (The
--    tickets were issued 3 hours ago, so none is open.)
set local role lite_api;
do $$
declare
  a text := 'GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH';
  b text := 'GDFIMZHHSBGAIJUCBALCYGEO2GQKDVWJW4C3LFFLLINXU23OPVEXRITR';
  c text := 'GBDWDUE33LK4FO4EPLRXQBEXN6HH2NUXW7XHTNV52OHWOCZBP274RAHC';
  mb bigint := 1024 * 1024;
  r text;
begin
  insert into lite.media_uploads (path, address, content_type, bytes, actual_bytes, status, created_at)
  select format('uploads/%s/r-%s.png', a, i), a, 'image/png', 1, 25 * mb, 'rejected', now() - interval '3 hours' from generate_series(1, 8) i;
  insert into lite.media_uploads (path, address, content_type, bytes, created_at)
  select format('uploads/%s/i-%s.png', b, i), b, 'image/png', 1, now() - interval '3 hours' from generate_series(1, 8) i;
  r := lite.reserve_media_upload(a, format('uploads/%s/9.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is distinct from 'address' then
    raise exception 'a ticket past the stored bytes was answered %, not address', r;
  end if;
  r := lite.reserve_media_upload(b, format('uploads/%s/9.png', b), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is not null then
    raise exception 'a ticket within the budget was refused: %', r;
  end if;
  -- Missing tickets use the address's own share all day: their bytes, and their count.
  insert into lite.media_uploads (path, address, content_type, bytes, status, created_at)
  select format('uploads/%s/m-%s.png', c, i), c, 'image/png', 25 * mb, 'missing', now() - interval '3 hours' from generate_series(1, 8) i;
  r := lite.reserve_media_upload(c, format('uploads/%s/9.png', c), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is distinct from 'address' then
    raise exception 'missing tickets'' declared bytes left the address room: %', r;
  end if;
  delete from lite.media_uploads where address = c;
  insert into lite.media_uploads (path, address, content_type, bytes, status, created_at)
  select format('uploads/%s/m-%s.png', c, i), c, 'image/png', 1, 'missing', now() - interval '3 hours' from generate_series(1, 50) i;
  r := lite.reserve_media_upload(c, format('uploads/%s/51.png', c), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is distinct from 'address' then
    raise exception 'fifty missing tickets left the address room for a 51st: %', r;
  end if;
  if exists (select 1 from lite.media_uploads where path in (format('uploads/%s/9.png', a), format('uploads/%s/9.png', c),
                                                              format('uploads/%s/51.png', c))) then
    raise exception 'a refused ticket was recorded';
  end if;
  -- A stored size below what was declared counts the declared bytes.
  delete from lite.media_uploads;
  insert into lite.media_uploads (path, address, content_type, bytes, actual_bytes, status)
  select format('uploads/%s/v-%s.png', a, i), a, 'image/png', 25 * mb, 1, 'verified' from generate_series(1, 8) i;
  r := lite.reserve_media_upload(a, format('uploads/%s/10.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is distinct from 'address' then
    raise exception 'a ticket past the declared bytes was answered %, not address', r;
  end if;
  delete from lite.media_uploads;
  raise notice 'ok: the address''s budget counts every ticket of its day';
end $$;

-- 4. The bucket's tickets per UTC day, every address together: with room for 3, three addresses get one each, and the
--    fourth is refused and recorded nowhere. Yesterday's tickets don't count.
do $$
declare
  g text[] := array['GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH', 'GDFIMZHHSBGAIJUCBALCYGEO2GQKDVWJW4C3LFFLLINXU23OPVEXRITR',
                    'GBDWDUE33LK4FO4EPLRXQBEXN6HH2NUXW7XHTNV52OHWOCZBP274RAHC', 'GDABJYDYBMINC3AFSTMUB3LN2E3TCENU6UCCQ6IJLF55V76A7DZJOXHG'];
  mb bigint := 1024 * 1024;
  r text;
begin
  insert into lite.media_uploads (path, address, content_type, bytes, day, created_at)
  select format('uploads/%s/old-%s.png', g[1], i), g[1], 'image/png', 1, (now() at time zone 'utc')::date - 1, now() - interval '1 day'
    from generate_series(1, 5) i;
  for i in 1..3 loop
    r := lite.reserve_media_upload(g[i], format('uploads/%s/1.png', g[i]), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 3, 10240 * mb);
    if r is not null then
      raise exception 'the bucket''s ticket % of 3 was refused: %', i, r;
    end if;
  end loop;
  r := lite.reserve_media_upload(g[4], format('uploads/%s/1.png', g[4]), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 3, 10240 * mb);
  if r is distinct from 'bucket' then
    raise exception 'a ticket past the bucket''s count was answered %, not bucket', r;
  end if;
  if exists (select 1 from lite.media_uploads where address = g[4]) then
    raise exception 'a refused ticket was recorded';
  end if;
  delete from lite.media_uploads;
  raise notice 'ok: the bucket''s tickets per day';
end $$;

-- 5. The bucket's bytes per UTC day, every address together: of 10 MiB, 4 and 4 MiB fit and a third 4 MiB doesn't; a
--    ticket that declared 1 byte and stored 9 MiB uses 9 MiB of it. Yesterday's tickets don't count.
do $$
declare
  a text := 'GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH';
  b text := 'GDFIMZHHSBGAIJUCBALCYGEO2GQKDVWJW4C3LFFLLINXU23OPVEXRITR';
  c text := 'GBDWDUE33LK4FO4EPLRXQBEXN6HH2NUXW7XHTNV52OHWOCZBP274RAHC';
  mb bigint := 1024 * 1024;
begin
  insert into lite.media_uploads (path, address, content_type, bytes, day, created_at)
  values (format('uploads/%s/old.png', c), c, 'image/png', 25 * mb, (now() at time zone 'utc')::date - 1, now() - interval '1 day');
  if lite.reserve_media_upload(a, format('uploads/%s/1.png', a), 'image/png', 4 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb) is not null
     or lite.reserve_media_upload(b, format('uploads/%s/1.png', b), 'image/png', 4 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb) is not null then
    raise exception '8 MiB of the bucket''s 10 MiB were refused';
  end if;
  if lite.reserve_media_upload(c, format('uploads/%s/1.png', c), 'image/png', 4 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb) is distinct from 'bucket' then
    raise exception 'a ticket past the bucket''s bytes was not refused for the bucket';
  end if;
  if lite.reserve_media_upload(c, format('uploads/%s/2.png', c), 'image/png', 2 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb) is not null then
    raise exception 'the bucket''s last 2 MiB were refused';
  end if;
  delete from lite.media_uploads;
  insert into lite.media_uploads (path, address, content_type, bytes, actual_bytes, status)
  values (format('uploads/%s/big.png', a), a, 'image/png', 1, 9 * mb, 'rejected');
  if lite.reserve_media_upload(b, format('uploads/%s/3.png', b), 'image/png', 2 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb) is distinct from 'bucket' then
    raise exception 'the bucket counted the declared byte, not the 9 MiB stored';
  end if;
  if lite.reserve_media_upload(b, format('uploads/%s/4.png', b), 'image/png', 1 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb) is not null then
    raise exception 'the bucket''s last 1 MiB was refused';
  end if;
  delete from lite.media_uploads;
  raise notice 'ok: the bucket''s bytes per day';
end $$;

-- 6. The bucket counts what each ticket of the day holds or may still hold, as X's tickets (issued 3 hours ago) leave
--    room for A's: a missing ticket counts neither a ticket nor bytes; a verified one its stored bytes; a rejected one
--    the larger of declared and stored; an issued one what it declared, or stored when that is more; and every ticket
--    but a missing one counts as one of the bucket's tickets.
do $$
declare
  a text := 'GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH';
  x text := 'GDABJYDYBMINC3AFSTMUB3LN2E3TCENU6UCCQ6IJLF55V76A7DZJOXHG';
  mb bigint := 1024 * 1024;
  r text;
begin
  -- Missing: three tickets that declared 25 MiB each take none of a bucket of 3 tickets, nor any of its 10 MiB.
  insert into lite.media_uploads (path, address, content_type, bytes, status, created_at)
  select format('uploads/%s/m-%s.png', x, i), x, 'image/png', 25 * mb, 'missing', now() - interval '3 hours' from generate_series(1, 3) i;
  r := lite.reserve_media_upload(a, format('uploads/%s/1.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 3, 10240 * mb);
  if r is not null then
    raise exception 'missing tickets took the bucket''s count: %', r;
  end if;
  delete from lite.media_uploads where address = a;
  r := lite.reserve_media_upload(a, format('uploads/%s/2.png', a), 'image/png', 10 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb);
  if r is not null then
    raise exception 'missing tickets took the bucket''s bytes: %', r;
  end if;
  delete from lite.media_uploads;

  -- Verified: one that declared 25 MiB and stored 6 MiB uses 6 of the bucket's 10 MiB, so 4 MiB fit and no byte more.
  insert into lite.media_uploads (path, address, content_type, bytes, actual_bytes, status, created_at)
  values (format('uploads/%s/v.png', x), x, 'image/png', 25 * mb, 6 * mb, 'verified', now() - interval '3 hours');
  r := lite.reserve_media_upload(a, format('uploads/%s/3.png', a), 'image/png', 4 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb);
  if r is not null then
    raise exception 'a verified ticket counted more than its stored bytes: %', r;
  end if;
  r := lite.reserve_media_upload(a, format('uploads/%s/4.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10 * mb);
  if r is distinct from 'bucket' then
    raise exception 'a verified ticket counted less than its stored bytes: %', r;
  end if;
  delete from lite.media_uploads;

  -- Rejected: the larger of declared and stored, either way round.
  insert into lite.media_uploads (path, address, content_type, bytes, actual_bytes, status, created_at)
  values (format('uploads/%s/r.png', x), x, 'image/png', 9 * mb, 1, 'rejected', now() - interval '3 hours');
  r := lite.reserve_media_upload(a, format('uploads/%s/5.png', a), 'image/png', 2 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb);
  if r is distinct from 'bucket' then
    raise exception 'a rejected ticket counted its stored byte, not the 9 MiB declared: %', r;
  end if;
  r := lite.reserve_media_upload(a, format('uploads/%s/6.png', a), 'image/png', 1 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb);
  if r is not null then
    raise exception 'a rejected ticket counted more than the 9 MiB declared: %', r;
  end if;
  delete from lite.media_uploads;
  insert into lite.media_uploads (path, address, content_type, bytes, actual_bytes, status, created_at)
  values (format('uploads/%s/r.png', x), x, 'image/png', 1, 9 * mb, 'rejected', now() - interval '3 hours');
  r := lite.reserve_media_upload(a, format('uploads/%s/7.png', a), 'image/png', 2 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb);
  if r is distinct from 'bucket' then
    raise exception 'a rejected ticket counted its declared byte, not the 9 MiB stored: %', r;
  end if;
  delete from lite.media_uploads;

  -- Issued: what it declared, since its URL may still store that much; or what was stored, when that is more.
  insert into lite.media_uploads (path, address, content_type, bytes, created_at)
  values (format('uploads/%s/i.png', x), x, 'image/png', 9 * mb, now() - interval '3 hours');
  r := lite.reserve_media_upload(a, format('uploads/%s/8.png', a), 'image/png', 2 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb);
  if r is distinct from 'bucket' then
    raise exception 'an issued ticket counted less than it declared: %', r;
  end if;
  r := lite.reserve_media_upload(a, format('uploads/%s/9.png', a), 'image/png', 1 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb);
  if r is not null then
    raise exception 'an issued ticket counted more than it declared: %', r;
  end if;
  delete from lite.media_uploads;
  insert into lite.media_uploads (path, address, content_type, bytes, actual_bytes, created_at)
  values (format('uploads/%s/i.png', x), x, 'image/png', 1, 9 * mb, now() - interval '3 hours');
  r := lite.reserve_media_upload(a, format('uploads/%s/10.png', a), 'image/png', 2 * mb, 5, 7500, 50, 200 * mb, 1000, 10 * mb);
  if r is distinct from 'bucket' then
    raise exception 'an issued ticket counted its declared byte, not the 9 MiB stored: %', r;
  end if;
  delete from lite.media_uploads;

  -- The count: one ticket in each state takes 3 of the bucket's tickets, the missing one none.
  insert into lite.media_uploads (path, address, content_type, bytes, actual_bytes, status, created_at)
  values (format('uploads/%s/c-i.png', x), x, 'image/png', 1, null, 'issued', now() - interval '3 hours'),
         (format('uploads/%s/c-v.png', x), x, 'image/png', 1, 1, 'verified', now() - interval '3 hours'),
         (format('uploads/%s/c-r.png', x), x, 'image/png', 1, 1, 'rejected', now() - interval '3 hours'),
         (format('uploads/%s/c-m.png', x), x, 'image/png', 1, null, 'missing', now() - interval '3 hours');
  r := lite.reserve_media_upload(a, format('uploads/%s/11.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 3, 10240 * mb);
  if r is distinct from 'bucket' then
    raise exception 'issued, verified and rejected tickets left room in a bucket of 3: %', r;
  end if;
  r := lite.reserve_media_upload(a, format('uploads/%s/12.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 4, 10240 * mb);
  if r is not null then
    raise exception 'a bucket of 4 refused a fourth ticket: %', r;
  end if;
  delete from lite.media_uploads;
  raise notice 'ok: the bucket counts what each ticket holds or may still hold';
end $$;

-- 7. An address holds at most its open cap of tickets whose URL may still store a file (still issued, issued less than
--    the window ago), whatever their day: a sixth is refused and recorded nowhere, another address's tickets don't
--    count, and a slot comes back when a ticket settles (verified, rejected or missing) or its window passes. The cap
--    and the window are the function's arguments. The open cap is checked first, then the address's day, then the
--    bucket's.
do $$
declare
  a text := 'GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH';
  b text := 'GDFIMZHHSBGAIJUCBALCYGEO2GQKDVWJW4C3LFFLLINXU23OPVEXRITR';
  mb bigint := 1024 * 1024;
  r text;
begin
  -- Five tickets issued over the last 80 minutes, nothing stored or checked yet.
  insert into lite.media_uploads (path, address, content_type, bytes, created_at)
  select format('uploads/%s/o-%s.png', a, i), a, 'image/png', 1, now() - make_interval(mins => 20 * (i - 1)) from generate_series(1, 5) i;
  r := lite.reserve_media_upload(a, format('uploads/%s/n-0.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is distinct from 'open' then
    raise exception 'a sixth open ticket was answered %, not open', r;
  end if;
  if (select count(*) from lite.media_uploads where address = a) <> 5 then
    raise exception 'a refused ticket was recorded';
  end if;
  r := lite.reserve_media_upload(b, format('uploads/%s/n-0.png', b), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is not null then
    raise exception 'another address''s open tickets refused B: %', r;
  end if;
  -- Each way a ticket settles gives its slot back, and the next ticket takes it.
  update lite.media_uploads set status = 'verified', actual_bytes = 1, checked_at = now() where path = format('uploads/%s/o-1.png', a);
  r := lite.reserve_media_upload(a, format('uploads/%s/n-1.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is not null then
    raise exception 'a verified ticket kept its slot: %', r;
  end if;
  update lite.media_uploads set status = 'rejected', actual_bytes = 1, checked_at = now() where path = format('uploads/%s/o-2.png', a);
  r := lite.reserve_media_upload(a, format('uploads/%s/n-2.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is not null then
    raise exception 'a rejected ticket kept its slot: %', r;
  end if;
  update lite.media_uploads set status = 'missing', checked_at = now() where path = format('uploads/%s/o-3.png', a);
  r := lite.reserve_media_upload(a, format('uploads/%s/n-3.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is not null then
    raise exception 'a missing ticket kept its slot: %', r;
  end if;
  r := lite.reserve_media_upload(a, format('uploads/%s/n-4.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is distinct from 'open' then
    raise exception 'the slots given back were taken twice: %', r;
  end if;
  -- The window: a ticket issued 7499 seconds ago is still open, one issued 7500 seconds ago no longer.
  update lite.media_uploads set created_at = now() - interval '7499 seconds' where path = format('uploads/%s/o-4.png', a);
  r := lite.reserve_media_upload(a, format('uploads/%s/n-5.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is distinct from 'open' then
    raise exception 'a ticket inside its window gave its slot back: %', r;
  end if;
  update lite.media_uploads set created_at = now() - interval '7500 seconds' where path = format('uploads/%s/o-4.png', a);
  r := lite.reserve_media_upload(a, format('uploads/%s/n-6.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is not null then
    raise exception 'a ticket past its window kept its slot: %', r;
  end if;
  if (select count(*) from lite.media_uploads where address = a and path in (format('uploads/%s/n-4.png', a), format('uploads/%s/n-5.png', a))) <> 0 then
    raise exception 'a refused ticket was recorded';
  end if;
  delete from lite.media_uploads;

  -- Whatever their day: five tickets issued an hour ago on yesterday's budget still hold every slot today.
  insert into lite.media_uploads (path, address, content_type, bytes, day, created_at)
  select format('uploads/%s/y-%s.png', a, i), a, 'image/png', 1, (now() at time zone 'utc')::date - 1, now() - interval '1 hour'
    from generate_series(1, 5) i;
  r := lite.reserve_media_upload(a, format('uploads/%s/t-1.png', a), 'image/png', 1::bigint, 5, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is distinct from 'open' then
    raise exception 'open tickets of yesterday''s budget gave their slots back: %', r;
  end if;
  -- The cap and the window as given: a cap of 6 leaves a slot, as does a window of 50 minutes.
  r := lite.reserve_media_upload(a, format('uploads/%s/t-2.png', a), 'image/png', 1::bigint, 6, 7500, 50, 200 * mb, 1000, 10240 * mb);
  if r is not null then
    raise exception 'a cap of 6 refused a sixth ticket: %', r;
  end if;
  delete from lite.media_uploads where path = format('uploads/%s/t-2.png', a);
  r := lite.reserve_media_upload(a, format('uploads/%s/t-3.png', a), 'image/png', 1::bigint, 5, 3000, 50, 200 * mb, 1000, 10240 * mb);
  if r is not null then
    raise exception 'tickets an hour old held slots in a window of 50 minutes: %', r;
  end if;
  delete from lite.media_uploads;

  -- The order the limits are checked in, open, then address, then bucket: with A's five open tickets of today the only
  -- tickets of the day, an open cap of 5, a daily count of 5 and a bucket of 5 all refuse a sixth, and the answer is
  -- 'open'; with room for a sixth open ticket, 'address'; with room in the address's day too, 'bucket'. The same with
  -- bytes: 5 MiB open in all, a daily 5 MiB and a bucket of 5 MiB.
  insert into lite.media_uploads (path, address, content_type, bytes, created_at)
  select format('uploads/%s/q-%s.png', a, i), a, 'image/png', 1 * mb, now() - interval '1 minute' from generate_series(1, 5) i;
  r := lite.reserve_media_upload(a, format('uploads/%s/q-6.png', a), 'image/png', 1::bigint, 5, 7500, 5, 200 * mb, 5, 10240 * mb);
  if r is distinct from 'open' then
    raise exception 'past its open cap, its day''s count and the bucket''s, a ticket was answered %, not open', r;
  end if;
  r := lite.reserve_media_upload(a, format('uploads/%s/q-6.png', a), 'image/png', 1::bigint, 6, 7500, 5, 200 * mb, 5, 10240 * mb);
  if r is distinct from 'address' then
    raise exception 'past its day''s count and the bucket''s, a ticket was answered %, not address', r;
  end if;
  r := lite.reserve_media_upload(a, format('uploads/%s/q-6.png', a), 'image/png', 1::bigint, 6, 7500, 50, 200 * mb, 5, 10240 * mb);
  if r is distinct from 'bucket' then
    raise exception 'past the bucket''s count alone, a ticket was answered %, not bucket', r;
  end if;
  r := lite.reserve_media_upload(a, format('uploads/%s/q-6.png', a), 'image/png', 1::bigint, 5, 7500, 50, 5 * mb, 1000, 5 * mb);
  if r is distinct from 'open' then
    raise exception 'past its open cap, its day''s bytes and the bucket''s, a ticket was answered %, not open', r;
  end if;
  r := lite.reserve_media_upload(a, format('uploads/%s/q-6.png', a), 'image/png', 1::bigint, 6, 7500, 50, 5 * mb, 1000, 5 * mb);
  if r is distinct from 'address' then
    raise exception 'past its day''s bytes and the bucket''s, a ticket was answered %, not address', r;
  end if;
  if exists (select 1 from lite.media_uploads where path = format('uploads/%s/q-6.png', a)) then
    raise exception 'a refused ticket was recorded';
  end if;
  delete from lite.media_uploads;
  raise notice 'ok: an address''s open tickets, and the order the limits are checked in';
end $$;

-- 8. Migration 09's 6-argument signature still answers true or false, under the default limits: 10 open tickets an
--    address over 7500 seconds, and the bucket's 1000 tickets and 2 GiB a day.
do $$
declare
  a text := 'GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH';
  b text := 'GDFIMZHHSBGAIJUCBALCYGEO2GQKDVWJW4C3LFFLLINXU23OPVEXRITR';
  mb bigint := 1024 * 1024;
begin
  if not lite.reserve_media_upload(b, format('uploads/%s/first.png', b), 'image/png', 1, 50, 200 * mb) then
    raise exception 'the 6-argument signature refused a ticket';
  end if;
  if (select status from lite.media_uploads where path = format('uploads/%s/first.png', b)) <> 'issued' then
    raise exception 'the 6-argument signature recorded no issued ticket';
  end if;
  delete from lite.media_uploads;
  insert into lite.media_uploads (path, address, content_type, bytes, created_at)
  select format('uploads/%s/o-%s.png', b, i), b, 'image/png', 1, now() - interval '7499 seconds' from generate_series(1, 9) i;
  if not lite.reserve_media_upload(b, format('uploads/%s/tenth.png', b), 'image/png', 1, 50, 200 * mb) then
    raise exception 'the 6-argument signature refused a tenth open ticket';
  end if;
  if lite.reserve_media_upload(b, format('uploads/%s/eleventh.png', b), 'image/png', 1, 50, 200 * mb) then
    raise exception 'the 6-argument signature issued an eleventh open ticket';
  end if;
  update lite.media_uploads set created_at = now() - interval '7500 seconds' where address = b;
  if not lite.reserve_media_upload(b, format('uploads/%s/after.png', b), 'image/png', 1, 50, 200 * mb) then
    raise exception 'the 6-argument signature kept tickets open past 7500 seconds';
  end if;
  delete from lite.media_uploads;
  insert into lite.media_uploads (path, address, content_type, bytes)
  select format('uploads/%s/%s.png', a, i), a, 'image/png', 1 from generate_series(1, 1000) i;
  if lite.reserve_media_upload(b, format('uploads/%s/1001.png', b), 'image/png', 1, 50, 200 * mb) then
    raise exception 'the 6-argument signature issued the bucket''s 1001st ticket of the day';
  end if;
  delete from lite.media_uploads;
  insert into lite.media_uploads (path, address, content_type, bytes, actual_bytes, status)
  values (format('uploads/%s/huge.png', a), a, 'image/png', 1, 2048 * mb, 'rejected');
  if lite.reserve_media_upload(b, format('uploads/%s/past.png', b), 'image/png', 1, 50, 200 * mb) then
    raise exception 'the 6-argument signature issued a ticket past the bucket''s 2 GiB';
  end if;
  delete from lite.media_uploads;
  raise notice 'ok: the 6-argument signature, under the default limits';
end $$;
reset role;

rollback;
