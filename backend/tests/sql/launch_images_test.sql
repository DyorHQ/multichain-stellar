-- A launch's picture, by the two statements the indexer sends for it (docs/DESIGN-stellar-parity.md §6.9), run as
-- lite_api on Postgres with their parameters bound as the functions bind them:
-- - the media job's repair (_shared/media.ts repairLaunchImages) gives each listed launch with no image whose URI is
--   its creator's own verified image upload under the media base that picture, at most its limit a run, and no other
--   launch: not another creator's on the same picture, an unlisted one, one already showing an image, one on a picture
--   rejected, still to check or a video, one on metadata, one with no ticket, nor one whose URI is the same path off
--   the media base;
-- - a launch's event read again (lite-indexer/handlers/launchpad.ts recordLaunch) keeps the image its row shows while
--   the picture's check can't be read (its last parameter true), takes the new image otherwise, none included, and
--   keeps an unlisting.
-- media_verify.test.ts and launch.test.ts answer these statements with stand-ins that copy what they do; this file runs
-- the statements themselves, so a change to either is made here too. One transaction, rolled back.
begin;

do $$
declare
  base constant text := 'https://media.example.test/storage/v1/object/public/lite-media/';
  off_base constant text := 'https://other.example.test/storage/v1/object/public/lite-media/';
  a constant text := 'G' || repeat('A', 55);
  b constant text := 'G' || repeat('B', 55);
  repair constant text := $q$
    update lite.launches l set image_url = l.uri, updated_at = now()
      from (select d.token
              from lite.launches d
              join lite.media_uploads u on u.path = substr(d.uri, $1::int)
             where d.listed and d.image_url is null and starts_with(d.uri, $2)
               and starts_with(u.path, 'uploads/' || d.creator || '/')
               and u.status = 'verified' and u.content_type like 'image/%'
             limit $3) due
     where l.token = due.token and l.listed and l.image_url is null
     returning l.token$q$;
  n int;
begin
  insert into lite.media_uploads (path, address, content_type, bytes, status) values
    (format('uploads/%s/one.png', a), a, 'image/png', 100, 'verified'),
    (format('uploads/%s/two.png', a), a, 'image/png', 100, 'verified'),
    (format('uploads/%s/bad.png', a), a, 'image/png', 100, 'rejected'),
    (format('uploads/%s/soon.png', a), a, 'image/png', 100, 'issued'),
    (format('uploads/%s/clip.mp4', a), a, 'video/mp4', 100, 'verified');
  insert into lite.launches (token, creator, quote, name, symbol, uri, launch_index, supply, phantom, threshold, quote_reserve,
                             token_reserve, created_ledger, listed, image_url)
  select t, c, 'CXLM', t, 'TCAT', u, i, 1, 1, 1, 1, 1, 1, l, img
    from (values
      ('CONE', a, base || format('uploads/%s/one.png', a), 1, true, null::text),
      ('CTWO', a, base || format('uploads/%s/two.png', a), 2, true, null),
      ('CSTRANGER', b, base || format('uploads/%s/one.png', a), 3, true, null),
      ('CUNLISTED', a, base || format('uploads/%s/one.png', a), 4, false, null),
      ('CSHOWN', a, base || format('uploads/%s/one.png', a), 5, true, 'https://media.example.test/shown.png'),
      ('CBAD', a, base || format('uploads/%s/bad.png', a), 6, true, null),
      ('CSOON', a, base || format('uploads/%s/soon.png', a), 7, true, null),
      ('CCLIP', a, base || format('uploads/%s/clip.mp4', a), 8, true, null),
      ('CMETA', a, base || format('launches/%s/0b5c2a1e-4f7d-4c1a-9e2b-6d8f3a7c5e10.json', a), 9, true, null),
      ('CLEGACY', a, base || format('uploads/%s/legacy.png', a), 10, true, null),
      ('COFF', a, off_base || format('uploads/%s/one.png', a), 11, true, null)
    ) v(t, c, u, i, l, img);

  -- At most the limit a run: one, then the other, then nothing more.
  set local role lite_api;
  execute repair using length(base) + 1, base || 'uploads/', 1;
  get diagnostics n = row_count;
  reset role;
  if n <> 1 or (select count(*) from lite.launches where token in ('CONE', 'CTWO') and image_url is not null) <> 1 then
    raise exception 'a repair of at most one set %', n;
  end if;
  set local role lite_api;
  execute repair using length(base) + 1, base || 'uploads/', 1;
  get diagnostics n = row_count;
  if n <> 1 then raise exception 'the second repair of at most one set %', n; end if;
  execute repair using length(base) + 1, base || 'uploads/', 100;
  get diagnostics n = row_count;
  if n <> 0 then raise exception 'a third repair found % more', n; end if;
  reset role;
  if exists (select 1 from lite.launches where token in ('CONE', 'CTWO') and image_url is distinct from uri) then
    raise exception 'a repaired launch shows another image';
  end if;
  if exists (select 1 from lite.launches where token not in ('CONE', 'CTWO', 'CSHOWN') and image_url is not null)
     or (select image_url from lite.launches where token = 'CSHOWN') <> 'https://media.example.test/shown.png' then
    raise exception 'the repair touched a launch it must leave: %',
      (select array_agg(token order by token) from lite.launches where token not in ('CONE', 'CTWO') and image_url is not null);
  end if;
  raise notice 'ok: the repair sets only the listed launches on their creator''s verified picture, at most its limit a run';
end $$;

do $$
declare
  record_launch constant text := $q$
    insert into lite.launches (token, creator, quote, name, symbol, uri, launch_index, supply, phantom, threshold, creator_fee_bps,
                               quote_reserve, token_reserve, created_ledger, created_at, fee_bps, protocol_share_bps, listed,
                               look_alike, image_url, description, links)
    values ($1, 'GCREATOR', 'CXLM', 'Test Cat', 'TCAT', 'https://media.example.test/p.png', 0, 1, 1, 1, 0, 1, 1, 100, now(),
            null, null, $2, false, $3, null, null)
    on conflict (token) do update set listed = lite.launches.listed and excluded.listed, look_alike = excluded.look_alike,
      image_url = case when $4::boolean then lite.launches.image_url else excluded.image_url end,
      description = excluded.description, links = excluded.links,
      fee_bps = coalesce(lite.launches.fee_bps, excluded.fee_bps),
      protocol_share_bps = coalesce(lite.launches.protocol_share_bps, excluded.protocol_share_bps)$q$;
  shown constant text := 'https://media.example.test/p.png';
  img text;
  is_listed boolean;
begin
  set local role lite_api;
  execute record_launch using 'CREPLAY', true, shown, false;
  -- Read again while the check can't be read: no image read, the shown one kept.
  execute record_launch using 'CREPLAY', true, null::text, true;
  select image_url into img from lite.launches where token = 'CREPLAY';
  if img is distinct from shown then raise exception 'a replay with the check unknown took the image to %', img; end if;
  -- Read again with an answer: the answer's image, a new one or none.
  execute record_launch using 'CREPLAY', true, 'https://media.example.test/q.png', false;
  select image_url into img from lite.launches where token = 'CREPLAY';
  if img is distinct from 'https://media.example.test/q.png' then raise exception 'a replay with an answer kept %', img; end if;
  execute record_launch using 'CREPLAY', true, null::text, false;
  select image_url into img from lite.launches where token = 'CREPLAY';
  if img is not null then raise exception 'a replay answering no image kept %', img; end if;
  -- An unlisting stays, whatever a later read says.
  execute record_launch using 'CREPLAY', false, shown, false;
  execute record_launch using 'CREPLAY', true, shown, true;
  select l.listed into is_listed from lite.launches l where l.token = 'CREPLAY';
  if is_listed then raise exception 'a replay listed an unlisted launch again'; end if;
  reset role;
  raise notice 'ok: a launch read again keeps its image while the check can''t be read, and takes the answer otherwise';
end $$;

rollback;
