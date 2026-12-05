# Sponsor signing service

On mainnet, DyorHQ's sponsor pays an account's setup and its first swap into XLM. Its hot key lives here, in a small
service outside Supabase, never in the functions. The API (`_shared/sponsor_signer.ts`) asks it to sign, and it signs
only three things:

| Kind | What the API sends | What it answers |
| --- | --- | --- |
| `activate` | the sponsor's setup transaction: begin sponsoring, create the user's account with 0 XLM, the user's USDC trustline, end sponsoring; signed by the user | the same transaction with the sponsor's signature |
| `setup_trustline` | the user's transaction (fee 0): begin sponsoring, the user's USDC trustline, end sponsoring; signed by the user | the sponsor's fee-bump of it, the inner transaction signed by the sponsor too |
| `starter` | the user's swap into XLM (fee 0): one SDEX path payment to the user's own XLM, or one call to an allowed router; signed by the user | the sponsor's fee-bump of it |

Before it signs, in order:

1. The request is signed with the shared token (HMAC-SHA256 of `<unix seconds>.<body>`) and is less than a minute old
   (`_shared/sponsor_protocol.ts`).
2. The transaction matches its kind's shape operation by operation, carries the user's valid signature, is on this
   service's network, expires within 15 minutes, and stays within its kind's fee cap (`templates.ts`).
3. The API's records hold it (`records.ts`): the plan step has this transaction's hash, and the sponsorship was
   reserved for this account and kind in the last 15 minutes, for at least this fee. Mainnet always checks.
4. Today's count stays within the daily limits, and is written before the signature leaves (`ledger.ts`).

## Settings

| Variable | Required | Default (testnet / mainnet) | What |
| --- | --- | --- | --- |
| `SIGNER_NETWORK` | yes | | `testnet` or `mainnet` |
| `SIGNER_SECRET` | yes | | the sponsor hot account's secret key: a host secret, never in a file or the image |
| `SIGNER_PUBLIC_KEY` | no | | the hot account's address; set it and the service refuses to start with any other key |
| `SIGNER_TOKEN` | yes | | the secret shared with the API (`SPONSOR_SIGNER_TOKEN` there), 32 characters or more |
| `SIGNER_DB_URL` | mainnet | | the `lite_sponsor_signer` role's connection (migration `20261205000023`) |
| `SIGNER_STATE_PATH` | no | `./sponsor-signer-state.json` | the day's count, on a persistent volume |
| `SIGNER_SETUPS_PER_DAY` | no | 1000 / 200 | setups and setup trustlines per UTC day |
| `SIGNER_STARTERS_PER_DAY` | no | 1000 / 200 | starter swaps per UTC day |
| `SIGNER_DAILY_STROOPS` | no | 5,000 XLM / 500 XLM | fees and reserves committed per UTC day, in stroops |
| `SIGNER_MAX_FEE_ACTIVATE` | no | 100,000 | the most a setup may declare, in stroops |
| `SIGNER_MAX_FEE_SETUP_TRUSTLINE` | no | 6,000,000 | the most a setup trustline's fee-bump may declare |
| `SIGNER_MAX_FEE_STARTER` | no | 1,000,000 | the most a starter swap's fee-bump may declare |
| `SIGNER_USDC` | no | the network's USDC | the setup's USDC, `CODE:ISSUER` |
| `SIGNER_STARTER_CONTRACTS` | no | none | router contracts a starter swap may call, comma-separated; none means SDEX only |
| `SIGNER_BASE_RESERVE` | no | 5,000,000 | the network's base reserve, in stroops |
| `SIGNER_MAX_VALIDITY_S` | no | 900 | the latest a signed transaction may stay valid, from now |
| `PORT` | no | 8788 | |

The defaults match the API's own limits (`_shared/networks.ts`, `_shared/env.ts`);
`backend/tests/unit/sponsor_signer_service.test.ts` keeps them in step.

On the API's side, mainnet needs `SPONSOR_SIGNER_URL` (this service's https address), `SPONSOR_SIGNER_TOKEN` and
`SPONSOR_PUBLIC_KEY`, and refuses `SPONSOR_SECRET`. `backend/scripts/mainnet-env-check.ts` lists everything the mainnet
functions need.

## Running

Exactly one instance: the day's count is one file. Locally, against a testnet stack:

```sh
SIGNER_NETWORK=testnet SIGNER_SECRET=... SIGNER_TOKEN=... \
  deno run --config backend/supabase/functions/deno.json --allow-net --allow-env --allow-read --allow-write \
  backend/sponsor-signer/main.ts
```

and point the API at it with `SPONSOR_SIGNER_URL=http://127.0.0.1:8788` (plain http only on this machine, testnet only),
`SPONSOR_SIGNER_TOKEN` and `SPONSOR_PUBLIC_KEY`, with `SPONSOR_SECRET` unset.

`Dockerfile` builds an image from `backend/`; `fly.toml.example` is an example host configuration.
