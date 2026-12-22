pub const MouseButton = enum(u8) {
    left = 0,
    right,
    middle,
    button_4,
    button_5,
    _,
};

pub const ButtonState = enum {
    press,
    release,
};

pub const MouseButtonEvent = struct {
    button: MouseButton,
    state: ButtonState,

    x: f32 = 0,
    y: f32 = 0,
};

pub const MouseMoveEvent = struct {
    x: f32,
    y: f32,
    dx: f32 = 0,
    dy: f32 = 0,
    /// Button held during this motion, if any (for drag reporting).
    button: ?MouseButton = null,
};

pub const MouseScrollEvent = struct {
    x_offset: f32,
    y_offset: f32,
};

pub const MouseEvent = union(enum) {
    button: MouseButtonEvent,
    scroll: MouseScrollEvent,
    move: MouseMoveEvent,
};
