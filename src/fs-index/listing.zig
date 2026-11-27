//! Live listing of the files directly inside one directory.
//!
//! The index stores directories only, so the files of the directory on screen
//! are read here on demand: one getdents64 pass plus one statx per file, about
//! a millisecond for a typical directory. Capacity is fixed at init. Files past
//! capacity are not dropped from the totals: their count and sizes accumulate
//! into `rest`, so what is shown always adds up to the directory's real size.

const std = @import("std");
const linux = std.os.linux;
const assert = std.debug.assert;

const Listing = @This();

entries: []Entry,
names: []u8,
getdents_buffer: []align(8) u8,
entry_count: u32,
name_bytes_used: u32,
rest: Rest,
status: Status,

pub const Entry = struct {
    size_bytes: u64,
    size_blocks: u64,
    name_offset: u32,
    name_length: u8,
    kind: Kind,
};

pub const Kind = enum(u8) { file, symlink, other };

pub const Rest = struct {
    count: u64 = 0,
    size_bytes: u64 = 0,
    size_blocks: u64 = 0,
};

pub const Status = enum(u8) { empty, complete, open_failed, read_failed };

const getdents_buffer_size = 64 * 1024;
const statx_flags = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT;
const statx_mask = linux.STATX_TYPE | linux.STATX_SIZE | linux.STATX_BLOCKS | statx_mount_id;
/// `STATX_MNT_ID`, missing from the Zig standard library.
const statx_mount_id = 0x1000;

pub const Options = struct {
    entry_count_max: u32,
    name_bytes_max: u32,
};

pub fn init(listing: *Listing, gpa: std.mem.Allocator, options: Options) !void {
    assert(options.entry_count_max > 0);
    assert(options.name_bytes_max >= std.math.maxInt(u8));
    listing.* = .{
        .entries = try gpa.alloc(Entry, options.entry_count_max),
        .names = try gpa.alloc(u8, options.name_bytes_max),
        .getdents_buffer = try gpa.alignedAlloc(u8, .@"8", getdents_buffer_size),
        .entry_count = 0,
        .name_bytes_used = 0,
        .rest = .{},
        .status = .empty,
    };
}

pub fn deinit(listing: *Listing, gpa: std.mem.Allocator) void {
    gpa.free(listing.entries);
    gpa.free(listing.names);
    gpa.free(listing.getdents_buffer);
    listing.* = undefined;
}

/// Replaces the listing with the files directly inside `path`. Directories are
/// skipped (the index holds them), as are entries on other mounts.
pub fn read(listing: *Listing, path: [*:0]const u8) void {
    listing.entry_count = 0;
    listing.name_bytes_used = 0;
    listing.rest = .{};

    const open_flags: linux.O = .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    };
    const open_rc = linux.open(path, open_flags, 0);
    if (linux.E.init(open_rc) != .SUCCESS) {
        listing.status = .open_failed;
        return;
    }
    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);

    var directory_stat: linux.Statx = undefined;
    const stat_rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, statx_mask, &directory_stat);
    if (linux.E.init(stat_rc) != .SUCCESS) {
        listing.status = .read_failed;
        return;
    }
    const mount_id = directory_stat.__pad2[0];

    listing.status = .complete;
    while (true) {
        const rc = linux.getdents64(fd, listing.getdents_buffer.ptr, listing.getdents_buffer.len);
        if (linux.E.init(rc) != .SUCCESS) {
            listing.status = .read_failed;
            return;
        }
        if (rc == 0) break;
        assert(rc <= listing.getdents_buffer.len);
        listing.read_entries(fd, mount_id, listing.getdents_buffer[0..rc]);
    }
    assert(listing.entry_count <= listing.entries.len);
    assert(listing.name_bytes_used <= listing.names.len);
}

fn read_entries(listing: *Listing, fd: i32, mount_id: u64, buffer: []const u8) void {
    assert(buffer.len > 0);
    var offset: usize = 0;
    while (offset < buffer.len) {
        const entry: *align(1) const linux.dirent64 = @ptrCast(&buffer[offset]);
        assert(entry.reclen > 0);
        offset += entry.reclen;
        if (entry.type == linux.DT.DIR) continue;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));

        var stat: linux.Statx = undefined;
        if (linux.statx(fd, name.ptr, statx_flags, statx_mask, &stat) != 0) continue;
        if (stat.mode & linux.S.IFMT == linux.S.IFDIR) continue;
        if (stat.__pad2[0] != mount_id) continue;
        listing.read_entry_add(name, &stat);
    }
    assert(offset == buffer.len);
}

fn read_entry_add(listing: *Listing, name: []const u8, stat: *const linux.Statx) void {
    assert(name.len > 0);
    const entries_full = listing.entry_count == listing.entries.len;
    const names_full = listing.name_bytes_used + name.len > listing.names.len;
    // A few filesystems (ntfs3, vfat with utf8) return names past 255 bytes.
    const name_too_long = name.len > std.math.maxInt(u8);
    if (entries_full or names_full or name_too_long) {
        listing.rest.count += 1;
        listing.rest.size_bytes += stat.size;
        listing.rest.size_blocks += stat.blocks;
        return;
    }
    @memcpy(listing.names[listing.name_bytes_used..][0..name.len], name);
    listing.entries[listing.entry_count] = .{
        .size_bytes = stat.size,
        .size_blocks = stat.blocks,
        .name_offset = listing.name_bytes_used,
        .name_length = @intCast(name.len),
        .kind = switch (stat.mode & linux.S.IFMT) {
            linux.S.IFREG => .file,
            linux.S.IFLNK => .symlink,
            else => .other,
        },
    };
    listing.entry_count += 1;
    listing.name_bytes_used += @intCast(name.len);
}

pub fn entry_name(listing: *const Listing, entry: *const Entry) []const u8 {
    assert(entry.name_offset + entry.name_length <= listing.name_bytes_used);
    return listing.names[entry.name_offset..][0..entry.name_length];
}

const testing = std.testing;

test "read lists files, skips directories, and folds overflow into rest" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.makePath("subdir");
    try temp.dir.writeFile(.{ .sub_path = "small", .data = "1" });
    try temp.dir.writeFile(.{ .sub_path = "large", .data = "x" ** 10_000 });
    try temp.dir.symLink("large", "link", .{});
    const path = try temp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(path);
    const path_z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(path_z);

    var listing: Listing = undefined;
    try listing.init(testing.allocator, .{ .entry_count_max = 8, .name_bytes_max = 256 });
    defer listing.deinit(testing.allocator);
    listing.read(path_z);

    try testing.expectEqual(Status.complete, listing.status);
    try testing.expectEqual(@as(u32, 3), listing.entry_count);
    try testing.expectEqual(Rest{}, listing.rest);
    var bytes_total: u64 = 0;
    for (listing.entries[0..listing.entry_count]) |*entry| {
        const name = listing.entry_name(entry);
        try testing.expect(!std.mem.eql(u8, name, "subdir"));
        if (std.mem.eql(u8, name, "link")) try testing.expectEqual(Kind.symlink, entry.kind);
        bytes_total += entry.size_bytes;
    }
    try testing.expectEqual(@as(u64, 1 + 10_000 + "large".len), bytes_total);

    var small: Listing = undefined;
    try small.init(testing.allocator, .{ .entry_count_max = 1, .name_bytes_max = 256 });
    defer small.deinit(testing.allocator);
    small.read(path_z);
    try testing.expectEqual(@as(u32, 1), small.entry_count);
    try testing.expectEqual(@as(u64, 2), small.rest.count);
    try testing.expectEqual(bytes_total, small.entries[0].size_bytes + small.rest.size_bytes);
}

test "read reports a directory that cannot be opened" {
    var listing: Listing = undefined;
    try listing.init(testing.allocator, .{ .entry_count_max = 1, .name_bytes_max = 256 });
    defer listing.deinit(testing.allocator);
    listing.read("/nonexistent/chonk/listing/test");
    try testing.expectEqual(Status.open_failed, listing.status);
    try testing.expectEqual(@as(u32, 0), listing.entry_count);
}
