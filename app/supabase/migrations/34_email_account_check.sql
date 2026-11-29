-- 34_email_account_check — before Continue with email sends a one-time code, the Stellar app asks whether the address
-- already has an older email-and-password account, so it can point the person to that account instead of quietly
-- making a new, empty one (the owner's decision, 2026-11-22). The email-account-check Edge Function asks this database
-- through email_account_known(), executable by the service role only.
--
-- What is matched: public.email_accounts keeps the plain email (migration 15; trim + lowercase, written only by
-- email-rebind). The app never sends the address: it sends e = SHA256("dyorhq/email-pepper/v1/email:" + normalized
-- email), the hash email-pepper already receives, and the database compares it with the same hash of each stored email
-- through an index on that expression. No new copy of anyone's email is stored.
--
-- What it reveals: whether an email someone already has is bound to an older email-and-password account — yes or no,
-- nothing about code-only accounts, wallets or balances. It is an account-existence check anyone holding a candidate
-- email can ask, so it is held to edge_rate_gate's budgets (migration 27), scope 'email-account-check':
--
--   per e (the subject)                     5 / 15 min      one address cannot be hammered
--   per client network (IPv4, IPv6 /48)     10 / 15 min, 30 / day
--   overall                                 2,000 / day     a circuit breaker on enumeration through many networks
--
-- Refused calls are not recorded. When a budget is spent the function answers 429 and the app falls back to sending
-- the code, as it did before this check existed; so does every failure.
--
-- This migration re-creates edge_rate_gate with the new scope (everything else as in migration 27). Re-running 27 on
-- its own fails while edge_rate_events holds rows of this scope (under a day old): its scope constraint is checked
-- against existing rows. Delete them first; 27 then drops the scope (the check fails closed, 503, and the app falls
-- back to sending the code). Re-run 34 after 27 to restore it.
--
-- Reverse: drop function public.email_account_known(text, text); drop index public.email_accounts_e_idx;
--          drop function public.email_account_e(text);
--          delete from public.edge_rate_events where scope = 'email-account-check'; then re-apply 27.
-- Verify after apply:
--   select has_function_privilege('anon', 'public.email_account_known(text,text)', 'execute'),          -- false
--          has_function_privilege('authenticated', 'public.email_account_known(text,text)', 'execute'), -- false
--          has_function_privilege('service_role', 'public.email_account_known(text,text)', 'execute');  -- true

-- e for a stored email, exactly as the app computes it for the address it was given (email-pepper's emailHash).
create or replace function public.email_account_e(p_email text)
returns text
language sql
immutable
strict
parallel safe
set search_path = ''
as $function$
  select encode(extensions.digest('dyorhq/email-pepper/v1/email:' || p_email, 'sha256'), 'hex');
$function$;
-- Executable by anyone, as any index function is when rows are written: it is a plain hash and reads nothing.
comment on function public.email_account_e(text) is
  'SHA256("dyorhq/email-pepper/v1/email:" + email) as 64 lowercase hex: the hash the app sends for an address (email-pepper''s e). Used by email_account_known and its index.';

create index if not exists email_accounts_e_idx on public.email_accounts (public.email_account_e(email));

-- The rate gate, with 'email-account-check' added (limits above). Otherwise identical to migration 27's.
alter table public.edge_rate_events drop constraint if exists edge_rate_events_scope_check;
alter table public.edge_rate_events add constraint edge_rate_events_scope_check
  check (scope in ('pin-media', 'aurora', 'aurora-status', 'waitlist', 'wallet-auth', 'email-account-check'));

create or replace function public.edge_rate_gate(p_scope text, p_subject text, p_ip text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $function$
declare
  v_subject       text := nullif(btrim(coalesce(p_subject, '')), '');
  v_ip            text := nullif(left(btrim(coalesce(p_ip, '')), 64), '');
  v_net           text;
  v_subject_until timestamptz;
  v_net_until     timestamptz;
  v_global_until  timestamptz;
begin
  if p_scope is null or p_scope not in ('pin-media', 'aurora', 'aurora-status', 'waitlist', 'wallet-auth', 'email-account-check') then
    raise exception 'unknown rate-limit scope' using errcode = '22023';
  end if;
  if v_subject is not null and char_length(v_subject) > 64 then
    raise exception 'subject must be at most 64 characters' using errcode = '22023';
  end if;
  if v_ip is not null then
    select encode(extensions.hmac(convert_to('dyorhq/edge-rate/v1/net:' || v_ip, 'UTF8'), s.salt, 'sha256'), 'hex')
      into v_net from public.edge_rate_salt s;
    if v_net is null then
      raise exception 'edge_rate_salt is missing' using errcode = 'P0001';
    end if;
  end if;

  -- Subject lock, then network lock, then — for the scopes with an overall ('global') limit below — the scope lock
  -- (always in that order, so no lock cycle). Released at commit.
  if v_subject is not null then
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('dyorhq/edge-rate/subject'), pg_catalog.hashtext(p_scope || '/' || v_subject));
  end if;
  if v_net is not null then
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('dyorhq/edge-rate/net'), pg_catalog.hashtext(p_scope || '/' || v_net));
  end if;
  if p_scope in ('pin-media', 'email-account-check') then
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('dyorhq/edge-rate/scope'), pg_catalog.hashtext(p_scope));
  end if;

  delete from public.edge_rate_events where created_at < now() - interval '1 day';

  -- Over a limit of L per window W when the L-th most recent allowed call is still inside W; it is also the call that
  -- has to age out before the next one is allowed, so it gives retryAfter. A null subject or network skips its limits;
  -- a 'global' limit counts every call in the scope.
  select max(x.until) filter (where l.kind = 'subject'), max(x.until) filter (where l.kind = 'network'),
         max(x.until) filter (where l.kind = 'global')
    into v_subject_until, v_net_until, v_global_until
  from (values
      ('pin-media',           'subject', interval '15 minutes',   20),
      ('pin-media',           'subject', interval '1 day',       100),
      ('pin-media',           'network', interval '15 minutes',   60),
      ('pin-media',           'global',  interval '1 day',      1000),
      ('aurora',              'subject', interval '15 minutes',  120),
      ('aurora',              'network', interval '15 minutes',  360),
      ('aurora-status',       'subject', interval '15 minutes',  900),
      ('aurora-status',       'network', interval '15 minutes', 2700),
      ('waitlist',            'subject', interval '1 hour',      500),
      ('waitlist',            'network', interval '15 minutes',    5),
      ('waitlist',            'network', interval '1 day',        20),
      ('wallet-auth',         'network', interval '15 minutes',   30),
      ('wallet-auth',         'network', interval '1 day',       200),
      ('email-account-check', 'subject', interval '15 minutes',    5),
      ('email-account-check', 'network', interval '15 minutes',   10),
      ('email-account-check', 'network', interval '1 day',        30),
      ('email-account-check', 'global',  interval '1 day',      2000)
    ) as l(scope, kind, win, lim)
  cross join lateral (
    select e.created_at + l.win as until
      from public.edge_rate_events e
     where e.scope = p_scope
       and ((l.kind = 'subject' and v_subject is not null and e.subject = v_subject)
         or (l.kind = 'network' and v_net is not null and e.net = v_net)
         or l.kind = 'global')
       and e.created_at > now() - l.win
     order by e.created_at desc
     offset l.lim - 1 limit 1
  ) x
  where l.scope = p_scope;

  if v_subject_until is not null or v_net_until is not null or v_global_until is not null then
    return jsonb_build_object(
      'retryAfter', greatest(1, ceil(extract(epoch from greatest(v_subject_until, v_net_until, v_global_until) - now()))::int),
      'limit', case when v_net_until is not null then 'network' when v_global_until is not null then 'global' else 'subject' end);
  end if;

  insert into public.edge_rate_events (scope, subject, net) values (p_scope, v_subject, v_net);
  return jsonb_build_object('ok', true);
end;
$function$;

revoke all on function public.edge_rate_gate(text, text, text) from public, anon, authenticated;
grant execute on function public.edge_rate_gate(text, text, text) to service_role;
comment on function public.edge_rate_gate(text, text, text) is
  'Edge Function budgets (pin-media, aurora, aurora-status, waitlist, wallet-auth, email-account-check) per subject, per client network (stored only as a salted HMAC) and overall. Records the allowed call and returns {"ok": true}, or {"retryAfter": seconds, "limit": "subject"|"network"|"global"}. service_role only.';

-- The check itself: the rate gate first (refused calls answer {"retryAfter", "limit"} and count nothing), then whether
-- an older email-and-password account holds this e. Returns {"older": true|false}.
create or replace function public.email_account_known(p_e text, p_ip text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $function$
declare
  v_gate jsonb;
begin
  if p_e is null or p_e !~ '^[0-9a-f]{64}$' then
    raise exception 'e must be 64 lowercase hex characters' using errcode = '22023';
  end if;
  v_gate := public.edge_rate_gate('email-account-check', p_e, p_ip);
  if v_gate ? 'retryAfter' then
    return v_gate;
  end if;
  return jsonb_build_object('older', exists (
    select 1 from public.email_accounts a where public.email_account_e(a.email) = p_e));
end;
$function$;

revoke all on function public.email_account_known(text, text) from public, anon, authenticated;
grant execute on function public.email_account_known(text, text) to service_role;
comment on function public.email_account_known(text, text) is
  'Continue with email: whether the address hashing to e (email-pepper''s e) has an older email-and-password account. Rate limited (edge_rate_gate, scope email-account-check). Returns {"older": bool} or {"retryAfter", "limit"}. service_role only.';

-- Fail the migration if anyone but the service role can ask, or the gate's ledger opened up.
do $$
declare
  r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    if has_function_privilege(r, 'public.email_account_known(text, text)', 'execute')
       or has_function_privilege(r, 'public.edge_rate_gate(text, text, text)', 'execute') then
      raise exception '% can still execute email_account_known / edge_rate_gate', r;
    end if;
  end loop;
  if not has_function_privilege('service_role', 'public.email_account_known(text, text)', 'execute') then
    raise exception 'service_role cannot execute email_account_known';
  end if;
end
$$;
