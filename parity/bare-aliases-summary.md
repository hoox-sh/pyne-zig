# Bare v3/v4 builtin names — alias / legacy / undefined

Classification of the **195** names marked `out_of_scope` in `parity/overrides.tsv`.
Companion data: `parity/bare-aliases.tsv` (one row per name, sorted by bucket then name).

Read-only survey. Nothing was implemented, renamed, or committed.

> **2026-12-01 re-adjudication** (see `undefined-bare-names.md`): `stoch_smooth`,
> `rsi_divergence` and `momentum_divergence` moved `undefined` → `legacy` (all three are
> documented, implementable formulas — slow stochastic; RSI/price divergence; momentum/price
> divergence — PYNE's handlers are wrong for all three). `fear_greed_index` and `gamma_levels`
> stay `undefined` but are flagged **host_dependent** (real concepts; need data outside chart
> scope — CNN/alternative.me feeds and options-chain OI respectively). The other 42 undefined
> names remain `undefined` (drop). Counts below reflect the re-adjudication.

## Counts

| bucket | count |
| --- | --- |
| `alias` | 100 |
| `legacy` | 51 |
| `undefined` | 44 |
| **total** | **195** |

## Method

Three sources, cheapest first:

1. **PYNE 0.7.6 registry + handlers** — `BuiltinEvaluator._build_builtin_map()` was imported
   read-only and every one of the 195 names resolved to a live handler (all 195 are in the
   registry; none is a pure ghost entry). Handler bodies were read to separate a real formula
   from a heuristic composite.
2. **Pine v6 surface fixture** — `pynescript/tests/data/set06/indicators/2502_ind_test_ta_official_surface.pine`
   (`OFFICIAL_TA_FUNCTIONS`, 59 names; `OFFICIAL_TA_VARIABLES`, 8 names) and
   `.../3664_ind_test_official_surface.pine` (`OFFICIAL_MATH`, `OFFICIAL_STR`, `OFFICIAL_REQUEST`, …),
   frozen against the TradingView v6 docs via the `user-pinescript-docs` MCP.
   The fixture is **not exhaustive** (it omits `ta.dema`, `ta.tema`, `ta.kama`, all of which are
   certainly v6), so absence from it is a signal, not proof.
3. **Corpus usage** — 25,533 `.pine` scripts under `pynescript/tests/data` scanned twice: once
   for `<ns>.<name>` tokens (namespaced, v6-era) and once for bare `<name>(` calls (v3/v4-era).
   Every row carries both counts. Caveats: (a) a handful of corpus files are machine-rewritten
   libraries that emit names which cannot compile (`ta.stochFull`, `ta.adx`), so a namespaced
   hit is corroboration, never proof; (b) bare counts are polluted by user-defined identifiers,
   so only large counts are meaningful — `donchian()` 638, `fixnan()` 1205, `adx()` 421,
   `plotarrow()` 284, `tema()` 161 are real builtin usage, whereas `hammer()` 11 is probably a
   user function.

Two direct citations carry more weight than the rest:

- `.../3679_ind_server.pine:314` (pinescript-mcp `KNOWN_REPLACEMENTS`):
  `"ta.adx": "ta.adx() does NOT exist. Use ta.dmi(diLen, adxSmoothing) -> [diPlus, diMinus, adx]"`
  and `"ta.sum": "ta.sum() does NOT exist. Use math.sum(source, length)"`.
- `.../2469_ind_skill.pine:16`: *"a hallucinated `ta.adx()` … wastes their time"*.

## Rules used

| bucket | rule |
| --- | --- |
| `alias` | The name is the pre-namespacing spelling of a Pine v6 builtin. Target = `<ns>.<name>`; the rename is mechanical. |
| `legacy` | A real indicator/statistic/trading formula with a documented definition, but no Pine v6 `<ns>.<name>` to rename to. Needs a formula implementation, not a rename. |
| `undefined` | Not a real Pine builtin and not an established indicator: a heuristic score/classifier, a mock, a non-function, or a trivial re-expression of another builtin. Do not implement. |

Gray-zone tie-break, applied consistently: a row is `legacy` when its **primary output** is a
standard formula (auxiliary dict fields may be hardcoded, and that is noted in the row); it is
`undefined` when the primary output itself comes from hardcoded weights, thresholds or mock
constants.

## Aliases (100)

67 of the 100 targets already resolve in this engine; 33 are Pine v6 names the engine does not
implement yet (that is a `missing` gap, not a bare-name problem).

### First 20 aliases (alphabetical)

| bare | target | engine |
| --- | --- | --- |
| `abs` | `math.abs` | yes |
| `accdist` | `ta.accdist` | **no** |
| `acos` | `math.acos` | yes |
| `ad` | `ta.accdist` | **no** |
| `alma` | `ta.alma` | yes |
| `asin` | `math.asin` | yes |
| `atan` | `math.atan` | yes |
| `atr` | `ta.atr` | yes |
| `avg` | `math.avg` | yes |
| `barssince` | `ta.barssince` | yes |
| `bb` | `ta.bb` | yes |
| `bbw` | `ta.bbw` | yes |
| `cci` | `ta.cci` | yes |
| `ceil` | `math.ceil` | yes |
| `change` | `ta.change` | yes |
| `cmo` | `ta.cmo` | **no** |
| `cog` | `ta.cog` | **no** |
| `correlation` | `ta.correlation` | **no** |
| `cos` | `math.cos` | yes |
| `cross` | `ta.cross` | yes |

### Alias targets this engine does not yet provide

`ta.accdist` `ta.cmo` `ta.cog` `ta.correlation` `ta.dev` `ta.iii` `ta.kama` `ta.median` `ta.mfi` `ta.mode` `ta.nvi` `ta.obv` `ta.percentile_linear_interpolation` `ta.percentile_nearest_rank` `ta.percentrank` `ta.pivot_point_levels` `ta.pvi` `ta.pvt` `ta.rci` `ta.tsi` `ta.variance` `ta.vwap` `ta.wad` `ta.wpr` `ta.wvad` `ticker.heikinashi` `ticker.kagi` `ticker.linebreak` `ticker.pointfigure` `ticker.renko`

### Alias targets that are v6 *variables*, not functions

`ta.accdist`, `ta.nvi`, `ta.obv`, `ta.pvi`, `ta.pvt`, `ta.wad`, `ta.wvad`, `ta.iii` are called
without parentheses in v6. `ad` folds into `ta.accdist` and `vpt` into `ta.pvt` (PYNE shares one
handler each).

### Bare-call evidence for the non-fixture aliases

`dema`, `tema`, `kama` are not in the 59-name fixture (it is not exhaustive) but are Pine v6
builtins; the corpus backs them up — `dema()` 119, `tema()` 161, `kama()` 99 bare calls, and the
engine already ships `ta.dema`/`ta.tema`.

### Two aliases worth flagging

- `willr` -> `ta.wpr`: `willr` is not a Pine name at all; the engine currently ships it as
  `ta.willr`, which is also not a Pine v6 name. The v6 spelling is `ta.wpr`.
- `sum` -> `math.sum`: `ta.sum` does not exist; the v6 name is `math.sum`.

## Legacy (51)

Every row has a PYNE handler that computes a real formula. None has a confirmed v6
`<ns>.<name>`, so each needs an implementation decision rather than a rename.

Re-adjudicated on 2026-12-01 (from the undefined bucket, full evidence in
`undefined-bare-names.md`): `stoch_smooth` (Lane's slow stochastic — SMA-slowed %K/%D,
PYNE wrongly used EMA), `rsi_divergence` (ChartSchool RSI divergence definition; PYNE's
min-max rescale is not a divergence detector), `momentum_divergence` (same pivot-compare
engine on a momentum source).

The bare-call counts confirm this is where the real v4 surface lives: `donchian()` 638,
`adx()` 421, `fixnan()` 1205, `plotarrow()` 284. Those four alone are 2,548 call sites in the
corpus — the legacy bucket is not a rounding error.

### First 20 legacy (alphabetical)

| bare | reference | formula / semantics |
| --- | --- | --- |
| `adx` | ta.dmi(diLength, adxSmoothing)[2] | v4 adx(diLength, adxSmoothing) |
| `ao` | none (v4/community) | Awesome Oscillator = ta.sma(hl2,5) - ta.sma(hl2,34) |
| `apo` | none (classical TA) | APO = ema(src,fast) - ema(src,slow) |
| `aroon` | none (classical TA) | aroonUp = 100*(len - bars_since_highest)/len, aroonDown = 100*(len - bars_since_lowest)/len |
| `atr_normalized` | none (ATR%) | ATR as percent of price = 100*ta.atr(len)/close |
| `atr_stop` | none (risk helper) | long_stop = close - mult*atr, short_stop = close + mult*atr |
| `bb_pct` | none (Bollinger %B) | pctB = 100*(close - lower)/(upper - lower) from ta.bb |
| `beta` | none (statistic) | beta = cov(s1,s2,len)/var(s2,len) |
| `bid_ask_imbalance` | none (microstructure) | (bidSize - askSize)/(bidSize + askSize) plus the quoted spread |
| `breakeven_level` | none (risk helper) | breakeven = entry +/- (commission+slippage)/qty |
| `cmf` | none confirmed (verify ta.cmf) | Chaikin Money Flow = sum(MFV,n)/sum(volume,n), MFV = ((close-low)-(high-close))/(high-low)*volume |
| `cumulative_delta` | none (order flow) | cumulative signed volume: +volume when close>mid of bar, -volume when close<mid |
| `donchian` | none (use ta.highest/ta.lowest) | upper = ta.highest(high,len), lower = ta.lowest(low,len), mid = (upper+lower)/2 |
| `double_top_bottom` | none (pattern) | two swing highs (low) within tolerance of each other -> reversal pattern, breakout at the intervening swing lo |
| `dpo` | none (classical TA) | DPO = close - sma(close,len) shifted back len/2+1 bars |
| `emv` | none (classical TA) | EOM = ((high+low)/2 - (prevHigh+prevLow)/2) * (high-low) / volume, smoothed |
| `engulfing` | none (pattern) | bullish: close>open and prev close<prev open and body engulfs previous body (bearish mirror) |
| `expected_value` | none (statistic) | EV = sum(p_i * r_i) / sum(p_i) |
| `fixnan` | bare fixnan() (still v6) | fixnan(x) = last non-na value of x |
| `fractal` | none (pattern) | high fractal: high[i] == max(high[i-period..i+period]), low fractal mirrored |

### Legacy formulas found (grouped)

**Moving averages / smoothing**: `alma`-class not needed, but `sma_weighted` (weighted mean with
selectable scheme, `linear` == `ta.wma`).

**Volatility estimators**: `garman_klass` = `0.5*ln(H/L)^2 - (2ln2-1)*ln(C/O)^2`;
`parkinson` = `sqrt(mean(ln(H/L)^2/(4ln2)))`; `atr_normalized` = `100*ta.atr(len)/close`.

**Classical oscillators with no v6 name**: `ao` = `sma(hl2,5)-sma(hl2,34)`; `apo` =
`ema(fast)-ema(slow)`; `aroon` = `100*(len - bars_since_extreme)/len`; `uo` = Williams'
three-window `BP/TR` blend; `kst` = Pring's weighted `roc` sum; `klinger` = `ema(VF,fast) -
ema(VF,slow)`; `dpo` = `close - sma(close,len)` displaced `len/2+1`; `emv` = Ease of Movement;
`stochrsi` = `100*(rsi-min)/(max-min)`.

**Channel / band constructs**: `donchian` = `ta.highest`/`ta.lowest` pair; `ichimoku` =
tenkan/kijun/senkou; `bb_pct` = Bollinger %B.

**Statistics**: `beta`, `r_squared`, `kurtosis`, `skewness`, `expected_value`.

**Candlestick / chart patterns**: `engulfing`, `hammer`, `inside_bar_pattern`,
`double_top_bottom`, `fractal`, `gap_detector`, `zigzag`.

**Volume / order flow**: `cumulative_delta`, `order_flow_imbalance`, `volume_profile_high`
(POC), `volume_profile_low` (LVN), `bid_ask_imbalance`, `spread_analysis`.

**Risk / sizing helpers**: `kelly_criterion`, `position_sizing`, `risk_reward_ratio`,
`risk_reward_asymmetry`, `breakeven_level`, `atr_stop`, `trailing_exit_level`,
`profit_lock_level`, `pullback_bounce_level` (Fib 0.382).

**Still-current bare v6 builtins the engine lacks**: `fixnan`, `plotarrow`. These are not legacy
in the "removed" sense — they are bare (non-namespaced) v6 functions that `engine_supported.txt`
does not list.

**Removed v4 function**: `tickerid(prefix, ticker)` — replaced by `syminfo.tickerid` /
`ticker.new`.

## Undefined (44)

Grouped by reason. Full per-name evidence and per-name recommendations: `undefined-bare-names.md`
(2026-12-01). None should be implemented as a `ta.*` builtin without a data-source decision.
`fear_greed_index` and `gamma_levels` are flagged **host_dependent** there: real concepts,
but they need data outside chart scope (CNN/alternative.me-style feeds; options-chain
open interest for gamma levels) — do not implement from OHLCV.

### Heuristic score / classifier — hardcoded weights or thresholds, no standard formula (30)

- `acceleration_factor` — PYNE AdvancedIndicators._builtin_ta_acceleration_factor normalises a momentum-list slope to [-2,2]; not the Bill Williams AC (AO - sma(AO,5)); no Pine/TA reference; not in v6-surface fixture (pynescript/tests/data/set06/indicators/2502,3664)
- `advanced_breakout_detector` — PYNE AdvancedIndicators._builtin_ta_advanced_breakout_detector returns {breakout_detected, breakout_type, pullback_probability} from hardcoded thresholds (0.5 level/volume defaults); no Pine/TA reference
- `breakout_detection` — PYNE AdvancedIndicators._builtin_ta_breakout_detection: close vs window max/min threshold, dict {is_breakout, breakout_type, breakout_strength}; no standard formula or Pine reference
- `contrarian_signal` — PYNE AdvancedIndicators._builtin_ta_contrarian_signal: hardcoded sentiment/volatility/time thresholds return {signal, strength, confidence}; LLM-style classifier
- `correlation_filter` — PYNE AdvancedIndicators._builtin_ta_correlation_filter: sign-agreement count over up to 3 signal lists -> {is_correlated, signal_agreement, divergence_count}; not correlation
- `crowd_sentiment` — PYNE AdvancedIndicators._builtin_ta_crowd_sentiment: weighted 0-100 'consensus' score from agreement inputs; no formula, no Pine reference
- `divergence_detector` — PYNE AdvancedIndicators._builtin_ta_divergence_detector: 2-point slope comparison of price vs indicator -> dict; no Pine reference
- `economic_impact_score` — PYNE AdvancedIndicators._builtin_ta_economic_impact_score: arbitrary weighted blend (pc*20, vol*30, vc*25)/3; no Pine/TA reference
- `employment_cycle_indicator` — PYNE AdvancedIndicators._builtin_ta_employment_cycle_indicator: cyclical-vs-defensive basket blend; invented macro proxy; no Pine reference
- `fear_greed_index` — PYNE AdvancedIndicators._builtin_ta_fear_greed_index: made-up blend (rsi-50, (vix-2)*10, (1-pc)*50, (b-0.5)*100)/4; not the CNN/alternative.me index
- `gamma_levels` — PYNE AdvancedIndicators._builtin_ta_gamma_levels: price +/- price*vol*sqrt(period) -- a volatility band, not option gamma; name is misleading
- `gdp_growth_proxy` — PYNE AdvancedIndicators._builtin_ta_gdp_growth_proxy: breadth*1.5 + volume change + momentum, clamped [-2,4]; invented macro proxy
- `inflation_proxy_indicator` — PYNE AdvancedIndicators._builtin_ta_inflation_proxy_indicator: USD-index/commodity blend; invented macro proxy; no Pine reference
- `intelligent_strategy_synthesizer` — PYNE AdvancedIndicators._builtin_ta_intelligent_strategy_synthesizer: meta-indicator that combines categories and returns a 'trading recommendation' dict; LLM-style experimental label
- `liquidity_score` — PYNE AdvancedIndicators._builtin_ta_liquidity_score: arbitrary weights 0.4/0.3/0.3 over volume/volatility/spread scores; no formula, no Pine reference
- `market_condition` — PYNE AdvancedIndicators._builtin_ta_market_condition: string classifier from stdev/atr/close-vs-sma thresholds; no Pine reference
- `market_structure_pivot` — PYNE AdvancedIndicators._builtin_ta_market_structure_pivot: fractal/swing/block dict detector with hardcoded labels; no Pine reference
- `max_loss_level` — PYNE AdvancedIndicators._builtin_ta_max_loss_level: stop = entry - account*maxLossPct/100, mixing account currency with price units; not an established indicator
- `mean_reversion_score` — PYNE AdvancedIndicators._builtin_ta_mean_reversion_score: score = min(100, |close-sma|/sd * 20) with arbitrary scaling; no Pine reference
- `multi_timeframe_signal` — PYNE AdvancedIndicators._builtin_ta_multi_timeframe_signal: alignment dict over short/mid/long signals; no Pine reference
- `probability_of_movement` — PYNE AdvancedIndicators._builtin_ta_probability_of_movement: min(1, d/(atr*sqrt(period)))*0.8+0.1; invented formula
- `regime_adaptive_signal` — PYNE StrategiesIndicators._builtin_ta_regime_adaptive_signal: strength rescaled by a regime-fit multiplier -> dict with confidence; no Pine reference
- `signal_confluence` — PYNE AdvancedIndicators._builtin_ta_signal_confluence: counts bullish vs bearish flags -> {signal_count, confluence_level, primary_signal}; no Pine reference
- `smart_money_flow` — PYNE AdvancedIndicators._builtin_ta_smart_money_flow: price-change/time-since-extreme heuristic in [-1,1]; not a money-flow formula
- `strategy_score` — PYNE AdvancedIndicators._builtin_ta_strategy_score: arbitrary blend of rsi/macd/ema-cross/trend into [-100,100]; no Pine reference
- `trend_confirmation_score` — PYNE AdvancedIndicators._builtin_ta_trend_confirmation_score: weighted 0.25/0.3/0.25/0.15 blend plus bonuses; arbitrary weights
- `trend_strength` — PYNE AdvancedIndicators._builtin_ta_trend_strength: adx*weight + rsi-extremeness*weight; arbitrary weights
- `volatility_regime` — PYNE AdvancedIndicators._builtin_ta_volatility_regime: string classifier from atr vs avg-atr multiples (0.5/1.3/2.0); no Pine reference
- `volatility_regime_score` — PYNE AdvancedIndicators._builtin_ta_volatility_regime_score: returns {regime, volatility_score, momentum} from threshold bins; no Pine reference
- `volume_thrust` — PYNE AdvancedIndicators._builtin_ta_volume_thrust: bool from close/volume vs volume-sma with a 'sensitivity' knob; no standard definition

### Mock or hardcoded result values inside the handler (5)

- `drawdown_recovery_level` — PYNE StrategiesIndicators._builtin_ta_drawdown_recovery_level returns hardcoded 'confidence': 80.0 and recovery_confidence 0.8; mock values
- `market_timing_index` — PYNE StrategiesIndicators._builtin_ta_market_timing_index: returns {score, recommendation, regime, confidence: 0.85}; hardcoded confidence
- `mean_reversion_entry` — PYNE StrategiesIndicators._builtin_ta_mean_reversion_entry returns hardcoded take_profit 105.0 / probability 0.7 alongside a z-score; mock values
- `optimal_entry_zone` — PYNE StrategiesIndicators._builtin_ta_optimal_entry_zone returns hardcoded close*0.99/close*1.01 and zone_strength 85.0; mock values
- `position_sizing_score` — PYNE StrategiesIndicators._builtin_ta_position_sizing_score contains '# Mock' kelly_fraction = score*0.5; mock values

### Not a function (1)

- `box` — PYNE DrawingBuiltinsMixin._handle_type_cast: identity cast that type-declares a drawing handle (box(na)), not a computing function; Pine v6 'box' is a drawing *type* (box b = na / box.new(...)), not a builtin returning a value

### Trivial re-expression of an existing builtin — no distinct semantics (5)

- `ema_cross_signal` — PYNE MovingAverageIndicators._builtin_ta_ema_cross_signal: ema difference vs threshold -> {signal, strength, trend_direction}; trivial wrapper over ta.crossover
- `macd_signal` — PYNE OscillatorIndicators._builtin_ta_macd_signal returns macd_line - signal_line, i.e. ta.macd(...)[2] (histLine) -- no distinct builtin semantics; not in v6-surface fixture (pynescript/tests/data/set06/indicators/2502,3664)
- `rsi_oversold_overbought` — PYNE OscillatorIndicators._builtin_ta_rsi_oversold_overbought: trivial rsi<oversold / rsi>overbought booleans; no distinct builtin
- `voi` — PYNE VolumeIndicators._builtin_ta_voi: (buyVol - sellVol)/(buyVol + sellVol); trivial normalised delta, duplicates bid_ask_imbalance intent; 'Volume of Imbalance' is not an established name
- `volume_momentum` — PYNE AdvancedIndicators._builtin_ta_volume_momentum: percent rate of change of volume, i.e. ta.roc(volume, n); no distinct builtin semantics

### Generic composition with no established definition (3)

- `comovement` — PYNE VolatilityIndicators._builtin_ta_comovement: percent of bars where both series move the same direction; 'Comovement Index' is not an established indicator; no Pine reference
- `momentum_filter` — PYNE AdvancedIndicators._builtin_ta_momentum_filter: volume-weighted average of a momentum series; generic weighting, not a named indicator
- `volume_weighted_momentum` — PYNE VolumeIndicators._builtin_ta_volume_weighted_momentum: volume-weighted average momentum; generic composition, not a named indicator

The strongest single piece of evidence in this bucket is in
`StrategiesIndicators._builtin_ta_position_sizing_score`, which literally carries
`"kelly_fraction": score * 0.5,  # Mock`, and in `_builtin_ta_optimal_entry_zone`, which returns
`c*0.99` / `c*1.01` with a fixed `zone_strength: 85.0`.

## Confidence and what to verify before acting

High confidence, no caveat:

- all 24 `math.*`, `str.tonumber`, `str.tostring`, `request.security`, `request.security_lower_tf`,
- the 59-function `ta` set and the 8 `ta` variables from the v6 fixture,
- `ticker.heikinashi|kagi|linebreak|pointfigure|renko` (corpus-confirmed),
- `adx` as *not* a v6 function (two independent local citations),
- every `undefined` row (handler inspection is decisive; see `undefined-bare-names.md` for
  the 2026-12-01 per-name adjudication — 42 `drop`, 2 `host_dependent`, 3 re-bucketed to
  `legacy`).

Verify against TradingView's v6 reference before implementing, because the local fixture is
known-incomplete and my only support is "absent from the fixture and unused by 25.5k scripts":

`ao`, `apo`, `aroon`, `uo`, `kst`, `klinger`, `emv`, `dpo`, `donchian`, `ichimoku`, `cmf`,
`stochrsi`.

If any of those turns out to be official, the fix is a one-line re-bucket to `alias` with the
target already recorded in the row.

## Files

- `parity/bare-aliases.tsv` — 195 rows, `name<TAB>bucket<TAB>target_or_reference<TAB>evidence`,
  sorted by bucket then name (ASCII order).
- `parity/bare-aliases-summary.md` — this file.
- `parity/undefined-bare-names.md` — 2026-12-01 per-name evidence and disposition for the 47
  names formerly bucketed `undefined` (counts, formulas, drop reasons, host-dependent flags).

