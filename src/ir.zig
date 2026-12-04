// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Thin IR skeleton and the shared `CallDyn` dispatch seam (E0).
//!
//! E0 deliberately has **no bytecode yet**. The IR executes by walking the
//! same AST as the interpreter, but every call is recorded as a
//! [`Op.call_dyn`] instruction and then dispatched through
//! [`eval.dispatch`] — the exact function the interpreter uses. That keeps
//! one semantic kernel and two observable surfaces:
//!
//! - interpreter: `eval.evalBars` (no trace sink)
//! - IR: [`run`] (installs a [`eval.TraceSink`] that records `CallDyn`)
//!
//! From E1 onward a builtin is exercised on both surfaces by running the
//! same script through `eval.evalBars` and `ir.run` and diffing the outputs.
//! The seam is the `CallSite` → `dispatch` boundary, not a duplicated
//! evaluator, so the two surfaces cannot drift on argument evaluation or
//! `na` rules.
//!
//! # Ownership
//!
//! [`Result`] owns two arenas: the evaluator run arena (behind
//! `Result.eval`) and the trace arena behind `module`. Both are freed by
//! `Result.deinit`; `module` slices are valid until then.

const std = @import("std");
const ast = @import("ast.zig");
const eval = @import("eval.zig");

/// Dynamic call: `site` indexes [`Module.call_sites`], `argc` is the number
/// of written arguments. The callee is resolved by name from the call-site
/// metadata and dispatched through the shared registry.
pub const CallDyn = struct {
    site: usize,
    argc: usize,
};

/// E0 instruction set: one opcode, deliberately. Fused ops (e.g. `ta.sma`)
/// and bytecode lowering arrive in Phase 5; neither may change semantics.
pub const Op = union(enum) {
    call_dyn: CallDyn,

    /// Number of arguments popped by this instruction (stack-effect style,
    /// used by the future bytecode verifier).
    pub fn argc(self: Op) usize {
        return switch (self) {
            .call_dyn => |c| c.argc,
        };
    }
};

/// One executed instruction. E0 records one per call execution (per bar),
/// in execution order — the same granularity the interpreter observes.
pub const Instruction = struct {
    op: Op,
    span: ast.Span = .{},
};

/// Per-call-site metadata: the dotted Pine name and written arity. Deduped
/// by stable AST call-site identity, so repeated bars reuse one entry.
pub const CallSiteMeta = struct {
    name: []const u8,
    argc: usize,
    span: ast.Span = .{},
};

/// The trace of one run.
pub const Module = struct {
    instructions: []const Instruction,
    call_sites: []const CallSiteMeta,

    /// Number of recorded `CallDyn` executions.
    pub fn callDynCount(self: Module) usize {
        var n: usize = 0;
        for (self.instructions) |instruction| {
            switch (instruction.op) {
                .call_dyn => n += 1,
            }
        }
        return n;
    }
};

/// IR run result: the evaluator output plus the recorded module. Both alias
/// arenas owned here.
pub const Result = struct {
    eval: eval.Result,
    trace_arena: std.heap.ArenaAllocator,
    module: Module,

    pub fn deinit(self: *Result) void {
        self.eval.deinit();
        self.trace_arena.deinit();
    }
};

const Trace = struct {
    alloc: std.mem.Allocator,
    instructions: std.ArrayListUnmanaged(Instruction) = .empty,
    sites: std.ArrayListUnmanaged(CallSiteMeta) = .empty,
    site_index: std.AutoHashMapUnmanaged(usize, usize) = .empty,

    fn record(self: *Trace, info: eval.CallSiteInfo) eval.EvalError!void {
        const gop = try self.site_index.getOrPut(self.alloc, info.site);
        if (!gop.found_existing) {
            gop.value_ptr.* = self.sites.items.len;
            try self.sites.append(self.alloc, .{
                .name = try self.alloc.dupe(u8, info.name),
                .argc = info.argc,
                .span = info.span,
            });
        }
        try self.instructions.append(self.alloc, .{
            .op = .{ .call_dyn = .{ .site = gop.value_ptr.*, .argc = info.argc } },
            .span = info.span,
        });
    }
};

fn recordCallback(ptr: *anyopaque, info: eval.CallSiteInfo) eval.EvalError!void {
    const trace: *Trace = @ptrCast(@alignCast(ptr));
    try trace.record(info);
}

/// Execute `script` over `bars` on the IR surface. Every call is recorded as
/// a `CallDyn` and dispatched through the same registry as the interpreter.
pub fn run(
    gpa: std.mem.Allocator,
    script: *const ast.Script,
    bars: []const eval.Bar,
    registry: *const eval.BuiltinRegistry,
    options: eval.Options,
) eval.EvalError!Result {
    var trace_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer trace_arena.deinit();

    var trace = Trace{ .alloc = trace_arena.allocator() };
    var run_options = options;
    run_options.trace = .{ .ptr = &trace, .record = recordCallback };

    var eval_result = try eval.evalBarsWithOptions(gpa, script, bars, registry, run_options);
    errdefer eval_result.deinit();

    return .{
        .eval = eval_result,
        .trace_arena = trace_arena,
        .module = .{
            .instructions = trace.instructions.items,
            .call_sites = trace.sites.items,
        },
    };
}
