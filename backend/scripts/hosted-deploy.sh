#!/bin/bash
# Deploys the Stellar backend to the hosted DyorHQ project (the maintainers' runbook), one confirmed step at a time:
# the `lite` schema's migrations, the lite_api role's password, the function secrets, the lite and lite-indexer
# functions, the Vault entries the cron job reads, and the cron job last (it calls the indexer every minute and fails
# until the function and the Vault entries exist). The cron step also tries to keep pg_net to the roles that queue
# requests (migration 20261121000020): it revokes what PUBLIC, anon, authenticated and lite_api hold on schema net, but
# a REVOKE removes only the grants the applying role made, and on the hosted project the extension's owner made them,
# so they may well stay; the step then reads which of those roles still reach net and says so. Run
# `functions` and `cron` together: the job's signed calls and the indexer that verifies them change at the same time,
# and until both are in place the indexer refuses every call (migration 20261011000002's header). Rolling the
# functions back means applying that version's job definition too.
#
#   backend/scripts/hosted-deploy.sh check        # read-only: CLI, project, files, what's already there
#   backend/scripts/hosted-deploy.sh all          # every step below, in order, each asking "yes" first
#   backend/scripts/hosted-deploy.sh <step>       # migrate | role | secrets | functions | vault | cron | verify
#   YES=1 backend/scripts/hosted-deploy.sh all    # no questions (the owner has read the steps)
#
# Run it from the repository's main checkout, on main, with the Supabase CLI logged in to the account that owns the
# project. It never prints a secret: the SQL files that hold one (.secrets/lite-api-role.sql, .secrets/testnet-vault.sql)
# go to the database with `supabase db query --file`, which reads them itself, and are deleted once applied; the
# function secrets go with `supabase secrets set --env-file`. Migrations are applied as SQL, like the SQL editor does,
# so the DyorHQ app's own migration history isn't touched. Never `supabase db push` or `supabase config push` here.
set -euo pipefail
REF=fmnjqrguvopusfufmirs
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SECRETS="$ROOT/.secrets"
MIG="$ROOT/backend/supabase/migrations"
API="https://$REF.supabase.co/functions/v1/lite"
say() { printf 'hosted-deploy: %s\n' "$*"; }
die() {
  printf 'hosted-deploy: %s\n' "$*" >&2
  exit 1
}
confirm() {
  [ "${YES:-}" = 1 ] && return 0
  printf 'hosted-deploy: %s — type yes to continue: ' "$1"
  read -r answer
  [ "$answer" = yes ] || die "stopped before: $1"
}
# --linked with --project-ref goes through the Management API for that project; no folder needs linking.
query() { supabase db query --linked --project-ref "$REF" "$@"; }
# Runs a command whose input holds a secret (a SQL file with a password or a Vault value, the function secrets) with all
# of its output kept back: a failed statement's error can quote the statement, so only "failed" is ever printed.
quiet_secret() {
  local what=$1
  shift
  "$@" >/dev/null 2>&1 || die "$what failed (its output is withheld because it may contain the secret); nothing was deleted, run this step again"
}
# The migrations in filename order, but the two of step cron: the cron job's, and pg_net's grants, which need pg_net,
# which the cron job's migration creates on a new project.
migrations() { find "$MIG" -name '*.sql' ! -name '*_lite_cron.sql' ! -name '*_lite_net_grants.sql' | LC_ALL=C sort; }
# The cron job's migration, then pg_net's grants.
cron_migrations() { find "$MIG" \( -name '*_lite_cron.sql' -o -name '*_lite_net_grants.sql' \) | LC_ALL=C sort; }
# What PUBLIC, anon, authenticated and lite_api can reach in schema net: read-only, the privilege functions only.
NET_REACH="select r.role, has_schema_privilege(r.role::name, to_regnamespace('net')::oid, 'usage') as net_usage, has_table_privilege(r.role::name, to_regclass('net.http_request_queue')::oid, 'select') as queue_select, has_table_privilege(r.role::name, to_regclass('net._http_response')::oid, 'select') as responses_select, has_function_privilege(r.role::name, to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)')::oid, 'execute') as http_post_execute from (values ('public'), ('anon'), ('authenticated'), ('lite_api')) as r(role)"
# Whether schema lite exists; a query that doesn't answer stops the run (never read as "no schema"). JSON is asked for
# explicitly: the CLI's default output is a table in a terminal, which has no "lite": key to read.
schema_exists() {
  local out
  out=$(query -o json "select exists (select 1 from pg_namespace where nspname = 'lite') as lite" 2>&1) || die "couldn't query $REF: $(printf '%s' "$out" | tail -2)"
  if printf '%s' "$out" | grep -qE '"lite": *true'; then return 0; fi
  printf '%s' "$out" | grep -qE '"lite": *false' || die "couldn't read whether schema lite exists on $REF"
  return 1
}

check() {
  command -v supabase >/dev/null || die "the Supabase CLI isn't installed"
  command -v deno >/dev/null || die "deno isn't installed"
  supabase projects list -o json 2>/dev/null | grep -q "\"$REF\"" || die "this CLI login can't see project $REF (supabase login with the owner's account)"
  say "project $REF is visible to this CLI login"
  local branch
  branch=$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)
  say "checkout: $branch at $(git -C "$ROOT" rev-parse --short HEAD)$( [ -n "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ] && echo ' (with uncommitted changes)')"
  [ "$branch" = main ] || say "warning: not on main"
  for f in testnet-functions.env lite-api-role.sql testnet-vault.sql; do
    if [ -f "$SECRETS/$f" ]; then say "secrets file $f: present"; else say "secrets file $f: missing"; fi
  done
  say "migrations: $(migrations | wc -l | tr -d ' ') + the cron job's and pg_net's grants"
  if schema_exists; then say "schema lite: already on the project (step migrate refuses to run twice)"; else say "schema lite: not there yet"; fi
}

migrate() {
  schema_exists && die "schema lite already exists on $REF: the migrations ran before; apply any new one by hand"
  confirm "apply $(migrations | wc -l | tr -d ' ') migrations (schema lite, the lite_api role, the media bucket, tables, contracts v2) to $REF"
  local f
  for f in $(migrations); do
    say "migration $(basename "$f")"
    query --file "$f" >/dev/null
  done
  say "migrations applied"
}

role() {
  [ -f "$SECRETS/lite-api-role.sql" ] || die "no .secrets/lite-api-role.sql: make it with new-testnet-secrets.ts --db-role $REF aws-1-eu-west-1.pooler.supabase.com"
  confirm "set the lite_api role's password (a SCRAM verifier, from .secrets/lite-api-role.sql)"
  quiet_secret "setting the lite_api password" query --file "$SECRETS/lite-api-role.sql"
  rm -f "$SECRETS/lite-api-role.sql"
  say "lite_api role password set; .secrets/lite-api-role.sql deleted"
}

secrets() {
  [ -f "$SECRETS/testnet-functions.env" ] || die "no .secrets/testnet-functions.env"
  confirm "set the function secrets on $REF from .secrets/testnet-functions.env (names: $(sed -n 's/^\([A-Z_]*\)=.*/\1/p' "$SECRETS/testnet-functions.env" | tr '\n' ' '))"
  quiet_secret "setting the function secrets" supabase secrets set --project-ref "$REF" --env-file "$SECRETS/testnet-functions.env"
  say "function secrets set"
}

functions() {
  confirm "deploy the lite and lite-indexer functions from $(git -C "$ROOT" rev-parse --short HEAD) to $REF"
  supabase functions deploy lite lite-indexer --project-ref "$REF" --workdir "$ROOT/backend" --use-api
  say "functions deployed"
}

vault() {
  if [ ! -f "$SECRETS/testnet-vault.sql" ]; then
    deno run -A --config "$ROOT/backend/supabase/functions/deno.json" "$ROOT/backend/scripts/new-testnet-secrets.ts" --vault-sql "$REF"
  fi
  confirm "create or update the Vault entries lite_indexer_url and lite_cron_secret (from .secrets/testnet-vault.sql)"
  quiet_secret "setting the Vault entries" query --file "$SECRETS/testnet-vault.sql"
  rm -f "$SECRETS/testnet-vault.sql"
  say "Vault entries set; .secrets/testnet-vault.sql deleted"
}

# Which of PUBLIC, anon, authenticated and lite_api still reach schema net (any of NET_REACH's privileges), read from
# the query's JSON (the CLI's table output has no keys to read): their names, "none", or nothing when the answer can't
# be read. The query names no secret, and only role names and privilege flags come back.
net_reach() {
  local out
  out=$(query -o json "$NET_REACH" 2>/dev/null) || return 1
  printf '%s' "$out" | python3 -I -c '
import json, sys
def rows(v):
    if isinstance(v, dict):
        if "role" in v: yield v
        else:
            for x in v.values(): yield from rows(x)
    elif isinstance(v, list):
        for x in v: yield from rows(x)
yes = lambda v: v is True or str(v).lower() in ("t", "true")
found = list(rows(json.load(sys.stdin)))
if not found: sys.exit(1)
names = {"public": "PUBLIC"}
left = [names.get(r["role"], r["role"]) for r in found if any(yes(v) for k, v in r.items() if k != "role")]
print(", ".join(left) if left else "none")
' 2>/dev/null
}

cron() {
  confirm "schedule the lite-indexer cron job (every minute, signed calls) on $REF, then revoke pg_net from the roles that don't queue requests"
  local f left
  for f in $(cron_migrations); do
    say "migration $(basename "$f")"
    query --file "$f" >/dev/null
  done
  say "cron job scheduled; migration $(basename "$(cron_migrations | tail -1)") revoked what this login could on schema net"
  # What is true now, read back with step verify's own query: a revoke this login couldn't make leaves its grant.
  if ! left=$(net_reach); then
    say "couldn't read what PUBLIC, anon, authenticated and lite_api reach in schema net: run step verify, which lists it"
  elif [ "$left" = none ]; then
    say "none of PUBLIC, anon, authenticated and lite_api reaches schema net any more"
  else
    say "still reaching schema net: $left (step verify lists each privilege)"
    say "another role made those grants (on the hosted project, pg_net's owner), so this login can't revoke them: ask Supabase support to revoke pg_net's privileges from these roles"
  fi
}

verify() {
  say "GET $API/v1/config"
  curl -fsS --max-time 30 "$API/v1/config" | python3 -I -c '
import json, sys
c = json.load(sys.stdin)
d = c.get("deployment") or {}
print("  network:", c.get("network"), "| deployment:", d.get("id") or d, "| pinned contracts:", len(c.get("contracts") or c.get("pinned") or {}))
'
  say "GET $API/v1/economics"
  curl -fsS --max-time 30 "$API/v1/economics" | python3 -I -c '
import json, sys
e = json.load(sys.stdin)
lp = e.get("launchpad") or {}
print("  launchpad keys:", sorted(lp.keys())[:12])
print("  launch fee:", lp.get("launchFee"))
'
  say "the cron job's last runs"
  query "select status, left(coalesce(return_message, ''), 120) as message, start_time from cron.job_run_details where jobid = (select jobid from cron.job where jobname = 'lite-indexer') order by start_time desc limit 5"
  say "the indexer's recent runs (runs_5m above 0: it accepts the signed calls)"
  query "select max(started_at) as last_run, count(*) filter (where started_at > now() - interval '5 minutes') as runs_5m from lite.job_runs"
  say "what PUBLIC, anon, authenticated and lite_api can reach in schema net (false everywhere once narrowed; a true left is the extension owner's grant, for Supabase support)"
  query "$NET_REACH"
  say "lite_api's own settings (migration 20261121000021: statement_timeout=60s, idle_in_transaction_session_timeout=150s) and its connections; one opened before the migration keeps the old defaults until the pooler replaces it"
  say "oldest_connection is empty when this login may not read other roles' session details (pg_read_all_stats): then only settings can be checked here, and the connections opened before the migration take the timeouts when the pooler replaces them"
  query "select (select rolconfig from pg_roles where rolname = 'lite_api') as settings, count(*) as connections, min(backend_start) as oldest_connection from pg_stat_activity where usename = 'lite_api'"
}

step=${1:-}
case "$step" in
  check) check ;;
  migrate | role | secrets | functions | vault | cron | verify) check >/dev/null && "$step" ;;
  all)
    check
    migrate
    role
    secrets
    functions
    vault
    cron
    say "waiting 90 s for the first indexer runs"
    sleep 90
    verify
    ;;
  *) die "usage: $0 check | all | migrate | role | secrets | functions | vault | cron | verify" ;;
esac
