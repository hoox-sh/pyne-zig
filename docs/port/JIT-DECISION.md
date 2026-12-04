# JIT decision memo — Cranelift tier deferred

**Status (2026-12-04): deferred — no code; owner signed 2026-12-04.**
Seat: oo-spec-2 (Engineering). Scope: 0.1.0 release bar, Phase 5c.

## Decision

pyne-zig does **not** build a Cranelift JIT tier, or any other compiled
backend, for 0.1.0. The **IR/VM is the execution engine**: the interpreter and
the IR share the builtin registry, per-call-site `ta.*` state and the strategy
kernel, and their agreement is the parity oracle. There is no `jit` feature,
no generated code path, and no second compiler to maintain.

Revisit only **after 0.1.0**, as its own plan with an explicit owner decision.

## Why

- **No mature Zig path.** Zig has no Cranelift integration of comparable
  maturity; the LLVM-C route is a heavy dependency and a second compiler.
  pyne-rust's optional `jit` feature does not transfer.
- **The parity gate is behavioral.** Goldens and the differential sweep pin
  values, diagnostics and ledger state; a compiled backend would need to prove
  the same equivalence before it could be trusted, which is a post-0.1.0
  project.
- **Security and runtime cost.** A JIT adds W^X code pages, fuel/watchdog
  handling and a trusted-scripts-only boundary. The 0.1.0 engine is a library
  with no such host surface.
- **No measured need.** There is no pyne-zig throughput target or corpus
  benchmark that requires compiled code to meet the release bar.

## Consequences

- Performance work after 0.1.0 starts from the IR/VM; any compiled tier must
  be optional, default-off, and prove interpreter/IR/compiled equivalence.
- The 0.1.0 release does not include or claim a compiled backend; `PARITY.md`
  records the IR/VM as the execution engine.
- This memo records the decision only. No source, build or dependency change
  is part of it.

## Sign-off

**Owner decision (2026-12-04): approved — deferral stands.**

| Field | Record |
|---|---|
| Decision | No Cranelift JIT, and no other compiled backend, in 0.1.0. The IR/VM is the execution engine. |
| Scope | 0.1.0 release bar, Phase 5c. Decision only: no source, build, or dependency change. |
| Revisit | After 0.1.0, as its own plan with an explicit owner decision. |
| Approver | Owner (user), 2026-12-04. |
| Recorded by | oo-spec-2 (Engineering), 2026-12-04. |
| Effect | Closes the Phase 5c sign-off gate. It does not by itself authorize or block the 0.1.0 tag. |

Signed: owner, 2026-12-04.

## References

- `docs/port/PLAN.md` §4.3 (drop/defer), §6 Phase 5c, §7 (JIT risk).
- `docs/port/PARITY.md` — IR/VM and known divergences.
- `GLOSSARY.md` — **IR/VM**.
