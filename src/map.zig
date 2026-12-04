// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! E6b — Pine `map.*` core (mutable maps).
//!
//! Source of truth: PYNE 0.7.6
//! `pynescript/ast/evaluator/builtins/map.py` (the `Map` value) and
//! `builtins/map_evaluator.py` (the dispatching handlers). The `Map` object
//! in PYNE is a Python `dict` wrapper: insertion-ordered, `None` keys
//! allowed, bool/int/float keys interoperating numerically, string keys
//! distinct from numeric keys. The handlers below mirror that module:
//!
//! - **Soft** receivers: an `na` receiver yields `na` for every verb
//!   (`map.put`/`map.put_all`/`map.clear` no-op). A *non-map, non-`na`*
//!   receiver is silent for every verb except `map.put` and `map.put_all`,
//!   which raise in PYNE (`_expect_map`); here that is one diagnostic plus
//!   `na`, matching the engine's diagnostics-not-exceptions rule.
//! - **Keys** (engine canonicalization, see `mapKeyFromValue`): `int`,
//!   `float` (integral values fold to `int`; non-integral/out-of-range stay
//!   `float`; `NaN` rejected), `bool` folds into `int` (`true` == `1`),
//!   `string`/`color` compare by bytes, `na` is a legitimate key of its own
//!   sort (`None` in PYNE). Tuples/arrays/maps and `NaN` are rejected with
//!   one diagnostic per call site — PYNE raises `TypeError` for unhashable
//!   keys (its `NaN` key is only reachable by identity; rejected here).
//! - **`map.keys` / `map.values`** return fresh *mutable* arrays (PYNE
//!   returns Python lists), in insertion order.
//! - **`map.copy`** is shallow, like `dict.copy`: value handles (and nested
//!   maps/arrays) are shared with the source.
//! - **Identity**: `map.new() == map.new()` is `false`; a map equals only
//!   itself (PYNE `Map` defines no `__eq__`; see `value.zig`).
//!
//! # Ownership
//!
//! Every map object is allocated from [`eval.Context.runAlloc`] (the run
//! arena). Mutation is in place; copying a [`Value`] copies the handle, so
//! Pine assignment aliases maps. String keys are duplicated into the map's
//! own allocator on insertion. No handler frees a map.
//!
//! # Surfaces
//!
//! Registration is shared by the interpreter and the IR (`CallDyn` dispatch
//! through [`eval.dispatch`]); there is no second implementation.

const std = @import("std");
const eval = @import("eval.zig");
const value_mod = @import("value.zig");

pub const Value = value_mod.Value;
pub const Map = value_mod.Map;
pub const MapKey = value_mod.MapKey;
pub const CallSite = eval.CallSite;
pub const Context = eval.Context;
pub const EvalError = eval.EvalError;

/// Registry names implemented by this module (the 11 `map.*` names).
pub const registered_names = [_][]const u8{
    "map.new",
    "map.put",
    "map.get",
    "map.remove",
    "map.clear",
    "map.copy",
    "map.contains",
    "map.keys",
    "map.values",
    "map.size",
    "map.put_all",
};

/// Build a fresh empty map in the run arena.
pub fn empty(ctx: *Context) EvalError!Value {
    return .{ .map = try Map.create(ctx.runAlloc()) };
}

/// Dispatch one `map.*` call. Unknown names are a registry bug, not a Pine
/// condition: diagnose once and return `na` (never panic).
pub fn call(ctx: *Context, site: *const CallSite) EvalError!Value {
    if (std.mem.eql(u8, site.name, "map.new")) return mapNew(ctx, site);
    if (std.mem.eql(u8, site.name, "map.put")) return mapPut(ctx, site);
    if (std.mem.eql(u8, site.name, "map.get")) return mapGet(ctx, site);
    if (std.mem.eql(u8, site.name, "map.remove")) return mapRemove(ctx, site);
    if (std.mem.eql(u8, site.name, "map.clear")) return mapClear(ctx, site);
    if (std.mem.eql(u8, site.name, "map.copy")) return mapCopy(ctx, site);
    if (std.mem.eql(u8, site.name, "map.contains")) return mapContains(ctx, site);
    if (std.mem.eql(u8, site.name, "map.keys")) return mapKeysValues(ctx, site, true);
    if (std.mem.eql(u8, site.name, "map.values")) return mapKeysValues(ctx, site, false);
    if (std.mem.eql(u8, site.name, "map.size")) return mapSize(ctx, site);
    if (std.mem.eql(u8, site.name, "map.put_all")) return mapPutAll(ctx, site);
    try ctx.addCallDiagnostic(site, "unknown map function `{s}`", .{site.name});
    return .na;
}

// ---------------------------------------------------------------------------
// Argument collection (PYNE ignores extra positional/named args)
// ---------------------------------------------------------------------------

const max_params = 3;

const Args = struct {
    values: [max_params]Value = @splat(.na),
    len: usize = 0,

    fn get(self: *const Args, index: usize) Value {
        return if (index < self.len) self.values[index] else .na;
    }
};

/// Collect positional arguments. PYNE's map handlers read `args[0..2]` and
/// ignore anything beyond; named arguments are matched by position of the
/// declared parameter name. Missing required positions produce one diagnostic
/// (PYNE raises), extra arguments are ignored.
fn collectArgs(ctx: *Context, site: *const CallSite, comptime names: []const []const u8, comptime required: usize) EvalError!?Args {
    var args = Args{};
    var max_index: usize = 0;
    for (site.positional, 0..) |v, i| {
        if (i >= max_params) break; // PYNE ignores extras
        args.values[i] = v;
        max_index = @max(max_index, i + 1);
    }
    for (site.named) |n| {
        var found: ?usize = null;
        for (names, 0..) |name, i| {
            if (std.mem.eql(u8, name, n.name)) {
                found = i;
                break;
            }
        }
        const idx = found orelse {
            try ctx.addCallDiagnostic(site, "{s} has no parameter `{s}`", .{ site.name, n.name });
            return null;
        };
        args.values[idx] = n.value;
        max_index = @max(max_index, idx + 1);
    }
    args.len = max_index;
    if (site.positional.len + site.named.len < required) {
        try ctx.addCallDiagnostic(site, "{s} takes {d} argument(s)", .{ site.name, required });
        return null;
    }
    return args;
}

/// PYNE `_coerce_optional_map`: `na`/non-map → `null`. `hard` mirrors
/// `_expect_map` (PYNE raises TypeError for a non-map non-`na` receiver in
/// `map.put` / `map.put_all`): one diagnostic, then `na`.
fn softMap(ctx: *Context, site: *const CallSite, v: Value, hard: bool) EvalError!?*Map {
    return switch (v) {
        .map => |m| m,
        .na => null,
        else => {
            if (hard) {
                try ctx.addCallDiagnostic(site, "{s}: expected a map, got {s}", .{ site.name, v.typeName() });
            }
            return null;
        },
    };
}

/// Canonicalize a key value; `null` means "not a legal key" (tuple, array,
/// map, NaN float) — the caller diagnoses.
fn keyOf(v: Value) ?MapKey {
    return value_mod.mapKeyFromValue(v);
}

fn badKey(ctx: *Context, site: *const CallSite, v: Value) EvalError!Value {
    try ctx.addCallDiagnostic(site, "{s}: map key must be a string, int, float or na, got {s}", .{ site.name, v.typeName() });
    return .na;
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

fn mapNew(ctx: *Context, site: *const CallSite) EvalError!Value {
    // PYNE's `_builtin_map_new` ignores all arguments.
    _ = site;
    return empty(ctx);
}

fn mapGet(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "map", "key" }, 2)) orelse return .na;
    const map_obj = (try softMap(ctx, site, args.get(0), false)) orelse return .na;
    const key = keyOf(args.get(1)) orelse return badKey(ctx, site, args.get(1));
    return map_obj.get(key) orelse .na;
}

fn mapPut(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "map", "key", "value" }, 3)) orelse return .na;
    const raw_map = args.get(0);
    const map_obj = (try softMap(ctx, site, raw_map, true)) orelse return .na;
    const key_value = args.get(1);
    const key = keyOf(key_value) orelse return badKey(ctx, site, key_value);
    try map_obj.put(key, args.get(2));
    return .na;
}

fn mapPutAll(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "map", "other" }, 2)) orelse return .na;
    const raw_map = args.get(0);
    const map_obj = (try softMap(ctx, site, raw_map, true)) orelse return .na;
    // PYNE: a non-map `other` (or `na`) is a silent no-op (returns None).
    const other = switch (args.get(1)) {
        .map => |m| m,
        else => return .na,
    };
    for (other.entries.items) |entry| {
        try map_obj.put(entry.key, entry.value);
    }
    return .na;
}

fn mapRemove(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "map", "key" }, 2)) orelse return .na;
    const map_obj = (try softMap(ctx, site, args.get(0), false)) orelse return .na;
    const key = keyOf(args.get(1)) orelse return badKey(ctx, site, args.get(1));
    return map_obj.remove(key) orelse .na;
}

fn mapClear(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"map"}, 1)) orelse return .na;
    const map_obj = (try softMap(ctx, site, args.get(0), false)) orelse return .na;
    map_obj.clear();
    return .na;
}

fn mapContains(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{ "map", "key" }, 2)) orelse return .na;
    const map_obj = (try softMap(ctx, site, args.get(0), false)) orelse return .na;
    const key = keyOf(args.get(1)) orelse return badKey(ctx, site, args.get(1));
    return .{ .bool = map_obj.containsKey(key) };
}

fn mapCopy(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"map"}, 1)) orelse return .na;
    const map_obj = (try softMap(ctx, site, args.get(0), false)) orelse return .na;
    return .{ .map = try map_obj.cloneShallow(ctx.runAlloc()) };
}

fn mapKeysValues(ctx: *Context, site: *const CallSite, want_keys: bool) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"map"}, 1)) orelse return .na;
    const map_obj = (try softMap(ctx, site, args.get(0), false)) orelse return .na;
    const arr = try value_mod.Array.create(ctx.runAlloc());
    try arr.items.ensureTotalCapacity(arr.alloc, map_obj.entries.items.len);
    for (map_obj.entries.items) |entry| {
        arr.items.appendAssumeCapacity(if (want_keys) value_mod.valueFromMapKey(entry.key) else entry.value);
    }
    return .{ .array = arr };
}

fn mapSize(ctx: *Context, site: *const CallSite) EvalError!Value {
    const args = (try collectArgs(ctx, site, &.{"map"}, 1)) orelse return .na;
    const map_obj = (try softMap(ctx, site, args.get(0), false)) orelse return .na;
    return .{ .int = @intCast(map_obj.len()) };
}
