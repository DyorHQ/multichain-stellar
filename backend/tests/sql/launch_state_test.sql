-- A v2 launch's live state (GET /v1/launches/:token/state; docs/DESIGN-stellar-parity.md §6.18): the owner's view looks
-- up when the user's own latest step on the launch settled (lite/index.ts ownSettledAt) and reads the launch-wide reads
-- anew when what the API kept was read before it. The statement is the API's as it sends it
-- (backend/tests/unit/launchpad_v2.test.ts checks that this file runs it), each parameter written as its value, run as
-- lite_api with the grants it holds: the address, the window in seconds (660, lite/index.ts OWN_SETTLED_WINDOW_S: a
-- user's transaction's 600 s of validity and a minute more), the launch. One transaction, rolled back; now() is the
-- transaction's start throughout.
begin;

-- 1. What the lookup answers: the latest updated_at among the address's steps that are no longer pending (success or
--    failed) and whose intent names the launch as the API's settled-step listener reads it (display.generation the
--    number 2, display.token), logged in the last 11 minutes (the window); null when there is none. Another address's
--    step, a pending one, one on another launch, a v1 step (no generation, or one that isn't the number 2), one without
--    an intent and one logged 12 minutes ago, though settled since, don't count.
do $$
declare
  me constant text := 'G' || repeat('M', 55);
  other constant text := 'G' || repeat('N', 55);
  tok constant text := 'C' || repeat('T', 55);
  tok2 constant text := 'C' || repeat('U', 55);
  settled_sql constant text := $q$
    select max(updated_at) as settled_at
      from lite.tx_log
     where address = %L
       and created_at > now() - make_interval(secs => %L)
       and status <> 'pending'
       and (intent -> 'display' -> 'generation') = '2'::jsonb
       and (intent -> 'display' ->> 'token') = %L$q$;
  own constant jsonb := jsonb_build_object('kind', 'launch_v2_claim', 'display', jsonb_build_object('generation', 2, 'token', tok));
  got timestamptz;
  which text;
begin
  execute 'set local role lite_api';
  execute format(settled_sql, me, 660, tok) into got;
  if got is not null then raise exception 'with no steps logged the lookup answers %, expected null', got; end if;

  insert into lite.tx_log (hash, inner_hash, address, kind, intent, status, max_fee, created_at, updated_at) values
    ('pending', 'i-pending', me, 'launch_v2_claim', own, 'pending', 100, now() - interval '40 seconds', now() - interval '10 seconds'),
    ('other-address', 'i-other-address', other, 'launch_v2_claim', own, 'success', 100, now() - interval '40 seconds', now() - interval '9 seconds'),
    ('other-launch', 'i-other-launch', me, 'launch_v2_claim', jsonb_set(own, '{display,token}', to_jsonb(tok2)), 'success', 100,
     now() - interval '40 seconds', now() - interval '8 seconds'),
    ('v1', 'i-v1', me, 'launch_claim', jsonb_build_object('kind', 'launch_claim', 'display', jsonb_build_object('token', tok)), 'success', 100,
     now() - interval '40 seconds', now() - interval '7 seconds'),
    ('generation-text', 'i-generation-text', me, 'launch_v2_claim', jsonb_set(own, '{display,generation}', '"2"'), 'success', 100,
     now() - interval '40 seconds', now() - interval '6 seconds'),
    ('generation-1', 'i-generation-1', me, 'launch_v2_claim', jsonb_set(own, '{display,generation}', '1'), 'failed', 100,
     now() - interval '40 seconds', now() - interval '5 seconds'),
    ('no-intent', 'i-no-intent', me, 'launch_v2_claim', null, 'success', 100, now() - interval '40 seconds', now() - interval '4 seconds'),
    ('logged-12-minutes-ago', 'i-logged-12-minutes-ago', me, 'launch_v2_claim', own, 'success', 100,
     now() - interval '12 minutes', now() - interval '3 seconds');
  execute format(settled_sql, me, 660, tok) into got;
  if got is not null then
    select hash into which from lite.tx_log where updated_at = got;
    raise exception 'step % counts as the user''s own settled step on the launch (%)', which, got;
  end if;

  insert into lite.tx_log (hash, inner_hash, address, kind, intent, status, max_fee, created_at, updated_at) values
    ('own-success', 'i-own-success', me, 'launch_v2_claim', own, 'success', 100, now() - interval '60 seconds', now() - interval '50 seconds');
  execute format(settled_sql, me, 660, tok) into got;
  if got is distinct from now() - interval '50 seconds' then raise exception 'own settled step: %, expected 50 s ago', got; end if;
  insert into lite.tx_log (hash, inner_hash, address, kind, intent, status, max_fee, created_at, updated_at) values
    ('own-failed', 'i-own-failed', me, 'launch_v2_claim', own, 'failed', 100, now() - interval '30 seconds', now() - interval '20 seconds');
  execute format(settled_sql, me, 660, tok) into got;
  if got is distinct from now() - interval '20 seconds' then raise exception 'own failed step, settled later: %, expected 20 s ago', got; end if;

  execute 'reset role';
  raise notice 'ok: the lookup answers the latest of the user''s own settled steps on the launch, logged in the last 11 minutes';
end $$;

-- 2. The lookup runs on every owner's view of a launch's state, so it finds its rows through tx_log_address (address,
--    created_at desc), which narrows the scan by both the address and the 11-minute window, never by reading the whole
--    log or the address's whole history. tx_log_section (address, section, created_at desc) also leads with the
--    address, but with the section unconstrained it narrows the scan by the address alone: the time is then tested
--    against each of the address's entries, though EXPLAIN lists it under the index condition all the same. The planner
--    chooses by statistics (without them it takes either), so the log is first given a history like the hosted one's
--    (the user's steps in five sections over several days, and 20 other accounts' alike) and analyzed; then, with
--    sequential scans off, the plan must scan tx_log_address with both the address and the time in its index condition.
insert into lite.tx_log (hash, inner_hash, address, kind, intent, status, max_fee, created_at, updated_at)
select 'history-' || a || '-' || n, 'i-history-' || a || '-' || n,
       case when a = 0 then 'G' || repeat('M', 55) else 'G' || repeat('N', 54) || chr(64 + a) end,
       kind, case when kind = 'launch_v2_buy' then jsonb_build_object('kind', kind, 'display',
         jsonb_build_object('generation', 2, 'token', 'C' || repeat('T', 55))) end,
       case when n % 7 = 0 then 'failed' else 'success' end, 100,
       now() - n * interval '17 minutes', now() - n * interval '17 minutes' + interval '6 seconds'
  from generate_series(0, 20) a, generate_series(1, 200) n,
       lateral (select (array['payment', 'launch_v2_buy', 'earn_deposit', 'trust', 'moment_collect'])[1 + n % 5] as kind) k;
analyze lite.tx_log;

do $$
declare
  settled_sql constant text := $q$
    select max(updated_at) as settled_at
      from lite.tx_log
     where address = %L
       and created_at > now() - make_interval(secs => %L)
       and status <> 'pending'
       and (intent -> 'display' -> 'generation') = '2'::jsonb
       and (intent -> 'display' ->> 'token') = %L$q$;
  line text;
  plan text := '';
begin
  execute 'set local role lite_api';
  execute 'set local enable_seqscan = off';
  for line in execute 'explain ' || format(settled_sql, 'G' || repeat('M', 55), 660, 'C' || repeat('T', 55)) loop
    plan := plan || line || E'\n';
  end loop;
  if plan !~ ' (using|on) tx_log_address ' or plan !~ 'Index Cond: \(\(address = .*created_at > \(now\(\) - ' then
    raise exception 'the lookup isn''t found by address and time through tx_log_address:%', E'\n' || plan;
  end if;
  execute 'reset role';
  raise notice 'ok: the lookup finds its rows by address and time through tx_log_address';
end $$;

rollback;
