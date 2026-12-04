# Nightly audit

- **Owner:** Engineering (`oo-spec-2`)
- **Schedule:** weekly on monday at 03:00
- **Input:** the repository and the last audit state file
- **Output:** small PRs with proof, never merged
- **Check:** the verify command passes and the PR links its evidence
- **Approval:** ask before merging, deploying, or deleting anything

## Prompt

```text
Run weekly on monday at 03:00 or when the trigger fires.

Run cheap project checks first (test/typecheck/lint). Stay silent if green. Only then inspect dead code, load time, or bundle size deltas. Open small PRs with proof. Never merge.

Input: the repository and the last audit state file
Output: small PRs with proof, never merged

If nothing changed since the last run, say nothing.
If something needs me, send one message:
what happened, what you did, what you need from me.
If a step fails, say which step and stop.
Ask me before anything outside the approval list.
```
