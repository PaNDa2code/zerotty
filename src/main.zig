const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const App = @import("App.zig");

const zerotty = @import("zerotty");

pub fn main(init: std.process.Init) !void {
    var cli_args = zerotty.cli_args.parseArgs(init.gpa, init.io, init.minimal.args) catch |err| {
        std.log.err("failed to parse command line arguments: {}", .{err});
        std.process.exit(2);
    };
    defer cli_args.deinit();

    if (cli_args.exit) return;

    var app = try App.init(init.gpa, init.io, init.environ_map, cli_args);
    defer app.deinit();

    try app.run();
}

pub const panic = std.debug.FullPanic(panicHandle);

fn panicHandle(msg: []const u8, first_trace_addr: ?usize) noreturn {
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn wWinMain(
    hInstance: ?*anyopaque,
    hPrevInstance: ?*anyopaque,
    pCmdLine: *[*:0]const u16,
    nCmdShow: i32,
) callconv(.winapi) i32 {
    _ = hInstance;
    _ = hPrevInstance;
    _ = pCmdLine;
    _ = nCmdShow;

    const alloc = std.heap.c_allocator;

    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();

    var env_map = std.process.Environ.createMap(.empty, alloc) catch |err|
        std.debug.panic("{}", .{err});
    defer env_map.deinit();

    var cli_args = zerotty.cli_args.CliArgs{
        .arena = std.heap.ArenaAllocator.init(alloc),
    };
    defer cli_args.deinit();

    var app = App.init(alloc, threaded.io(), &env_map, cli_args) catch |err|
        std.debug.panic("{}", .{err});
    defer app.deinit();

    app.run() catch |err|
        std.debug.panic("{}", .{err});

    defer app.deinit();

    return 0;
}

pub const UNICODE = true;
