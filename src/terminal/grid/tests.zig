const std = @import("std");
const grid = @import("root.zig");
const Grid = grid.Grid;
const Row = grid.Row;
const Cell = grid.Cell;
const RGBA = @import("zerotty").terminal.color.RGBA;

fn charCell(ch: u21) Cell {
    var cell = Cell.default;
    cell.unicode = ch;
    return cell;
}

test "pushRow recycles rows once scrollback is full" {
    const allocator = std.testing.allocator;
    var g = Grid{ .visable_rows = 2, .rows_width = 2, .max_scrollback = 2 };
    defer g.deinit(allocator);

    for (0..6) |i| {
        g.carriageReturn();
        try g.putChar(allocator, charCell(@as(u21, '0') + @as(u21, @intCast(i))));
        try g.linefeed(allocator);
    }

    try std.testing.expectEqual(@as(usize, 4), g.rowCount());
    try std.testing.expectEqual(@as(u32, '5'), g.visibleRow(0).?.cells[0].unicode);
    try std.testing.expectEqual(@as(u32, 0), g.visibleRow(1).?.cells[0].unicode);

    // The two older rows are still in scrollback.
    g.scrollUp(2);
    try std.testing.expectEqual(@as(u32, '3'), g.visibleRow(0).?.cells[0].unicode);
    try std.testing.expectEqual(@as(u32, '4'), g.visibleRow(1).?.cells[0].unicode);
}

test "scroll region rotates rows across the ring wrap" {
    const allocator = std.testing.allocator;
    var g = Grid{ .visable_rows = 4, .rows_width = 2, .max_scrollback = 0 };
    defer g.deinit(allocator);

    for ("abcd", 0..) |ch, i| {
        g.cursor_y = i;
        g.cursor_x = 0;
        try g.putChar(allocator, charCell(ch));
    }

    // Force the ring to wrap once: the oldest row is recycled as a blank row.
    g.cursor_y = 3;
    g.carriageReturn();
    try g.linefeed(allocator);
    g.cursor_y = 3;
    g.cursor_x = 0;
    try g.putChar(allocator, charCell('e'));

    // The region [2, 3] spans the physical end of the ring and its start.
    g.setScrollRegion(2, 3);
    try g.scrollRegionUp(allocator, 1);

    try std.testing.expectEqual(@as(u32, 'b'), g.visibleRow(0).?.cells[0].unicode);
    try std.testing.expectEqual(@as(u32, 'c'), g.visibleRow(1).?.cells[0].unicode);
    try std.testing.expectEqual(@as(u32, 'e'), g.visibleRow(2).?.cells[0].unicode);
    try std.testing.expectEqual(@as(u32, 0), g.visibleRow(3).?.cells[0].unicode);
}

test "reflow works after the ring wrapped" {
    const allocator = std.testing.allocator;
    var g = Grid{ .visable_rows = 2, .rows_width = 2, .max_scrollback = 2 };
    defer g.deinit(allocator);

    for (0..6) |i| {
        g.carriageReturn();
        try g.putChar(allocator, charCell(@as(u21, 'a') + @as(u21, @intCast(i))));
        try g.linefeed(allocator);
    }

    try g.resizeVisable(allocator, 2, 4);
    try g.resizeVisable(allocator, 2, 2);
    try std.testing.expectEqual(@as(usize, 4), g.rowCount());
}

test "serialize roundtrip after the ring wrapped" {
    const allocator = std.testing.allocator;
    var g = Grid{ .visable_rows = 2, .rows_width = 2, .max_scrollback = 2 };
    defer g.deinit(allocator);

    for (0..6) |i| {
        g.carriageReturn();
        try g.putChar(allocator, charCell(@as(u21, 'a') + @as(u21, @intCast(i))));
        try g.linefeed(allocator);
    }

    var buf: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try Grid.serialize(&g, &writer);

    var restored = Grid{ .visable_rows = 0, .rows_width = 0 };
    defer restored.deinit(allocator);

    var reader = std.Io.Reader.fixed(writer.buffered());
    try Grid.deserialize(&restored, allocator, &reader);

    try std.testing.expectEqual(g.rowCount(), restored.rowCount());
    for (0..g.visable_rows) |y| {
        const before = g.visibleRow(y).?;
        const after = restored.visibleRow(y).?;
        for (before.cells, after.cells) |a, b| {
            try std.testing.expectEqual(a.unicode, b.unicode);
            try std.testing.expectEqual(a.fg_color.toInt(), b.fg_color.toInt());
            try std.testing.expectEqual(a.bg_color.toInt(), b.bg_color.toInt());
        }
    }
}
