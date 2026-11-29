-- Public profiles (docs/DESIGN-stellar-parity.md §6.15, §6.19; docs/API-lite.md §18; supabase/functions/_shared/
-- profiles.ts and handles.ts): an account's unique @handle and its photo, shown in place of its short G… address, and
-- the moderation that public user content needs.
--
-- - lite.profiles, one row per account that set something: its handle (lower case, 3 to 20 of a-z, 0-9 and _, at least
--   one letter or digit), the handle's fold (how it reads: upper case, underscores removed, 0 as O, 1 and L as I, 5 as
--   S, 8 as B; the API's handles.ts handleFold, checked here against the handle), unique among every profile, so two
--   handles that read alike never both exist whatever the API does; its photo's path in lite-media, pinned to the
--   account's own upload folder and to a still picture (uploads/<address>/<uuid>.jpg, .png or .webp); `hidden`, set by
--   DyorHQ with SQL to leave the profile out of every public read (a hidden profile's row is emptied, never deleted,
--   when its owner deletes the profile, so `hidden` outlives it); and when the handle was last set, changed or cleared
--   (one change a day).
-- - lite.handle_holds: a handle given up (changed, cleared, or deleted with the profile) stays held 14 days for the
--   account that gave it up, by its fold, so nobody can take it the moment it is dropped; the latest of an account's
--   holds is also when it last gave a handle up, which starts the day before its next change even once its profile
--   row is deleted.
-- - lite.profile_reports: reports of an account's profile (spam, impersonation, offensive, other) with an optional
--   note; DyorHQ reads them with SQL. At most 20 a UTC day per reporter, which the API counts by reporter and time.
-- - lite.blocks: the accounts each account blocked; a blocked account's profile is left out of the blocker's reads.
--
-- None is a reset table: profiles, holds, reports and blocks are about accounts, which outlive a testnet reset or a new
-- deployment, so none is in lite-indexer/jobs/reset.ts INDEXED_TABLES or v2_events.ts V2_INDEXED_TABLES, and lite_api
-- may truncate none. lite_api gets SELECT, INSERT and UPDATE on each, and DELETE on each since the API deletes from
-- each: an account's profile, its expired holds, the reports it made and its blocks when it deletes its profile; a
-- hold taken back or expired; a block undone. backend/tests/sql/lite_api_privileges_test.sql's lists name them, and
-- backend/tests/unit/lite_api_grants.test.ts keeps those lists in step with the code; backend/tests/sql/
-- profiles_test.sql checks the constraints.
--
-- Purely additive: nothing reads these tables until the functions that ship with it are deployed, so it is applied
-- first, after 20261121000017 to 20261121000021. Applying migration 21 again afterwards takes the DELETE grants below
-- back, so this file is then applied again after it. No begin/commit here: profiles_test.sql applies this file a second
-- time inside its own transaction, which proves every statement can run again.

-- ------------------------------------------------------------------------------------------------ tables

create table if not exists lite.profiles (
  address text primary key check (address ~ '^G[A-Z2-7]{55}$'),
  handle text check (handle ~ '^[a-z0-9_]{3,20}$' and handle ~ '[a-z0-9]'),
  handle_fold text check (handle_fold ~ '^[A-Z0-9]{1,20}$'),
  avatar_path text check (
    avatar_path ~ '^uploads/G[A-Z2-7]{55}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(jpg|png|webp)$'
    and split_part(avatar_path, '/', 2) = address),
  hidden boolean not null default false,
  handle_changed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- The fold is the handle's, worked out as handles.ts does for a-z, 0-9 and _ (in the C collation, so upper() maps
  -- ASCII alone whatever the database's locale), and set exactly when the handle is.
  constraint profiles_fold_is_the_handles check (
    handle_fold is not distinct from translate(upper(replace(handle, '_', '') collate "C"), '01L58', 'OIISB'))
);

-- One account per fold: "alice1", "a_l_i_c_e_i" and "ALICEI" can't all be someone's. The API maps a violation to 409
-- handle_taken. Also the lookup by fold of every handle check.
create unique index if not exists profiles_handle_fold on lite.profiles (handle_fold) where handle_fold is not null;

create table if not exists lite.handle_holds (
  fold text primary key check (fold ~ '^[A-Z0-9]{1,20}$'),
  address text not null check (address ~ '^G[A-Z2-7]{55}$'),
  until timestamptz not null
);
-- An account's holds, by its account: the last handle it gave up (the day between changes), and its expired holds,
-- deleted with its profile.
create index if not exists handle_holds_address on lite.handle_holds (address);

create table if not exists lite.profile_reports (
  id uuid primary key default gen_random_uuid(),
  reporter text not null check (reporter ~ '^G[A-Z2-7]{55}$'),
  reported text not null check (reported ~ '^G[A-Z2-7]{55}$'),
  reason text not null check (reason in ('spam', 'impersonation', 'offensive', 'other')),
  note text check (char_length(note) between 1 and 200),
  created_at timestamptz not null default now(),
  constraint profile_reports_not_self check (reporter <> reported)
);
-- DyorHQ's reading: an account's reports, the latest first.
create index if not exists profile_reports_reported on lite.profile_reports (reported, created_at desc);
-- A reporter's reports of the day (the daily cap), and a deleted profile's reports made.
create index if not exists profile_reports_reporter on lite.profile_reports (reporter, created_at);

create table if not exists lite.blocks (
  blocker text not null check (blocker ~ '^G[A-Z2-7]{55}$'),
  blocked text not null check (blocked ~ '^G[A-Z2-7]{55}$'),
  created_at timestamptz not null default now(),
  primary key (blocker, blocked),
  constraint blocks_not_self check (blocker <> blocked)
);
-- A blocker's list, the latest first (the primary key answers whether one account blocked another, and the count).
create index if not exists blocks_blocker on lite.blocks (blocker, created_at desc);

comment on table lite.profiles is
  'Public profiles: an account''s @handle (unique by its fold) and its photo (a checked upload of its own). hidden = '
  'true leaves the profile out of every public read but the owner''s own (DyorHQ sets it with SQL; the row then '
  'outlives the owner''s deletion of the profile, emptied).';
comment on table lite.handle_holds is
  'Handles given up (changed, cleared or deleted), held by their fold for the account that gave them up until `until` '
  '(14 days).';
comment on table lite.profile_reports is
  'Reports of an account''s profile, for DyorHQ to read: reporter, reported, reason, optional note.';
comment on table lite.blocks is
  'The accounts each account blocked: their profiles are left out of the blocker''s reads.';

-- ------------------------------------------------------------------------------------------------ access

-- Closed to everyone but lite_api, as every lite table is (migrations 4, 12, 17 and 19). Granted explicitly, whichever
-- role applies this file: migration 4's default privileges cover only objects its own role creates, and since
-- migration 21 they give no DELETE. DELETE on each: the API deletes from each (above).
revoke all on lite.profiles, lite.handle_holds, lite.profile_reports, lite.blocks from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on lite.profiles, lite.handle_holds, lite.profile_reports, lite.blocks from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on lite.profiles, lite.handle_holds, lite.profile_reports, lite.blocks from authenticated';
  end if;
end $$;
grant select, insert, update, delete on lite.profiles to lite_api;
grant select, insert, update, delete on lite.handle_holds to lite_api;
grant select, insert, update, delete on lite.profile_reports to lite_api;
grant select, insert, update, delete on lite.blocks to lite_api;

-- RLS and lite_api's one policy, as 20261013000004's loop gives every lite table, on this file's new tables only: no
-- policy for anon or authenticated, so PostgREST shows nothing of them. lite_api has no BYPASSRLS, so without its policy
-- it would see no row either. Every other lite table has them from the migration that made it, and altering it here
-- would take its strongest lock until this file commits, holding up the running API's statements on all of them.
alter table lite.profiles enable row level security;
drop policy if exists lite_api_all on lite.profiles;
create policy lite_api_all on lite.profiles for all to lite_api using (true) with check (true);
alter table lite.handle_holds enable row level security;
drop policy if exists lite_api_all on lite.handle_holds;
create policy lite_api_all on lite.handle_holds for all to lite_api using (true) with check (true);
alter table lite.profile_reports enable row level security;
drop policy if exists lite_api_all on lite.profile_reports;
create policy lite_api_all on lite.profile_reports for all to lite_api using (true) with check (true);
alter table lite.blocks enable row level security;
drop policy if exists lite_api_all on lite.blocks;
create policy lite_api_all on lite.blocks for all to lite_api using (true) with check (true);
