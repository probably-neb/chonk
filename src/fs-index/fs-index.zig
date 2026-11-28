const std = @import("std");
const assert = std.debug.assert;

pub const Index = @import("index.zig");
pub const Listing = @import("listing.zig");
pub const stat_block_bytes = 512;

test {
    _ = Index;
    _ = Listing;
}

pub const TopLevelPath = struct {
    path: []const u8,
    device: []const u8,
};

pub const TopLevelPaths = struct {
    entries: [entry_count_max]TopLevelPath,
    entry_count: u32,
    bytes: [bytes_max]u8,
    bytes_used: u32,
    mounts_buffer: [mounts_bytes_max]u8,

    pub const entry_count_max = 64;
    const bytes_max = 16 * 1024;
    const mounts_bytes_max = 256 * 1024;

    pub fn read(
        paths: *TopLevelPaths,
        io: std.Io,
        environ_map: *const std.process.Environ.Map,
    ) void {
        paths.entry_count = 0;
        paths.bytes_used = 0;
        if (environ_map.get("HOME")) |home| {
            if (home.len > 0) paths.add(home, "");
        }
        const mounts = std.Io.Dir.cwd().readFile(
            io,
            "/proc/mounts",
            &paths.mounts_buffer,
        ) catch return;
        var lines = std.mem.tokenizeScalar(u8, mounts, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            const device = fields.next() orelse continue;
            const path = fields.next() orelse continue;
            if (!std.mem.startsWith(u8, device, "/dev")) continue;
            if (std.mem.startsWith(u8, path, "/boot")) continue;
            paths.add(path, device);
        }
        assert(paths.entry_count <= entry_count_max);
    }

    pub fn slice(paths: *const TopLevelPaths) []const TopLevelPath {
        return paths.entries[0..paths.entry_count];
    }

    fn add(paths: *TopLevelPaths, path: []const u8, device: []const u8) void {
        assert(path.len > 0);
        for (paths.slice()) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return;
        }
        if (paths.entry_count == entry_count_max) return;
        if (paths.bytes_used + path.len + device.len > bytes_max) return;
        paths.entries[paths.entry_count] = .{
            .path = paths.store(path),
            .device = paths.store(device),
        };
        paths.entry_count += 1;
    }

    fn store(paths: *TopLevelPaths, string: []const u8) []const u8 {
        assert(paths.bytes_used + string.len <= bytes_max);
        const stored = paths.bytes[paths.bytes_used..][0..string.len];
        @memcpy(stored, string);
        paths.bytes_used += @intCast(string.len);
        return stored;
    }
};
