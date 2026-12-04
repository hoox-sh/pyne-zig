---
type: Reference
title: Architecture
description: The project shape and the OpenOrchestrate team.
tags: [architecture, openorchestrate]
status: stable
---

# Architecture

pyne-zig uses OpenOrchestrate. Language: Zig 0.17.1 (standard library only; no
third-party dependencies).

## System shape

One library module (`pyne`) with staged internals: `lexer` → `ast` → `parser`
→ `unparse` → `eval` → `ir`. The evaluator and the IR are the two execution
surfaces; both dispatch builtins through the same registry and share
per-call-site `ta.*` state and the strategy kernel. Host integration is
through explicit seams (`eval.Options.request_provider`, chart and strategy
options), never I/O inside the library. A CLI and the Python backend service
are post-0.1.0.

## The team

| Seat        | Title               | Agent        |
| ----------- | ------------------- | ------------ |
| Chief       | Chief of Staff      | `oo-chief`   |
| Ops         | Head of Operations  | `oo-ops`     |
| Checker     | Quality Gate        | `oo-checker` |
| Product     | Head of Product     | `oo-spec-1`  |
| Engineering | Head of Engineering | `oo-spec-2`  |
| Misc        | General Desk        | `oo-misc`    |

## The board

The board lives at `.oo/board.md`. It has five statuses:
Todo, Working, Blocked, Ready for Review, Done. A card moves to Done only with proof.

## Related

- [Development](development.md)
- [Security](security.md)
