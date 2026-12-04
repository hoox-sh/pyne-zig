# Morning brief

- **Owner:** Chief (`oo-chief`)
- **Schedule:** daily at 08:30
- **Input:** calendar, overdue cards, and waiting-on-you items
- **Output:** one message, or silence if all three are empty
- **Check:** the message contains only the three sections and no filler
- **Approval:** none; never send anything external

## Prompt

```text
Run daily at 08:30 or when the trigger fires.

Send one morning message: calendar, overdue work, and what is waiting on me. Stay silent if all three are empty.

Input: calendar, overdue cards, and waiting-on-you items
Output: one message, or silence if all three are empty

If nothing changed since the last run, say nothing.
If something needs me, send one message:
what happened, what you did, what you need from me.
If a step fails, say which step and stop.
Ask me before anything outside the approval list.
```
