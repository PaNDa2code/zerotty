const std = @import("std");
const vt = @import("vtparse");
const Terminal = @import("Engine.zig");
const Emulator = @import("Emulator.zig");
const zerotty = @import("zerotty");
const build_options = @import("build_options");
const color = zerotty.terminal.color;
const log = std.log.scoped(.vt);

const Grid = zerotty.terminal.grid.Grid;
pub const EraseMode = Grid.EraseMode;

const CursorMoveAction = union(enum) {
    abs: struct { x: ?u16 = null, y: ?u16 = null },
    relative: struct { dx: i32 = 0, dy: i32 = 0 },
};

pub const DECRQCRA = struct {
    pid: u8,
    /// page number
    pp: u1,
    /// top row
    pt: u16,
    /// left column
    pl: u16,
    /// bottom row
    pb: u16,
    /// right column
    pr: u16,
};

pub const DECCKSR = struct {
    pid: u8,
    checksum: u16,
};

const VTColor = union(enum) {
    ansi_index: color.ansi.ColorIndex,
    true_color: color.RGBA,

    pub fn format(
        self: VTColor,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        return switch (self) {
            .ansi_index => |i| writer.print("{s}", .{@tagName(i)}),
            .true_color => |c| writer.print("rgba({},{},{},{})", .{ c.r, c.g, c.b, c.a }),
        };
    }
};

const XtermWinops = enum(u32) {
    text_area_size_in_pixels = 14,
    cell_size_in_pixels = 16,
    text_area_size_in_chars = 18,
    screen_size_in_chars = 19,
    icon_label = 20,
    window_title = 21,
    _,
};

pub const Action = union(enum) {
    print: u21,
    cursor_move: CursorMoveAction,
    erase_display: EraseMode,
    erase_line: EraseMode,
    erase_chars: u16,
    delete_chars: u16,

    change_fg: ?VTColor,
    change_bg: ?VTColor,

    set_attrs: struct { to_set: color.ansi.Flags, on: bool },
    reset_style,

    set_progress: struct {
        state: Emulator.ProgressBarState,
        value: u8,
    },

    set_title: []const u8,
    set_icon_label: []const u8,
    set_charset: Emulator.Charset,

    set_cursor_style: Emulator.CursorStyle,
    set_cursor_visible: bool,

    set_scroll_region: struct { top: u16, bottom: u16 },
    insert_lines: u16,
    delete_lines: u16,
    scroll_up: u16,
    scroll_down: u16,
    insert_chars: u16,

    save_cursor,
    restore_cursor,
    reverse_index,
    set_alt_screen: bool,

    set_mouse_tracking: @import("Emulator.zig").MouseTracking,
    set_mouse_format_sgr: bool,

    linefeed,
    carriage_return,
    backspace,
    bell,

    /// DSR/DECXCPR: host asks for the cursor position. `extended` is set for
    /// `CSI ? 6 n`, which requires a `?` in the reply.
    cursor_pos_report: struct { extended: bool = false },

    /// for automated testing (esctest2)
    checksum_request: DECRQCRA,
    xterm_winops: XtermWinops,

    /// DA1 (`CSI c` / `CSI 0 c`): host asks what kind of terminal this is.
    device_attributes,
    /// XTVERSION (`CSI > 0 q`): host asks for the terminal name and version.
    xtversion,

    pub fn format(
        self: Action,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try switch (self) {
            .print => |cb| writer.print("Action.print({})", .{cb}),
            .cursor_move => |cmv| switch (cmv) {
                .abs => |abs| writer.print("Action.cursor_move.abs({?},{?})", .{ abs.x, abs.y }),
                .relative => |rel| writer.print("Action.cursor_move.relative({},{})", .{ rel.dx, rel.dy }),
            },
            .set_title => |title| writer.print("Action.set_title({f})", .{std.zig.fmtString(title)}),
            .cursor_pos_report => |cpr| writer.print("Action.cursor_pos_report({})", .{cpr.extended}),
            .erase_display => |mode| writer.print("Action.erase_display({})", .{@backingInt(mode)}),
            .erase_line => |mode| writer.print("Action.erase_line({})", .{@backingInt(mode)}),
            .erase_chars => |n| writer.print("Action.erase_chars({})", .{n}),
            .delete_chars => |n| writer.print("Action.delete_chars({})", .{n}),
            .set_scroll_region => |r| writer.print("Action.set_scroll_region({},{})", .{ r.top, r.bottom }),
            .insert_lines => |n| writer.print("Action.insert_lines({})", .{n}),
            .delete_lines => |n| writer.print("Action.delete_lines({})", .{n}),
            .scroll_up => |n| writer.print("Action.scroll_up({})", .{n}),
            .scroll_down => |n| writer.print("Action.scroll_down({})", .{n}),
            .insert_chars => |n| writer.print("Action.insert_chars({})", .{n}),
            .set_alt_screen => |on| writer.print("Action.set_alt_screen({})", .{on}),

            .change_fg => |c| writer.print("Action.change_fg({?f})", .{c}),
            .change_bg => |c| writer.print("Action.change_bg({?f})", .{c}),

            .set_charset => |chr| writer.print("Action.set_charset({s})", .{@tagName(chr)}),

            .set_cursor_style => |st| writer.print("Action.set_cursor_style({}, blink = {})", .{ st.shape, st.blink }),
            .set_cursor_visible => |v| writer.print("Action.set_cursor_visable({})", .{v}),

            else => writer.print("Action.{s}", .{@tagName(self)}),
        };
    }
};

// Only SGR can emit more than one, and it emits at most one per parameter.
pub const ActionQueue = zerotty.ds.queue.BoundedQueue(Action, .reset_style, 16);

/// Log every printable byte as it is decoded. Extremely noisy: only enable
/// while hunting a specific rendering/decoding bug.
const trace_print = false;

/// Longest escape sequence that is reconstructed for `log.warn` messages.
const sequence_dump_len = 64;

const warn_unhandled = true;

const xtversion_string = "zerotty(" ++ build_options.version ++ ")";

inline fn warn(comptime format: []const u8, args: anytype) void {
    if (comptime warn_unhandled) log.warn(format, args);
}

/// Decodes vt state-machine to `Action`
pub const Decoder = struct {
    osc_buffer: [128]u8 = @splat(0),
    osc_len: usize = 0,
    /// An OSC string longer than `osc_buffer` was received.
    osc_truncated: bool = false,

    /// DCS payloads are not decoded. This is set after the first payload byte
    /// so one DCS sequence produces one warning instead of one per byte.
    in_dcs: bool = false,

    utf8_buffer: [4]u8 = @splat(0),
    utf8_len: u8 = 0,

    charset: Emulator.Charset = .ascii,
};

pub const Parser = vt.VTParser;

pub fn vtparserEntry(state: *const vt.ParserData, to_action: vt.Action, char: u8, user_data: ?*anyopaque) void {
    const terminal: *Terminal = @ptrCast(@alignCast(user_data));

    var actions: ActionQueue = .{};
    decode(state, to_action, char, &terminal.decoder, &actions);

    // PRINT/OSC_PUT/PUT fire once per byte and would flood the log. Their
    // decoded form is logged as an `apply` line below instead.
    switch (to_action) {
        .PRINT, .OSC_PUT, .PUT => {},
        else => log.debug("vt event {s} char=0x{X:0>2} params={any} intermediates={f}", .{
            @tagName(to_action),
            char,
            state.params[0..@min(@as(usize, state.num_params), state.params.len)],
            std.zig.fmtString(state.intermediate_chars[0..@min(@as(usize, state.num_intermediate_chars), state.intermediate_chars.len)]),
        }),
    }

    while (actions.pop()) |action| {
        switch (action) {
            .print => |codepoint| if (comptime trace_print) {
                log.debug("apply print U+{X}", .{codepoint});
            },
            else => log.debug("apply {f}", .{action}),
        }
        apply(terminal, action);
    }
}

/// Turn one vtparse event into zero or more terminal-independent actions.
pub fn decode(
    state: *const vt.ParserData,
    to_action: vt.Action,
    char: u8,
    decoder: *Decoder,
    out: *ActionQueue,
) void {
    // PUT is only emitted for DCS passthrough. Any other event means the DCS
    // (if any) has ended.
    if (to_action != .PUT) decoder.in_dcs = false;

    switch (to_action) {
        .CSI_DISPATCH => decodeCsi(state, char, out),
        .ESC_DISPATCH => decodeEsc(state, char, out),
        .PRINT => decodePrint(decoder, char, out),
        .OSC_START => {
            decoder.osc_len = 0;
            decoder.osc_truncated = false;
        },
        .OSC_PUT => {
            if (decoder.osc_len < decoder.osc_buffer.len) {
                decoder.osc_buffer[decoder.osc_len] = char;
                decoder.osc_len += 1;
            } else {
                decoder.osc_truncated = true;
            }
        },
        .OSC_END => decodeOsc(decoder, out),
        .EXECUTE => decodeExecute(state, char, out),
        .PUT => warnUnhandledDcs(decoder, state, char),
        else => {},
    }
}

/// Apply a decoded action to the terminal.
pub fn apply(terminal: *Terminal, action: Action) void {
    switch (action) {
        .print => |codepoint| putCodepoint(terminal, codepoint),
        .cursor_move => |move| applyCursorMove(terminal, move),
        .erase_display => |mode| terminal.grid.eraseDisplay(terminal.allocator, mode) catch unreachable,
        .erase_line => |mode| terminal.grid.eraseLine(terminal.allocator, @backingInt(mode)) catch unreachable,
        .erase_chars => |n| terminal.grid.eraseChars(n),
        .delete_chars => |n| terminal.grid.deleteChars(terminal.allocator, n) catch unreachable,
        .insert_chars => |n| terminal.grid.insertChars(n),

        .set_scroll_region => |region| applyScrollRegion(terminal, region.top, region.bottom),
        .insert_lines => |n| terminal.grid.insertLines(terminal.allocator, n) catch unreachable,
        .delete_lines => |n| terminal.grid.deleteLines(terminal.allocator, n) catch unreachable,
        .scroll_up => |n| terminal.grid.scrollRegionUp(terminal.allocator, n) catch unreachable,
        .scroll_down => |n| terminal.grid.scrollRegionDown(terminal.allocator, n) catch unreachable,

        .save_cursor => terminal.emulator.saved_cursor = .{
            .x = terminal.grid.cursor_x,
            .y = terminal.grid.cursor_y,
            .wrap_pending = terminal.grid.wrap_pending,
            .style = terminal.emulator.current_style,
        },
        .restore_cursor => applyRestoreCursor(terminal),
        .reverse_index => terminal.grid.reverseIndex(terminal.allocator) catch unreachable,
        .set_alt_screen => |on| terminal.setAltScreen(on) catch unreachable,

        .set_mouse_tracking => |mode| terminal.emulator.mouse_tracking = mode,
        .set_mouse_format_sgr => |on| terminal.emulator.mouse_format_sgr = on,

        .change_fg => |value| terminal.emulator.current_style.fg_color =
            resolveColor(terminal, value, terminal.emulator.default_style.fg_color),
        .change_bg => |value| terminal.emulator.current_style.bg_color =
            resolveColor(terminal, value, terminal.emulator.default_style.bg_color),

        .set_attrs => |attrs| applyAttrs(terminal, attrs.to_set, attrs.on),
        .reset_style => terminal.emulator.current_style = terminal.emulator.default_style,

        .set_progress => |progress| {
            terminal.emulator.progress_state = progress.state;
            terminal.emulator.progress = progress.value;
            log.debug("progress: {} {}%", .{ terminal.emulator.progress_state, terminal.emulator.progress });
        },

        .set_title => |title| {
            terminal.emulator.title_len = copyBounded(&terminal.emulator.title, title);
            terminal.emulator.title_updated = true;
        },

        .set_icon_label => |label| {
            terminal.emulator.icon_label_len = copyBounded(&terminal.emulator.icon_label, label);
            terminal.emulator.icon_label_updated = true;
        },

        .set_charset => |charset| terminal.decoder.charset = charset,
        .set_cursor_style => |cursor_style| terminal.emulator.cursor_style = cursor_style,
        .set_cursor_visible => |visible| terminal.emulator.cursor_visible = visible,

        .linefeed => terminal.grid.linefeed(terminal.allocator) catch unreachable,
        .carriage_return => terminal.grid.carriageReturn(),
        .backspace => backspace(terminal),

        .bell => {
            if (terminal.emulator.bell_action_callback) |callback|
                callback(terminal.emulator.bell_action_data);
        },

        .cursor_pos_report => |request| applyCursorPosReport(terminal, request.extended),
        .checksum_request => |decrqcra| applyChecksumRequest(terminal, decrqcra),
        .xterm_winops => |op| applyXtermWinops(terminal, op),

        .device_attributes => applyDeviceAttributes(terminal),
        .xtversion => applyXtVersion(terminal),
    }
}

fn applyScrollRegion(terminal: *Terminal, top: u16, bottom: u16) void {
    const max = terminal.grid.visable_rows -| 1;
    const clamped_top = @min(@as(usize, top) -| 1, max);
    const clamped_bottom = if (bottom == 0)
        max
    else
        @min(@as(usize, bottom) - 1, max);
    terminal.grid.setScrollRegion(clamped_top, clamped_bottom);
}

fn applyRestoreCursor(terminal: *Terminal) void {
    const saved = terminal.emulator.saved_cursor orelse return;
    terminal.grid.cursor_x = @min(saved.x, terminal.grid.rows_width -| 1);
    terminal.grid.cursor_y = @min(saved.y, terminal.grid.visable_rows -| 1);
    terminal.grid.wrap_pending = saved.wrap_pending and
        terminal.grid.cursor_x == (terminal.grid.rows_width -| 1);
    terminal.emulator.current_style = saved.style;
}

fn applyAttrs(terminal: *Terminal, to_set: color.ansi.Flags, on: bool) void {
    const flags_info = @typeInfo(color.ansi.Flags).@"struct";
    inline for (flags_info.field_names, flags_info.field_types) |field_name, field_type| {
        if (field_type == bool and @field(to_set, field_name)) {
            @field(terminal.emulator.current_style.flags, field_name) = on;
        }
    }
}

fn applyCursorPosReport(terminal: *Terminal, extended: bool) void {
    const row = @min(terminal.grid.cursor_y + 1, terminal.grid.visable_rows);
    const col = @min(terminal.grid.cursor_x + 1, terminal.grid.rows_width);

    const reply = terminal.emulator.printReply("\x1b[{s}{d};{d}R", .{
        if (extended) "?" else "",
        row,
        col,
    }) orelse return;

    log.debug("reply CPR {f}", .{std.zig.fmtString(reply)});
}

fn applyDeviceAttributes(terminal: *Terminal) void {
    // 62 = VT220-class terminal, 22 = ANSI color.
    const reply = terminal.emulator.printReply("\x1b[?62;22c", .{}) orelse return;
    log.debug("reply DA1 {f}", .{std.zig.fmtString(reply)});
}

fn applyXtVersion(terminal: *Terminal) void {
    const reply = terminal.emulator.printReply("\x1bP>|{s}\x1b\\", .{xtversion_string}) orelse return;
    log.debug("reply XTVERSION {f}", .{std.zig.fmtString(reply)});
}

fn applyChecksumRequest(terminal: *Terminal, decrqcra: DECRQCRA) void {
    const deccksr = terminal.checksumDecrqcra(decrqcra);

    const reply = terminal.emulator.printReply(
        "\x1bP{d}!~{X:04}\x1b\\",
        .{ deccksr.pid, deccksr.checksum },
    ) orelse return;

    log.debug("reply DECCKSR {f}", .{std.zig.fmtString(reply)});
}

fn applyXtermWinops(terminal: *Terminal, op: XtermWinops) void {
    switch (op) {
        .text_area_size_in_pixels => {},

        .text_area_size_in_chars,
        .screen_size_in_chars,
        => {
            _ = terminal.emulator.printReply("\x1b[8;{d};{d}t", .{
                terminal.grid.visable_rows,
                terminal.grid.rows_width,
            }) orelse return;
        },

        .icon_label, .window_title => {
            _ = terminal.emulator.printReply(
                "\x1b]l{s}\x1b\\",
                .{terminal.emulator.title[0..terminal.emulator.title_len]},
            ) orelse return;
        },
        else => {},
    }
}

fn decodeCsi(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    // The handlers below that accept private markers inspect intermediates
    // themselves. Every other CSI this decoder knows is plain `CSI Ps... F`.
    switch (char) {
        'n', 'h', 'l', 'q', 'y' => {},
        else => if (state.num_intermediate_chars != 0) {
            warnUnhandledCsi(state, char);
            return;
        },
    }

    switch (char) {
        'm' => decodeSgr(state, out),

        'A' => emitCursorRelative(out, 0, -countParam(state, 0)),
        'B' => emitCursorRelative(out, 0, countParam(state, 0)),
        'C' => emitCursorRelative(out, countParam(state, 0), 0),
        'D' => emitCursorRelative(out, -countParam(state, 0), 0),

        'H', 'f' => out.pushAssumeCapacity(.{ .cursor_move = .{ .abs = .{
            .x = positionParam(state, 1, 1),
            .y = positionParam(state, 0, 1),
        } } }),

        'J' => out.pushAssumeCapacity(.{ .erase_display = eraseMode(paramOr(state, 0, 0)) }),
        'K' => out.pushAssumeCapacity(.{ .erase_line = eraseMode(paramOr(state, 0, 0)) }),
        'P' => out.pushAssumeCapacity(.{ .delete_chars = countParamU16(state, 0) }),
        '@' => out.pushAssumeCapacity(.{ .insert_chars = countParamU16(state, 0) }),
        'X' => out.pushAssumeCapacity(.{ .erase_chars = countParamU16(state, 0) }),
        'L' => out.pushAssumeCapacity(.{ .insert_lines = countParamU16(state, 0) }),
        'M' => out.pushAssumeCapacity(.{ .delete_lines = countParamU16(state, 0) }),
        'S' => out.pushAssumeCapacity(.{ .scroll_up = countParamU16(state, 0) }),
        'T' => out.pushAssumeCapacity(.{ .scroll_down = countParamU16(state, 0) }),

        'r' => out.pushAssumeCapacity(.{ .set_scroll_region = .{
            .top = positionParam(state, 0, 1),
            .bottom = positionParam(state, 1, 0),
        } }),
        'd' => out.pushAssumeCapacity(.{ .cursor_move = .{ .abs = .{ .y = positionParam(state, 0, 1) } } }),
        'G' => out.pushAssumeCapacity(.{ .cursor_move = .{ .abs = .{ .x = positionParam(state, 0, 1) } } }),

        's' => decodeCsiSaveCursor(state, char, out),
        'u' => out.pushAssumeCapacity(.restore_cursor),

        'n' => decodeCsiDsr(state, char, out),
        'h', 'l' => decodeCsiMode(state, char, out),
        // `CSI > Ps q` is XTVERSION; `CSI Ps SP q` is DECSCUSR.
        'q' => if (hasIntermediate(state, '>'))
            decodeCsiXtVersion(state, char, out)
        else
            decodeCsiDecscusr(state, char, out),
        'y' => decodeCsiDecrqcra(state, char, out),
        't' => decodeCsiWinops(state, char, out),
        'c' => decodeCsiDa(state, char, out),

        else => warnUnhandledCsi(state, char),
    }
}

fn decodeCsiSaveCursor(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    // `CSI Pl ; Pr s` is DECSLRM (set left/right margins), not SCOSC.
    if (state.num_params >= 2) return warnUnhandledCsi(state, char);
    out.pushAssumeCapacity(.save_cursor);
}

fn decodeCsiDsr(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    const is_private = hasIntermediate(state, '?');
    if (paramOr(state, 0, 0) == 6 and (state.num_intermediate_chars == 0 or is_private)) {
        out.pushAssumeCapacity(.{ .cursor_pos_report = .{ .extended = is_private } });
    } else {
        warnUnhandledCsi(state, char);
    }
}

fn decodeCsiMode(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    if (!hasIntermediate(state, '?') or state.num_params == 0) {
        warnUnhandledCsi(state, char);
        return;
    }

    var all_handled = true;
    const params = state.params[0..@min(@as(usize, state.num_params), state.params.len)];
    for (params) |mode| {
        switch (mode) {
            25 => out.pushAssumeCapacity(.{ .set_cursor_visible = char == 'h' }),
            47, 1047, 1049 => out.pushAssumeCapacity(.{ .set_alt_screen = char == 'h' }),
            1048 => out.pushAssumeCapacity(if (char == 'h') .save_cursor else .restore_cursor),
            1000 => out.pushAssumeCapacity(.{ .set_mouse_tracking = if (char == 'h') .normal else .none }),
            1002 => out.pushAssumeCapacity(.{ .set_mouse_tracking = if (char == 'h') .button_event else .none }),
            1003 => out.pushAssumeCapacity(.{ .set_mouse_tracking = if (char == 'h') .any_event else .none }),
            1006 => out.pushAssumeCapacity(.{ .set_mouse_format_sgr = char == 'h' }),
            else => all_handled = false,
        }
    }

    if (!all_handled) warnUnhandledCsi(state, char);
}

fn decodeCsiDecscusr(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    if (!hasIntermediate(state, ' ')) return warnUnhandledCsi(state, char);

    const p = paramOr(state, 0, 0);
    const blink = p == 0 or p & 1 == 1;
    const shape: Emulator.CursorShape = switch (p) {
        3, 4 => .underline,
        5, 6 => .bar,
        else => .block,
    };
    out.pushAssumeCapacity(.{ .set_cursor_style = .{ .shape = shape, .blink = blink } });
}

fn decodeCsiDecrqcra(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    if (!hasIntermediate(state, '*')) return warnUnhandledCsi(state, char);

    var request = std.mem.zeroes(DECRQCRA);
    if (state.num_params > 0) request.pid = @truncate(state.params[0]);
    if (state.num_params > 1) request.pp = @truncate(state.params[1]);
    if (state.num_params > 2) request.pt = @truncate(state.params[2]);
    if (state.num_params > 3) request.pl = @truncate(state.params[3]);
    if (state.num_params > 4) request.pb = @truncate(state.params[4]);
    if (state.num_params > 5) request.pr = @truncate(state.params[5]);
    out.pushAssumeCapacity(.{ .checksum_request = request });
}

fn decodeCsiWinops(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    if (state.num_intermediate_chars != 0) return warnUnhandledCsi(state, char);
    out.pushAssumeCapacity(.{ .xterm_winops = @fromBackingInt(paramOr(state, 0, 0)) });
}

fn decodeCsiDa(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    if (state.num_intermediate_chars != 0) return warnUnhandledCsi(state, char);
    if (paramOr(state, 0, 0) == 0)
        out.pushAssumeCapacity(.device_attributes)
    else
        warnUnhandledCsi(state, char);
}

/// `CSI > Ps q`. Only called when the `>` intermediate is present.
fn decodeCsiXtVersion(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    if (paramOr(state, 0, 0) == 0)
        out.pushAssumeCapacity(.xtversion)
    else
        warnUnhandledCsi(state, char);
}

/// Render `state` as a readable escape sequence, e.g. `CSI ?1049h`.
fn dumpSequence(
    w: *std.Io.Writer,
    kind: []const u8,
    state: *const vt.ParserData,
    final: ?u8,
) void {
    w.writeAll(kind) catch return;

    const intermediates = state.intermediate_chars[0..@min(
        @as(usize, state.num_intermediate_chars),
        state.intermediate_chars.len,
    )];

    // Private markers (`<=>?`) belong before the parameters; other
    // intermediates belong after them.
    for (intermediates) |c| {
        if (c >= '<' and c <= '?') w.writeByte(c) catch return;
    }

    const params = state.params[0..@min(@as(usize, state.num_params), state.params.len)];
    for (params, 0..) |p, i| {
        if (i > 0) w.writeByte(';') catch return;
        w.print("{d}", .{p}) catch return;
    }

    for (intermediates) |c| {
        if (c < '<' or c > '?') w.writeByte(c) catch return;
    }

    if (final) |f| w.writeByte(f) catch return;
}

fn warnUnhandledCsi(state: *const vt.ParserData, final: u8) void {
    var buf: [sequence_dump_len]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    dumpSequence(&w, "CSI ", state, final);
    warn("unhandled sequence: {s}", .{w.buffered()});
}

fn warnUnhandledEsc(state: *const vt.ParserData, final: u8) void {
    var buf: [sequence_dump_len]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    dumpSequence(&w, "ESC ", state, final);
    warn("unhandled sequence: {s}", .{w.buffered()});
}

fn warnUnhandledDcs(decoder: *Decoder, state: *const vt.ParserData, first_byte: u8) void {
    if (decoder.in_dcs) return;
    decoder.in_dcs = true;

    var buf: [sequence_dump_len]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    dumpSequence(&w, "DCS ", state, null);
    warn("unhandled {s} payload starting with 0x{X:0>2} (payload not logged)", .{
        w.buffered(),
        first_byte,
    });
}

fn decodeEsc(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    if (hasIntermediate(state, '(')) {
        switch (char) {
            '0' => out.pushAssumeCapacity(.{ .set_charset = .dec_special_graphics }),
            'B' => out.pushAssumeCapacity(.{ .set_charset = .ascii }),
            else => warnUnhandledEsc(state, char),
        }
        return;
    }

    switch (char) {
        '7' => out.pushAssumeCapacity(.save_cursor), // DECSC
        '8' => out.pushAssumeCapacity(.restore_cursor), // DECRC
        'D' => out.pushAssumeCapacity(.linefeed), // IND
        'E' => { // NEL
            out.pushAssumeCapacity(.carriage_return);
            out.pushAssumeCapacity(.linefeed);
        },
        'M' => out.pushAssumeCapacity(.reverse_index), // RI
        // ST — string terminator. Consumed here after an OSC/OSC-like string.
        '\\' => {},
        // '=' (application keypad) and '>' (normal keypad) are ignored for now.
        '=', '>' => {},
        else => warnUnhandledEsc(state, char),
    }
}

fn decodeExecute(state: *const vt.ParserData, char: u8, out: *ActionQueue) void {
    _ = state;
    switch (char) {
        0x0A, 0x0B, 0x0C => out.pushAssumeCapacity(.linefeed),
        0x0D => out.pushAssumeCapacity(.carriage_return),
        0x08 => out.pushAssumeCapacity(.backspace),
        0x07 => out.pushAssumeCapacity(.bell),
        0x09 => warn("unhandled control character: HT (tab, 0x09)", .{}),
        else => warn("unhandled control character: 0x{X:0>2}", .{char}),
    }
}

const OscCmd = enum(u8) {
    set_window_and_icon_title = 0,
    set_window_title = 1,
    set_icon_title = 2,
    conemu = 9,
    _,
};

fn decodeOsc(decoder: *Decoder, out: *ActionQueue) void {
    if (decoder.osc_len == 0) {
        warn("unhandled empty OSC sequence", .{});
        return;
    }

    if (decoder.osc_truncated) {
        warn("OSC sequence truncated at {d} bytes", .{decoder.osc_buffer.len});
    }

    const raw = decoder.osc_buffer[0..decoder.osc_len];
    const semi_idx = std.mem.indexOfScalar(u8, raw, ';') orelse {
        warn("unhandled OSC without ';': {f}", .{std.zig.fmtString(raw)});
        return;
    };

    const cmd_str = raw[0..semi_idx];
    const cmd_num = std.fmt.parseInt(u8, cmd_str, 10) catch {
        warn("unhandled OSC with non-numeric command: {f}", .{std.zig.fmtString(raw)});
        return;
    };

    const body = raw[semi_idx + 1 ..];
    switch (@as(OscCmd, @fromBackingInt(cmd_num))) {
        .set_window_and_icon_title => {
            out.pushAssumeCapacity(.{ .set_title = body });
            out.pushAssumeCapacity(.{ .set_icon_label = body });
        },
        .set_window_title => out.pushAssumeCapacity(.{ .set_title = body }),
        .set_icon_title => out.pushAssumeCapacity(.{ .set_icon_label = body }),
        .conemu => decodeOscConEmu(body, out),
        else => warn("unhandled OSC {d}: {f}", .{ cmd_num, std.zig.fmtString(body) }),
    }
}

fn decodeOscConEmu(body: []const u8, out: *ActionQueue) void {
    if (!std.mem.startsWith(u8, body, "4;")) {
        warn("unhandled OSC 9 (ConEmu): {f}", .{std.zig.fmtString(body)});
        return;
    }

    var parts = std.mem.splitScalar(u8, body[2..], ';'); // after "4;"
    const state_str = parts.next() orelse {
        warn("malformed ConEmu progress OSC: {f}", .{std.zig.fmtString(body)});
        return;
    };
    const state_int = std.fmt.parseInt(u3, state_str, 10) catch {
        warn("malformed ConEmu progress OSC: {f}", .{std.zig.fmtString(body)});
        return;
    };

    const progress_state: Emulator.ProgressBarState = switch (state_int) {
        0 => .remove,
        1 => .set,
        2 => .@"error",
        3 => .indeterminate,
        4 => .pause,
        else => {
            warn("unhandled ConEmu progress state {d}: {f}", .{ state_int, std.zig.fmtString(body) });
            return;
        },
    };

    const progress_val: u8 = if (parts.next()) |pct_str|
        std.fmt.parseInt(u8, pct_str, 10) catch 0
    else
        0;

    out.pushAssumeCapacity(.{ .set_progress = .{
        .state = progress_state,
        .value = progress_val,
    } });
}

fn decodeSgr(state: *const vt.ParserData, out: *ActionQueue) void {
    const num_params = @min(@as(usize, state.num_params), state.params.len);

    // No params = reset
    if (num_params == 0) {
        out.pushAssumeCapacity(.reset_style);
        return;
    }

    var unhandled = false;
    var i: usize = 0;
    while (i < num_params) : (i += 1) {
        const p = state.params[i];
        switch (p) {
            0 => out.pushAssumeCapacity(.reset_style),

            1 => emitAttr(out, .{ .bold = true }, true),
            4 => emitAttr(out, .{ .underline = true }, true),
            5, 6 => emitAttr(out, .{ .blink = true }, true),
            7 => emitAttr(out, .{ .inverse = true }, true),
            9 => emitAttr(out, .{ .strikethrough = true }, true),

            22 => emitAttr(out, .{ .bold = false }, false),
            23 => emitAttr(out, .{ .italic = false }, false),
            24 => emitAttr(out, .{ .underline = false }, false),
            25 => emitAttr(out, .{ .blink = false }, false),
            27 => emitAttr(out, .{ .inverse = false }, false),
            29 => emitAttr(out, .{ .strikethrough = false }, false),

            30...37, 90...97 => out.pushAssumeCapacity(.{ .change_fg = .{ .ansi_index = sgrAnsiColor(p, 30, 90) } }),
            40...47, 100...107 => out.pushAssumeCapacity(.{ .change_bg = .{ .ansi_index = sgrAnsiColor(p, 40, 100) } }),

            38, 48 => {
                if (parseSgrExtendedColor(state.params[0..num_params], i)) |ext| {
                    const action: Action = if (p == 38)
                        .{ .change_fg = ext.color }
                    else
                        .{ .change_bg = ext.color };
                    out.pushAssumeCapacity(action);
                    i += ext.consumed;
                } else {
                    unhandled = true;
                }
            },

            39 => out.pushAssumeCapacity(.{ .change_fg = null }),
            49 => out.pushAssumeCapacity(.{ .change_bg = null }),

            else => unhandled = true,
        }
    }

    if (unhandled) warnUnhandledCsi(state, 'm');
}

fn sgrAnsiColor(p: u32, normal_base: u8, bright_base: u8) color.ansi.ColorIndex {
    const is_bright = p >= bright_base;
    const base: u8 = if (is_bright) bright_base else normal_base;
    const offset: u8 = if (is_bright) 8 else 0;
    return @fromBackingInt(@as(u8, @intCast((p - base) + offset)));
}

const SgrExtendedColor = struct { color: VTColor, consumed: usize };

fn parseSgrExtendedColor(params: []const u32, i: usize) ?SgrExtendedColor {
    // 256-color: 38;5;N / 48;5;N
    if (i + 2 < params.len and params[i + 1] == 5 and params[i + 2] < 256) {
        return .{
            .color = .{ .ansi_index = @fromBackingInt(@as(u8, @intCast(params[i + 2]))) },
            .consumed = 2,
        };
    }

    // Truecolor: 38;2;R;G;B / 48;2;R;G;B
    if (i + 4 < params.len and params[i + 1] == 2) {
        return .{
            .color = .{ .true_color = .rgba(
                @intCast(@min(params[i + 2], 255)),
                @intCast(@min(params[i + 3], 255)),
                @intCast(@min(params[i + 4], 255)),
                255,
            ) },
            .consumed = 4,
        };
    }

    return null;
}

fn decodePrint(decoder: *Decoder, char: u8, out: *ActionQueue) void {
    if (char < 0x80) {
        flushUtf8(decoder, out);
        out.pushAssumeCapacity(.{ .print = translate(decoder.charset, char) });
        return;
    }

    if (decoder.utf8_len == 0) {
        const expected = std.unicode.utf8ByteSequenceLength(char) catch 1;

        decoder.utf8_buffer[0] = char;
        decoder.utf8_len = 1;

        if (decoder.utf8_len >= expected)
            flushUtf8(decoder, out);
    } else {
        const expected = std.unicode.utf8ByteSequenceLength(decoder.utf8_buffer[0]) catch {
            log.debug("invalid UTF-8 lead byte 0x{X:0>2} followed by 0x{X:0>2}, emitting U+FFFD", .{
                decoder.utf8_buffer[0],
                char,
            });
            out.pushAssumeCapacity(.{ .print = 0xFFFD }); // stray continuation / invalid lead
            decoder.utf8_len = 0;
            return;
        };

        decoder.utf8_buffer[decoder.utf8_len] = char;
        decoder.utf8_len += 1;

        if (decoder.utf8_len >= expected)
            flushUtf8(decoder, out);
    }
}

/// Decode the buffered bytes and emit one print action. A truncated sequence
/// at the end of the stream (or a control char interrupting it) becomes U+FFFD.
fn flushUtf8(decoder: *Decoder, out: *ActionQueue) void {
    if (decoder.utf8_len == 0) return;

    const expected = std.unicode.utf8ByteSequenceLength(decoder.utf8_buffer[0]) catch 0;
    var codepoint: u21 = 0xFFFD;

    if (decoder.utf8_len == expected) {
        codepoint = std.unicode.utf8Decode(decoder.utf8_buffer[0..expected]) catch 0xFFFD;
    } else {
        log.debug("truncated UTF-8 sequence ({d}/{d} bytes), emitting U+FFFD", .{
            decoder.utf8_len,
            expected,
        });
    }

    decoder.utf8_len = 0;
    out.pushAssumeCapacity(.{ .print = codepoint });
}

const dec_special_graphics_table = [32]u21{
    0x00A0, 0x25C6, 0x2592, 0x2409, 0x240C, 0x240D, 0x240A, 0x00B0,
    0x00B1, 0x2424, 0x240B, 0x2518, 0x2510, 0x250C, 0x2514, 0x253C,
    0x23BA, 0x23BB, 0x2500, 0x23BC, 0x23BD, 0x251C, 0x2524, 0x2534,
    0x252C, 0x2502, 0x2264, 0x2265, 0x03C0, 0x2260, 0x00A3, 0x00B7,
};

fn translate(charset: Emulator.Charset, byte: u8) u21 {
    if (charset == .dec_special_graphics and byte >= 0x5F and byte <= 0x7E) {
        return dec_special_graphics_table[byte - 0x5F];
    } else {
        @branchHint(.likely);
        return @intCast(byte);
    }
}

fn emitAttr(out: *ActionQueue, to_set: color.ansi.Flags, on: bool) void {
    out.pushAssumeCapacity(.{ .set_attrs = .{ .to_set = to_set, .on = on } });
}

fn emitCursorRelative(out: *ActionQueue, dx: i32, dy: i32) void {
    out.pushAssumeCapacity(.{ .cursor_move = .{ .relative = .{ .dx = dx, .dy = dy } } });
}

fn hasIntermediate(state: *const vt.ParserData, ch: u8) bool {
    return state.num_intermediate_chars == 1 and state.intermediate_chars[0] == ch;
}

fn copyBounded(buf: []u8, value: []const u8) usize {
    const n = @min(buf.len, value.len);
    @memcpy(buf[0..n], value[0..n]);
    return n;
}

fn hasParam(state: *const vt.ParserData, index: usize) bool {
    return index < @as(usize, state.num_params);
}

fn paramOr(state: *const vt.ParserData, index: usize, default: u32) u32 {
    return if (hasParam(state, index)) state.params[index] else default;
}

/// Movement counts treat an explicit 0 as 1.
fn countParam(state: *const vt.ParserData, index: usize) i32 {
    const value = @max(paramOr(state, index, 1), 1);
    return @intCast(@min(value, std.math.maxInt(i32)));
}

fn countParamU16(state: *const vt.ParserData, index: usize) u16 {
    const value = @max(paramOr(state, index, 1), 1);
    return @intCast(@min(value, std.math.maxInt(u16)));
}

fn positionParam(state: *const vt.ParserData, index: usize, default: u32) u16 {
    return @intCast(@min(paramOr(state, index, default), std.math.maxInt(u16)));
}

fn eraseMode(value: u32) EraseMode {
    return @fromBackingInt(@intCast(@as(usize, value)));
}

fn applyCursorMove(terminal: *Terminal, move: CursorMoveAction) void {
    terminal.grid.clearWrapPending();

    switch (move) {
        .abs => |abs| {
            if (abs.y) |row|
                terminal.grid.cursor_y = @min(@as(usize, row) -| 1, terminal.grid.visable_rows -| 1);
            if (abs.x) |col|
                terminal.grid.cursor_x = @min(@as(usize, col) -| 1, terminal.grid.rows_width -| 1);
        },
        .relative => |rel| {
            const max_x: i32 = @intCast(terminal.grid.rows_width -| 1);
            const max_y: i32 = @intCast(terminal.grid.visable_rows -| 1);

            const x = @as(i32, @intCast(terminal.grid.cursor_x)) + rel.dx;
            const y = @as(i32, @intCast(terminal.grid.cursor_y)) + rel.dy;

            terminal.grid.cursor_x = @intCast(std.math.clamp(x, 0, max_x));
            terminal.grid.cursor_y = @intCast(std.math.clamp(y, 0, max_y));
        },
    }
}

fn resolveColor(terminal: *Terminal, value: ?VTColor, default: color.RGBA) color.RGBA {
    const resolved = value orelse return default;

    return switch (resolved) {
        .ansi_index => |index| terminal.emulator.color_palette.get(index),
        .true_color => |rgba| rgba,
    };
}

fn putCodepoint(terminal: *Terminal, codepoint: u21) void {
    terminal.grid.putChar(terminal.allocator, .{
        .fg_color = terminal.emulator.current_style.fg_color,
        .bg_color = terminal.emulator.current_style.bg_color,
        .flags = terminal.emulator.current_style.flags,
        .unicode = codepoint,
    }) catch unreachable;
}

fn backspace(terminal: *Terminal) void {
    terminal.grid.clearWrapPending();
    if (terminal.grid.cursor_x > 0)
        terminal.grid.cursor_x -= 1;
}

const CPRTestContext = struct {
    decoder: Decoder = .{},
    actions: ActionQueue = .{},

    fn callback(
        state: *const vt.ParserData,
        to_action: vt.Action,
        char: u8,
        user_data: ?*anyopaque,
    ) void {
        const ctx: *CPRTestContext = @ptrCast(@alignCast(user_data));
        decode(state, to_action, char, &ctx.decoder, &ctx.actions);
    }
};

test "DSR/DECXCPR decode into cursor position reports" {
    const cases = [_]struct { seq: []const u8, extended: bool }{
        .{ .seq = "\x1b[6n", .extended = false },
        .{ .seq = "\x1b[?6n", .extended = true },
    };

    for (cases) |case| {
        var ctx: CPRTestContext = .{};
        var parser = vt.VTParser.init(CPRTestContext.callback, &ctx);
        parser.parse(case.seq);

        const action = ctx.actions.pop() orelse @panic("missing report action");
        switch (action) {
            .cursor_pos_report => |request| try std.testing.expectEqual(case.extended, request.extended),
            else => @panic("unexpected action"),
        }
        try std.testing.expect(ctx.actions.pop() == null);
    }
}

test "DA1 and XTVERSION decode into their actions" {
    const cases = [_]struct { seq: []const u8, tag: std.meta.Tag(Action) }{
        .{ .seq = "\x1b[c", .tag = .device_attributes },
        .{ .seq = "\x1b[0c", .tag = .device_attributes },
        .{ .seq = "\x1b[>0q", .tag = .xtversion },
        .{ .seq = "\x1b[>q", .tag = .xtversion },
    };

    for (cases) |case| {
        var ctx: CPRTestContext = .{};
        var parser = vt.VTParser.init(CPRTestContext.callback, &ctx);
        parser.parse(case.seq);

        const action = ctx.actions.pop() orelse @panic("missing action");
        try std.testing.expectEqual(case.tag, std.meta.activeTag(action));
        try std.testing.expect(ctx.actions.pop() == null);
    }
}

test "DECSCUSR still decodes after the XTVERSION dispatch change" {
    var ctx: CPRTestContext = .{};
    var parser = vt.VTParser.init(CPRTestContext.callback, &ctx);
    parser.parse("\x1b[5 q");

    const action = ctx.actions.pop() orelse @panic("missing action");
    switch (action) {
        .set_cursor_style => |st| {
            try std.testing.expectEqual(Emulator.CursorShape.bar, st.shape);
            try std.testing.expect(st.blink);
        },
        else => @panic("unexpected action"),
    }
}
