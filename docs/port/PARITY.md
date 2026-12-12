# pyne-zig parity — parity report of record

**Status (2026-12-04): 0.1.0 tagged — `v0.1.0`; registry complete
at 942 of 942 implemented (0 missing, 0 stubs, 0 out-of-scope, 0
host-dependent).** The engine gate is green on both surfaces (291/291 tests,
51/51 build steps, debug + ReleaseSafe). The smoke corpus was **waived by the
owner for 0.1.0** (explicit waiver, not met); the clean-clone verification
passed on the tagged tree. See **Release-bar checklist**. The lexer,
parser, AST, unparser and evaluator skeleton (E0) are in place; E1a added the
first production builtin wave (all 25 `math.*` registry names,
`runtime.error`, bare `iff` / `string`); E1b finishes the scalar core: all 19
`str.*`, all 26 `color.*` (including bare `color`), all 14 `input.*`
(E1b's 13 plus `input.enum` with Phase 5a's enum declarations), bare `na` / `nz`, the
three `plot.linestyle_*` names, and `array.from` (now the mutable array
constructor the `str.join` golden rows need). E2 adds the fourteen bare time intrinsics
(`timenow`, `time_close`, `time_tradingday`, `year`, `month`, `weekofyear`,
`dayofyear`, `dayofmonth`, `dayofweek`, `hour`, `minute`, `second`,
`last_bar_index`, `last_bar_time`) plus the bare scalar tail `offset` and
`max_bars_back`. E3a adds the core `request.*` provider seam:
`request.security` (same-symbol chart-TF passthrough plus provider HTF
alignment with `gaps_on/off` and `lookahead_on/off`),
`request.security_lower_tf` (provider lower-TF bars as one tuple per chart
bar), and `request.seed` (deterministic SplitMix64 reseed). E3b adds the
seven fundamental requests (`request.dividends`, `request.earnings`,
`request.splits`, `request.financial`, `request.quandl`, `request.economic`,
`request.currency_rate`) answered by the provider's `FundamentalFn` hook, and
`request.footprint` answered by the `FootprintFn` hook. E4a adds the first 27
`ta.*` names: the moving averages (`sma`, `ema`, `rma`, `wma`, `vwma`, `hma`,
`dema`, `tema`, `alma`, `swma`, `kama`), lag/accumulation operators
(`change`, `mom`, `roc`, `cum`), crossing operators (`cross`, `crossover`,
`crossunder`), and window ops (`highest`, `lowest`, `highestbars`,
`lowestbars`, `sum`, `range`, `stdev`, `dev`, `variance`). E4b adds the next
20 `ta.*` names: volatility (`atr`, `tr`), stateful predicates (`barssince`,
`valuewhen`, `rising`, `falling`), window statistics (`median`, `mode`,
`percentrank`, `percentile_linear_interpolation`, `percentile_nearest_rank`,
`linreg`, `cog`), oscillators (`rsi`, `macd`, `stoch`), and bands (`bb`,
`bbw`, `kc`, `kcw`). Each is a per-call-site incremental state machine
matching PYNE's bar-mode paths, so two textual calls own two independent
states and the interpreter and IR share one state through the stable
call-site id. E4c lands the remaining 33 standard `ta.*` names: volume and
accumulation series (`obv`, `accdist`, `ad`, `vpt`, `pvt`, `nvi`, `pvi`,
`wad`, `wvad`, `iii`), oscillators (`wpr`, `cci`, `mfi`, `cmo`, `tsi`, `ao`,
`aroon`, `uo`, `kst`, `dpo`, `cmf`), trend/pattern tools (`supertrend`, `sar`,
`pivothigh`, `pivotlow`, `donchian`, `ichimoku`), anchored `vwap`, and
statistics (`correlation`, `beta`, `r_squared`, `kurtosis`, `skewness`).
`tests/ta_test3.zig` pins 177 PYNE-generated cases across seven groups (44
main, 18 `na`-source, 32 forms, 31 call-site independence, 37 edge, 10
sixty-bar windows, 5 daily VWAP), each run through both
`eval.evalBarsWithOptions` and `ir.run`. E5a adds the strategy broker: all
seven order/effect names (`entry`, `exit`, `close`, `close_all`, `order`,
`cancel`, `cancel_all`), the position/count accessors (`position_size`,
`position_avg_price`, `position_entry_name`, `opentrades`, `closedtrades`,
`closedtrades.first_index`, `eventrades`), every `opentrades.*` /
`closedtrades.*` field accessor (22), and the nine `direction.*` / `oca.*`
constants — 47 names. Market orders fill at the next bar open, brackets fill
at the touched level, OCA cancel/reduce/none is applied on fill, and
`strategy.position_size[n]` / `.position_avg_price[n]` / `.closedtrades[n]`
read end-of-bar snapshots. E5b adds the 37 strategy performance aggregates
and constants: realized/open profit and loss totals with their
percent-of-initial-capital variants, trade averages, win/loss counts (the E5a
`eventrades` accessor supplies the break-even count), the equity curve with
max drawdown/runup (currency and percent), cash, initial capital, account
currency, leverage, liquidation price, max-contracts-held,
`default_entry_qty`, the identity `convert_to_*` mocks,
and the `avg_price_*` / `fixed` / `percent_of_equity` constants. Equity is
sampled exactly where PYNE samples it (position fills, closes, and every
equity/cash/drawdown/runup read). E5c adds the six `strategy.risk.*` gates and
the three `strategy.commission.*` constants, and completes the order model:
commission (`percent`, `cash_per_order`, `cash_per_contract`), adverse
slippage in ticks, `margin_long` / `margin_short` leverage derivation,
trailing exits (`trail_price` / `trail_points` / `trail_offset`), entry
limit/stop orders, `qty_percent` partial exits, `max_fill_per_bar` partial
fills, and the raw pyramiding cap. The gates are checked at placement and
again when an entry fills: `allow_entry_in`, `max_position_size`,
`max_drawdown` (absolute/percent), `max_intraday_loss`
(percent-of-initial/cash), `max_intraday_filled_orders` and
`max_cons_loss_days`; drawdown and consecutive-loss halts are permanent,
intraday halts reset on the next UTC day. `process_orders_on_close` is
implemented to the TradingView/pyne-rust rule. `tests/strategy_test.zig` pins
30 multi-bar test scenarios: 14 E5a, 2 E5b and 14 E5c; the E5c tests cover 26
PYNE probe runs generated from the 0.7.6 interpreter, and every scenario runs
through both surfaces with a field-for-field ledger comparison. E6a adds the
mutable `array.*` core: `src/value.zig` gains the arena-owned mutable `Array`
handle (assignment aliases; `array.copy` / `concat` / `slice` are shallow),
and `src/array.zig` implements 40 registry names: construction and size
(`new`, `size`), mutation (`push`, `pop`, `get`, `set`, `clear`, `remove`,
`insert`, `fill`, `reverse`, `sort`), accessors (`copy`, `includes`,
`indexof`, `lastindexof`, `concat`, `slice`, `first`, `last`, `sort_indices`,
`binary_search`, `binary_search_leftmost`, `binary_search_rightmost`),
predicates (`range`, `every`, `some`, `abs`, `standardize`), and statistics
(`percentile_linear_interpolation`, `percentile_nearest_rank`, `percentrank`,
`variance`, `stdev`, `avg`, `sum`, `min`, `max`, `median`, `mode`).
`array.from` now constructs the mutable array type. `tests/array_test.zig`
pins 219 E6a PYNE probe rows (166 construction/mutation/aliasing/statistics
rows plus 53 edge/coercion rows) through both `eval.evalBarsWithOptions` and
`ir.run`; E9c2 grows the table to 288 rows with 69 tail probes for the four
array kernels, sixteen constructors and eleven `plot.style_*` constants. E6b adds the
mutable `map.*` core and the seven array object constructors. `src/value.zig`
gains the arena-owned `Map` handle (insertion-ordered entries; assignment
aliases; `map.copy` shallow) and `MapKey`, the canonical key type: `int`,
non-integral `float`, `string`, and `na` (`None`), with `bool` folding to
`int` and integral floats folding to `int`, matching Python dict key equality.
`src/map.zig` implements the eleven registry names (`new`, `put`, `get`,
`remove`, `clear`, `copy`, `contains`, `keys`, `values`, `size`, `put_all`).
`map.keys` / `map.values` return fresh mutable arrays in insertion order;
`map.copy` is shallow; equality is identity (PYNE's `Map` defines no
`__eq__`); `str(map)` is `map(N)`. `map.put` / `map.put_all` hard-fail on a
non-map receiver (one diagnostic plus `na`, where PYNE raises); every other
verb is soft. The seven array object constructors (`array.new_line`,
`new_label`, `new_box`, `new_polyline`, `new_linefill`, `new_table`, and the
dotted `array.new_chart.point`) are aliases of `array.new`, matching PYNE's
`_builtin_array_new_empty`. `tests/map_test.zig` pins 107 PYNE probe rows
(47 core, 20 key/copy/put_all, 31 receiver/return/arity, 9 constructor) plus
4 NaN-key divergence probes through both surfaces. Typed constructors
(`array.new_float`, …), the camelCase aliases (`array.newfloat`, …),
`array.join`, `array.shift`, `array.unshift` and `array.covariance` remain
out of scope. E6c adds the mutable `matrix.*` core. `src/value.zig` gains the
arena-owned `Matrix` handle: a row-major `f64` grid where `int`, `float` and
`bool` cells widen to `f64` and `na` is NaN; assignment aliases the handle and
`matrix.copy` is the deep-copy escape hatch. `src/matrix.zig` implements 40
registry names: construction/shape (`new`, `rows`, `columns`,
`elements_count`), element access (`get`, `set`, `row`, `col`), copy/fill,
aggregates (`sum`, `avg`, `min`, `max`, `median`, `mode`, `trace`),
element-wise arithmetic (`diff`, `mult`, `sum` with two arguments),
transpose, the three predicates (`is_square`, `is_zero`, `is_identity`),
structural mutation (`add_row`, `add_col`, `remove_row`, `remove_col`,
`swap_rows`, `swap_columns`, `reshape`, `concat`, `submatrix`, `reverse`,
`sort`), and hand-rolled linear algebra (`det` LU, `inv` Gauss-Jordan, `pinv`
one-sided Jacobi SVD with numpy's `rcond = 1e-15`, `rank` row echelon with
numpy's `max(m, n) * eps * max|a|` tolerance, `kron`, `pow`). No external
linear-algebra dependency is used. `tests/matrix_test.zig` pins 290
PYNE-generated probe rows covering all 40 names, including known-answer
matrices, identity/inverse round-trips, empty matrices, `na` receivers, ragged
row/column diagnostics, singular inverses, fractional/bool/string coercions,
`na` cells, and identity equality, plus five engine-divergence tests (f64
cells, `matrix.get` returning a float, the non-numeric-cell diagnostic, the
1,000,000-cell cap, and `pinv` of an empty matrix). E6d completes the
`matrix.*` surface with the last 34 registry names in `src/matrix.zig`: the
row/column/all aggregates (`sum_all`, `avg_all`, `min_all`, `max_all`,
`sum_row`, `sum_col`, `avg_row`, `avg_col`, `min_row`, `min_col`, `max_row`,
`max_col`), the mode family (`mode_all`, `mode_row`, `mode_col`), the copy/fill
line verbs (`copy_row`, `copy_col`, `fill_row`, `fill_col`), `fill_diagonal`,
`reverse_rows`, `reverse_cols`, `sort_indices`, sample `variance` / `stdev`
(`ddof = 1`, `f128` accumulation), the symmetric Jacobi `eigenvalues` /
`eigenvectors` (ascending values, sign-normalized unit columns), and seven new
predicates (`is_antidiagonal`, `is_antisymmetric`, `is_binary`, `is_diagonal`,
`is_stochastic`, `is_symmetric`, `is_triangular`). `tests/matrix_test.zig`
grows to 525 PYNE-generated probe rows — 290 E6c + 235 E6d — covering all 74
names through both `eval.evalBarsWithOptions` and `ir.run`, plus the E6c
divergence tests. E7a adds the drawing objects: five `chart.point.*`
factories, the 23 `line.*` registry names (including `line.set_xloc` and the
`line.fill` linefill alias) and all 28 `label.*` names. `src/value.zig` gains
the arena-owned mutable `DrawingRecord` (line/label/linefill payloads) and the
immutable `ChartPoint`; `src/drawing.zig` implements the 56 registry names.
A handle aliases its record exactly like Pine assignment, so `line.set_*` and
`label.set_*` mutate in place, while `line.copy` / `label.copy` allocate
independent records. Records append to `EvalOutput.drawings` in creation order
and are the whole observable surface: there is no rendering, no host export and
no GC cap. `line.all` / `label.all` return fresh mutable arrays of live
(non-deleted) handles in creation order. `tests/drawings_test.zig` pins 58
PYNE-generated probe rows plus record-field checks through both
`eval.evalBarsWithOptions` and `ir.run`.

E7b completes the drawing surface: all 31 `box.*`, 14 `polyline.*`, 6
`linefill.*` and 26 `table.*` registry names (77 names) in `src/drawing.zig`.
`src/value.zig` extends the arena-owned mutable `DrawingRecord` with
`BoxData`, `PolylineData` and `TableData`/`TableCellData` payloads plus the
`Value.box` / `.polyline` / `.table` handles; a handle aliases its record
exactly like Pine assignment, `box.copy` / `polyline.copy` allocate
independent records, and `*.all` returns fresh mutable arrays of live handles
in creation order. Tables keep insertion-ordered cells keyed by
`(row, column)` and a merged-range list, but expose one uniform
`(column, row)` argument order across the whole `table.cell*` family (see
Known divergences). `tests/drawings_test.zig` grows to 108 PYNE-generated
probe rows — 58 E7a + 50 E7b (24 box, 11 polyline, 5 linefill, 10 table) —
through both `eval.evalBarsWithOptions` and `ir.run`, comparing each surface
with PYNE, the two surfaces with each other, and `EvalOutput.drawings`
record-for-record.

E8a adds the host-adjacent record surface. The nine `ticker.*` names are pure
symbol-string builders in `src/builtins.zig`: `ticker.new` (trimmed
`PREFIX:TICKER` join, one-argument full-symbol shorthand, `symbol=` kw),
`ticker.modify` (replace/keep rules), `ticker.inherit` (one/two-argument
forms), `ticker.standard`, and the five chart-type builders
(`heikinashi`/`kagi`/`linebreak`/`pointfigure`/`renko`, including
`pointfigure`'s legacy boxsize and full source forms). PYNE returns a
`TickerInfo`; the engine has no metadata carrier, so session/adjustment/style/
source/reversal fields are bound exactly like the Python signature and then
dropped — every builder returns `str(TickerInfo)`. `alert(message, freq?)`
records a triggered alert into `EvalOutput.alerts` after PYNE's frequency
gating (`freq_all` always fires; `once_per_bar` / `once_per_bar_close` dedupe
by `(message, freq)` per bar). The three `alert.freq_*` names are the
canonical value strings (`all`, `once_per_bar`, `once_per_bar_close`), not
callables. `log.info` / `log.warning` / `log.error` record
`EvalOutput.logs` entries with the level, bar index and
`format_log_message` text (`{0}` format, printf `%s`, or space-join); the
engine never writes a console or file. Bare `log` is PYNE's **math-log
alias** from `numeric.py`, not a logger, and is registered as such.
`alertcondition` is a separate registry name; E9c2 registers it separately (no
scope creep in E8a). `tests/host_test.zig` pins 49 PYNE-generated ticker strings
plus the alert/log record tables (gating, message stringification, frequency
normalization, named-argument merge, format fallbacks) through both surfaces
and compares the records field-for-field. The builtin golden registry pin
moved to 574 at E8a.

E8b adds the seventeen `footprint.*` / `volume_row.*` names behind the
provider seam. `request.footprint` now returns a `Footprint` value: the
hook's rows are copied into the run arena as `VolumeRow` records (provider
order preserved), and `src/footprint.zig` derives the aggregates and the
`poc`/`vah`/`val` row indices once at construction, never per call.
`footprint.rows` returns a fresh mutable array of `.volume_row` values
aliasing the footprint's own records; `footprint.poc` / `footprint.vah` /
`footprint.val` return the derived row; the eight `volume_row.*` accessors
read a row, with `has_buy_imbalance` / `has_sell_imbalance` as strict
majorities. `src/value.zig` gains the arena-owned `VolumeRow` and `Footprint`
records and the `footprint` / `volume_row` value kinds; `Footprint` /
`VolumeRow` test equality is field-wise (`Value.eql`), PYNE-dataclass style.
`tests/host_test.zig` pins eight E8b tests through both
`eval.evalBarsWithOptions` and `ir.run` with a deterministic mock provider:
the aggregates and the default 70% / 50% value areas, the POC tie-break toward
the lower-priced row, all eight `volume_row.*` accessors over five rows,
`footprint.rows` aliasing plus the no-provider / empty-rows `na` cases,
`get_row_by_price` containment, boundaries, coercion and `na` cases, the
wrong-receiver diagnostic-plus-`na` table, and the five-row imbalance truth
table. PYNE values are pinned by hand-computed aggregates (160/80/80/240 over
the five-row fixture); the footprint names have no PYNE golden rows, so E8b
adds no `.tsv` files. The builtin golden registry pin moved to 591 at E8b.

E9a adds the 40 PYNE extension `ta.*` names, from `ta.acceleration_factor`
through `ta.market_condition`. The family is PYNE-specific, not TradingView
reference indicators: the documented heuristics are ported literally,
hardcoded constants included (`fear_greed_index`, `market_condition`, the
economic proxies, the intelligent-strategy synthesizer). Stateful kernels own
one incremental state machine per call site in `src/ta.zig`, shared by the
interpreter and the IR; non-incremental dict-returning handlers surface as
tuples in Python dict-insertion order, the same rule E4c used for
`ta.donchian` / `ta.ichimoku`. `ta.dmi` returns `[+DI, -DI, ADX]` with its ADX
leg running the standalone `ta.adx` kernel on its own call-site state.
`tests/ta_test4.zig` pins 82 PYNE-generated columns (73 numeric, 9 string) over
a 20-bar synthetic OHLCV series through both `eval.evalBarsWithOptions` and
`ir.run`; every column is compared with PYNE and the two surfaces with each
other, with `tol = 1e-12` on the `pow`/`sqrt`/`log` columns and `1e-15` on
`ta.emv`, and exact comparison everywhere else. The test-local `plot` harness
is not a production builtin and is not counted by the manifest.

E9b completes the `ta.*` namespace with the remaining 45 PYNE extension
names, from `ta.market_structure_pivot` through `ta.zigzag`. The ports follow
PYNE's `TechnicalAnalysisMixin` MRO rather than the shadowed definitions:
`advanced.py` shadows `economics.py` / `strategies.py` / `oscillators.py` for
`mean_reversion_score`, `momentum_divergence`, `momentum_filter`,
`multi_timeframe_signal`, `order_flow_imbalance`, `smart_money_flow`,
`stochrsi`, `volume_momentum`, the `volume_profile_*` family, `volume_thrust`,
`trend_confirmation_score` and `market_structure_pivot`; `basic.py` shadows
`common.py` for `max`, `min`, `pivot_point_levels` and `zigzag`. `ta.willr` is
PYNE's alias of `ta.wpr` and dispatches to the same kernel.
`ta.parkinson(high, low)` is `na` on every bar because PYNE 0.7.6 wraps a bare
series in a one-element list whose last sample is not numeric; the Zig handler
keys the same rule on the evaluator's `bareSeriesArg` flag. The legacy
four-argument `ta.pivot_point_levels(high, low, close, is_traditional)` returns
its dict as a tuple in insertion order (`pivot, r1, s1, r2, s2, r3, s3`), and
`ta.signal_confluence` returns the neutral tuple `(0, 0.0, "neutral")` for
every Pine argument because PYNE accepts only a Python dict and Pine has no
dict literal. `tests/ta_test5.zig` pins 115 PYNE-generated columns — 103
numeric and 12 string — over the same 20-bar synthetic OHLCV series through
both `eval.evalBarsWithOptions` and `ir.run`, comparing each surface with PYNE
and the two surfaces with each other. `ta.*` is complete at 165 of 165.

E9c1 registers the 190 bare v3/v4 builtin spellings as dispatch aliases.
`src/aliases.zig` holds the alias table, built from the alias bucket of
`parity/bare-aliases.tsv` (99 new rows; `log` was already the math-log alias)
plus 91 bare legacy names whose `ta.<name>` target is implemented (`cmo` and
`dev` appeared in both source sets and are counted once; `ad` targets
`ta.accdist`, and `willr`/`wpr` both target `ta.wpr`). Registration binds each bare spelling to the **same handler
object** as its namespaced target, matching PYNE's `_build_builtin_map()`; no
formula is duplicated. Per-call-site series state keys off `CallSite.id`, not
the registry name, so a bare call and a namespaced call keep independent state
that evolves identically on identical input, and the interpreter and IR share
the registry and the state. `tests/alias_test.zig` proves both layers: all 190
rows resolve to the target's function pointer, and 60 sampled cases (19
`math.*`, 29 `ta.*`, 4 `str.*`, 5 `ticker.*`, 3 `request.*`) run once bare and
once namespaced in one script through both `eval.evalBarsWithOptions` and
`ir.run` — diagnostics empty, bare equal to namespaced on every bar of each
surface, and eval equal to IR (the `request.*` cases are `na` without a
provider). At E9c1, bare names were 214 of 240: the 190 E9c1 aliases plus the
24 prior bare names. The 26 remaining bare names (`alertcondition`, `barcolor`,
`bgcolor`, `bool`, `box`, `fill`, `fixnan`, `float`, `hline`, `indicator`,
`int`, `label`, `library`, `line`, `plot`, `plotarrow`, `plotbar`,
`plotcandle`, `plotchar`, `plotshape`, `strategy`, `study`, `table`,
`tickerid`, `time`, `timestamp`) were the E9c2 bare-name batches. The E9c1
builtin golden registry pin was 866. E9c2 closes the bare-name set: **240 of
240 bare names; the 25-name tail below completes the E9c2 registry.** Phase 5a
adds enum declarations and `input.enum`, closing the manifest at 942 of 942.

E9c2 registers the 26 bare names E9c1 left as three batches. The first batch
is the casts / identity casts / time group (`bool`, `box`, `fixnan`, `float`,
`int`, `label`, `line`, `table`, `tickerid`, `time`); the second is the
plot/alert family (`alertcondition`, `barcolor`, `bgcolor`, `fill`, `hline`,
`plot`, `plotchar`, `plotshape`); the third is the declaration forms
(`indicator`, `library`, `plotarrow`, `plotbar`, `plotcandle`, `strategy`,
`study`, `timestamp`). Bare names are now 240 of 240. `tests/declarations_test.zig`
pins the registry identities and the PYNE behaviour on both surfaces: `bool`'s
exact string truthiness (no trim), `int`'s truncation with out-of-range and
infinite diagnostics, `float`'s trimmed parse and int/bool widening, `time`'s
bar open (the fixed-width UTC bucket math is pinned in `src/declarations.zig`),
`fixnan`'s last-non-`na` carry per call site, `tickerid`'s `prefix:ticker`
split, the identity casts, the record-only
plot family (a series or OHLC tuple recorded in `EvalOutput.plots` plus the
returned plot-column int; no rendering), `alertcondition`'s per-bar
title+message fire key, and the declaration forms (`strategy(...)` applies its
settings to the ledger; `indicator` / `study` / `library` record nothing).
Backend phase 3a-2 extends the plot record with the capture fields the host
response packer needs — `kind` (the plot family), `color`, `linewidth`
(PYNE's `_as_int(v, 1)` coercion) and the wire `style` — and aligns the
`plot` title default with PYNE's `_builtin_plot` capture: an omitted `title=`
records the **empty** string (the host packer turns it into `plot_<index>`),
where the engine previously recorded `"plot"` and could not distinguish an
omitted title from an explicit `title="plot"`.

The E9c2 tail declares the 24-name batch. Four `array.*` kernels:
`array.covariance` (biased-population default, `biased=false` sample, legacy
length third argument, `na` skipped, fewer than two pairs → `na`),
`array.join` (default/`na` separator is empty, non-string separators are
stringified, `na` elements join as empty text), `array.shift` (removes and
returns the first element; empty or `na` receiver → `na`) and `array.unshift`
(prepends in place and returns the array). The sixteen typed/camelCase
constructors (`array.new_bool` … `array.new_color` and `array.newbool` …
`array.newlinefill`) register as aliases of `array.new`, PYNE's
`_builtin_array_new_empty`; the type tag is unobservable until typed arrays
exist. The four `plot.style_*` constants `plot.style_area`,
`plot.style_areabr`, `plot.style_circles` and `plot.style_columns` return the
`"style_*"` string in both the bare value and call forms.
`tests/array_test.zig` grows to 288 PYNE-generated rows with the tail probes.
The 26 bare names and the 24-name tail close the bare-name set and the
array/plot tail; the 25-name tail below completes the E9c2 registry, and
Phase 5a's enum declarations close the manifest at 942 of 942.

The E9c2 25-name tail declares the 25 registry names that had been registered
but not yet declared: the seven remaining `plot.style_*` constants
(`cross`, `histogram`, `line`, `linebr`, `stepline`, `stepline_diamond`,
`steplinebr`), the fifteen `timeframe.*` names, the two `syminfo.*` accessors,
and `strategy.opentrades.capital_held`. All 25 are
implemented and declared in `parity/engine_supported.txt`: the style constants
return their `"style_*"` strings in both the bare value and call forms;
`timeframe.*` ports `_period_flags`, `in_seconds` / `from_seconds` and `change`
(UTC calendar for `D`/`W`/`M`, fixed-width UTC buckets otherwise);
`syminfo.prefix` / `ticker` read `eval.Options.chart_symbol` (default `"AAPL"`)
or an explicit `tickerid`/`symbol` and split on the first colon only; and
`strategy.call` dispatches `strategy.opentrades.capital_held` as open notional
divided by leverage (`leverage <= 0` → `1`). `tests/tail25_test.zig` pins all
25 names through both `eval.evalBarsWithOptions` and `ir.run`, comparing each
surface with the PYNE 0.7.6 expectations and the two surfaces with each other.
The evaluator's binary-op path already goes through `value.binaryOpAlloc`, so
`+` soft-concatenates when either side is a string or color (Python-style
stringification of the other scalar) and `*` repeats a string/color by an
integer or bool count; the allocation-free `value.binaryOp` remains the numeric
core. Previously a string `+` fell through to `na`.

Phase 5a closes the registry. `evalStmt.EnumDef` binds an enum declaration to
an ordered member map — PYNE's plain `dict` — so `Enum.member` is a dict
lookup and `str(Enum)` is the Python dict repr. A member without a value binds
the symbolic string `"Name.member"`; a member with `= value` binds that
expression's declaration-time value, with duplicate names updating the first
slot like Python dict assignment. Comparing two enum declarations compares
their member maps order-insensitively (Python `dict ==`), while a symbolic
member is a string (`Direction.Up == "Direction.Up"`) and an explicit member
compares as its declared value (`Direction.Flat == 0`). Like PYNE's
`_pine_defs_locked`, the declaration locks after the first bar: later bars
reuse the first binding instead of re-evaluating it. `input.enum(defval, …)`
returns `defval` unchanged — title/options/overrides are host UI metadata this
engine does not model. `tests/enum_test.zig` pins 23 probe rows (including a
missing-member diagnostic) plus the first-bar lock through both
`eval.evalBarsWithOptions` and `ir.run`. The registry is complete at 942 of
942.

Phase 5b completes the IR language surface. `type Name` declarations parse to
`Stmt.TypeDef` and bind a `TypeObject` under the name; `Name(...)` and
`Name.new(...)` construct a reference-semantics `UdtInstance` in field order,
keyword arguments bind by name, a missing field takes its declaration default
(or `na`), and instances support field read, write and augmented assignment
(`p.x`, `p.x =`, `p.x :=`, `p.x +=`) plus dataclass-style `P(x=1)` rendering.
A type body is field declarations only; a bad field or default records one
diagnostic and skips that field (pyne-rust aborts the run). `export type`,
`export enum` and `export x` append deduped `(name, kind)` records to
`EvalOutput.exports`, with `ExportKind.type` for type and enum declarations and
`ExportKind.variable` for assignments. `for … in …` iterates arrays with a
single-name target or `[index, value]`, and maps with `[key, value]` in
insertion order; `break` and `continue` work, `na` is zero iterations, the
iterable is snapshotted at entry, and a non-iterable or a single-name map
target records one diagnostic and returns `na`. The 97 bare legacy names from
pyne-rust `ir_legacy_40a.rs` lower through the same shared registry handler on
the IR surface as the interpreter (including the `box` / `fixnan` / `tickerid`
trio), all 190 `aliases.table` rows share their target handler object, and a
qualified `legacy.ao(...)` is an unknown function on both surfaces — no
`legacy.*` namespace is invented. Collection literals are PYNE arrays: `[a, b]`
evaluates to the mutable array value (PYNE `LiteralEvaluator.visit_Tuple`
returns a Python list; pyne-rust maps `Expr::Tuple` to `Value::Array`), while
`.tuple` is reserved for multi-value builtin returns. `tests/ir_language_test.zig`
pins 11 type cases, 23 for-in cases, 5 for-in diagnostics, the export records,
8 type diagnostics, the 97-name legacy battery and the 190 alias identities
through both `eval.evalBarsWithOptions` and `ir.run`, then sweeps
`tests/golden/eval/builtins.tsv` (244/244) and `scalar.tsv` (169/169) through
both surfaces, comparing values, diagnostics and spans, plots and exports.

This file is the parity report of record; the machine-checked classification is
`parity/gaps.json`.

- SoT: the PYNE Python package (`pynescript` 0.7.6,
  `BuiltinEvaluator._build_builtin_map()` — **942 registered builtins**) and its
  ANTLR grammar. Where pyne-zig and PYNE disagree, that is a bug — or a
  documented deliberate divergence (see **Known divergences**). The
  `pyne-rust` implementation is the porting reference, not a second source of
  truth. When this document and PYNE disagree, pyne-zig is wrong; fix the doc.
- Machine-checked classification: `parity/gaps.json`, gated by
  `scripts/parity_manifest.py --check`, wired into `scripts/verify.sh` as the
  artifact step. Current output:
  `OK_parity_manifest total=942 implemented=942 stub=0 missing=0
  host_dependent=0 out_of_scope=0`. The registry carries all 942 names, and
  every one is implemented; `input.enum` landed with Phase 5a's enum support.
- Roadmap: `docs/port/PLAN.md`.
- Scope: this report covers the **engine only**; backend parity (API surface,
  request/response schemas, streaming behavior) will be reported separately
  once that phase is planned.

## Headline numbers

| Metric | Target | Current (2026-12-04) |
|---|---|---|
| PYNE 0.7.6 registered builtins | **942** | 942 (registry snapshot) |
| Implemented | **942** | **942** |
| Missing | **0** | 0 |
| Stubs | **0** | 0 |
| Out of scope | **0** | 0 (no overrides seeded; every name in scope) |
| Host-dependent | **0** | 0 (host seams, e.g. `RequestProvider`, are engineering, not exclusions) |
| `math.*` | **25 of 25** | **25** (E1a) |
| `str.*` | **19 of 19** | **19** (E1b) |
| `color.*` (+ bare `color`) | **26 of 26** | **26** (E1b) |
| `input.*` (+ bare `input`) | **14 of 14** | **14 of 14** (E1b's 13 plus `input.enum`, Phase 5a) |
| `plot.linestyle_*` | **3 of 3** | **3** (E1b) |
| `plot.style_*` | **11 of 11** | **11** (E9c2: 4 in the 24-name tail — `area` / `areabr` / `circles` / `columns` — plus the 7 in the 25-name tail: `cross` / `histogram` / `line` / `linebr` / `stepline` / `stepline_diamond` / `steplinebr`) |
| `runtime.*` | **1 of 1** | **1** (`runtime.error`, E1a) |
| Bare time intrinsics + `offset`/`max_bars_back` | **16 of 16** | **16** (E2) |
| `timeframe.*` | **15 of 15** | **15** (25-name tail; `_period_flags`, `in_seconds` / `from_seconds`, `change`; chart timeframe from `eval.Options.chart_timeframe`) |
| `syminfo.*` | **2 of 2** | **2** (25-name tail; `syminfo.prefix` / `ticker` read `eval.Options.chart_symbol`, default `"AAPL"`) |
| Bare names | **240 of 240** | **240** (190 E9c1 aliases + the 24 prior + the 26 E9c2 bare names: `iff`, `string`, `na`, `nz`, `color`, `input`, `alert`, `log`, the 16 E2 names, and the E9c2 casts/plot/declaration set) |
| `array.*` | **68 of 68** | **68** (`array.from` + 40 E6a core names + 7 E6b object constructors + 4 E9c2 kernels + 16 typed/camelCase constructors) |
| `ta.*` | **165 of 165** | **165** (E4a: 27 moving averages/lag/crossing/window ops; E4b: 20 volatility, predicates, window statistics, oscillators, bands; E4c: 33 volume/oscillator/trend/pattern/vwap/stats; E9a: 40 PYNE extension heuristics, `acceleration_factor` … `market_condition`; E9b: the remaining 45 extension names, `market_structure_pivot` … `zigzag`, completing the namespace) |
| `strategy.*` | **94 of 94** | **94** (E5a: 7 effects, 16 position/count/constant names, 22 open/closed trade accessors — 47; E5b: 37 performance aggregates and constants; E5c: 6 risk gates + 3 commission constants; the bare `strategy(...)` declaration is implemented, and the 25-name tail dispatches `strategy.opentrades.capital_held` as open notional / leverage) |
| `map.*` / `matrix.*` | **11 of 11** / **74 of 74** | **11** (E6b) / **74** (E6c core + E6d tail) |
| `chart.point.*` | **5 of 5** | **5** (E7a) |
| `line.*` | **23 of 23** | **23** (E7a; includes `line.set_xloc` and the `line.fill` alias) |
| `label.*` | **28 of 28** | **28** (E7a) |
| `box.*` | **31 of 31** | **31** (E7b) |
| `polyline.*` | **14 of 14** | **14** (E7b) |
| `linefill.*` | **6 of 6** | **6** (E7b) |
| `table.*` | **26 of 26** | **26** (E7b) |
| `ticker.*` | **9 of 9** | **9** (E8a; string builders, no `TickerInfo` metadata) |
| `alert` + `alert.freq_*` | **4 of 4** | **4** (E8a; record-only, PYNE frequency gating) |
| `log` + `log.*` | **4 of 4** | **4** (E8a; bare `log` is the math alias, dotted names record-only) |
| `footprint.*` | **9 of 9** | **9** (E8b; POC/VA derived at build, not feed-stored) |
| `volume_row.*` | **8 of 8** | **8** (E8b; strict-majority imbalances) |
| `request.*` | **11 of 11** (host `RequestProvider` seam) | **11** (E3a: `security`, `security_lower_tf`, `seed`; E3b: `dividends`, `earnings`, `splits`, `financial`, `quandl`, `economic`, `currency_rate`, `footprint`; E8b: `footprint` returns a `Footprint` value) |
| Golden parity (lexer/AST/unparse) | all checked-in goldens green | 14/14 lexer, 30/30 parser, 36/36 unparse |
| Builtin eval goldens | all supported rows green on both surfaces | **240/240** PYNE-pinned rows (interp + IR); the Phase 5b differential sweep covers all 244 rows; 4 `unsupported_by_pyne` pinned by unit tests; 0 out of scope |
| Test suite | green, incl. ReleaseSafe run | green (debug + ReleaseSafe; 291/291 tests, 51/51 build steps; both surfaces) |
| Smoke corpus | green on ≥ 2 machines or CI | not re-materialized — **waived by the owner for 0.1.0** (explicit, not met) |

Bare math aliases (`abs`, `max`, `sqrt`, …) are separate registry names; E1 did
not count them, and E9c1 now registers them as dispatch aliases of their
`math.*` targets. The alias table covers `math.*`, `ta.*`, `str.*`, `ticker.*`
and `request.*`; E9c2 registers the remaining 26 bare names, so bare names are
240 of 240. `input.enum` is registered in Phase 5a: `evalStmt.EnumDef` binds the
declaration to an ordered member map, and the handler returns the `defval`
member unchanged (title/options/overrides are host UI metadata). `parity/overrides.tsv`
carries no seeded rows.

## Release-bar checklist (0.1.0)

Mapped to `docs/port/PLAN.md` §8. **Met** means the requirement is satisfied in
this checkout; **Open** means it is not and is still being worked; **Waived**
means the owner explicitly accepted the gap for 0.1.0 in writing — a waiver is
not a Met. The checklist is otherwise binary: no partial credit. PLAN.md §8 item
6 is split below into docs sync (6) and the release tag (7).

| # | Requirement (PLAN.md §8) | Status | Evidence / note |
|---|---|---|---|
| 1 | Phases 1–5 complete; Phase 4 complete (no wave descoped) | **Met** | Front end, evaluator, all 942 builtins and IR completion (5a/5b) landed. Phase 5c is the JIT memo: `docs/port/JIT-DECISION.md` — deferred, no code; owner sign-off is tracked as row 9. |
| 2 | Zero unclassified names in `parity/gaps.json` | **Met** | `parity_manifest.py --check`: `total=942 implemented=942 stub=0 missing=0 host_dependent=0 out_of_scope=0`, exit 0. |
| 3 | Smoke corpus re-run green on ≥ 2 machines or in CI | **Waived by owner for 0.1.0** (explicit, not Met) | The corpus was not re-materialized; there is no pyne-zig smoke run. The owner chose to tag 0.1.0 without it and recorded the waiver on 2026-12-04; it stays a post-0.1.0 item. |
| 4 | `PARITY.md` counts match the manifest exactly (942/942), no stubs | **Met** | Headline table above: 942 implemented, 0 missing, 0 stubs. |
| 5 | `./scripts/verify.sh all` green on a clean clone, plus ReleaseSafe | **Met** | `./scripts/verify.sh` and `zig build -Doptimize=ReleaseSafe test` run from a fresh `git clone` of the tagged commit; log attached to the release card. |
| 6 | Docs updated in the same release: README, PARITY, CHANGELOG, okf | **Met** | README status, this report, CHANGELOG 0.1.0 and `okf/log.md` updated in this change. |
| 7 | Plan marked implemented with the release tag | **Met** | Annotated `v0.1.0` tag at the tagged release commit (2026-12-04); `docs/port/PLAN.md` is marked implemented with that tag. |
| 8 | No public "Pine v6 compatible" claim | **Met** | README says "Not TradingView certified; partial where documented"; no compatibility claim. |
| 9 | Phase 5c JIT memo owner sign-off | **Met** | `docs/port/JIT-DECISION.md` records the deferral and the no-code decision; owner signed 2026-12-04. |

## Verification

The release-candidate gate is green on 2026-12-04 (51/51 build steps,
291/291 tests, debug + ReleaseSafe):

```text
zig fmt --check .                             # exit 0
zig build test                                # exit 0 (51/51 steps, 291/291 tests)
zig build -Doptimize=ReleaseSafe test         # exit 0 (51/51 steps, 291/291 tests)
# Phase 5b IR differential sweep: builtins.tsv 244/244, scalar.tsv 169/169
python3 scripts/parity_manifest.py --check    # implemented=942 missing=0, exit 0
python3 scripts/builtin_golden.py --check     # OK_builtins_goldens cases=244, exit 0
python3 scripts/eval_golden.py --check        # OK_eval_goldens cases=169, exit 0
python3 scripts/ast_dump.py --check           # exit 0
python3 scripts/unparse_golden.py --check     # exit 0
./scripts/verify.sh all                       # exit 0
```

The clean-clone `verify.sh all` + ReleaseSafe run passed on the tagged tree;
the log is attached to the release card.
`tests/golden/eval/builtins.tsv` and `scalar.tsv` are byte-identical copies of
the pyne-rust files (sha256 checked when copied); the Python `--check` scripts
regenerate them from PYNE and therefore prove they were not hand-edited.
`tests/builtin_golden_test.zig` drives every supported row (240 of 244) through
`eval.evalBarsWithOptions` **and** `ir.run` and compares exact values; the four
`unsupported_by_pyne` rows are pinned by unit tests. Phase 5b's differential
sweep in `tests/ir_language_test.zig` runs **all** 244 `builtins.tsv` rows and
**all** 169 `scalar.tsv` rows through both surfaces and compares the surfaces
value-for-value, including diagnostics and spans, plots and exports. The sweep
proves interpreter/IR agreement; it does not pin the scalar rows against PYNE
expectations (the evaluator's scalar surface is still narrower than the table,
notably color comparison), which is why both checks exist. The TSV stays in
place so the Python regeneration check runs from day one.

`tests/matrix_test.zig` pins 525 PYNE-generated `matrix.*` probe rows — 290
E6c + 235 E6d — through both `eval.evalBarsWithOptions` and `ir.run`,
comparing each surface with PYNE and the two surfaces with each other. The
table covers all 74 names, including known-answer matrices, identity/inverse
round-trips, empty matrices, `na` receivers, ragged row/column diagnostics,
singular inverses, fractional indices, bool/string coercions, `na` cells,
identity equality, the row/column/all aggregates and mode family, the
copy/fill line verbs, `fill_diagonal`, `reverse_rows`/`reverse_cols`,
`sort_indices`, sample `variance`/`stdev`, the seven E6d predicates, and
symmetric `eigenvalues`/`eigenvectors` (eigenvalues compared after
`array.sort` because numpy's order is unspecified). Five E6c
engine-divergence tests pin the f64 cell model, the float `matrix.get`/`row`
result, the non-numeric-cell diagnostic, the 1,000,000-cell cap, and `pinv` of
an empty matrix; the E6d divergences (non-symmetric and 0x0 eigen diagnostics,
eigenvalue ordering, eigenvector sign, variance/stdev rounding) are recorded
in **Known divergences**.

`tests/drawings_test.zig` pins 108 PYNE-generated drawing probe rows — 58
E7a (15 `chart.point.*`, 24 `line.*`, 19 `label.*`) and 50 E7b (24 `box.*`,
11 `polyline.*`, 5 `linefill.*`, 10 `table.*`) — through both
`eval.evalBarsWithOptions` and `ir.run`, comparing each surface with PYNE, the
two surfaces with each other, and `EvalOutput.drawings` record-for-record
(creation order, ids, fields). Record-model checks pin PYNE's positional
argument order, `line.copy` dropping `force_overlay`, `line.set_xloc` storing
only its second argument, `line.fill` referencing the two line records,
deleted handles staying readable, `label.set_size` versus
`label.set_text_size`, `label.copy` preserving `force_overlay`,
`chart.point.new` leaving `index` unset while `chart.point.now` supplies the
current bar, and the E7b records: `box.copy` dropping `force_overlay` and
text styling, `box.set_lefttop` / `box.set_rightbottom` storing both
coordinates or neither, `polyline.copy` allocating a fresh points slice,
`polyline.get_points` on a deleted polyline returning empty, table cell
storage and insertion order, `table.cell` returning `na`, `table.merge_cells`
ranges (and silent drops), and the `*.all` filters dropping deleted handles
in creation order.

`tests/host_test.zig` pins E8a's host-adjacent surface in eight tests through
both `eval.evalBarsWithOptions` and `ir.run`: 49 PYNE-generated `ticker.*`
cases (`str(TickerInfo)` expectations covering `ticker.new` joins, one-argument
shorthand, trimming and `symbol=` kwargs, the five chart-type builders,
`ticker.modify` replacement/keep rules, and `ticker.inherit` /
`ticker.standard`), 10 arity/type failure cases (one diagnostic plus `na` on
each surface, with the two diagnostics compared), the `alert` gating table over
three bars (`freq_all` always fires; `once_per_bar` and `once_per_bar_close`
dedupe by `(message, freq)` per bar), the alert message-stringification /
frequency-normalization / named-argument tables, and the `log.*` format table
over two bars (`{0}` / `{}`, printf `%s` / `%f`, `{{` escapes, `na`, and
space-join). Each surface is compared with the PYNE expectation and the two
surfaces are compared record-for-record (`EvalOutput.alerts` /
`EvalOutput.logs`, including bar index, level and text); bare `log` is pinned
as the math-log alias with no records.

The manifest gate passing is not a pass on parity by itself: 942 of 942
implemented is the registry-complete state, but the 0.1.0 release bar
(`docs/port/PLAN.md` §8) still requires the full gate suite and docs sync. An
empty or partial implementation is not a pass.

`tests/time_intrinsics_test.zig` drives four pinned UTC bars (1970-01-01,
2000-02-29, 2023-11-14 22:13:20, 2024-01-07 09:00) through both
`eval.evalBarsWithOptions` and `ir.run`: all ten calendar fields, `time_close`,
`time_tradingday`, `last_bar_index`/`last_bar_time`, pinned `timenow`, history
(`year[1]`), headless placeholders, `offset` (scalar and series, positional and
named), and `max_bars_back`. Every expected value is compared on both surfaces
and the surfaces are compared to each other.

`tests/request_test.zig` drives a deterministic in-memory `RequestProvider`
with two symbols (`BTCUSD`, `ETHUSD`) at two higher timeframes (`5`, `15`)
plus one-minute lower-TF bars. It asserts all four `gaps` × `lookahead`
combinations, positional and named merge arguments, same-symbol chart-TF
passthrough with and without a provider, foreign `na` without a provider,
lower-TF tuples (including an empty bucket), and `request.seed` determinism
(including the omitted-seed `0` default). Every case runs through both
`eval.evalBarsWithOptions` and `ir.run`; the outputs are compared value-for-
value and the surfaces are compared to each other.

The E3b cases extend the same mock provider with recording `FundamentalFn`
and `FootprintFn` hooks. They assert the PYNE defaults reach the hook
(financial `REVENUE`/`FY`, quandl `EIA/PET_RWTC_D`/`Value`, economic
`US`/`UNRATE`, currency_rate `USD/EUR` with an upper-cased pair), named and
positional argument forms for every fundamental, both hooks returning no
data (`na`), `request.footprint` answering a `Footprint` value (provider rows copied
into the arena; aggregates and the `poc`/`vah`/`val` indices derived at build
time), the `num_ticks`
default (100), `va_percentage` default (70) and clamp to `[0, 100]`,
`num_ticks` capped at 1000 with whole-number validation (`0`, `2.5`, `1001`
each yield `na` plus exactly one diagnostic), and `no provider` / empty-rows
`na` for all eight requests.

`tests/ta_test.zig` pins 71 PYNE-generated `ta.*` cases on a 20-bar synthetic
OHLCV series. The table is split into five groups: the 27 main kernels, 18
`na`-source cases (a ternary that feeds `na` on part of the series), 11
argument-form cases (period-only, named arguments, three-argument `vwma`),
5 call-site-independence cases (two identical `ta.sma` calls, a scaled source,
and early/late conditional calls), and 10 edge cases (zero/negative/one
periods). Every group runs through `eval.evalBarsWithOptions` and `ir.run`;
each plot column is compared with the PYNE value and the two surfaces are
compared value-for-value. A test-local `plot` harness records columns through
`Context.addPlotValue`; it is not a production builtin and is not counted by
the manifest.

`tests/ta_test2.zig` does the same for E4b: 122 PYNE-generated cases split
into 31 main kernels, 21 `na`-source cases, 17 argument-form cases, 13
call-site-independence cases, and 40 edge cases (zero/negative/one periods,
`na` lengths, negative/oversized `valuewhen` occurrences, never-true
`barssince`, flat `stoch` windows). The multi-output handlers (`ta.macd`,
`ta.bb`, `ta.kc`) are exercised through Pine tuple destructuring, pinning
`[macd, signal, hist]` and `[middle, upper, lower]` field order. `ta.stoch`'s
scalar `%K` form is pinned; the legacy 5-argument list form is asserted to
produce one diagnostic and `na` (see Known divergences). Every group runs
through both surfaces and compares each plot column against PYNE and the two
surfaces against each other.

`tests/ta_test3.zig` does the same for E4c: 177 PYNE-generated cases split into
44 main kernels, 18 `na`-source cases, 32 argument-form cases, 31
call-site-independence cases, 37 edge cases, 10 sixty-bar-window cases, and 5
daily VWAP cases. The multi-output handlers (`ta.aroon`, `ta.supertrend`,
`ta.donchian`, `ta.ichimoku`, `ta.vwap` bands) are exercised through Pine tuple
destructuring, pinning field order; the legacy 4-argument `ta.wpr`/`ta.cci`
quirk rows are omitted (see Known divergences). Every group runs through both
surfaces and compares each plot column against PYNE and the two surfaces
against each other.

`tests/ta_test4.zig` pins the 40 E9a extension kernels through 82
PYNE-generated columns — 73 numeric and 9 string — over a 20-bar synthetic
OHLCV series. Every column is generated from PYNE 0.7.6
(`Runtime.run(..., mode="interpret")`) and checked on both
`eval.evalBarsWithOptions` and `ir.run`, with each surface compared with PYNE
and the two surfaces with each other. The table covers the incremental
kernels (`acceleration_factor`, `adx`/`dmi`, `atr_normalized`, `bb_pct`,
`comovement`, `cumulative_delta`, `klinger`, `market_condition`, …), the pure
heuristics with their hardcoded constants (`fear_greed_index`,
`intelligent_strategy_synthesizer`, the economic proxies), and the tuple
handlers (`breakout_detection`, `advanced_breakout_detector`, `atr_stop`,
`breakeven_level`, `contrarian_signal`, `dmi`, `double_top_bottom`, …) through
Pine tuple destructuring. Numeric columns whose PYNE path uses `pow` / `sqrt` /
`log` compare with `tol = 1e-12`, `ta.emv` with `1e-15`, and every other
column exact; `ta.dmi`'s ADX leg is pinned equal to the standalone `ta.adx`
column. The test-local `plot` harness is not a production builtin and is not
counted by the manifest.

`tests/strategy_test.zig` pins 30 multi-bar strategy test scenarios generated
from the PYNE 0.7.6 interpreter (`Runtime.run(..., mode="interpret")`) over
fixed synthetic OHLCV arrays. The 14 E5a scenarios cover next-open entry/close,
pyramiding to the cap with VWAP merging, opposite-entry reversal, limit and
stop bracket fills with OCA cancellation, resting-entry cancel, OCA
cancel/reduce/none, break-even `eventrades`, direction/OCA constants, `[n]`
history on `position_size` / `position_avg_price` / `closedtrades`, open-trade
accessors (entry data, MAE/MFE, live profit), and closed-trade accessors (both
sides, comments, extremes, profit).

The two E5b scenarios pin all 37 performance aggregates and constants:
realized/open profit and loss totals and their percent-of-initial-capital
variants, trade averages, win/loss counts (with the E5a `eventrades`
break-even count), the equity curve with max drawdown/runup (currency and
percent), equity/cash/initial capital/account currency, leverage and margin
liquidation price, max contracts held (all/long/short), the sizing modes
(`default_entry_qty`,
`convert_to_account` / `convert_to_symbol` identities, `fixed` /
`percent_of_equity`), and the `avg_price_futures` / `avg_price_inverse` /
`avg_price_stock` variants. The first E5b scenario exercises the default
1,000,000 USD account with pyramiding off; the second pins a 50,000 EUR
account at 5x leverage so `cash`, the liquidation price and
`default_entry_qty` are read under non-default settings.

The 14 E5c scenarios cover 26 probe runs: the three commission models
(`percent`, `cash_per_order`, `cash_per_contract`), `allow_entry_in`,
`max_position_size`, `max_drawdown` absolute and percent, the fill-time
drawdown gate, `max_intraday_loss` percent and cash, `max_intraday_filled_orders`
with the next-UTC-day reset, `max_cons_loss_days`, long/short/activation/limit
trailing exits, the short bracket, entry limit and stop orders, `qty_percent`,
multi-bar OCA reduce, the raw pyramiding cap, `max_fill_per_bar` partial fills,
slippage, and `margin_long` leverage/cash/liquidation. Expectations are
PYNE-generated: the scripts omit the `strategy(...)` declaration and the Zig
run pins the same settings through `eval.Options.strategy`, the documented
host seam.

Each scenario runs through `eval.evalBarsWithOptions` and `ir.run`; every plot
column is compared with the PYNE value and the two surfaces are compared
bar-for-bar, then the two final ledgers are compared field-for-field (position,
open/closed trades, pending orders, aggregates, the equity curve extremes and
history buffers). A test-local `plot` harness records columns and is not a
production builtin.

## Known divergences

Each entry is deliberate, documented, and owned by the slice that introduced
it. pyne-rust's divergences are not inherited silently; they are re-adjudicated
against PYNE.

| Area | Divergence | Behavior |
|---|---|---|
| `math.random` | PYNE delegates to Python's unseeded global `random`; the engine uses one deterministic SplitMix64 stream per run, seeded by `eval.Options.random_seed` (default `0x5EED5EED5EED5EED`). | Same script + bars + seed gives the same sequence in the interpreter and the IR, and on repeat runs. `math.random()` → `[0,1)`, one arg → `uniform(0,max)`, two or more → `uniform(min,max)` with extras ignored (PYNE's handler ignores extras). |
| `math.round`, `math.floor`, `math.ceil`, `math.sign` | PYNE returns arbitrary-precision Python ints; the engine's integer value is `i64`. | In-range results match exactly (banker's rounding, decimal precision included). Out-of-`i64` results become `na` plus one diagnostic, never a panic or a wrapped value. |
| `math.sum`, `math.avg` | PYNE accepts real `array.*` values and Python lists. | The engine supports the scalar/multi-argument forms, `[a, b, …]` array literals (the mutable array value since Phase 5b), and `math.sum(array, length)` / `math.sum(series, length)`. `math.avg` follows PYNE's loose numeric coercion and `math.sum` reuses the array sum kernel. |
| `runtime.error` | PYNE logs and raises `RuntimeError`, aborting the bar. | The engine records one diagnostic per call site and returns `na`; execution continues. This is the engine-wide "diagnostics, not exceptions" policy. |
| Transcendentals | Zig's f64 compiler-rt `exp`/trig can differ from the system libm CPython uses by one ulp. | `exp`, `log`, `log10`, `sin`, `cos`, `tan`, `asin`, `acos`, `atan` are evaluated at `f128` and rounded once to `f64`, which reproduces the PYNE golden values. Two-argument `math.log` keeps CPython's f64 `log(n)/log(base)` formula (with `log2`/`log10` special cases). This is an implementation technique, not an observed value divergence. |
| `str.match` | PYNE uses Python `re.search`; no regex engine is vendored. | The pattern is matched as a literal substring. Any regex metacharacter (`. ^ $ * + ? { } [ ] \ | ( )`) produces one diagnostic and `na` instead of a silent literal answer. Golden rows (`world` hit, `z` miss) match PYNE. |
| `str.format_time` | PYNE applies replacement tokens sequentially with `str.replace`; pyne-rust uses a single-pass tokenizer. | The engine reproduces PYNE's sequential order (including the quirk where a replacement value containing a later token is itself replaced). IANA timezone names are not resolved (no tzdata); they fall back to UTC, which is PYNE's `zoneinfo`-failure path. UTC/GMT and fixed `GMT±N`/`UTC±N` offsets are supported. |
| `str.tostring` | PYNE falls back to Python's full `format(value, spec)` mini-language when the second argument is not a Pine number pattern. | Pine number patterns (`#`, `0`, grouping, `%`, `volume`/`percent`/`mintick`/`price`) match PYNE exactly. The fallback supports `d`/`x`/`X`/`o`/`b` for integers and `.Nf`/`.Ne`/`.Ng`/`f`/`e`/`g`/`%` for floats; any other spec falls back to `str(value)` instead of Python's full grammar. |
| Unicode case | `str.upper` / `str.lower` need full Unicode case mapping; Zig std has only ASCII. | `src/unicode_case.zig` is generated from CPython 3.14.10 (`unicodedata` 16.0.0, the same Unicode version as the lexer tables) and includes multi-character expansions (`ß` → `SS`, `ﬁ` → `FI`) and the Final_Sigma context rule (`ΟΣ` → `ος`). |
| Color text | PYNE `Color.__str__` is `#RRGGBBAA` uppercase; `#rrggbb` literals are plain strings in PYNE. | Color values (named constants, `color.new`, `color.rgb`, `color.from_gradient`) stringify as PYNE `Color.__str__`. Color literals keep their source text. `tests/builtin_golden_test.zig` canonicalises both to the TSV's lowercase 6/8-digit form before comparison; this is a representation normalization, not a value divergence. |
| `array.from` | E1 returned an immutable tuple; E6a returns the mutable array value. | `array.from(a, b, …)` constructs a fresh arena-owned mutable array (shallow element handles). `str.join`, `math.sum` and `math.avg` accept it; `array.*` mutation is in place. Since Phase 5b, `[a, b, …]` literals construct the same mutable array value; the tuple value remains only for multi-value builtin returns (e.g. `ta.macd`), never for a literal. |
| `str.split` | PYNE returns a mutable array; the engine still returns an immutable tuple. | `str.split` results remain read-only tuples after E6b. Element values and string rendering match PYNE; converting the result to the mutable array value is deferred to a later slice. |
| `array.*` hard errors | PYNE raises `ValueError`/`TypeError` on `remove`/`insert`/`fill` bad indices, `first`/`last` empty arrays, non-numeric percentile elements, a non-callable `some` predicate, and non-array receivers for the hard kernels. | The engine records one diagnostic per call site and returns `na`; execution continues. Soft kernels (`size`, `get`, `set`, `push`, `pop`, `clear`, `copy`, `concat`, `slice`, `reverse`, `sort`, `sort_indices`, statistics) return `na` without a diagnostic for an `na` receiver, matching PYNE. `tests/array_test.zig` pins the split across 288 probe rows. |
| `array.new_*` typed constructors and camelCase aliases | PYNE has dedicated handlers (`array.new_float`, `array.new_int`, …) carrying a type tag, plus camelCase aliases (`array.newfloat`, `array.newline`, …) for the object constructors. | E6b registers the seven snake_case/dotted object constructors as aliases of `array.new`; E9c2 registers the five typed constructors and the eleven camelCase aliases the same way (PYNE's `_builtin_array_new_empty`). The type tag is unobservable because the engine has one untyped array value; the generic `array.new<float>(n)` form parses and runs through the same handler. |
| `map.*` key canonicalization | PYNE keys are Python `dict` keys, so `bool`, `int`, and integral `float` compare equal (`True == 1 == 1.0`) and `str` keys are distinct from numeric keys. | The engine canonicalizes to `MapKey`: `bool` folds to `int`, integral floats fold to `int`, non-integral/out-of-range floats stay `float`, strings and colors compare by bytes, and `na` is its own key. `map.put(m, 1, …)` is found by `map.get(m, 1.0)` and `map.get(m, true)`; `map.get(m, "1")` is distinct. |
| `map.*` `na` key | PYNE `None` is a legal `dict` key. | The engine stores it as the `MapKey.none` variant: `map.put(m, na, v)`, `map.get(m, na)`, `map.contains(m, na)` and `map.remove(m, na)` work, and `map.keys(m)` renders the key as `None`. |
| `map.*` NaN key | PYNE accepts a NaN key (a Python `dict` can hold it, though a fresh NaN only matches by identity). | The engine rejects NaN keys in every verb with one diagnostic and `na`; the map is unchanged. This is a deliberate safety divergence because a fresh NaN can never match a stored NaN by value. `tests/map_test.zig` pins put/get/contains/remove. |
| `map.*` equality | PYNE's `Map` defines no `__eq__`, so two maps are equal only when they are the same object. | `Value.equals` / `compare` use pointer identity for maps: `m == m` is true, `map.new() == map.new()` is false, and `map.copy(m) == m` is false even with equal entries. |
| `map.*` repr | PYNE `str(Map)` / `repr(Map)` is `map(N)`. | The engine renders maps as `map(N)` in `string`, `str.tostring`, and list/tuple repr; entry contents are never printed. |
| `map.*` hard receivers | PYNE's `_expect_map` raises for a non-map, non-`na` receiver in `map.put` / `map.put_all`. | The engine records one diagnostic and returns `na`; `na` receivers are silent no-ops. Every other `map.*` verb is soft: a non-map receiver returns `na` without a diagnostic, matching PYNE's `_coerce_optional_map`. `tests/map_test.zig` pins the split. |
| `map.keys` / `map.values` | PYNE returns fresh Python lists (mutable). | The engine returns fresh mutable array values in insertion order; mutating the returned array does not change the map. |
| `input.source` | PYNE returns a series object for built-in source names; the E1 evaluator is scalar. | `input.source('close'/'open'/'high'/'low'/'volume'/'hl2'/'hlc3'/'ohlc4'/'tr')` returns that source's current-bar sample. Unknown names return the default string unchanged (PYNE's context-miss fallback). |
| `enum` declarations | PYNE's `visit_EnumDef` binds a Python `dict`; a missing member raises `ValueError` (`Enum member 'X' not found in enum`), an unsupported body statement calls `_error`, and an explicit member whose expression evaluates to `None` falls through its `if value is not None` guard to the symbolic string. | The engine binds the same ordered member map and reproduces symbolic/explicit values, duplicate updates and the first-bar lock. A missing member records one diagnostic and returns `na`; an unsupported body statement is the same one-diagnostic-and-continue path (engine-wide diagnostics-not-exceptions policy). An explicit `na` member value binds `na`, not the symbolic string — the one value edge this row records. `tests/enum_test.zig` pins the missing-member case on both surfaces. |
| `input.enum` | PYNE applies a host override for the input title (`_resolve_override`) and records input metadata (title, options, tooltip, group, …) for the host UI. | The engine returns `defval` unchanged: it has no input-override or input-metadata surface, so `title` / `options` and the remaining arguments are accepted and dropped; `input.enum()` with no arguments returns `""`, matching PYNE's default. `tests/enum_test.zig` pins the default, named and positional forms. |
| `type` declarations | PYNE's `visit_TypeDef` registers a `UserDefinedType` (typed fields, defaults evaluated at declaration time, methods) and locks declarations after the first bar; pyne-rust's `TypeDef` / `UdtInstance` is the porting model. | The engine binds a `TypeObject` with declaration-order fields; defaults are validated at declaration (literal, signed literal, or a builtin name such as `math.pi`) and evaluated at construction time. `Name(...)` and `Name.new(...)` are equivalent, instances are reference values, and field assignment mutates in place. The declaration re-binds each bar (pyne-rust's behavior), type methods are out of scope, and an invalid body or default records one diagnostic and skips that field instead of aborting the run. `str(T)` is `<type T>` and `str(instance)` is the dataclass-style `P(x=1)`. `tests/ir_language_test.zig` pins 11 cases and 8 diagnostics on both surfaces. |
| `for … in …` | PYNE soft-fails a non-iterable (and strings/bytes/dicts) to zero iterations, binds a `(key, value)` tuple to a single-name map target, accepts tuple targets longer than two (missing slots become `None`), and iterates matrix rows. | The engine follows pyne-rust's stricter contract: a non-iterable or a single-name map target records one diagnostic and returns `na`, the destructuring target must be exactly `[index, value]` / `[key, value]` names, and matrix iteration is not implemented. Arrays and maps are snapshotted at entry, `na` is zero iterations, and `break` / `continue` work. `tests/ir_language_test.zig` pins 23 cases and 5 diagnostics on both surfaces. |
| Bar time units | PYNE's runtime stores bar times as milliseconds internally (`_timestamp_to_ms` multiplies values below `1e11`). The engine's `eval.Bar.time`, every time-intrinsic result, and every `request.*` bucket time are **epoch seconds**. | Calendar decomposition is identical because the same instant is decomposed. Time arguments follow PYNE's rule: `abs(ts) < 1e11` is seconds, larger values are milliseconds, so `year(1700000000)` and `year(1700000000000)` both yield 2023. `time`, `time_close`, `timenow`, `last_bar_time`, and `time_tradingday` return seconds. |
| `timenow` host seam | PYNE resolves `timenow` from host context, then `last_bar_time`, then the current bar `time`, then the wall clock. | The engine captures one run clock at `run()` start: `eval.Options.timenow` when the host pins it, otherwise `time_intrinsics.nowSeconds()` (POSIX realtime, `0` on Windows). It never changes per bar; tests pin `Options.timenow` for determinism. |
| `time_close` timeframe form | PYNE accepts `time_close(timeframe, session, timezone, bars_back)` and computes a coarser bucket end. | E2 implements the bare form only (`next bar open; last bar open + one day`). An argument call records one diagnostic and returns `na`; it is not silently approximated. The timeframe form is a separate slice. |
| `max_bars_back` | PYNE records the declaration for the host; evaluation history is otherwise unbounded within available bars. | The declaration has no runtime effect in the engine (series history is evaluator-managed, default 1000). It validates arity 1–2 and returns `na`, matching PYNE's `None` result. |
| `request.*` provider seam | PYNE reads `context['data_provider']` / `data_feed` and, without a host chart identity, can fall back to legacy mock OHLCV. | The engine has one host seam, `eval.Options.request_provider` (a `RequestProvider` function-pointer vtable). No provider means `na`, never fabricated bars. Provider bars and chart alignments are cached per run in the evaluator arena. |
| `request.security` | PYNE re-evaluates allowlisted `ta.*` and offset expressions on HTF bars, and resamples chart OHLCV for same-symbol coarser requests without a provider. | E3a accepts `expression` as an OHLCV field string (`open/high/low/close/volume/time`, aliases, and `hl2`/`hlc3`/`ohlc4`/`hlcc4`); a non-string expression passes through only for same-symbol + chart TF. Same-symbol coarser requests use the provider when wired, otherwise `na`. The `time` field is the bucket's epoch-seconds start; PYNE's provider path returns its internal calendar bucket id for bare `D/W/M`. |
| `request.security_lower_tf` | PYNE returns a mutable Python list and has mock intrabar fallbacks. | The engine returns the tuple value (E6a adds mutable arrays but does not change this seam) and never invents intrabars: no provider is `na`; an empty bucket is an empty tuple. |
| `request.seed` | PYNE seeds Python's global `random` (and numpy) with `int(seed)`; non-integer seeds use the per-process randomized `hash()`. | The engine reseeds its deterministic SplitMix64 stream; non-integer seeds use FNV-1a so repeat runs are identical. `math.random` draws from the same stream on both surfaces. |
| `request.*` fundamentals | PYNE passes the host hook's value through verbatim (any Python object reaches the script); a raising hook is caught and falls back to `na`. | The engine narrows the hook's answer to `f64`; `null` or a `NaN` is `na`. Non-numeric host values cannot cross the seam. `fetch_fundamental` is consulted per call site per bar — see the next row. |
| `request.currency_rate` | PYNE prefers a live FX pair ticker (`fetch_latest_ticker("USD/EUR")`) before the fundamental hook. | The engine has no ticker hook in the provider seam, so the pair is always answered by the fundamental hook (a host with a live pair returns it there). The pair symbol (`USD/EUR`) and both legs are upper-cased; `from_currency`/`to_currency` default to `USD`/`EUR`. |
| `request.footprint` | PYNE returns a `Footprint` object (consumed via `footprint.*`) and, with no host feed, synthesizes random mock rows. | The engine returns a `Footprint` value built from the provider's rows: rows are copied into the run arena unchanged (provider order preserved) and the aggregates plus `poc`/`vah`/`val` indices are derived once at build. No provider or an empty row set is `na`; no data is invented. `num_ticks` must be a whole number in `1..1000` (PYNE is unbounded and would raise on a fraction); `va_percentage` is clamped to `[0, 100]` (PYNE stores it verbatim); invalid `num_ticks` yields `na` plus one diagnostic. |
| `footprint.*` / `volume_row.*` POC and value area | PYNE's mock feed stamps `is_poc`/`is_vah`/`is_val`/`is_imbalance` flags on each row and the `Footprint` stores `poc_row`/`vah_row`/`val_row`; the aggregates are stored on the record too. | The provider seam carries only `(up_price, down_price, buy_volume, sell_volume)`, so the engine derives everything at build time: POC is the row with the greatest `buy+sell` (ties go to the lower-priced, first provider-order row); the value area takes rows in descending total-volume order (stable, so ties keep provider order) until their running sum reaches `va_percentage`% of the total, and **always selects at least one row** — a zero-volume footprint still yields `poc`/`vah`/`val` at the first row instead of `na`; `vah` is the highest `up_price` and `val` the lowest `down_price` among the selected rows. A provider that disagrees with the derivation is not consulted. |
| `volume_row.has_buy_imbalance` / `has_sell_imbalance` | PYNE requires the feed-side `is_imbalance` flag **and** a strict volume majority (`buy > sell` for buy). | The engine has no flag on the seam, so strict majority alone decides (`buy > sell` / `sell > buy`); NaN volumes never qualify. PYNE would answer `false` whenever the flag is absent even under a majority. |
| `footprint.*` / `volume_row.*` wrong receiver | PYNE's handlers return `0.0` / `False` / `[]` / `None` silently for a non-footprint argument to `footprint.*` or a non-row argument to `volume_row.*`. | The engine records one diagnostic per call site and returns `na` (execution continues), per the engine-wide diagnostics-not-exceptions policy. |
| `footprint.rows` | PYNE returns `list(footprint.rows)` — a fresh Python list of the row objects. | The engine returns a fresh mutable array whose elements point at the footprint's own arena-owned row records. Mutating the array never mutates the footprint, and rows are shared, so `footprint.rows(fp)[0]` and `footprint.poc(fp)` observe the same record. |
| `footprint.get_row_by_price` price argument | PYNE runs `float(price)`: numeric strings are accepted, anything else raises `TypeError`. | The engine returns `na` for a non-numeric or missing-but-invalid argument; numeric strings are coerced with `float()` semantics (whitespace-tolerant, sign/exponent, `inf`/`nan`, underscores stripped), and bools coerce as 1/0 — matching PYNE's Python `float()` on the cases the engine models. `bool` is accepted where PYNE's `float(True)` is 1.0. |
| `request.*` provider caching | — | E3a's `request.security` bars and chart alignments are cached per run; the E3b fundamental and footprint hooks are not cached — they are called once per call site per bar. Hosts must keep hooks cheap and deterministic within a run. |
| `ta.sum` | PYNE's `ta.sum` delegates to `math.sum`, whose window is strict: any `na` sample poisons the whole window. | The engine reproduces the strict rule (and additionally treats an IEEE NaN sample as `na` for this kernel); `period <= 0` returns `na` plus a diagnostic instead of raising. `tests/ta_test.zig` pins the `na_sum` column. |
| `ta.change` / `ta.mom` | PYNE's lag window preserves NaN and returns a NaN result when the sample is NaN; only a `None` sample yields `na`. | The engine preserves NaN in the lag window and returns a float NaN for a NaN sample, so it does not silently convert NaN to `na` inside the kernel. The test comparison maps NaN to the `null` domain because PYNE's JSON generator cannot emit NaN. `length == 0` returns `0.0` when the source is defined (NaN counts as defined); a negative length returns `na`. |
| `ta.cum` | PYNE treats `na` and NaN samples as a zero contribution to the running total. | The engine matches: `ta.cum` never returns `na` once it has run; an all-`na` series accumulates `0.0`. `tests/ta_test.zig` pins the `na_cum` column. |
| `ta.kama` | PYNE's one-argument form `ta.kama(source)` has no length and soft-returns `na` in bar mode. | The engine returns `na` for the source-only form instead of raising or inventing a default length; `length < 1` is also `na`. `fast`/`slow` default to 2/30, matching PYNE. |
| `ta.*` period-only forms | PYNE resolves an omitted source from the chart context. | `ta.highest(3)`, `ta.lowest(3)`, `ta.highestbars(3)`, `ta.lowestbars(3)`, `ta.range(3)`, and `ta.vwma(3)` read the host chart's `high`/`low`/`high`/`low`/`high+low`/`close+volume` current samples. A script-local binding named `high`, `low`, or `close` does not change the period-only form; pass the source explicitly to override. `tests/ta_test.zig` pins all six period-only columns. |
| `ta.stoch` | PYNE's registered v6 signature returns a scalar `%K`; its legacy 5-argument path consumes newest-first history lists that the scalar evaluator does not materialize. | The engine implements the scalar `%K` form (`source, high, low, length`; the period-only form reads host `close`/`high`/`low`) and the PYNE zero-range guard (`high == low` → `50.0`). A call with five positional arguments records one diagnostic and returns `na`; it never guesses or fabricates the legacy lists. `length <= 0` returns `na`. `tests/ta_test2.zig` pins the scalar form and the diagnostic. |
| `ta.donchian`, `ta.ichimoku` | PYNE's non-incremental handlers return dicts; the PYNE golden generator monkey-patches them to tuples in dict-insertion order so Pine tuple destructuring works. | The engine returns the same tuples natively: `[highest, lowest, midpoint]` and `[tenkan, kijun, senkou_a, senkou_b]`. Field order is the PYNE dict-insertion order; Senkou B is a fixed 52-bar window. `tests/ta_test3.zig` pins every field through tuple destructuring. |
| `ta.breakout_detection` bare series | PYNE's handler gates each argument with `isinstance(arg, (int, float))`; a bare series name is a `PineSeries` object, so it takes the `0.0` fallback instead of sampling the series. | The engine reproduces that split: a positional argument written as a bare series name becomes `0.0`, while a subscripted or scalar expression stays numeric. Scope is `ta.breakout_detection` only; `ta.advanced_breakout_detector` keeps its list-based PYNE path and is unaffected. |
| `ta.*` extension dict returns | PYNE's non-incremental extension handlers return dicts (`breakout_detected` / `breakout_type` / `pullback_probability`, `long_stop` / `short_stop`, …); the PYNE golden generator monkey-patches them to tuples in dict-insertion order so Pine tuple destructuring works. | The engine returns the same tuples natively, the rule E4c set for `ta.donchian` / `ta.ichimoku`; field order is the PYNE dict-insertion order. `tests/ta_test4.zig` pins every field through tuple destructuring. |
| Legacy 4-arg `ta.wpr` / `ta.cci` | PYNE's incremental 4-argument path reads a stale first-bar series sample on every bar, so its rows are constant `-50` / `0`. | The engine reads the current bar's scalars. Those PYNE-quirk rows are omitted from the `forms` group instead of being pinned as expected values; the documented scalar and period-only forms match PYNE. |
| `ta.tsi` keyword form | PYNE's list-style handler drops keyword arguments, so `ta.tsi(source=…, short=…, long=…)` raises `ValueError` before producing a value. | The engine accepts the named form (`source`/`short`/`long`, plus the `src`/`series`/`shortlen`/`longlen` aliases) and evaluates it on both surfaces with no diagnostic. This is a permissive divergence: PYNE has no value for this shape, so there is no golden row to match. |
| `ta.vwap` `na` source | PYNE collapses an `na` source to a null argument and returns `na`; with bands it has no prior tuple to reuse. | The engine carries the last VWAP (and the last band tuple when bands are requested) across `na` samples. The `na_source` group omits the PYNE-collapse row and keeps the valid na-source forms. |
| `ta.vwap` day key | PYNE bar `time` is epoch milliseconds internally. | The daily reset keys on `floor(bar_time / 86_400)` with epoch seconds; the E4c generator divides PYNE's milliseconds by 1000, so both key the same UTC day (`floor(ms / 86_400_000)` equals `floor(s / 86_400)`). No value divergence when the host supplies seconds. |
| `ta.supertrend` | PYNE itself uses the simplified band contract — `mid = (high + low) / 2`, `mid ± factor * ATR`, direction from `close >= mid` — and its docstring says this is **not** the reference Pine final-band ratchet. | The engine matches PYNE's simplified contract exactly, including a null/NaN ATR collapsing to `0.0` and a null close falling back to the current high. This row records the shared simplification against reference Pine; it is not a PYNE value divergence. |
| `ta.iii` | PYNE computes the intraday intensity index for the current bar only, not cumulatively. | The engine matches: `(2 * close - high - low) / (high - low)` for the current bar, `0` on a zero range, and `na` on an `na` input. No running sum is kept; the row is recorded because the name suggests a cumulative index. |
| `ta.correlation`, `ta.beta`, `ta.r_squared`, `ta.kurtosis`, `ta.skewness` | Python's `** 0.5` / `** 2` use `pow`; Zig uses `sqrt` / multiplication. | Values differ by at most a few ULP; the E4c cases compare these columns with `tol = 1e-12`, every other column exact. |
| `ta.parkinson` bare-series `na` | PYNE 0.7.6's handler only treats a Python `list` as a series; a bare series-backed name arrives as a `PineSeries`, is wrapped in a one-element list, and its last sample is not numeric, so `ta.parkinson(high, low)` is `na` on every bar. | The engine reproduces that result: a positional argument written as a bare series name returns `na` (keyed on the evaluator's `bareSeriesArg` flag), while an explicit scalar or list/tuple argument computes `sqrt(log(H/L)^2 / (4 ln 2))`. `tests/ta_test5.zig` pins the bare-series `na` column; `src/ta.zig` pins the scalar/list forms. This is a shared PYNE limitation, not a reference-Pine value. |
| `ta.pivot_point_levels` legacy dict form | PYNE's four-argument legacy form (`high, low, close, is_traditional`) returns a dict; the PYNE golden generator monkey-patches dict-returning handlers to tuples in dict-insertion order. The two-argument type/anchor form returns an array whose length depends on the pivot type (DeMark 3, Camarilla 9, otherwise 7). | The engine returns the same tuple natively for the legacy form — `pivot, r1, s1, r2, s2, r3, s3` — and a fresh mutable array for the type/anchor form. `tests/ta_test5.zig` pins both shapes through tuple destructuring and `array.get`. |
| `ta.signal_confluence` non-dict input | PYNE's handler accepts only a Python `dict`; Pine values are never dicts (there is no dict literal), so the neutral result is the observable behavior. | The engine returns the neutral tuple `(0, 0.0, "neutral")` for every Pine argument instead of diagnosing the type mismatch. `tests/ta_test5.zig` pins the three columns; `src/ta.zig` pins the kernel. |
| `ta.*` extension MRO shadowing | PYNE resolves same-named methods through the `TechnicalAnalysisMixin` MRO: `advanced.py` shadows `economics.py` / `strategies.py` / `oscillators.py` for `mean_reversion_score`, `momentum_divergence`, `momentum_filter`, `multi_timeframe_signal`, `order_flow_imbalance`, `smart_money_flow`, `stochrsi`, `volume_momentum`, the `volume_profile_*` family, `volume_thrust`, `trend_confirmation_score` and `market_structure_pivot`; `basic.py` shadows `common.py` for `max`, `min`, `pivot_point_levels` and `zigzag`. | The engine ports the shadowing definition — the one `Runtime.run(..., mode="interpret")` executes — not the shadowed one. `tests/ta_test5.zig` pins the resulting values for the affected names. |
| `strategy.closedtrades.exit_id` / `.exit_comment` | PYNE's interpreter leaves both fields empty (its compiler broker records the closing order's id/comment). | The engine records the closing order's base id and comment on the closed trade, preserving the entry/exit identity the E5a contract requires. `tests/strategy_test.zig` pins the engine value and calls the divergence out at the assertion. |
| `strategy.exit` trailing stops | PYNE's broker ratchets `trail_price` / `trail_points` / `trail_offset` from the bar's favorable extreme before testing the stop; `trail_points` / `trail_offset` are tick distances (`mintick`), not price points. | The engine reproduces that ratchet (long `high − offset`, short `low + offset`; `trail_price` arms the trail) and fills the stop at the ratcheted level. A bar that sets a new extreme and then trades through the new stop fills at the stop, not at the extreme. `tests/strategy_test.zig` pins long, short, activation and limit-OCA trail cases against PYNE. |
| OHLC-approximate fills | PYNE's broker has no tick stream: market orders fill at the next bar open, limit/stop orders at the touched bar price, and brackets are evaluated against the bar high/low. | The engine matches the same OHLC approximation. A gap through a limit fills at the better open; a stop fills at the stop or the worse open; the intrabar path between high and low is not modelled. This is a shared bar-resolution approximation, not a PYNE value divergence; the E5c probes pin the exact prices for the cases they cover. |
| `strategy(...)` declaration | PYNE's declaration builtin sets capital, pyramiding, qty defaults, commission, slippage, margins and risk gates, and accepts the `strategy.cash` tag. | E9c2 registers the bare declaration and applies the named settings to the per-run ledger (`initial_capital`, `currency`, `pyramiding`, `default_qty_type` / `default_qty_value`, `leverage` / margins, commission, slippage, `process_orders_on_close`, `default_max_fill_per_bar`); it returns `na`. A host can still pin the same values through `eval.Options.strategy`; the `strategy.cash` tag is unobservable (see the cash row). The dotted `strategy.opentrades.capital_held` dispatches as open notional / leverage and is pinned by `tests/tail25_test.zig`. |
| `strategy.order` partial fills / risk / commission | PYNE honours `max_fill_per_bar`, the risk gates and the three commission models on every fill. | E5c applies the per-bar budget per order id, re-checks every risk gate at placement and again when an entry fills, charges `percent` / `cash_per_order` / `cash_per_contract` commission on both entry and exit, and applies adverse slippage before tick rounding. `tests/strategy_test.zig` pins the three commission modes, partial fills, slippage and the fill-time risk gate. |
| `strategy.risk.*` day buckets | PYNE's `_day_bucket` passes small integers through, divides millisecond epochs by `86_400_000`, and second epochs by `86_400`. | The engine reproduces that rule, so `max_intraday_loss`, `max_intraday_filled_orders` and `max_cons_loss_days` roll at UTC midnight, not at an exchange session boundary. Hosts that need exchange sessions pass bucket ids as bar times or pre-bucket the bars. |
| `process_orders_on_close` | PYNE 0.7.6 has no `process_orders_on_close` model; its broker always fills market orders at the next bar open. | The engine implements the TradingView/pyne-rust rule behind `eval.Options.strategy.process_orders_on_close`: market orders placed during a bar fill at that bar's close, while resting limit/stop orders keep the next-bar rule. It is opt-in and has no PYNE oracle, so no PYNE golden row pins it. |
| `strategy.default_entry_qty` | PYNE's handler is a mock: `risk_free_capital * percent_equity/100 / 100` (it assumes a price near 100). pyne-rust implements documented percent-of-equity sizing (`equity * pct/100 * leverage / mark`). | The engine follows PYNE's mock formula exactly, with `initial_capital` as `risk_free_capital`; mark price and leverage do not enter. The E5b scenarios pin `5_000` at 50% on the 1,000,000 default account and `250` at 50% on the 50,000 account, matching PYNE. This row re-adjudicates pyne-rust in PYNE's favour; it is not a PYNE value divergence. |
| `strategy.cash`, `strategy.convert_to_account`, `strategy.convert_to_symbol` | PYNE's `strategy.cash` returns a `StrategyCashAmount` float subclass tagged `_pine_qty_type = "cash"`, which the `strategy(...)` declaration inspects to accept `default_qty_type = strategy.cash`. The `convert_to_*` handlers are identity mocks (`value * 1.0`, default `1.0`). | The engine returns plain `f64` values (`cash` = equity − capital held in open positions; `convert_to_*` = identity, default `1.0`). The declaration parses `default_qty_type` from text, so the string forms `"cash"` / `"strategy.cash"` select cash sizing; passing the `strategy.cash` value itself stringifies to a number and is ignored. No script-level value diverges otherwise. |
| `matrix.*` cells | PYNE stores arbitrary Python objects; `int` cells stay `int`, strings and UDTs are preserved. | The engine stores a row-major `f64` grid: `int`, `float` and `bool` widen to `f64`, `na` is NaN, and a non-numeric cell is one diagnostic plus NaN. Consequently `matrix.get` / `matrix.row` / `matrix.col` return floats where PYNE may return the original int or object (`1` reads back as `1.0`). `tests/matrix_test.zig` pins the float read-back and the non-numeric diagnostic. |
| `matrix.*` cell cap | PYNE has no matrix size limit (Python lists grow until memory runs out). | The engine refuses a matrix larger than 1,000,000 cells with one diagnostic and `na`; `matrix.new(1000, 1000)` is the largest accepted shape. `tests/matrix_test.zig` pins both sides of the cap. |
| `matrix.pinv` empty | PYNE delegates to numpy, whose `pinv` raises on an empty array; PYNE surfaces the error as a diagnostic. | The engine returns an empty 0x0 matrix for `matrix.pinv(matrix.new())` (documented shape divergence). Every non-empty shape matches numpy's `rcond = 1e-15` pseudoinverse. `tests/matrix_test.zig` pins the 0x0 result. |
| `matrix.kron` empty operand | PYNE calls numpy with `_as_float_grid()`; an empty grid becomes a 1-D empty array, so `np.kron` returns a `(rows, 0)`-shaped result (e.g. `2x0`). | The engine's Kronecker product is the mathematical `(a.rows * b.rows) x (a.cols * b.cols)` shape, so an empty operand yields 0x0 (or a zero-column shape when the empty operand has rows). The empty-operand shape is omitted from the PYNE table and recorded here. |
| `matrix.*` hard errors | PYNE raises `ValueError`/`IndexError`/`TypeError` for non-square `det`/`inv`/`pow`, singular `inv`, out-of-range structural indices, ragged rows/columns, invalid submatrix ranges, and non-matrix receivers for the hard kernels. | The engine records one diagnostic per call site and returns `na`; execution continues. Soft kernels (`new`, `get`, `set`, `rows`, `columns`, `elements_count`, `copy`/`fill` receivers) follow PYNE's `_matrix_or_na` split: an `na` receiver is silent, a non-matrix receiver diagnoses. `tests/matrix_test.zig` pins the split across the 525 probe rows. |
| `matrix.*` equality | PYNE's `Matrix` defines no `__eq__`, so equality is object identity. | The engine matches: `m == m` is true, `matrix.new() == matrix.new()` is false, and `matrix.copy(m) == m` is false even with equal cells. `Value.eql` remains the test-side structural comparator (same shape/cells, NaN == NaN) and is not Pine `==`. |
| `matrix.eigenvalues` / `matrix.eigenvectors` non-symmetric input | PYNE delegates to numpy's general eigensolver and silently keeps the real parts of the complex result (a rotation matrix returns `[0.0, 0.0]`). | The engine's cyclic Jacobi sweep is symmetric-only: a non-symmetric matrix records one diagnostic and returns `na` instead of fabricating digits from the real-part truncation. `tests/matrix_test.zig` pins the diagnostic. |
| `matrix.eigenvalues` order | numpy's `eig` order is unspecified (LAPACK-internal); PYNE passes it through. | The engine returns eigenvalues in ascending order. The probe compares eigenvalues only after `array.sort`, so both surfaces agree whatever numpy's order is. |
| `matrix.eigenvectors` sign | numpy/LAPACK picks each eigenvector's sign internally (an arbitrary ±1 per column); PYNE passes it through. | The engine normalizes each eigenvector column so its largest-\|component\| entry is positive; the vector is otherwise identical up to that sign. |
| `matrix.eigenvalues` / `matrix.eigenvectors` 0x0 | PYNE hands `np.array([])` to numpy, which raises `ValueError: ... 1-dimensional array given`; the runtime surfaces the error as a diagnostic. | The engine refuses before decomposing: `na` plus one diagnostic (`empty matrix is not supported`). Both surfaces report `na`; the diagnostic text and mechanism differ. `tests/matrix_test.zig` pins the 0x0 diagnostic. |
| `matrix.variance` / `matrix.stdev` rounding | PYNE computes the sample (`ddof = 1`) statistics with `statistics.variance` / `statistics.stdev`, i.e. exact rational arithmetic internally. | The engine computes the same sample statistics with `f128` accumulation and one rounding to `f64`; the result is equal in every probed case (worst case within 1 ulp). Fewer than two numeric cells return `na` on both. |
| drawing record model | PYNE keeps class-level `Line`/`Label`/`LineFill` lists and an `export_for_api` renderer; the host receives drawing payloads for chart rendering. | The engine exposes arena-owned `DrawingRecord` values through `EvalOutput.drawings` only. There is no rendering, host export, or GC cap; records append in creation order and `*.all` filters deleted handles. This is the whole observable drawing surface until a host seam is designed. |
| drawing handles and `na` receivers | PYNE's `isinstance` guards make setters/deletes on a non-handle a silent no-op, and getters soft-return `na` / `0` / `""`. | The engine records one diagnostic per call site and returns `na` when the value is not a live handle of the expected kind. `chart.point.copy` keeps PYNE's soft empty-point result because PYNE defines a value for it. |
| `line.new` positional order | PYNE's handler order is `(x1, y1, x2, y2, xloc, color, width, style, extend, force_overlay)`, not TradingView v6's `(x1, y1, x2, y2, xloc, extend, color, style, width)`. | The engine follows PYNE's handler order. Named arguments bind by name and are unaffected; positional calls match PYNE. This is the same PYNE-versus-reference divergence pyne-rust records. |
| `chart.point.new` fields | PYNE's `(time, price)` form sets `time` and `price` and leaves `index` absent; a third positional argument is ignored. | The engine stores exactly those fields: `index` is unset, so a label anchored to the point reports the time as its x. `chart.point.now` supplies the current bar's time and index; `chart.point.from_index` sets only `index`. |
| deleted drawing handles | PYNE's `isinstance` checks still succeed on a deleted object, so getters and setters keep working; only `*.all` filters deleted objects. | The engine matches: `line.delete` / `label.delete` set `deleted`, the handle stays readable and mutable, and `line.all` / `label.all` omit it. pyne-rust errors on deleted handles instead; this port follows PYNE. |
| `line.copy` / `label.copy` fields | PYNE's `line.copy` constructor omits `force_overlay` (it defaults to false); `label.copy` copies it. | The engine matches: `line.copy` drops `force_overlay`, `label.copy` preserves it. Both allocate an independent record in `EvalOutput.drawings`. |
| `line.set_xloc` arguments | PYNE's handler stores only the second argument; the reference `(id, x1, x2, xloc)` form is not interpreted. | The engine stores only argument 1 as `xloc` and leaves the endpoints unchanged. `label.set_xloc` / `label.set_yloc` store their single argument normally. |
| `label.set_size` / `label.set_text_size` | PYNE keeps `size` and `text_size` in sync on `label.new` and `label.set_size`, but `label.set_text_size` updates only `text_size`. | The engine stores both fields and reproduces the split; `label.set_size` returns `na`, `label.set_text_size` returns the label. |
| `str(line)` / `str(label)` / `str(chart.point)` | PYNE renders Python dataclass reprs. | The engine uses compact placeholders (`<line>`, `<label>`, `<linefill>`, `<chart.point>`) because record internals are engine bookkeeping, not a script-visible contract. Equality is field-wise like the dataclasses. |
| table cell coordinate order | PYNE's `table.cell` reads `(column, row)` and stores the key `(row, column)`, but its `table.cell_set_*` family reads `(row, column)` and stores `(row, column)`, so the same numeric arguments address different cells. | The engine takes the Pine `(column, row)` order uniformly across `table.cell` and every `table.cell_set_*` verb and stores cells as `(row, column)`, so `table.cell(t, 2, 1, ...)` and `table.cell_set_text(t, 2, 1, ...)` address the same cell. The probe table pins only same-family round-trips; mixing the two families is documented here instead. |
| table coordinate coercion | PYNE is inconsistent: `table.cell` coerces with `int()` and falls back to `0, 0`, the later `cell_set_*` setters call `int()` unguarded, and the earlier setters key the raw argument. | The engine applies one rule across the `table.cell*` family: `int()` coercion with a `0` fallback, so a bad coordinate addresses cell `0` instead of aborting the bar. `table.clear` / `table.merge_cells` keep PYNE's silent-ignore path for non-numeric coordinates. |
| table text-style defaults | PYNE's `table.cell_set_text_halign`, `table.cell_set_text_valign`, `table.cell_set_text_font_family`, `table.cell_set_text_formatting` and `table.cell_set_tooltip` apply `str()` to the value, so an omitted or `na` argument stores the literal string `"None"`. | The engine reproduces the quirk: those five setters store `"None"` for a missing or `na` argument, while `width`, `height`, `text_size` and the color setters keep `na` or their dataclass defaults. This is PYNE's `str(None)` behavior, not the engine's usual missing-argument default. |
| `table.cell` return value | PYNE's `table.cell` returns the mutable `TableCell` object, so `str(table.cell(...))` renders a dataclass repr. | The engine has no script-visible cell value type; `table.cell` mutates the cell and returns `na`, while `table.cell_get_text` reads it back. The cell stays reachable through the table record. |
| `box.get_*` non-handle receivers | PYNE's `box.get_left` / `get_right` / `get_top` / `get_bottom` return `0` / `0.0` for a non-`Box` argument, silently. | The engine records one diagnostic per call site and returns `na` for a non-box handle; a live or deleted box handle still reads its fields. This follows the engine-wide diagnostics-not-silent-sentinels drawing policy. |
| `table.clear` / `table.merge_cells` bad coordinates | PYNE silently returns when a coordinate is non-numeric and silently drops an overlapping merge range (its own comment: Pine errors, we drop silently). | The engine matches: `table.clear` with fewer than four coordinates clears every cell; non-numeric rectangle coordinates are ignored; `merge_cells` drops reversed or overlapping ranges without a diagnostic. These are shared soft-ignore paths, not value divergences. |
| `linefill.new` bad handles | PYNE's `linefill.new(na, na)` fabricates a `LineFill` with `line1 = None` and `line2 = None`, and any non-`Line` argument is stored as `None`. | The engine short-circuits on the first bad handle: one diagnostic and `na`, with no record appended. The two PYNE probe rows for the `na` / `na` form are therefore omitted from the 108-row table and recorded here. |
| `polyline.get_points` on a deleted polyline | PYNE returns an empty list for a deleted polyline, even though other getters on deleted drawings keep working. | The engine matches: `polyline.get_points` returns a fresh empty array when the handle is deleted; a live polyline returns its point handles in creation order. Both surfaces are pinned. |
| `ticker.*` metadata | PYNE returns a `TickerInfo` dataclass carrying prefix, ticker, session, adjustment, chart style/source and reversal fields; the symbol id is only its `__str__`. | The engine has no metadata carrier: every builder binds PYNE's parameter list exactly (including named arguments and `**kwargs`), then returns the `str(TickerInfo)` text as a plain string. Session/adjustment/style/source/reversal arguments are accepted and dropped; only the symbol text is observable. `tests/host_test.zig` pins all 49 strings. |
| `alert` delivery | PYNE records triggered alerts on the context (`get_triggered_alerts()`) and the host/TradingView delivers them; delivery is a host action. | The engine records `eval.AlertRecord` entries in `EvalOutput.alerts` (kind, bar index, message, frequency) and never sends, queues or calls out. A host that wants delivery reads the records after the run. `alertcondition` is registered separately (E9c2) and records into the same alert list with a per-bar title+message fire key. |
| `alert` `once_per_bar_close` | PYNE's close-frequency gate fires only on a confirmed bar (`barstate.isconfirmed`); `once_per_bar` fires on the first call of each bar. | The engine has no `barstate`, so every bar is treated as confirmed (PYNE's no-barstate default). `once_per_bar` and `once_per_bar_close` both dedupe by `(message, freq)` per bar, keyed per run; `freq_all` always fires. `tests/host_test.zig` pins the three-bar gating table. |
| `log.*` I/O | PYNE's `log.info` / `log.warning` / `log.error` go through Python `logging`; `get_logger().get_logs()` exposes the collected entries to the host. | The engine records `eval.LogRecord` entries in `EvalOutput.logs` (level, bar index, `format_log_message` text) and never writes a console, file or host sink. Format support is `{0}` / `{}` / `{N}` (spec ignored), printf `%s` / `%d` / `%i` / `%f` / `%%`, then space-join, matching PYNE's fallback order. |
| bare `log` | PYNE registers bare `log` as the math-log alias from `numeric.py`, not as a logger; `log(8, 2)` is `3.0`. | The engine registers bare `log` as the same math alias (shared `mathLog` kernel), so a script calling `log(...)` gets a float and records nothing; `log.info` / `log.warning` / `log.error` are the recorders. `tests/host_test.zig` pins both aliases. |
| `timestamp` | PYNE returns epoch milliseconds. | The engine returns epoch **seconds**, the engine-wide bar-time unit. Component, date-string and fixed-offset timezone forms are accepted; no IANA timezone database (named zones fall back to UTC, PYNE's `zoneinfo`-failure path). `timestamp(2021, 12, 1)` → `1638316800`; an integer argument passes through unchanged. |
| `plot*` return value | PYNE returns a `Plot` object for `plot` / `plotshape` / `plotchar` / `plotarrow` (and a 4-tuple of plot objects for `plotbar` / `plotcandle`), which `fill` consumes. | The engine records the series (or the OHLC 4-tuple) in `EvalOutput.plots` and returns the integer plot-column handle; `fill` consumes that handle. There is no script-visible `Plot` type or rendering, so the object identity and fields are unobservable. `hline` also returns the column handle. |
| `plotcandle` / `plotbar` missing OHLC | PYNE's handlers default every OHLC slot to `None` and record the tuple. | The engine matches the soft default: a missing or short argument list records a 4-tuple with `na` in each absent slot, with no diagnostic, and returns the plot-column handle. `plotcandle()` records four `na`s; `plotbar(open, high)` fills the first two slots and leaves `low` / `close` `na`. |

## Maintenance

Update this file **in the same change** that moves a registry count or adds a
divergence: flip the `current` column, regenerate `parity/gaps.json`, and keep
`--check` green. Counts may only move when the implementing slice lands and
its gate passes — never ahead of code, never in bulk. Do not reintroduce a
"missing" tally disconnected from `gaps.json`, and do not describe the port as
complete, compatible, or compatible-with-anything beyond what the 0.1.0
release bar records (`docs/port/PLAN.md` §8), including its explicit owner
waiver. The only honest status is the one in the header: **0.1.0 tagged; smoke
corpus waived; clean clone verified on the tagged tree.**
