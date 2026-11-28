const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Index = @import("index.zig");
pub const Listing = @import("listing.zig");
pub const stat_block_bytes = 512;

test {
    _ = Index;
    _ = Listing;
}

pub const TopLevelPath = struct {
    path: [:0]const u8,
    device: ?[:0]const u8 = null,
};

pub fn get_top_level_paths(
    alloc: Allocator,
    scratch: Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
) ![]TopLevelPath {
    var file_list = std.array_list.Managed(TopLevelPath).init(alloc);

    home: {
        const home_path = environ_map.get("HOME") orelse break :home;
        if (home_path.len == 0) {
            break :home;
        }
        const home_path_zt = try alloc.dupeSentinel(u8, home_path, 0);

        try file_list.append(.{ .path = home_path_zt });
    }

    mounts: {
        const contents = std.Io.Dir.cwd().readFileAlloc(io, "/proc/mounts", scratch, .unlimited) catch |err| {
            std.debug.print("ERROR: failed to read mount points file: {any}\n", .{err});
            break :mounts;
        };
        var line_iter = std.mem.tokenizeScalar(u8, contents, '\n');
        while (line_iter.next()) |line| {
            var tok_iter = std.mem.tokenizeScalar(u8, line, ' ');
            const device = tok_iter.next() orelse continue;
            const path = tok_iter.next() orelse continue;
            if (!std.mem.startsWith(u8, device, "/dev")) {
                continue;
            }
            if (std.mem.startsWith(u8, path, "/boot")) {
                continue;
            }
            try file_list.append(.{
                .path = try alloc.dupeSentinel(u8, path, 0),
                .device = try alloc.dupeSentinel(u8, device, 0),
            });
        }
    }
    return file_list.items;
}
