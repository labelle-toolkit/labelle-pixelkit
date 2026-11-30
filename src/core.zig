//! labelle-pixelkit core — pure algorithms, no I/O, no C.
//!
//! The problem this solves: AI generators and high-res mockups produce a
//! *painting of* pixel art — an implied grid that drifts off-integer, edges
//! smeared by anti-aliasing, and thousands of near-duplicate colors. Naive
//! nearest-neighbor downscale samples those smears and produces mush. The
//! fix is three deliberate steps:
//!
//!   1. **Grid snap** — find the phase offset that best aligns a W×H cell
//!      lattice with the source's implied grid (minimum intra-cell impurity).
//!   2. **Dominant-bin sampling** — each cell's color is the average of its
//!      *dominant* quantized color bin, not the mean of every pixel: the AA
//!      halo pixels lose the vote instead of tinting the result.
//!   3. **Palette remap** — snap the result onto the game's actual palette
//!      so imported panels sit beside hand-authored sprites.
//!
//! Everything here takes and returns plain slices so the CLI, tests, and
//! any future assembler phase can drive it without files or stb.

const std = @import("std");

pub const Rgba = extern struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    pub fn eql(a: Rgba, b: Rgba) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
    }

    fn key(c: Rgba) u32 {
        return @as(u32, c.r) << 24 | @as(u32, c.g) << 16 | @as(u32, c.b) << 8 | @as(u32, c.a);
    }

    fn fromKey(k: u32) Rgba {
        return .{ .r = @truncate(k >> 24), .g = @truncate(k >> 16), .b = @truncate(k >> 8), .a = @truncate(k) };
    }
};

/// A borrowed view of RGBA pixels, row-major, no padding.
pub const Image = struct {
    w: usize,
    h: usize,
    px: []const Rgba,

    pub fn at(self: Image, x: usize, y: usize) Rgba {
        return self.px[y * self.w + x];
    }
};

pub const PixelizeOptions = struct {
    out_w: usize,
    out_h: usize,
    /// Search the cell-lattice phase (recommended for AI output, whose
    /// implied grid rarely starts at the image origin). Off = origin phase.
    offset_search: bool = true,
    /// Optional palette to snap the result onto (nearest by redmean).
    palette: ?[]const Rgba = null,
};

/// Alpha below this is "transparent" for voting purposes — AA fringes on
/// cutout edges vote transparent or opaque, never "translucent mud".
const ALPHA_OPAQUE_MIN: u8 = 128;

/// 5-bit-per-channel bin of a color — coarse enough that AA neighbors of
/// one flat area share a bin, fine enough that distinct palette entries
/// never merge (real pixel-art palettes are far sparser than 32³).
fn binOf(c: Rgba) u16 {
    if (c.a < ALPHA_OPAQUE_MIN) return 0x8000; // the transparent bin
    return (@as(u16, c.r >> 3) << 10) | (@as(u16, c.g >> 3) << 5) | @as(u16, c.b >> 3);
}

/// Downscale `src` onto a `out_w`×`out_h` pixel grid. Caller owns the
/// returned buffer (`out_w * out_h` pixels).
pub fn pixelize(alloc: std.mem.Allocator, src: Image, opts: PixelizeOptions) ![]Rgba {
    std.debug.assert(opts.out_w > 0 and opts.out_h > 0);
    std.debug.assert(opts.out_w <= src.w and opts.out_h <= src.h);

    const cell_w = @as(f64, @floatFromInt(src.w)) / @as(f64, @floatFromInt(opts.out_w));
    const cell_h = @as(f64, @floatFromInt(src.h)) / @as(f64, @floatFromInt(opts.out_h));

    // Phase search: the implied grid's origin can sit anywhere inside one
    // cell. An 8×8 candidate sweep is plenty — impurity as a function of
    // phase is smooth (it counts AA pixels straddling cell borders), so a
    // coarse sweep lands within a source pixel of the optimum.
    var best_ox: f64 = 0;
    var best_oy: f64 = 0;
    if (opts.offset_search and cell_w >= 2 and cell_h >= 2) {
        var best_score: u64 = std.math.maxInt(u64);
        const steps: usize = 8;
        var iy: usize = 0;
        while (iy < steps) : (iy += 1) {
            var ix: usize = 0;
            while (ix < steps) : (ix += 1) {
                const ox = cell_w * @as(f64, @floatFromInt(ix)) / @as(f64, @floatFromInt(steps));
                const oy = cell_h * @as(f64, @floatFromInt(iy)) / @as(f64, @floatFromInt(steps));
                const score = impurity(src, opts.out_w, opts.out_h, cell_w, cell_h, ox, oy);
                if (score < best_score) {
                    best_score = score;
                    best_ox = ox;
                    best_oy = oy;
                }
            }
        }
    }

    const out = try alloc.alloc(Rgba, opts.out_w * opts.out_h);
    errdefer alloc.free(out);

    var cy: usize = 0;
    while (cy < opts.out_h) : (cy += 1) {
        var cx: usize = 0;
        while (cx < opts.out_w) : (cx += 1) {
            out[cy * opts.out_w + cx] = cellColor(src, cellRect(src, cell_w, cell_h, best_ox, best_oy, cx, cy));
        }
    }

    if (opts.palette) |pal| remap(out, pal);
    return out;
}

const CellRect = struct { x0: usize, y0: usize, x1: usize, y1: usize };

/// The source-pixel rect of dest cell (cx, cy) under a lattice with the
/// given cell size and phase. The phase shifts the lattice LEFT/UP (cells
/// sample from `offset + i*cell`), clamped so every cell stays non-empty
/// and in-bounds.
fn cellRect(src: Image, cell_w: f64, cell_h: f64, ox: f64, oy: f64, cx: usize, cy: usize) CellRect {
    const fx0 = ox + cell_w * @as(f64, @floatFromInt(cx));
    const fy0 = oy + cell_h * @as(f64, @floatFromInt(cy));
    var x0: usize = @intFromFloat(@floor(fx0));
    var y0: usize = @intFromFloat(@floor(fy0));
    var x1: usize = @intFromFloat(@ceil(fx0 + cell_w));
    var y1: usize = @intFromFloat(@ceil(fy0 + cell_h));
    if (x1 > src.w) x1 = src.w;
    if (y1 > src.h) y1 = src.h;
    if (x0 >= x1) x0 = x1 - 1;
    if (y0 >= y1) y0 = y1 - 1;
    return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
}

/// Total "impurity" of the lattice: for each cell, the count of pixels NOT
/// in its dominant bin. A perfectly aligned grid over clean upscaled art
/// scores 0; misalignment drags neighboring cells' colors (and AA smears)
/// into the minority count.
fn impurity(src: Image, out_w: usize, out_h: usize, cell_w: f64, cell_h: f64, ox: f64, oy: f64) u64 {
    var total: u64 = 0;
    var cy: usize = 0;
    while (cy < out_h) : (cy += 1) {
        var cx: usize = 0;
        while (cx < out_w) : (cx += 1) {
            const r = cellRect(src, cell_w, cell_h, ox, oy, cx, cy);
            var counts: [33]u32 = @splat(0); // 32 tracked bins + overflow slot
            var bins: [32]u16 = @splat(0);
            var n_bins: usize = 0;
            var n_px: u32 = 0;
            var y = r.y0;
            while (y < r.y1) : (y += 1) {
                var x = r.x0;
                while (x < r.x1) : (x += 1) {
                    const b = binOf(src.at(x, y));
                    n_px += 1;
                    const slot = for (bins[0..n_bins], 0..) |kb, i| {
                        if (kb == b) break i;
                    } else blk: {
                        if (n_bins < bins.len) {
                            bins[n_bins] = b;
                            n_bins += 1;
                            break :blk n_bins - 1;
                        }
                        break :blk bins.len; // overflow: counted, never dominant
                    };
                    counts[slot] += 1;
                }
            }
            var dominant: u32 = 0;
            for (counts[0..n_bins]) |c| {
                if (c > dominant) dominant = c;
            }
            total += n_px - dominant;
        }
    }
    return total;
}

/// One cell's output color: average of the pixels in the dominant bin.
/// Majority-transparent cells are fully transparent — a cutout edge stays
/// crisp instead of gaining a translucent fringe.
fn cellColor(src: Image, r: CellRect) Rgba {
    var bins: [32]u16 = @splat(0);
    var counts: [32]u32 = @splat(0);
    var sums: [32][4]u64 = @splat(@splat(0));
    var n_bins: usize = 0;

    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        var x = r.x0;
        while (x < r.x1) : (x += 1) {
            const c = src.at(x, y);
            const b = binOf(c);
            const slot = for (bins[0..n_bins], 0..) |kb, i| {
                if (kb == b) break i;
            } else blk: {
                if (n_bins == bins.len) continue; // overflow bin: ignore
                bins[n_bins] = b;
                n_bins += 1;
                break :blk n_bins - 1;
            };
            counts[slot] += 1;
            sums[slot] = .{
                sums[slot][0] + c.r,
                sums[slot][1] + c.g,
                sums[slot][2] + c.b,
                sums[slot][3] + c.a,
            };
        }
    }

    var best: usize = 0;
    for (counts[0..n_bins], 0..) |c, i| {
        if (c > counts[best]) best = i;
    }
    if (n_bins == 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    if (bins[best] == 0x8000) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const n = counts[best];
    return .{
        .r = @intCast(sums[best][0] / n),
        .g = @intCast(sums[best][1] / n),
        .b = @intCast(sums[best][2] / n),
        .a = 255,
    };
}

// ── Palettes ────────────────────────────────────────────────────────────

/// Squared redmean distance — the cheap perceptual metric; good enough for
/// snapping onto palettes whose entries are visually distinct (pixel-art
/// palettes are, by construction).
fn redmeanDist(a: Rgba, b: Rgba) u64 {
    const rmean: i64 = @divTrunc(@as(i64, a.r) + @as(i64, b.r), 2);
    const dr: i64 = @as(i64, a.r) - @as(i64, b.r);
    const dg: i64 = @as(i64, a.g) - @as(i64, b.g);
    const db: i64 = @as(i64, a.b) - @as(i64, b.b);
    const d = ((512 + rmean) * dr * dr) >> 8;
    const e = 4 * dg * dg;
    const f = ((767 - rmean) * db * db) >> 8;
    return @intCast(d + e + f);
}

/// Snap every opaque pixel to its nearest palette entry, in place.
/// Transparent pixels stay transparent — a palette never contains "none".
pub fn remap(px: []Rgba, palette: []const Rgba) void {
    std.debug.assert(palette.len > 0);
    for (px) |*p| {
        if (p.a < ALPHA_OPAQUE_MIN) {
            p.* = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
            continue;
        }
        var best: usize = 0;
        var best_d: u64 = std.math.maxInt(u64);
        for (palette, 0..) |pc, i| {
            const d = redmeanDist(p.*, pc);
            if (d < best_d) {
                best_d = d;
                best = i;
            }
        }
        p.* = .{ .r = palette[best].r, .g = palette[best].g, .b = palette[best].b, .a = 255 };
    }
}

/// Distinct opaque colors of `px`, most frequent first, capped at `max`.
/// Caller owns the slice. Sort-and-run-length rather than a hash map: the
/// input is an artist's atlas, not a photo — distinct colors are few.
pub fn extractPalette(alloc: std.mem.Allocator, px: []const Rgba, max: usize) ![]Rgba {
    var keys = try alloc.alloc(u32, px.len);
    defer alloc.free(keys);
    var n: usize = 0;
    for (px) |c| {
        if (c.a < ALPHA_OPAQUE_MIN) continue;
        keys[n] = Rgba.key(.{ .r = c.r, .g = c.g, .b = c.b, .a = 255 });
        n += 1;
    }
    std.mem.sort(u32, keys[0..n], {}, std.sort.asc(u32));

    const Freq = struct { color: u32, count: usize };
    var runs: std.ArrayList(Freq) = .empty;
    defer runs.deinit(alloc);
    var i: usize = 0;
    while (i < n) {
        var j = i + 1;
        while (j < n and keys[j] == keys[i]) : (j += 1) {}
        try runs.append(alloc, .{ .color = keys[i], .count = j - i });
        i = j;
    }
    std.mem.sort(Freq, runs.items, {}, struct {
        fn moreFrequent(_: void, a: Freq, b: Freq) bool {
            if (a.count != b.count) return a.count > b.count;
            return a.color < b.color; // deterministic tie-break
        }
    }.moreFrequent);

    const out_n = @min(max, runs.items.len);
    const out = try alloc.alloc(Rgba, out_n);
    for (out, runs.items[0..out_n]) |*o, r| o.* = Rgba.fromKey(r.color);
    return out;
}

// ── Tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

const PAL = [_]Rgba{
    .{ .r = 34, .g = 32, .b = 52, .a = 255 }, // dark
    .{ .r = 91, .g = 110, .b = 225, .a = 255 }, // blue
    .{ .r = 106, .g = 190, .b = 48, .a = 255 }, // green
    .{ .r = 251, .g = 242, .b = 54, .a = 255 }, // yellow
};

/// A deterministic little 8×6 "true" pixel image over PAL.
fn trueImage() [48]Rgba {
    var px: [48]Rgba = undefined;
    for (0..6) |y| {
        for (0..8) |x| {
            px[y * 8 + x] = PAL[(x / 2 + y) % PAL.len];
        }
    }
    return px;
}

/// Simulate "fake pixel art": upscale ×`scale` with the grid phase-shifted
/// by `shift` source pixels, then smear a 1-px AA seam wherever two cells
/// meet, exactly like a resampled AI render.
fn fakeUpscale(alloc: std.mem.Allocator, tru: Image, scale: usize, shift: usize) ![]Rgba {
    const w = tru.w * scale;
    const h = tru.h * scale;
    const out = try alloc.alloc(Rgba, w * h);
    for (0..h) |y| {
        for (0..w) |x| {
            const sx = @min((x + shift) / scale, tru.w - 1);
            const sy = @min((y + shift) / scale, tru.h - 1);
            out[y * w + x] = tru.at(sx, sy);
        }
    }
    // AA seams: average this pixel with its right/down neighbor along the
    // shifted cell borders.
    for (0..h) |y| {
        for (0..w) |x| {
            const on_vx = (x + shift) % scale == 0 and x + 1 < w;
            const on_vy = (y + shift) % scale == 0 and y + 1 < h;
            if (!on_vx and !on_vy) continue;
            const a = out[y * w + x];
            const b = if (on_vx) out[y * w + x + 1] else out[(y + 1) * w + x];
            out[y * w + x] = .{
                .r = @intCast((@as(u16, a.r) + b.r) / 2),
                .g = @intCast((@as(u16, a.g) + b.g) / 2),
                .b = @intCast((@as(u16, a.b) + b.b) / 2),
                .a = 255,
            };
        }
    }
    return out;
}

test "grid snap recovers the exact image from a shifted, AA-smeared upscale" {
    const tru_px = trueImage();
    const tru: Image = .{ .w = 8, .h = 6, .px = &tru_px };

    const fake = try fakeUpscale(testing.allocator, tru, 7, 3);
    defer testing.allocator.free(fake);

    const got = try pixelize(testing.allocator, .{ .w = 56, .h = 42, .px = fake }, .{
        .out_w = 8,
        .out_h = 6,
        .palette = &PAL,
    });
    defer testing.allocator.free(got);

    // The truncated shift discards the first `shift` source pixels, so the
    // best-aligned lattice sees the truth advanced by one cell (clamped at
    // the far edge). Every cell must recover ITS truth exactly — that's the
    // whole claim: aligned sampling + dominant bin defeats the AA smear.
    for (0..6) |y| {
        for (0..8) |x| {
            const want = tru.at(@min(x + 1, 7), @min(y + 1, 5));
            try testing.expect(want.eql(got[y * 8 + x]));
        }
    }
}

test "without offset search the shifted grid does NOT recover cleanly" {
    // Pins that the phase search is load-bearing, not decorative: the same
    // input with search disabled must differ somewhere.
    const tru_px = trueImage();
    const tru: Image = .{ .w = 8, .h = 6, .px = &tru_px };
    const fake = try fakeUpscale(testing.allocator, tru, 7, 3);
    defer testing.allocator.free(fake);

    const got = try pixelize(testing.allocator, .{ .w = 56, .h = 42, .px = fake }, .{
        .out_w = 8,
        .out_h = 6,
        .offset_search = false,
        .palette = &PAL,
    });
    defer testing.allocator.free(got);

    var all_equal = true;
    for (tru_px, got) |want, have| {
        if (!want.eql(have)) all_equal = false;
    }
    try testing.expect(!all_equal);
}

test "remap snaps near-colors to the palette and keeps transparency" {
    var px = [_]Rgba{
        .{ .r = 95, .g = 108, .b = 220, .a = 255 }, // near blue
        .{ .r = 250, .g = 245, .b = 60, .a = 255 }, // near yellow
        .{ .r = 10, .g = 10, .b = 10, .a = 40 }, // transparent-ish
    };
    remap(&px, &PAL);
    try testing.expect(px[0].eql(PAL[1]));
    try testing.expect(px[1].eql(PAL[3]));
    try testing.expectEqual(@as(u8, 0), px[2].a);
}

test "extractPalette orders by frequency and skips transparency" {
    var px: [10]Rgba = undefined;
    for (px[0..6]) |*p| p.* = PAL[2];
    for (px[6..9]) |*p| p.* = PAL[0];
    px[9] = .{ .r = 1, .g = 2, .b = 3, .a = 0 };

    const pal = try extractPalette(testing.allocator, &px, 8);
    defer testing.allocator.free(pal);

    try testing.expectEqual(@as(usize, 2), pal.len);
    try testing.expect(pal[0].eql(PAL[2]));
    try testing.expect(pal[1].eql(PAL[0]));
}

test "majority-transparent cells come out fully transparent" {
    // A 4×4 source, one 2×2 target: 12 transparent px vs 4 green.
    var px: [16]Rgba = undefined;
    for (&px, 0..) |*p, i| {
        p.* = if (i % 4 == 0) PAL[2] else .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    }
    const got = try pixelize(testing.allocator, .{ .w = 4, .h = 4, .px = &px }, .{
        .out_w = 1,
        .out_h = 1,
        .offset_search = false,
    });
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(u8, 0), got[0].a);
}
