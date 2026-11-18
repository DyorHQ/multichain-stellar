# ios/Integration

The app side of the Stellar network switch no longer lives here as a patch. Since the owner's decision of 2026-10-14,
this repository holds a copy of the public DyorHQ app under [`app/`](../../app) (a git subtree of DyorHQ/IOS-app,
squashed), and the Stellar code is committed there directly:

- `app/ios/DyorHQ/Lite/`: the Stellar screens;
- `app/ios/project.yml`: one project, Stellar's only (`docs/DESIGN-stellar-native.md` §2.6), with this repository's
  `ios/Packages` and `STELLAR_LITE` for every build;
- `app/ios/Internal/`: the Stellar string tables, the hosted tests and the string check (its README is
  [`app/ios/Internal/README.md`](../../app/ios/Internal/README.md)).

Nothing from the app copy is pushed to the public repository.

## Taking a newer public app

```sh
scripts/app-subtree-pull.sh <public app checkout> <branch>     # e.g. a checkout of DyorHQ/IOS-app, release/25
```

It runs `git subtree pull --prefix=app --squash` on a clean working tree and prints only the conflicts, if there are
any. The app copy no longer follows the public app's Monad screens, so a pull is for the pieces both still share;
`scripts/agent/verify-app.sh` checks the result.

The patch that used to be here (`network-switch.patch`, the commits of IOS-app's `lite/network-switch` on build 23)
is gone: the same commits are in `app/`, and git's history keeps the file.
