//! pixelkit CLI — PNG in, PNG out; the algorithms live in src/core.zig.
//!
//!   pixelkit pixelize <in.png> --size WxH -o <out.png>
//!            [--palette <pal.png>] [--no-offset-search] [--scale N]
//!   pixelkit palette <in.png> [<in2.png> ...] -o <pal.png> [--max N]
//!
//! `pixelize` snaps a high-res / AI mockup onto a true W×H pixel grid;
//! `--palette` additionally snaps colors onto a game's palette (any PNG's
//! opaque pixels serve — an atlas works as-is). `--scale` writes the result
//! nearest-neighbor enlarged for eyeballing; the logical size is what you
//! ship. `palette` extracts the distinct opaque colors of its inputs (most
//! frequent first) into a 1-row PNG for reuse with `--palette`.

const std = @import("std");
const core = @import("pixelkit");

const c = @cImport({
    @cInclude("stb_image.h");
    @cInclude("stb_image_write.h");
});

const usage =
    \\pixelkit — snap mockups onto a real pixel grid
    \\
    \\usage:
    \\  pixelkit pixelize <in.png> --size WxH -o <out.png>
    \\           [--palette <pal.png>] [--no-offset-search] [--scale N]
    \\  pixelkit palette <in.png> [more.png ...] -o <pal.png> [--max N]
    \\
;

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args.deinit();
    _ = args.skip();

    const cmd = args.next() orelse {
        writeErr(io, usage);
        std.process.exit(2);
    };
    if (std.mem.eql(u8, cmd, "pixelize")) {
        try cmdPixelize(alloc, io, &args);
    } else if (std.mem.eql(u8, cmd, "palette")) {
        try cmdPalette(alloc, io, &args);
    } else {
        writeErr(io, usage);
        std.process.exit(2);
    }
}

fn cmdPixelize(alloc: std.mem.Allocator, io: std.Io, args: *std.process.Args.Iterator) !void {
    var in_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var pal_path: ?[]const u8 = null;
    var out_w: usize = 0;
    var out_h: usize = 0;
    var offset_search = true;
    var scale: usize = 1;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--size")) {
            const v = args.next() orelse fail(io, "--size needs WxH");
            const xi = std.mem.indexOfScalar(u8, v, 'x') orelse fail(io, "--size needs WxH");
            out_w = std.fmt.parseInt(usize, v[0..xi], 10) catch fail(io, "bad --size width");
            out_h = std.fmt.parseInt(usize, v[xi + 1 ..], 10) catch fail(io, "bad --size height");
        } else if (std.mem.eql(u8, arg, "-o")) {
            out_path = args.next() orelse fail(io, "-o needs a path");
        } else if (std.mem.eql(u8, arg, "--palette")) {
            pal_path = args.next() orelse fail(io, "--palette needs a path");
        } else if (std.mem.eql(u8, arg, "--no-offset-search")) {
            offset_search = false;
        } else if (std.mem.eql(u8, arg, "--scale")) {
            const v = args.next() orelse fail(io, "--scale needs N");
            scale = std.fmt.parseInt(usize, v, 10) catch fail(io, "bad --scale");
            if (scale == 0) fail(io, "bad --scale");
        } else if (in_path == null) {
            in_path = arg;
        } else {
            fail(io, "unexpected argument");
        }
    }
    const inp = in_path orelse fail(io, "missing <in.png>");
    const outp = out_path orelse fail(io, "missing -o <out.png>");
    if (out_w == 0 or out_h == 0) fail(io, "missing --size WxH");

    const img = try loadPng(alloc, io, inp);
    defer alloc.free(img.px);
    if (out_w > img.w or out_h > img.h) fail(io, "--size must be smaller than the input");

    var palette: ?[]core.Rgba = null;
    defer if (palette) |p| alloc.free(p);
    if (pal_path) |pp| {
        const pimg = try loadPng(alloc, io, pp);
        defer alloc.free(pimg.px);
        palette = try core.extractPalette(alloc, pimg.px, 256);
        if (palette.?.len == 0) fail(io, "palette image has no opaque pixels");
    }

    const out = try core.pixelize(alloc, .{ .w = img.w, .h = img.h, .px = img.px }, .{
        .out_w = out_w,
        .out_h = out_h,
        .offset_search = offset_search,
        .palette = palette,
    });
    defer alloc.free(out);

    if (scale == 1) {
        try writePng(io, outp, out_w, out_h, out);
    } else {
        const big = try alloc.alloc(core.Rgba, out_w * scale * out_h * scale);
        defer alloc.free(big);
        for (0..out_h * scale) |y| {
            for (0..out_w * scale) |x| {
                big[y * out_w * scale + x] = out[(y / scale) * out_w + (x / scale)];
            }
        }
        try writePng(io, outp, out_w * scale, out_h * scale, big);
    }
    printOut(alloc, io, "pixelkit: wrote {s} ({d}x{d} logical, scale {d})\n", .{ outp, out_w, out_h, scale });
}

fn cmdPalette(alloc: std.mem.Allocator, io: std.Io, args: *std.process.Args.Iterator) !void {
    var inputs: std.ArrayList([]const u8) = .empty;
    defer inputs.deinit(alloc);
    var out_path: ?[]const u8 = null;
    var max: usize = 64;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-o")) {
            out_path = args.next() orelse fail(io, "-o needs a path");
        } else if (std.mem.eql(u8, arg, "--max")) {
            const v = args.next() orelse fail(io, "--max needs N");
            max = std.fmt.parseInt(usize, v, 10) catch fail(io, "bad --max");
        } else {
            try inputs.append(alloc, arg);
        }
    }
    const outp = out_path orelse fail(io, "missing -o <pal.png>");
    if (inputs.items.len == 0) fail(io, "missing input images");

    var all: std.ArrayList(core.Rgba) = .empty;
    defer all.deinit(alloc);
    for (inputs.items) |p| {
        const img = try loadPng(alloc, io, p);
        defer alloc.free(img.px);
        try all.appendSlice(alloc, img.px);
    }

    const pal = try core.extractPalette(alloc, all.items, max);
    defer alloc.free(pal);
    if (pal.len == 0) fail(io, "no opaque pixels in inputs");

    try writePng(io, outp, pal.len, 1, pal);
    printOut(alloc, io, "pixelkit: wrote {s} ({d} colors)\n", .{ outp, pal.len });
}

// ── PNG via stb ─────────────────────────────────────────────────────────

const Loaded = struct { w: usize, h: usize, px: []core.Rgba };

fn loadPng(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !Loaded {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(256 * 1024 * 1024)) catch {
        failPath(alloc, io, "cannot read", path);
    };
    defer alloc.free(bytes);

    var w: c_int = 0;
    var h: c_int = 0;
    var comp: c_int = 0;
    const data = c.stbi_load_from_memory(bytes.ptr, @intCast(bytes.len), &w, &h, &comp, 4) orelse {
        failPath(alloc, io, "cannot decode PNG", path);
    };
    defer c.stbi_image_free(data);

    const n: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
    const px = try alloc.alloc(core.Rgba, n);
    @memcpy(std.mem.sliceAsBytes(px), data[0 .. n * 4]);
    return .{ .w = @intCast(w), .h = @intCast(h), .px = px };
}

fn writePng(io: std.Io, path: []const u8, w: usize, h: usize, px: []const core.Rgba) !void {
    // stb wants a NUL-terminated path; a fixed buffer avoids allocator
    // plumbing for what is always a short CLI argument.
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return error.PathTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const ok = c.stbi_write_png(
        buf[0..path.len :0].ptr,
        @intCast(w),
        @intCast(h),
        4,
        std.mem.sliceAsBytes(px).ptr,
        @intCast(w * 4),
    );
    if (ok == 0) {
        writeErr(io, "pixelkit: cannot write output PNG\n");
        std.process.exit(1);
    }
}

// ── Small helpers ───────────────────────────────────────────────────────

fn writeErr(io: std.Io, msg: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
}

fn printOut(alloc: std.mem.Allocator, io: std.Io, comptime fmt: []const u8, fmt_args: anytype) void {
    const msg = std.fmt.allocPrint(alloc, fmt, fmt_args) catch return;
    defer alloc.free(msg);
    std.Io.File.stdout().writeStreamingAll(io, msg) catch {};
}

fn fail(io: std.Io, msg: []const u8) noreturn {
    writeErr(io, "pixelkit: ");
    writeErr(io, msg);
    writeErr(io, "\n");
    writeErr(io, usage);
    std.process.exit(2);
}

fn failPath(alloc: std.mem.Allocator, io: std.Io, msg: []const u8, path: []const u8) noreturn {
    const full = std.fmt.allocPrint(alloc, "pixelkit: {s}: {s}\n", .{ msg, path }) catch {
        writeErr(io, "pixelkit: file error\n");
        std.process.exit(1);
    };
    writeErr(io, full);
    std.process.exit(1);
}
