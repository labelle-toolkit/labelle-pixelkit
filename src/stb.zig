//! Hand-written declarations for the three stb entry points the CLI uses.
//!
//! Zig 0.17 removed `@cImport`; the replacement is the external translate-c
//! package, which would be this repo's first dependency. Three stable
//! prototypes do not justify that, so they are declared here instead.
//! `src/stb_impl.c` repeats the same prototypes after including the vendored
//! headers, so a signature drift on the C side fails the C compile.

pub extern fn stbi_load_from_memory(
    buffer: [*]const u8,
    len: c_int,
    x: *c_int,
    y: *c_int,
    channels_in_file: *c_int,
    desired_channels: c_int,
) ?[*]u8;

pub extern fn stbi_image_free(retval_from_stbi_load: ?*anyopaque) void;

pub extern fn stbi_write_png(
    filename: [*:0]const u8,
    w: c_int,
    h: c_int,
    comp: c_int,
    data: ?*const anyopaque,
    stride_in_bytes: c_int,
) c_int;
