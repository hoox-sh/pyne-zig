// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! `pyne-bench` — corpus benchmark harness for the pyne Zig engine.
//!
//! Mirrors the Rust `pyne-bench` surface: one process per backend, the whole
//! corpus in sorted order, a full parse + evaluate pass per timed run, cold =
//! first run, warm = median of `--repeat` runs after `--warmup` untimed runs.
//! Peak RSS comes from `/proc/self/status` `VmHWM` when available.
//!
//! Usage:
//!
//! ```text
//! zig build bench -- --corpus ../pyne-rust/bench/corpus \
//!   --bars /tmp/bars-2000.json --backend interpreter \
//!   --warmup 2 --repeat 5 --json results.json
//!
//! zig build bench -- --script 01_sma.pine --bars bars.json \
//!   --backend ir --values
//! ```
//!
//! `--values` prints `{"values":[...]}` for one script (`null` = Pine `na`)
//! and nothing else; it is the wire format the parity matrix consumes.
//!
//! This harness measures the interpreter (`pyne.eval.evalBarsWithOptions`) and
//! the IR surface (`pyne.ir.run`). The IR surface records every call through
//! the same registry; it is not a native-code backend.

const std = @import("std");
const pyne = @import("pyne");

const ast = pyne.ast;
const eval = pyne.eval;
const ir = pyne.ir;
const value_mod = pyne.value;
const Value = value_mod.Value;
const Io = std.Io;

const BarJson = struct {
    open: f64,
    high: f64,
    low: f64,
    close: f64,
    volume: f64,
    time: i64,
};

const Backend = enum {
    interpreter,
    ir,

    fn parse(s: []const u8) ?Backend {
        if (std.mem.eql(u8, s, "interpreter")) return .interpreter;
        if (std.mem.eql(u8, s, "ir")) return .ir;
        return null;
    }

    fn name(self: Backend) []const u8 {
        return switch (self) {
            .interpreter => "interpreter",
            .ir => "ir",
        };
    }
};

const Config = struct {
    corpus: ?[]const u8 = null,
    bars: ?[]const u8 = null,
    backend: Backend = .interpreter,
    warmup: usize = 2,
    repeat: usize = 5,
    json: ?[]const u8 = null,
    script: ?[]const u8 = null,
    values: bool = false,
    help: bool = false,
};

const ScriptReport = struct {
    name: []const u8,
    status: []const u8 = "ok",
    err: ?[]const u8 = null,
    cold_ms: ?f64 = null,
    median_ms: ?f64 = null,
    us_per_bar: ?f64 = null,
    values: ?[]Value = null,
    values_len: usize = 0,
};

const RunOutcome = struct {
    ms: f64,
    values: []Value,
    values_len: usize,
};

fn usage(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(
        \\pyne-bench — corpus benchmark harness for the pyne Zig engine
        \\
        \\Usage:
        \\  pyne-bench --corpus <dir> --bars <file> [options]
        \\  pyne-bench --script <file> --bars <file> [--values]
        \\
        \\Options:
        \\  --corpus <dir>       Directory of .pine files (flat, sorted).
        \\  --script <file>      Run one script instead of a corpus.
        \\  --bars <file>        JSON array of {open,high,low,close,volume,time}.
        \\  --backend <name>     interpreter (default) | ir.
        \\  --warmup <N>         Untimed runs before timing (default 2).
        \\  --repeat <N>         Timed runs; median is reported (default 5).
        \\  --json <path|->      Write the JSON report to <path>; '-' = stdout.
        \\  --values             Print {"values":[...]} for one script, then exit.
        \\  -h, --help           Show this help.
        \\
    );
}

fn parseArgs(args: []const [:0]const u8) !Config {
    var cfg = Config{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            cfg.help = true;
        } else if (std.mem.eql(u8, a, "--values")) {
            cfg.values = true;
        } else if (std.mem.eql(u8, a, "--corpus")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cfg.corpus = args[i];
        } else if (std.mem.eql(u8, a, "--script")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cfg.script = args[i];
        } else if (std.mem.eql(u8, a, "--bars")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cfg.bars = args[i];
        } else if (std.mem.eql(u8, a, "--backend")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cfg.backend = Backend.parse(args[i]) orelse return error.BadBackend;
        } else if (std.mem.eql(u8, a, "--warmup")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cfg.warmup = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, a, "--repeat")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cfg.repeat = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, a, "--json")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cfg.json = args[i];
        } else {
            return error.UnknownArg;
        }
    }
    return cfg;
}

fn readAll(io: Io, path: []const u8, gpa: std.mem.Allocator) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 30));
}

fn loadBars(io: Io, gpa: std.mem.Allocator, path: []const u8) ![]eval.Bar {
    const text = try readAll(io, path, gpa);
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice([]BarJson, gpa, text, .{});
    defer parsed.deinit();
    const bars = try gpa.alloc(eval.Bar, parsed.value.len);
    for (parsed.value, 0..) |b, i| {
        bars[i] = .{
            .open = b.open,
            .high = b.high,
            .low = b.low,
            .close = b.close,
            .volume = b.volume,
            .time = b.time,
            .bar_index = @intCast(i),
        };
    }
    return bars;
}

fn listCorpus(io: Io, gpa: std.mem.Allocator, dir_path: []const u8) ![]const []const u8 {
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".pine")) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return names.toOwnedSlice(gpa);
}

fn peakRssMb(io: Io, gpa: std.mem.Allocator) ?f64 {
    // `/proc/self/status` reports size 0 to stat(2); the size-aware
    // readFileAlloc path would return an empty buffer. Stream to EOF instead.
    var file = Io.Dir.cwd().openFile(io, "/proc/self/status", .{}) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const text = reader.interface.allocRemaining(gpa, .limited(1 << 20)) catch return null;
    defer gpa.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "VmHWM:")) continue;
        const rest = std.mem.trim(u8, line["VmHWM:".len..], " \t");
        const kb_text = std.mem.trim(u8, rest, "kB \t");
        const kb = std.fmt.parseFloat(f64, kb_text) catch return null;
        return kb / 1024.0;
    }
    return null;
}

fn outColumn(gpa: std.mem.Allocator, output: *const eval.EvalOutput) !struct { values: []Value, len: usize } {
    for (output.plots) |p| {
        if (std.mem.eql(u8, p.name, "out")) {
            return .{ .values = try gpa.dupe(Value, p.values), .len = p.values.len };
        }
    }
    return .{ .values = try gpa.dupe(Value, output.values), .len = output.values.len };
}

fn runOnce(
    io: Io,
    gpa: std.mem.Allocator,
    source: []const u8,
    bars: []const eval.Bar,
    backend: Backend,
    registry: *const eval.BuiltinRegistry,
) !RunOutcome {
    const t0 = Io.Clock.now(.awake, io).nanoseconds;
    var parsed = try pyne.parser.parse(gpa, source);
    defer parsed.deinit();
    if (parsed.diagnostics.len != 0) {
        return error.ParseDiagnostics;
    }
    switch (backend) {
        .interpreter => {
            var result = try eval.evalBarsWithOptions(gpa, parsed.script, bars, registry, .{});
            defer result.deinit();
            const col = try outColumn(gpa, &result.output);
            const t1 = Io.Clock.now(.awake, io).nanoseconds;
            return .{
                .ms = @as(f64, @floatFromInt(t1 - t0)) / 1_000_000.0,
                .values = col.values,
                .values_len = col.len,
            };
        },
        .ir => {
            var result = try ir.run(gpa, parsed.script, bars, registry, .{});
            defer result.deinit();
            const col = try outColumn(gpa, &result.eval.output);
            const t1 = Io.Clock.now(.awake, io).nanoseconds;
            return .{
                .ms = @as(f64, @floatFromInt(t1 - t0)) / 1_000_000.0,
                .values = col.values,
                .values_len = col.len,
            };
        },
    }
}

fn median(xs: []f64) f64 {
    std.mem.sort(f64, xs, {}, struct {
        fn lessThan(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.lessThan);
    const n = xs.len;
    if (n == 0) return 0.0;
    if (n % 2 == 1) return xs[n / 2];
    return (xs[n / 2 - 1] + xs[n / 2]) / 2.0;
}

fn jsonString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    // `printStringEscaped` already writes the surrounding quotes.
    try w.printStringEscaped(s);
}

fn jsonValue(w: *Io.Writer, v: Value) Io.Writer.Error!void {
    switch (v) {
        .na => try w.writeAll("null"),
        .int => |i| try w.print("{d}", .{i}),
        .float => |f| {
            if (std.math.isNan(f) or std.math.isInf(f)) {
                try w.writeAll("null");
            } else {
                try w.print("{d}", .{f});
            }
        },
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .string => |s| try jsonString(w, s),
        else => try w.writeAll("null"),
    }
}

fn jsonOptF64(w: *Io.Writer, v: ?f64) Io.Writer.Error!void {
    if (v) |x| {
        if (std.math.isNan(x) or std.math.isInf(x)) try w.writeAll("null") else try w.print("{d}", .{x});
    } else {
        try w.writeAll("null");
    }
}

fn writeReport(
    w: *Io.Writer,
    cfg: Config,
    bar_path: []const u8,
    bar_count: usize,
    reports: []const ScriptReport,
    total_ms: f64,
    rss: ?f64,
) !void {
    try w.writeAll("{\"engine\":\"zig\",\"version\":\"0.1.0\",\"backend\":");
    try jsonString(w, cfg.backend.name());
    try w.writeAll(",\"bars\":{\"source\":\"file\",\"path\":");
    try jsonString(w, bar_path);
    try w.print(",\"count\":{d}}},\"tolerance\":0.0,\"baseline\":{{\"configured\":false}},\"scripts\":[", .{bar_count});
    var ok: usize = 0;
    var failed: usize = 0;
    for (reports, 0..) |r, i| {
        if (i != 0) try w.writeByte(',');
        if (std.mem.eql(u8, r.status, "ok")) ok += 1 else failed += 1;
        try w.writeAll("{\"script\":");
        try jsonString(w, r.name);
        try w.writeAll(",\"status\":");
        try jsonString(w, r.status);
        try w.writeAll(",\"error\":");
        if (r.err) |e| try jsonString(w, e) else try w.writeAll("null");
        try w.writeAll(",\"parity\":{\"status\":\"skipped\",\"reason\":\"no baseline\"},\"timing\":");
        if (r.cold_ms != null and r.median_ms != null) {
            try w.writeAll("{\"cold_ms\":");
            try jsonOptF64(w, r.cold_ms);
            try w.writeAll(",\"median_ms\":");
            try jsonOptF64(w, r.median_ms);
            try w.writeAll(",\"us_per_bar\":");
            try jsonOptF64(w, r.us_per_bar);
            try w.print(",\"repeat\":{d},\"warmup\":{d}}}", .{ cfg.repeat, cfg.warmup });
        } else {
            try w.writeAll("null}");
        }
        try w.writeByte('}');
    }
    try w.print(
        "],\"summary\":{{\"total\":{d},\"ok\":{d},\"failed\":{d},\"parity_failed\":0,\"total_ms\":",
        .{ reports.len, ok, failed },
    );
    if (reports.len == 0) try w.writeAll("null") else try w.print("{d}", .{total_ms});
    try w.writeAll(",\"peak_rss_mb\":");
    try jsonOptF64(w, rss);
    try w.writeAll("},\"timings_emitted\":true,\"warnings\":[]}\n");
}

fn writeTable(w: *Io.Writer, cfg: Config, bar_count: usize, reports: []const ScriptReport, total_ms: f64) !void {
    try w.print("pyne-bench (zig) backend={s} bars={d} warmup={d} repeat={d}\n", .{
        cfg.backend.name(), bar_count, cfg.warmup, cfg.repeat,
    });
    try w.writeAll("script                                       status   cold ms   median ms   us/bar\n");
    for (reports) |r| {
        if (r.cold_ms != null and r.median_ms != null) {
            try w.print("{s:<44} {s:<8} {d:>8.3} {d:>11.3} {d:>8.3}\n", .{
                r.name, r.status, r.cold_ms.?, r.median_ms.?, r.us_per_bar.?,
            });
        } else {
            try w.print("{s:<44} {s:<8} {s:>8} {s:>11} {s:>8}\n", .{
                r.name, r.status, "-", "-", "-",
            });
        }
    }
    try w.print("total_ms={d:.3}\n", .{total_ms});
}

fn realMain(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(arena);

    const cfg = parseArgs(args) catch |err| {
        var ebuf: [4096]u8 = undefined;
        var ew = Io.File.stderr().writer(io, &ebuf);
        try ew.interface.print("pyne-bench: {s}\n", .{@errorName(err)});
        try ew.interface.flush();
        return 2;
    };
    if (cfg.help) {
        var obuf: [8192]u8 = undefined;
        var ow = Io.File.stdout().writer(io, &obuf);
        try usage(&ow.interface);
        try ow.interface.flush();
        return 0;
    }
    const bar_path = cfg.bars orelse {
        var ebuf: [4096]u8 = undefined;
        var ew = Io.File.stderr().writer(io, &ebuf);
        try ew.interface.writeAll("pyne-bench: --bars is required\n");
        try ew.interface.flush();
        return 2;
    };

    const bars = loadBars(io, gpa, bar_path) catch |err| {
        var ebuf: [4096]u8 = undefined;
        var ew = Io.File.stderr().writer(io, &ebuf);
        try ew.interface.print("pyne-bench: cannot load bars {s}: {s}\n", .{ bar_path, @errorName(err) });
        try ew.interface.flush();
        return 2;
    };
    defer gpa.free(bars);

    var registry = eval.BuiltinRegistry.init();
    defer registry.deinit(gpa);
    try pyne.builtins.registerAll(&registry, gpa);

    // --values: one script, one run, the wire format only.
    if (cfg.values) {
        const script_path = cfg.script orelse {
            var ebuf: [4096]u8 = undefined;
            var ew = Io.File.stderr().writer(io, &ebuf);
            try ew.interface.writeAll("pyne-bench: --values requires --script\n");
            try ew.interface.flush();
            return 2;
        };
        const source = readAll(io, script_path, gpa) catch |err| {
            var ebuf: [4096]u8 = undefined;
            var ew = Io.File.stderr().writer(io, &ebuf);
            try ew.interface.print("pyne-bench: cannot read {s}: {s}\n", .{ script_path, @errorName(err) });
            try ew.interface.flush();
            return 2;
        };
        defer gpa.free(source);
        const outcome = runOnce(io, gpa, source, bars, cfg.backend, &registry) catch |err| {
            var ebuf: [4096]u8 = undefined;
            var ew = Io.File.stderr().writer(io, &ebuf);
            try ew.interface.print("pyne-bench: {s}: {s}\n", .{ script_path, @errorName(err) });
            try ew.interface.flush();
            return 1;
        };
        defer gpa.free(outcome.values);
        var obuf: [65536]u8 = undefined;
        var ow = Io.File.stdout().writer(io, &obuf);
        const w = &ow.interface;
        try w.writeAll("{\"values\":[");
        for (outcome.values, 0..) |v, i| {
            if (i != 0) try w.writeByte(',');
            try jsonValue(w, v);
        }
        try w.writeAll("]}\n");
        try w.flush();
        return 0;
    }

    // Corpus or single script.
    var names: []const []const u8 = &.{};
    var owned_names = false;
    var single_path: ?[]const u8 = null;
    if (cfg.script) |s| {
        single_path = s;
        const base = std.fs.path.basename(s);
        const one = try arena.alloc([]const u8, 1);
        one[0] = base;
        names = one;
    } else {
        const corpus = cfg.corpus orelse {
            var ebuf: [4096]u8 = undefined;
            var ew = Io.File.stderr().writer(io, &ebuf);
            try ew.interface.writeAll("pyne-bench: --corpus or --script is required\n");
            try ew.interface.flush();
            return 2;
        };
        names = try listCorpus(io, gpa, corpus);
        owned_names = true;
    }
    defer if (owned_names) {
        for (names) |n| gpa.free(n);
        gpa.free(names);
    };

    var reports = try arena.alloc(ScriptReport, names.len);
    var total_ms: f64 = 0.0;
    for (names, 0..) |name, idx| {
        const path = if (single_path) |p| p else try std.fs.path.join(arena, &.{ cfg.corpus.?, name });
        const source = readAll(io, path, gpa) catch |err| {
            reports[idx] = .{ .name = name, .status = "error", .err = try std.fmt.allocPrint(arena, "read: {s}", .{@errorName(err)}) };
            continue;
        };
        defer gpa.free(source);

        // Cold run + parity values.
        const cold = runOnce(io, gpa, source, bars, cfg.backend, &registry) catch |err| {
            reports[idx] = .{ .name = name, .status = "error", .err = try std.fmt.allocPrint(arena, "{s}", .{@errorName(err)}) };
            continue;
        };
        defer gpa.free(cold.values);
        var rep = ScriptReport{ .name = name, .cold_ms = cold.ms };
        rep.values = cold.values;
        rep.values_len = cold.values_len;

        // Warmup.
        var wu: usize = 0;
        var warmup_failed = false;
        while (wu < cfg.warmup) : (wu += 1) {
            const o = runOnce(io, gpa, source, bars, cfg.backend, &registry) catch {
                warmup_failed = true;
                break;
            };
            gpa.free(o.values);
        }
        if (warmup_failed) {
            rep.status = "error";
            rep.err = "warmup failed";
            reports[idx] = rep;
            continue;
        }

        // Timed repeats.
        var times = try arena.alloc(f64, cfg.repeat);
        var ri: usize = 0;
        var repeat_failed = false;
        while (ri < cfg.repeat) : (ri += 1) {
            const o = runOnce(io, gpa, source, bars, cfg.backend, &registry) catch {
                repeat_failed = true;
                break;
            };
            gpa.free(o.values);
            times[ri] = o.ms;
        }
        if (repeat_failed or ri == 0) {
            rep.status = "error";
            rep.err = "repeat failed";
            reports[idx] = rep;
            continue;
        }
        const med = median(times[0..ri]);
        rep.median_ms = med;
        rep.us_per_bar = if (bars.len == 0) 0.0 else (med * 1000.0) / @as(f64, @floatFromInt(bars.len));
        total_ms += med;
        reports[idx] = rep;
    }

    const rss = peakRssMb(io, gpa);
    if (cfg.json) |out_path| {
        if (std.mem.eql(u8, out_path, "-")) {
            var obuf: [65536]u8 = undefined;
            var ow = Io.File.stdout().writer(io, &obuf);
            try writeReport(&ow.interface, cfg, bar_path, bars.len, reports, total_ms, rss);
            try ow.interface.flush();
            var ebuf: [65536]u8 = undefined;
            var ew = Io.File.stderr().writer(io, &ebuf);
            try writeTable(&ew.interface, cfg, bars.len, reports, total_ms);
            try ew.interface.flush();
        } else {
            var f = try Io.Dir.cwd().createFile(io, out_path, .{});
            defer f.close(io);
            var fbuf: [65536]u8 = undefined;
            var fw = f.writer(io, &fbuf);
            try writeReport(&fw.interface, cfg, bar_path, bars.len, reports, total_ms, rss);
            try fw.interface.flush();
            var obuf: [65536]u8 = undefined;
            var ow = Io.File.stdout().writer(io, &obuf);
            try writeTable(&ow.interface, cfg, bars.len, reports, total_ms);
            try ow.interface.flush();
        }
    } else {
        var obuf: [65536]u8 = undefined;
        var ow = Io.File.stdout().writer(io, &obuf);
        try writeTable(&ow.interface, cfg, bars.len, reports, total_ms);
        try ow.interface.flush();
    }

    for (reports) |r| {
        if (!std.mem.eql(u8, r.status, "ok")) return 1;
    }
    return 0;
}

pub fn main(init: std.process.Init) !void {
    const code = realMain(init) catch |err| {
        const io = init.io;
        var ebuf: [4096]u8 = undefined;
        var ew = Io.File.stderr().writer(io, &ebuf);
        ew.interface.print("pyne-bench: fatal: {s}\n", .{@errorName(err)}) catch {};
        ew.interface.flush() catch {};
        std.process.exit(2);
    };
    if (code != 0) std.process.exit(code);
}
