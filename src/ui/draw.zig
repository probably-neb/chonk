const std = @import("std");
const assert = std.debug.assert;
const rl = @import("raylib");
const text = @import("text");
const ui = @import("ui.zig");

const Scissor = struct {
    screen: ui.Rect,
    current: ?ui.Rect = null,

    fn set(scissor: *Scissor, rect: ui.Rect) void {
        const wanted: ?ui.Rect = if (std.meta.eql(rect, scissor.screen)) null else rect;
        if (std.meta.eql(wanted, scissor.current)) return;
        if (scissor.current != null) rl.endScissorMode();
        if (wanted) |r| rl.beginScissorMode(r.x, r.y, r.w, r.h);
        scissor.current = wanted;
    }

    fn end(scissor: *Scissor) void {
        if (scissor.current != null) rl.endScissorMode();
        scissor.current = null;
    }
};

pub fn draw(root: *ui.Box) void {
    assert(root.parent == null);
    var scissor: Scissor = .{ .screen = root.rect };
    defer scissor.end();
    var node: ?*ui.Box = root;
    while (node) |box| : (node = ui.tree_next_pre_order(box, root)) {
        if (box.rect.intersect(box.clip_rect).is_empty()) continue;
        scissor.set(box.clip_rect);
        if (box.flags.draw_background) background_draw(box);
        if (box.custom_draw) |custom| custom.function(box, custom.data);
        if (box.flags.draw_border) border_draw(box);
        if (box.flags.draw_text and box.display_string.len > 0) {
            const columns: ui.Rect = .{
                .x = box.rect.x,
                .y = box.clip_rect.y,
                .w = box.rect.w,
                .h = box.clip_rect.h,
            };
            scissor.set(columns.intersect(box.clip_rect));
            text_draw(box);
        }
    }
}

pub fn rl_color(color: ui.Color) rl.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a };
}

fn rectangle(rect: ui.Rect) rl.Rectangle {
    return .{
        .x = @floatFromInt(rect.x),
        .y = @floatFromInt(rect.y),
        .width = @floatFromInt(rect.w),
        .height = @floatFromInt(rect.h),
    };
}

fn roundness(box: *const ui.Box) f32 {
    const side: f32 = @floatFromInt(@max(@min(box.rect.w, box.rect.h), 1));
    return @min(1, box.corner_radius_px * 2 / side);
}

fn background_draw(box: *const ui.Box) void {
    assert(box.flags.draw_background);
    const color = if (box.flags.draw_hot_effects)
        ui.Color.lerp(box.bg_color, box.hot_bg_color, box.hot_t)
    else
        box.bg_color;
    if (color.a == 0) return;
    if (box.corner_radius_px > 0) {
        rl.drawRectangleRounded(rectangle(box.rect), roundness(box), 8, rl_color(color));
    } else {
        rl.drawRectangleRec(rectangle(box.rect), rl_color(color));
    }
}

fn border_draw(box: *const ui.Box) void {
    assert(box.flags.draw_border);
    const width = box.border_width_px;
    if (width <= 0 or box.border_color.a == 0) return;
    const color = rl_color(box.border_color);
    const flags = box.flags;
    const all_sides = flags.draw_side_top and flags.draw_side_bottom and
        flags.draw_side_left and flags.draw_side_right;
    const rect = rectangle(box.rect);
    if (all_sides and box.corner_radius_px > 0) {
        rl.drawRectangleRoundedLinesEx(rect, roundness(box), 8, width, color);
        return;
    }
    if (flags.draw_side_top) rl.drawRectangleRec(.{
        .x = rect.x,
        .y = rect.y,
        .width = rect.width,
        .height = width,
    }, color);
    if (flags.draw_side_bottom) rl.drawRectangleRec(.{
        .x = rect.x,
        .y = rect.y + rect.height - width,
        .width = rect.width,
        .height = width,
    }, color);
    if (flags.draw_side_left) rl.drawRectangleRec(.{
        .x = rect.x,
        .y = rect.y,
        .width = width,
        .height = rect.height,
    }, color);
    if (flags.draw_side_right) rl.drawRectangleRec(.{
        .x = rect.x + rect.width - width,
        .y = rect.y,
        .width = width,
        .height = rect.height,
    }, color);
}

fn text_draw(box: *const ui.Box) void {
    assert(box.display_string.len > 0);
    const padding_x = box.padding_px[0];
    const x_start = @as(f32, @floatFromInt(box.rect.x)) + padding_x;
    const width_available = @as(f32, @floatFromInt(box.rect.w)) - padding_x * 2;
    const free_x = @max(width_available - box.text_size_px[0], 0);
    const x = x_start + free_x * box.text_align.factor();
    const y = text.font_system.line_top_for_baseline(
        box.font_face,
        box.font_size_px,
        @floatFromInt(box.text_baseline_y),
    );
    text.font_system.draw_text(
        box.font_face,
        box.display_string,
        .{ .x = @round(x), .y = @round(y) },
        box.font_size_px,
        box.text_spacing_px,
        rl_color(box.fg_color),
    );
}
