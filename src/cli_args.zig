const std = @import("std");
const clap = @import("clap");

const build_options = @import("build_options");

pub const CliArgs = struct {
    command: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    config: ?[]const u8 = null,
    no_config: bool = false,

    exit: bool = false,
    /// Backing storage for the parsed argument values.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *CliArgs) void {
        self.arena.deinit();
    }
};

pub const help_string =
    \\-h, --help                    Display this help and exit.
    \\-V, --version                 Print version and exit
    \\-e, --command     <str>       Run a command instead of the default shell
    \\    --cwd         <str>       Start directory
    \\    --config      <str>       Path to the config file.
    \\    --no-config               Ignore the config file.
    \\
;

const params = clap.parseParamsComptime(help_string);

pub fn parseArgs(alloc: std.mem.Allocator, io: std.Io, args: std.process.Args) !CliArgs {
    var file_writer = std.Io.File.stderr().writer(io, &.{});
    const writer = &file_writer.interface;

    var diag = clap.Diagnostic{};
    const res = clap.parse(clap.Help, &params, clap.parsers.default, args, .{
        .diagnostic = &diag,
        .allocator = alloc,
    }) catch |err| {
        try diag.report(writer, err);
        return err;
    };

    var cli_args = CliArgs{
        .arena = res.arena,
    };

    if (res.args.help != 0) {
        try clap.help(writer, clap.Help, &params, .{});
        cli_args.exit = true;
    }

    if (res.args.version != 0) {
        try writer.writeAll(build_options.version);
        try writer.writeByte('\n');
        cli_args.exit = true;
    }

    if (res.args.command) |cmd| cli_args.command = cmd;
    if (res.args.cwd) |cwd| cli_args.cwd = cwd;
    if (res.args.config) |cfg| cli_args.config = cfg;
    if (res.args.@"no-config" != 0) cli_args.no_config = true;

    return cli_args;
}

test "parseArgs parses --cwd" {
    if (@import("builtin").os.tag == .windows) return;

    const argv_default = [_][*:0]const u8{"zerotty"};
    var default_args = try parseArgs(std.testing.allocator, std.testing.io, .{ .vector = &argv_default });
    defer default_args.deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), default_args.cwd);

    const argv_cwd = [_][*:0]const u8{ "zerotty", "--cwd", "/tmp" };
    var cwd_args = try parseArgs(std.testing.allocator, std.testing.io, .{ .vector = &argv_cwd });
    defer cwd_args.deinit();
    try std.testing.expectEqualStrings("/tmp", cwd_args.cwd.?);
}
