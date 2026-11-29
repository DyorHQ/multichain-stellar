-- pg_net kept to the roles that queue requests (docs/DESIGN-stellar-parity.md §6.15). No Lite role and no API role
-- uses pg_net: the functions connect as lite_api and never call it, PostgREST's anon and authenticated have no use for
-- it, and only the role that schedules the cron jobs (migration 20261011000002) queues requests through net.http_post.
-- So PUBLIC, anon, authenticated and lite_api lose every privilege on schema net: the schema itself, its tables, views
-- and sequences (the request queue and the responses among them), and its functions.
--
-- Kept: the role applying this file (the cron jobs' owner; postgres on hosted), service_role and
-- supabase_functions_admin (database webhooks), each where it exists. If any of them could queue a request through
-- net.http_post before and couldn't after, this raises, and nothing changes.
--
-- A REVOKE removes only the grants that its own role made (a superuser's count as the owner's). Where the extension's
-- objects belong to another role, as on the hosted project, the privileges that role granted stay until it revokes them
-- itself: each object is revoked on its own, a refusal skips that object, and one WARNING names every privilege left
-- with the role that granted it. hosted-deploy.sh verify shows what each role can still reach.
--
-- Skipped where schema net doesn't exist (plain Postgres in CI, schema-test.sh, the local stack). hosted-deploy.sh cron
-- applies it right after migration 2, which is what creates pg_net on a new project, and the migrate step leaves it
-- out. It can run again, and should after a platform or pg_net upgrade, which can grant these privileges again.
-- No begin/commit: the local stack applies every migration in one transaction.
do $grants$
declare
  -- The roles of `$1` that can queue a request through net.http_post: usage on schema net, execute on an http_post, and
  -- either that function runs as its owner or the role may insert into and read the queue and use its sequences.
  queuers constant text := $q$
    select coalesce(array_agg(k.r order by k.r), '{}')
      from unnest($1::text[]) as k(r)
     where has_schema_privilege(k.r::name, 'net', 'usage')
       and exists (
         select 1 from pg_proc p
          where p.pronamespace = 'net'::regnamespace and p.proname = 'http_post'
            and has_function_privilege(k.r::name, p.oid, 'execute')
            and (p.prosecdef or (
              coalesce(has_table_privilege(k.r::name, to_regclass('net.http_request_queue')::oid, 'insert'), false)
              and coalesce(has_table_privilege(k.r::name, to_regclass('net.http_request_queue')::oid, 'select'), false)
              and not exists (
                select 1 from pg_depend d join pg_class s on s.oid = d.objid and s.relkind = 'S'
                 where d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
                   and d.refobjid = to_regclass('net.http_request_queue')::oid
                   and not has_sequence_privilege(k.r::name, s.oid, 'usage')))))
  $q$;
  keep text[];
  grantees text[];
  able_before text[];
  able_after text[];
  lost text[];
  r text;
  target text;
  obj record;
  left_over text;
begin
  if to_regnamespace('net') is null then
    raise notice 'schema net not present: pg_net privileges unchanged';
    return;
  end if;

  select array_agg(rolname::text order by rolname) into keep
    from pg_roles where rolname in (current_user, 'service_role', 'supabase_functions_admin');
  select array['public'] || coalesce(array_agg(rolname::text order by rolname), '{}') into grantees
    from pg_roles where rolname in ('anon', 'authenticated', 'lite_api') and rolname::text <> all (keep);

  execute queuers into able_before using keep;

  -- One object at a time: a REVOKE this role may not make (it holds no privilege at all on that object) skips only that
  -- object. One it may make but that finds no grant of its own to remove changes nothing, with a warning.
  foreach r in array grantees loop
    target := case when r = 'public' then 'public' else quote_ident(r) end;
    begin
      execute format('revoke all on schema net from %s', target);
    exception when insufficient_privilege then null;
    end;
    for obj in
      select format('%s net.%I', case when c.relkind = 'S' then 'sequence' else 'table' end, c.relname) as what
        from pg_class c
       where c.relnamespace = 'net'::regnamespace and c.relkind in ('r', 'p', 'v', 'm', 'f', 'S')
       order by c.relname
    loop
      begin
        execute format('revoke all on %s from %s', obj.what, target);
      exception when insufficient_privilege then null;
      end;
    end loop;
    for obj in
      select format('routine net.%I(%s)', p.proname, pg_get_function_identity_arguments(p.oid)) as what
        from pg_proc p
       where p.pronamespace = 'net'::regnamespace
       order by 1
    loop
      begin
        execute format('revoke all on %s from %s', obj.what, target);
      exception when insufficient_privilege then null;
      end;
    end loop;
  end loop;

  execute queuers into able_after using keep;
  select array_agg(x order by x) into lost from unnest(able_before) as x where x <> all (able_after);
  if lost is not null then
    raise exception 'pg_net privileges unchanged: % would no longer queue requests through net.http_post',
      array_to_string(lost, ', ')
      using hint = 'Grant that role its own privileges on schema net and net.http_post, then apply this file again.';
  end if;

  -- What PUBLIC, anon, authenticated and lite_api still hold directly, and who granted it, one entry per object,
  -- grantee and grantor. A missing ACL is the object's default one (for a function, EXECUTE to PUBLIC, granted by its
  -- owner).
  select string_agg(g.entry, '; ' order by g.what, g.grantee)
    into left_over
    from (
      select a.what, a.grantee,
             format('%s on %s to %s (granted by %s)', string_agg(a.privilege_type, ', ' order by a.privilege_type), a.what,
                    case when a.grantee = 0 then 'PUBLIC' else a.grantee::regrole::text end, a.grantor::regrole::text) as entry
        from (
          select 'schema net' as what, x.grantee, x.grantor, x.privilege_type
            from pg_namespace n, aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) as x
           where n.nspname = 'net'
          union all
          select format('net.%I', c.relname), x.grantee, x.grantor, x.privilege_type
            from pg_class c,
                 aclexplode(coalesce(c.relacl, acldefault((case when c.relkind = 'S' then 's' else 'r' end)::"char", c.relowner))) as x
           where c.relnamespace = 'net'::regnamespace and c.relkind in ('r', 'p', 'v', 'm', 'f', 'S')
          union all
          select format('net.%I(%s)', p.proname, pg_get_function_identity_arguments(p.oid)), x.grantee, x.grantor, x.privilege_type
            from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) as x
           where p.pronamespace = 'net'::regnamespace
        ) as a
       where a.grantee = 0 or a.grantee in (select oid from pg_roles where rolname::text = any (grantees))
       group by a.what, a.grantee, a.grantor
    ) as g;

  if left_over is null then
    raise notice 'pg_net: % hold no privilege on schema net or its objects', array_to_string(grantees, ', ');
  else
    raise warning 'pg_net privileges left, which only the role that granted each can revoke: %', left_over;
  end if;
end
$grants$;
