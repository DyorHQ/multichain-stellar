# Security policy

## Reporting a security problem

Report it privately through GitHub's private vulnerability reporting: open this repository's **Security** tab and
choose **Report a vulnerability**. The report reaches the maintainers only, and we can discuss and fix it there before
anything is public.

Please do not describe a security problem in a public issue, pull request, discussion or commit message. Keep the
details private until a fix is released; we will tell you when that happens.

## What to include

- **The affected part:**
  - the backend: the Edge Function (`lite` or `lite-indexer`) and the route or job, for example `POST /v1/swap/quote`;
  - a Soroban contract under `contracts/`, by name, with its testnet contract id if you used a deployed one;
  - the Stellar app code under `ios/`, or one of its packages (`ios/Packages/StellarKit`, `ios/Packages/DyorLite`);
  - the app copy under `app/`: the iOS app (`app/ios`) or its package `app/ios/DyorKit`, one of its Edge Functions
    under `app/supabase/functions`, or one of its Foundry contracts or keepers under `app/contracts`, by name.
- **Steps to reproduce:** the requests you sent, the transaction hashes, or a short script or test. For the Stellar
  code, on Stellar testnet; for `app/`'s Monad contracts and keepers, on a local fork (see Scope).
- **The impact:** what the problem lets someone do, and whose accounts or data it affects.
- **The version:** the commit you tested, or the app's build number.

Never include real private keys, Stellar secret seeds, seed phrases, session tokens, or other people's data. Use test
accounts and wallets you created for the purpose, and where a step needs a secret, say so and leave the value out. If
you come across someone else's data, stop there, keep no copy, and tell us what you saw.

## Scope

In scope is the code in this repository:

- the backend (`backend/`): the `lite` and `lite-indexer` Edge Functions, the database schema and migrations, and the
  scripts;
- the Soroban contracts (`contracts/`);
- the Stellar app code (`ios/`): the StellarKit and DyorLite packages, the test harness app, and the integration into
  the app;
- `app/`: a copy of the DyorHQ app's repository, brought in with git subtree. It holds the iOS app and its DyorKit
  package (`app/ios`), the app's own Supabase Edge Functions and migrations (`app/supabase`), and its Foundry contracts
  and keepers for Monad (`app/contracts`), whose deployment records are for Monad mainnet.

Services and code this project builds on, such as the Stellar and Monad networks, RPC providers, Supabase, Privy,
Soroswap, Blend, Aquarius and Circle, have their own maintainers: report problems in them there. How this repository
uses them is in scope.

When testing:

- for the Stellar code (`backend/`, `contracts/`, `ios/`, and the Stellar screens in `app/`), use Stellar testnet only;
- for `app/`'s Monad contracts and keepers, reproduce on a local fork of Monad (Foundry's `anvil --fork-url`, for
  example) or in the Forge tests; never send transactions to the deployed contracts;
- use only accounts, wallets and devices that are yours, and never test against other people's accounts or wallets;
- no denial-of-service or load testing, no spam, and no social engineering of maintainers, testers or providers.

## What happens next

We acknowledge every report within 5 working days, then keep you updated while we look into it and fix it. Reports are
checked against the `main` branch and the latest app build.
