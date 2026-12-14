# Pull request

## Summary

<!-- What changed and why. One concern per PR. -->

## Related issue

<!-- Fixes #... / Refs #... -->

## Type of change

- [ ] Bug fix
- [ ] New feature or parity gap
- [ ] Refactor (no behavior change)
- [ ] Documentation
- [ ] Build / CI / tooling

## Proof

<!--
Paste the exact commands you ran and their result. A checklist is not proof.
Example:

    $ ./scripts/verify.sh all
    ... all passed (5 passed, 1 skipped)
-->

```sh

```

## Checklist

- [ ] `./scripts/verify.sh all` passes locally
- [ ] New or changed behavior has tests
- [ ] Golden data (if touched) was regenerated with the `--write` script, not edited by hand
- [ ] `okf/` updated when behavior, commands, or architecture changed
- [ ] `GLOSSARY.md` updated when a domain term was introduced or changed
- [ ] No secrets, credentials, or absolute local paths added
- [ ] Deliberate divergence from the PYNE source of truth is documented

## Contributor agreement

- [ ] The contributor agreement required by `CONTRIBUTING.md` has been signed
      and supplied to the project owner
