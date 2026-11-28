const std = @import("std");
const assert = std.debug.assert;
const rl = @import("raylib");
const freetype = @import("freetype");
const harfbuzz = @import("harfbuzz");
const glyph_cache = @import("glyph_cache.zig");
const glyph_side_max_px = glyph_cache.glyph_side_max_px;

pub const pixel_size_max = 512;

pub const Face = enum(u8) {
    body,
    display,

    fn bytes(face: Face) []const u8 {
        return switch (face) {
            .body => @embedFile("FiraSans-Regular.ttf"),
            .display => @embedFile("Fredoka-SemiBold.ttf"),
        };
    }
};

const face_count = std.enums.values(Face).len;

const FaceState = struct {
    ft_face: freetype.Face,
    hb_font: harfbuzz.Font,
    pixel_size_current: u16,
    cap_height_em: f32,

    fn init(ft_library: freetype.Library, face: Face, pixel_size: u16) !FaceState {
        const ft_face = try ft_library.createFaceMemory(face.bytes(), 0);
        errdefer ft_face.deinit();
        try ft_face.loadChar('H', .{ .no_scale = true });
        const cap_height_units: f32 = @floatFromInt(ft_face.glyph().metrics().horiBearingY);
        const cap_height_em = cap_height_units / @as(f32, @floatFromInt(ft_face.unitsPerEM()));
        assert(cap_height_em > 0 and cap_height_em < 1);
        try ft_face.setPixelSizes(0, pixel_size);
        const hb_font = harfbuzz.Font.fromFreetypeFace(ft_face);
        hb_font.freetypeFaceChanged();
        return .{
            .ft_face = ft_face,
            .hb_font = hb_font,
            .pixel_size_current = pixel_size,
            .cap_height_em = cap_height_em,
        };
    }

    fn size_set(state: *FaceState, pixel_size: u16) bool {
        if (pixel_size == state.pixel_size_current) return true;
        state.ft_face.setPixelSizes(0, pixel_size) catch return false;
        state.hb_font.freetypeFaceChanged();
        state.pixel_size_current = pixel_size;
        return true;
    }

    fn deinit(state: *FaceState) void {
        state.hb_font.deinit();
        state.ft_face.deinit();
        state.* = undefined;
    }
};

pub const FontSystem = struct {
    ft_library: freetype.Library,
    faces: [face_count]FaceState,
    shape_buffer: harfbuzz.Buffer,
    cache: glyph_cache.GlyphCache,
    alpha_scratch: []u8,

    pub fn init(
        gpa: std.mem.Allocator,
        pixel_size_default: u16,
        atlas_side_px: i32,
        glyph_count_max: u32,
    ) !FontSystem {
        assert(pixel_size_default > 0 and pixel_size_default <= pixel_size_max);
        const ft_library = try freetype.Library.init();
        errdefer ft_library.deinit();
        var faces: [face_count]FaceState = undefined;
        var faces_ready: usize = 0;
        errdefer for (faces[0..faces_ready]) |*state| state.deinit();
        for (&faces, 0..) |*state, face_index| {
            const face: Face = @fromBackingInt(@intCast(face_index));
            state.* = try FaceState.init(ft_library, face, pixel_size_default);
            faces_ready += 1;
        }
        const shape_buffer = harfbuzz.Buffer.init() orelse return error.OutOfMemory;
        errdefer shape_buffer.deinit();
        var cache = try glyph_cache.GlyphCache.init(gpa, atlas_side_px, glyph_count_max);
        errdefer cache.deinit(gpa);
        const alpha_scratch = try gpa.alloc(u8, glyph_side_max_px * glyph_side_max_px);

        return .{
            .ft_library = ft_library,
            .faces = faces,
            .shape_buffer = shape_buffer,
            .cache = cache,
            .alpha_scratch = alpha_scratch,
        };
    }

    pub fn deinit(font_system: *FontSystem, gpa: std.mem.Allocator) void {
        gpa.free(font_system.alpha_scratch);
        font_system.cache.deinit(gpa);
        font_system.shape_buffer.deinit();
        for (&font_system.faces) |*state| state.deinit();
        font_system.ft_library.deinit();
        font_system.* = undefined;
    }

    fn shape(font_system: *FontSystem, face: Face, text: []const u8, font_size_px: f32) ?u16 {
        assert(text.len > 0);
        const pixel_size = pixel_size_from_float(font_size_px) orelse return null;
        if (!font_system.faces[@backingInt(face)].size_set(pixel_size)) return null;
        const state = &font_system.faces[@backingInt(face)];
        font_system.shape_buffer.reset();
        font_system.shape_buffer.addUTF8(text, 0, null);
        font_system.shape_buffer.guessSegmentProps();
        state.hb_font.shape(font_system.shape_buffer, null);
        return pixel_size;
    }

    pub fn measure_text(
        font_system: *FontSystem,
        face: Face,
        text: []const u8,
        font_size_px: f32,
        spacing_px: f32,
    ) [2]f32 {
        if (text.len == 0) return .{ 0, 0 };
        _ = font_system.shape(face, text, font_size_px) orelse return .{ 0, 0 };
        const positions = font_system.shape_buffer.getGlyphPositions() orelse return .{ 0, 0 };
        var pen_x: f32 = 0;
        for (positions, 0..) |position, index| {
            pen_x += f26_6_to_f32(position.x_advance);
            if (index + 1 < positions.len) pen_x += spacing_px;
        }
        const metrics = font_system.faces[@backingInt(face)].ft_face.size().metrics();
        const height = f26_6_to_f32(@intCast(metrics.ascender - metrics.descender));
        return .{ @max(pen_x, 0), @max(height, 0) };
    }

    pub fn baseline_below_center(
        font_system: *const FontSystem,
        face: Face,
        font_size_px: f32,
    ) f32 {
        const pixel_size = pixel_size_from_float(font_size_px) orelse return 0;
        const cap_height_em = font_system.faces[@backingInt(face)].cap_height_em;
        return cap_height_em * @as(f32, @floatFromInt(pixel_size)) / 2;
    }

    pub fn line_top_for_baseline(
        font_system: *FontSystem,
        face: Face,
        font_size_px: f32,
        baseline_y: f32,
    ) f32 {
        const pixel_size = pixel_size_from_float(font_size_px) orelse return baseline_y;
        const state = &font_system.faces[@backingInt(face)];
        if (!state.size_set(pixel_size)) return baseline_y;
        return baseline_y - f26_6_to_f32(@intCast(state.ft_face.size().metrics().ascender));
    }

    pub fn draw_text(
        font_system: *FontSystem,
        face: Face,
        text: []const u8,
        position: rl.Vector2,
        font_size_px: f32,
        spacing_px: f32,
        color: rl.Color,
    ) void {
        if (text.len == 0) return;
        const pixel_size = font_system.shape(face, text, font_size_px) orelse return;
        const infos = font_system.shape_buffer.getGlyphInfos();
        const positions = font_system.shape_buffer.getGlyphPositions() orelse return;
        assert(infos.len == positions.len);
        const metrics = font_system.faces[@backingInt(face)].ft_face.size().metrics();
        const baseline_y = position.y + f26_6_to_f32(@intCast(metrics.ascender));

        rl.beginBlendMode(.alpha);
        defer rl.endBlendMode();
        var pen_x = position.x;
        for (infos, positions, 0..) |info, glyph_position, index| {
            const key: glyph_cache.GlyphKey = .{
                .glyph_id = info.codepoint,
                .pixel_size = pixel_size,
                .face = @backingInt(face),
            };
            if (font_system.glyph_get(key)) |entry| {
                if (entry.w > 0 and entry.h > 0) {
                    const bearing_x: f32 = @floatFromInt(entry.bearing_x);
                    const bearing_y: f32 = @floatFromInt(entry.bearing_y);
                    const x = pen_x + f26_6_to_f32(glyph_position.x_offset) + bearing_x;
                    const y = baseline_y - bearing_y - f26_6_to_f32(glyph_position.y_offset);
                    glyph_draw(font_system.cache.atlas, entry, x, y, color);
                }
            }
            pen_x += f26_6_to_f32(glyph_position.x_advance);
            if (index + 1 < positions.len) pen_x += spacing_px;
        }
    }

    fn glyph_get(
        font_system: *FontSystem,
        key: glyph_cache.GlyphKey,
    ) ?*const glyph_cache.GlyphEntry {
        if (font_system.cache.lookup(key)) |entry| return entry;
        return font_system.glyph_rasterize(key);
    }

    fn glyph_rasterize(
        font_system: *FontSystem,
        key: glyph_cache.GlyphKey,
    ) ?*const glyph_cache.GlyphEntry {
        const ft_face = font_system.faces[key.face].ft_face;
        assert(key.pixel_size == font_system.faces[key.face].pixel_size_current);
        ft_face.loadGlyph(key.glyph_id, .{}) catch return null;
        const slot = ft_face.glyph();
        slot.render(.normal) catch return null;
        const bitmap = slot.bitmap();
        var width: i32 = @intCast(bitmap.width());
        var height: i32 = @intCast(bitmap.rows());
        if (width > glyph_side_max_px or height > glyph_side_max_px) {
            width = 0;
            height = 0;
        }
        const alpha = font_system.alpha_scratch[0..@intCast(width * height)];
        if (!bitmap_to_alpha(bitmap, alpha, width, height)) {
            width = 0;
            height = 0;
        }
        const alpha_used = alpha[0..@intCast(width * height)];
        const left = slot.bitmapLeft();
        const top = slot.bitmapTop();
        return font_system.cache.insert(key, alpha_used, width, height, left, top) catch {
            font_system.cache.clear();
            return font_system.cache.insert(key, alpha_used, width, height, left, top) catch null;
        };
    }
};

fn glyph_draw(
    atlas: rl.Texture2D,
    entry: *const glyph_cache.GlyphEntry,
    x: f32,
    y: f32,
    color: rl.Color,
) void {
    assert(entry.w > 0 and entry.h > 0);
    const width: f32 = @floatFromInt(entry.w);
    const height: f32 = @floatFromInt(entry.h);
    const source: rl.Rectangle = .{
        .x = @floatFromInt(entry.x),
        .y = @floatFromInt(entry.y),
        .width = width,
        .height = height,
    };
    const destination: rl.Rectangle = .{ .x = x, .y = y, .width = width, .height = height };
    rl.drawTexturePro(atlas, source, destination, .{ .x = 0, .y = 0 }, 0, color);
}

fn bitmap_to_alpha(bitmap: freetype.Bitmap, alpha: []u8, width: i32, height: i32) bool {
    assert(alpha.len == @as(usize, @intCast(width * height)));
    if (width == 0 or height == 0) return true;
    const rows: usize = @intCast(height);
    const columns: usize = @intCast(width);
    const pitch = bitmap.pitch();
    const pitch_abs: usize = @intCast(@abs(pitch));
    const source = bitmap.buffer() orelse return false;
    if (source.len < rows * pitch_abs) return false;
    const bits_per_pixel: usize = switch (bitmap.pixelMode()) {
        .gray => 8,
        .gray4 => 4,
        .gray2 => 2,
        .mono => 1,
        else => return false,
    };
    if (pitch_abs * 8 < columns * bits_per_pixel) return false;
    const levels: u8 = if (bits_per_pixel == 8) 255 else @intCast(
        (@as(u16, 1) << @intCast(bits_per_pixel)) - 1,
    );
    for (0..rows) |row| {
        const source_row_index = if (pitch >= 0) row else rows - 1 - row;
        const source_row = source[source_row_index * pitch_abs ..][0..pitch_abs];
        for (alpha[row * columns ..][0..columns], 0..) |*value, column| {
            value.* = pixel_alpha(source_row, column, bits_per_pixel, levels);
        }
    }
    return true;
}

fn pixel_alpha(row: []const u8, column: usize, bits_per_pixel: usize, levels: u8) u8 {
    assert(
        bits_per_pixel == 1 or bits_per_pixel == 2 or bits_per_pixel == 4 or bits_per_pixel == 8,
    );
    if (bits_per_pixel == 8) return row[column];
    const bit_offset = column * bits_per_pixel;
    const shift: u3 = @intCast(8 - bits_per_pixel - bit_offset % 8);
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bits_per_pixel)) - 1);
    const level = (row[bit_offset / 8] >> shift) & mask;
    return @intCast(@as(u16, level) * 255 / levels);
}

fn pixel_size_from_float(font_size_px: f32) ?u16 {
    if (!std.math.isFinite(font_size_px) or font_size_px <= 0) return null;
    return @intFromFloat(std.math.clamp(@round(font_size_px), 1, pixel_size_max));
}

fn f26_6_to_f32(value: i32) f32 {
    return @as(f32, @floatFromInt(value)) / 64;
}

test "pixel alpha unpacks every supported depth" {
    try std.testing.expectEqual(@as(u8, 255), pixel_alpha(&.{0b1000_0000}, 0, 1, 1));
    try std.testing.expectEqual(@as(u8, 0), pixel_alpha(&.{0b1000_0000}, 1, 1, 1));
    try std.testing.expectEqual(@as(u8, 170), pixel_alpha(&.{0b0010_0000}, 1, 2, 3));
    try std.testing.expectEqual(@as(u8, 255), pixel_alpha(&.{0b0000_1111}, 1, 4, 15));
    try std.testing.expectEqual(@as(u8, 77), pixel_alpha(&.{ 1, 77 }, 1, 8, 255));
}
