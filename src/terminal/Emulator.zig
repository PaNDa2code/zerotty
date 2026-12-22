const Emulator = @This();

const std = @import("std");
const zerotty = @import("zerotty");
const color = zerotty.terminal.color;

pub const CursorShape = enum {
    block,
    underline,
    bar,
};

pub const CursorStyle = struct {
    blink: bool,
    shape: CursorShape,
    color: color.RGBA = .white,
};

pub const Charset = enum { ascii, dec_special_graphics };

pub const MouseTracking = enum {
    none,
    normal,
    button_event,
    any_event,
};

pub const ProgressBarState = enum(u3) {
    remove = 0,
    set = 1,
    @"error" = 2,
    indeterminate = 3,
    pause = 4,
};

pub const SavedCursor = struct {
    x: usize,
    y: usize,
    wrap_pending: bool,
    style: Style,
};

pub const Style = struct {
    fg_color: color.RGBA,
    bg_color: color.RGBA,
    flags: color.ansi.Flags = .{},

    pub fn format(
        style: @This(),
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try writer.print("fg = {f}, bg = {f}", .{ style.fg_color, style.bg_color });

        const flags_info = @typeInfo(color.ansi.Flags).@"struct";
        inline for (flags_info.field_names, 0..) |field_name, i| {
            if (flags_info.field_types[i] == bool and @field(style.flags, field_name)) {
                try writer.print(", {s}", .{field_name});
            }
        }
    }
};

/// progress bar value from 0-100
progress: u32 = 0,
/// progress bar state
progress_state: ProgressBarState = .remove,

bell_action_callback: ?*const fn (?*anyopaque) void = null,
bell_action_data: ?*anyopaque = null,

color_palette: color.ansi.Palette = .default,

default_style: Style,
current_style: Style,

saved_cursor: ?SavedCursor = null,

cursor_style: CursorStyle = .{ .shape = .block, .blink = true, .color = .white },
cursor_visible: bool = true,

mouse_tracking: MouseTracking = .none,
mouse_format_sgr: bool = false,

title: [256]u8 = undefined,
title_len: usize = 0,
title_updated: bool = false,

icon_label: [256]u8 = undefined,
icon_label_len: usize = 0,
icon_label_updated: bool = false,

/// some commands needs to write data to the pty like CPR (cursor position report)
replay_buffer: [512]u8 = undefined,
reply_writer: std.Io.Writer = .fixed(&.{}),

/// `std.Io.Writer.fixed` captures the buffer slice, so the writer must be
/// repointed after the emulator is at its final address.
pub fn initReplyWriter(self: *Emulator) void {
    self.reply_writer = .fixed(&self.replay_buffer);
}

pub fn takeReply(self: *Emulator) []const u8 {
    const reply = self.reply_writer.buffered();
    self.reply_writer.end = 0;
    return reply;
}

/// Format a PTY reply into the replay buffer. On success returns the bytes
/// just written (for logging); on overflow rolls back and returns null.
pub fn printReply(self: *Emulator, comptime fmt: []const u8, args: anytype) ?[]const u8 {
    const w = &self.reply_writer;
    const start = w.end;
    w.print(fmt, args) catch {
        w.end = start;
        return null;
    };
    return w.buffer[start..w.end];
}
