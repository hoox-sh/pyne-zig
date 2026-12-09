# Glossary

How pyne-zig names things. Read this before naming a module, route, event,
state, or command — and add a term here in the same change that coins it.

Format: **Term** — one line. _Avoid:_ the near-synonym that causes drift.

<!-- oo:glossary-seed — delete this marker once every TODO below is filled in. -->

## Project terms

- **TODO** — replace this with the first domain term the team coins. _Avoid:_ TODO.
- **pyne-zig** — pyne-zig project
- **Product** — TODO: what the product slice owns, and what it never does.
- **Engineering** — TODO: what the engineering slice owns, and what it never does.

## Port vocabulary

Terms coined by `docs/port/PLAN.md` and `docs/port/PARITY.md`; read it before touching the port.

- **Slice** — the numbered, gate-checked unit of port work (e.g. Slice 0, 1b): one scoped deliverable plus its acceptance gate; phases group slices. _Avoid:_ milestone, sprint.
- **Golden test** — a test comparing actual output against a checked-in golden generated from PYNE, byte- or value-exact; goldens are regenerated, never hand-edited. _Avoid:_ snapshot test.
- **Parity manifest** — the machine-checked classification of all 942 registered builtins by implementation status; `scripts/parity_manifest.py --write` regenerates it, `--check` gates it. _Avoid:_ scorecard, checklist.
- **gaps.json** — the manifest file (`parity/gaps.json`) mapping every registered name to its class (`implemented`/`missing`/`stub`/…); the artifact `--check` reads. _Avoid:_ status file.
- **engine_supported.txt** — the row-per-name list of builtins the engine supports (`parity/engine_supported.txt`); starts empty in pyne-zig and flips row-by-row as slices land. _Avoid:_ allowlist.
- **Release bar** — the PLAN.md §8 definition of done for 0.1.0 (phases complete, 942/942 implemented, zero stubs, docs synced); the only legitimate "done" for the port. _Avoid:_ RC, GA.
- **Owner waiver** — an explicit, recorded owner decision to accept an unmet release-bar item for a named release; a waiver is not a Met and does not remove the item. _Avoid:_ exception, pass.
- **IR/VM** — the intermediate representation and its interpreter backend that execute lowered Pine; the IR seam lands with the evaluator skeleton and is the execution engine (no JIT in 0.1.0). _Avoid:_ bytecode, JIT.
- **JIT tier** — a compiled machine-code backend (pyne-rust's optional Cranelift `jit` feature); pyne-zig does not build one for 0.1.0 — the IR/VM is the execution engine and a JIT is deferred to a post-0.1.0 plan (`docs/port/JIT-DECISION.md`). _Avoid:_ compiled backend (use only as the general category), native path.
- **CallDyn** — the IR's shared dynamic-dispatch seam for calling builtins, used by both engines so interpreter and IR stay behavior-identical. _Avoid:_ builtin dispatch.
- **RequestProvider** — the host seam (vtable / tagged provider union) behind `request.*`; the default provider returns `na` and performs no I/O; tests use a mock provider. _Avoid:_ datafeed.
- **Host provider** — a concrete, host-supplied implementation of a host seam (e.g. `RequestProvider`); it ships with the embedding application, never in the library. _Avoid:_ plugin.
- **Host-dependent** — the capability class of engine features that cannot run without a host-supplied runtime/feed (e.g. `request.*`, `alert`, `log.*`, footprint seams); names the capability class, not the implementation (that is a **Host provider**); pyne-zig treats these as `missing` until the host seam exists (pyne-rust's host-dependent vs host-provided split); do not conflate with guts — see PARITY.md. _Avoid:_ host-provided, guts.
- **Both-engines rule** — an eval slice is done only when its builtins work in both surfaces (interpreter and IR via `CallDyn`); one green surface is not done. _Avoid:_ dual build.
- **Array value** — the runtime `Value.array` variant: a stable handle to an arena-owned mutable array (`src/value.zig`), distinct from the immutable tuple value; copying the handle aliases the list, exactly like Pine assignment. _Avoid:_ list (reserve for Python's type), vector.
- **Mutable array** — the Pine `array.*` object (`src/array.zig`): an ordered, in-place-mutable sequence of `Value`s allocated from the run arena; `array.copy` / `concat` / `slice` allocate a new shallow list while `push` / `set` / `sort` mutate in place. _Avoid:_ tuple, slice (both immutable values).
- **Map value** — the runtime `Value.map` variant: a stable handle to an arena-owned mutable map (`src/value.zig`), insertion-ordered and distinct from tuples/arrays; copying the handle aliases the map, exactly like Pine assignment, and equality is object identity. _Avoid:_ dict (reserve for Python's type), hash table.
- **Mutable map** — the Pine `map.*` object (`src/map.zig`): an insertion-ordered key-value store of `Value`s allocated from the run arena; `put` / `remove` / `clear` mutate in place, `copy` allocates a shallow copy, and keys are canonicalized by `MapKey` (`bool` and integral floats fold to `int`, `na` is a key, NaN keys are rejected). _Avoid:_ dictionary, hashmap.
- **Matrix value** — the runtime `Value.matrix` variant: a stable handle to an arena-owned mutable matrix (`src/value.zig`), a row-major `f64` grid capped at 1,000,000 cells; copying the handle aliases the matrix, exactly like Pine assignment, and equality is object identity (PYNE's `Matrix` defines no `__eq__`). _Avoid:_ 2-D array, tensor.
- **Mutable matrix** — the Pine `matrix.*` object (`src/matrix.zig`): a rectangular row-major grid where `int` / `float` / `bool` cells widen to `f64` and `na` is NaN; `set` / `fill` / `add_*` / `remove_*` / `swap_*` / `reshape` / `reverse` / `sort` mutate in place, `copy` allocates a deep copy, and `matrix.get` / `row` / `col` return floats because the grid is `f64`. _Avoid:_ table, dataframe.
- **Eigen decomposition** — the `matrix.eigenvalues` / `matrix.eigenvectors` pair (`src/matrix.zig`): a hand-rolled cyclic Jacobi sweep for symmetric matrices only, returning eigenvalues in ascending order and eigenvectors as the columns of a square matrix, each sign-normalized so its largest-|component| entry is positive; a non-symmetric or 0x0 matrix records one diagnostic and returns `na`. _Avoid:_ spectral decomposition, SVD.
- **Bar time** — a bar's open timestamp in epoch seconds (`eval.Bar.time`), the unit every time intrinsic consumes and returns; PYNE's runtime stores milliseconds internally, so the seconds unit is the one global time-unit divergence. _Avoid:_ timestamp (ambiguous with PYNE ms), candle time.
- **Time intrinsic** — one of the fourteen bare Pine time names (`timenow`, `time_close`, `time_tradingday`, `year`, `month`, `weekofyear`, `dayofyear`, `dayofmonth`, `dayofweek`, `hour`, `minute`, `second`, `last_bar_index`, `last_bar_time`) seeded as a per-bar series by `src/time_intrinsics.zig`; callable bare or as `(time[, tz])` where defined. _Avoid:_ date function, clock builtin.
- **Fundamental request** — one of the seven `request.*` names answered by the provider's `FundamentalFn` hook (`dividends`, `earnings`, `splits`, `financial`, `quandl`, `economic`, `currency_rate`): one scalar per call site per bar; `na` when no provider or hook is wired or the hook answers `null`/NaN. _Avoid:_ fundamental data feed (that is the host side, not the engine surface).
- **Footprint row** — one price level of spread volume from the provider's `FootprintFn` hook: `(up_price, down_price, buy_volume, sell_volume)`, PYNE `VolumeRow` field order; `request.footprint` copies the rows into a **Footprint value** (E8b), `footprint.rows` hands them back as `.volume_row` values, and the eight `volume_row.*` accessors read one row. _Avoid:_ footprint, volume profile (use for the general concept only), candle.
- **Footprint value** — the immutable arena-owned `value.Footprint` record that `request.footprint` builds (`src/footprint.zig`): one bar's provider rows in provider order plus the aggregates (`buy_volume`, `sell_volume`, `delta`, `total_volume`) and the derived `poc` / `vah` / `val` row indices, computed once at construction; copying the value aliases the record and equality is field-wise (`Value.eql`), PYNE-dataclass style. _Avoid:_ footprint row (one price level), volume profile (the general concept).
- **TA state store** — the per-run `ta.Store` keyed by stable AST call-site id (`CallSite.id`); every `ta.*` kernel owns one incremental state machine per call site, so two textual calls are independent and the interpreter and IR share the state. _Avoid:_ TA cache, series map.
- **PYNE extension heuristic** — a `ta.*` name that exists only in PYNE 0.7.6's extension library (not TradingView reference Pine), ported literally with its hardcoded constants and its dict returns exposed as tuples in insertion order. _Avoid:_ custom indicator, proprietary signal.
- **Bare alias** — a bare v3/v4 builtin spelling (e.g. `abs`, `sma`) registered in `src/aliases.zig` to the **same handler object** as its namespaced target (e.g. `math.abs`, `ta.sma`); bare and namespaced call sites keep independent series state keyed by `CallSite.id`, so an alias is dispatch identity, not a copied kernel. _Avoid:_ wrapper, shortcut.
- **Soft concat** — Pine's `+` when either operand is a string or color: the other scalar is stringified (int decimal, float Python repr, bool lowercase, color bytes) and the two are concatenated; `*` repeats a string/color by an integer or bool count. Implemented by `value.binaryOpAlloc`, the evaluator's binary-op entry point; `na` propagates first and non-scalar containers stay `na`, matching PYNE's `TypeError` → `None`. _Avoid:_ string addition (it also covers colors and repetition), coercion.
- **Enum value** — the runtime `Value.enum_value` variant: an arena-owned immutable `EnumObject` (`src/value.zig`) binding a Pine `enum` declaration to an ordered member map, PYNE's plain `dict`; a member without an explicit value is the symbolic string `"Name.member"`, a member with `= value` is that declaration-time value, `Enum.member` is a dict lookup, equality compares member maps like Python `dict ==`, and the declaration locks after the first bar (`_pine_defs_locked`). _Avoid:_ enum type (there is no type tag), dict (reserve for Python's type).
- **User-defined type (UDT)** — a Pine `type Name` declaration: `Value.type_object` binds a `TypeObject` (declaration-order field list) under the name, and `Name(...)` / `Name.new(...)` constructs a reference-semantics `UdtInstance` with positional fields, keyword binding, construction-time defaults and in-place field assignment. _Avoid:_ struct, class, record.
- **Export record** — one ordered `(name, kind)` entry in `EvalOutput.exports` for an `export type` / `export enum` / `export <variable>` declaration, deduped by name+kind; `ExportKind.type` covers type and enum declarations and `.variable` covers assignments. _Avoid:_ public API, symbol table.
- **For-in destructuring** — the `for [index, value] in array` / `for [key, value] in map` target form: the iterable is snapshotted at entry, arrays bind a zero-based index and maps bind the insertion-ordered key, and a single-name target is valid only for arrays. _Avoid:_ unpacking, enumeration.
- **Strategy broker** — the per-run `strategy.State` (`src/strategy.zig`) that owns the position, open/closed trade books, pending-order queue and OCA groups; one per script, hooked at bar start (fill pending orders) and bar end (snapshot history). _Avoid:_ portfolio, account (both host-side).
- **Strategy ledger** — the observable end-of-run state of the strategy broker (`EvalOutput.strategy`): position fields, open/closed trades, pending orders, aggregates and history buffers; tests compare it field-for-field between the interpreter and the IR. _Avoid:_ trade log (closed trades only), blotter.
- **OCA group** — pending orders that share an `oca_name`; when one fills, its `oca_type` cancels or reduces the siblings (`none` leaves them alone). _Avoid:_ bracket (a limit/stop pair, not the group rule).
- **Pyramiding** — the `strategy(...)` setting that bounds same-direction entries: `0` merges adds into one VWAP leg, `N > 0` allows at most `N + 1` open legs. _Avoid:_ scaling in (informal only).
- **Equity curve extremes** — the running `equity_peak` / `equity_trough` values the strategy broker updates at every equity sample; max drawdown is `peak − equity` and max runup is `equity − trough`, and their percent variants divide by the peak / trough. _Avoid:_ high-water mark (peak only), equity high/low (ambiguous with bar OHLC).
- **Risk gate** — one of the six `strategy.risk.*` controls (`allow_entry_in`, `max_position_size`, `max_drawdown`, `max_intraday_loss`, `max_intraday_filled_orders`, `max_cons_loss_days`) checked when an entry is placed and again when it fills; drawdown and consecutive-loss halts are permanent, intraday halts reset on the next UTC day. _Avoid:_ guardrail, limit (ambiguous with an order limit).
- **Commission model** — one of the three `strategy.commission.*` modes (`percent` of notional, flat `cash_per_order`, `cash_per_contract` per unit) charged on both the entry and exit fill and pro-rated across partial closes. _Avoid:_ fee schedule, broker fee.
- **Trailing stop** — a `strategy.exit` stop that ratchets from the bar's favorable extreme by `trail_points` / `trail_offset` ticks (`mintick`), optionally armed at `trail_price`; it never loosens. _Avoid:_ trailing take-profit, trailing limit.
- **Partial-fill budget** — the per-order, per-bar `max_fill_per_bar` allowance (`State.bar_fill_budget`), reset when the bar changes; a resting order can consume it across several bars until its remaining quantity is filled. _Avoid:_ fill cap (ambiguous with the intraday order cap), slice.
- **Drawing record** — the arena-owned mutable line/label/linefill/box/polyline/table payload (`value.DrawingRecord`) that a drawing handle references; records append to `EvalOutput.drawings` in creation order and are the whole observable drawing surface (no rendering, host export or GC cap). _Avoid:_ drawing object (ambiguous with the handle), shape.
- **Drawing handle** — the typed runtime value (`Value.line` / `.label` / `.linefill` / `.box` / `.polyline` / `.table`) that references a drawing record; copying the handle aliases the record exactly like Pine assignment, while `line.copy` / `label.copy` / `box.copy` / `polyline.copy` allocate an independent record. _Avoid:_ drawing reference, pointer.
- **Chart point** — the immutable `(time, index, price)` value built by `chart.point.*` (`value.ChartPoint`); `chart.point.new` sets time/price and leaves index absent, `now` supplies the current bar, and `copy` allocates a distinct object. _Avoid:_ coordinate, anchor.
- **Box record** — the arena-owned mutable `box.*` payload (`value.BoxData`) behind a `Value.box` handle: left/top/right/bottom, `xloc`, `closed`, border/bgcolor styling, the keyword-only text block and `force_overlay`; `box.copy` allocates an independent record that drops `force_overlay` and resets every text field to its dataclass default. _Avoid:_ rectangle, shape.
- **Polyline record** — the arena-owned mutable `polyline.*` payload (`value.PolylineData`) behind a `Value.polyline` handle: an ordered point-value slice plus line/fill styling, `closed`, `curved` and `force_overlay`; `polyline.copy` allocates a fresh points slice (point values are shared) and `polyline.get_points` on a deleted polyline returns an empty array. _Avoid:_ path, polyline object.
- **Table record** — the arena-owned mutable `table.*` payload (`value.TableData`) behind a `Value.table` handle: insertion-ordered `(row, column)` cells (`value.TableCellData`), a merged-range list, and frame/border styling; the whole `table.cell*` family takes the Pine `(column, row)` argument order. _Avoid:_ grid, dataframe.
- **Ticker symbol builder** — one of the nine `ticker.*` registry names (`new`, `modify`, `inherit`, `standard`, `heikinashi`, `kagi`, `linebreak`, `pointfigure`, `renko`) that binds PYNE's `TickerInfo` parameters but returns only the symbol string (`str(TickerInfo)`); the engine has no metadata carrier. _Avoid:_ ticker object, symbol parser.
- **Alert record** — one entry in `EvalOutput.alerts` (`eval.AlertRecord`: kind, bar index, message, frequency) produced by `alert()` after PYNE's frequency gating; record-only, the engine never delivers. _Avoid:_ notification, webhook.
- **Log record** — one entry in `EvalOutput.logs` (`eval.LogRecord`: level, bar index, `format_log_message` text) produced by `log.info` / `log.warning` / `log.error`; record-only, the engine never writes I/O. _Avoid:_ log line, console output.

## Backend vocabulary

Terms coined by `docs/port/BACKEND-PLAN.md`; read it before touching the backend phase.

- **Backend phase** — the post-0.1.0 port of the Python Pro API to a Zig-backed service; planned in `docs/port/BACKEND-PLAN.md` and approved for implementation 2026-12-04; phase 0 may start on the owner's go, no backend code yet. _Avoid:_ server rewrite, API v2.
- **Thin Zig engine service** — the recommended backend shape: a Zig HTTP/WS service that owns the execution plane (run, sessions, auth, series data) and preserves the Python API contract, with Python sidecars for non-engine surfaces. _Avoid:_ full port (Option A), rewrite.
- **Python sidecar** — a non-engine HTTP surface kept on the Python service behind the same origin during the backend port: datafeed, preview/backtest, LSP bridge, Git OAuth, runner. _Avoid:_ microservice, proxy.
- **Contract corpus** — the checked-in request/response/WebSocket fixtures captured from the Python service in-process (no sockets) that define the backend parity gate. _Avoid:_ snapshot suite; golden tests are reserved for engine goldens.
- **Route table** — `tests/contract/routes.json`, the frozen inventory of the 49 main-app rules (46 HTTP + 3 WS) plus the standalone datafeed root: method, path, handler, auth class, schema refs, owning service, and phase. _Avoid:_ route list, endpoint list.
- **Contract harness** — the no-network toolchain `scripts/contract_capture.py` (HTTP via Flask `test_client()`, WS via an in-process fake transport) and `scripts/contract_check.py` (route/schema cross-check, replay, semantic diff, `--twice` determinism proof). _Avoid:_ test runner, integration suite.
- **WebSocket transcript** — one checked-in `tests/contract/ws/*.json` file recording an ordered frame sequence (direction, type, normalized frame) from a WS handler driven by an in-process fake transport; no socket is opened. _Avoid:_ WS log, packet capture.
- **Provider fake** — a capture-subprocess-only stand-in for the CCXT provider seam (`datafeed._resolve_session` shim plus `_make_provider`) that returns the fixed contract candles so provider success paths are deterministic offline; it supplies data only and never changes status, code, or envelope semantics. _Avoid:_ mock, stub.
- **Normalization rule** — a documented replacement (`rules-v5` for HTTP, `rules-v3-ws` for WebSocket frames) applied identically at capture and replay so volatile fields (timestamps, versions, ids, durations, paths, counts, base64 images, non-finite floats, WS `id`/`sessionId`/`seq`) compare equal without hiding stable values. _Avoid:_ scrubber, sanitizer.
- **Semantic JSON parity** — the backend contract rule: compare parsed JSON values, not bytes or key order; keep `status`/`code` exact, treat `message` as best-effort, and reject/normalize non-finite `NaN`/`Infinity` at the boundary. _Avoid:_ byte parity, key-order parity.
- **Cooperative fuel/check hook** — the per-run budget checked in the bar loop and IR VM; exhausting it makes the HTTP layer return `504`; process isolation is deferred, so a watchdog never kills a running evaluation. _Avoid:_ watchdog, hard timeout, preemption.
- **Vendored SQLite amalgamation** — the public-domain `sqlite3.c`/`sqlite3.h` compiled into the Zig binary; libc allowed, std-only otherwise, and WAL plus the existing schemas are kept. _Avoid:_ system libsqlite3, SQLite package.
- **API key store** — the SQLite-backed `backend/key_store.zig` mirroring Python `APIKeyStore`/`SQLiteKeyStore`: stores only `v2:` PBKDF2-HMAC-SHA256 verifiers (100k iterations, static salt) plus a SHA-256 fingerprint, mints `pyn_v2_` raw keys with 12-hex `key_id`s, validates fingerprint-first for v2 and PBKDF2-only for legacy `pyn_`, and applies the `free`/`hobby`/`pro`/`team`/`enterprise` limits where `0` means unlimited. _Avoid:_ auth store, key database.
- **Rate limiter** — the per-IP sliding-window limiter (`backend/rate_limit.zig`) checked before body parsing on `POST /auth/validate`: default 30 requests / 60 s, tuned by `AUTH_RATE_LIMIT` / `AUTH_RATE_WINDOW_SEC` with `AUTH_RATE_LIMIT <= 0` disabling it; the client IP is `X-Real-IP`, else the rightmost `X-Forwarded-For` hop, else the socket peer; a denied call returns the exact 429 `RATE_LIMITED` envelope (`Auth rate limit exceeded (<max> requests / <window>s). Retry later.`), the map is bounded at 10k IPs with stale eviction, and allocation failure fails open. _Avoid:_ throttle, quota (the tier call budget is separate).

<!-- oo:glossary:begin -->
## Engineering vocabulary

Shared ground for humans and seats, adapted from the codebase-design skill.
Use these terms exactly; do not substitute near-synonyms.

- **Module** — anything with an interface and an implementation. Scale-agnostic: a function, a package, or a tier-spanning slice. _Avoid:_ unit, component, service.
- **Interface** — everything a caller must know: the signature plus invariants, ordering constraints, error modes, required configuration. _Avoid:_ API, signature (both too narrow).
- **Implementation** — what sits behind the interface. _Avoid:_ guts, internals.
- **Depth** — leverage at the interface: how much behaviour a caller exercises per unit of interface learned. A deep module hides a lot behind a small interface.
- **Seam** — where you can alter behaviour without editing in that place; the location where an interface lives. _Avoid:_ boundary (overloaded with bounded context).
- **Adapter** — a concrete thing that satisfies an interface at a seam. _Avoid:_ wrapper, shim.
- **Leverage** — what callers get from depth.
- **Locality** — what maintainers get from depth: change, bugs, and verification concentrate in one place.
- **Deep module** — small interface, large implementation. The default goal.
- **Shallow module** — the interface is nearly as complex as the implementation; complexity leaks to every caller. _Avoid:_ pass-through helpers.

## Maintaining this file

1. Coin the term in code and here in the same change.
2. One line per term; link the doc that owns the detail instead of growing entries.
3. If this file and the code disagree, one of them is wrong — fix it in the same change.
4. Reviewers: flag domain terms that appear without an entry here.
<!-- oo:glossary:end -->
