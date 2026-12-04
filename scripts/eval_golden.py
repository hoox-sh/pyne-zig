#!/usr/bin/env python3
# Copyright (C) 2026 jango-blockchained (hoox-sh)
# SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
"""Generate / check the scalar-evaluator golden table.

Cases are evaluated with pynescript.ast.helper.literal_eval (the SoT for
scalar semantics). Output format (tests/golden/eval/scalar.tsv):

    #  comment lines (ignored)
    <id>\\t<expression>\\t<expected>

<expected> grammar:
    na                      na literal / na result
    int:<i64>
    float:<python-repr>
    bool:true | bool:false
    str:<escaped>           (escapes: \\\\ \\t \\n \\r)
    color:#rrggbb
    unsupported_by_pyne     literal_eval cannot evaluate this row
                            (e.g. bitwise ops); Zig behavior is pinned by
                            unit tests, never by goldens.

Usage:
    python3 scripts/eval_golden.py --write   # regenerate scalar.tsv
    python3 scripts/eval_golden.py --check   # diff; exit 1 on mismatch
"""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TSV = ROOT / "tests" / "golden" / "eval" / "scalar.tsv"

# (id, expression) — order is stable; ids unique.
CASES = [
    # ---- int arithmetic
    ("int_add", "1 + 2"),
    ("int_sub", "7 - 10"),
    ("int_mul", "6 * 7"),
    ("int_mod", "10 % 3"),
    ("int_mod_neg_lhs", "-7 % 3"),
    ("int_mod_neg_rhs", "7 % -3"),
    ("int_mod_both_neg", "-7 % -3"),
    ("int_mod_zero_lhs", "0 % 3"),
    ("int_sub_left_assoc", "10 - 4 - 3"),
    ("int_mul_mod_left_assoc", "2 * 3 % 4"),
    ("int_big_mul", "1234567890123 * 10"),
    ("int_add_parens", "(1 + 2) * 3"),
    ("int_unary_minus", "-5"),
    ("int_unary_plus", "+5"),
    ("int_double_neg", "- -5"),
    ("int_unary_plus_mixed", "+ -5"),
    # ---- float arithmetic
    ("float_div_int", "7 / 2"),
    ("float_div_float", "7.0 / 2.0"),
    ("float_div_mixed", "7 / 2.0"),
    ("float_third", "1 / 3"),
    ("float_add", "1 + 1.5"),
    ("float_mul_mixed", "2 * 3.5"),
    ("float_mul_float", "2 * 3.0"),
    ("float_mul_commuted", "2.0 * 3"),
    ("float_add_chain", "0.1 + 0.2"),
    ("float_neg", "-4.5"),
    ("int_div_by_zero", "10 / 0"),
    ("float_div_by_zero", "1.0 / 0.0"),
    ("int_zero_div_zero", "0 / 0"),
    ("int_mod_by_zero", "10 % 0"),
    ("int_zero_mod_zero", "0 % 0"),
    ("float_mod_by_zero", "10.5 % 0"),
    ("float_mod", "10.5 % 3"),
    ("float_mod_neg_lhs", "-10.5 % 3"),
    ("float_mod_int_rhs", "10 % 3.0"),
    ("float_mod_mixed", "10.5 % 2.0"),
    # ---- precedence
    ("prec_mul_over_add", "1 + 2 * 3"),
    ("prec_paren", "(1 + 2) * 3"),
    ("prec_mod_of_mul", "2 * 3 % 4"),
    ("prec_add_before_cmp", "1 + 2 == 3"),
    ("prec_not_unary_tight", "not 1 < 2"),
    ("prec_not_eq_pair", "not 1 == 2"),
    ("prec_and_before_or", "false or true and false"),
    ("prec_cmp_or", "1 + 1 == 2 or false"),
    # ---- comparisons
    ("cmp_lt_true", "1 < 2"),
    ("cmp_lt_false", "2 < 1"),
    ("cmp_le", "2 <= 2"),
    ("cmp_gt", "3 > 2"),
    ("cmp_ge", "2 >= 3"),
    ("cmp_eq", "1 == 1"),
    ("cmp_neq", "1 != 2"),
    ("cmp_eq_float", "1 == 1.0"),
    ("cmp_eq_float_zero", "0.0 == 0"),
    ("cmp_eq_neg_zero", "0.0 == -0.0"),
    ("cmp_chain_true", "1 < 2 < 3"),
    ("cmp_chain_false", "3 < 2 < 1"),
    ("cmp_chain_eq_eq", "1 == 1 == 1"),
    ("cmp_chain_mixed", "1 <= 2 <= 2"),
    ("cmp_chain_str_true", "'a' < 'b' < 'c'"),
    ("cmp_chain_eq_lt", "1 == 1 < 2"),
    ("cmp_str_lt", "'a' < 'b'"),
    ("cmp_str_le", "'a' <= 'a'"),
    ("cmp_str_eq", "'abc' == 'abc'"),
    ("cmp_str_neq", "'abc' != 'abd'"),
    ("cmp_str_gt_false", "'a' > 'b'"),
    ("cmp_str_empty", "'' == ''"),
    ("cmp_str_prefix", "'a' < 'ab'"),
    ("cmp_str_upper_first", "'A' < 'a'"),
    ("cmp_mixed_str_int_lt", "1 < 'a'"),
    ("cmp_mixed_str_int_eq", "'1' == 1"),
    ("cmp_mixed_str_bool_eq", "'true' == true"),
    ("cmp_bool_eq_int", "true == 1"),
    ("cmp_bool_eq_int0", "false == 0"),
    ("cmp_bool_ord", "true > false"),
    ("cmp_str_vs_num_ge", "'a' >= 1"),
    # ---- bool logic
    ("and_tt", "true and true"),
    ("and_tf", "true and false"),
    ("and_ff", "false and false"),
    ("or_tf", "false or true"),
    ("or_ff", "false or false"),
    ("and_ints_true", "1 and 2"),
    ("and_ints_zero", "0 and 2"),
    ("or_ints", "0 or 2"),
    ("or_zero_zero", "0 or 0"),
    ("and_chain", "true and true and true"),
    ("or_chain", "false or false or 3"),
    ("and_strings", "'a' and 'b'"),
    ("and_empty_string", "'' and 'x'"),
    ("and_empty_second", "'x' and ''"),
    ("or_empty_first", "'' or 'x'"),
    ("or_empty_second", "'x' or ''"),
    ("not_true", "not true"),
    ("not_false", "not false"),
    ("not_int_zero", "not 0"),
    ("not_int_nonzero", "not 5"),
    ("not_float_zero", "not 0.0"),
    ("not_empty_str", "not ''"),
    ("not_nonempty_str", "not 'x'"),
    ("and_strings_result_is_bool", "1 and 'str'"),
    ("or_strings_result_is_bool", "'' or 'x'"),
    # ---- ternary
    ("ternary_true", "true ? 1 : 2"),
    ("ternary_false", "false ? 1 : 2"),
    ("ternary_na_cond", "na ? 1 : 2"),
    ("ternary_zero_cond", "0 ? 1 : 2"),
    ("ternary_nested_right", "true ? 1 : 2 ? 3 : 4"),
    ("ternary_nested_first", "1 ? 2 : 3 ? 4 : 5"),
    ("ternary_lazy_true", "true ? 1 : 1 / 0"),
    ("ternary_lazy_false", "false ? 1 / 0 : 2"),
    ("ternary_returns_na", "true ? na : 5"),
    # ---- string ops
    ("str_concat", "'a' + 'b'"),
    ("str_concat3", "'a' + 'b' + 'c'"),
    ("str_concat_int_rhs", "'a' + 1"),
    ("str_concat_int_lhs", "1 + 'a'"),
    ("str_concat_bool_rhs", "'x' + true"),
    ("str_concat_bool_lhs", "true + 'x'"),
    ("str_concat_float", "'x' + 2.5"),
    ("str_repeat", "'ab' * 3"),
    ("str_repeat_left", "3 * 'ab'"),
    ("str_repeat_zero", "'ab' * 0"),
    ("str_repeat_neg", "'ab' * -1"),
    ("str_repeat_float_exp", "'ab' * 2.0"),
    ("str_eq", "'a' + '1' == 'a1'"),
    # ---- bool arithmetic
    ("bool_add_add", "true + true"),
    ("bool_add_false", "true + false"),
    ("bool_mul_int", "true * 3"),
    ("bool_sub", "false - 1"),
    ("bool_add_float", "true + 1.5"),
    ("bool_int_eq", "true == 1"),
    ("bool_mul_str", "true * 'ab'"),
    # ---- colors
    ("color_eq", "#ff0000 == #ff0000"),
    ("color_neq", "#ff0000 == #00ff00"),
    ("color_lt", "#00ff00 < #ff0000"),
    ("color_concat", "#ff0000 + 'x'"),
    ("color_concat_str_first", "'c=' + #ff0000"),
    ("color_literal", "#ff8800"),
    # ---- na
    ("na_literal", "na"),
    ("na_add_int", "na + 1"),
    ("na_add_float", "na + 1.5"),
    ("na_mul_int", "na * 2"),
    ("na_sub", "na - 1"),
    ("na_div", "na / 2"),
    ("na_mod", "na % 2"),
    ("na_neg", "-na"),
    ("na_pos", "+na"),
    ("na_not", "not na"),
    ("na_eq_na", "na == na"),
    ("na_neq_na", "na != na"),
    ("na_eq_int", "na == 1"),
    ("na_neq_int", "na != 1"),
    ("na_lt_int", "na < 1"),
    ("na_gt_int", "na > 1"),
    ("na_and_true", "na and true"),
    ("na_or_false", "na or false"),
    ("true_and_na", "true and na"),
    ("false_or_na", "false or na"),
    ("na_and_na", "na and na"),
    ("na_or_na", "na or na"),
    ("na_str_add_right", "'a' + na"),
    ("na_str_add_left", "na + 'a'"),
    ("na_str_mul", "'a' * na"),
    ("na_str_eq", "'a' == na"),
    ("na_chain_cmp", "1 < na < 3"),
    ("na_ternary_both", "na ? na : na"),
    # ---- bitwise / shift (literal_eval rejects) — Zig pins semantics in unit tests
    ("bit_and", "1 & 3"),
    ("bit_or", "1 | 2"),
    ("bit_xor", "5 ^ 3"),
    ("bit_shl", "1 << 4"),
    ("bit_shr", "16 >> 2"),
    ("bit_not", "~5"),
]

def esc(s: str) -> str:
    return s.replace("\\", "\\\\").replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")

def canon(expr: str, value, exc: Exception | None) -> str:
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
        # Only a bare color literal keeps color semantics; any derived string
        # is a plain string (PYNE's evaluator is untyped at runtime).
        import re
        if re.fullmatch(r"#([0-9a-fA-F]{6})([0-9a-fA-F]{2})?", expr.strip()):
            return f"color:{value}"
        return f"str:{esc(value)}"
    raise AssertionError(f"unexpected value type for {expr!r}: {type(value)}")

def render() -> str:
    from pynescript.ast.helper import literal_eval
    out = [
        "# scalar evaluator golden cases — do not edit by hand",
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
            sys.stderr.writelines(difflib.unified_diff(
                current.splitlines(keepends=True), content.splitlines(keepends=True),
                fromfile=str(TSV), tofile="regenerated",
            ))
            print("eval_golden: scalar.tsv is stale — run with --write", file=sys.stderr)
            return 1
        print(f"OK_eval_goldens cases={len(CASES)}")
        return 0
    print(__doc__)
    return 2

if __name__ == "__main__":
    sys.exit(main())
