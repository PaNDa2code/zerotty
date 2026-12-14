const std = @import("std");
const Grid = @import("Grid.zig");
const root = @import("../root.zig");

pub fn serialize(grid: *const Grid, writer: *std.Io.Writer) !void {
    try writeUsize(writer, grid.rows_width);
    try writeUsize(writer, grid.visable_rows);
    try writeUsize(writer, grid.max_scrollback);
    try writeUsize(writer, grid.scroll_offset);

    try writer.writeInt(u32, grid.bg_color.toInt(), .little);

    try writeUsize(writer, grid.cursor_x);
    try writeUsize(writer, grid.cursor_y);

    try writer.writeByte(@intFromBool(grid.wrap_pending));

    const row_count = grid.rowCount();
    try writeUsize(writer, row_count);
    for (0..row_count) |i| {
        const row = grid.rowAt(i);
        try writeUsize(writer, row.cells.len);
        try writer.writeSliceEndian(root.grid.Cell, row.cells, .little);
        try writer.writeByte(@intFromBool(row.wrapped));
    }
}

pub fn deserialize(grid: *Grid, allocator: std.mem.Allocator, reader: *std.Io.Reader) !void {
    // Start from an empty grid. The caller owns `grid` but may reuse it.
    grid.clear(allocator);

    grid.rows_width = try readUsize(reader);
    grid.visable_rows = try readUsize(reader);
    grid.max_scrollback = try readUsize(reader);
    grid.scroll_offset = try readUsize(reader);

    grid.bg_color = .fromInt(try reader.takeInt(u32, .little));

    grid.cursor_x = try readUsize(reader);
    grid.cursor_y = try readUsize(reader);

    grid.wrap_pending = (try reader.takeByte()) != 0;

    const row_count = try readUsize(reader);

    // Allocate the ring up front. Rows are stored in logical order, so the
    // head stays at zero.
    grid.rows = try allocator.alloc(Grid.RowData, row_count);
    grid.rows_head = 0;
    grid.rows_len = 0;

    errdefer grid.clear(allocator);

    for (0..row_count) |_| {
        const cells_len = try readUsize(reader);
        if (cells_len != grid.rows_width) return error.InvalidGrid;

        const cells = try allocator.alloc(root.grid.Cell, cells_len);
        errdefer allocator.free(cells);
        try reader.readSliceEndian(root.grid.Cell, cells, .little);

        const wrapped = (try reader.takeByte()) != 0;
        grid.rows[grid.rows_len] = .{
            .cells = cells,
            .wrapped = wrapped,
        };
        grid.rows_len += 1;
    }
}

fn writeUsize(writer: *std.Io.Writer, v: usize) !void {
    try writer.writeInt(u64, v, .little);
}

fn readUsize(reader: *std.Io.Reader) !usize {
    const v = try reader.takeInt(u64, .little);
    return std.math.cast(usize, v) orelse error.Overflow;
}
