-- Uploads checked against their ticket (docs/DESIGN-stellar-parity.md §6.9, §6.15; _shared/media.ts). A ticket names
-- the content type and the most bytes the phone may upload to its path. After the upload, the API checks the stored
-- object against it, when the upload is first used (a launch's metadata) and in the indexer's media job: the stored
-- type is the ticket's, the size is above 0 and at most the ticket's, and the first bytes are that kind of file (never
-- SVG, HTML, XML or JSON). A match is 'verified'. A mismatch is 'rejected' and deleted through the Storage API, and is
-- never used. A ticket whose object never arrived ends 'missing' once its upload URL has expired.
--
-- - lite.media_uploads gains status, actual_bytes (the stored size, once checked), checked_at and deleted_at. Rows
--   from before this migration start 'issued', so the media job checks each of them once.
-- - lite.reserve_media_upload takes three limits more (10 arguments) and answers why it refused a ticket, or null when
--   it recorded it: 'open' when the address already holds p_max_open tickets whose upload URL may still store a file
--   (still 'issued', and issued less than p_open_window_s ago); 'address' past the address's own budget of the UTC day;
--   'bucket' past the bucket's, every address together. The address's budget counts every ticket of the day at what it
--   declared, or stored when that is more. The bucket's counts what each ticket holds or may still hold: a 'missing'
--   ticket nothing, a 'verified' one the bytes stored, a 'rejected' or 'issued' one what it declared or stored,
--   whichever is more. Tickets are reserved one at a time across the bucket.
-- - An 8-argument signature that an earlier version of this file created (it answered true or false) is dropped.
-- - The 6-argument signature stays, answering true or false as a call of the 10-argument one with the default limits
--   (10 open tickets an address over 7500 seconds, 1000 tickets and 2 GiB a day for the bucket), so functions deployed
--   before this migration keep issuing tickets.
-- - lite-media's bucket settings are applied again: public, 25 MiB per object, and only the image types tickets are
--   issued for plus the JSON the API writes (no video while tickets are images only). Migration 03 inserted its
--   settings only when the bucket didn't exist yet.
-- - lite.launches gains a partial index over the listed launches with no image, by URI, for setting a verified picture
--   on the launches made on it.
--
-- Order of release: this migration first, then the functions, which read the new columns and call the 10-argument
-- function (functions from before keep calling the 6-argument one). Every statement can run again:
-- backend/tests/sql/media_verify_test.sql applies this file a second time inside its own transaction. No begin/commit
-- here, and nothing CONCURRENTLY (local-stack.sh applies it in one transaction).

-- ------------------------------------------------------------------------------------------------ the ticket's state

alter table lite.media_uploads add column if not exists status text not null default 'issued';
-- The stored object's size, once it has been checked (null before).
alter table lite.media_uploads add column if not exists actual_bytes bigint;
alter table lite.media_uploads add column if not exists checked_at timestamptz;
-- When a rejected object was deleted through the Storage API.
alter table lite.media_uploads add column if not exists deleted_at timestamptz;

alter table lite.media_uploads drop constraint if exists media_uploads_status_check;
alter table lite.media_uploads add constraint media_uploads_status_check
  check (status in ('issued', 'verified', 'rejected', 'missing'));
alter table lite.media_uploads drop constraint if exists media_uploads_actual_bytes_check;
alter table lite.media_uploads add constraint media_uploads_actual_bytes_check
  check (actual_bytes is null or actual_bytes >= 0);

-- Every address's tickets of one UTC day: the bucket-wide limits below, and any clean-up of old tickets by day.
create index if not exists media_uploads_bucket_day on lite.media_uploads (day);
-- The media job's two queues, in the order it takes them: by state (tickets still to check, rejected objects still to
-- delete), then never checked first and the newest of those first, then checked longest ago.
create index if not exists media_uploads_open on lite.media_uploads (status, checked_at nulls first, created_at desc)
  where status in ('issued', 'rejected');
-- The listed launches that show no image, by URI: a verified picture is set on the launches made on it by an update
-- that finds them by URI (_shared/media.ts showVerified), and the media job's repair walks them for those whose picture
-- is verified, each run on every network (repairLaunchImages), so neither reads every launch.
create index if not exists launches_without_image on lite.launches (uri) where listed and image_url is null;

-- ------------------------------------------------------------------------------------------------ budgets

-- The 8-argument signature of an earlier version of this file, which answered true or false: the 10-argument one below
-- takes its place.
drop function if exists lite.reserve_media_upload(text, text, text, bigint, int, bigint, int, bigint);

-- Records an upload ticket when the address may take one more, and answers null; otherwise answers why not, recording
-- nothing. In this order:
--   'open'     the address already holds p_max_open tickets whose upload URL may still store a file: still 'issued', and
--              issued less than p_open_window_s ago (_shared/media.ts UPLOAD_URL_SPENT_S), whatever their day. A slot
--              comes back when one settles (verified, rejected or missing) or its window passes;
--   'address'  the address's budget of the UTC day: at most p_max_uploads tickets and p_max_bytes bytes, every ticket of
--              the day at what it declared, or stored when that is more, whatever its state, so one address's unused
--              tickets use its own share;
--   'bucket'   the bucket's budget of the UTC day, every address together: at most p_bucket_uploads tickets and
--              p_bucket_bytes bytes, each ticket at what it holds or may still hold. A 'missing' ticket counts nothing
--              (neither a ticket nor bytes): its URL expired with nothing stored. A 'verified' one counts the bytes
--              stored. A 'rejected' one counts what it declared or stored, whichever is more, as does an 'issued' one,
--              whose URL may still store up to what it declared.
create or replace function lite.reserve_media_upload(p_address text, p_path text, p_content_type text, p_bytes bigint,
                                                     p_max_open int, p_open_window_s int,
                                                     p_max_uploads int, p_max_bytes bigint,
                                                     p_bucket_uploads int, p_bucket_bytes bigint)
returns text
language plpgsql
set search_path = lite, pg_temp
as $$
declare
  v_day date := (now() at time zone 'utc')::date;
  v_count int;
  v_bytes bigint;
begin
  -- One ticket at a time across the bucket, so two addresses can't both take the last of the day, and one address's
  -- two requests can't both take its last open slot.
  perform pg_advisory_xact_lock(hashtextextended('lite.media_uploads', 0));
  select count(*) into v_count
    from lite.media_uploads
   where address = p_address and status = 'issued' and created_at > now() - make_interval(secs => p_open_window_s);
  if v_count + 1 > p_max_open then
    return 'open';
  end if;
  select count(*), coalesce(sum(greatest(bytes, coalesce(actual_bytes, 0))), 0) into v_count, v_bytes
    from lite.media_uploads where address = p_address and day = v_day;
  if v_count + 1 > p_max_uploads or v_bytes + p_bytes > p_max_bytes then
    return 'address';
  end if;
  select count(*) filter (where status <> 'missing'),
         coalesce(sum(case status
                        when 'missing' then 0
                        when 'verified' then coalesce(actual_bytes, bytes)
                        else greatest(bytes, coalesce(actual_bytes, 0))
                      end), 0)
    into v_count, v_bytes
    from lite.media_uploads where day = v_day;
  if v_count + 1 > p_bucket_uploads or v_bytes + p_bytes > p_bucket_bytes then
    return 'bucket';
  end if;
  insert into lite.media_uploads (path, address, content_type, bytes, day)
  values (p_path, p_address, p_content_type, p_bytes, v_day);
  return null;
end
$$;

-- Migration 09's signature, for functions deployed before this migration: true when the ticket was recorded, under the
-- same budget per address and the default limits for the rest (_shared/media.ts UPLOADS_OPEN and UPLOAD_URL_SPENT_S,
-- env.ts LITE_MEDIA_UPLOADS_PER_DAY and LITE_MEDIA_BYTES_PER_DAY). Same parameter names, argument types and result as
-- migration 09's, so it replaces that function in place and keeps its grants. Created after the 10-argument function,
-- which its body calls.
create or replace function lite.reserve_media_upload(p_address text, p_path text, p_content_type text, p_bytes bigint,
                                                     p_max_uploads int, p_max_bytes bigint)
returns boolean
language sql
set search_path = lite, pg_temp
as $$
  select lite.reserve_media_upload(p_address, p_path, p_content_type, p_bytes, 10, 7500, p_max_uploads, p_max_bytes,
                                   1000, 2147483648::bigint) is null
$$;

-- ------------------------------------------------------------------------------------------------ the bucket

-- lite-media's settings as migration 03 and config.toml give them, applied again whatever the bucket holds now. Only
-- this bucket: the Pro app's buckets share the project. Skipped where the storage schema doesn't exist (plain
-- Postgres in CI, the local stack).
do $$
begin
  if to_regclass('storage.buckets') is not null then
    update storage.buckets
       set public = true,
           file_size_limit = 26214400,
           allowed_mime_types = array['image/jpeg','image/png','image/webp','image/gif','application/json']
     where id = 'lite-media';
  else
    raise notice 'storage schema not present: lite-media bucket settings skipped';
  end if;
end $$;

-- ------------------------------------------------------------------------------------------------ access

-- Closed to everyone but lite_api, as every lite function is (migrations 4 and 9). Granted explicitly, whichever role
-- applies this file: migration 4's default privileges cover only objects its own role creates. The 6-argument
-- function keeps migration 9's grants; they are repeated here so this file alone leaves both right.
revoke all on function lite.reserve_media_upload(text, text, text, bigint, int, int, int, bigint, int, bigint) from public;
revoke all on function lite.reserve_media_upload(text, text, text, bigint, int, bigint) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function lite.reserve_media_upload(text, text, text, bigint, int, int, int, bigint, int, bigint) from anon';
    execute 'revoke all on function lite.reserve_media_upload(text, text, text, bigint, int, bigint) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function lite.reserve_media_upload(text, text, text, bigint, int, int, int, bigint, int, bigint) from authenticated';
    execute 'revoke all on function lite.reserve_media_upload(text, text, text, bigint, int, bigint) from authenticated';
  end if;
end $$;
grant execute on function lite.reserve_media_upload(text, text, text, bigint, int, int, int, bigint, int, bigint) to lite_api;
grant execute on function lite.reserve_media_upload(text, text, text, bigint, int, bigint) to lite_api;
