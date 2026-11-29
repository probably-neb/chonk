const std = @import("std");
pub const FontSystem = @import("font_system.zig").FontSystem;
pub const glyph_cache = @import("glyph_cache.zig");
pub const Face = @import("font_system.zig").Face;

pub var font_system: FontSystem = undefined;

pub fn init(gpa: std.mem.Allocator) !void {
    font_system = try FontSystem.init(gpa, 32, 2048, 4096);
}

pub fn deinit(gpa: std.mem.Allocator) void {
    font_system.deinit(gpa);
}

pub const Metrics = struct {
    size_px: [2]f32,
    cap_height_px: f32,
};

pub fn measure(face: Face, text: []const u8, font_size_px: f32, spacing_px: f32) Metrics {
    return .{
        .size_px = font_system.measure_text(face, text, font_size_px, spacing_px),
        .cap_height_px = font_system.cap_height(face, font_size_px),
    };
}

test {
    _ = @import("font_system.zig");
}
