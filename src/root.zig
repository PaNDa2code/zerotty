// top level zerotty module

pub const system = @import("system/root.zig");
pub const renderer = @import("renderer/root.zig");
pub const terminal = @import("terminal/root.zig");
pub const font = @import("font/root.zig");

pub const ds = @import("ds/root.zig");
pub const math = @import("renderer/common/math.zig");

pub const AssetsManager = @import("AssetsManager.zig");
pub const Cache = @import("Cache.zig");

pub const config = @import("config.zig");

pub const cli_args = @import("cli_args.zig");

pub const build_options = @import("build_options");

pub const build_version = build_options.version;

comptime {
    @import("std").testing.refAllDecls(@This());
}
