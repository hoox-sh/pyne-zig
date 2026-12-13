# Contributing

Thanks for improving pyne-zig.

## Setup

Install the project dependencies, then run:

```sh
./scripts/install-hooks.sh
```

## Checks

```sh
./scripts/verify.sh
```

The pre-commit hook runs format, lint, typecheck, and OKF validation. The
pre-push hook adds the test suite. Skip a step for one run with:

```sh
OO_SKIP="lint,typecheck" git commit ...
```

## Pull requests

- Keep one concern per PR.
- Add or update tests for behavior changes.
- Update `okf/` when behavior, commands, or architecture change.
- Use conventional commit messages.

## Contributor agreement

Every contributor must sign the [Contributor License Agreement](CLA.md) before a
pull request can merge. The CLA lets the Maintainer license contributions under
both `AGPL-3.0-or-later` and the project's commercial license; you keep
ownership of your contributions.

To sign:

1. Open or update your pull request.
2. Comment on the pull request with the exact sentence
   `I have read the CLA and I sign it.`, followed by your full legal name and
   your GitHub username.
3. If you contribute on behalf of a company or other legal entity, also state
   the entity's name and your authority to bind it. An authorized signatory
   must sign.

A maintainer records the signature in
[`CLA-SIGNATURES.md`](CLA-SIGNATURES.md). **A pull request cannot merge until
the signature is recorded.** A recorded signature covers later contributions
under the same version of the CLA; if the CLA changes, the Maintainer may
require a new signature.
