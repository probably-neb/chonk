const std = @import("std");
const assert = std.debug.assert;
const rl = @import("raylib");
const ui = @import("ui");
const rl_color = ui.rl_color;
const text = @import("text");

pub const item_area_min_px2: f32 = 36;
pub const tile_count_max = 16 * 1024;
pub const nested_count_max = 4 * 1024;
const gap_px: f32 = 3;
const nested_gap_px: f32 = 2;
const corner_radius_max_px: f32 = 7;
const bevel_px: f32 = 2;
const bevel_side_min_px: f32 = 14;
const hatch_spacing_px: f32 = 9;
const label_name_px: f32 = 16;
const label_size_px: f32 = 13;
const label_inset_px: f32 = 8;
const nested_label_px: f32 = 13;
const nested_header_px: f32 = 40;
const nested_inset_px: f32 = 5;
const nested_side_min_px: f32 = 90;
const remainder_color: ui.Color = .hex(0x3b3350);
const remainder_stripe: ui.Color = .hex(0x4a4163);
const ink_dark: ui.Color = .hex(0x1d1828);
const ink_light: ui.Color = .hex(0xfff6e9);
const outline_color: ui.Color = .hex(0xfff6e9);
const white: ui.Color = .hex(0xffffff);

pub const Range = struct { start: u32, count: u32 };

const Region = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Treemap = struct {
    sizes: []const u64 = &.{},
    names: []const []const u8 = &.{},
    colors: []const ui.Color = &.{},
    children: []const Range = &.{},
    child_sizes: []const u64 = &.{},
    child_names: []const []const u8 = &.{},
    highlight: ?u32 = null,
    tiles: [tile_count_max]Region = undefined,
    tile_count: u32 = 0,
    nested_rects: [nested_count_max]Region = undefined,

    pub fn item_at(map: *const Treemap, position: [2]i32) ?u32 {
        const x: f32 = @floatFromInt(position[0]);
        const y: f32 = @floatFromInt(position[1]);
        for (map.tiles[0..map.tile_count], 0..) |tile, index| {
            if (x >= tile.x and x < tile.x + tile.w and y >= tile.y and y < tile.y + tile.h) {
                return @intCast(index);
            }
        }
        return null;
    }

    pub fn custom_draw(map: *Treemap) ui.CustomDraw {
        return .{ .function = draw, .data = map };
    }
};

fn draw(box: *const ui.Box, data: *anyopaque) void {
    const map: *Treemap = @ptrCast(@alignCast(data));
    const sizes = map.sizes;
    assert(map.names.len == sizes.len);
    assert(map.colors.len == sizes.len);
    assert(map.children.len == 0 or map.children.len == sizes.len);
    map.tile_count = 0;
    if (sizes.len == 0 or box.rect.is_empty()) return;
    var region: Region = .{
        .x = @floatFromInt(box.rect.x),
        .y = @floatFromInt(box.rect.y),
        .w = @floatFromInt(box.rect.w),
        .h = @floatFromInt(box.rect.h),
    };
    map.tile_count = @intCast(squarify(&region, sizes, &map.tiles));
    for (map.tiles[0..map.tile_count], 0..) |item, index| {
        const highlighted = map.highlight == @as(u32, @intCast(index));
        const base = map.colors[index];
        const color = if (highlighted) ui.Color.lerp(base, white, 0.25) else base;
        const children: Range = if (map.children.len > 0)
            map.children[index]
        else
            .{ .start = 0, .count = 0 };
        const nested = children.count > 0 and @min(item.w, item.h) >= nested_side_min_px;
        if (nested) {
            nested_tile_draw(map, item, color, index, children);
        } else {
            tile_draw(item, color, map.names[index], sizes[index]);
        }
    }
    if (map.tile_count < sizes.len) remainder_draw(region, sizes.len - map.tile_count);
    if (map.highlight) |highlight| {
        if (highlight < map.tile_count) outline_draw(map.tiles[highlight]);
    }
}

fn squarify(region: *Region, sizes: []const u64, out: []Region) usize {
    if (sizes.len == 0 or region.w <= 0 or region.h <= 0) return 0;
    assert(sizes_sorted_descending(sizes));
    var total: f64 = 0;
    for (sizes) |size| total += @floatFromInt(size);
    if (total == 0) return 0;
    const scale: f32 = @floatCast(@as(f64, region.w * region.h) / total);
    var row_start: usize = 0;
    var row_sum: f32 = 0;
    var index: usize = 0;
    while (index < sizes.len and index < out.len) {
        const weight = @as(f32, @floatFromInt(sizes[index])) * scale;
        if (index == row_start and weight < item_area_min_px2) break;
        const side = @min(region.w, region.h);
        const row_max = @as(f32, @floatFromInt(sizes[row_start])) * scale;
        const previous = if (index > 0) @as(f32, @floatFromInt(sizes[index - 1])) else 0;
        const keep_growing = index == row_start or
            worst_ratio(row_sum + weight, row_max, weight, side) <=
                worst_ratio(row_sum, row_max, previous * scale, side);
        if (keep_growing) {
            row_sum += weight;
            index += 1;
            continue;
        }
        row_place(region, sizes[row_start..index], scale, row_sum, out[row_start..index]);
        row_start = index;
        row_sum = 0;
    }
    if (index > row_start) {
        row_place(region, sizes[row_start..index], scale, row_sum, out[row_start..index]);
    }
    return index;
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

fn row_place(region: *Region, sizes: []const u64, scale: f32, row_sum: f32, out: []Region) void {
    assert(sizes.len > 0 and sizes.len == out.len and row_sum > 0);
    const along_height = region.h < region.w;
    const side = if (along_height) region.h else region.w;
    const thickness = row_sum / side;
    var cursor = if (along_height) region.y else region.x;
    for (sizes, out) |size, *item| {
        const length = @as(f32, @floatFromInt(size)) * scale / thickness;
        item.* = if (along_height)
            .{ .x = region.x, .y = cursor, .w = thickness, .h = length }
        else
            .{ .x = cursor, .y = region.y, .w = length, .h = thickness };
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

fn inset(item: Region, amount: f32) Region {
    return .{
        .x = item.x + amount / 2,
        .y = item.y + amount / 2,
        .w = item.w - amount,
        .h = item.h - amount,
    };
}

fn rectangle(region: Region) rl.Rectangle {
    return .{ .x = region.x, .y = region.y, .width = region.w, .height = region.h };
}

fn rounded_fill(region: Region, color: ui.Color) void {
    if (region.w <= 0 or region.h <= 0) return;
    const side = @min(region.w, region.h);
    const radius = @min(corner_radius_max_px, side / 4);
    if (radius < 1) {
        rl.drawRectangleRec(rectangle(region), rl_color(color));
        return;
    }
    rl.drawRectangleRounded(rectangle(region), radius * 2 / side, 6, rl_color(color));
}

fn bevel_fill(tile: Region, color: ui.Color) void {
    if (@min(tile.w, tile.h) < bevel_side_min_px) {
        rounded_fill(tile, color);
        return;
    }
    rounded_fill(tile, ui.Color.lerp(color, ink_dark, 0.35));
    rounded_fill(.{ .x = tile.x, .y = tile.y, .w = tile.w, .h = tile.h - bevel_px }, ui.Color.lerp(
        color,
        white,
        0.35,
    ));
    rounded_fill(.{
        .x = tile.x,
        .y = tile.y + bevel_px,
        .w = tile.w,
        .h = tile.h - bevel_px * 2,
    }, color);
}

fn tile_draw(item: Region, color: ui.Color, name: []const u8, size: u64) void {
    const tile = inset(item, gap_px);
    if (tile.w <= 0 or tile.h <= 0) return;
    bevel_fill(tile, color);
    label_draw(tile, name, size, color);
}

fn nested_tile_draw(
    map: *Treemap,
    item: Region,
    color: ui.Color,
    index: usize,
    children: Range,
) void {
    const tile = inset(item, gap_px);
    const frame = ui.Color.lerp(color, ink_dark, 0.62);
    rounded_fill(tile, frame);
    label_draw(tile, map.names[index], map.sizes[index], frame);
    var region: Region = .{
        .x = tile.x + nested_inset_px,
        .y = tile.y + nested_header_px,
        .w = tile.w - nested_inset_px * 2,
        .h = tile.h - nested_header_px - nested_inset_px,
    };
    const end = children.start + children.count;
    const sizes = map.child_sizes[children.start..end];
    const names = map.child_names[children.start..end];
    const count = squarify(&region, sizes, &map.nested_rects);
    for (map.nested_rects[0..count], names[0..count], 0..) |child, name, child_index| {
        const block = inset(child, nested_gap_px);
        if (block.w <= 0 or block.h <= 0) continue;
        if (name.len == 0) {
            loose_files_draw(block, frame, color);
            continue;
        }
        const shade = ui.Color.lerp(color, ink_dark, nested_shade(child_index));
        rounded_fill(block, shade);
        nested_label_draw(block, name, shade);
    }
}

fn loose_files_draw(block: Region, frame: ui.Color, color: ui.Color) void {
    rounded_fill(block, ui.Color.lerp(frame, color, 0.12));
    hatch_draw(inset(block, 4), ui.Color.lerp(frame, color, 0.3));
}

fn nested_shade(child_index: usize) f32 {
    const shades = [_]f32{ 0.0, 0.14, 0.26, 0.08, 0.2 };
    return shades[child_index % shades.len];
}

fn ink_for(color: ui.Color) ui.Color {
    return if (luminance(color) > 0.5) ink_dark else ink_light;
}

fn label_draw(tile: Region, name: []const u8, size: u64, color: ui.Color) void {
    if (name.len == 0) return;
    if (tile.w < 44 or tile.h < label_name_px + label_inset_px * 2) return;
    const width_available = tile.w - label_inset_px * 2;
    const name_size = text.font_system.measure_text(.display, name, label_name_px, 0);
    if (name_size[0] > width_available) return;
    const ink = ink_for(color);
    const x = @round(tile.x + label_inset_px);
    const y = @round(tile.y + label_inset_px - 2);
    const position: rl.Vector2 = .{ .x = x, .y = y };
    text.font_system.draw_text(.display, name, position, label_name_px, 0, rl_color(ink));
    if (tile.h < label_name_px + label_size_px + label_inset_px * 3) return;
    var size_buffer: [32]u8 = undefined;
    const size_label = size_format(&size_buffer, size);
    const size_size = text.font_system.measure_text(.body, size_label, label_size_px, 0);
    if (size_size[0] > width_available) return;
    text.font_system.draw_text(
        .body,
        size_label,
        .{ .x = x, .y = @round(y + name_size[1]) },
        label_size_px,
        0,
        rl_color(ink.alpha_set(190)),
    );
}

fn nested_label_draw(block: Region, name: []const u8, color: ui.Color) void {
    if (block.w < 36 or block.h < nested_label_px + 8) return;
    const size = text.font_system.measure_text(.display, name, nested_label_px, 0);
    if (size[0] > block.w - 10) return;
    text.font_system.draw_text(.display, name, .{
        .x = @round(block.x + 5),
        .y = @round(block.y + 3),
    }, nested_label_px, 0, rl_color(ink_for(color).alpha_set(220)));
}

pub fn size_format(buffer: []u8, bytes: u64) []const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB", "PB", "EB" };
    var size: f64 = @floatFromInt(bytes);
    var unit_index: u32 = 0;
    while (size >= 1000 and unit_index + 1 < units.len) : (unit_index += 1) size /= 1000;
    if (unit_index == 0) return std.fmt.bufPrint(buffer, "{d} B", .{bytes}) catch "";
    return std.fmt.bufPrint(buffer, "{d:.1} {s}", .{ size, units[unit_index] }) catch "";
}

fn luminance(color: ui.Color) f32 {
    const r: f32 = @floatFromInt(color.r);
    const g: f32 = @floatFromInt(color.g);
    const b: f32 = @floatFromInt(color.b);
    return (0.299 * r + 0.587 * g + 0.114 * b) / 255;
}

fn remainder_draw(region: Region, count: usize) void {
    const tile = inset(region, gap_px);
    if (tile.w <= 0 or tile.h <= 0) return;
    rl.drawRectangleRec(rectangle(tile), rl_color(remainder_color));
    hatch_draw(tile, remainder_stripe);
    var label_buffer: [64]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buffer, "+{d} tiny", .{count}) catch "";
    const label_size = text.font_system.measure_text(.display, label, label_size_px, 0);
    if (label_size[0] > tile.w - 8 or label_size[1] > tile.h - 4) return;
    text.font_system.draw_text(.display, label, .{
        .x = @round(tile.x + (tile.w - label_size[0]) / 2),
        .y = @round(tile.y + (tile.h - label_size[1]) / 2),
    }, label_size_px, 0, rl_color(ink_light.alpha_set(170)));
}

fn hatch_draw(tile: Region, stripe: ui.Color) void {
    if (tile.w <= 0 or tile.h <= 0) return;
    const color = rl_color(stripe);
    var offset: f32 = hatch_spacing_px;
    while (offset < tile.w + tile.h) : (offset += hatch_spacing_px) {
        const start: rl.Vector2 = .{
            .x = tile.x + @min(offset, tile.w),
            .y = tile.y + @max(0, offset - tile.w),
        };
        const end: rl.Vector2 = .{
            .x = tile.x + @max(0, offset - tile.h),
            .y = tile.y + @min(offset, tile.h),
        };
        rl.drawLineEx(start, end, 2, color);
    }
}

fn outline_draw(item: Region) void {
    const tile = inset(item, gap_px);
    if (tile.w <= 0 or tile.h <= 0) return;
    const side = @min(tile.w, tile.h);
    const radius = @min(corner_radius_max_px, side / 4);
    const roundness = if (side > 0) @min(1, radius * 2 / side) else 0;
    rl.drawRectangleRoundedLinesEx(rectangle(tile), roundness, 6, 2.5, rl_color(outline_color));
}
