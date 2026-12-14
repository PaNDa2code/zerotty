const Process = @This();

const PID = switch (os) {
    .windows => win32fnd.HANDLE,
    .macos, .linux => posix.pid_t,
    else => @compileError("os is not supported"),
};

id: PID,

stdin: ?File = null,
stdout: ?File = null,
stderr: ?File = null,

pub const StartOptions = struct {
    exe_path: []const u8,

    /// Arguments passed to the executable, i.e. `argv[1..]`. The program name
    /// (`argv[0]`) is added automatically from `exe_path`.
    exe_args: []const []const u8 = &.{},
    cwd_path: ?[]const u8 = null,
    pty: ?Pty = null,

    environ_map: *std.process.Environ.Map,
};

pub fn start(
    io: std.Io,
    allocator: Allocator,
    options: StartOptions,
) !Process {
    var arina = std.heap.ArenaAllocator.init(allocator);
    defer arina.deinit();

    return switch (os) {
        .windows => startWindows(io, arina.allocator(), options),
        .linux => startLinux(io, arina.allocator(), options),
        else => @compileError("Not supported"),
    };
}

pub fn terminate(self: *Process) void {
    switch (os) {
        .windows => self.terminateWindows(),
        .linux, .macos => self.terminatePosix(),
        else => @compileError("Not supported"),
    }
}

pub const WaitResult = union(enum) {
    ended: u32,
    running,
};

pub fn wait(self: *const Process, block: bool) !WaitResult {
    return switch (os) {
        .windows => self.waitWindows(block),
        .linux, .macos => self.waitLinux(block),
        else => @compileError("Not supported"),
    };
}

pub fn deinit(_: *Process) void {}

/// Append `arg` to a UTF-8 command line, quoting/escaping it according to the
/// parsing rules used by `CommandLineToArgvW` and the MSVC CRT.
fn appendWindowsArg(allocator: Allocator, list: *std.ArrayList(u8), arg: []const u8) !void {
    var needs_quotes = arg.len == 0;
    for (arg) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '"') {
            needs_quotes = true;
            break;
        }
    }

    if (needs_quotes) try list.append(allocator, '"');

    var backslashes: usize = 0;
    for (arg) |ch| {
        switch (ch) {
            '\\' => backslashes += 1,
            '"' => {
                // Backslashes before a quote must be doubled, plus one to escape it.
                try list.appendNTimes(allocator, '\\', backslashes * 2 + 1);
                try list.append(allocator, '"');
                backslashes = 0;
            },
            else => {
                if (backslashes > 0) {
                    try list.appendNTimes(allocator, '\\', backslashes);
                    backslashes = 0;
                }
                try list.append(allocator, ch);
            },
        }
    }

    if (needs_quotes) {
        // Trailing backslashes must be doubled so they do not escape the quote.
        try list.appendNTimes(allocator, '\\', backslashes * 2);
        try list.append(allocator, '"');
    } else if (backslashes > 0) {
        try list.appendNTimes(allocator, '\\', backslashes);
    }
}

fn startWindows(
    io: std.Io,
    arina: Allocator,
    options: StartOptions,
) !Process {
    var process: Process = .{ .id = win32fnd.INVALID_HANDLE_VALUE };

    var startup_info_ex = std.mem.zeroes(win32thread.STARTUPINFOEXW);
    startup_info_ex.StartupInfo.cb = @sizeOf(win32thread.STARTUPINFOEXW);

    if (options.pty) |_pty| {
        var bytes_required: usize = 0;
        // ignored because it always fails
        _ = win32thread.InitializeProcThreadAttributeList(null, 1, 0, &bytes_required);

        const buffer = try arina.alloc(u8, bytes_required);

        startup_info_ex.lpAttributeList = @ptrCast(buffer.ptr);

        if (win32thread.InitializeProcThreadAttributeList(startup_info_ex.lpAttributeList, 1, 0, &bytes_required) == 0) {
            return error.InitializeProcThreadAttributeListFailed;
        }

        if (win32thread.UpdateProcThreadAttribute(
            startup_info_ex.lpAttributeList,
            0,
            win32thread.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
            _pty.h_pesudo_console,
            @sizeOf(win32con.HPCON),
            null,
            null,
        ) == 0) {
            return error.UpdateProcThreadAttributeFailed;
        }
        process.stdin = .{
            .handle = _pty.master_write,
            .flags = .{ .nonblocking = false },
        };
        process.stdout = .{
            .handle = _pty.master_read,
            .flags = .{ .nonblocking = false },
        };
        process.stderr = .{
            .handle = _pty.master_read,
            .flags = .{ .nonblocking = false },
        };
    }

    var proc_info = std.mem.zeroes(win32thread.PROCESS_INFORMATION);

    const path = try findPathAlloc(io, options.environ_map, arina, options.exe_path) orelse options.exe_path;

    const pathW = try utf8ToUtf16LeAllocZ(arina, path);

    // Build the command line: the program name first, then the extra args.
    // `CreateProcessW` takes a single string, so each element must be quoted.
    var cmd_line_utf8: std.ArrayList(u8) = .empty;
    try appendWindowsArg(arina, &cmd_line_utf8, path);
    for (options.exe_args) |arg| {
        try cmd_line_utf8.append(arina, ' ');
        try appendWindowsArg(arina, &cmd_line_utf8, arg);
    }
    const cmd_line = try utf8ToUtf16LeAllocZ(arina, cmd_line_utf8.items);

    const cwd = if (options.cwd_path) |cwd_path| (try utf8ToUtf16LeAllocZ(arina, cwd_path)).ptr else null;

    var env_block: ?*anyopaque = null;

    var env16 = std.ArrayList(u16).empty;
    var it = options.environ_map.iterator();

    while (it.next()) |e| {
        const key16 = try utf8ToUtf16LeAlloc(arina, e.key_ptr.*);
        try env16.appendSlice(arina, key16);

        try env16.append(arina, '=');

        const value16 = try utf8ToUtf16LeAlloc(arina, e.value_ptr.*);
        try env16.appendSlice(arina, value16);

        try env16.append(arina, 0);
    }
    try env16.appendNTimes(arina, 0, 2);

    env_block = env16.items.ptr;

    const creation_flags = win32thread.PROCESS_CREATION_FLAGS{
        .EXTENDED_STARTUPINFO_PRESENT = @intFromBool(options.pty != null),
        .CREATE_UNICODE_ENVIRONMENT = 1,
    };

    const rc = win32thread.CreateProcessW(
        pathW.ptr,
        cmd_line.ptr,
        null,
        null,
        0,
        creation_flags,
        env_block,
        cwd,
        &startup_info_ex.StartupInfo,
        &proc_info,
    );

    if (rc == 0) {
        return error.CreateProcessFailed;
    }

    if (proc_info.hProcess) |hp| {
        process.id = hp;
    } else {
        return error.CreateProcessFailed;
    }

    return process;
}

fn terminateWindows(self: *Process) void {
    _ = win32thread.TerminateProcess(self.id, 0);
}

fn waitWindows(self: *const Process, block: bool) !WaitResult {
    const err = win32thread.WaitForSingleObject(
        self.id,
        if (block) std.math.maxInt(u32) else 0,
    );

    switch (err) {
        .NO_ERROR => {
            var exit_code: u32 = 0;

            const ret = win32thread.GetExitCodeProcess(self.id, &exit_code);

            if (ret == 0)
                return error.GetProcessExitCodeFailed;

            return .{ .ended = @intCast(exit_code) };
        },
        .WAIT_TIMEOUT => return .running,
        .WAIT_FAILED => return error.WaitFailed,
        else => return error.Unexpected,
    }
}

fn startLinux(
    io: std.Io,
    arina: Allocator,
    options: StartOptions,
) !Process {
    var process: Process = .{ .id = 0 };

    const path_absolute = try findPathAlloc(io, options.environ_map, arina, options.exe_path) orelse options.exe_path;

    // build zero-terminated paths
    var pathZbuf: [std.fs.max_path_bytes]u8 = undefined;
    const pathZlen = @min(path_absolute.len, pathZbuf.len - 1);
    @memcpy(pathZbuf[0..pathZlen], path_absolute[0..pathZlen]);
    pathZbuf[pathZlen] = 0;
    const pathZptr = pathZbuf[0..pathZlen :0].ptr;

    // argv[0] is the program name; the caller-provided args follow it.
    var argZptrs: []?[*:0]u8 = try arina.alloc(?[*:0]u8, options.exe_args.len + 2);
    argZptrs[0] = pathZptr;
    for (options.exe_args, 0..) |arg, i| {
        const buf = try arina.allocSentinel(u8, arg.len, 0);
        @memcpy(buf, arg);
        argZptrs[i + 1] = buf.ptr;
    }
    argZptrs[options.exe_args.len + 1] = null;

    const envZ: [*:null]const ?[*:0]u8 = envz: {
        var it = options.environ_map.iterator();
        var i: usize = 0;
        while (it.next()) |_| : (i += 1) {}
        var envSentinel = try arina.allocSentinel(?[*:0]u8, i, null);
        it = options.environ_map.iterator();
        i = 0;
        while (it.next()) |entry| : (i += 1) {
            envSentinel[i] = try std.fmt.allocPrintSentinel(
                arina,
                "{s}={s}",
                .{ entry.key_ptr.*, entry.value_ptr.* },
                0,
            );
        }
        break :envz envSentinel.ptr;
    };

    const cwdZ: ?[*:0]const u8 = if (options.cwd_path) |cwd_path| blk: {
        if (std.mem.indexOfScalar(u8, cwd_path, 0) != null) return error.BadPathName;
        const buf = try arina.allocSentinel(u8, cwd_path.len, 0);
        @memcpy(buf, cwd_path);
        break :blk buf.ptr;
    } else null;

    var err_pipe: [2]posix.fd_t = undefined;
    switch (linux.errno(linux.pipe2(&err_pipe, .{ .CLOEXEC = true }))) {
        .SUCCESS => {},
        .MFILE, .NFILE, .NOMEM => return error.SystemResources,
        else => return error.PipeFailed,
    }

    const pid: isize = @bitCast(linux.fork());

    if (pid < 0) {
        _ = linux.close(err_pipe[0]);
        _ = linux.close(err_pipe[1]);
        return error.ForkFailed;
    }

    if (pid != 0) {
        _ = linux.close(err_pipe[1]);

        var errno_bytes: [4]u8 = undefined;
        var total_read: usize = 0;
        while (total_read < errno_bytes.len) {
            const n = linux.read(
                err_pipe[0],
                errno_bytes[total_read..].ptr,
                errno_bytes.len - total_read,
            );
            switch (linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) break;
                    total_read += n;
                },
                .INTR => continue,
                else => break,
            }
        }
        _ = linux.close(err_pipe[0]);

        if (total_read == errno_bytes.len) {
            const child_pid: posix.pid_t = @truncate(pid);
            var status: i32 = 0;
            while (linux.errno(linux.waitpid(child_pid, &status, 0)) == .INTR) {}
            if (options.pty) |p| _ = linux.close(p.slave);
            const child_err: linux.E = @fromBackingInt(@intCast(std.mem.readInt(u32, &errno_bytes, .little)));
            return errnoToStartError(child_err);
        }

        if (options.pty) |p| {
            process.stdin = .{ .handle = p.master, .flags = .{ .nonblocking = true } };
            process.stdout = .{ .handle = p.master, .flags = .{ .nonblocking = true } };
            process.stderr = .{ .handle = p.master, .flags = .{ .nonblocking = true } };
            _ = linux.close(p.slave);
        }
        process.id = @truncate(pid);
        return process;
    }

    _ = linux.close(err_pipe[0]);

    var err_fd = err_pipe[1];
    if (err_fd <= 2) {
        const duped = linux.fcntl(err_fd, linux.F.DUPFD_CLOEXEC, @as(usize, 3));
        if (linux.errno(duped) == .SUCCESS) {
            _ = linux.close(err_fd);
            err_fd = @intCast(duped);
        }
    }

    if (cwdZ) |cwd| {
        while (true) {
            const err = linux.errno(linux.chdir(cwd));
            switch (err) {
                .SUCCESS => break,
                .INTR => continue,
                else => writeErrPipeAndExit(err_fd, err, 1),
            }
        }
    }

    // TODO: implement macOS syscalls
    _ = linux.setsid();
    if (options.pty) |p| {
        _ = linux.ioctl(p.slave, 0x540E, @as(usize, 0));

        _ = linux.dup2(p.slave, linux.STDIN_FILENO);
        _ = linux.dup2(p.slave, linux.STDOUT_FILENO);
        _ = linux.dup2(p.slave, linux.STDERR_FILENO);

        _ = linux.close(p.master);
        _ = linux.close(p.slave);
    }

    const ret = linux.execve(pathZptr, @ptrCast(argZptrs.ptr), envZ);
    writeErrPipeAndExit(err_fd, linux.errno(ret), 127);
}

const LinuxStartError = error{
    FileNotFound,
    NotDir,
    AccessDenied,
    NameTooLong,
    SymLinkLoop,
    SystemResources,
    FileSystem,
    IsDir,
    InvalidExe,
    Unexpected,
};

fn errnoToStartError(err: linux.E) LinuxStartError {
    return switch (err) {
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ACCES, .PERM => error.AccessDenied,
        .NAMETOOLONG => error.NameTooLong,
        .LOOP => error.SymLinkLoop,
        .NOMEM, .AGAIN => error.SystemResources,
        .IO => error.FileSystem,
        .ISDIR => error.IsDir,
        .NOEXEC => error.InvalidExe,
        else => error.Unexpected,
    };
}

fn writeErrPipeAndExit(fd: posix.fd_t, err: linux.E, exit_code: i32) noreturn {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, @intCast(@backingInt(err)), .little);
    var written: usize = 0;
    while (written < buf.len) {
        const n = linux.write(fd, buf[written..].ptr, buf.len - written);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break;
                written += n;
            },
            .INTR => continue,
            else => break,
        }
    }
    _ = linux.close(fd);
    linux.exit(exit_code);
}

fn terminatePosix(self: *Process) void {
    posix.kill(self.id, posix.SIG.KILL) catch |err| switch (err) {
        error.PermissionDenied, error.ProcessNotFound => {},
        else => unreachable,
    };
}

fn waitLinux(self: *const Process, block: bool) !WaitResult {
    var status: u32 = 0;
    const res = linux.waitpid(
        self.id,
        @ptrCast(&status),
        if (!block) linux.W.NOHANG else 0,
    );

    const err = posix.errno(res);

    if (err != .SUCCESS)
        return error.WaitFailed;

    if (res == 0)
        return .running;

    return .{ .ended = @intCast(linux.W.EXITSTATUS(status)) };
}

fn findPathAlloc(
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    allocator: Allocator,
    exe: []const u8,
) !?[]const u8 {
    const sep = std.fs.path.sep;
    const delimiter = std.fs.path.delimiter;

    if (std.fs.path.isAbsolute(exe) or std.mem.indexOfAny(u8, exe, "/\\") != null)
        return try allocator.dupe(u8, exe);

    if (std.mem.containsAtLeastScalar(u8, exe, 1, sep)) return exe;

    const suffix =
        if (os == .windows and !std.mem.endsWith(u8, exe, ".exe"))
            ".exe"
        else
            "";

    const PATH = environ_map.get("PATH") orelse return null;

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.mem.tokenizeScalar(u8, PATH, delimiter);

    while (it.next()) |search_path| {
        const full_path = try std.fmt.bufPrint(&path_buf, "{s}{c}{s}{s}", .{ search_path, sep, exe, suffix });
        path_buf[full_path.len] = 0;
        const file = std.Io.Dir.cwd().openFile(io, full_path, .{}) catch |err| {
            switch (err) {
                error.FileNotFound, error.AccessDenied => continue,
                else => return err,
            }
        };
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .directory and (os == .windows or @backingInt(stat.permissions) & 0o0111 != 0)) {
            return try allocator.dupe(u8, full_path);
        }
    }

    return null;
}

pub fn setEnvVar(self: *Process, allocator: Allocator, name: []const u8, value: []const u8) !void {
    if (self.env_map == null) {
        self.env_map = .init(allocator);
    }
    try self.env_map.?.put(name, value);
}

pub fn unsetEvnVar(self: *Process, name: []const u8) void {
    if (self.env_map) |*map| {
        map.orderedRemove(name);
    }
}

test Process {
    var map = try std.testing.environ
        .createMap(std.testing.allocator);
    defer map.deinit();

    var child = try Process.start(std.testing.io, std.testing.allocator, .{
        .exe_path = if (os == .windows) "cmd" else "bash",
        .environ_map = &map,
    });
    defer child.deinit();

    try std.testing.expectEqual(.running, try child.wait(false));

    child.terminate();

    try std.testing.expect(try child.wait(true) == .ended);
}

test "Process + Pty" {
    var pty: Pty = try .open(.{
        .size = .{ .height = 100, .width = 100 },
    });
    defer pty.close();

    var map = try std.testing.environ
        .createMap(std.testing.allocator);
    defer map.deinit();

    var child = try Process.start(std.testing.io, std.testing.allocator, .{
        .exe_path = if (os == .windows) "cmd" else "bash",
        .environ_map = &map,
    });
    defer child.deinit();

    try std.testing.expectEqual(.running, try child.wait(false));

    child.terminate();

    try std.testing.expect(try child.wait(true) == .ended);
}

test "Process passes exe_args" {
    var map = try std.testing.environ
        .createMap(std.testing.allocator);
    defer map.deinit();

    const args: []const []const u8 = if (os == .windows)
        &.{ "/c", "exit 3" }
    else
        &.{ "-c", "exit 3" };

    var child = try Process.start(std.testing.io, std.testing.allocator, .{
        .exe_path = if (os == .windows) "cmd" else "bash",
        .exe_args = args,
        .environ_map = &map,
    });
    defer child.deinit();

    try std.testing.expectEqual(
        Process.WaitResult{ .ended = 3 },
        try child.wait(true),
    );
}

test "Process passes cwd_path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var map = try std.testing.environ.createMap(std.testing.allocator);
    defer map.deinit();

    const args: []const []const u8 = if (os == .windows)
        &.{ "/c", "type nul > cwd_marker.txt" }
    else
        &.{ "-c", ": > cwd_marker.txt" };

    var child = try Process.start(std.testing.io, std.testing.allocator, .{
        .exe_path = if (os == .windows) "cmd" else "bash",
        .exe_args = args,
        .cwd_path = tmp_path,
        .environ_map = &map,
    });
    defer child.deinit();

    try std.testing.expectEqual(
        Process.WaitResult{ .ended = 0 },
        try child.wait(true),
    );

    const marker = try tmp.dir.openFile(std.testing.io, "cwd_marker.txt", .{});
    marker.close(std.testing.io);
}

test "Process + Pty passes cwd_path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var pty: Pty = try .open(.{
        .size = .{ .height = 100, .width = 100 },
    });
    defer pty.close();

    var map = try std.testing.environ.createMap(std.testing.allocator);
    defer map.deinit();

    const args: []const []const u8 = if (os == .windows)
        &.{ "/c", "type nul > pty_cwd_marker.txt" }
    else
        &.{ "-c", ": > pty_cwd_marker.txt" };

    var child = try Process.start(std.testing.io, std.testing.allocator, .{
        .exe_path = if (os == .windows) "cmd" else "bash",
        .exe_args = args,
        .cwd_path = tmp_path,
        .pty = pty,
        .environ_map = &map,
    });
    defer child.deinit();

    try std.testing.expectEqual(
        Process.WaitResult{ .ended = 0 },
        try child.wait(true),
    );

    const marker = try tmp.dir.openFile(std.testing.io, "pty_cwd_marker.txt", .{});
    marker.close(std.testing.io);
}

test "Process fails with nonexistent or non-directory cwd_path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    const file = try tmp.dir.createFile(std.testing.io, "not_a_dir", .{});
    file.close(std.testing.io);

    const missing_path = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "missing" });
    defer std.testing.allocator.free(missing_path);

    const file_path = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "not_a_dir" });
    defer std.testing.allocator.free(file_path);

    var map = try std.testing.environ.createMap(std.testing.allocator);
    defer map.deinit();

    const exe = if (os == .windows) "cmd" else "bash";
    const args: []const []const u8 = if (os == .windows)
        &.{ "/c", "exit 0" }
    else
        &.{ "-c", "exit 0" };

    const missing_res = Process.start(std.testing.io, std.testing.allocator, .{
        .exe_path = exe,
        .exe_args = args,
        .cwd_path = missing_path,
        .environ_map = &map,
    });
    if (os == .windows) {
        try std.testing.expectError(error.CreateProcessFailed, missing_res);
    } else {
        try std.testing.expectError(error.FileNotFound, missing_res);
    }

    const file_res = Process.start(std.testing.io, std.testing.allocator, .{
        .exe_path = exe,
        .exe_args = args,
        .cwd_path = file_path,
        .environ_map = &map,
    });
    if (os == .windows) {
        try std.testing.expectError(error.CreateProcessFailed, file_res);
    } else {
        try std.testing.expectError(error.NotDir, file_res);
    }
}

const std = @import("std");
const win32 = @import("win32");
const builtin = @import("builtin");

const posix = std.posix;
const linux = std.os.linux;

const win32con = win32.system.console;
const win32fnd = win32.foundation;
const win32thread = win32.system.threading;

const Pty = @import("zerotty").system.pty.Pty;

const File = std.Io.File;
const Allocator = std.mem.Allocator;

const os = builtin.os.tag;

const utf8ToUtf16LeAlloc = std.unicode.utf8ToUtf16LeAlloc;
const utf8ToUtf16LeAllocZ = std.unicode.utf8ToUtf16LeAllocZ;
