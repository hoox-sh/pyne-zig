// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E9c — the three bare names with no namespaced target:
//! `box`, `fixnan` and `tickerid`.
//!
//! PYNE 0.7.6:
//!
//! - `box(x)` is the drawing-type identity cast (`drawing.py`
//!   `_handle_type_cast`): `box(na)` → `na`, no argument → `na`, extra
//!   arguments accepted without a diagnostic. It is not a constructor;
//!   `box.new` still resolves through the `box` namespace.
//! - `fixnan(x)` carries the last non-`na` value per call site. There is no
//!   zero seed: a site that starts `na` stays `na` until the first real
//!   sample (reference Pine semantics; PYNE's bar-mode path).
//! - `tickerid(prefix, ticker?, prefix=…, ticker=…, symbol=…)` is the
//!   v3/v4 `prefix:ticker` string constructor (PYNE `tickerid_v4`). A
//!   one-argument call is the full ticker; `na`/empty components are
//!   omitted; both components are stripped. Keyword `ticker` wins over
//!   `symbol`, both win over the positional second argument; keyword
//!   `prefix` wins over the positional first. Extra positional arguments
//!   are accepted and ignored, like PYNE's `*extra`.

const std = @import("std");
const eval = @import("eval.zig");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;
pub const Context = eval.Context;
pub const CallSite = eval.CallSite;
pub const EvalError = eval.EvalError;

pub const names = [_][]const u8{ "box", "fixnan", "tickerid" };

pub fn call(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    const name = call_site.name;
    if (std.mem.eql(u8, name, "box")) {
        // PYNE `_handle_type_cast`: `args[0] if args else None` — no arity
        // diagnostic, no matter how many arguments were written.
        return if (call_site.positional.len > 0) call_site.positional[0] else .na;
    }
    if (std.mem.eql(u8, name, "fixnan")) return fixnan(ctx, call_site);
    if (std.mem.eql(u8, name, "tickerid")) return tickerid(ctx, call_site);
    return fail(ctx, call_site, "unknown legacy builtin `{s}`", .{name});
}

fn fixnan(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    if (!try expectArity(ctx, call_site, 1, 1)) return .na;
    const raw = call_site.positional[0];
    const is_na = switch (raw) {
        .na => true,
        .float => |f| std.math.isNan(f),
        else => false,
    };
    if (is_na) return ctx.fixnan_state.get(call_site.id) orelse .na;
    const owned = try raw.clone(ctx.runAlloc());
    try ctx.fixnan_state.put(ctx.runAlloc(), call_site.id, owned);
    return owned;
}

/// PYNE `tickerid_v4`: keyword overrides in the order `ticker` > `symbol` >
/// positional; `prefix` keyword overrides positional. `na` renders as the
/// empty string; both components are stripped. A one-argument call returns
/// the argument. Extra positional arguments are accepted and ignored.
fn tickerid(ctx: *Context, call_site: *const CallSite) EvalError!Value {
    const prefix_v = namedArgOpt(call_site, "prefix") orelse call_site.positionalArg(0);
    const ticker_v = namedArgOpt(call_site, "ticker") orelse
        namedArgOpt(call_site, "symbol") orelse
        call_site.positionalArg(1);
    const prefix = try scalarText(ctx.runAlloc(), prefix_v);
    const ticker = try scalarText(ctx.runAlloc(), ticker_v);
    const p = std.mem.trim(u8, prefix, " \t\r\n");
    const t = std.mem.trim(u8, ticker, " \t\r\n");
    const out = if (p.len != 0 and t.len != 0)
        try std.fmt.allocPrint(ctx.runAlloc(), "{s}:{s}", .{ p, t })
    else if (t.len != 0)
        t
    else
        p;
    return .{ .string = out };
}

/// Keyword argument by name, or `null` when absent — unlike
/// [`CallSite.namedArg`] this distinguishes an absent keyword from an
/// explicit `na`, which PYNE's `kwargs.get(key, default)` also does.
fn namedArgOpt(call_site: *const CallSite, name: []const u8) ?Value {
    for (call_site.named) |n| {
        if (std.mem.eql(u8, n.name, name)) return n.value;
    }
    return null;
}

fn scalarText(alloc: std.mem.Allocator, v: Value) EvalError![]const u8 {
    return switch (v) {
        .na => "",
        .int => |i| std.fmt.allocPrint(alloc, "{d}", .{i}),
        .float => |f| std.fmt.allocPrint(alloc, "{d}", .{f}),
        .bool => |b| if (b) "true" else "false",
        .string => |s| s,
        .color => |s| s,
        else => "",
    };
}

fn expectArity(ctx: *Context, call_site: *const CallSite, min: usize, max: usize) EvalError!bool {
    const n = call_site.positional.len;
    if (n >= min and n <= max) return true;
    if (min == max) {
        try ctx.addCallDiagnostic(call_site, "{s} takes exactly {d} argument(s), got {d}", .{ call_site.name, min, n });
    } else {
        try ctx.addCallDiagnostic(call_site, "{s} takes {d}-{d} arguments, got {d}", .{ call_site.name, min, max, n });
    }
    return false;
}

fn fail(ctx: *Context, call_site: *const CallSite, comptime fmt: []const u8, args: anytype) EvalError!Value {
    try ctx.addCallDiagnostic(call_site, fmt, args);
    return .na;
}
