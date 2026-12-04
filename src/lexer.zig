// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! pyne lexer — hand-written port of PYNE's Pine Script v6 lexer.
//!
//! Source of truth: `pynescript` ANTLR grammar
//! (`PinescriptLexer.g4` + `PinescriptLexerBase.py`). This implementation
//! deliberately mirrors the two-phase structure of the reference port
//! (pyne-rust `src/lexer/`), which mirrors the ANTLR-generated lexer:
//!
//!   Phase 1 (`Scanner`): raw longest-match scan, no indentation/channel logic.
//!   Phase 2 (`Lexer`):   the PinescriptLexerBase protocol — pending queue,
//!                        synthetic INDENT/DEDENT, NEWLINE join/hide rules,
//!                        hidden/comment channels.
//!
//! Coverage: comments (`//`, `/* */`, `#`, backtick runs), COLOR literals,
//! WS/INDENT/DEDENT protocol with block headers, line-joining newlines,
//! triple-quoted strings, single/double-quoted strings with line-wrap
//! re-writing, all NUMBER forms (radix integers, decimals, exponents,
//! underscores, imaginary suffix), Unicode identifiers (general categories
//! L*/Nd, Unicode 16.0.0 tables), SYNTHETIC INDENT/DEDENT/NEWLINE/EOF tokens,
//! and diagnostics for malformed input. Malformed input produces ERROR_TOKEN
//! diagnostics, never a panic.
//!
//! Positions and spans are in Unicode code points (ANTLR convention) for
//! columns, and byte offsets into the LF-normalized source for slicing.
//! Input is LF-normalized before lexing (\r\n and lone \r become \n).

const std = @import("std");
const unicode = @import("lexer_unicode.zig");

pub const Channel = enum(u8) {
    default = 0,
    hidden = 1,
    comment = 2,
};

pub const TokenKind = enum {
    INDENT,
    DEDENT,
    // Keywords (28)
    AND,
    AS,
    BREAK,
    BY,
    CONST,
    CONTINUE,
    ELSE,
    ENUM,
    EXPORT,
    FALSE,
    FOR,
    IF,
    IMPORT,
    IN,
    INPUT,
    METHOD,
    NOT,
    ONCE,
    OR,
    SERIES,
    SIMPLE,
    SWITCH,
    TO,
    TYPE,
    TRUE,
    VAR,
    VARIP,
    WHILE,
    // Punctuation and operators (33)
    LPAR,
    RPAR,
    LSQB,
    RSQB,
    LSHIFT,
    RSHIFT,
    LESSEQUAL,
    GREATEREQUAL,
    EQEQUAL,
    NOTEQUAL,
    LESS,
    GREATER,
    EQUAL,
    RARROW,
    DOT,
    COMMA,
    COLON,
    QUESTION,
    TILDE,
    AMP,
    PIPE,
    CARET,
    PLUS,
    MINUS,
    STAR,
    SLASH,
    PERCENT,
    PLUSEQUAL,
    MINEQUAL,
    STAREQUAL,
    SLASHEQUAL,
    PERCENTEQUAL,
    COLONEQUAL,
    // Common
    NAME,
    NUMBER,
    STRING,
    COLOR,
    NEWLINE,
    // Whitespace / comments / misc
    WS,
    COMMENT,
    UNICODE_NOISE,
    ERROR_TOKEN,
    // End of input
    EOF,

    /// The golden `type` string; exactly the grammar rule name.
    pub fn name(self: TokenKind) []const u8 {
        return @tagName(self);
    }
};

pub const Token = struct {
    kind: TokenKind,
    /// Source slice for real tokens; static literal for synthetic tokens
    /// (`<INDENT>`, `<DEDENT>`, `<NEWLINE>`, `<EOF>`, or an error message).
    text: []const u8,
    /// Byte offset of the token start in the (LF-normalized) source.
    start: usize,
    /// Byte offset one past the token end.
    end: usize,
    /// 1-based line.
    line: u32,
    /// 0-based column in Unicode code points (ANTLR convention).
    column: u32,
    channel: Channel,
};

pub const DiagnosticKind = enum { syntax, indentation };

pub const Diagnostic = struct {
    kind: DiagnosticKind,
    /// Owned by the result arena.
    message: []const u8,
    line: u32,
    column: u32,
};

pub const LexResult = struct {
    arena: std.heap.ArenaAllocator,
    /// All tokens in stream order, including hidden/comment channels and EOF.
    tokens: []const Token,
    diagnostics: []const Diagnostic,

    pub fn deinit(self: *LexResult) void {
        self.arena.deinit();
    }
};

const RawToken = struct {
    kind: TokenKind,
    /// Byte offset of token start in the normalized source.
    start: usize,
    /// Byte offset one past the token end.
    end: usize,
    line: u32,
    col: u32,
    channel: Channel,
};

const TAB_WIDTH: u32 = 4;
const INDENT_WIDTH: u32 = 4;

fn indentLen(text: []const u8) u32 {
    var len: u32 = 0;
    for (text) |c| {
        switch (c) {
            ' ' => len += 1,
            '\t' => len += TAB_WIDTH,
            0x0c => len = 0,
            else => {},
        }
    }
    return len;
}

fn isOp(kind: TokenKind) bool {
    return switch (kind) {
        .AND, .COLON, .COLONEQUAL, .COMMA, .EQEQUAL, .EQUAL, .GREATER, .GREATEREQUAL, .LESS, .LESSEQUAL, .MINEQUAL, .MINUS, .NOT, .NOTEQUAL, .OR, .PERCENT, .PERCENTEQUAL, .PLUS, .PLUSEQUAL, .QUESTION, .SLASH, .SLASHEQUAL, .STAR, .STAREQUAL, .AMP, .PIPE, .CARET, .LSHIFT, .RSHIFT, .TILDE => true,
        else => false,
    };
}

fn isLineJoin(kind: TokenKind) bool {
    return switch (kind) {
        .DOT, .LPAR, .LSQB, .TO, .BY, .IN => true,
        else => isOp(kind),
    };
}

fn isBlockHeader(kind: TokenKind) bool {
    return switch (kind) {
        .IF, .FOR, .WHILE, .ONCE, .ELSE => true,
        else => false,
    };
}

fn keyword(text: []const u8) ?TokenKind {
    const map = std.StaticStringMap(TokenKind).initComptime(.{
        .{ "and", .AND },       .{ "as", .AS },         .{ "break", .BREAK },
        .{ "by", .BY },         .{ "const", .CONST },   .{ "continue", .CONTINUE },
        .{ "else", .ELSE },     .{ "enum", .ENUM },     .{ "export", .EXPORT },
        .{ "false", .FALSE },   .{ "for", .FOR },       .{ "if", .IF },
        .{ "import", .IMPORT }, .{ "in", .IN },         .{ "input", .INPUT },
        .{ "method", .METHOD }, .{ "not", .NOT },       .{ "once", .ONCE },
        .{ "or", .OR },         .{ "series", .SERIES }, .{ "simple", .SIMPLE },
        .{ "switch", .SWITCH }, .{ "to", .TO },         .{ "type", .TYPE },
        .{ "true", .TRUE },     .{ "var", .VAR },       .{ "varip", .VARIP },
        .{ "while", .WHILE },
    });
    return map.get(text);
}

fn isAsciiDigit(c: u21) bool {
    return c >= '0' and c <= '9';
}

fn isAsciiHexDigit(c: u21) bool {
    return isAsciiDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn isAsciiBinDigit(c: u21) bool {
    return c == '0' or c == '1';
}

fn isAsciiOctDigit(c: u21) bool {
    return c >= '0' and c <= '7';
}

/// Common paste noise (arrows, bullets, curly quotes) — hidden channel.
/// Mirrors the UNICODE_NOISE rule in PinescriptLexer.g4.
fn isNoise(c: u21) bool {
    return (c >= 0x2190 and c <= 0x2193) or
        (c >= 0x21D0 and c <= 0x21D3) or
        c == 0x2022 or
        c == 0x00B7 or
        (c >= 0x2013 and c <= 0x2014) or
        (c >= 0x2018 and c <= 0x2019) or
        (c >= 0x201C and c <= 0x201D);
}

/// Whitespace as Python's `re` `\s` treats it for the purpose of the
/// wrapped-string newline stripping (LF-normalized source: CR never appears).
/// ASCII whitespace only; Unicode spaces inside wrapped strings are left
/// alone (documented divergence from Python's \s, irrelevant to the corpus).
fn isWrapSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

/// Decoded view of the LF-normalized source. `offsets[i]` is the byte offset
/// of code point `i`; `offsets[len] == src.len` (sentinel).
const DecodedSource = struct {
    src: []const u8,
    cps: []u21,
    offsets: []usize,
};

fn decodeSource(arena: std.mem.Allocator, src: []const u8) !DecodedSource {
    var cps = std.ArrayList(u21).empty;
    var offsets = std.ArrayList(usize).empty;
    var i: usize = 0;
    while (i < src.len) {
        const b = src[i];
        var cp: u21 = 0xFFFD;
        var len: usize = 1;
        if (std.unicode.utf8ByteSequenceLength(b)) |seq_len| {
            if (i + @as(usize, seq_len) <= src.len) {
                if (std.unicode.utf8Decode(src[i..][0..seq_len])) |decoded| {
                    cp = decoded;
                    len = seq_len;
                } else |_| {}
            }
        } else |_| {}
        try offsets.append(arena, i);
        try cps.append(arena, cp);
        i += len;
    }
    try offsets.append(arena, src.len);
    return .{
        .src = src,
        .cps = try cps.toOwnedSlice(arena),
        .offsets = try offsets.toOwnedSlice(arena),
    };
}

/// Phase 1: raw longest-match scanner. Never fails; anything unmatchable
/// becomes a one-code-point ERROR_TOKEN (like the grammar's catch-all).
const Scanner = struct {
    src: []const u8,
    cps: []const u21,
    offsets: []const usize,
    pos: usize = 0,
    line: u32 = 1,
    col: u32 = 0, // code points

    fn atEnd(self: *const Scanner) bool {
        return self.pos >= self.cps.len;
    }

    fn peek(self: *const Scanner) ?u21 {
        if (self.pos >= self.cps.len) return null;
        return self.cps[self.pos];
    }

    fn peekAt(self: *const Scanner, rel: usize) ?u21 {
        const i = self.pos + rel;
        if (i >= self.cps.len) return null;
        return self.cps[i];
    }

    fn tokenText(self: *const Scanner, from_cp: usize) []const u8 {
        return self.src[self.offsets[from_cp]..self.offsets[self.pos]];
    }

    fn advance(self: *Scanner) void {
        const c = self.cps[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.col = 0;
        } else {
            self.col += 1;
        }
    }

    fn advanceN(self: *Scanner, n: usize) void {
        var k: usize = 0;
        while (k < n and !self.atEnd()) : (k += 1) self.advance();
    }

    fn consumeTo(self: *Scanner, cp_index: usize) void {
        while (self.pos < cp_index) self.advance();
    }

    fn consumeToEol(self: *Scanner) void {
        while (self.peek()) |c| {
            if (c == '\n') return;
            self.advance();
        }
    }

    fn matchesBytes(self: *const Scanner, literal: []const u8) bool {
        const start_byte = self.offsets[self.pos];
        return std.mem.startsWith(u8, self.src[start_byte..], literal);
    }

    fn hexRunFrom(self: *const Scanner, from_cp: usize) usize {
        var n: usize = 0;
        while (from_cp + n < self.cps.len) : (n += 1) {
            if (!isAsciiHexDigit(self.cps[from_cp + n])) break;
        }
        return n;
    }

    fn raw(self: *const Scanner, kind: TokenKind, channel: Channel, start_cp: usize, start_line: u32, start_col: u32) RawToken {
        return .{
            .kind = kind,
            .start = self.offsets[start_cp],
            .end = self.offsets[self.pos],
            .line = start_line,
            .col = start_col,
            .channel = channel,
        };
    }

    fn scanDigitPart(cps: []const u21, start: usize, comptime isDigit: fn (u21) bool) usize {
        // Caller guarantees cps[start] matches isDigit.
        var i = start + 1;
        while (i < cps.len) {
            const c = cps[i];
            if (isDigit(c)) {
                i += 1;
                continue;
            }
            if (c == '_' and i + 1 < cps.len and isDigit(cps[i + 1])) {
                i += 2;
                continue;
            }
            break;
        }
        return i;
    }

    /// End code-point index (exclusive) of the number starting at `self.pos`.
    /// Caller guarantees the dispatch condition (starts with a digit, or
    /// '.' followed by a digit). Mirrors NUMBER_LITERAL in PinescriptLexer.g4,
    /// including ANTLR's longest-match and backtracking behavior.
    fn numberEnd(self: *const Scanner) usize {
        const cps = self.cps;
        const n = cps.len;
        const istart = self.pos;

        // Radix integers: 0x / 0b / 0o (no imaginary suffix; grammar excludes it).
        if (cps[istart] == '0') {
            var radix: ?*const fn (u21) bool = null;
            if (istart + 1 < n) {
                switch (cps[istart + 1]) {
                    'x', 'X' => radix = isAsciiHexDigit,
                    'b', 'B' => radix = isAsciiBinDigit,
                    'o', 'O' => radix = isAsciiOctDigit,
                    else => radix = null,
                }
            }
            if (radix) |isDigit| {
                var j = istart + 2;
                var seen = false;
                while (j < n) {
                    const c = cps[j];
                    if (isDigit(c)) {
                        j += 1;
                        seen = true;
                        continue;
                    }
                    if (c == '_' and j + 1 < n and isDigit(cps[j + 1])) {
                        j += 2;
                        seen = true;
                        continue;
                    }
                    break;
                }
                if (seen) return j;
                // `0x` with no digits is really DEC_INTEGER `0` + NAME, below.
            }
        }

        var i = istart;
        if (cps[i] == '.') {
            // leading FRACTION: `.` DIGIT_PART
            i += 1;
            i = Scanner.scanDigitPart(cps, i, isAsciiDigit);
        } else {
            i = Scanner.scanDigitPart(cps, i, isAsciiDigit);
            if (i < n and cps[i] == '.') {
                if (i + 1 < n and isAsciiDigit(cps[i + 1])) {
                    i += 1;
                    i = Scanner.scanDigitPart(cps, i, isAsciiDigit);
                } else {
                    i += 1; // trailing-dot POINT_FLOAT, e.g. `2.`
                }
            }
        }
        // Optional exponent with ANTLR's backtracking rule (`1e` leaves `e` for NAME).
        if (i < n and (cps[i] == 'e' or cps[i] == 'E')) {
            var j = i + 1;
            if (j < n and (cps[j] == '+' or cps[j] == '-')) j += 1;
            if (j < n and isAsciiDigit(cps[j])) {
                i = Scanner.scanDigitPart(cps, j, isAsciiDigit);
            }
        }
        // Optional imaginary suffix.
        if (i < n and (cps[i] == 'j' or cps[i] == 'J')) i += 1;
        return i;
    }

    /// End code-point index (exclusive) for the string starting at `self.pos`,
    /// or null if unterminated. Triple-quoted strings may span lines and may
    /// contain single/double quotes; an unterminated triple falls back to
    /// single-quote matching (ANTLR longest-match at the fallback position).
    fn stringEnd(self: *const Scanner) ?usize {
        const q = self.cps[self.pos];
        const triple = self.peekAt(1) == q and self.peekAt(2) == q;
        if (triple) {
            if (self.tripleEnd(q)) |end| return end;
            return self.singleEnd(q);
        }
        return self.singleEnd(q);
    }

    fn singleEnd(self: *const Scanner, q: u21) ?usize {
        var i = self.pos + 1;
        while (i < self.cps.len) {
            const c = self.cps[i];
            if (c == '\\') {
                i += 2;
                continue;
            }
            if (c == q) return i + 1;
            i += 1;
        }
        return null;
    }

    fn tripleEnd(self: *const Scanner, q: u21) ?usize {
        var i = self.pos + 3;
        while (i < self.cps.len) {
            const c = self.cps[i];
            if (c == '\\') {
                i += 2;
                continue;
            }
            if (c == q and i + 2 < self.cps.len and self.cps[i + 1] == q and self.cps[i + 2] == q) {
                return i + 3;
            }
            i += 1;
        }
        return null;
    }

    fn nextRaw(self: *Scanner) RawToken {
        const start_cp = self.pos;
        const start_line = self.line;
        const start_col = self.col;

        const c = self.peek() orelse {
            return .{
                .kind = .EOF,
                .start = self.offsets[self.cps.len],
                .end = self.offsets[self.cps.len],
                .line = start_line,
                .col = start_col,
                .channel = .default,
            };
        };

        // Newline (input is LF-normalized; \r never reaches us).
        if (c == '\n') {
            self.advance();
            return self.raw(.NEWLINE, .default, start_cp, start_line, start_col);
        }

        // Whitespace: [ \t\f]+ (hidden)
        if (c == ' ' or c == '\t' or c == 0x0c) {
            while (self.peek()) |w| {
                if (!(w == ' ' or w == '\t' or w == 0x0c)) break;
                self.advance();
            }
            return self.raw(.WS, .hidden, start_cp, start_line, start_col);
        }

        // Comments and slashes
        if (c == '/') {
            if (self.matchesBytes("//")) {
                self.consumeToEol();
                return self.raw(.COMMENT, .comment, start_cp, start_line, start_col);
            }
            if (self.matchesBytes("/*")) {
                // Find the closing delimiter (non-greedy, may span lines).
                var close_cp: ?usize = null;
                var i = self.pos + 2;
                while (i + 1 < self.cps.len) : (i += 1) {
                    if (self.cps[i] == '*' and self.cps[i + 1] == '/') {
                        close_cp = i;
                        break;
                    }
                }
                if (close_cp) |cc| {
                    self.consumeTo(cc + 2);
                    return self.raw(.COMMENT, .comment, start_cp, start_line, start_col);
                }
                // No closing `*/`: the block-comment alternative fails and
                // the lexer falls back to SLASH (verified against PYNE).
                self.advance();
                return self.raw(.SLASH, .default, start_cp, start_line, start_col);
            }
            if (self.matchesBytes("/=")) {
                self.advanceN(2);
                return self.raw(.SLASHEQUAL, .default, start_cp, start_line, start_col);
            }
            self.advance();
            return self.raw(.SLASH, .default, start_cp, start_line, start_col);
        }

        // Numbers before names (`0x..` shares no prefix with identifiers).
        if (isAsciiDigit(c) or
            (c == '.' and self.peekAt(1) != null and isAsciiDigit(self.peekAt(1).?)))
        {
            const end = self.numberEnd();
            self.consumeTo(end);
            return self.raw(.NUMBER, .default, start_cp, start_line, start_col);
        }

        // Names and keywords (Unicode).
        if (unicode.isIdStart(c)) {
            var end = self.pos + 1;
            while (end < self.cps.len and unicode.isIdContinue(self.cps[end])) end += 1;
            const text = self.src[self.offsets[self.pos]..self.offsets[end]];
            const kind = keyword(text) orelse .NAME;
            self.consumeTo(end);
            return self.raw(kind, .default, start_cp, start_line, start_col);
        }

        // Hash: COLOR, hash comment, or error.
        if (c == '#') {
            const hex_run = self.hexRunFrom(self.pos + 1);
            if (hex_run >= 6) {
                const take: usize = if (hex_run >= 8) 8 else 6;
                self.advanceN(1 + take);
                return self.raw(.COLOR, .default, start_cp, start_line, start_col);
            }
            if (self.peekAt(1)) |n1| {
                const is_ws = n1 == ' ' or n1 == '\t' or n1 == 0x0c;
                const is_non_hex_non_cr = !isAsciiHexDigit(n1) and n1 != '\r';
                if ((is_ws or is_non_hex_non_cr) and n1 != '\n') {
                    // HASH_COMMENT -> COMMENT channel
                    self.consumeToEol();
                    return self.raw(.COMMENT, .comment, start_cp, start_line, start_col);
                }
            }
            self.advance();
            return self.raw(.ERROR_TOKEN, .default, start_cp, start_line, start_col);
        }

        // Backtick runs -> COMMENT channel (IGNORE marker per the grammar).
        if (c == '`') {
            while (self.peek()) |p| {
                if (p != '`') break;
                self.advance();
            }
            return self.raw(.COMMENT, .comment, start_cp, start_line, start_col);
        }

        // Strings (single, double, triple-quoted)
        if (c == '\'' or c == '"') {
            if (self.stringEnd()) |end| {
                self.consumeTo(end);
                return self.raw(.STRING, .default, start_cp, start_line, start_col);
            }
            // Unterminated: ERROR_TOKEN for the opening quote only,
            // matching ANTLR's catch-all fallback.
            self.advance();
            return self.raw(.ERROR_TOKEN, .default, start_cp, start_line, start_col);
        }

        // Two-character operators (maximal munch)
        const two = [_]struct { s: []const u8, kind: TokenKind }{
            .{ .s = "<<", .kind = .LSHIFT },       .{ .s = ">>", .kind = .RSHIFT },
            .{ .s = "<=", .kind = .LESSEQUAL },    .{ .s = ">=", .kind = .GREATEREQUAL },
            .{ .s = "==", .kind = .EQEQUAL },      .{ .s = "!=", .kind = .NOTEQUAL },
            .{ .s = "+=", .kind = .PLUSEQUAL },    .{ .s = "-=", .kind = .MINEQUAL },
            .{ .s = "*=", .kind = .STAREQUAL },    .{ .s = "/=", .kind = .SLASHEQUAL },
            .{ .s = "%=", .kind = .PERCENTEQUAL }, .{ .s = ":=", .kind = .COLONEQUAL },
            .{ .s = "=>", .kind = .RARROW },
        };
        for (two) |entry| {
            if (self.matchesBytes(entry.s)) {
                self.advanceN(2);
                return self.raw(entry.kind, .default, start_cp, start_line, start_col);
            }
        }

        // Single-character tokens
        const single: ?TokenKind = switch (c) {
            '(' => .LPAR,
            ')' => .RPAR,
            '[' => .LSQB,
            ']' => .RSQB,
            '<' => .LESS,
            '>' => .GREATER,
            '=' => .EQUAL,
            '.' => .DOT,
            ',' => .COMMA,
            ':' => .COLON,
            '?' => .QUESTION,
            '~' => .TILDE,
            '&' => .AMP,
            '|' => .PIPE,
            '^' => .CARET,
            '+' => .PLUS,
            '-' => .MINUS,
            '*' => .STAR,
            '%' => .PERCENT,
            else => null,
        };
        if (single) |kind| {
            self.advance();
            return self.raw(kind, .default, start_cp, start_line, start_col);
        }

        // Unicode noise (hidden)
        if (isNoise(c)) {
            self.advance();
            return self.raw(.UNICODE_NOISE, .hidden, start_cp, start_line, start_col);
        }

        // Catch-all, like the grammar's `ERROR_TOKEN: .`
        self.advance();
        return self.raw(.ERROR_TOKEN, .default, start_cp, start_line, start_col);
    }
};

const Lexer = struct {
    scanner: Scanner,
    src: []const u8,
    arena: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),

    pending: std.ArrayList(Token),
    cursor: usize = 0, // index into pending: next token to deliver
    current: ?RawToken = null,
    following: ?RawToken = null,
    last_token_any: ?TokenKind = null,
    last_default_token: ?TokenKind = null,
    last_pushed: ?Token = null,
    block_header_open: bool = false,
    num_opens: u32 = 0,
    num_sq_brackets: u32 = 0,
    indent_stack: std.ArrayList(u32),
    eof_token: ?Token = null,
    input_started: bool = false,

    fn textOf(self: *const Lexer, raw: RawToken) []const u8 {
        return self.src[raw.start..raw.end];
    }

    fn rawToken(self: *const Lexer, raw: RawToken) Token {
        return .{
            .kind = raw.kind,
            .text = self.textOf(raw),
            .start = raw.start,
            .end = raw.end,
            .line = raw.line,
            .column = raw.col,
            .channel = raw.channel,
        };
    }

    fn pushPending(self: *Lexer, tok: Token) void {
        self.last_token_any = tok.kind;
        if (tok.channel == .default) {
            self.last_default_token = tok.kind;
            if (isBlockHeader(tok.kind)) self.block_header_open = true;
        }
        self.last_pushed = tok;
        self.pending.append(self.arena, tok) catch @panic("oom");
    }

    fn pushRaw(self: *Lexer, raw: RawToken) void {
        self.pushPending(self.rawToken(raw));
    }

    fn pushRawAs(self: *Lexer, raw: RawToken, channel: Channel) void {
        var tok = self.rawToken(raw);
        tok.channel = channel;
        self.pushPending(tok);
    }

    fn diag(self: *Lexer, kind: DiagnosticKind, message: []const u8, line: u32, column: u32) void {
        self.diagnostics.append(self.arena, .{ .kind = kind, .message = message, .line = line, .column = column }) catch @panic("oom");
    }

    fn diagFmt(self: *Lexer, kind: DiagnosticKind, comptime fmt: []const u8, args: anytype, line: u32, column: u32) void {
        const msg = std.fmt.allocPrint(self.arena, fmt, args) catch @panic("oom");
        self.diagnostics.append(self.arena, .{ .kind = kind, .message = msg, .line = line, .column = column }) catch @panic("oom");
    }

    fn setNextInternal(self: *Lexer) void {
        self.current = self.following;
        if (self.current == null) {
            self.current = self.scanner.nextRaw();
        }
        const cur = self.current.?;
        if (cur.kind == .EOF) {
            self.following = cur;
        } else {
            self.following = self.scanner.nextRaw();
        }
    }

    fn makeEof(self: *Lexer, line: u32, col: u32) Token {
        if (self.eof_token) |t| return t;
        const tok = Token{
            .kind = .EOF,
            .text = "<EOF>",
            .start = self.src.len,
            .end = self.src.len,
            .line = line,
            .column = col,
            .channel = .default,
        };
        self.eof_token = tok;
        return tok;
    }

    fn checkFill(self: *Lexer) void {
        if (self.last_token_any == .EOF) return; // nextToken falls back to the cached EOF
        self.setNextInternal();
        if (!self.input_started) self.handleStartOfInput();
        const cur = self.current orelse return;
        switch (cur.kind) {
            .LPAR => {
                self.num_opens +|= 1;
                self.pushRaw(cur);
            },
            .LSQB => {
                self.num_sq_brackets +|= 1;
                self.pushRaw(cur);
            },
            .RPAR => {
                self.num_opens -|= 1;
                self.pushRaw(cur);
            },
            .RSQB => {
                self.num_sq_brackets -|= 1;
                self.pushRaw(cur);
            },
            .NEWLINE => self.handleNewline(cur),
            .STRING => self.handleString(cur),
            .ERROR_TOKEN => {
                // Diagnostics mirror PinescriptLexerBase:
                // "token recognition error at: '<text>'"
                self.diagFmt(.syntax, "token recognition error at: '{s}'", .{self.textOf(cur)}, cur.line, cur.col);
                self.pushRaw(cur);
            },
            .EOF => self.handleEof(cur),
            else => self.pushRaw(cur),
        }
    }

    /// Mirror of PinescriptLexerBase._handleStartOfInputIfNecessary.
    fn handleStartOfInput(self: *Lexer) void {
        self.input_started = true;
        self.indent_stack.append(self.arena, 0) catch @panic("oom");
        while (true) {
            const cur = self.current orelse return;
            if (cur.kind == .EOF) return;
            if (cur.channel == .default) {
                if (cur.kind == .NEWLINE) {
                    self.pushRawAs(cur, .hidden);
                    self.setNextInternal();
                    continue;
                }
                if (self.last_pushed) |prev| {
                    if (prev.kind == .WS and indentLen(prev.text) != 0) {
                        self.diag(.indentation, "first statement indented", cur.line, cur.col);
                        const tok = synthetic(.INDENT, "first statement indented", cur, .default);
                        self.pushPending(tok);
                    }
                }
                return;
            }
            self.pushRaw(cur);
            self.setNextInternal();
        }
    }

    /// Mirror of PinescriptLexerBase._handle_NEWLINE_token.
    fn handleNewline(self: *Lexer, nl: RawToken) void {
        // 1. Joined line: inside brackets, or after an operator / continuation token.
        if (self.num_opens > 0 or self.num_sq_brackets > 0 or
            (if (self.last_default_token) |k| isOp(k) or k == .TO or k == .BY or k == .IN else false))
        {
            self.pushRawAs(nl, .hidden);
            return;
        }

        // 2. Look across a single WS token if present.
        var ws: ?RawToken = null;
        var f_kind: TokenKind = if (self.following) |f| f.kind else .EOF;
        if (f_kind == .WS) {
            const w = self.following.?;
            self.setNextInternal();
            f_kind = if (self.following) |f| f.kind else .EOF;
            ws = w;
        }
        const f_tok = self.following;

        // 3. Blank line or comment line: the newline is hidden.
        if (f_kind == .NEWLINE or f_kind == .COMMENT) {
            self.pushRawAs(nl, .hidden);
            if (ws) |w| self.pushRaw(w);
            return;
        }

        if (ws) |w| {
            const base = f_tok orelse w;
            const ws_text = self.textOf(w);
            const indent: u32 = if (f_kind == .EOF) 0 else indentLen(ws_text);
            if (indent % INDENT_WIDTH == 0) {
                // 4a. Legal block indentation.
                self.block_header_open = false;
                self.pushRaw(nl);
                self.pushRaw(w);
                self.insertIndentOrDedent(indent, base);
            } else if (self.block_header_open and !isLineJoin(f_kind)) {
                // 4b. Misaligned body of a block header.
                self.diag(.indentation, "indentation is not a multiple of 4", base.line, base.col);
                const tok = synthetic(.ERROR_TOKEN, "indentation is not a multiple of 4", base, .default);
                self.pushPending(tok);
            } else {
                // 4c. Wrapped continuation line at a non-multiple-of-4 indent.
                self.pushRawAs(nl, .hidden);
                self.pushRaw(w);
            }
            return;
        }

        // 5. No WS: the next line starts at column 0.
        self.block_header_open = false;
        self.pushRaw(nl);
        const base = f_tok orelse std.mem.zeroes(RawToken);
        self.insertIndentOrDedent(0, base);
    }

    fn insertIndentOrDedent(self: *Lexer, indent: u32, base: RawToken) void {
        if (self.indent_stack.items.len == 0) {
            self.indent_stack.append(self.arena, 0) catch @panic("oom");
        }
        var prev = self.indent_stack.items[self.indent_stack.items.len - 1];
        if (indent > prev) {
            const tok = synthetic(.INDENT, "<INDENT>", base, .default);
            self.pushPending(tok);
            self.indent_stack.append(self.arena, indent) catch @panic("oom");
            return;
        }
        while (indent < self.indent_stack.items[self.indent_stack.items.len - 1]) {
            _ = self.indent_stack.pop();
            if (self.indent_stack.items.len == 0) {
                self.indent_stack.append(self.arena, 0) catch @panic("oom");
            }
            prev = self.indent_stack.items[self.indent_stack.items.len - 1];
            if (indent <= prev) {
                const tok = synthetic(.DEDENT, "<DEDENT>", base, .default);
                self.pushPending(tok);
            } else {
                self.diag(.indentation, "inconsistent dedent", base.line, base.col);
                const tok = synthetic(.ERROR_TOKEN, "inconsistent dedent", base, .default);
                self.pushPending(tok);
            }
        }
    }

    /// Mirror of PinescriptLexerBase._handle_STRING_token.
    fn handleString(self: *Lexer, cur: RawToken) void {
        const text = self.textOf(cur);
        // Triple-quoted: keep newlines and indentation verbatim.
        if (std.mem.startsWith(u8, text, "\"\"\"") or std.mem.startsWith(u8, text, "'''")) {
            self.pushRaw(cur);
            return;
        }
        // Fast path: ordinary single-line strings need no rewrite.
        if (std.mem.indexOfScalar(u8, text, '\n') == null and std.mem.indexOfScalar(u8, text, '\r') == null) {
            self.pushRaw(cur);
            return;
        }
        // 1) collapse runs of newlines into one
        var t1 = std.ArrayList(u8).empty;
        var prev_nl = false;
        for (text) |c| {
            if (c == '\n') {
                if (!prev_nl) t1.append(self.arena, '\n') catch @panic("oom");
                prev_nl = true;
            } else {
                t1.append(self.arena, c) catch @panic("oom");
                prev_nl = false;
            }
        }
        // 2) strip a newline together with the whitespace run after it
        var t2 = std.ArrayList(u8).empty;
        var i: usize = 0;
        const t1s = t1.items;
        while (i < t1s.len) {
            const c = t1s[i];
            if (c == '\n' and i + 1 < t1s.len and isWrapSpace(t1s[i + 1])) {
                i += 1;
                while (i < t1s.len and isWrapSpace(t1s[i])) i += 1;
                continue;
            }
            t2.append(self.arena, c) catch @panic("oom");
            i += 1;
        }
        if (std.mem.eql(u8, t2.items, text)) {
            self.pushRaw(cur);
            return;
        }
        // Visible token with the rewritten text…
        var visible = self.rawToken(cur);
        visible.text = t2.items;
        self.pushPending(visible);
        // …followed by the original, hidden.
        self.pushRawAs(cur, .hidden);
    }

    fn handleEof(self: *Lexer, eof: RawToken) void {
        if (self.last_default_token) |last| {
            if (last != .NEWLINE and last != .DEDENT) {
                const tok = synthetic(.NEWLINE, "<NEWLINE>", eof, .default);
                self.pushPending(tok);
            }
            self.insertIndentOrDedent(0, eof);
        }
        const tok = self.makeEof(eof.line, eof.col);
        self.pushPending(tok);
    }

    fn nextToken(self: *Lexer) Token {
        while (self.cursor >= self.pending.items.len) {
            if (self.last_token_any == .EOF) {
                // Stream already terminated; keep handing out the cached EOF.
                return self.makeEof(
                    self.eof_token.?.line,
                    self.eof_token.?.column,
                );
            }
            self.checkFill();
        }
        const tok = self.pending.items[self.cursor];
        self.cursor += 1;
        return tok;
    }
};

/// Synthetic tokens (INDENT/DEDENT/NEWLINE/EOF/indent errors) are zero-width
/// at the base token's position; channel is almost always default.
fn synthetic(kind: TokenKind, text: []const u8, base: RawToken, channel: Channel) Token {
    return .{
        .kind = kind,
        .text = text,
        .start = base.start,
        .end = base.start,
        .line = base.line,
        .column = base.col,
        .channel = channel,
    };
}

/// Tokenize `source`. The source is LF-normalized before lexing; spans refer
/// to the normalized text. The returned LexResult owns an arena; all token
/// texts and diagnostics live in it (or are static literals).
pub fn tokenize(backing: std.mem.Allocator, source: []const u8) !LexResult {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();

    // LF-normalize (\r\n and lone \r become \n).
    var norm_src: []const u8 = source;
    if (std.mem.indexOfScalar(u8, source, '\r') != null) {
        var buf = try a.alloc(u8, source.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < source.len) {
            if (source[i] == '\r') {
                buf[n] = '\n';
                n += 1;
                i += 1;
                if (i < source.len and source[i] == '\n') i += 1;
            } else {
                buf[n] = source[i];
                n += 1;
                i += 1;
            }
        }
        norm_src = buf[0..n];
    } else {
        // Copy into the arena so token text slices never dangle if the
        // caller frees its buffer before the result.
        const copied = try a.alloc(u8, source.len);
        @memcpy(copied, source);
        norm_src = copied;
    }

    const decoded = try decodeSource(a, norm_src);

    var diagnostics = std.ArrayList(Diagnostic).empty;

    var lexer = Lexer{
        .scanner = .{ .src = decoded.src, .cps = decoded.cps, .offsets = decoded.offsets },
        .src = decoded.src,
        .arena = a,
        .diagnostics = &diagnostics,
        .pending = .empty,
        .indent_stack = .empty,
    };

    var tokens = std.ArrayList(Token).empty;
    while (true) {
        const tok = lexer.nextToken();
        try tokens.append(a, tok);
        if (tok.kind == .EOF) break;
    }

    return .{
        .arena = arena,
        .tokens = try tokens.toOwnedSlice(a),
        .diagnostics = try diagnostics.toOwnedSlice(a),
    };
}
