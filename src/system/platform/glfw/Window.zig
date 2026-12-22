const Window = @This();

const CallbackContext = struct {
    event_queue: root.EventQueue = .empty,
    last_x: f32 = 0,
    last_y: f32 = 0,
    pressed_button: ?mouse.MouseButton = null,
};

height: u32,
width: u32,

window: *c.GLFWwindow,
ctx: *CallbackContext,

pub fn nextEvent(self: *Window) ?root.Event {
    return self.ctx.event_queue.pop();
}

pub fn destroy(self: Window, allocator: Allocator) void {
    allocator.destroy(self.ctx);
}

pub fn create(allocator: Allocator, options: root.WindowOptions) !Window {
    const ctx = try allocator.create(CallbackContext);
    errdefer allocator.destroy(ctx);

    ctx.* = .{};

    if (@import("builtin").mode == .debug)
        _ = c.glfwSetErrorCallback(callbacks.errorCallback);

    _ = c.glfwInit();

    // if (render_backend != .opengl)
    c.glfwWindowHint(c.GLFW_CLIENT_API, c.GLFW_NO_API);

    c.glfwWindowHint(
        c.GLFW_TRANSPARENT_FRAMEBUFFER,
        if (options.opacity < 1.0)
            c.GLFW_TRUE
        else
            c.GLFW_FALSE,
    );

    const title = try allocator.allocSentinel(u8, options.title.len, 0);
    defer allocator.free(title);
    @memcpy(title, options.title);

    const glfw_window = c.glfwCreateWindow(
        @intCast(options.width),
        @intCast(options.height),
        title.ptr,
        null,
        null,
    ) orelse return error.GLFWCreateWindow;

    var fb_w: c_int = 0;
    var fb_h: c_int = 0;
    c.glfwGetFramebufferSize(glfw_window, &fb_w, &fb_h);

    _ = c.glfwSetWindowUserPointer(glfw_window, ctx);
    _ = c.glfwSetFramebufferSizeCallback(glfw_window, callbacks.framebufferSize);
    _ = c.glfwSetWindowCloseCallback(glfw_window, callbacks.windowClose);
    _ = c.glfwSetKeyCallback(glfw_window, callbacks.key);
    _ = c.glfwSetCharCallback(glfw_window, callbacks.char);
    _ = c.glfwSetScrollCallback(glfw_window, callbacks.scroll);
    _ = c.glfwSetWindowIconifyCallback(glfw_window, callbacks.iconify);
    _ = c.glfwSetMouseButtonCallback(glfw_window, callbacks.mouseButton);
    _ = c.glfwSetCursorPosCallback(glfw_window, callbacks.cursorPos);

    c.glfwSetWindowOpacity(glfw_window, options.opacity);
    c.glfwShowWindow(glfw_window);

    // if (render_backend == .opengl)
    //     c.glfwMakeContextCurrent(self.window);

    return .{
        .window = glfw_window,
        .ctx = ctx,
        .width = @intCast(fb_w),
        .height = @intCast(fb_h),
    };
}

pub fn setTitle(self: *Window, title: []const u8) !void {
    const title_z = try std.heap.c_allocator.allocSentinel(u8, title.len, 0);
    defer std.heap.c_allocator.free(title_z);
    @memcpy(title_z, title);
    c.glfwSetWindowTitle(self.window, title_z);
}

pub fn poll(self: *Window) void {
    c.glfwPollEvents();

    var width: c_int = 0;
    var height: c_int = 0;
    c.glfwGetFramebufferSize(self.window, &width, &height);
    self.width = @intCast(width);
    self.height = @intCast(height);
}

pub fn close(_: *Window) void {
    c.glfwTerminate();
}

pub fn getHandles(self: *const Window) root.WindowHandles {
    return .{
        .window = self.window,
    };
}

pub fn requistAttention(self: *const Window) void {
    _ = c.glfwRequestWindowAttention(self.window);
}

fn hasEnv(name: []const u8) bool {
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const key = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(entry)), '=');
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

const callbacks = struct {
    fn context(glfw_window: ?*c.GLFWwindow) ?*CallbackContext {
        return @ptrCast(@alignCast(c.glfwGetWindowUserPointer(glfw_window) orelse return null));
    }

    fn key(glfw_window: ?*c.GLFWwindow, key_: c_int, scancode: c_int, action: c_int, mods: c_int) callconv(.c) void {
        const ctx = context(glfw_window) orelse return;

        const event = root.Event{
            .input = .{
                .keyboard = .{
                    .type = if (action == c.GLFW_PRESS)
                        .press
                    else if (action == c.GLFW_REPEAT)
                        .repeat
                    else
                        .release,
                    .key = keyboard.keyFromGlfw(key_),
                    .code = @intCast(scancode),

                    .mods = .{
                        // zig fmt: off
                        .shift = (mods & c.GLFW_MOD_SHIFT)     != 0,
                        .ctrl  = (mods & c.GLFW_MOD_CONTROL)   != 0,
                        .alt   = (mods & c.GLFW_MOD_ALT)       != 0,
                        .super = (mods & c.GLFW_MOD_SUPER)     != 0,
                        .caps  = (mods & c.GLFW_MOD_CAPS_LOCK) != 0,
                        .num   = (mods & c.GLFW_MOD_NUM_LOCK)  != 0,
                        // zig fmt: on
                    },
                },
            },
        };

        ctx.event_queue.push(event) catch unreachable;
    }

    fn char(glfw_window: ?*c.GLFWwindow, codepoint: c_uint) callconv(.c) void {
        const ctx = context(glfw_window) orelse return;

        const event = root.Event{
            .input = .{
                .utf8_codepoint = @intCast(codepoint),
            },
        };

        ctx.event_queue.push(event) catch unreachable;
    }

    fn scroll(glfw_window: ?*c.GLFWwindow, xoffset: f64, yoffset: f64) callconv(.c) void {
        const ctx = context(glfw_window) orelse return;

        const event = root.Event{ .input = .{
            .mouse = .{ .scroll = .{
                .x_offset = @floatCast(xoffset),
                .y_offset = @floatCast(yoffset),
            } },
        } };

        ctx.event_queue.push(event) catch unreachable;
    }

    fn framebufferSize(glfw_window: ?*c.GLFWwindow, width: c_int, height: c_int) callconv(.c) void {
        const ctx = context(glfw_window) orelse return;

        const event = root.Event{
            .resize = .{
                .height = @intCast(height),
                .width = @intCast(width),

                .is_live = false,
            },
        };

        ctx.event_queue.push(event) catch unreachable;
    }

    fn mouseButton(glfw_window: ?*c.GLFWwindow, button: c_int, action: c_int, mods: c_int) callconv(.c) void {
        const ctx = context(glfw_window) orelse return;

        _ = mods;

        const btn: mouse.MouseButton = @fromBackingInt(@intCast(button));
        const state: mouse.ButtonState = if (action == c.GLFW_PRESS) .press else .release;
        ctx.pressed_button = switch (state) {
            .press => btn,
            .release => null,
        };

        const event = root.Event{
            .input = .{
                .mouse = .{
                    .button = .{
                        // mouse input enum matches the glfw mouse buttons enumeration
                        .button = btn,
                        .state = state,
                        .x = ctx.last_x,
                        .y = ctx.last_y,
                    },
                },
            },
        };

        ctx.event_queue.push(event) catch unreachable;
    }

    fn cursorPos(glfw_window: ?*c.GLFWwindow, xpos: f64, ypos: f64) callconv(.c) void {
        const ctx = context(glfw_window) orelse return;

        const new_x: f32 = @floatCast(xpos);
        const new_y: f32 = @floatCast(ypos);
        const dx = new_x - ctx.last_x;
        const dy = new_y - ctx.last_y;
        ctx.last_x = new_x;
        ctx.last_y = new_y;

        const event = root.Event{
            .input = .{ .mouse = .{ .move = .{
                .x = new_x,
                .y = new_y,
                .dx = dx,
                .dy = dy,
                .button = ctx.pressed_button,
            } } },
        };

        ctx.event_queue.push(event) catch unreachable;
    }

    fn windowClose(glfw_window: ?*c.GLFWwindow) callconv(.c) void {
        const ctx = context(glfw_window) orelse return;
        ctx.event_queue.push(.close) catch unreachable;
    }

    fn iconify(glfw_window: ?*c.GLFWwindow, iconified: c_int) callconv(.c) void {
        const ctx = context(glfw_window) orelse return;
        ctx.event_queue.push(.{ .expose = iconified == c.GLFW_TRUE }) catch unreachable;
    }

    fn errorCallback(code: c_int, description: [*c]const u8) callconv(.c) void {
        std.log.scoped(.glfw).err(": {} {s}", .{ code, description });
    }
};

const std = @import("std");

const root = @import("zerotty").system.platform;
const keyboard = @import("zerotty").system.input.keyboard;
const mouse = @import("zerotty").system.input.mouse;
const c = @import("c_glfw");

const Allocator = std.mem.Allocator;
