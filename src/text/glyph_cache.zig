const std = @import("std");
const assert = std.debug.assert;
const rl = @import("raylib");

pub const glyph_side_max_px = 256;
const gutter_px = 1;
const upload_side_max_px = glyph_side_max_px + 2 * gutter_px;

pub const GlyphKey = struct {
    glyph_id: u32,
    pixel_size: u16,
    face: u8,

    fn hash(key: GlyphKey) u64 {
        const packed_key = (@as(u64, key.glyph_id) << 32) | (@as(u64, key.face) << 16) |
            key.pixel_size;
        return std.hash.int(packed_key);
    }
};

pub const GlyphEntry = struct {
    key: GlyphKey,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    bearing_x: i32,
    bearing_y: i32,
};

pub const GlyphCache = struct {
    atlas: rl.Texture2D,
    atlas_width_px: i32,
    atlas_height_px: i32,
    entries: []GlyphEntry,
    entry_count: u32,
    slots: []u32,
    upload_rgba: []u8,
    pen_x: i32,
    pen_y: i32,
    row_height: i32,

    pub fn init(gpa: std.mem.Allocator, atlas_side_px: i32, entry_count_max: u32) !GlyphCache {
        assert(atlas_side_px >= upload_side_max_px);
        assert(entry_count_max > 0);
        const entries = try gpa.alloc(GlyphEntry, entry_count_max);
        errdefer gpa.free(entries);
        const slots = try gpa.alloc(u32, try std.math.ceilPowerOfTwo(u32, entry_count_max * 2));
        errdefer gpa.free(slots);
        const upload_rgba = try gpa.alloc(u8, upload_side_max_px * upload_side_max_px * 4);
        errdefer gpa.free(upload_rgba);

        const image = rl.genImageColor(atlas_side_px, atlas_side_px, rl.Color.blank);
        defer rl.unloadImage(image);
        const atlas = try rl.loadTextureFromImage(image);
        rl.setTextureFilter(atlas, .bilinear);

        var cache: GlyphCache = .{
            .atlas = atlas,
            .atlas_width_px = atlas_side_px,
            .atlas_height_px = atlas_side_px,
            .entries = entries,
            .entry_count = 0,
            .slots = slots,
            .upload_rgba = upload_rgba,
            .pen_x = 0,
            .pen_y = 0,
            .row_height = 0,
        };
        cache.clear();
        return cache;
    }

    pub fn deinit(cache: *GlyphCache, gpa: std.mem.Allocator) void {
        rl.unloadTexture(cache.atlas);
        gpa.free(cache.entries);
        gpa.free(cache.slots);
        gpa.free(cache.upload_rgba);
        cache.* = undefined;
    }

    pub fn clear(cache: *GlyphCache) void {
        cache.entry_count = 0;
        @memset(cache.slots, 0);
        cache.pen_x = 0;
        cache.pen_y = 0;
        cache.row_height = 0;
    }

    fn slot_first(cache: *const GlyphCache, key: GlyphKey) usize {
        assert(std.math.isPowerOfTwo(cache.slots.len));
        return @intCast(key.hash() & (cache.slots.len - 1));
    }

    pub fn lookup(cache: *const GlyphCache, key: GlyphKey) ?*const GlyphEntry {
        var slot = cache.slot_first(key);
        var probes: usize = 0;
        while (probes < cache.slots.len) : (probes += 1) {
            const entry_number = cache.slots[slot];
            if (entry_number == 0) return null;
            const entry = &cache.entries[entry_number - 1];
            if (std.meta.eql(entry.key, key)) return entry;
            slot = (slot + 1) & (cache.slots.len - 1);
        }
        return null;
    }

    pub const InsertError = error{ AtlasFull, TableFull };

    pub fn insert(
        cache: *GlyphCache,
        key: GlyphKey,
        alpha: []const u8,
        width_px: i32,
        height_px: i32,
        bearing_x: i32,
        bearing_y: i32,
    ) InsertError!*const GlyphEntry {
        assert(cache.lookup(key) == null);
        assert(width_px >= 0 and width_px <= glyph_side_max_px);
        assert(height_px >= 0 and height_px <= glyph_side_max_px);
        assert(alpha.len == @as(usize, @intCast(width_px * height_px)));
        if (cache.entry_count == cache.entries.len) return error.TableFull;

        var x: i32 = 0;
        var y: i32 = 0;
        if (width_px > 0 and height_px > 0) {
            const origin = try cache.cell_allocate(
                width_px + 2 * gutter_px,
                height_px + 2 * gutter_px,
            );
            cache.upload(origin, alpha, width_px, height_px);
            x = origin[0] + gutter_px;
            y = origin[1] + gutter_px;
        }

        const entry = &cache.entries[cache.entry_count];
        entry.* = .{
            .key = key,
            .x = x,
            .y = y,
            .w = width_px,
            .h = height_px,
            .bearing_x = bearing_x,
            .bearing_y = bearing_y,
        };
        cache.entry_count += 1;
        var slot = cache.slot_first(key);
        while (cache.slots[slot] != 0) slot = (slot + 1) & (cache.slots.len - 1);
        cache.slots[slot] = cache.entry_count;
        return entry;
    }

    fn cell_allocate(cache: *GlyphCache, width_px: i32, height_px: i32) error{AtlasFull}![2]i32 {
        assert(width_px > 0 and height_px > 0);
        if (cache.pen_x + width_px > cache.atlas_width_px) {
            cache.pen_x = 0;
            cache.pen_y += cache.row_height;
            cache.row_height = 0;
        }
        if (cache.pen_y + height_px > cache.atlas_height_px) return error.AtlasFull;
        const origin: [2]i32 = .{ cache.pen_x, cache.pen_y };
        cache.pen_x += width_px;
        cache.row_height = @max(cache.row_height, height_px);
        return origin;
    }

    fn upload(
        cache: *GlyphCache,
        origin: [2]i32,
        alpha: []const u8,
        width_px: i32,
        height_px: i32,
    ) void {
        const upload_width: usize = @intCast(width_px + 2 * gutter_px);
        const upload_height: usize = @intCast(height_px + 2 * gutter_px);
        const rgba = cache.upload_rgba[0 .. upload_width * upload_height * 4];
        @memset(rgba, 0);
        const columns: usize = @intCast(width_px);
        for (0..@as(usize, @intCast(height_px))) |row| {
            for (alpha[row * columns ..][0..columns], 0..) |value, column| {
                const pixel = ((row + gutter_px) * upload_width + column + gutter_px) * 4;
                rgba[pixel..][0..4].* = .{ 255, 255, 255, value };
            }
        }
        rl.updateTextureRec(cache.atlas, .{
            .x = @floatFromInt(origin[0]),
            .y = @floatFromInt(origin[1]),
            .width = @floatFromInt(upload_width),
            .height = @floatFromInt(upload_height),
        }, rgba.ptr);
    }
};
