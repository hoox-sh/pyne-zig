#!/usr/bin/env python3
# Copyright (C) 2026 jango-blockchained (hoox-sh)
# SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
"""Generate / check the builtin golden table (slice 4d).

Cases are evaluated with pynescript.ast.helper.literal_eval. Every case the
PYNE evaluator cannot handle (e.g. variadic math.sum, math.avg()) is recorded
as `unsupported_by_pyne` and pinned by unit tests instead.

Usage:
    python3 scripts/builtin_golden.py --write
    python3 scripts/builtin_golden.py --check
"""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TSV = ROOT / "tests" / "golden" / "eval" / "builtins.tsv"

CASES = [
    # ---- math: abs
    ("abs_int", "math.abs(-5)"),
    ("abs_int_pos", "math.abs(5)"),
    ("abs_float", "math.abs(-3.5)"),
    ("abs_na", "math.abs(na)"),
    ("abs_bool", "math.abs(true)"),
    ("abs_numeric_str", "math.abs('123')"),
    # ---- math: min/max
    ("max_basic", "math.max(1, 2)"),
    ("max_three", "math.max(1, 2, 3)"),
    ("max_single", "math.max(5)"),
    ("max_na", "math.max(1, na)"),
    ("max_empty", "math.max()"),
    ("max_mixed_float", "math.max(1, 2.5)"),
    ("min_basic", "math.min(3, 1, 2)"),
    ("min_na", "math.min(3, na)"),
    ("min_empty", "math.min()"),
    # ---- math: avg/sum
    ("avg_three", "math.avg(1, 2, 3)"),
    ("avg_four", "math.avg(1, 2, 3, 4)"),
    ("avg_single", "math.avg(2.5)"),
    ("avg_na", "math.avg(1, na, 3)"),
    ("avg_all_na", "math.avg(na, na)"),
    ("avg_empty", "math.avg()"),
    ("sum_variadic", "math.sum(1, 2, 3)"),
    ("sum_variadic_mixed", "math.sum(1, 2.5, 3)"),
    # ---- math: round/floor/ceil
    ("round_1_4", "math.round(1.4)"),
    ("round_1_5", "math.round(1.5)"),
    ("round_2_5", "math.round(2.5)"),
    ("round_3_5", "math.round(3.5)"),
    ("round_neg_half", "math.round(-1.5)"),
    ("round_10_5", "math.round(10.5)"),
    ("round_int_stays_int", "math.round(7)"),
    ("round_precision", "math.round(2.675, 2)"),
    ("round_precision_1", "math.round(1.5, 1)"),
    ("round_10050", "math.round(1.005, 2)"),
    ("floor_pos", "math.floor(1.9)"),
    ("floor_neg", "math.floor(-1.5)"),
    ("ceil_pos", "math.ceil(1.1)"),
    ("ceil_neg", "math.ceil(-1.5)"),
    ("sign_neg", "math.sign(-3)"),
    ("sign_zero", "math.sign(0)"),
    ("sign_zero_float", "math.sign(0.0)"),
    ("sign_pos", "math.sign(3.5)"),
    # ---- math: sqrt/pow/log/exp
    ("sqrt_perfect", "math.sqrt(4)"),
    ("sqrt_zero", "math.sqrt(0)"),
    ("sqrt_negative", "math.sqrt(-1)"),
    ("sqrt_na", "math.sqrt(na)"),
    ("pow_2_10", "math.pow(2, 10)"),
    ("pow_sqrt", "math.pow(4, 0.5)"),
    ("pow_neg_int", "math.pow(2, -1)"),
    ("pow_neg_base_even", "math.pow(-2, 2)"),
    ("pow_zero_zero", "math.pow(0, 0)"),
    ("pow_neg_half", "math.pow(-1, 0.5)"),
    ("log_one", "math.log(1)"),
    ("log_zero", "math.log(0)"),
    ("log_negative", "math.log(-1)"),
    ("log_with_base", "math.log(2, 8)"),
    ("log_base_one", "math.log(2, 1)"),
    ("log10_of_1000", "math.log10(1000)"),
    ("log10_zero", "math.log10(0)"),
    ("exp_zero", "math.exp(0)"),
    ("exp_one", "math.exp(1)"),
    ("exp_large", "math.exp(1000)"),
    # ---- math: sin/cos (slice 28a, 001 dependency chain)
    ("sin_zero", "math.sin(0)"),
    ("sin_pi_over_2", "math.sin(1.5707963267948966)"),
    ("sin_neg", "math.sin(-1)"),
    ("sin_pi", "math.sin(3.141592653589793)"),
    ("sin_na", "math.sin(na)"),
    ("cos_zero", "math.cos(0)"),
    ("cos_pi", "math.cos(3.141592653589793)"),
    ("cos_half", "math.cos(1.5707963267948966)"),
    ("cos_neg", "math.cos(-1)"),
    ("cos_na", "math.cos(na)"),
    # ---- math: inverse trig (slice 28a)
    ("atan_zero", "math.atan(0)"),
    ("atan_one", "math.atan(1)"),
    ("atan_neg_one", "math.atan(-1)"),
    ("atan_half", "math.atan(0.5)"),
    ("atan_na", "math.atan(na)"),
    ("asin_zero", "math.asin(0)"),
    ("asin_one", "math.asin(1)"),
    ("asin_neg_one", "math.asin(-1)"),
    ("asin_half", "math.asin(0.5)"),
    ("asin_out_of_domain", "math.asin(2)"),
    ("asin_below_domain", "math.asin(-2)"),
    ("asin_na", "math.asin(na)"),
    ("acos_one", "math.acos(1)"),
    ("acos_zero", "math.acos(0)"),
    ("acos_neg_one", "math.acos(-1)"),
    ("acos_half", "math.acos(0.5)"),
    ("acos_out_of_domain", "math.acos(2)"),
    ("acos_below_domain", "math.acos(-2)"),
    ("acos_na", "math.acos(na)"),
    ("todegrees", "math.todegrees(3.14159)"),
    ("toradians", "math.toradians(180)"),
    # ---- math constants
    ("const_pi", "math.pi"),
    ("const_e", "math.e"),
    ("const_phi", "math.phi"),
    ("const_rphi", "math.rphi"),
    # ---- str.tostring
    ("tostring_int", "str.tostring(42)"),
    ("tostring_float", "str.tostring(2.0)"),
    ("tostring_float_compact", "str.tostring(1234.5)"),
    ("tostring_sci", "str.tostring(1e16)"),
    ("tostring_bool_true", "str.tostring(true)"),
    ("tostring_bool_false", "str.tostring(false)"),
    ("tostring_na", "str.tostring(na)"),
    ("tostring_color", "str.tostring(#ff0000)"),
    ("tostring_fmt_2dp", "str.tostring(3.14159, '#.##')"),
    ("tostring_fmt_precise", "str.tostring(2.675, '#.##')"),
    ("tostring_fmt_zeros", "str.tostring(2.5, '0.00')"),
    ("tostring_fmt_grouped", "str.tostring(1234567.891, '#,###.##')"),
    ("tostring_fmt_percent", "str.tostring(0.125, '#.##%')"),
    # ---- str.length / case / predicates
    ("length_abc", "str.length('abc')"),
    ("length_empty", "str.length('')"),
    ("length_unicode", "str.length('héllo')"),
    ("length_cjk", "str.length('日本語')"),
    ("length_na", "str.length(na)"),
    ("contains_yes", "str.contains('hello', 'ell')"),
    ("contains_no", "str.contains('hello', 'xyz')"),
    ("contains_na", "str.contains(na, 'a')"),
    ("startswith_yes", "str.startswith('hello', 'he')"),
    ("startswith_no", "str.startswith('hello', 'lo')"),
    ("endswith_yes", "str.endswith('hello', 'lo')"),
    ("endswith_no", "str.endswith('hello', 'he')"),
    ("upper", "str.upper('aBc')"),
    ("lower", "str.lower('ABc')"),
    ("upper_unicode", "str.upper('straße')"),
    ("upper_na", "str.upper(na)"),
    # ---- str.substring / replace / format
    ("substring_basic", "str.substring('hello', 1, 3)"),
    ("substring_to_end", "str.substring('hello', 3)"),
    ("substring_end_beyond", "str.substring('hello', 1, 99)"),
    ("substring_reversed", "str.substring('hello', 5, 3)"),
    ("substring_negative", "str.substring('hello', -2)"),
    ("substring_na_index", "str.substring('hello', na)"),
    ("replace_first", "str.replace('aaa', 'a', 'b')"),
    ("replace_occurrence", "str.replace('aaa', 'a', 'x', 1)"),
    ("replace_missing", "str.replace('abc', 'zzz', 'x')"),
    ("replace_empty_target", "str.replace('abc', '', 'x')"),
    ("replace_all_basic", "str.replace_all('aaa', 'a', 'x')"),
    ("replace_all_multi_char", "str.replace_all('a-b-c', '-', ' + ')"),
    ("replace_all_missing", "str.replace_all('abc', 'zzz', 'x')"),
    ("replace_all_empty_target", "str.replace_all('abc', '', '-')"),
    ("replace_all_empty_source", "str.replace_all('', '', 'x')"),
    ("replace_all_all_na", "str.replace_all(na, na, na)"),
    ("replace_all_na_source", "str.replace_all(na, 'a', 'x')"),
    ("replace_all_na_target", "str.replace_all('abc', na, 'x')"),
    ("replace_all_na_replacement", "str.replace_all('abc', 'b', na)"),
    ("replace_na_all_na", "str.replace(na, na, na)"),
    ("replace_na_source", "str.replace(na, 'a', 'x')"),
    ("replace_na_target", "str.replace('abc', na, 'x')"),
    ("replace_na_replacement", "str.replace('abc', 'b', na)"),
    ("replace_neg_occurrence", "str.replace('aaa', 'a', 'x', -1)"),
    ("replace_occurrence_past_end", "str.replace('ab', '', 'x', 5)"),
    ("replace_empty_at_end", "str.replace('ab', '', 'x', 2)"),
    ("format_two_args", "str.format('{0}-{1}', 'a', 'b')"),
    ("format_repeat_index", "str.format('{0} + {0}', 'x')"),
    ("format_int", "str.format('{0}', 42)"),
    ("format_out_of_range", "str.format('{2}', 'a', 'b')"),
    ("format_empty_braces", "str.format('{}', 'x')"),
    ("format_with_spec", "str.format('{0,number}', 1234.5)"),
    # ---- na / nz
    ("na_true", "na(na)"),
    ("na_false_int", "na(1)"),
    ("na_false_zero", "na(0)"),
    ("na_false_str", "na('x')"),
    ("nz_default", "nz(na)"),
    ("nz_replacement_float", "nz(na, 9.5)"),
    ("nz_replacement_str", "nz(na, 'str')"),
    ("nz_replacement_bool", "nz(na, true)"),
    ("nz_passthrough", "nz(7)"),
    ("nz_passthrough_float", "nz(7.5)"),
    ("nz_passthrough_zero", "nz(0)"),
    ("nz_na_replacement", "nz(na, na)"),
    # ---- input.* (defaults)
    ("input_int_basic", "input.int(10)"),
    ("input_int_integral_float", "input.int(2.0)"),
    ("input_int_float_passthrough", "input.int(2.5)"),
    ("input_int_string", "input.int('42')"),
    ("input_float_int", "input.float(3)"),
    ("input_float_float", "input.float(1.5)"),
    ("input_bool_true", "input.bool(true)"),
    ("input_bool_int", "input.bool(1)"),
    ("input_string", "input.string('abc')"),
    ("input_string_number", "input.string(5)"),
    ("input_string_bool", "input.string(true)"),
    # ---- str.tonumber
    ("tonumber_int", "str.tonumber('42')"),
    ("tonumber_neg_int", "str.tonumber('-17')"),
    ("tonumber_float", "str.tonumber('3.25')"),
    ("tonumber_neg_float", "str.tonumber('-3.25')"),
    ("tonumber_plus_sign", "str.tonumber('+42')"),
    ("tonumber_leading_dot", "str.tonumber('.5')"),
    ("tonumber_trailing_dot", "str.tonumber('5.')"),
    ("tonumber_whitespace", "str.tonumber('  42  ')"),
    ("tonumber_sci", "str.tonumber('1e3')"),
    ("tonumber_sci_neg_exp", "str.tonumber('1E-3')"),
    ("tonumber_underscores", "str.tonumber('1_000.5')"),
    ("tonumber_inf", "str.tonumber('inf')"),
    ("tonumber_neg_inf", "str.tonumber('-Infinity')"),
    ("tonumber_empty", "str.tonumber('')"),
    ("tonumber_spaces", "str.tonumber('   ')"),
    ("tonumber_invalid", "str.tonumber('abc')"),
    ("tonumber_partial_invalid", "str.tonumber('12a3')"),
    ("tonumber_thousands_sep", "str.tonumber('1,000')"),
    ("tonumber_placeholder", "str.tonumber('YYYY-MM')"),
    ("tonumber_na", "str.tonumber(na)"),
    ("tonumber_bool_true", "str.tonumber(true)"),
    ("tonumber_bool_false", "str.tonumber(false)"),
    ("tonumber_int_arg", "str.tonumber(7)"),
    ("tonumber_float_arg", "str.tonumber(2.5)"),
    # ---- math: tan/isfinite/round_to_mintick
    ("tan_zero", "math.tan(0)"),
    ("tan_one", "math.tan(1)"),
    ("tan_na", "math.tan(na)"),
    ("isfinite_float", "math.isfinite(1.5)"),
    ("isfinite_inf", "math.isfinite(1e400)"),
    ("isfinite_na", "math.isfinite(na)"),
    ("round_to_mintick_2_675", "math.round_to_mintick(2.675)"),
    ("round_to_mintick_plain", "math.round_to_mintick(1.2345)"),
    # ---- str: trim/repeat/pos/join/match/format_time
    ("str_trim_basic", "str.trim('  hi  ')"),
    ("str_trim_na", "str.trim(na)"),
    ("str_repeat_3", "str.repeat('ab', 3)"),
    ("str_repeat_zero", "str.repeat('x', 0)"),
    ("str_repeat_na", "str.repeat(na, 3)"),
    ("str_repeat_na_count", "str.repeat('x', na)"),
    ("str_pos_hit", "str.pos('hello', 'l')"),
    ("str_pos_miss", "str.pos('hello', 'z')"),
    ("str_match_hit", "str.match('hello world', 'world')"),
    ("str_match_miss", "str.match('hello', 'z')"),
    ("str_match_na", "str.match(na, 'x')"),
    ("str_join_basic", "str.join(array.from('a', 'b', 'c'), ',')"),
    ("str_join_empty", "str.join(array.from(), ',')"),
    ("str_join_na_sep", "str.join(array.from('a', 'b'), na)"),
    ("str_join_na_array", "str.join(na, ',')"),
    ("str_format_time_default", "str.format_time(0)"),
    ("str_format_time_date", "str.format_time(0, 'yyyy-MM-dd')"),
    ("str_format_time_hm", "str.format_time(1700000000, 'HH:mm')"),
    ("str_format_time_ms", "str.format_time(1700000000000, 'yyyy-MM-dd')"),
    ("str_format_time_na", "str.format_time(na)"),
    # ---- color: channel accessors and gradient
    ("color_r", "color.r(color.red)"),
    ("color_g", "color.g(color.green)"),
    ("color_b", "color.b(color.blue)"),
    ("color_t_opaque", "color.t(color.red)"),
    ("color_t_transparent", "color.t(color.new(color.red, 100))"),
    ("color_t_half", "color.t(color.new(color.red, 25))"),
    ("color_r_na", "color.r(na)"),
    ("color_from_gradient_half", "color.from_gradient(0.5, 0, 1, color.new('#000000'), color.new('#ffffff'))"),
    ("color_from_gradient_lo", "color.from_gradient(0, 0, 1, color.new('#000000'), color.new('#ffffff'))"),
    ("color_from_gradient_hi", "color.from_gradient(1, 0, 1, color.new('#000000'), color.new('#ffffff'))"),
    ("color_from_gradient_na", "color.from_gradient(na, 0, 1, color.new('#112233'), color.new('#ffffff'))"),
    ("color_from_gradient_flat", "color.from_gradient(1, 1, 1, color.new('#112233'), color.new('#ffffff'))"),
]

def esc(s: str) -> str:
    return s.replace("\\", "\\\\").replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")

def canon(expr: str, value, exc):
    if exc is not None:
        return "unsupported_by_pyne"
    if value is None:
        return "na"
    if isinstance(value, bool):
        return f"bool:{'true' if value else 'false'}"
    if isinstance(value, int):
        return f"int:{value}"
    if isinstance(value, float):
        return f"float:{value!r}"
    if isinstance(value, str):
        import re
        if re.fullmatch(r"#([0-9a-fA-F]{6})([0-9a-fA-F]{2})?", expr.strip()) or expr.strip().startswith("input.color"):
            return f"color:{value}"
        return f"str:{esc(value)}"
    # pynescript Color object (duck-typed: int r/g/b/a 0-255) -> lowercase hex
    if all(hasattr(value, ch) for ch in "rgba"):
        r, g, b, a = (int(getattr(value, ch)) for ch in "rgba")
        if a >= 255:
            return f"color:#{r:02x}{g:02x}{b:02x}"
        return f"color:#{r:02x}{g:02x}{b:02x}{a:02x}"
    raise AssertionError(f"unexpected value type for {expr!r}: {type(value)}")

def render() -> str:
    from pynescript.ast.helper import literal_eval
    out = [
        "# builtin evaluator golden cases — do not edit by hand",
        "# id<TAB>expression<TAB>expected",
        "# expected: na | int:<i64> | float:<repr> | bool:true|false | str:<escaped> | color:#rrggbb | unsupported_by_pyne",
    ]
    for case_id, expr in CASES:
        try:
            value = literal_eval(expr)
            expected = canon(expr, value, None)
        except Exception:
            expected = "unsupported_by_pyne"
        out.append(f"{case_id}\t{expr}\t{expected}")
    return "\n".join(out) + "\n"

def main() -> int:
    content = render()
    if "--write" in sys.argv[1:]:
        TSV.write_text(content, encoding="utf-8")
        print(f"wrote {TSV} ({len(CASES)} cases)")
        return 0
    if "--check" in sys.argv[1:]:
        if not TSV.exists():
            print(f"MISSING {TSV}", file=sys.stderr)
            return 1
        current = TSV.read_text(encoding="utf-8")
        if current != content:
            import difflib
            sys.stderr.writelines(difflib.unified_diff(current.splitlines(keepends=True), content.splitlines(keepends=True), fromfile=str(TSV), tofile="regenerated"))
            print("builtin_golden: builtins.tsv is stale — run with --write", file=sys.stderr)
            return 1
        print(f"OK_builtins_goldens cases={len(CASES)}")
        return 0
    print(__doc__)
    return 2

if __name__ == "__main__":
    sys.exit(main())
