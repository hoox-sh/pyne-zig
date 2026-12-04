# AGENTS.md

<!-- oo:agents:begin -->
Instructions for agents working in this repository.

## What this is

**pyne-zig** uses OpenOrchestrate: an eight-seat OpenCode team.

## Read first

1. `okf/index.md` — the knowledge map.
2. `.oo/playbook.md` — the operating rules.
3. `.oo/board.md` — the work queue.
4. `README.md` — the human entry point.
5. `GLOSSARY.md` — the shared vocabulary; read before naming anything.

## The team

| Seat            | Title               | Agent        |
| --------------- | ------------------- | ------------ |
| Chief           | Chief of Staff      | `oo-chief`   |
| Ops             | Head of Operations  | `oo-ops`     |
| Checker         | Quality Gate        | `oo-checker` |
| Product         | Head of Product     | `oo-spec-1`  |
| Engineering     | Head of Engineering | `oo-spec-2`  |
| Misc            | General Desk        | `oo-misc`    |
| Zig             | Head of Zig         | `oo-zig`     |
| Zig Engineer II | Second Zig Engineer | `oo-zig-2`   |

## Commands

```sh
./scripts/verify.sh
```

## Rules

- The board is the source of truth; a chat message is not a handoff.
- A card moves to Done only with proof attached.
- Keep one owner per card.
- Update `okf/` when behavior, commands, or architecture change.
- Never commit secrets. Use environment variables and the Ask-first gates.
- Run `./scripts/verify.sh` before you report work as done.
<!-- oo:agents:end -->
