// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Thin, safe wrapper over the vendored SQLite C API.
//!
//! The backend links the amalgamation in `backend/vendor/sqlite/` and this
//! module; the engine library (`pyne`) never imports it. SQL errors are
//! returned as Zig errors, never panics. Every failure records the SQLite
//! result code and message in `Db.lastError()` (or `Stmt.db.lastError()`),
//! so callers can log the underlying cause without parsing error names.
//!
//! Strings and blobs returned by `columnText`/`columnBlob` borrow SQLite's
//! storage and stay valid only until the next `step`, `finalize`, or column
//! conversion on the same statement. Copy them before that point.
//!
//! File-backed databases open in WAL mode with `synchronous=NORMAL`, matching
//! `pynescript/backend/middleware/key_store_sqlite.py`. `:memory:` databases
//! skip the WAL pragmas (they are a no-op there).

const std = @import("std");

/// Build-time translate-c module for the vendored `sqlite3.h` (see build.zig).
const c = @import("sqlite3");

/// `SQLITE_TRANSIENT`: SQLite copies bound text/blob immediately. The C API
/// compares the destructor value against the all-ones sentinel, but ARM
/// targets require aligned function pointers, so the bit pattern is
/// materialized by copying it into a typed slot instead of `@ptrFromInt`.
pub fn transientDestructor() c.sqlite3_destructor_type {
    var slot: c.sqlite3_destructor_type = null;
    const bits: usize = std.math.maxInt(usize);
    @memcpy(std.mem.asBytes(&slot), std.mem.asBytes(&bits));
    return slot;
}

pub const max_message_len = 512;

/// SQLite result code plus a truncated, NUL-free copy of its message.
pub const Diagnostic = struct {
    code: c_int = c.SQLITE_OK,
    message_buf: [max_message_len]u8 = std.mem.zeroes([max_message_len]u8),
    message_len: usize = 0,

    pub fn message(self: *const Diagnostic) []const u8 {
        return self.message_buf[0..self.message_len];
    }

    fn set(self: *Diagnostic, code: c_int, text: []const u8) void {
        self.code = code;
        const n = @min(text.len, max_message_len);
        @memcpy(self.message_buf[0..n], text[0..n]);
        self.message_len = n;
    }
};

/// Every SQLite failure surface. The precise SQLite code/message is in
/// `Db.lastError()`; these tags describe which wrapper operation failed.
pub const Error = error{
    OpenFailed,
    DatabaseClosed,
    ExecFailed,
    PrepareFailed,
    BindFailed,
    StepFailed,
    ColumnFailed,
    StatementFinalized,
    WalModeFailed,
    OutOfMemory,
};

pub const Db = struct {
    handle: ?*c.sqlite3 = null,
    diag: Diagnostic = .{},

    /// Open `path` (`":memory:"` or a filesystem path). File databases are
    /// switched to WAL + `synchronous=NORMAL`; failure to enter WAL is an
    /// error, not a silent fallback, so the compatibility gate stays honest.
    ///
    /// On open failure the returned error carries no diagnostic; use
    /// `openWithDiagnostic` when the caller needs the SQLite code/message.
    pub fn open(path: []const u8) Error!Db {
        var diag: Diagnostic = .{};
        return openWithDiagnostic(path, &diag);
    }

    /// `open`, but writes the SQLite code/message to `diag` on failure.
    pub fn openWithDiagnostic(path: []const u8, diag: *Diagnostic) Error!Db {
        diag.* = .{};

        const path_z = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch {
            diag.set(c.SQLITE_NOMEM, "out of memory allocating database path");
            return error.OutOfMemory;
        };
        defer std.heap.c_allocator.free(path_z);

        var handle: ?*c.sqlite3 = null;
        const flags: c_int = c.SQLITE_OPEN_READWRITE |
            c.SQLITE_OPEN_CREATE |
            c.SQLITE_OPEN_FULLMUTEX;
        const rc = c.sqlite3_open_v2(path_z.ptr, &handle, flags, null);
        if (rc != c.SQLITE_OK) {
            if (handle) |h| {
                diag.set(rc, std.mem.span(c.sqlite3_errmsg(h)));
                _ = c.sqlite3_close_v2(h);
            } else {
                diag.set(rc, "unable to allocate a SQLite handle");
            }
            return error.OpenFailed;
        }

        var db = Db{ .handle = handle };
        if (!std.mem.eql(u8, path, ":memory:")) {
            db.enableWal() catch |err| {
                diag.* = db.diag;
                db.close();
                return err;
            };
        }
        return db;
    }

    /// Idempotent. `sqlite3_close_v2` defers the close until every statement
    /// is finalized, so leaked statements cannot abort the process.
    pub fn close(self: *Db) void {
        if (self.handle) |h| {
            _ = c.sqlite3_close_v2(h);
            self.handle = null;
        }
    }

    pub fn deinit(self: *Db) void {
        self.close();
    }

    /// Last failure recorded by this connection (or one of its statements).
    pub fn lastError(self: *const Db) Diagnostic {
        return self.diag;
    }

    /// Execute one or more statements. Rows are consumed and discarded.
    pub fn exec(self: *Db, sql: []const u8) Error!void {
        const h = self.handle orelse return error.DatabaseClosed;
        if (sql.len == 0) return;

        var offset: usize = 0;
        while (offset < sql.len) {
            var stmt: ?*c.sqlite3_stmt = null;
            var tail: [*c]const u8 = null;
            const remaining = sql.len - offset;
            if (remaining > std.math.maxInt(c_int)) {
                return self.fail(error.ExecFailed, c.SQLITE_TOOBIG);
            }

            const rc = c.sqlite3_prepare_v2(
                h,
                sql.ptr + offset,
                @intCast(remaining),
                &stmt,
                &tail,
            );
            if (rc != c.SQLITE_OK) {
                self.setDiag(rc);
                return error.ExecFailed;
            }

            // `tail` points into `sql`; fall back to the end of the input if
            // SQLite ever hands back an out-of-range pointer.
            const base = @intFromPtr(sql.ptr);
            const tail_addr = @intFromPtr(tail);
            const consumed = if (tail_addr >= base and tail_addr <= base + sql.len)
                tail_addr - base
            else
                sql.len;

            if (stmt) |s| {
                defer _ = c.sqlite3_finalize(s);
                while (true) {
                    const step_rc = c.sqlite3_step(s);
                    if (step_rc == c.SQLITE_ROW) continue;
                    if (step_rc == c.SQLITE_DONE) break;
                    self.setDiag(step_rc);
                    return error.ExecFailed;
                }
            }

            // No progress means SQLite returned a statement that did not
            // advance the tail; stop instead of spinning.
            if (consumed <= offset) break;
            offset = consumed;
        }
    }

    /// Compile exactly one statement. Empty/comment-only SQL is an error.
    pub fn prepare(self: *Db, sql: []const u8) Error!Stmt {
        const h = self.handle orelse return error.DatabaseClosed;
        if (sql.len == 0 or sql.len > std.math.maxInt(c_int)) {
            return self.fail(error.PrepareFailed, c.SQLITE_ERROR);
        }

        var stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(h, sql.ptr, @intCast(sql.len), &stmt, null);
        if (rc != c.SQLITE_OK) {
            self.setDiag(rc);
            return error.PrepareFailed;
        }
        if (stmt == null) {
            self.diag.set(c.SQLITE_ERROR, "SQL contains no executable statement");
            return error.PrepareFailed;
        }
        return .{ .handle = stmt, .db = self };
    }

    fn enableWal(self: *Db) Error!void {
        try self.exec("PRAGMA journal_mode=WAL;");

        var stmt = try self.prepare("PRAGMA journal_mode;");
        defer stmt.finalize();
        if (!(try stmt.step())) {
            return self.failMessage(error.WalModeFailed, c.SQLITE_ERROR, "journal_mode returned no row");
        }
        const mode = (try stmt.columnText(0)) orelse {
            return self.failMessage(error.WalModeFailed, c.SQLITE_ERROR, "journal_mode returned NULL");
        };
        if (!std.ascii.eqlIgnoreCase(mode, "wal")) {
            return self.failMessage(error.WalModeFailed, c.SQLITE_ERROR, "journal_mode is not WAL");
        }

        try self.exec("PRAGMA synchronous=NORMAL;");
    }

    fn setDiag(self: *Db, code: c_int) void {
        if (self.handle) |h| {
            self.diag.set(code, std.mem.span(c.sqlite3_errmsg(h)));
        } else {
            self.diag.set(code, "database is closed");
        }
    }

    fn fail(self: *Db, err: Error, code: c_int) Error {
        self.setDiag(code);
        return err;
    }

    fn failMessage(self: *Db, err: Error, code: c_int, text: []const u8) Error {
        self.diag.set(code, text);
        return err;
    }
};

pub const Stmt = struct {
    handle: ?*c.sqlite3_stmt = null,
    db: *Db,

    /// Idempotent. Records a finalize failure in the owning `Db` diagnostic.
    pub fn finalize(self: *Stmt) void {
        if (self.handle) |h| {
            const rc = c.sqlite3_finalize(h);
            if (rc != c.SQLITE_OK) self.db.setDiag(rc);
            self.handle = null;
        }
    }

    pub fn deinit(self: *Stmt) void {
        self.finalize();
    }

    pub fn bindText(self: *Stmt, index: c_int, value: []const u8) Error!void {
        const h = self.handle orelse return error.StatementFinalized;
        if (value.len > std.math.maxInt(c_int)) {
            return self.db.fail(error.BindFailed, c.SQLITE_TOOBIG);
        }
        const rc = c.sqlite3_bind_text(h, index, value.ptr, @intCast(value.len), transientDestructor());
        if (rc != c.SQLITE_OK) return self.db.fail(error.BindFailed, rc);
    }

    pub fn bindInt(self: *Stmt, index: c_int, value: i64) Error!void {
        const h = self.handle orelse return error.StatementFinalized;
        const rc = c.sqlite3_bind_int64(h, index, value);
        if (rc != c.SQLITE_OK) return self.db.fail(error.BindFailed, rc);
    }

    pub fn bindDouble(self: *Stmt, index: c_int, value: f64) Error!void {
        const h = self.handle orelse return error.StatementFinalized;
        const rc = c.sqlite3_bind_double(h, index, value);
        if (rc != c.SQLITE_OK) return self.db.fail(error.BindFailed, rc);
    }

    pub fn bindBlob(self: *Stmt, index: c_int, value: []const u8) Error!void {
        const h = self.handle orelse return error.StatementFinalized;
        if (value.len > std.math.maxInt(c_int)) {
            return self.db.fail(error.BindFailed, c.SQLITE_TOOBIG);
        }
        const rc = c.sqlite3_bind_blob(h, index, value.ptr, @intCast(value.len), transientDestructor());
        if (rc != c.SQLITE_OK) return self.db.fail(error.BindFailed, rc);
    }

    pub fn bindNull(self: *Stmt, index: c_int) Error!void {
        const h = self.handle orelse return error.StatementFinalized;
        const rc = c.sqlite3_bind_null(h, index);
        if (rc != c.SQLITE_OK) return self.db.fail(error.BindFailed, rc);
    }

    /// Returns `true` when a row is available, `false` when the statement is
    /// done. SQL errors are returned, never panicked.
    pub fn step(self: *Stmt) Error!bool {
        const h = self.handle orelse return error.StatementFinalized;
        const rc = c.sqlite3_step(h);
        return switch (rc) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => {
                self.db.setDiag(rc);
                return error.StepFailed;
            },
        };
    }

    /// `null` for SQL NULL. The returned slice borrows SQLite storage.
    pub fn columnText(self: *Stmt, index: c_int) Error!?[]const u8 {
        const h = self.handle orelse return error.StatementFinalized;
        if (c.sqlite3_column_type(h, index) == c.SQLITE_NULL) return null;
        const ptr = c.sqlite3_column_text(h, index);
        if (ptr == null) {
            self.db.setDiag(c.SQLITE_NOMEM);
            return error.ColumnFailed;
        }
        const len: usize = @intCast(c.sqlite3_column_bytes(h, index));
        const bytes: [*]const u8 = @ptrCast(ptr);
        return bytes[0..len];
    }

    pub fn columnInt(self: *Stmt, index: c_int) Error!i64 {
        const h = self.handle orelse return error.StatementFinalized;
        return c.sqlite3_column_int64(h, index);
    }

    pub fn columnDouble(self: *Stmt, index: c_int) Error!f64 {
        const h = self.handle orelse return error.StatementFinalized;
        return c.sqlite3_column_double(h, index);
    }

    /// `null` for SQL NULL. The returned slice borrows SQLite storage.
    pub fn columnBlob(self: *Stmt, index: c_int) Error!?[]const u8 {
        const h = self.handle orelse return error.StatementFinalized;
        if (c.sqlite3_column_type(h, index) == c.SQLITE_NULL) return null;
        const len: usize = @intCast(c.sqlite3_column_bytes(h, index));
        if (len == 0) return &.{};
        const ptr = c.sqlite3_column_blob(h, index) orelse return error.ColumnFailed;
        const bytes: [*]const u8 = @ptrCast(ptr);
        return bytes[0..len];
    }

    /// Raw SQLite storage class (`SQLITE_INTEGER`, `SQLITE_TEXT`, ...).
    pub fn columnType(self: *Stmt, index: c_int) Error!c_int {
        const h = self.handle orelse return error.StatementFinalized;
        return c.sqlite3_column_type(h, index);
    }
};

/// Exactly the Python `SQLiteKeyStore._SCHEMA` plus the additive fingerprint
/// index created by `SQLiteKeyStore.__init__`:
/// `pynescript/backend/middleware/key_store_sqlite.py`.
pub fn initKeyStoreSchema(db: *Db) Error!void {
    try db.exec(
        \\CREATE TABLE IF NOT EXISTS api_keys (
        \\    key_hash TEXT PRIMARY KEY,
        \\    key_fingerprint TEXT,
        \\    key_id TEXT NOT NULL UNIQUE,
        \\    tier TEXT NOT NULL,
        \\    calls_used INTEGER NOT NULL DEFAULT 0,
        \\    calls_limit INTEGER NOT NULL DEFAULT 0,
        \\    created_at REAL NOT NULL,
        \\    last_used REAL NOT NULL DEFAULT 0
        \\);
        \\CREATE INDEX IF NOT EXISTS idx_api_keys_key_id ON api_keys(key_id);
        \\CREATE INDEX IF NOT EXISTS idx_api_keys_fingerprint ON api_keys(key_fingerprint);
    );
}
