const std = @import("std");
const assert = std.debug.assert;
const ui = @import("ui.zig");
const Box = ui.Box;
const Axis = ui.Axis;
const Size = ui.Size;

pub fn layout(root: *Box, screen_width_px: u16, screen_height_px: u16) void {
    assert(root.parent == null);
    root.pref_size = .{
        .pixels(@floatFromInt(screen_width_px), 1),
        .pixels(@floatFromInt(screen_height_px), 1),
    };
    root.rect = .{ .w = screen_width_px, .h = screen_height_px };
    inline for (.{ Axis.x, Axis.y }) |axis| {
        sizes_standalone(root, axis);
        sizes_upwards(root, axis);
        sizes_downwards(root, axis);
        sizes_constrain(root, axis);
        positions(root, axis);
    }
    clip_rects(root);
    text_baselines(root);
}

pub fn layout_now(box: *Box) void {
    assert(box.laid_out_origin == null);
    inline for (.{ Axis.x, Axis.y }) |axis| {
        const axis_index = @backingInt(axis);
        const size_px = size_resolved(box, axis);
        box.pref_size[axis_index] = .pixels(size_px, 1);
        if (axis == .x) box.rect.w = pixel_snap(size_px) else box.rect.h = pixel_snap(size_px);
        sizes_standalone(box, axis);
        sizes_upwards(box, axis);
        sizes_downwards(box, axis);
        sizes_constrain(box, axis);
        positions(box, axis);
    }
    text_baselines(box);
    box.laid_out_origin = .{ box.rect.x, box.rect.y };
}

fn size_resolved(box: *Box, comptime axis: Axis) f32 {
    const axis_index = @backingInt(axis);
    if (box.laid_out_origin != null) return box.fixed_size[axis_index];
    const size = box.pref_size[axis_index];
    const parent = box.parent;
    const along_parent = if (parent) |p|
        p.child_layout_axis == axis and !is_floating(box, axis)
    else
        false;
    assert(!along_parent or size.strictness == 1);
    var resolved: f32 = switch (size.kind) {
        .pixels => size.value,
        .text => text: {
            const box_insets = insets(box, axis);
            break :text @ceil(box.text_size_px[axis_index]) + box_insets.before +
                box_insets.after;
        },
        .children_sum => children: {
            sizes_standalone(box, axis);
            sizes_upwards(box, axis);
            sizes_downwards(box, axis);
            break :children box.fixed_size[axis_index];
        },
        .parent_fraction => fraction: {
            assert(!along_parent);
            break :fraction @round(size_inner_resolved(parent.?, axis) * size.value);
        },
        .none => unreachable,
    };
    if (parent) |p| {
        const parent_fits_children = p.pref_size[axis_index].kind == .children_sum;
        if (!along_parent and !allows_overflow(p, axis) and !parent_fits_children and
            !is_floating(box, axis))
        {
            resolved = @min(resolved, size_inner_resolved(p, axis));
        }
    }
    return @max(resolved, box.min_size[axis_index]);
}

fn size_inner_resolved(box: *Box, comptime axis: Axis) f32 {
    if (box.pref_size[@backingInt(axis)].kind == .children_sum) return 0;
    const box_insets = insets(box, axis);
    return @max(size_resolved(box, axis) - box_insets.before - box_insets.after, 0);
}

fn is_laid_out(box: *const Box, root: *const Box) bool {
    return box != root and box.laid_out_origin != null;
}

fn next_pre_order(current: *Box, root: *const Box) ?*Box {
    if (!is_laid_out(current, root)) return ui.tree_next_pre_order(current, root);
    var node = current;
    while (node != root) {
        if (node.next) |sibling| return sibling;
        node = node.parent orelse return null;
    }
    return null;
}

fn first_post_order(root: *Box, subtree: *Box) *Box {
    var node = subtree;
    while (node.first) |first| {
        if (is_laid_out(node, root)) break;
        node = first;
    }
    return node;
}

fn next_post_order(current: *Box, root: *Box) ?*Box {
    if (current == root) return null;
    if (current.next) |sibling| return first_post_order(root, sibling);
    return current.parent;
}

fn contents_shift(box: *Box, comptime axis: Axis) void {
    const offset = rect_position(box, axis) - box.laid_out_origin.?[@backingInt(axis)];
    if (axis == .y) box.text_baseline_y += offset;
    var node: ?*Box = box.first orelse return;
    while (node) |descendant| : (node = ui.tree_next_pre_order(descendant, box)) {
        if (axis == .x) {
            descendant.rect.x += offset;
        } else {
            descendant.rect.y += offset;
            descendant.text_baseline_y += offset;
        }
    }
}

const Insets = struct { before: f32, after: f32 };

fn insets(box: *const Box, comptime axis: Axis) Insets {
    const border = if (box.flags.draw_border) box.border_width_px else 0;
    const padding = box.padding_px[@backingInt(axis)];
    const side_before = if (axis == .x) box.flags.draw_side_left else box.flags.draw_side_top;
    const side_after = if (axis == .x) box.flags.draw_side_right else box.flags.draw_side_bottom;
    return .{
        .before = padding + if (side_before) border else 0,
        .after = padding + if (side_after) border else 0,
    };
}

fn size_inner(box: *const Box, comptime axis: Axis) f32 {
    const box_insets = insets(box, axis);
    return @max(box.fixed_size[@backingInt(axis)] - box_insets.before - box_insets.after, 0);
}

fn allows_overflow(box: *const Box, comptime axis: Axis) bool {
    return if (axis == .x) box.flags.allow_overflow_x else box.flags.allow_overflow_y;
}

fn is_floating(box: *const Box, comptime axis: Axis) bool {
    return if (axis == .x) box.flags.floating_x else box.flags.floating_y;
}

fn gaps_total(box: *const Box, comptime axis: Axis) f32 {
    if (axis != box.child_layout_axis) return 0;
    var flow_count: u32 = 0;
    var child = box.first;
    while (child) |c| : (child = c.next) {
        if (!is_floating(c, axis)) flow_count += 1;
    }
    if (flow_count <= 1) return 0;
    return box.child_gap_px * @as(f32, @floatFromInt(flow_count - 1));
}

fn size_available(box: *const Box, comptime axis: Axis) f32 {
    return @max(size_inner(box, axis) - gaps_total(box, axis), 0);
}

fn sizes_standalone(root: *Box, comptime axis: Axis) void {
    const axis_index = @backingInt(axis);
    var node: ?*Box = root;
    while (node) |box| : (node = next_pre_order(box, root)) {
        const size = box.pref_size[axis_index];
        switch (size.kind) {
            .pixels => box.fixed_size[axis_index] = size.value,
            .text => {
                const box_insets = insets(box, axis);
                box.fixed_size[axis_index] = @ceil(box.text_size_px[axis_index]) +
                    box_insets.before + box_insets.after;
            },
            .none, .parent_fraction, .children_sum => {},
        }
    }
}

fn sizes_upwards(root: *Box, comptime axis: Axis) void {
    const axis_index = @backingInt(axis);
    var node: ?*Box = root.first;
    while (node) |box| : (node = next_pre_order(box, root)) {
        const size = box.pref_size[axis_index];
        if (size.kind != .parent_fraction) continue;
        const parent = box.parent.?;
        if (parent.pref_size[axis_index].kind == .children_sum) {
            box.fixed_size[axis_index] = 0;
        } else {
            box.fixed_size[axis_index] = @round(size_available(parent, axis) * size.value);
        }
    }
}

fn sizes_downwards(root: *Box, comptime axis: Axis) void {
    const axis_index = @backingInt(axis);
    var node: ?*Box = first_post_order(root, root);
    while (node) |box| : (node = next_post_order(box, root)) {
        if (box.pref_size[axis_index].kind != .children_sum) continue;
        var main_sum: f32 = 0;
        var cross_max: f32 = 0;
        var child = box.first;
        while (child) |c| : (child = c.next) {
            if (is_floating(c, axis)) continue;
            main_sum += c.fixed_size[axis_index];
            cross_max = @max(cross_max, c.fixed_size[axis_index]);
        }
        const is_main = axis == box.child_layout_axis;
        const content = if (is_main) main_sum + gaps_total(box, axis) else cross_max;
        const box_insets = insets(box, axis);
        box.fixed_size[axis_index] = content + box_insets.before + box_insets.after;
    }
}

fn sizes_constrain(root: *Box, comptime axis: Axis) void {
    var node: ?*Box = root;
    while (node) |box| : (node = next_pre_order(box, root)) {
        if (box.first == null or is_laid_out(box, root)) continue;
        if (allows_overflow(box, axis)) {
            children_fractions_resolve(box, axis);
        } else if (axis == box.child_layout_axis) {
            children_shrink(box, axis);
        } else {
            children_clamp(box, axis);
        }
        children_min_sizes_apply(box, axis);
    }
}

fn children_fractions_resolve(parent: *Box, comptime axis: Axis) void {
    const axis_index = @backingInt(axis);
    const available = size_available(parent, axis);
    var child = parent.first;
    while (child) |c| : (child = c.next) {
        const size = c.pref_size[axis_index];
        if (size.kind != .parent_fraction) continue;
        c.fixed_size[axis_index] = @round(available * size.value);
    }
}

fn children_shrink(parent: *Box, comptime axis: Axis) void {
    const axis_index = @backingInt(axis);
    var total: f32 = 0;
    var total_flexible: f32 = 0;
    var child = parent.first;
    while (child) |c| : (child = c.next) {
        if (is_floating(c, axis)) continue;
        total += c.fixed_size[axis_index];
        total_flexible += c.fixed_size[axis_index] * (1 - c.pref_size[axis_index].strictness);
    }
    const violation = total - size_available(parent, axis);
    if (violation <= 0 or total_flexible <= 0) return;

    const shrink_fraction = @min(violation / total_flexible, 1);
    child = parent.first;
    while (child) |c| : (child = c.next) {
        if (is_floating(c, axis)) continue;
        const flexible = c.fixed_size[axis_index] * (1 - c.pref_size[axis_index].strictness);
        c.fixed_size[axis_index] -= @max(flexible, 0) * shrink_fraction;
        assert(c.fixed_size[axis_index] >= -0.001);
    }
}

fn children_clamp(parent: *Box, comptime axis: Axis) void {
    const axis_index = @backingInt(axis);
    const inner = size_inner(parent, axis);
    var child = parent.first;
    while (child) |c| : (child = c.next) {
        if (!is_floating(c, axis)) c.fixed_size[axis_index] = @min(c.fixed_size[axis_index], inner);
    }
}

fn children_min_sizes_apply(parent: *Box, comptime axis: Axis) void {
    const axis_index = @backingInt(axis);
    var child = parent.first;
    while (child) |c| : (child = c.next) {
        c.fixed_size[axis_index] = @max(c.fixed_size[axis_index], c.min_size[axis_index]);
    }
}

fn positions(root: *Box, comptime axis: Axis) void {
    var node: ?*Box = root;
    while (node) |box| : (node = next_pre_order(box, root)) {
        if (is_laid_out(box, root)) {
            contents_shift(box, axis);
            continue;
        }
        if (box.first == null) continue;
        if (axis == box.child_layout_axis) {
            children_position_main(box, axis);
        } else {
            children_position_cross(box, axis);
        }
    }
}

fn children_position_main(parent: *Box, comptime axis: Axis) void {
    const axis_index = @backingInt(axis);
    const parent_insets = insets(parent, axis);
    const gap = parent.child_gap_px;
    var used: f32 = 0;
    var child = parent.first;
    while (child) |c| : (child = c.next) {
        if (!is_floating(c, axis)) used += c.fixed_size[axis_index] + gap;
    }
    used = @max(used - gap, 0);
    const free = @max(size_inner(parent, axis) - used, 0);
    const origin: f32 = @floatFromInt(rect_position(parent, axis));
    var cursor = origin + parent_insets.before - parent.view_offset[axis_index] +
        free * parent.child_align[axis_index].factor();

    child = parent.first;
    while (child) |c| : (child = c.next) {
        if (is_floating(c, axis)) {
            rect_axis_set(c, axis, c.fixed_position[axis_index], c.fixed_size[axis_index]);
        } else {
            rect_axis_set(c, axis, cursor, c.fixed_size[axis_index]);
            cursor += c.fixed_size[axis_index] + gap;
        }
    }
    parent.view_bounds[axis_index] = used + parent_insets.before + parent_insets.after;
}

fn children_position_cross(parent: *Box, comptime axis: Axis) void {
    const axis_index = @backingInt(axis);
    const parent_insets = insets(parent, axis);
    const inner = size_inner(parent, axis);
    const origin: f32 = @floatFromInt(rect_position(parent, axis));
    const start = origin + parent_insets.before - parent.view_offset[axis_index];
    var extent_max: f32 = 0;
    var child = parent.first;
    while (child) |c| : (child = c.next) {
        if (is_floating(c, axis)) {
            rect_axis_set(c, axis, c.fixed_position[axis_index], c.fixed_size[axis_index]);
            continue;
        }
        if (c.fixed_size[axis_index] <= 0) c.fixed_size[axis_index] = inner;
        const free = @max(inner - c.fixed_size[axis_index], 0);
        rect_axis_set(
            c,
            axis,
            start + free * parent.child_align[axis_index].factor(),
            c.fixed_size[axis_index],
        );
        extent_max = @max(extent_max, c.fixed_size[axis_index]);
    }
    parent.view_bounds[axis_index] = extent_max + parent_insets.before + parent_insets.after;
}

fn rect_position(box: *const Box, comptime axis: Axis) i32 {
    return if (axis == .x) box.rect.x else box.rect.y;
}

fn rect_axis_set(box: *Box, comptime axis: Axis, position: f32, size: f32) void {
    assert(std.math.isFinite(position) and std.math.isFinite(size));
    const start = pixel_snap(position);
    const end = pixel_snap(position + @max(size, 0));
    assert(end >= start);
    if (axis == .x) {
        box.rect.x = start;
        box.rect.w = end - start;
    } else {
        box.rect.y = start;
        box.rect.h = end - start;
    }
}

fn pixel_snap(value: f32) i32 {
    const limit: f32 = 1 << 24;
    return @intFromFloat(@round(std.math.clamp(value, -limit, limit)));
}

fn clip_rects(root: *Box) void {
    var node: ?*Box = root;
    while (node) |box| : (node = ui.tree_next_pre_order(box, root)) {
        const parent = box.parent orelse {
            box.clip_rect = box.rect;
            continue;
        };
        const inherited = parent.clip_rect;
        box.clip_rect = if (parent.flags.clip) inherited.intersect(parent.rect) else inherited;
    }
}

fn text_baselines(root: *Box) void {
    var node: ?*Box = root;
    while (node) |box| : (node = next_pre_order(box, root)) {
        if (is_laid_out(box, root)) continue;
        const center_y = @as(f32, @floatFromInt(box.rect.y)) +
            @as(f32, @floatFromInt(box.rect.h)) / 2;
        box.text_baseline_y = pixel_snap(center_y + box.text_cap_height_px / 2);
    }
}

const testing = std.testing;

fn test_tree(boxes: []Box, parents: []const ?u32) *Box {
    assert(boxes.len == parents.len);
    for (boxes, parents) |*box, parent| {
        if (parent) |parent_index| ui.push_child(&boxes[parent_index], box);
    }
    return &boxes[0];
}

test "three equal children in a row" {
    var boxes: [4]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0, 0, 0 });
    root.child_layout_axis = .x;
    for (boxes[1..]) |*child| child.pref_size = .{ .pixels(10, 1), .pixels(10, 1) };
    layout(root, 30, 10);
    for (boxes[1..], 0..) |child, index| {
        try testing.expectEqual(
            ui.Rect{ .x = @intCast(index * 10), .y = 0, .w = 10, .h = 10 },
            child.rect,
        );
    }
}

test "parent fraction child" {
    var boxes: [2]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0 });
    root.child_layout_axis = .x;
    boxes[1].pref_size = .{ .fraction(0.5, 1), .fraction(1, 1) };
    layout(root, 20, 10);
    try testing.expectEqual(ui.Rect{ .w = 10, .h = 10 }, boxes[1].rect);
}

test "children sum parent with gap and padding" {
    var boxes: [5]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0, 1, 1, 1 });
    const container = &boxes[1];
    container.pref_size = .{ .children(1), .children(1) };
    container.child_layout_axis = .x;
    container.child_gap_px = 2;
    container.padding_px = .{ 1, 3 };
    boxes[2].pref_size = .{ .pixels(5, 1), .pixels(8, 1) };
    boxes[3].pref_size = .{ .pixels(10, 1), .pixels(6, 1) };
    boxes[4].pref_size = .{ .pixels(8, 1), .pixels(4, 1) };
    layout(root, 100, 100);
    try testing.expectEqual(@as(i32, 5 + 10 + 8 + 2 * 2 + 1 * 2), container.rect.w);
    try testing.expectEqual(@as(i32, 8 + 3 * 2), container.rect.h);
    try testing.expectEqual(@as(i32, 1 + 5 + 2), boxes[3].rect.x);
}

test "overflow shrinks only flexible children" {
    var boxes: [3]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0, 0 });
    root.child_layout_axis = .x;
    boxes[1].pref_size = .{ .pixels(20, 1), .pixels(10, 1) };
    boxes[2].pref_size = .{ .pixels(20, 0), .pixels(10, 1) };
    layout(root, 30, 10);
    try testing.expectEqual(@as(i32, 20), boxes[1].rect.w);
    try testing.expectEqual(@as(i32, 10), boxes[2].rect.w);
}

test "fill takes the space left after strict siblings" {
    var boxes: [4]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0, 0, 0 });
    root.child_layout_axis = .x;
    root.child_gap_px = 5;
    boxes[1].pref_size = .{ .pixels(20, 1), .pixels(10, 1) };
    boxes[2].pref_size = .{ Size.fill, .pixels(10, 1) };
    boxes[3].pref_size = .{ .pixels(30, 1), .pixels(10, 1) };
    layout(root, 100, 10);
    try testing.expectEqual(@as(i32, 100 - 20 - 30 - 10), boxes[2].rect.w);
    try testing.expectEqual(@as(i32, 100 - 30), boxes[3].rect.x);
}

test "child alignment centers on both axes" {
    var boxes: [2]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0 });
    root.child_align = .{ .center, .center };
    boxes[1].pref_size = .{ .pixels(10, 1), .pixels(4, 1) };
    layout(root, 30, 20);
    try testing.expectEqual(ui.Rect{ .x = 10, .y = 8, .w = 10, .h = 4 }, boxes[1].rect);
}

test "floating box uses fixed position" {
    var boxes: [3]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0, 0 });
    boxes[1].pref_size = .{ .fraction(1, 1), .pixels(5, 1) };
    boxes[2].pref_size = .{ .pixels(10, 1), .pixels(3, 1) };
    boxes[2].flags.floating_x = true;
    boxes[2].flags.floating_y = true;
    boxes[2].fixed_position = .{ 30, 10 };
    layout(root, 80, 24);
    try testing.expectEqual(ui.Rect{ .x = 30, .y = 10, .w = 10, .h = 3 }, boxes[2].rect);
}

test "border insets reduce available space" {
    var boxes: [2]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0 });
    root.flags = ui.BoxFlags.border_all;
    root.border_width_px = 2;
    boxes[1].pref_size = .{ .fraction(1, 1), .fraction(1, 1) };
    layout(root, 20, 10);
    try testing.expectEqual(ui.Rect{ .x = 2, .y = 2, .w = 16, .h = 6 }, boxes[1].rect);
}

test "text size adds padding" {
    var boxes: [2]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0 });
    boxes[1].text_size_px = .{ 5, 1 };
    boxes[1].padding_px = .{ 1, 0 };
    boxes[1].pref_size = .{ .text(1), .text(1) };
    layout(root, 80, 24);
    try testing.expectEqual(ui.Rect{ .w = 7, .h = 1 }, boxes[1].rect);
}

test "fraction child inside a children sum row fills the row height" {
    var boxes: [5]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0, 1, 2, 2 });
    boxes[1].pref_size = .{ .fraction(1, 1), .children(1) };
    boxes[2].pref_size = .{ .fraction(1, 1), .children(1) };
    boxes[2].child_layout_axis = .x;
    boxes[3].text_size_px = .{ 7, 1 };
    boxes[3].pref_size = .{ .text(1), .fraction(1, 0) };
    boxes[4].pref_size = .{ .pixels(7, 1), .pixels(3, 1) };
    layout(root, 80, 24);
    try testing.expectEqual(@as(i32, 3), boxes[2].rect.h);
    try testing.expectEqual(@as(i32, 3), boxes[1].rect.h);
    try testing.expectEqual(@as(i32, 3), boxes[3].rect.h);
}

test "scrolled children move up and are clipped by their parent" {
    var boxes: [4]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0, 1, 1 });
    boxes[1].pref_size = .{ .fraction(1, 1), .pixels(10, 1) };
    boxes[1].flags.clip = true;
    boxes[1].view_offset = .{ 0, 15 };
    boxes[2].pref_size = .{ .fraction(1, 1), .pixels(10, 1) };
    boxes[3].pref_size = .{ .fraction(1, 1), .pixels(10, 1) };
    layout(root, 20, 30);
    try testing.expectEqual(@as(i32, -15), boxes[2].rect.y);
    try testing.expectEqual(@as(i32, -5), boxes[3].rect.y);
    try testing.expectEqual(@as(f32, 20), boxes[1].view_bounds[1]);
    try testing.expect(!boxes[2].hit(5, 0));
    try testing.expect(boxes[3].hit(5, 4));
}

test "laid out subtree keeps its edits and moves with its box" {
    var boxes: [5]Box = @splat(.{});
    const root = test_tree(&boxes, &.{ null, 0, 0, 2, 2 });
    root.child_layout_axis = .y;
    root.pref_size = .{ .pixels(30, 1), .pixels(30, 1) };
    boxes[1].pref_size = .{ .fraction(1, 1), .pixels(7, 1) };
    const row = &boxes[2];
    row.pref_size = .{ Size.fill, .pixels(10, 1) };
    row.child_layout_axis = .x;
    row.child_align = .{ .start, .center };
    boxes[3].pref_size = .{ .pixels(4, 1), .pixels(2, 1) };
    boxes[4].pref_size = .{ Size.fill, Size.fill };
    boxes[4].text_cap_height_px = 6;
    row.rect = .{ .x = 2, .y = 40 };
    layout_now(row);
    try testing.expectEqual(ui.Rect{ .x = 2, .y = 44, .w = 4, .h = 2 }, boxes[3].rect);
    try testing.expectEqual(ui.Rect{ .x = 6, .y = 40, .w = 26, .h = 10 }, boxes[4].rect);
    try testing.expectEqual(@as(i32, 48), boxes[4].text_baseline_y);
    boxes[3].rect.y = 41;
    boxes[4].text_baseline_y = 49;

    layout(root, 30, 30);
    try testing.expectEqual(ui.Rect{ .x = 0, .y = 7, .w = 30, .h = 10 }, row.rect);
    try testing.expectEqual(ui.Rect{ .x = 0, .y = 8, .w = 4, .h = 2 }, boxes[3].rect);
    try testing.expectEqual(ui.Rect{ .x = 4, .y = 7, .w = 26, .h = 10 }, boxes[4].rect);
    try testing.expectEqual(@as(i32, 16), boxes[4].text_baseline_y);
}
