const std = @import("std");
const color = @import("zerotty").terminal.color;

const Theme = enum {
    dark,
    light,
};

pub const Config = struct {
    theme: ?Theme = .dark,

    fg_color: color.RGBA = .white,
    bg_color: color.RGBA = color.RGBA.mix(.white, .black, 0.94).alpha(240),

    window_opacity: f32 = 1.0,
    /// Font size in pixels (vertical height of a glyph).
    font_size: u32 = 32,
    gpu_acceleration: bool = true,
};

pub const ConfigJson = struct {
    theme: []const u8 = "",
    fg_color: []const u8 = "",
    bg_color: []const u8 = "",
    font_size: u32 = 20,

    window_opacity: f32 = 0.9,

    fn resolveColorValue(color_str: []const u8) !color.RGBA {
        if (color_str.len > 0 and color_str[0] == '#') {
            return switch (color_str.len) {
                7 => color.RGBA.fromRGBHexString(color_str),
                9 => color.RGBA.fromRGBAHexString(color_str),
                else => error.InvalidColorValue,
            };
        } else if (std.meta.stringToEnum(color.CSSColors, color_str)) |css| {
            return css.toRGBA();
        } else return error.InvalidColorValue;
    }

    pub fn resolve(cfg: ConfigJson) !Config {
        var config: Config = .{
            .font_size = cfg.font_size,
            .window_opacity = cfg.window_opacity,
        };

        if (cfg.bg_color.len > 0)
            config.bg_color = try resolveColorValue(cfg.bg_color);

        if (cfg.fg_color.len > 0)
            config.fg_color = try resolveColorValue(cfg.fg_color);

        return config;
    }
};

fn defaultConfigFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
) !std.Io.File {
    const home = env_map.get("HOME") orelse return error.FileNotFound;
    const config_dir_path = try std.fs.path.join(allocator, &.{ home, ".config" });
    defer allocator.free(config_dir_path);

    std.log.debug("config path {s}/zerotty.json", .{config_dir_path});

    const config_dir = try std.Io.Dir.openDirAbsolute(io, config_dir_path, .{});
    defer config_dir.close(io);

    return config_dir.openFile(io, "zerotty.json", .{});
}

fn parseConfigFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    config_file: std.Io.File,
) !Config {
    const size = try config_file.length(io);
    const data = try allocator.alloc(u8, @intCast(size));
    defer allocator.free(data);

    const read_len = try config_file.readPositionalAll(io, data, 0);
    if (read_len != data.len) return error.UnexpectedEndOfFile;

    const config = try std.json.parseFromSlice(
        ConfigJson,
        allocator,
        data,
        .{ .allocate = .alloc_if_needed },
    );

    defer config.deinit();

    return config.value.resolve();
}

/// Parse a config file from an explicit path.
pub fn parseConfig(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
) !Config {
    std.log.debug("config path {s}", .{path});

    const config_file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer config_file.close(io);

    return parseConfigFile(io, allocator, config_file);
}

/// Load the config from `config_path` when given, otherwise from the default
/// location (`$HOME/.config/zerotty.json`).
pub fn getConfig(
    io: std.Io,
    env_map: *std.process.Environ.Map,
    allocator: std.mem.Allocator,
    config_path: ?[]const u8,
) !Config {
    if (config_path) |path|
        return parseConfig(io, allocator, path);

    const config_file = try defaultConfigFile(io, allocator, env_map);
    defer config_file.close(io);

    return parseConfigFile(io, allocator, config_file);
}

test Config {
    var parsed = try std.json.parseFromSlice(
        Config,
        std.testing.allocator,
        "{}",
        .{ .allocate = .alloc_if_needed },
    );
    defer parsed.deinit();

    try std.testing.expectEqual(@as(u32, 32), parsed.value.font_size);
}

test "parseConfig reads an explicit path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_file = try tmp.dir.createFile(std.testing.io, "zerotty.json", .{});
    try config_file.writeStreamingAll(std.testing.io, "{\"font_size\": 48}");
    config_file.close(std.testing.io);

    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "zerotty.json", std.testing.allocator);
    defer std.testing.allocator.free(path);

    const config = try parseConfig(std.testing.io, std.testing.allocator, path);
    try std.testing.expectEqual(@as(u32, 48), config.font_size);
}
