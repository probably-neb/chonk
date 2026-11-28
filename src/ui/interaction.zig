const std = @import("std");
const assert = std.debug.assert;
const ui = @import("ui.zig");
const BoxKey = ui.BoxKey;

pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    _padding: u5 = 0,
};

pub const MouseButton = enum { none, left, middle, right };

pub const EventKind = enum { mouse_press, mouse_release, mouse_move, scroll, key_press };

pub const Key = enum {
    none,
    codepoint,
    escape,
    enter,
    tab,
    backspace,
    delete,
    home,
    end,
    page_up,
    page_down,
    up,
    down,
    left,
    right,
};

pub const Event = struct {
    kind: EventKind,
    key: Key = .none,
    codepoint: u21 = 0,
    mods: Modifiers = .{},
    mouse_button: MouseButton = .none,
    position: [2]i32 = .{ 0, 0 },
    scroll: [2]i16 = .{ 0, 0 },
    consumed: bool = false,
};

pub const event_count_max = 64;
pub const scroll_step_px: f32 = 48;
const focusable_count_max = 256;
const animation_rate_per_s: f32 = 15;

const State = struct {
    events: [event_count_max]Event = undefined,
    event_count: u32 = 0,
    events_dropped: u32 = 0,
    mouse_position: [2]i32 = .{ -1, -1 },
    hot_key: BoxKey = .none,
    active_key: [2]BoxKey = .{ .none, .none },
    focus_hot_key: BoxKey = .none,
    focus_active_key: BoxKey = .none,
};

var state: State = .{};

pub fn reset() void {
    state = .{};
}

pub fn events_clear() void {
    state.event_count = 0;
    state.events_dropped = 0;
}

pub fn event_push(event: Event) void {
    assert(state.event_count <= event_count_max);
    if (state.event_count == event_count_max) {
        state.events_dropped += 1;
        return;
    }
    state.events[state.event_count] = event;
    state.event_count += 1;
    if (event.kind != .key_press) state.mouse_position = event.position;
}

pub fn events() []Event {
    return state.events[0..state.event_count];
}

pub fn mouse_position() [2]i32 {
    return state.mouse_position;
}

pub fn hot_key() BoxKey {
    return state.hot_key;
}

pub fn focus_hot_key() BoxKey {
    return state.focus_hot_key;
}

pub fn active_key(button: MouseButton) BoxKey {
    return switch (button) {
        .left => state.active_key[0],
        .right => state.active_key[1],
        .none, .middle => .none,
    };
}

pub fn process_events(root: *ui.Box) void {
    hot_box_update(root);
    focus_mouse_update(root);
    focus_navigation_update(root);
}

fn hot_box_update(root: *ui.Box) void {
    var position = state.mouse_position;
    for (events()) |event| {
        if (event.kind == .mouse_press) {
            position = event.position;
            break;
        }
    }
    state.hot_key = topmost_at(root, position, .clickable);
}

const Want = enum { clickable, focusable };

fn box_wanted(box: *const ui.Box, want: Want) bool {
    if (box.flags.disabled or box.key == .none) return false;
    return switch (want) {
        .clickable => box.flags.clickable,
        .focusable => (box.flags.focus_hot or box.flags.focus_active) and !box.flags.focus_nav_skip,
    };
}

fn topmost_at(root: *ui.Box, position: [2]i32, want: Want) BoxKey {
    var result: BoxKey = .none;
    var node: ?*ui.Box = root;
    while (node) |box| : (node = ui.tree_next_pre_order(box, root)) {
        if (box_wanted(box, want) and box.hit(position[0], position[1])) result = box.key;
    }
    return result;
}

fn focus_mouse_update(root: *ui.Box) void {
    for (events()) |event| {
        if (event.consumed or event.kind != .mouse_press) continue;
        const key = topmost_at(root, event.position, .focusable);
        if (key != .none) state.focus_hot_key = key;
    }
}

fn focus_navigation_update(root: *ui.Box) void {
    var focusable: [focusable_count_max]*ui.Box = undefined;
    var focusable_count: u32 = 0;
    var current: ?u32 = null;
    var node: ?*ui.Box = root;
    while (node) |box| : (node = ui.tree_next_pre_order(box, root)) {
        if (!box_wanted(box, .focusable) or focusable_count == focusable_count_max) continue;
        if (box.key == state.focus_hot_key) current = focusable_count;
        focusable[focusable_count] = box;
        focusable_count += 1;
    }
    if (focusable_count == 0) {
        state.focus_hot_key = .none;
        state.focus_active_key = .none;
        return;
    }

    for (state.events[0..state.event_count]) |*event| {
        if (event.consumed or event.kind != .key_press or event.key != .tab) continue;
        const last = focusable_count - 1;
        current = if (event.mods.shift)
            if (current) |index| (index + last) % focusable_count else last
        else if (current) |index| (index + 1) % focusable_count else 0;
        event.consumed = true;
    }

    if (current) |index| {
        assert(index < focusable_count);
        const focused = focusable[index];
        state.focus_hot_key = focused.key;
        state.focus_active_key = if (focused.flags.focus_active) focused.key else .none;
    } else {
        state.focus_hot_key = .none;
        state.focus_active_key = .none;
    }
}

pub fn signal_from_box(box: *ui.Box) ui.Signal {
    var signal: ui.Signal = .{ .mouse_position = state.mouse_position };
    if (box.flags.disabled or box.key == .none) return signal;

    const mouse_in = box.hit(state.mouse_position[0], state.mouse_position[1]);
    signal.flags.mouse_over = mouse_in;
    signal.flags.hovering = mouse_in and box.flags.clickable and box.key == state.hot_key;

    for (state.events[0..state.event_count]) |*event| {
        if (event.consumed) continue;
        switch (event.kind) {
            .mouse_press => signal_mouse_press(box, event, &signal),
            .mouse_release => signal_mouse_release(box, event, &signal),
            .scroll => signal_scroll(box, event, &signal),
            .key_press => signal_key(box, event, &signal),
            .mouse_move => {},
        }
    }

    if (box.flags.view_scroll) view_offset_clamp(box);
    const active = state.active_key[0] == box.key or state.active_key[1] == box.key;
    signal.flags.dragging = active;
    box_animate(box, signal.flags.hovering, active);
    return signal;
}

fn signal_mouse_press(box: *ui.Box, event: *Event, signal: *ui.Signal) void {
    assert(event.kind == .mouse_press);
    if (!box.flags.clickable or box.key != state.hot_key) return;
    if (!box.hit(event.position[0], event.position[1])) return;
    switch (event.mouse_button) {
        .left => {
            signal.flags.left_pressed = true;
            state.active_key[0] = box.key;
        },
        .right => {
            signal.flags.right_pressed = true;
            state.active_key[1] = box.key;
        },
        .none, .middle => return,
    }
    event.consumed = true;
}

fn signal_mouse_release(box: *ui.Box, event: *Event, signal: *ui.Signal) void {
    assert(event.kind == .mouse_release);
    const slot: u1 = switch (event.mouse_button) {
        .left => 0,
        .right => 1,
        .none, .middle => return,
    };
    if (state.active_key[slot] != box.key) return;
    const inside = box.hit(event.position[0], event.position[1]);
    if (slot == 0) {
        signal.flags.left_released = true;
        signal.flags.left_clicked = inside;
    } else {
        signal.flags.right_released = true;
        signal.flags.right_clicked = inside;
    }
    state.active_key[slot] = .none;
    event.consumed = true;
}

fn signal_scroll(box: *ui.Box, event: *Event, signal: *ui.Signal) void {
    assert(event.kind == .scroll);
    if (!box.flags.view_scroll or !box.hit(event.position[0], event.position[1])) return;
    signal.scroll[0] +|= event.scroll[0];
    signal.scroll[1] +|= event.scroll[1];
    box.view_offset_target[0] -= @as(f32, @floatFromInt(event.scroll[0])) * scroll_step_px;
    box.view_offset_target[1] -= @as(f32, @floatFromInt(event.scroll[1])) * scroll_step_px;
    event.consumed = true;
}

fn signal_key(box: *ui.Box, event: *Event, signal: *ui.Signal) void {
    assert(event.kind == .key_press);
    const focused = box.key == state.focus_hot_key;
    const hovered_scroll = box.flags.view_scroll and box.hit(
        state.mouse_position[0],
        state.mouse_position[1],
    );
    if (!focused and !hovered_scroll) return;
    const activates = event.key == .enter or (event.key == .codepoint and event.codepoint == ' ');
    if (focused and box.flags.keyboard_clickable and activates) {
        signal.flags.keyboard_pressed = true;
        signal.flags.commit = true;
        event.consumed = true;
        return;
    }
    if (!box.flags.view_scroll) return;
    const page_px: f32 = @floatFromInt(box.rect.h);
    const target = &box.view_offset_target[1];
    switch (event.key) {
        .up => target.* -= scroll_step_px,
        .down => target.* += scroll_step_px,
        .page_up => target.* -= page_px,
        .page_down => target.* += page_px,
        .home => target.* = 0,
        .end => target.* = box.view_bounds[1],
        else => return,
    }
    event.consumed = true;
}

fn view_offset_clamp(box: *ui.Box) void {
    assert(box.flags.view_scroll);
    const visible: [2]f32 = .{ @floatFromInt(box.rect.w), @floatFromInt(box.rect.h) };
    for (&box.view_offset_target, box.view_bounds, visible) |*target, bounds, size| {
        target.* = std.math.clamp(target.*, 0, @max(0, bounds - size));
    }
}

fn box_animate(box: *ui.Box, hovering: bool, active: bool) void {
    const step = animation_rate_per_s * ui.frame_dt();
    box.hot_t = approach(box.hot_t, hovering, step);
    box.active_t = approach(box.active_t, active, step);
    box.focus_hot_t = approach(box.focus_hot_t, state.focus_hot_key == box.key, step);
    box.focus_active_t = approach(box.focus_active_t, state.focus_active_key == box.key, step);
    box.disabled_t = approach(box.disabled_t, box.flags.disabled, step);
    const values = [_]f32{
        box.hot_t,
        box.active_t,
        box.focus_hot_t,
        box.focus_active_t,
        box.disabled_t,
    };
    for (values) |value| {
        if (value > 0 and value < 1) ui.set_animating();
    }
}

fn approach(current: f32, on: bool, step: f32) f32 {
    assert(current >= 0 and current <= 1);
    return if (on) @min(1, current + step) else @max(0, current - step);
}

const testing = std.testing;

fn test_frame_button() struct { *ui.Box, ui.Signal } {
    ui.set_next_size(.pixels(50, 1), .pixels(20, 1));
    const button = ui.build_box("button", .{ .clickable = true });
    return .{ button, ui.box_signal(button) };
}

test "press then release over a box clicks it" {
    try ui.test_init();
    defer ui.test_deinit();
    _ = ui.begin_build(200, 100, 1.0 / 60.0);
    _ = test_frame_button();
    ui.end_build();

    events_clear();
    event_push(.{ .kind = .mouse_press, .mouse_button = .left, .position = .{ 10, 10 } });
    _ = ui.begin_build(200, 100, 1.0 / 60.0);
    _, const pressed = test_frame_button();
    ui.end_build();
    try testing.expect(pressed.pressed());
    try testing.expect(pressed.hovering());
    try testing.expect(!pressed.clicked());

    events_clear();
    event_push(.{ .kind = .mouse_release, .mouse_button = .left, .position = .{ 12, 11 } });
    _ = ui.begin_build(200, 100, 1.0 / 60.0);
    _, const released = test_frame_button();
    ui.end_build();
    try testing.expect(released.clicked());
}

test "release outside the box does not click" {
    try ui.test_init();
    defer ui.test_deinit();
    _ = ui.begin_build(200, 100, 1.0 / 60.0);
    _ = test_frame_button();
    ui.end_build();

    events_clear();
    event_push(.{ .kind = .mouse_press, .mouse_button = .left, .position = .{ 10, 10 } });
    event_push(.{ .kind = .mouse_release, .mouse_button = .left, .position = .{ 150, 90 } });
    _ = ui.begin_build(200, 100, 1.0 / 60.0);
    _, const signal = test_frame_button();
    ui.end_build();
    try testing.expect(signal.pressed());
    try testing.expect(signal.flags.left_released);
    try testing.expect(!signal.clicked());
}

test "scrolling moves the target and clamps to the content" {
    try ui.test_init();
    defer ui.test_deinit();
    var frame: u32 = 0;
    while (frame < 3) : (frame += 1) {
        events_clear();
        if (frame > 0) event_push(.{
            .kind = .scroll,
            .position = .{ 5, 5 },
            .scroll = .{ 0, -100 },
        });
        _ = ui.begin_build(200, 100, 1.0 / 60.0);
        ui.set_next_size(.pixels(100, 1), .pixels(50, 1));
        const list = ui.push_parent_box("list", .{ .view_scroll = true, .clip = true });
        var row: u32 = 0;
        while (row < 4) : (row += 1) {
            ui.set_next_size(.fraction(1, 1), .pixels(40, 1));
            _ = ui.build_box(ui.print("row{d}", .{row}), .{});
        }
        ui.pop_parent();
        _ = ui.box_signal(list);
        if (frame == 2) try testing.expectEqual(@as(f32, 160 - 50), list.view_offset_target[1]);
        ui.end_build();
    }
}

test "event budget drops extra events" {
    events_clear();
    var index: u32 = 0;
    while (index < event_count_max + 5) : (index += 1) event_push(.{ .kind = .mouse_move });
    try testing.expectEqual(@as(usize, event_count_max), events().len);
    try testing.expectEqual(@as(u32, 5), state.events_dropped);
}
