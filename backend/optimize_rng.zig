// Copyright (C) 2026 jango-blockchained (hoox-sh)
// SPDX-License-Identifier: AGPL-3.0-or-later OR LicenseRef-Commercial
//! Bit-exact port of the CPython `random.Random` stream the oracle's
//! samplers draw from (`random.Random(seed)`; backend phase 3d).
//!
//! The frozen `post_optimize` case pins `seed=7` -> trial params
//! `Period=3` then `Period=2`, which is `randint(2, 4)` twice — so the
//! generator must match CPython's Mersenne Twister bit for bit:
//!
//!   * seeding: `PyNumber_Absolute(seed)` split into little-endian
//!     32-bit words (1 word for 0, `ceil(bits/32)` otherwise), then the
//!     reference `init_by_array` (`Modules/_randommodule.c`);
//!   * `genrand_uint32` with the standard tempering and lazy block
//!     regeneration (index == N regenerates);
//!   * `random()` = `genrand_res53` (`(a*2^26 + b) * 2^-53`);
//!   * `getrandbits(k)` for `1 <= k <= 32` (`genrand_uint32 >> (32-k)`);
//!   * `_randbelow(n)` = reject-sample `getrandbits(n.bit_length())`;
//!   * `randrange(n)` / `randint(a, b)` over `_randbelow`;
//!   * `uniform(a, b)` = `a + (b-a) * random()`;
//!   * `gauss(mu, sigma)` — the Python 3.14 polar-free form
//!     (`x2pi = random()*2π`, `g2rad = sqrt(-2*log(1-random()))`,
//!     `z = cos(x2pi)*g2rad`, the `sin(x2pi)*g2rad` half cached);
//!   * `choices(population, weights, k=1)[0]` — cumulative weights,
//!     `bisect_right(cum, random()*total, 0, n-1)`.
//!
//! Every pinned sequence in `tests/backend_optimize_test.zig` was produced
//! by CPython 3.14.10 on this machine, so drift here fails the suite.
//!
//! Documented divergences (both unreachable through the endpoint's space
//! validation in practice, none pinned by the frozen corpus):
//!
//!   * `getrandbits` supports `k > 32` in CPython (multi-word); this port
//!     covers `1..32`, so integer axes whose span exceeds 2^32 would
//!     sample differently — `input.int` spaces never span that far;
//!   * a `null` seed draws 8 bytes of OS entropy through `backend_osal`
//!     (CPython seeds from its own urandom read); the resulting stream
//!     is nondeterministic either way.

const std = @import("std");

const N: usize = 624;
const M: usize = 397;
const MATRIX_A: u32 = 0x9908b0df;
const UPPER_MASK: u32 = 0x80000000;
const LOWER_MASK: u32 = 0x7fffffff;

const TWO_PI: f64 = 6.283185307179586;

/// One `random.Random` instance. All methods mutate the state in place.
pub const Mt19937 = struct {
    state: [N]u32,
    index: usize,
    /// Cached `gauss` half-value; `null` mirrors Python's `gauss_next`.
    gauss_next: ?f64 = null,

    /// `random.Random(seed)` for an integer seed (negative seeds use the
    /// absolute value, exactly like CPython's `PyNumber_Absolute`).
    pub fn init(seed: i64) Mt19937 {
        var self: Mt19937 = undefined;
        // `undefined` does not apply field defaults — the gauss cache must
        // start null or the first gauss() call consumes garbage.
        self.gauss_next = null;
        // abs(seed) as little-endian 32-bit words. `|minInt(i64)|` is not
        // representable as i64; the u64 bit pattern of the two's-complement
        // magnitude equals `@bitCast(seed)` for that one value.
        const magnitude: u64 = if (seed < 0)
            @bitCast(-%seed)
        else
            @intCast(seed);
        var words: [2]u32 = .{
            @truncate(magnitude),
            @truncate(magnitude >> 32),
        };
        const key_used: usize = if (magnitude == 0 or (magnitude >> 32) == 0) 1 else 2;
        initByArray(&self, words[0..key_used]);
        return self;
    }

    fn initGenrand(self: *Mt19937, s: u32) void {
        self.state[0] = s;
        var i: usize = 1;
        while (i < N) : (i += 1) {
            const prev = self.state[i - 1];
            self.state[i] = 1812433253 *% (prev ^ (prev >> 30)) +% @as(u32, @intCast(i));
        }
        self.index = N;
    }

    /// The reference `init_by_array`, byte-for-byte per `_randommodule.c`.
    fn initByArray(self: *Mt19937, key: []const u32) void {
        initGenrand(self, 19650218);
        var i: usize = 1;
        var j: usize = 0;
        var k: usize = @max(N, key.len);
        while (k > 0) : (k -= 1) {
            const prev = self.state[i - 1];
            self.state[i] = (self.state[i] ^ ((prev ^ (prev >> 30)) *% 1664525)) +%
                key[j] +% @as(u32, @intCast(j));
            i += 1;
            j += 1;
            if (i >= N) {
                self.state[0] = self.state[N - 1];
                i = 1;
            }
            if (j >= key.len) j = 0;
        }
        k = N - 1;
        while (k > 0) : (k -= 1) {
            const prev = self.state[i - 1];
            self.state[i] = (self.state[i] ^ ((prev ^ (prev >> 30)) *% 1566083941)) -%
                @as(u32, @intCast(i));
            i += 1;
            if (i >= N) {
                self.state[0] = self.state[N - 1];
                i = 1;
            }
        }
        self.state[0] = 0x80000000;
    }

    fn mag01(y_low: u32) u32 {
        return if (y_low & 0x1 != 0) MATRIX_A else 0;
    }

    /// `genrand_uint32`: regenerate the block lazily, then temper.
    pub fn next(self: *Mt19937) u32 {
        if (self.index >= N) self.generate();
        var y = self.state[self.index];
        self.index += 1;
        y ^= y >> 11;
        y ^= (y << 7) & 0x9d2c5680;
        y ^= (y << 15) & 0xefc60000;
        y ^= y >> 18;
        return y;
    }

    fn generate(self: *Mt19937) void {
        var kk: usize = 0;
        while (kk < N - M) : (kk += 1) {
            const y = (self.state[kk] & UPPER_MASK) | (self.state[kk + 1] & LOWER_MASK);
            self.state[kk] = self.state[kk + M] ^ (y >> 1) ^ mag01(y);
        }
        while (kk < N - 1) : (kk += 1) {
            const y = (self.state[kk] & UPPER_MASK) | (self.state[kk + 1] & LOWER_MASK);
            // `kk + (M - N)` with M < N — same index, written without the
            // negative comptime offset (usize cannot carry -227).
            self.state[kk] = self.state[kk - (N - M)] ^ (y >> 1) ^ mag01(y);
        }
        const y = (self.state[N - 1] & UPPER_MASK) | (self.state[0] & LOWER_MASK);
        self.state[N - 1] = self.state[M - 1] ^ (y >> 1) ^ mag01(y);
        self.index = 0;
    }

    /// `random()` — `genrand_res53`.
    pub fn random(self: *Mt19937) f64 {
        const a = self.next() >> 5;
        const b = self.next() >> 6;
        return (@as(f64, @floatFromInt(a)) * 67108864.0 +
            @as(f64, @floatFromInt(b))) * (1.0 / 9007199254740992.0);
    }

    /// `getrandbits(k)` for `1 <= k <= 32`.
    pub fn getrandbits(self: *Mt19937, k: u6) u32 {
        std.debug.assert(k >= 1 and k <= 32);
        return self.next() >> @intCast(32 - @as(u6, k));
    }

    fn bitLength(n: u32) u6 {
        // Python `n.bit_length()`; n >= 1 here.
        return @intCast(32 - @clz(n));
    }

    /// `_randbelow_with_getrandbits(n)` for `n >= 1`.
    pub fn randbelow(self: *Mt19937, n: u32) u32 {
        const k = bitLength(n);
        var r = self.getrandbits(k);
        while (r >= n) r = self.getrandbits(k);
        return r;
    }

    /// `randrange(n)` — one-argument form, `n >= 1`.
    pub fn randrange(self: *Mt19937, n: u32) u32 {
        return self.randbelow(n);
    }

    /// `randint(a, b)` == `randrange(a, b+1)`; the span must fit a u32
    /// (CPython spans are arbitrary-precision; documented divergence).
    pub fn randint(self: *Mt19937, lo: i64, hi: i64) i64 {
        const span = @as(u64, @intCast(hi)) - @as(u64, @intCast(lo)) + 1;
        if (span == 0) return lo; // unreachable: spaces require min != max
        if (span > std.math.maxInt(u32)) {
            // Saturate deterministically rather than trap; no endpoint space
            // is this wide.
            return @min(hi, @max(lo, 0));
        }
        return lo + @as(i64, @intCast(self.randbelow(@intCast(span))));
    }

    /// `uniform(a, b)` == `a + (b-a) * random()`.
    pub fn uniform(self: *Mt19937, a: f64, b: f64) f64 {
        return a + (b - a) * self.random();
    }

    /// `gauss(mu, sigma)` — Python 3.14 form with the cached second half.
    pub fn gauss(self: *Mt19937, mu: f64, sigma: f64) f64 {
        if (self.gauss_next) |z| {
            self.gauss_next = null;
            return mu + z * sigma;
        }
        const x2pi = self.random() * TWO_PI;
        const g2rad = @sqrt(-2.0 * @log(1.0 - self.random()));
        const z = @cos(x2pi) * g2rad;
        self.gauss_next = @sin(x2pi) * g2rad;
        return mu + z * sigma;
    }

    /// `choices(population, weights=…, k=1)[0]` reduced to its index: the
    /// cumulative-weight bisect. `weights.len == n`, `n >= 1`; Python
    /// rejects an all-zero/empty total, which the TPE weights never are
    /// (they start at 1.0 each).
    pub fn choice(self: *Mt19937, n: usize, weights: []const f64) usize {
        std.debug.assert(n >= 1 and weights.len == n);
        var total: f64 = 0.0;
        for (weights) |weight| total += weight;
        const x = self.random() * total;
        // bisect_right(cum, x, 0, hi) with hi = n-1 (the last slice entry
        // is excluded from the comparison, so the result is in [0, n-1]).
        var acc: f64 = 0.0;
        var i: usize = 0;
        while (i < n - 1) : (i += 1) {
            acc += weights[i];
            if (acc > x) return i;
        }
        return n - 1;
    }
};
