// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Build graph for pyne (slice 0 scaffold).
//!
//!   zig build test   — unit tests (src/) + integration tests (tests/)
//!
//! The library module is `pyne`. Tests link it; there is no installable
//! artifact yet (a CLI is out of scope until after the 0.1.0 bar).

const std = @import("std");

/// Exact flags recorded in `backend/vendor/sqlite/README.md`.
const sqlite_flags: []const []const u8 = &.{
    "-DSQLITE_THREADSAFE=1",
    "-DSQLITE_OMIT_LOAD_EXTENSION",
    "-DSQLITE_DQS=0",
    "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
};

/// Compile the vendored amalgamation into `mod` (backend targets only; the
/// `pyne` engine module must stay free of libc and SQLite). `sqlite_c` is the
/// build-time translate-c module for `sqlite3.h`.
fn addSqlite(
    mod: *std.Build.Module,
    b: *std.Build,
    sqlite_c: *std.Build.Module,
) void {
    mod.addCSourceFile(.{
        .file = b.path("backend/vendor/sqlite/sqlite3.c"),
        .flags = sqlite_flags,
    });
    mod.addIncludePath(b.path("backend/vendor/sqlite"));
    mod.addImport("sqlite3", sqlite_c);
    mod.link_libc = true;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const pyne_mod = b.addModule("pyne", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Unit tests inside src/ (the module under test itself).
    const unit_tests = b.addTest(.{
        .root_module = pyne_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    // Integration / golden tests under tests/.
    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/golden_colors_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const integration_tests = b.addTest(.{
        .root_module = integration_mod,
    });
    const run_integration_tests = b.addRunArtifact(integration_tests);

    const golden_lexer_mod = b.createModule(.{
        .root_source_file = b.path("tests/golden_lexer_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const golden_lexer_tests = b.addTest(.{
        .root_module = golden_lexer_mod,
    });
    const run_golden_lexer_tests = b.addRunArtifact(golden_lexer_tests);

    const golden_parser_mod = b.createModule(.{
        .root_source_file = b.path("tests/golden_parser_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const golden_parser_tests = b.addTest(.{
        .root_module = golden_parser_mod,
    });
    const run_golden_parser_tests = b.addRunArtifact(golden_parser_tests);

    const golden_unparse_mod = b.createModule(.{
        .root_source_file = b.path("tests/golden_unparse_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const golden_unparse_tests = b.addTest(.{
        .root_module = golden_unparse_mod,
    });
    const run_golden_unparse_tests = b.addRunArtifact(golden_unparse_tests);

    const eval_skeleton_mod = b.createModule(.{
        .root_source_file = b.path("tests/eval_skeleton_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const eval_skeleton_tests = b.addTest(.{
        .root_module = eval_skeleton_mod,
    });
    const run_eval_skeleton_tests = b.addRunArtifact(eval_skeleton_tests);

    const builtin_golden_mod = b.createModule(.{
        .root_source_file = b.path("tests/builtin_golden_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const builtin_golden_tests = b.addTest(.{
        .root_module = builtin_golden_mod,
    });
    const run_builtin_golden_tests = b.addRunArtifact(builtin_golden_tests);

    const time_intrinsics_mod = b.createModule(.{
        .root_source_file = b.path("tests/time_intrinsics_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const time_intrinsics_tests = b.addTest(.{
        .root_module = time_intrinsics_mod,
    });
    const run_time_intrinsics_tests = b.addRunArtifact(time_intrinsics_tests);

    const request_mod = b.createModule(.{
        .root_source_file = b.path("tests/request_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const request_tests = b.addTest(.{
        .root_module = request_mod,
    });
    const run_request_tests = b.addRunArtifact(request_tests);

    const alias_mod = b.createModule(.{
        .root_source_file = b.path("tests/alias_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const alias_tests = b.addTest(.{
        .root_module = alias_mod,
    });
    const run_alias_tests = b.addRunArtifact(alias_tests);

    const ta_mod = b.createModule(.{
        .root_source_file = b.path("tests/ta_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const ta_tests = b.addTest(.{
        .root_module = ta_mod,
    });
    const run_ta_tests = b.addRunArtifact(ta_tests);

    const ta2_mod = b.createModule(.{
        .root_source_file = b.path("tests/ta_test2.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const ta2_tests = b.addTest(.{
        .root_module = ta2_mod,
    });
    const run_ta2_tests = b.addRunArtifact(ta2_tests);

    const ta3_mod = b.createModule(.{
        .root_source_file = b.path("tests/ta_test3.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const ta3_tests = b.addTest(.{
        .root_module = ta3_mod,
    });
    const run_ta3_tests = b.addRunArtifact(ta3_tests);

    const ta4_mod = b.createModule(.{
        .root_source_file = b.path("tests/ta_test4.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const ta4_tests = b.addTest(.{
        .root_module = ta4_mod,
    });
    const run_ta4_tests = b.addRunArtifact(ta4_tests);

    const ta5_mod = b.createModule(.{
        .root_source_file = b.path("tests/ta_test5.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const ta5_tests = b.addTest(.{
        .root_module = ta5_mod,
    });
    const run_ta5_tests = b.addRunArtifact(ta5_tests);

    const strategy_mod = b.createModule(.{
        .root_source_file = b.path("tests/strategy_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const strategy_tests = b.addTest(.{
        .root_module = strategy_mod,
    });
    const run_strategy_tests = b.addRunArtifact(strategy_tests);

    const array_mod = b.createModule(.{
        .root_source_file = b.path("tests/array_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const array_tests = b.addTest(.{
        .root_module = array_mod,
    });
    const run_array_tests = b.addRunArtifact(array_tests);

    const map_mod = b.createModule(.{
        .root_source_file = b.path("tests/map_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const map_tests = b.addTest(.{
        .root_module = map_mod,
    });
    const run_map_tests = b.addRunArtifact(map_tests);

    const matrix_mod = b.createModule(.{
        .root_source_file = b.path("tests/matrix_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const matrix_tests = b.addTest(.{
        .root_module = matrix_mod,
    });
    const run_matrix_tests = b.addRunArtifact(matrix_tests);

    const drawings_mod = b.createModule(.{
        .root_source_file = b.path("tests/drawings_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const drawings_tests = b.addTest(.{
        .root_module = drawings_mod,
    });
    const run_drawings_tests = b.addRunArtifact(drawings_tests);

    const host_mod = b.createModule(.{
        .root_source_file = b.path("tests/host_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const host_tests = b.addTest(.{
        .root_module = host_mod,
    });
    const run_host_tests = b.addRunArtifact(host_tests);

    const declarations_mod = b.createModule(.{
        .root_source_file = b.path("tests/declarations_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const declarations_tests = b.addTest(.{
        .root_module = declarations_mod,
    });
    const run_declarations_tests = b.addRunArtifact(declarations_tests);

    const tail25_mod = b.createModule(.{
        .root_source_file = b.path("tests/tail25_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const tail25_tests = b.addTest(.{
        .root_module = tail25_mod,
    });
    const run_tail25_tests = b.addRunArtifact(tail25_tests);

    const enum_mod = b.createModule(.{
        .root_source_file = b.path("tests/enum_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const enum_tests = b.addTest(.{
        .root_module = enum_mod,
    });
    const run_enum_tests = b.addRunArtifact(enum_tests);

    const ir_language_mod = b.createModule(.{
        .root_source_file = b.path("tests/ir_language_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const ir_language_tests = b.addTest(.{
        .root_module = ir_language_mod,
    });
    const run_ir_language_tests = b.addRunArtifact(ir_language_tests);

    // Backend phase 1: pure request handler, WebSocket frame loop, and the
    // `pyne-backend` server executable. The engine module (`pyne`) is not a
    // dependency of the backend skeleton.
    //
    // Phase 2a: translate the vendored `sqlite3.h` once and compile the
    // amalgamation only into backend targets.
    const sqlite_c = b.addTranslateC(.{
        .root_source_file = b.path("backend/vendor/sqlite/sqlite3.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sqlite_c.addIncludePath(b.path("backend/vendor/sqlite"));
    const sqlite_c_mod = sqlite_c.createModule();

    const backend_ws_mod = b.createModule(.{
        .root_source_file = b.path("backend/ws.zig"),
        .target = target,
        .optimize = optimize,
    });

    const backend_ws_mod_test = b.createModule(.{
        .root_source_file = b.path("tests/backend_ws_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_ws", .module = backend_ws_mod },
        },
    });
    const backend_ws_tests = b.addTest(.{
        .root_module = backend_ws_mod_test,
    });
    const run_backend_ws_tests = b.addRunArtifact(backend_ws_tests);

    // Backend phase 2a: vendored SQLite + the thin DB wrapper. Backend
    // targets compile the amalgamation through this module; the engine module
    // (`pyne`) stays libc-free.
    const backend_db_mod = b.createModule(.{
        .root_source_file = b.path("backend/db.zig"),
        .target = target,
        .optimize = optimize,
    });
    addSqlite(backend_db_mod, b, sqlite_c_mod);

    const backend_db_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_db_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_db", .module = backend_db_mod },
        },
    });
    const backend_db_tests = b.addTest(.{
        .root_module = backend_db_test_mod,
    });
    const run_backend_db_tests = b.addRunArtifact(backend_db_tests);

    // Backend phase 2b: SQLite-backed API key store. It borrows `backend_db`
    // (and therefore the vendored amalgamation) instead of compiling its own
    // copy; libc is already required by SQLite and supplies getrandom/clock.
    // Cross-platform OS seam (entropy): `getrandom` / `arc4random_buf` /
    // `RtlGenRandom`. Imported by the key store and the run plane.
    const backend_osal_mod = b.createModule(.{
        .root_source_file = b.path("backend/osal.zig"),
        .target = target,
        .optimize = optimize,
    });

    const backend_key_store_mod = b.createModule(.{
        .root_source_file = b.path("backend/key_store.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_db", .module = backend_db_mod },
            .{ .name = "backend_osal", .module = backend_osal_mod },
        },
    });
    backend_key_store_mod.link_libc = true;

    // Backend phase 2d: pure sliding-window limiter and client-IP extraction.
    // No SQLite and no libc dependency; the clock is injected by the caller.
    const backend_rate_limit_mod = b.createModule(.{
        .root_source_file = b.path("backend/rate_limit.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Backend phase 3a-1: POST /run body validation. It borrows the engine's
    // `eval.Bar` shape for the inline-bar conversion; the engine stays
    // libc-free (the backend executable links libc for SQLite; run.zig reads
    // the monotonic clock and the OS CSPRNG through libc like app.zig and
    // key_store.zig).
    const backend_run_mod = b.createModule(.{
        .root_source_file = b.path("backend/run.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
            .{ .name = "backend_osal", .module = backend_osal_mod },
        },
    });
    backend_run_mod.link_libc = true;

    // Backend phase 3c: POST /compile/prewarm. Parse-path prewarm only (no
    // compiler tier); the monotonic clock comes through the same OS seam.
    const backend_prewarm_mod = b.createModule(.{
        .root_source_file = b.path("backend/prewarm.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
            .{ .name = "backend_osal", .module = backend_osal_mod },
        },
    });
    backend_prewarm_mod.link_libc = true;

    // Backend phase 3e: WS /ws/run — the JSON frame protocol over the
    // phase-1 ws transport, reusing the 3a run path.
    const backend_ws_run_mod = b.createModule(.{
        .root_source_file = b.path("backend/ws_run.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_ws", .module = backend_ws_mod },
            .{ .name = "backend_run", .module = backend_run_mod },
        },
    });

    const backend_key_store_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_key_store_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_key_store", .module = backend_key_store_mod },
            .{ .name = "backend_db", .module = backend_db_mod },
        },
    });
    backend_key_store_test_mod.link_libc = true;
    const backend_key_store_tests = b.addTest(.{
        .root_module = backend_key_store_test_mod,
    });
    const run_backend_key_store_tests = b.addRunArtifact(backend_key_store_tests);

    // Backend phase 2c: auth routes. `backend_auth` borrows the key store;
    // `backend_app` wires the three routes and therefore depends on both.
    const backend_auth_mod = b.createModule(.{
        .root_source_file = b.path("backend/auth.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_key_store", .module = backend_key_store_mod },
            .{ .name = "backend_osal", .module = backend_osal_mod },
        },
    });
    backend_auth_mod.link_libc = true;

    // Backend phase 3d: POST /optimize — the run_study port (search space,
    // samplers, walk-forward, strategy-stats scoring) over the 3a run path;
    // backend/optimize_rng.zig is the bit-exact CPython MT19937.
    const backend_optimize_rng_mod = b.createModule(.{
        .root_source_file = b.path("backend/optimize_rng.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{},
    });

    const backend_optimize_mod = b.createModule(.{
        .root_source_file = b.path("backend/optimize.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
            .{ .name = "backend_run", .module = backend_run_mod },
            .{ .name = "backend_osal", .module = backend_osal_mod },
            .{ .name = "backend_optimize_rng", .module = backend_optimize_rng_mod },
        },
    });
    backend_optimize_mod.link_libc = true;

    const backend_app_mod = b.createModule(.{
        .root_source_file = b.path("backend/app.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_auth", .module = backend_auth_mod },
            .{ .name = "backend_key_store", .module = backend_key_store_mod },
            .{ .name = "backend_osal", .module = backend_osal_mod },
            .{ .name = "backend_optimize", .module = backend_optimize_mod },
            .{ .name = "backend_prewarm", .module = backend_prewarm_mod },
            .{ .name = "backend_rate_limit", .module = backend_rate_limit_mod },
            .{ .name = "backend_run", .module = backend_run_mod },
        },
    });
    backend_app_mod.link_libc = true;

    const backend_main_mod = b.createModule(.{
        .root_source_file = b.path("backend/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "app", .module = backend_app_mod },
            .{ .name = "backend_db", .module = backend_db_mod },
            .{ .name = "backend_key_store", .module = backend_key_store_mod },
            .{ .name = "backend_rate_limit", .module = backend_rate_limit_mod },
            .{ .name = "backend_ws", .module = backend_ws_mod },
            .{ .name = "backend_ws_run", .module = backend_ws_run_mod },
        },
    });
    // SQLite (and libc) arrive transitively through `backend_db`; adding the
    // amalgamation here as well would link two copies.
    backend_main_mod.link_libc = true;
    const backend_exe = b.addExecutable(.{
        .name = "pyne-backend",
        .root_module = backend_main_mod,
    });
    const install_backend = b.addInstallArtifact(backend_exe, .{});
    const backend_step = b.step("backend", "Build the pyne-backend HTTP/WS server");
    backend_step.dependOn(&install_backend.step);
    b.getInstallStep().dependOn(&install_backend.step);

    const backend_http_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_http_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_app", .module = backend_app_mod },
        },
    });
    backend_http_mod.link_libc = true;
    const backend_http_tests = b.addTest(.{
        .root_module = backend_http_mod,
    });
    const run_backend_http_tests = b.addRunArtifact(backend_http_tests);

    const backend_auth_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_auth_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_app", .module = backend_app_mod },
            .{ .name = "backend_auth", .module = backend_auth_mod },
            .{ .name = "backend_key_store", .module = backend_key_store_mod },
            .{ .name = "backend_db", .module = backend_db_mod },
        },
    });
    backend_auth_test_mod.link_libc = true;
    const backend_auth_tests = b.addTest(.{
        .root_module = backend_auth_test_mod,
    });
    const run_backend_auth_tests = b.addRunArtifact(backend_auth_tests);

    // Backend phase 2d: limiter semantics, header precedence, and the
    // /auth/validate 429 path (including the before-body-parsing ordering).
    const backend_rate_limit_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_rate_limit_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_rate_limit", .module = backend_rate_limit_mod },
            .{ .name = "backend_app", .module = backend_app_mod },
            .{ .name = "backend_auth", .module = backend_auth_mod },
            .{ .name = "backend_key_store", .module = backend_key_store_mod },
            .{ .name = "backend_db", .module = backend_db_mod },
        },
    });
    backend_rate_limit_test_mod.link_libc = true;
    const backend_rate_limit_tests = b.addTest(.{
        .root_module = backend_rate_limit_test_mod,
    });
    const run_backend_rate_limit_tests = b.addRunArtifact(backend_rate_limit_tests);

    // Backend phase 3a-1: POST /run validation replay + direct parser tests.
    const backend_run_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_run_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_run", .module = backend_run_mod },
            .{ .name = "backend_app", .module = backend_app_mod },
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    backend_run_test_mod.link_libc = true;
    const backend_run_tests = b.addTest(.{
        .root_module = backend_run_test_mod,
    });
    const run_backend_run_tests = b.addRunArtifact(backend_run_tests);

    // Backend phase 3b: POST /run/batch replay + guard/normalization tests.
    const backend_run_batch_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_run_batch_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_app", .module = backend_app_mod },
            .{ .name = "backend_run", .module = backend_run_mod },
        },
    });
    backend_run_batch_test_mod.link_libc = true;
    const backend_run_batch_tests = b.addTest(.{
        .root_module = backend_run_batch_test_mod,
    });
    const run_backend_run_batch_tests = b.addRunArtifact(backend_run_batch_tests);

    // Backend OS seam tests: the entropy + clock invariants plus the
    // `backend/osal.zig` inline tests.
    const backend_osal_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_osal_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_osal", .module = backend_osal_mod },
        },
    });
    backend_osal_test_mod.link_libc = true;
    const backend_osal_tests = b.addTest(.{
        .root_module = backend_osal_test_mod,
    });
    const run_backend_osal_tests = b.addRunArtifact(backend_osal_tests);

    // Backend phase 3c: POST /compile/prewarm replay + unit tests.
    const backend_prewarm_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_prewarm_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_app", .module = backend_app_mod },
            .{ .name = "backend_prewarm", .module = backend_prewarm_mod },
        },
    });
    backend_prewarm_test_mod.link_libc = true;
    const backend_prewarm_tests = b.addTest(.{
        .root_module = backend_prewarm_test_mod,
    });
    const run_backend_prewarm_tests = b.addRunArtifact(backend_prewarm_tests);

    // Backend phase 3e: WS /ws/run frozen-transcript replay + unit tests.
    const backend_ws_run_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_ws_run_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_ws", .module = backend_ws_mod },
            .{ .name = "backend_ws_run", .module = backend_ws_run_mod },
            .{ .name = "backend_app", .module = backend_app_mod },
            .{ .name = "backend_run", .module = backend_run_mod },
        },
    });
    backend_ws_run_test_mod.link_libc = true;
    const backend_ws_run_tests = b.addTest(.{
        .root_module = backend_ws_run_test_mod,
    });
    const run_backend_ws_run_tests = b.addRunArtifact(backend_ws_run_tests);

    // Backend phase 3d: /optimize frozen-case replays, RNG pins, and the
    // error-code matrix.
    const backend_optimize_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_optimize_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend_app", .module = backend_app_mod },
            .{ .name = "backend_optimize", .module = backend_optimize_mod },
            .{ .name = "backend_optimize_rng", .module = backend_optimize_rng_mod },
            .{ .name = "backend_run", .module = backend_run_mod },
        },
    });
    backend_optimize_test_mod.link_libc = true;
    const backend_optimize_tests = b.addTest(.{
        .root_module = backend_optimize_test_mod,
    });
    const run_backend_optimize_tests = b.addRunArtifact(backend_optimize_tests);

    // Backend phase 3 closeout: the cooperative fuel/check budget and its
    // 504 mapping.
    const backend_run_budget_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/backend_run_budget_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
            .{ .name = "backend_app", .module = backend_app_mod },
            .{ .name = "backend_run", .module = backend_run_mod },
        },
    });
    backend_run_budget_test_mod.link_libc = true;
    const backend_run_budget_tests = b.addTest(.{
        .root_module = backend_run_budget_test_mod,
    });
    const run_backend_run_budget_tests = b.addRunArtifact(backend_run_budget_tests);

    // Corpus benchmark runner (mirrors the Rust `pyne-bench` surface).
    // `zig build bench` installs `zig-out/bin/pyne-bench`; pass `-Dcorpus=…`
    // and `-Dbars=…` to run it in the same step. The binary takes the full
    // `--corpus --bars --backend --warmup --repeat --json` flag set.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pyne", .module = pyne_mod },
        },
    });
    const bench_exe = b.addExecutable(.{
        .name = "pyne-bench",
        .root_module = bench_mod,
    });
    const bench_step = b.step("bench", "Build (and optionally run) the PYNE corpus benchmark");
    const install_bench = b.addInstallArtifact(bench_exe, .{});
    bench_step.dependOn(&install_bench.step);
    if (b.option([]const u8, "corpus", "Corpus directory for the bench step")) |corpus| {
        const bars = b.option([]const u8, "bars", "Bars JSON for the bench step") orelse
            @panic("-Dcorpus requires -Dbars=<file.json>");
        const run_bench = b.addRunArtifact(bench_exe);
        run_bench.addArg("--corpus");
        run_bench.addArg(corpus);
        run_bench.addArg("--bars");
        run_bench.addArg(bars);
        if (b.option([]const u8, "backend", "interpreter | ir")) |backend| {
            run_bench.addArg("--backend");
            run_bench.addArg(backend);
        }
        if (b.option(usize, "warmup", "Warmup runs")) |warmup| {
            run_bench.addArg("--warmup");
            run_bench.addArg(b.fmt("{d}", .{warmup}));
        }
        if (b.option(usize, "repeat", "Timed repeats")) |repeat| {
            run_bench.addArg("--repeat");
            run_bench.addArg(b.fmt("{d}", .{repeat}));
        }
        if (b.option([]const u8, "json", "JSON report path")) |json| {
            run_bench.addArg("--json");
            run_bench.addArg(json);
        }
        bench_step.dependOn(&run_bench.step);
    }

    const test_step = b.step("test", "Run unit and golden tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_integration_tests.step);
    test_step.dependOn(&run_golden_lexer_tests.step);
    test_step.dependOn(&run_golden_parser_tests.step);
    test_step.dependOn(&run_golden_unparse_tests.step);
    test_step.dependOn(&run_eval_skeleton_tests.step);
    test_step.dependOn(&run_builtin_golden_tests.step);
    test_step.dependOn(&run_time_intrinsics_tests.step);
    test_step.dependOn(&run_request_tests.step);
    test_step.dependOn(&run_alias_tests.step);
    test_step.dependOn(&run_ta_tests.step);
    test_step.dependOn(&run_ta2_tests.step);
    test_step.dependOn(&run_ta3_tests.step);
    test_step.dependOn(&run_ta4_tests.step);
    test_step.dependOn(&run_ta5_tests.step);
    test_step.dependOn(&run_strategy_tests.step);
    test_step.dependOn(&run_array_tests.step);
    test_step.dependOn(&run_map_tests.step);
    test_step.dependOn(&run_matrix_tests.step);
    test_step.dependOn(&run_drawings_tests.step);
    test_step.dependOn(&run_host_tests.step);
    test_step.dependOn(&run_declarations_tests.step);
    test_step.dependOn(&run_tail25_tests.step);
    test_step.dependOn(&run_enum_tests.step);
    test_step.dependOn(&run_ir_language_tests.step);
    test_step.dependOn(&run_backend_http_tests.step);
    test_step.dependOn(&run_backend_ws_tests.step);
    test_step.dependOn(&run_backend_db_tests.step);
    test_step.dependOn(&run_backend_key_store_tests.step);
    test_step.dependOn(&run_backend_auth_tests.step);
    test_step.dependOn(&run_backend_rate_limit_tests.step);
    test_step.dependOn(&run_backend_run_tests.step);
    test_step.dependOn(&run_backend_run_batch_tests.step);
    test_step.dependOn(&run_backend_optimize_tests.step);
    test_step.dependOn(&run_backend_run_budget_tests.step);
    test_step.dependOn(&run_backend_osal_tests.step);
    test_step.dependOn(&run_backend_prewarm_tests.step);
    test_step.dependOn(&run_backend_ws_run_tests.step);
    // Compile the server entry point on every `zig build test`; it is never
    // started by the test step.
    test_step.dependOn(&install_backend.step);
}
