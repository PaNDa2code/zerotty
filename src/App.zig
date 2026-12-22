const std = @import("std");
const builtin = @import("builtin");
const os_tag = builtin.os.tag;

const zerotty = @import("zerotty");
const color = zerotty.terminal.color;
const Platform = zerotty.system.platform.Platform;
const font = zerotty.font;
const Engine = zerotty.terminal.Engine;
const Session = zerotty.terminal.Session;
const AssetsManager = zerotty.AssetsManager;
const TextInstance = zerotty.renderer.vertex.TextInstance;
const Renderer = zerotty.renderer.Renderer;
const Config = zerotty.config.Config;

const InputHandler = @import("InputHandler.zig");

const App = @This();

const log = std.log.scoped(.App);

config: Config,

io: std.Io,
allocator: std.mem.Allocator,

// io_event_loop: myio.EventLoop,

platform: Platform,
renderer: Renderer,

buffers: [1][]u8,
session: Session,
terminal: *Engine,

cell_width: u32,
cell_height: u32,

/// Loaded faces, index 0 is the primary face and defines the grid. The
/// fallbacks are walked per glyph by `resolveGlyph`.
font_faces: []font.Font,
/// Backing buffers for `font_faces`, indexed identically. Borrowed from the
/// asset archive and kept alive for the whole app lifetime.
font_face_data: [][]const u8,

pending_font_size: ?u32 = null,

/// CPU-side mirror of the per-cell background color texture
/// (rows * cols * 4 RGBA8 bytes). Refreshed every frame, mirroring
/// the per-frame regeneration of the text instance list.
bg_color_data: std.ArrayList(u8) = .empty,

io_batch: std.Io.Batch,

const min_font_size: u32 = 20;
const max_font_size: u32 = 96;
const font_size_step: u32 = 4;

/// Fallback chain, primary first. Each entry is an asset path; faces are
/// resolved left-to-right so the first font that covers a codepoint wins.
const font_assets = [_][]const u8{
    "fonts/JetBrainsMonoNerdFont-Regular.ttf",
    "fonts/NotoSansSymbols2-Regular.ttf",
    "fonts/NotoSansMath-Regular.ttf",
    "fonts/NotoEmoji-Regular.ttf",
};

const ResolvedGlyph = struct {
    face: usize,
    glyph: u32,
};

/// Loads every face in `font_assets` at `pixel_size`. The returned slices are
/// owned by the caller and must be released with `freeFaces`.
fn loadFaces(allocator: std.mem.Allocator, pixel_size: f32) !struct {
    faces: []font.Font,
    data: [][]const u8,
} {
    const data = try allocator.alloc([]const u8, font_assets.len);
    errdefer allocator.free(data);

    const faces = try allocator.alloc(font.Font, font_assets.len);
    errdefer allocator.free(faces);

    var loaded: usize = 0;
    errdefer for (faces[0..loaded]) |*face| face.deinit();

    for (font_assets, 0..) |path, i| {
        const asset = try AssetsManager.instance.get(path);
        data[i] = try asset.fixedBuffer();

        faces[i] = try font.Font.init(data[i]);
        faces[i].setSize(pixel_size);
        loaded += 1;
    }

    return .{ .faces = faces, .data = data };
}

fn bellAction(_app: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(_app));
    app.platform.current_window.?.requistAttention();
}

pub fn init(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    cli_args: zerotty.cli_args.CliArgs,
) !App {
    AssetsManager.instance =
        if (builtin.mode == .small)
            try .decompressAndInit(
                allocator,
                AssetsManager.assets_archive,
            )
        else
            .initFromTar(
                AssetsManager.assets_tar,
            );

    const config: Config = if (cli_args.no_config)
        .{}
    else
        zerotty.config.getConfig(io, environ_map, allocator, cli_args.config) catch |err| blk: {
            log.err("getConfig: {} -- using the default config", .{err});
            break :blk Config{};
        };

    const loaded_fonts = try loadFaces(allocator, @floatFromInt(config.font_size));

    const metrics = loaded_fonts.faces[0].cellMetrics();
    const cell_width: u32 = metrics.cell_width;
    const cell_height: u32 = metrics.cell_height;

    var platform = Platform.init(allocator);

    const initial_width = 800;
    const initial_height = 600;

    try platform.createWindow(.{
        .title = "zerotty",
        .height = initial_height,
        .width = initial_width,
        .opacity = config.window_opacity,
    });

    const initial_cols = initial_width / cell_width;
    const initial_rows = initial_height / cell_height;

    const renderer = try Renderer.init(
        allocator,
        try platform.getWindowNativeHandles(),
        .{},
        .{
            .surface_height = initial_height,
            .surface_width = initial_width,
            .grid_rows = initial_rows,
            .grid_cols = initial_cols,
            .cell_width = cell_width,
            .cell_height = cell_height,
            .baseline = metrics.baseline,
        },
    );

    const default_shell_path = switch (os_tag) {
        .linux => blk: {
            const s = environ_map.get("SHELL") orelse "";
            break :blk if (s.len == 0) "/bin/sh" else s;
        },
        .windows => environ_map.get("COMSPEC") orelse "C:\\Windows\\System32\\cmd.exe",
        else => @compileError("Not supported"),
    };

    const exe_path = default_shell_path;

    const cmd_flag = if (os_tag == .windows) "/c" else "-c";
    var cmd_args: [2][]const u8 = undefined;

    const exe_args: []const []const u8 = if (cli_args.command) |c| blk: {
        cmd_args = .{ cmd_flag, c };
        break :blk &cmd_args;
    } else &.{};

    var session = try Session.init(
        io,
        environ_map,
        allocator,
        exe_path,
        cli_args.cwd,
        exe_args,
        @intCast(initial_rows),
        @intCast(initial_cols),
    );
    errdefer session.deinit();

    const terminal = try Engine.init(allocator, .{
        .rows = initial_rows,
        .cols = initial_cols,
        .fg_color = config.fg_color,
        .bg_color = config.bg_color,
    });
    errdefer terminal.deinit();

    const buf = try allocator.alloc(u8, 64 * 1024);
    errdefer allocator.free(buf);

    const storage = try allocator.alloc(std.Io.Operation.Storage, 1);
    errdefer allocator.free(storage);
    const batch = std.Io.Batch.init(storage);

    return .{
        .config = config,

        .io = io,
        .allocator = allocator,

        .platform = platform,
        .renderer = renderer,

        .buffers = .{buf},
        .session = session,
        .terminal = terminal,

        .cell_width = cell_width,
        .cell_height = cell_height,

        .font_faces = loaded_fonts.faces,
        .font_face_data = loaded_fonts.data,

        .io_batch = batch,
    };
}

fn applyFontSize(
    self: *App,
    cache: *font.Cache,
    new_size: u32,
) !void {
    for (self.font_faces, 0..) |*face, i| {
        face.deinit();
        face.* = try font.Font.init(self.font_face_data[i]);
        face.setSize(@floatFromInt(new_size));
    }

    cache.deinit();
    cache.* = font.Cache.init(self.allocator);

    // try self.renderer.resetGlyphCache();

    self.config.font_size = new_size;

    const metrics = self.font_faces[0].cellMetrics();
    self.cell_width = metrics.cell_width;
    self.cell_height = metrics.cell_height;

    self.renderer.settings.cell_width = self.cell_width;
    self.renderer.settings.cell_height = self.cell_height;
    self.renderer.settings.baseline = metrics.baseline;

    const window = self.platform.current_window.?;
    const cols = @max(1, window.width / self.cell_width);
    const rows = @max(1, window.height / self.cell_height);

    try self.terminal.grid.resizeVisable(self.allocator, rows, cols);
}

/// Walks `font_faces` in order and returns the first face that has a glyph for
/// `codepoint`. Falls back to the primary face's `.notdef` when nothing covers
/// it, so the cache still gets a stable key.
fn resolveGlyph(self: *const App, codepoint: u21) ResolvedGlyph {
    for (self.font_faces, 0..) |*face, i| {
        const glyph = face.glyphIndexForCodepoint(codepoint);
        if (glyph != 0) return .{ .face = i, .glyph = glyph };
    }
    return .{ .face = 0, .glyph = 0 };
}

pub fn run(self: *App) !void {
    self.terminal.emulator.bell_action_data = self;
    self.terminal.emulator.bell_action_callback = bellAction;

    var running = true;

    var frame_tik = std.Io.Timestamp.zero;
    var frames: usize = 0;

    var cursor_tik = std.Io.Timestamp.zero;

    var cache = font.Cache.init(self.allocator);
    defer cache.deinit();

    var blink_on = true;

    _ = self.io_batch.add(.{
        .file_read_streaming = .{
            .file = self.session.pty.readFile(),
            .data = self.buffers[0..],
        },
    });

    while (running) {
        try self.platform.pollEvents();
        const events_queue = self.platform.eventQueue();

        var reads: usize = 0;

        const zero_timeout: std.Io.Timeout = .{
            .duration = .{
                .raw = .fromNanoseconds(0),
                .clock = .awake,
            },
        };

        while (reads < 4) : (reads += 1) {
            self.io_batch.awaitConcurrent(self.io, zero_timeout) catch |err| switch (err) {
                error.Timeout => break,
                error.Canceled => return,
                else => return err,
            };

            const completion = self.io_batch.next() orelse break;

            const n = completion.result.file_read_streaming catch |err| switch (err) {
                error.InputOutput, error.EndOfStream => {
                    running = false;
                    break;
                },
                else => return err,
            };

            log.debug("pty bytes = {b64}", .{self.buffers[0][0..n]});
            self.terminal.feed(self.buffers[0][0..n]);

            // VT only queues reply bytes (e.g. CPR). Writing them is the
            // system layer's job, just like writing keystrokes.
            const reply = self.terminal.takeReply();
            if (reply.len != 0) {
                var sink = self.inputSink();
                try sink.sink.write(self.io, reply);
            }

            self.io_batch.addAt(completion.index, .{
                .file_read_streaming = .{
                    .file = self.session.pty.readFile(),
                    .data = self.buffers[0..],
                },
            });
        }

        const shell_exit =
            try self.session.shell.wait(false);

        if (shell_exit == .ended) break;

        while (events_queue.pop()) |event| {
            log.debug("event: {f}", .{event});

            switch (event) {
                .close => {
                    running = false;
                    break;
                },
                .resize => |size| {
                    try self.renderer.resize(
                        size.width,
                        size.height,
                    );
                    const cols = @max(1, size.width / self.cell_width);
                    const rows = @max(1, size.height / self.cell_height);

                    try self.session.resize(
                        @intCast(rows),
                        @intCast(cols),
                    );

                    try self.terminal.grid.resizeVisable(self.allocator, rows, cols);
                },
                .input => |input_event| {
                    var sink = self.inputSink();
                    try InputHandler.handle(&sink.sink, self.io, input_event);

                    if (self.pending_font_size) |new_size| {
                        self.pending_font_size = null;
                        if (new_size != self.config.font_size)
                            try self.applyFontSize(&cache, new_size);
                    }

                    blink_on = true;
                    cursor_tik = .now(self.io, .real);
                },
                else => {},
            }
        }

        var instance_list: std.ArrayList(TextInstance) = .empty;
        defer instance_list.deinit(self.allocator);

        var pixels_pool: std.ArrayList(u8) = .empty;
        defer pixels_pool.deinit(self.allocator);

        const grid_cols = self.terminal.grid.rows_width;
        const grid_rows = self.terminal.grid.visable_rows;
        const bg_bytes = grid_cols * grid_rows * 4;

        if (self.bg_color_data.items.len != bg_bytes) {
            self.bg_color_data.clearRetainingCapacity();
            try self.bg_color_data.resize(self.allocator, bg_bytes);
        }

        var grid_iter = self.terminal.grid.iterator();

        const cur = self.terminal.grid.cursorPos();
        const shape = self.terminal.emulator.cursor_style.shape;

        const cursor_on = self.terminal.emulator.cursor_visible and
            (!self.terminal.emulator.cursor_style.blink or blink_on);

        var cursor_color = self.terminal.emulator.cursor_style.color;

        while (grid_iter.next()) |item| {
            if (item.cell.unicode == 0 or item.cell.unicode == ' ')
                continue;

            var fg_color = item.cell.fg_color;
            var bg_color = item.cell.bg_color;

            if (cursor_on and shape == .block and
                item.x == cur.x and item.y == cur.y)
            {
                fg_color = item.cell.bg_color;
                bg_color = item.cell.fg_color;

                cursor_color = bg_color;
            }

            try addInstance(
                self,
                &cache,
                &pixels_pool,
                &instance_list,
                @intCast(item.cell.unicode),
                item.x,
                item.y,
                fg_color,
                bg_color,
            );
        }

        try self.terminal.grid.fillBackgroundColors(self.bg_color_data.items);

        if (shape == .block and cursor_on) {
            const idx = (cur.x + cur.y * self.terminal.grid.rows_width) * 4;
            self.bg_color_data.items[idx] = cursor_color.r;
            self.bg_color_data.items[idx + 1] = cursor_color.g;
            self.bg_color_data.items[idx + 2] = cursor_color.b;
            self.bg_color_data.items[idx + 3] = cursor_color.a;
        } else if (cursor_on) {
            const lower_eighth_block = 0x2581;
            const vertical_bar = 0x258F;

            const unicode: u21 = switch (shape) {
                .bar => vertical_bar,
                .underline => lower_eighth_block,
                else => unreachable,
            };

            try addInstance(
                self,
                &cache,
                &pixels_pool,
                &instance_list,
                unicode,
                cur.x,
                cur.y,
                cursor_color,
                self.terminal.emulator.current_style.bg_color,
            );
        }

        const scene: zerotty.renderer.Scene = .{
            .clear_color = self.config.bg_color,
            .cell_metrics = .{
                .cell_width = @intCast(self.cell_width),
                .cell_height = @intCast(self.cell_height),
                .baseline = @intCast(self.renderer.settings.baseline),
            },
            .grid_size = .{
                .rows = @intCast(grid_rows),
                .cols = @intCast(grid_cols),
            },
            .instances = instance_list.items,
            .background = self.bg_color_data.items,
            .damage = .full,
            .glyph_upload = .{
                .entries = cache.new_added_entries.items,
                .bitmaps = pixels_pool.items,
            },
        };

        _ = try self.renderer.render(scene);
        cache.new_added_entries.clearRetainingCapacity();

        frames += 1;

        const frame_diff = frame_tik.untilNow(self.io, .real);

        if (frame_diff.nanoseconds >= std.time.ns_per_s) {
            const window_title = self.terminal.emulator.title[0..self.terminal.emulator.title_len];

            const secands = @as(f64, @floatFromInt(frame_diff.nanoseconds)) * (1.0 / @as(comptime_float, std.time.ns_per_s));
            const fps = @as(f64, @floatFromInt(frames)) / secands;

            var buf: [255]u8 = undefined;
            const title = try std.fmt.bufPrintSentinel(buf[0 .. buf.len - 1], "{s} - FPS: {:.02}", .{ window_title, fps }, 0);
            try self.platform.current_window.?.setTitle(buf[0..title.len]);

            frames = 0;
            frame_tik = .now(self.io, .real);
        }

        const cursor_diff = cursor_tik.untilNow(self.io, .real);

        if (cursor_diff.nanoseconds >= std.time.ns_per_s) {
            blink_on = !blink_on;
            cursor_tik = .now(self.io, .real);
        }

        // if (self.terminal.emulator.title_updated) {
        //     const window_title = self.terminal.emulator.title[0..self.terminal.emulator.title_len];
        //     try self.platform.current_window.?.setTitle(window_title);
        //
        //     self.terminal.emulator.title_updated = false;
        // }
    }
}

pub fn deinit(self: *App) void {
    self.renderer.deinit();
    self.platform.deinit();
    self.terminal.deinit();
    self.session.deinit();
    self.allocator.free(self.buffers[0]);
    // self.io_event_loop.deinit(self.allocator);
    self.bg_color_data.deinit(self.allocator);

    self.io_batch.cancel(self.io);
    self.allocator.free(self.io_batch.storage);

    for (self.font_faces) |*face| face.deinit();
    self.allocator.free(self.font_faces);
    self.allocator.free(self.font_face_data);

    AssetsManager.instance.deinit();
}

fn addInstance(
    self: *App,
    cache: *font.Cache,
    pixels_pool: *std.ArrayList(u8),
    instance_list: *std.ArrayList(TextInstance),
    unicode: u21,
    x: usize,
    y: usize,
    fg: color.RGBA,
    bg: color.RGBA,
) !void {
    const resolved = self.resolveGlyph(@intCast(unicode));

    const glyph_id = font.GlyphID{
        .font = @fromBackingInt(@intCast(@as(u32, @intCast(resolved.face)))),
        .index = @fromBackingInt(@intCast(resolved.glyph)),
    };
    const glyph_entry =
        cache.getAtlasEntry(glyph_id) orelse blk: {
            const bmp = try self.font_faces[resolved.face].glyphBitmap(
                self.allocator,
                pixels_pool,
                resolved.glyph,
            );

            // const current_len = pixels_pool.items.len;
            // const align_len = std.mem.alignForward(usize, current_len, 16);
            //
            // if (current_len < align_len)
            //     try pixels_pool.appendNTimes(self.allocator, 0, align_len - current_len);

            var new_atlas: bool = false;

            break :blk try cache.pushEntry(
                glyph_id,
                @intCast(bmp.width),
                @intCast(bmp.height),
                @intCast(bmp.off_x),
                @intCast(bmp.off_y),
                &new_atlas,
            );
        };

    try instance_list.append(self.allocator, .{
        .p_postion = (@as(u32, @intCast(y)) & 0xFFFF) | (@as(u32, @intCast(x)) << 16),
        .p_glyph_entry = @as(*const @TypeOf(instance_list.items[0].p_glyph_entry), @ptrCast(&glyph_entry.toInt())).*,
        .fg_color = fg,
        .bg_color = bg,
    });
}

/// Build an `InputHandler.Sink` that writes to our PTY and drives the grid.
/// The returned Sink MUST be used synchronously in the same stack frame.
fn inputSink(self: *App) AppSink {
    return .{
        .app = self,
        .sink = .{
            .writeFn = AppSink.write,
            .scrollUpFn = AppSink.scrollUp,
            .scrollDownFn = AppSink.scrollDown,
            .scrollToBottomFn = AppSink.scrollToBottom,
            .pasteFn = AppSink.paste,
            .fontSizeFn = AppSink.changeFontSize,
            .cellMetricsFn = AppSink.cellMetrics,
            .mouseReportModeFn = AppSink.mouseReportMode,
        },
    };
}

/// Concrete `InputHandler.Sink` implementation backed by an `App` pointer.
const AppSink = struct {
    sink: InputHandler.Sink,
    app: *App,

    fn write(sink: *InputHandler.Sink, io: std.Io, data: []const u8) anyerror!void {
        const self: *AppSink = @fieldParentPtr("sink", sink);
        try self.app.session.shell.stdin.?.writeStreamingAll(io, data);
    }
    fn scrollUp(sink: *InputHandler.Sink, lines: u32) void {
        const self: *AppSink = @fieldParentPtr("sink", sink);
        self.app.terminal.grid.scrollUp(lines);
    }
    fn scrollDown(sink: *InputHandler.Sink, lines: u32) void {
        const self: *AppSink = @fieldParentPtr("sink", sink);
        self.app.terminal.grid.scrollDown(lines);
    }
    fn scrollToBottom(sink: *InputHandler.Sink) void {
        const self: *AppSink = @fieldParentPtr("sink", sink);
        self.app.terminal.grid.scrollToBottom();
    }
    fn paste(sink: *InputHandler.Sink, io: std.Io) anyerror!void {
        const self: *AppSink = @fieldParentPtr("sink", sink);
        const str = self.app.platform.clipboard.getString();
        try self.app.session.shell.stdin.?.writeStreamingAll(io, str);
    }
    fn changeFontSize(sink: *InputHandler.Sink, delta: i32) void {
        const self: *AppSink = @fieldParentPtr("sink", sink);
        const current = self.app.config.font_size;
        const new_size =
            if (delta > 0)
                @min(current + font_size_step, max_font_size)
            else
                @max(current - font_size_step, min_font_size);
        self.app.pending_font_size = new_size;
    }
    fn cellMetrics(sink: *InputHandler.Sink) InputHandler.CellMetrics {
        const self: *AppSink = @fieldParentPtr("sink", sink);
        return .{
            .cell_width = self.app.cell_width,
            .cell_height = self.app.cell_height,
            .cols = @intCast(self.app.terminal.grid.rows_width),
            .rows = @intCast(self.app.terminal.grid.visable_rows),
        };
    }
    fn mouseReportMode(sink: *InputHandler.Sink) InputHandler.MouseReportMode {
        const self: *AppSink = @fieldParentPtr("sink", sink);
        return .{
            .tracking = self.app.terminal.emulator.mouse_tracking,
            .sgr = self.app.terminal.emulator.mouse_format_sgr,
        };
    }
};
