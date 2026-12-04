# Undefined bare names — evidence and disposition (2026-12-01)

Scope: the 47 bare (v3/v4-era) names bucketed `undefined` in `parity/bare-aliases.tsv` (worktree based on `fe3c589`). One recommendation per name: **implement** (3), **host_dependent** (2), **alias** (0), **drop** (42).

This file is the evidence trail for the bucket changes made in the same commit: `stoch_smooth`, `rsi_divergence`, `momentum_divergence` moved `undefined` → `legacy`. Names marked `host_dependent` keep the `undefined` bucket until a data source decision exists.

## Method

1. **PYNE 0.7.6 handlers** (`../pynescript`, VERSION = 0.7.6, read-only). Handler resolution follows the `TechnicalAnalysisMixin` MRO (`AdvancedIndicators` > … > `EconomicsIndicators` > `StrategiesIndicators` > `SynthesizerIndicators`), so where a name is defined twice the `advanced.py` copy wins (e.g. `acceleration_factor` is `advanced.py:898`, not `economics.py:252`; `intelligent_strategy_synthesizer` is `advanced.py:1853`, not `synthesizer.py:36`).
2. **Pine v6 references.** The official v6 User Manual (full-text, build 2026-11-26, 73,096 lines) contains **zero** occurrences of any of the 47 names (sanity anchors present: `ta.rsi` ×64, `fixnan` ×13, `pivothigh` ×94). The v6-surface fixtures (`pynescript/tests/data/set06/indicators/2502_ind_test_ta_official_surface.pine` — 59 `ta.*` functions + 8 `ta` variables; `3664_ind_test_official_surface.pine`) contain none of the 47 either (`box` appears only as drawing-type text). Both fixtures were frozen from TradingView docs, so absence is strong, not absolute, evidence.
3. **Pine v4 reference** could not be fetched (TradingView docs 404 for v4/v5 PDFs). v4-era usage is covered by the corpus scan only.
4. **Corpus** (25.5k scripts, scanned previously): bare call sites are 0 for 45 of 47 names; `rsi_divergence()` = 2; `box()` = 117 (all `box(na)` type casts). All 47 have 0 namespaced mentions.
5. Recommendation key: `implement` = real, documented formula computable from OHLCV, no v6 builtin (goes to the `legacy` bucket); `host_dependent` = real, documented concept, but needs data outside chart scope; `alias` = a renamed v6/v4 builtin; `drop` = not a real/usable indicator definition.

## Counts

| recommendation | count | names |
| --- | --- | --- |
| `implement` | 3 | `stoch_smooth`, `rsi_divergence`, `momentum_divergence` |
| `host_dependent` | 2 | `fear_greed_index`, `gamma_levels` |
| `alias` | 0 | — |
| `drop` | 42 | everything else |

## Implement (3) — documented formulas, moved to `legacy`

### `stoch_smooth` — slow stochastic (Lane)
- Formula: raw `%K = 100 * (C − LL(n)) / (HH(n) − LL(n))`; `%K = SMA(raw%K, smoothK)`; `%D = SMA(%K, smoothD)`. Defaults (14, 3, 3). ChartSchool, "Stochastic Oscillator (Fast, Slow, and Full)" (George C. Lane, late 1950s). The Pine v6 manual documents the stochastic as a built-in and `ta.stoch` computes raw `%K` only.
- PYNE is wrong on the details: `oscillators.py:469` emits `EMA(EMA(raw%K))`, i.e. not the documented slow stochastic. If implemented, it must be SMA-smoothed.
- Not an alias of `ta.stoch` (different semantics: smoothed vs raw). Corpus 0.

### `rsi_divergence` — RSI vs price divergence
- Formula (documented, e.g. ChartSchool "Relative Strength Index (RSI)"; also how the built-in TV RSI script "displays divergence signals", per the v6 manual): **bearish** = price makes a higher swing high while RSI makes a lower swing high; **bullish** = price makes a lower swing low while RSI makes a higher swing low. Requires pivot detection (e.g. symmetric ±k bars) on both series; compare the last two same-type pivots. No canonical pivot window — parameterise it (default 5).
- PYNE's handler (`oscillators.py:397`) does min-max rescaling of RSI into [−1, 1] and does not detect divergence at all; the name is currently a mislabel. Implement the real thing; corpus bare `rsi_divergence()` = 2.

### `momentum_divergence` — divergence on a momentum oscillator
- Same pivot-compare discipline as `rsi_divergence`, with the oscillator as a parameter (e.g. `ta.mom`/`ta.roc`): bearish = price higher-high + oscillator lower-high; bullish = price lower-low + oscillator higher-low.
- Documented as the general divergence pattern applied to momentum; implement as one engine with a pluggable source rather than as two separate detectors (would subsume `rsi_divergence`).
- PYNE's handler (`advanced.py:862`) is a 2-point delta heuristic with no pivot logic; its output dict (`divergence_type`) can be kept, but its computation cannot. Corpus 0.

## Host-dependent (2) — real concepts, missing data, keep out of scope

### `fear_greed_index`
- The CNN Fear & Greed / alternative.me Crypto Fear & Greed are real, named, published indices with documented component sets (S&P 125-day momentum, NYSE 52-week high/low breadth, put/call ratio, VIX vs its 50-day average, junk-bond demand, safe-haven demand). Every component needs data that is not on the chart (VIX, option P/C, market breadth, credit spreads).
- PYNE's `advanced.py:1128` fabricates a number from chart-adjacent inputs and is not the index. Verdict: not implementable from OHLCV; needs a data feed. If the feed ever exists, implement to the published component weights — not PYNE's.

### `gamma_levels`
- "Gamma levels" / gamma-flip levels are real options-market concepts (strikes where dealer gamma flips sign; drives pinning/acceleration). Computing them needs the options chain: open interest and delta/gamma per strike vs spot.
- PYNE's `advanced.py:681` returns `price ± price·vol·sqrt(period)` — a plain volatility band mislabeled as gamma. No options data → nothing to implement. Verdict: host_dependent.

Both stay in the `undefined` bucket with this flag until a data source is decided (tracked here, not in `overrides.tsv`).

## Drop (42), grouped

### A. Mock or hardcoded result values (5)
| name | evidence |
| --- | --- |
| `position_sizing_score` | `strategies.py:228` — literal `# Mock` on `kelly_fraction = score*0.5` |
| `mean_reversion_entry` | `strategies.py:338` — hardcoded `entry_price 100.0`, `stop_loss 95.0`, `take_profit 105.0`, `probability 0.7` |
| `optimal_entry_zone` | `strategies.py:252` — hardcoded `close*0.99`/`close*1.01`, `zone_strength 85.0` |
| `market_timing_index` | `strategies.py:160` — hardcoded `confidence: 0.85` |
| `drawdown_recovery_level` | `strategies.py:105` — recovery math (`d/(1−d)`) is fine, but `confidence: 80.0` / `recovery_confidence: 0.8` are hardcoded; risk arithmetic, not a TA builtin |

### B. Invented weights/thresholds, no standard definition (21)
`acceleration_factor` (PYNE: normalized momentum slope clamped ±2; name collides with Parabolic SAR's acceleration factor — not a standalone indicator), `advanced_breakout_detector` (hardcoded 0.5/1.0 thresholds, invented pullback_probability), `breakout_detection` (close vs window max/min threshold), `contrarian_signal` (80/65/45/20 sentiment cut-offs), `crowd_sentiment` (mean of 3 "agreement" inputs), `economic_impact_score` (0.4/0.3/0.3 blend), `intelligent_strategy_synthesizer` (≈170-line heuristic meta-compositor, no definition), `liquidity_score` (0.4/0.3/0.3 + magic normalizers), `market_condition` (string classifier on stdev/ATR/close-vs-SMA), `mean_reversion_score` (`|c−sma|/sd × 20`, arbitrary), `multi_timeframe_signal` (weighted sum of 3 caller-supplied signals), `probability_of_movement` (`min(1, d/(atr·√n))·0.8+0.1` — invented), `regime_adaptive_signal` (invented strength multiplier by regime string), `signal_confluence` (counts signed dict entries), `smart_money_flow` (invented time/volume heuristic; not CMF/MFI/Wyckoff), `strategy_score` (arbitrary RSI/MACD/EMA-cross blend), `trend_confirmation_score` (0.25/0.3/0.25/0.15 + 20-point alignment bonus), `trend_strength` (ADX×w + RSI-extremeness×w; the documented trend-strength indicator is ADX — use `ta.dmi`), `volatility_regime` (ATR ratio bins 0.5/1.3/2.0), `volatility_regime_score` (invented VIX/ATR binning), `volume_thrust` (`vol > sma×(1+sens)` + 1% price move; no standard).

### C. Duplicates / misnamed re-expressions of existing concepts (7)
`correlation_filter` (sign-agreement of ≤3 signal lists; `ta.correlation` exists), `macd_signal` (`macd − signal` = `ta.macd(...)[2]` histogram — not a separate v6 builtin; the name suggests the signal line, which is `ta.macd(...)[1]`), `ema_cross_signal` (threshold wrapper over `ta.crossover`/`ta.crossunder`), `rsi_oversold_overbought` (`rsi < x` / `rsi > y`), `volume_momentum` (`ta.roc(volume, n)`), `volume_weighted_momentum` (Σ(Δp·v)/Σv — vWMA-shaped weighting, `ta.vwma` exists), `momentum_filter` (volume-weighted mean of momentum = `ta.vwma(momentum, n)`).

### D. Invented macro proxies (3)
`employment_cycle_indicator` (cyclical/defensive ratio + unemployment thresholds — invented), `gdp_growth_proxy` (`breadth*1.5 + volΔ + momentum`, clamped — invented), `inflation_proxy_indicator` (USD/commodity/yield blend — invented). None is a published indicator; all need external macro data anyway (see host_dependent for the two that *are* real: `fear_greed_index`, `gamma_levels`).

### E. Not implementable as scoped / not a function (6)
`market_structure_pivot` ("market structure"/BOS is a discretionary SMC methodology; v6 has `ta.pivotlow`/`ta.pivothigh`; PYNE returns hardcoded `{strength: range×factor}` with `100.0` fallbacks), `max_loss_level` (account-currency stop sizing, mixes units — portfolio risk, not TA/Pine builtin), `comovement` ("% of bars moving together" — no standard indicator; linear dependence is `ta.correlation`), `divergence_detector` (generic 2-point stub; subsumed by the `rsi_divergence`/`momentum_divergence` engine if those land), `voi` ("Volume of Imbalance" — no standard; needs classified buy/sell volume not in OHLCV; duplicates the delta concept already noted for `bid_ask_imbalance`), `box` (Pine v6 `box` is a drawing **type** — `box.new`/`box.delete`; PYNE's `_handle_type_cast` is the `box(na)` identity cast. Not a callable builtin; belongs to the type system, not this parity list. 117 corpus hits are all type casts).

## Full table (47 rows)

| # | Name | Rec | PYNE handler (MRO winner) | Behaviour | Pine v4/v6 | Corpus | Why / action |
|--:|------|-----|---------------------------|-----------|-----------|--------|--------------|
| 1 | acceleration_factor | drop | `advanced.py:898` | heuristic | absent | 0 | Normalized momentum slope ÷2; not Williams' AC; invented |
| 2 | advanced_breakout_detector | drop | `advanced.py:1621` | mock-ish thresholds | absent | 0 | Invented thresholds + pullback probability |
| 3 | breakout_detection | drop | `advanced.py:348` | heuristic | absent | 0 | Close vs window max/min; expressible via `ta.highest`/`ta.lowest` |
| 4 | contrarian_signal | drop | `advanced.py:1192` | invented (80/65/45/20) | absent | 0 | No standard; hardcoded classifier |
| 5 | correlation_filter | drop | `advanced.py:1561` | misnamed | absent | 0 | Sign agreement, not correlation; `ta.correlation` exists |
| 6 | crowd_sentiment | drop | `advanced.py:1166` | invented (mean of 3) | absent | 0 | No formula; needs sentiment feed |
| 7 | divergence_detector | drop | `advanced.py:507` | stub | absent | 0 | 2-point slope stub; subsumed by pivot-divergence engine |
| 8 | economic_impact_score | drop | `advanced.py:1014` | invented blend | absent | 0 | 0.4/0.3/0.3 weights, no source |
| 9 | employment_cycle_indicator | drop | `advanced.py:1068` | invented macro proxy | absent | 0 | Invented; needs employment data anyway |
| 10 | fear_greed_index | host_dependent | `advanced.py:1128` | invented blend (not the CNN index) | absent | 0 | Real index, needs VIX/P/C/breadth/junk-bond feeds |
| 11 | gamma_levels | host_dependent | `advanced.py:681` | misnamed vol band | absent | 0 | Real concept; needs options-chain OI/gamma |
| 12 | gdp_growth_proxy | drop | `advanced.py:1102` | invented macro proxy | absent | 0 | Needs GDP Nowcast machinery; not chart-computable honestly |
| 13 | inflation_proxy_indicator | drop | `advanced.py:1035` | invented macro proxy | absent | 0 | USD/commodity/yield blend, no source |
| 14 | intelligent_strategy_synthesizer | drop | `advanced.py:1853` | LLM-style meta-heuristic | absent | 0 | No definition; not an indicator |
| 15 | liquidity_score | drop | `advanced.py:1341` | invented weights | absent | 0 | 0.4/0.3/0.3 + magic normalizers |
| 16 | market_condition | drop | `advanced.py:270` | heuristic classifier | absent | 0 | stdev/ATR/SMA thresholds; arbitrary |
| 17 | market_structure_pivot | drop | `advanced.py:1460` | heuristic dict | absent | 0 | SMC is discretionary; use `ta.pivotlow`/`ta.pivothigh` |
| 18 | max_loss_level | drop | `advanced.py:1780` | risk arithmetic | absent | 0 | Unit-mixing account×price; not a TA builtin |
| 19 | mean_reversion_score | drop | `advanced.py:935` | invented scale | absent | 0 | \|z\|×20 rescale, no source |
| 20 | momentum_divergence | **implement** | `advanced.py:862` (2-pt stub) | documented pattern, PYNE wrong | absent | 0 | Documented divergence on momentum pivots; see above |
| 21 | multi_timeframe_signal | drop | `advanced.py:1731` | invented weighting | absent | 0 | Weighted sum of caller signals |
| 22 | probability_of_movement | drop | `advanced.py:658` | invented formula | absent | 0 | `min(1, d/(atr·√n))·0.8+0.1`, no source |
| 23 | regime_adaptive_signal | drop | `strategies.py:194` | invented multiplier | absent | 0 | Regime-string switch on strength |
| 24 | rsi_divergence | **implement** | `oscillators.py:397` (misnamed rescale) | documented pattern, PYNE wrong | absent | 2 | ChartSchool RSI divergence; pivot compare; see above |
| 25 | signal_confluence | drop | `advanced.py:471` | invented count | absent | 0 | Counts signed dict entries; not an indicator |
| 26 | smart_money_flow | drop | `advanced.py:1305` | invented heuristic | absent | 0 | Not CMF/MFI; no formula |
| 27 | strategy_score | drop | `advanced.py:452` | invented blend | absent | 0 | Arbitrary RSI/MACD/EMA weights |
| 28 | trend_confirmation_score | drop | `advanced.py:1421` | invented weights | absent | 0 | 0.25/0.3/0.25/0.15 + bonus |
| 29 | trend_strength | drop | `advanced.py:699` | invented blend | absent | 0 | Trend strength = ADX (`ta.dmi`); weights invented |
| 30 | volatility_regime | drop | `advanced.py:311` | heuristic classifier | absent | 0 | ATR-ratio bins 0.5/1.3/2.0, arbitrary |
| 31 | volatility_regime_score | drop | `advanced.py:1506` | invented binning | absent | 0 | Same family, repackaged |
| 32 | volume_thrust | drop | `advanced.py:1383` | invented threshold | absent | 0 | `vol>sma×(1+k)` + 1% move; no standard |
| 33 | drawdown_recovery_level | drop | `strategies.py:105` | half-mock | absent | 0 | `d/(1−d)` is real math but confidence hardcoded (80.0/0.8); risk calc |
| 34 | market_timing_index | drop | `strategies.py:160` | mock constants | absent | 0 | `confidence: 0.85` hardcoded |
| 35 | mean_reversion_entry | drop | `strategies.py:338` | mock constants | absent | 0 | entry 100.0 / SL 95.0 / TP 105.0 / p 0.7 |
| 36 | optimal_entry_zone | drop | `strategies.py:252` | mock constants | absent | 0 | `c×0.99`/`c×1.01`, `zone_strength 85.0` |
| 37 | position_sizing_score | drop | `strategies.py:228` | mock (`# Mock` in source) | absent | 0 | `kelly_fraction = score*0.5` literal mock |
| 38 | box | drop | `drawing.py:1437` (`_handle_type_cast`) | type cast, not a function | type keyword | 117 (all `box(na)`) | v6 `box` is a drawing type (`box.new`); not a callable builtin |
| 39 | ema_cross_signal | drop | `moving_averages.py:293` | trivial wrapper | absent | 0 | `ta.crossover`/`ta.crossunder` + threshold |
| 40 | macd_signal | drop | `oscillators.py:454` | misnamed duplicate | absent | 0 | Returns MACD−signal = `ta.macd(...)[2]`; name implies `[1]`; not a distinct builtin |
| 41 | rsi_oversold_overbought | drop | `oscillators.py:362` | trivial comparisons | absent | 0 | `rsi<x` / `rsi>y`; no distinct semantics |
| 42 | volume_momentum | drop | `advanced.py:1268` | duplicate (`ta.roc(volume,n)`) | absent | 0 | Rate of change of volume; no own definition |
| 43 | voi | drop | `volume.py:984` | needs classified volume | absent | 0 | `(buy−sell)/(buy+sell)`; no standard; duplicates delta family |
| 44 | comovement | drop | `volatility.py:513` | invented statistic | absent | 0 | Same-sign-change fraction; not a standard indicator |
| 45 | momentum_filter | drop | `advanced.py:975` | duplicate weighting | absent | 0 | `ta.vwma(momentum, n)`; needs no new builtin |
| 46 | stoch_smooth | **implement** | `oscillators.py:469` (EMA(EMA) — wrong) | documented (slow stochastic), PYNE wrong | absent | 0 | SMA-slowed %K + SMA %D; Lane; see above |
| 47 | volume_weighted_momentum | drop | `volume.py:1028` | invented composite | absent | 0 | Σ(Δp·v)/Σv; no standard; expressible ad hoc |

Every row: PYNE handler path verified by reading the file at the cited line; v6 manual full-text scan = 0 hits for all 47; fixture scan = absent; corpus counts as listed.

## Notes and limits

- **v4 reference was not directly verifiable** (TradingView v4/v5 doc PDFs return 404). The v4-era corpus counts and the v6 fixtures/manual stand in for it; no evidence contradicts the v6 finding.
- PYNE's duplicate handlers (e.g. `acceleration_factor` in both `advanced.py` and `economics.py`) were resolved by MRO; the winner is cited.
- `box`'s 117 corpus hits are all `box(na)` type casts, i.e. evidence the *type* is used, not that a callable `box()` builtin is wanted.
- Committing this file changes `bare-aliases.tsv`/`bare-aliases-summary.md` only (3 rows → `legacy`). `overrides.tsv`, `gaps.json`, `PARITY.md`, docs and source are untouched.
