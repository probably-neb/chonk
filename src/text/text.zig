const std = @import("std");
pub const FontSystem = @import("font_system.zig").FontSystem;
pub const glyph_cache = @import("glyph_cache.zig");

pub var font_system: FontSystem = undefined;

pub fn init(gpa: std.mem.Allocator) !void {
    font_system = try FontSystem.init(gpa, 32, 2048, 4096);
}

pub fn deinit(gpa: std.mem.Allocator) void {
    font_system.deinit(gpa);
}

pub fn measure(text: []const u8, font_size_px: f32, spacing_px: f32) [2]f32 {
    return font_system.measure_text(text, font_size_px, spacing_px);
}

test {
    _ = @import("font_system.zig");
}
