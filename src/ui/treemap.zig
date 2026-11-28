const std = @import("std");
const assert = std.debug.assert;
const rl = @import("raylib");
const ui = @import("ui.zig");
const text = @import("text");

pub const item_area_min_px2: f32 = 24;
pub const gap_px: f32 = 1;
pub const remainder_color: ui.Color = .hex(0xe4e4e7);
pub const color_small: ui.Color = .hex(0xdbeafe);
pub const color_large: ui.Color = .hex(0x1e40af);
pub const label_font_px: f32 = 13;
const label_inset_px: f32 = 6;

const Region = struct { x: f32, y: f32, w: f32, h: f32 };

const Shades = struct {
    log_min: f32,
    log_range: f32,

    fn init(sizes: []const u64) Shades {
        assert(sizes.len > 0);
        var smallest = sizes[sizes.len - 1];
        var index = sizes.len;
        while (smallest == 0 and index > 1) : (index -= 1) smallest = sizes[index - 2];
        const log_max = @log(@as(f32, @floatFromInt(@max(sizes[0], 1))));
        const log_min = @log(@as(f32, @floatFromInt(@max(smallest, 1))));
        return .{ .log_min = log_min, .log_range = log_max - log_min };
    }

    fn shade(shades: Shades, size: u64) f32 {
        const log_size = @log(@as(f32, @floatFromInt(@max(size, 1))));
        const t = if (shades.log_range <= 0) 1 else (log_size - shades.log_min) / shades.log_range;
        return std.math.clamp(t, 0, 1);
    }
};

const Items = struct {
    sizes: []const u64,
    names: []const []const u8,
    scale: f32,
    shades: Shades,
};

pub fn draw(sizes: []const u64, names: []const []const u8, rect: ui.Rect) void {
    assert(names.len == 0 or names.len == sizes.len);
    if (sizes.len == 0 or rect.is_empty()) return;
    assert(sizes_sorted_descending(sizes));
    var total: f64 = 0;
    for (sizes) |size| total += @floatFromInt(size);
    if (total == 0) return;

    var region: Region = .{
        .x = @floatFromInt(rect.x),
        .y = @floatFromInt(rect.y),
        .w = @floatFromInt(rect.w),
        .h = @floatFromInt(rect.h),
    };
    const scale: f32 = @floatCast(@as(f64, region.w * region.h) / total);
    const items: Items = .{
        .sizes = sizes,
        .names = names,
        .scale = scale,
        .shades = .init(sizes),
    };

    var row_start: usize = 0;
    var row_sum: f32 = 0;
    var index: usize = 0;
    while (index < sizes.len) {
        const weight = @as(f32, @floatFromInt(sizes[index])) * scale;
        if (index == row_start and weight < item_area_min_px2) break;
        const side = @min(region.w, region.h);
        const row_max = @as(f32, @floatFromInt(sizes[row_start])) * scale;
        const keep_growing = index == row_start or
            worst_ratio(row_sum + weight, row_max, weight, side) <=
                worst_ratio(
                    row_sum,
                    row_max,
                    @as(f32, @floatFromInt(sizes[index - 1])) * scale,
                    side,
                );
        if (keep_growing) {
            row_sum += weight;
            index += 1;
            continue;
        }
        row_flush(&region, items, row_start, index, row_sum);
        row_start = index;
        row_sum = 0;
    }
    if (index > row_start) row_flush(&region, items, row_start, index, row_sum);
    if (index < sizes.len) {
        const remainder = item_fill(region, remainder_color);
        var label_buffer: [64]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buffer, "{d} smaller items", .{
            sizes.len - index,
        }) catch "";
        item_label(remainder, label, 0);
    }
}

fn sizes_sorted_descending(sizes: []const u64) bool {
    if (!std.debug.runtime_safety) return true;
    for (sizes[0 .. sizes.len - 1], sizes[1..]) |a, b| {
        if (a < b) return false;
    }
    return true;
}

fn worst_ratio(sum: f32, size_max: f32, size_min: f32, side: f32) f32 {
    assert(sum > 0 and side > 0);
    if (size_min <= 0) return std.math.floatMax(f32);
    const side2 = side * side;
    const sum2 = sum * sum;
    return @max(side2 * size_max / sum2, sum2 / (side2 * size_min));
}

fn row_flush(region: *Region, items: Items, start: usize, end: usize, row_sum: f32) void {
    assert(start < end and row_sum > 0);
    const along_height = region.h < region.w;
    const side = if (along_height) region.h else region.w;
    const thickness = row_sum / side;
    var cursor = if (along_height) region.y else region.x;
    for (start..end) |index| {
        const size = items.sizes[index];
        const length = @as(f32, @floatFromInt(size)) * items.scale / thickness;
        const item: Region = if (along_height)
            .{ .x = region.x, .y = cursor, .w = thickness, .h = length }
        else
            .{ .x = cursor, .y = region.y, .w = length, .h = thickness };
        const t = items.shades.shade(size);
        const drawn = item_fill(item, ui.Color.lerp(color_small, color_large, t));
        if (items.names.len > 0) item_label(drawn, items.names[index], t);
        cursor += length;
    }
    if (along_height) {
        region.x += thickness;
        region.w = @max(region.w - thickness, 0);
    } else {
        region.y += thickness;
        region.h = @max(region.h - thickness, 0);
    }
}

fn item_fill(item: Region, color: ui.Color) rl.Rectangle {
    const inset: rl.Rectangle = .{
        .x = item.x + gap_px,
        .y = item.y + gap_px,
        .width = item.w - gap_px,
        .height = item.h - gap_px,
    };
    if (inset.width > 0 and inset.height > 0) rl.drawRectangleRec(inset, rl_color(color));
    return inset;
}

fn item_label(item: rl.Rectangle, name: []const u8, shade: f32) void {
    assert(shade >= 0 and shade <= 1);
    if (name.len == 0) return;
    if (item.width < 40 or item.height < label_font_px + label_inset_px * 2) return;
    const size = text.font_system.measure_text(name, label_font_px, 0);
    if (size[0] > item.width - label_inset_px * 2) return;
    const color: ui.Color = if (shade > 0.45) .hex(0xffffff) else .hex(0x1e3a8a);
    text.font_system.draw_text(
        name,
        .{ .x = @round(item.x + label_inset_px), .y = @round(item.y + label_inset_px) },
        label_font_px,
        0,
        rl_color(color),
    );
}

pub fn rl_color(color: ui.Color) rl.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a };
}
