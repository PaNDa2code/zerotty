const std = @import("std");

const zerotty = @import("zerotty");
const zbench = @import("zbench");

const Engine = zerotty.terminal.Engine;
const color = zerotty.terminal.color;

fn makeCorpus(allocator: std.mem.Allocator, pattern: []const u8, count: usize) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    for (0..count) |_| try list.appendSlice(allocator, pattern);
    return try list.toOwnedSlice(allocator);
}

/// Repeat each pattern enough that the benchmark measures steady-state parsing
/// throughput rather than per-call overhead.
const corpus_repeats = 4096;

/// A line of plain ASCII text with a newline, wrapped to look like normal output.
fn asciiLine(allocator: std.mem.Allocator) ![]const u8 {
    return makeCorpus(
        allocator,
        "the quick brown fox jumps over the lazy dog 0123456789\n",
        corpus_repeats,
    );
}

/// Heavy SGR color changes: one escape sequence per short run of text.
fn sgrPattern(allocator: std.mem.Allocator) ![]const u8 {
    return makeCorpus(
        allocator,
        "\x1b[38;2;255;100;0;48;2;20;30;40mcolored\x1b[0m ",
        corpus_repeats,
    );
}

/// Cursor movement / erase churn, like a full-screen TUI redraw.
fn tuiPattern(allocator: std.mem.Allocator) ![]const u8 {
    return makeCorpus(
        allocator,
        "\x1b[H\x1b[2J\x1b[1;1fstatus\x1b[10;5Hpanel\x1b[2K\x1b[3;3Hvalue=42",
        corpus_repeats,
    );
}

/// Mixed UTF-8 text (multi-byte codepoints exercise the decoder).
fn unicodePattern(allocator: std.mem.Allocator) ![]const u8 {
    return makeCorpus(
        allocator,
        "héllo wörld — ΖηροΤΤΥ 日本語 emoji: 🚀\n",
        corpus_repeats,
    );
}

const grid_rows: u32 = 40;
const grid_cols: u32 = 120;

fn newEngine(allocator: std.mem.Allocator) !*Engine {
    return Engine.init(allocator, .{
        .rows = grid_rows,
        .cols = grid_cols,
        .fg_color = color.RGBA.white,
        .bg_color = color.RGBA.black,
    });
}

/// One zbench case. `engine` and `bytes` are the context; `run` is what zbench
/// times. Reusing the engine across iterations keeps the measurement focused on
/// parsing/emulation rather than setup/teardown.
const Case = struct {
    name: []const u8,
    bytes: []const u8,
    engine: *Engine,

    pub fn run(self: *Case, allocator: std.mem.Allocator) void {
        _ = allocator;
        self.engine.feed(self.bytes);
        _ = self.engine.takeReply();
    }
};

const Size = struct { rows: u32, cols: u32 };

/// Resize case: alternates between two viewport sizes on a populated grid.
///
/// `resizeVisable` is a no-op for identical dimensions, so each iteration flips
/// to the other size. Width changes exercise `Grid.reflow` (re-splitting every
/// logical line, reallocating rows); height changes move rows in/out of
/// scrollback and adjust the cursor.
///
/// Uses `smp_allocator` (real frees) via its own Benchmark instance: an arena
/// would grow without bound across the many row allocations per resize.
const ResizeCase = struct {
    name: []const u8,
    engine: *Engine,
    a: Size,
    b: Size,
    use_a: bool = true,

    pub fn run(self: *ResizeCase, allocator: std.mem.Allocator) void {
        const target = if (self.use_a) self.a else self.b;
        self.use_a = !self.use_a;
        self.engine.grid.resizeVisable(allocator, target.rows, target.cols) catch unreachable;
    }
};

/// Fill an engine with content so resize has real rows to reflow/move.
fn populate(engine: *Engine, bytes: []const u8) void {
    engine.feed(bytes);
    _ = engine.takeReply();
}

pub fn main(init: std.process.Init) !void {
    const stdout = std.Io.File.stdout();
    const allocator = init.arena.allocator();

    var cases = [_]Case{
        .{
            .name = "ascii",
            .bytes = try asciiLine(allocator),
            .engine = try newEngine(allocator),
        },
        .{
            .name = "sgr-color",
            .bytes = try sgrPattern(allocator),
            .engine = try newEngine(allocator),
        },
        .{
            .name = "tui-redraw",
            .bytes = try tuiPattern(allocator),
            .engine = try newEngine(allocator),
        },
        .{
            .name = "unicode",
            .bytes = try unicodePattern(allocator),
            .engine = try newEngine(allocator),
        },
    };
    defer for (&cases) |*case| case.engine.deinit();

    var bench = zbench.Benchmark.init(allocator, .{});
    defer bench.deinit();

    for (&cases) |*case| {
        try bench.addParam(
            case.name,
            @as(*const Case, case),
            .{ .bytes_per_run = case.bytes.len },
        );
    }

    try bench.run(init.io, stdout);

    // --- resize benchmarks ---
    // Real allocator: resize allocates/frees many row buffers per call.
    const resize_allocator = std.heap.smp_allocator;
    const seed = cases[0].bytes; // populated grid: 4096 lines of content

    var resize_cases = [_]ResizeCase{
        .{
            .name = "resize-width",
            .engine = try newEngine(resize_allocator),
            .a = .{ .rows = grid_rows, .cols = grid_cols },
            .b = .{ .rows = grid_rows, .cols = 80 },
        },
        .{
            .name = "resize-height",
            .engine = try newEngine(resize_allocator),
            .a = .{ .rows = grid_rows, .cols = grid_cols },
            .b = .{ .rows = 60, .cols = grid_cols },
        },
        .{
            .name = "resize-both",
            .engine = try newEngine(resize_allocator),
            .a = .{ .rows = grid_rows, .cols = grid_cols },
            .b = .{ .rows = 60, .cols = 80 },
        },
    };
    defer for (&resize_cases) |*c| c.engine.deinit();

    for (&resize_cases) |*c| populate(c.engine, seed);

    // A fresh grid with no scrollback: height changes must allocate/free rows
    // every time instead of recycling scrollback rows.
    const fresh = try newEngine(resize_allocator);
    fresh.grid.max_scrollback = 0;
    defer fresh.deinit();

    var resize_bench = zbench.Benchmark.init(resize_allocator, .{});
    defer resize_bench.deinit();

    for (&resize_cases) |*c| {
        try resize_bench.addParam(
            c.name,
            @as(*const ResizeCase, c),
            .{ .items_per_run = 1 },
        );
    }

    var fresh_case = ResizeCase{
        .name = "resize-height-fresh",
        .engine = fresh,
        .a = .{ .rows = grid_rows, .cols = grid_cols },
        .b = .{ .rows = 60, .cols = grid_cols },
    };
    try resize_bench.addParam(
        "resize-height-fresh",
        @as(*const ResizeCase, &fresh_case),
        .{ .items_per_run = 1 },
    );

    std.debug.print("\nresize benchmarks (alternating sizes):\n", .{});
    try resize_bench.run(init.io, stdout);
}
