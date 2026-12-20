const std = @import("std");
const Cache = @This();

io: std.Io,
dir: std.Io.Dir,

/// Opens (creating it if needed) the directory that holds cache entries.
pub fn init(io: std.Io, dir_path: []const u8) !Cache {
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{});
    return .{ .io = io, .dir = dir };
}

pub fn deinit(self: Cache) void {
    self.dir.close(self.io);
}

/// `$XDG_CACHE_HOME/zerotty`, `$HOME/.cache/zerotty`, or a `.cache/zerotty`
/// next to the current working directory, as an absolute path. The returned
/// slice is owned by the caller.
pub fn defaultDirPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
) ![]u8 {
    if (env_map.get("XDG_CACHE_HOME")) |xdg| {
        if (xdg.len > 0)
            return std.fs.path.join(allocator, &.{ xdg, "zerotty" });
    }

    if (env_map.get("HOME")) |home| {
        if (home.len > 0)
            return std.fs.path.join(allocator, &.{ home, ".cache", "zerotty" });
    }

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPath(io, &buf);
    return std.fs.path.join(allocator, &.{ buf[0..cwd_len], ".cache", "zerotty" });
}

/// Creates or truncates `key`, so a cache miss can be written on the first run.
pub fn writer(cache: Cache, key: []const u8, buffer: []u8) !std.Io.File.Writer {
    const file = try cache.dir.createFile(cache.io, key, .{});
    return file.writer(cache.io, buffer);
}

pub fn reader(cache: Cache, key: []const u8, buffer: []u8) !std.Io.File.Reader {
    const file = try cache.dir.openFile(cache.io, key, .{ .mode = .read_only });
    return file.reader(cache.io, buffer);
}
