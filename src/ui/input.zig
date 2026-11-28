const std = @import("std");
const assert = std.debug.assert;
const rl = @import("raylib");
const interaction = @import("interaction.zig");
const Event = interaction.Event;
const Key = interaction.Key;
const MouseButton = interaction.MouseButton;

pub fn events_poll() void {
    interaction.events_clear();
    const mouse = rl.getMousePosition();
    const position: [2]i32 = .{ @intFromFloat(@round(mouse.x)), @intFromFloat(@round(mouse.y)) };
    const mods: interaction.Modifiers = .{
        .shift = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift),
        .alt = rl.isKeyDown(.left_alt) or rl.isKeyDown(.right_alt),
        .ctrl = rl.isKeyDown(.left_control) or rl.isKeyDown(.right_control),
    };
    interaction.event_push(.{ .kind = .mouse_move, .mods = mods, .position = position });
    mouse_buttons_poll(position, mods);

    const wheel = rl.getMouseWheelMoveV();
    if (wheel.x != 0 or wheel.y != 0) {
        interaction.event_push(.{
            .kind = .scroll,
            .mods = mods,
            .position = position,
            .scroll = .{ wheel_notches(wheel.x), wheel_notches(wheel.y) },
        });
    }
    keys_poll(mods);
}

fn mouse_buttons_poll(position: [2]i32, mods: interaction.Modifiers) void {
    const buttons = [_]struct { rl.MouseButton, MouseButton }{
        .{ .left, .left },
        .{ .middle, .middle },
        .{ .right, .right },
    };
    for (buttons) |button| {
        if (rl.isMouseButtonPressed(button[0])) {
            interaction.event_push(.{
                .kind = .mouse_press,
                .mods = mods,
                .mouse_button = button[1],
                .position = position,
            });
        }
        if (rl.isMouseButtonReleased(button[0])) {
            interaction.event_push(.{
                .kind = .mouse_release,
                .mods = mods,
                .mouse_button = button[1],
                .position = position,
            });
        }
    }
}

fn wheel_notches(value: f32) i16 {
    assert(std.math.isFinite(value));
    return @intFromFloat(std.math.clamp(@round(value), -1000, 1000));
}

fn keys_poll(mods: interaction.Modifiers) void {
    var codepoint_count: u32 = 0;
    while (codepoint_count < interaction.event_count_max) : (codepoint_count += 1) {
        const codepoint = rl.getCharPressed();
        if (codepoint <= 0) break;
        interaction.event_push(.{
            .kind = .key_press,
            .key = .codepoint,
            .codepoint = @intCast(codepoint),
            .mods = mods,
        });
    }
    var key_count: u32 = 0;
    while (key_count < interaction.event_count_max) : (key_count += 1) {
        const raylib_key = rl.getKeyPressed();
        if (raylib_key == .null) break;
        const key = key_from_raylib(raylib_key) orelse continue;
        interaction.event_push(.{ .kind = .key_press, .key = key, .mods = mods });
    }
}

fn key_from_raylib(key: rl.KeyboardKey) ?Key {
    return switch (key) {
        .escape => .escape,
        .enter, .kp_enter => .enter,
        .tab => .tab,
        .backspace => .backspace,
        .delete => .delete,
        .home => .home,
        .end => .end,
        .page_up => .page_up,
        .page_down => .page_down,
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        else => null,
    };
}
