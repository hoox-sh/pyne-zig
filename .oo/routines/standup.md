# Standup

- **Owner:** Ops (`oo-ops`)
- **Schedule:** daily at 05:00
- **Input:** each seat's playbook, blockers, and board cards
- **Output:** a short standup note and an updated board
- **Check:** every blocker has an owner and a next gate
- **Approval:** none; ask before changing another seat's domain

## Prompt

```text
Run daily at 05:00 or when the trigger fires.

One Ops pass: read the board and routine outputs once. Message only owners of Blocked or stale cards with the exact gap. Never spawn a 1:1 and never re-paste the playbook.

Input: each seat's playbook, blockers, and board cards
Output: a short standup note and an updated board

If nothing changed since the last run, say nothing.
If something needs me, send one message:
what happened, what you did, what you need from me.
If a step fails, say which step and stop.
Ask me before anything outside the approval list.
```
