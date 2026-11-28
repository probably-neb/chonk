const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const assert = std.debug.assert;

const Index = @This();

parent: []u32,
first_child: []u32,
next_sibling: []u32,
name_offset: []u32,
name_length: []u8,
flags: []u8,
state: []u8,
pending: []u32,
size_bytes: []u64,
size_blocks: []u64,
entry_count: []u64,

names: []u8,
hardlink_keys: []u64,

row_count: std.atomic.Value(u32),
row_cursor: std.atomic.Value(u32),
name_bytes_used: std.atomic.Value(u32),
cancelled: std.atomic.Value(bool),

entries_scanned: std.atomic.Value(u64),
rows_dropped: std.atomic.Value(u32),
error_count: std.atomic.Value(u32),
hardlinks_overflowed: std.atomic.Value(bool),

root_fd: i32,
root_mount_id: u64,
root_path_buffer: [path_bytes_max]u8,
root_path_length: u32,
worker_count: u32,
workers: [worker_count_max]std.Thread,
scan_generation: std.atomic.Value(u32),
workers_busy: std.atomic.Value(u32),
stopping: std.atomic.Value(bool),

pub const Options = struct {
    row_count_max: u32,
    name_bytes_max: u32,
    hardlink_slot_count: u32,
    worker_count: u32,
};

pub const State = enum(u8) { free = 0, queued = 1, complete = 2 };

pub const Flag = struct {
    pub const open_failed: u8 = 1 << 0;
    pub const stat_failed: u8 = 1 << 1;
    pub const children_dropped: u8 = 1 << 2;
    pub const path_too_long: u8 = 1 << 3;
    pub const name_too_long: u8 = 1 << 4;
};

pub const row_none: u32 = std.math.maxInt(u32);
pub const name_length_max = std.math.maxInt(u8);
pub const worker_count_max = 64;
const path_bytes_max = std.Io.Dir.max_path_bytes;
const depth_max = path_bytes_max / 2;
const row_depth_max = depth_max + 1;
const getdents_buffer_size = 64 * 1024;
const hardlink_probe_max = 32;
const hardlink_slot_empty: u64 = 0;
const pending_enumerating: u32 = 1;
const worker_stack_size = 1024 * 1024 + (std.options.signal_stack_size orelse 0);

const statx_mask: linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .NLINK = true,
    .INO = true,
    .SIZE = true,
    .BLOCKS = true,
    .MNT_ID = true,
};
const statx_flags = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT;

comptime {
    assert(std.math.isPowerOfTwo(getdents_buffer_size));
    assert(depth_max * 2 <= path_bytes_max);
    assert(@sizeOf(Worker) < worker_stack_size / 2);
}

pub fn init(index: *Index, gpa: std.mem.Allocator, options: Options) !void {
    assert(options.row_count_max > 0);
    assert(options.row_count_max <= row_none - worker_count_max);
    assert(options.name_bytes_max <= std.math.maxInt(u32) - worker_count_max * name_length_max);
    assert(std.math.isPowerOfTwo(options.hardlink_slot_count));
    assert(options.worker_count > 0);
    assert(options.worker_count <= worker_count_max);

    const rows = options.row_count_max;
    index.* = .{
        .parent = try gpa.alloc(u32, rows),
        .first_child = try gpa.alloc(u32, rows),
        .next_sibling = try gpa.alloc(u32, rows),
        .name_offset = try gpa.alloc(u32, rows),
        .name_length = try gpa.alloc(u8, rows),
        .flags = try gpa.alloc(u8, rows),
        .state = try gpa.alloc(u8, rows),
        .pending = try gpa.alloc(u32, rows),
        .size_bytes = try gpa.alloc(u64, rows),
        .size_blocks = try gpa.alloc(u64, rows),
        .entry_count = try gpa.alloc(u64, rows),
        .names = try gpa.alloc(u8, options.name_bytes_max),
        .hardlink_keys = try gpa.alloc(u64, options.hardlink_slot_count),
        .row_count = .init(0),
        .row_cursor = .init(0),
        .name_bytes_used = .init(0),
        .cancelled = .init(false),
        .entries_scanned = .init(0),
        .rows_dropped = .init(0),
        .error_count = .init(0),
        .hardlinks_overflowed = .init(false),
        .root_fd = -1,
        .root_mount_id = 0,
        .root_path_buffer = undefined,
        .root_path_length = 0,
        .worker_count = options.worker_count,
        .workers = undefined,
        .scan_generation = .init(0),
        .workers_busy = .init(0),
        .stopping = .init(false),
    };
    @memset(index.state, @backingInt(State.free));

    var spawned: u32 = 0;
    errdefer index.workers_stop(spawned);
    while (spawned < index.worker_count) : (spawned += 1) {
        index.workers[spawned] = try std.Thread.spawn(
            .{ .stack_size = worker_stack_size, .allocator = null },
            worker_main,
            .{index},
        );
    }
}

pub fn deinit(index: *Index, gpa: std.mem.Allocator) void {
    assert(index.root_fd == -1);
    index.workers_stop(index.worker_count);

    gpa.free(index.parent);
    gpa.free(index.first_child);
    gpa.free(index.next_sibling);
    gpa.free(index.name_offset);
    gpa.free(index.name_length);
    gpa.free(index.flags);
    gpa.free(index.state);
    gpa.free(index.pending);
    gpa.free(index.size_bytes);
    gpa.free(index.size_blocks);
    gpa.free(index.entry_count);
    gpa.free(index.names);
    gpa.free(index.hardlink_keys);
    index.* = undefined;
}

pub fn scan_start(index: *Index, path: []const u8) !void {
    assert(index.root_fd == -1);
    assert(path.len > 0);
    if (path.len >= path_bytes_max) return error.NameTooLong;

    index.reset();
    @memcpy(index.root_path_buffer[0..path.len], path);
    index.root_path_buffer[path.len] = 0;
    index.root_path_length = @intCast(path.len);

    const root_path_z: [*:0]const u8 = @ptrCast(&index.root_path_buffer);
    const fd = try open_directory(linux.AT.FDCWD, root_path_z, 0);
    var stat: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, statx_mask, &stat);
    const stat_failed = linux.errno(rc) != .SUCCESS;
    if (stat_failed or !stat.mask.MNT_ID) {
        _ = linux.close(fd);
        return if (stat_failed) error.RootStatFailed else error.MountIdUnsupported;
    }
    index.root_fd = fd;
    index.root_mount_id = stat.mnt_id;
    index.row_write(0, .{
        .parent = row_none,
        .name_offset = 0,
        .name_length = 0,
        .size_blocks = stat.blocks,
    });
    index.row_count.store(1, .release);

    assert(index.workers_busy.load(.acquire) == 0);
    index.workers_busy.store(index.worker_count, .release);
    _ = index.scan_generation.fetchAdd(1, .release);
    futex_wake(&index.scan_generation, worker_count_max);
}

pub fn scan_wait(index: *Index) void {
    assert(index.root_fd != -1);
    while (true) {
        const busy = index.workers_busy.load(.acquire);
        if (busy == 0) break;
        futex_wait(&index.workers_busy, busy);
    }
    _ = linux.close(index.root_fd);
    index.root_fd = -1;
}

pub fn scan_cancel(index: *Index) void {
    index.cancelled.store(true, .release);
}

pub fn row_state(index: *const Index, row: u32) State {
    assert(row < index.row_count_used());
    return @fromBackingInt(@intCast(@atomicLoad(u8, &index.state[row], .acquire)));
}

pub fn row_name(index: *const Index, row: u32) []const u8 {
    assert(row < index.row_count_used());
    if (row == 0) return index.root_path();
    return index.names[index.name_offset[row]..][0..index.name_length[row]];
}

pub fn row_first_child(index: *const Index, row: u32) u32 {
    assert(row < index.row_count_used());
    return @atomicLoad(u32, &index.first_child[row], .acquire);
}

pub fn row_count_used(index: *const Index) u32 {
    return @min(index.row_count.load(.acquire), @as(u32, @intCast(index.state.len)));
}

fn reset(index: *Index) void {
    @memset(index.state[0..index.row_count_used()], @backingInt(State.free));
    @memset(index.hardlink_keys, 0);
    index.row_count.store(0, .release);
    index.row_cursor.store(0, .release);
    index.name_bytes_used.store(0, .release);
    index.cancelled.store(false, .release);
    index.entries_scanned.store(0, .release);
    index.rows_dropped.store(0, .release);
    index.error_count.store(0, .release);
    index.hardlinks_overflowed.store(false, .release);
}

fn workers_stop(index: *Index, count: u32) void {
    assert(count <= index.worker_count);
    assert(index.workers_busy.load(.acquire) == 0);
    index.stopping.store(true, .release);
    _ = index.scan_generation.fetchAdd(1, .release);
    futex_wake(&index.scan_generation, worker_count_max);
    for (index.workers[0..count]) |worker| worker.join();
}

const RowInit = struct {
    parent: u32,
    name_offset: u32,
    name_length: u8,
    size_blocks: u64,
};

fn row_write(index: *Index, row: u32, init_values: RowInit) void {
    assert(row < index.state.len);
    assert(@atomicLoad(u8, &index.state[row], .acquire) == @backingInt(State.free));

    index.parent[row] = init_values.parent;
    index.first_child[row] = row_none;
    index.next_sibling[row] = row_none;
    index.name_offset[row] = init_values.name_offset;
    index.name_length[row] = init_values.name_length;
    index.flags[row] = 0;
    index.pending[row] = pending_enumerating;
    index.size_bytes[row] = 0;
    index.size_blocks[row] = init_values.size_blocks;
    index.entry_count[row] = 0;
    @atomicStore(u8, &index.state[row], @backingInt(State.queued), .release);
}

const Worker = struct {
    getdents_buffer: [getdents_buffer_size]u8 align(8),
    path_buffer: [path_bytes_max]u8,
};

fn worker_main(index: *Index) void {
    var worker: Worker = undefined;
    var generation_seen: u32 = 0;
    while (true) {
        while (true) {
            const generation = index.scan_generation.load(.acquire);
            if (generation != generation_seen) {
                generation_seen = generation;
                break;
            }
            futex_wait(&index.scan_generation, generation);
        }
        if (index.stopping.load(.acquire)) return;

        index.worker_scan(&worker);
        if (index.workers_busy.fetchSub(1, .acq_rel) == 1) {
            futex_wake(&index.workers_busy, 1);
        }
    }
}

fn worker_scan(index: *Index, worker: *Worker) void {
    while (true) {
        if (index.cancelled.load(.acquire)) return;
        const row = index.row_cursor.fetchAdd(1, .monotonic);
        if (row >= index.state.len) return;
        if (!index.worker_wait_queued(row)) return;
        index.worker_scan_directory(worker, row);
    }
}

fn worker_wait_queued(index: *Index, row: u32) bool {
    assert(row < index.state.len);
    var spins: u32 = 0;
    while (true) {
        const state_row = @atomicLoad(u8, &index.state[row], .acquire);
        const state_root = @atomicLoad(u8, &index.state[0], .acquire);
        if (state_row == @backingInt(State.queued)) return true;
        if (state_root == @backingInt(State.complete)) return false;
        if (index.cancelled.load(.acquire)) return false;
        spins += 1;
        if (spins < 128) {
            std.atomic.spinLoopHint();
        } else {
            sleep_ns(20 * std.time.ns_per_us);
        }
    }
}

const Totals = struct {
    size_bytes: u64 = 0,
    size_blocks: u64 = 0,
    entry_count: u64 = 0,
};

fn worker_scan_directory(index: *Index, worker: *Worker, row: u32) void {
    assert(row < index.row_count_used());
    assert(@atomicLoad(u8, &index.state[row], .acquire) == @backingInt(State.queued));

    var totals: Totals = .{};
    const fd = index.worker_open_row(worker, row) orelse {
        index.worker_finish_directory(row, totals);
        return;
    };
    defer _ = linux.close(fd);

    while (true) {
        if (index.cancelled.load(.acquire)) break;
        const rc = linux.getdents64(
            fd,
            &worker.getdents_buffer,
            @intCast(worker.getdents_buffer.len),
        );
        if (linux.errno(rc) != .SUCCESS) {
            index.flag_set(row, Flag.open_failed);
            break;
        }
        if (rc == 0) break;
        assert(rc <= worker.getdents_buffer.len);
        index.worker_scan_entries(row, fd, worker.getdents_buffer[0..rc], &totals);
    }
    index.worker_finish_directory(row, totals);
}

fn worker_scan_entries(index: *Index, row: u32, fd: i32, buffer: []const u8, totals: *Totals) void {
    assert(buffer.len > 0);
    var offset: usize = 0;
    while (offset < buffer.len) {
        const entry: *align(1) const linux.dirent64 = @ptrCast(&buffer[offset]);
        assert(entry.reclen > 0);
        offset += entry.reclen;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
        if (name_is_dot(name)) continue;

        var stat: linux.Statx = undefined;
        const rc = linux.statx(fd, name.ptr, statx_flags, statx_mask, &stat);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT => continue,
            else => {
                index.flag_set(row, Flag.stat_failed);
                continue;
            },
        }
        if (stat.mnt_id != index.root_mount_id) continue;

        totals.entry_count += 1;
        if (stat.mode & linux.S.IFMT == linux.S.IFDIR) {
            if (name.len > name_length_max) {
                index.flag_set(row, Flag.name_too_long);
                index.worker_drop_child(row);
                continue;
            }
            index.worker_add_child(row, name, &stat);
            continue;
        }
        const counted_already = stat.nlink > 1 and !index.hardlink_first(hardlink_key(&stat));
        if (!counted_already) {
            totals.size_bytes += stat.size;
            totals.size_blocks += stat.blocks;
        }
    }
    assert(offset == buffer.len);
}

fn worker_add_child(index: *Index, row: u32, name: []const u8, stat: *const linux.Statx) void {
    assert(name.len > 0);
    assert(name.len <= name_length_max);

    const name_length: u32 = @intCast(name.len);
    const name_bytes_used: u64 = index.name_bytes_used.load(.monotonic);
    const names_full = name_bytes_used + name_length > index.names.len;
    const rows_full = index.row_count.load(.monotonic) >= index.state.len;
    if (names_full or rows_full) return index.worker_drop_child(row);

    const name_offset = index.name_bytes_used.fetchAdd(name_length, .monotonic);
    if (@as(u64, name_offset) + name_length > index.names.len) return index.worker_drop_child(row);
    const child = index.row_count.fetchAdd(1, .monotonic);
    if (child >= index.state.len) return index.worker_drop_child(row);
    @memcpy(index.names[name_offset..][0..name.len], name);

    _ = @atomicRmw(u32, &index.pending[row], .Add, 1, .monotonic);
    index.next_sibling[child] = row_none;
    index.row_write(child, .{
        .parent = row,
        .name_offset = name_offset,
        .name_length = @intCast(name.len),
        .size_blocks = stat.blocks,
    });
    index.next_sibling[child] = index.first_child[row];
    @atomicStore(u32, &index.first_child[row], child, .release);
}

fn worker_drop_child(index: *Index, row: u32) void {
    assert(row < index.state.len);
    _ = @atomicRmw(u8, &index.flags[row], .Or, Flag.children_dropped, .monotonic);
    _ = index.rows_dropped.fetchAdd(1, .monotonic);
}

fn worker_finish_directory(index: *Index, row: u32, totals: Totals) void {
    _ = index.entries_scanned.fetchAdd(totals.entry_count, .monotonic);
    index.worker_finish_directory_totals(row, totals);
    index.row_complete_one(row);
}

fn worker_finish_directory_totals(index: *Index, row: u32, totals: Totals) void {
    assert(row < index.state.len);
    _ = @atomicRmw(u64, &index.size_bytes[row], .Add, totals.size_bytes, .monotonic);
    _ = @atomicRmw(u64, &index.size_blocks[row], .Add, totals.size_blocks, .monotonic);
    _ = @atomicRmw(u64, &index.entry_count[row], .Add, totals.entry_count, .monotonic);
}

fn row_complete_one(index: *Index, row_first: u32) void {
    var row = row_first;
    var depth: u32 = 0;
    while (depth <= row_depth_max) : (depth += 1) {
        assert(row < index.state.len);
        const pending_before = @atomicRmw(u32, &index.pending[row], .Sub, 1, .acq_rel);
        assert(pending_before > 0);
        if (pending_before > 1) return;

        @atomicStore(u8, &index.state[row], @backingInt(State.complete), .release);
        const parent = index.parent[row];
        if (parent == row_none) {
            assert(row == 0);
            return;
        }
        index.worker_finish_directory_totals(parent, .{
            .size_bytes = @atomicLoad(u64, &index.size_bytes[row], .acquire),
            .size_blocks = @atomicLoad(u64, &index.size_blocks[row], .acquire),
            .entry_count = @atomicLoad(u64, &index.entry_count[row], .acquire),
        });
        row = parent;
    }
    unreachable;
}

fn worker_open_row(index: *Index, worker: *Worker, row: u32) ?i32 {
    assert(row < index.state.len);
    const path = index.row_path(row, .relative, &worker.path_buffer) orelse {
        index.flag_set(row, Flag.path_too_long);
        return null;
    };
    return open_directory(index.root_fd, path.ptr, resolve_contained) catch {
        index.flag_set(row, Flag.open_failed);
        return null;
    };
}

pub const PathBase = enum { relative, absolute };

pub fn row_path(index: *const Index, row: u32, base: PathBase, buffer: []u8) ?[:0]u8 {
    assert(row < index.state.len);
    assert(buffer.len > 0);
    if (row == 0) {
        const root: []const u8 = if (base == .absolute) index.root_path() else ".";
        if (root.len + 1 > buffer.len) return null;
        @memcpy(buffer[0..root.len], root);
        buffer[root.len] = 0;
        return buffer[0..root.len :0];
    }
    const prefix = if (base == .absolute) std.mem.trimEnd(u8, index.root_path(), "/") else "";

    var length: usize = prefix.len;
    var depth: u32 = 0;
    var cursor = row;
    while (cursor != 0) : (cursor = index.parent[cursor]) {
        if (depth == depth_max) return null;
        depth += 1;
        length += @as(usize, index.name_length[cursor]) + 1;
    }
    if (base == .relative) length -= 1;
    if (length + 1 > buffer.len) return null;

    buffer[length] = 0;
    var position = length;
    cursor = row;
    while (cursor != 0) : (cursor = index.parent[cursor]) {
        const name = index.names[index.name_offset[cursor]..][0..index.name_length[cursor]];
        position -= name.len;
        @memcpy(buffer[position..][0..name.len], name);
        if (position > prefix.len) {
            position -= 1;
            buffer[position] = '/';
        }
    }
    assert(position == prefix.len);
    @memcpy(buffer[0..prefix.len], prefix);
    return buffer[0..length :0];
}

pub fn root_path(index: *const Index) []const u8 {
    return index.root_path_buffer[0..index.root_path_length];
}

fn flag_set(index: *Index, row: u32, flag: u8) void {
    assert(@popCount(flag) == 1);
    _ = @atomicRmw(u8, &index.flags[row], .Or, flag, .monotonic);
    _ = index.error_count.fetchAdd(1, .monotonic);
}

fn hardlink_key(stat: *const linux.Statx) u64 {
    const device = (@as(u64, stat.dev_major) << 32) | stat.dev_minor;
    var key = stat.ino ^ (device *% 0x9E3779B97F4A7C15);
    key ^= key >> 31;
    key *%= 0xBF58476D1CE4E5B9;
    key ^= key >> 29;
    return key;
}

fn hardlink_first(index: *Index, key: u64) bool {
    assert(std.math.isPowerOfTwo(index.hardlink_keys.len));
    if (key == hardlink_slot_empty) return true;

    const mask = index.hardlink_keys.len - 1;
    var slot: usize = @intCast((key *% 0x9E3779B97F4A7C15) >> 32 & mask);
    var probe: u32 = 0;
    while (probe < hardlink_probe_max) : (probe += 1) {
        const slot_pointer = &index.hardlink_keys[slot];
        const previous = @cmpxchgStrong(
            u64,
            slot_pointer,
            hardlink_slot_empty,
            key,
            .monotonic,
            .monotonic,
        );
        if (previous == null) return true;
        if (previous.? == key) return false;
        slot = (slot + 1) & mask;
    }
    index.hardlinks_overflowed.store(true, .monotonic);
    return true;
}

const resolve_contained = resolve_beneath | resolve_no_symlinks | resolve_no_xdev;
const resolve_no_xdev = 0x01;
const resolve_no_symlinks = 0x04;
const resolve_beneath = 0x08;

const OpenHow = extern struct { flags: u64, mode: u64, resolve: u64 };

fn open_directory(dir_fd: i32, path: [*:0]const u8, resolve: u64) !i32 {
    const open_flags: u32 = @bitCast(linux.O{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    });
    var how: OpenHow = .{ .flags = open_flags, .mode = 0, .resolve = resolve };
    const rc = linux.syscall4(
        .openat2,
        @bitCast(@as(isize, dir_fd)),
        @intFromPtr(path),
        @intFromPtr(&how),
        @sizeOf(OpenHow),
    );
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .ACCES, .PERM => error.AccessDenied,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .XDEV => error.CrossesMount,
        .NOSYS => error.Openat2Unsupported,
        else => error.OpenFailed,
    };
}

fn futex_wait(value: *const std.atomic.Value(u32), expected: u32) void {
    _ = linux.futex_4arg(&value.raw, .{ .cmd = .WAIT, .private = true }, expected, null);
}

fn futex_wake(value: *const std.atomic.Value(u32), waiters_max: u32) void {
    _ = linux.futex_3arg(&value.raw, .{ .cmd = .WAKE, .private = true }, waiters_max);
}

fn sleep_ns(duration_ns: u64) void {
    const duration: linux.timespec = .{
        .sec = @intCast(duration_ns / std.time.ns_per_s),
        .nsec = @intCast(duration_ns % std.time.ns_per_s),
    };
    _ = linux.nanosleep(&duration, null);
}

fn name_is_dot(name: []const u8) bool {
    if (name.len == 1) return name[0] == '.';
    if (name.len == 2) return name[0] == '.' and name[1] == '.';
    return false;
}

const testing = std.testing;
const io = testing.io;

const test_options: Options = .{
    .row_count_max = 1024,
    .name_bytes_max = 64 * 1024,
    .hardlink_slot_count = 1024,
    .worker_count = 4,
};

fn test_tree_create(dir: std.Io.Dir) !void {
    try dir.createDirPath(io, "a/b/c");
    try dir.createDirPath(io, "empty");
    try dir.createDirPath(io, "wide");
    try dir.writeFile(io, .{ .sub_path = "a/one", .data = "1" });
    try dir.writeFile(io, .{ .sub_path = "a/b/two", .data = "22" });
    try dir.writeFile(io, .{ .sub_path = "a/b/c/big", .data = &@as([20_000]u8, @splat('x')) });
    try dir.symLink(io, "a/b/c/big", "link", .{});
    try dir.hardLink("a/b/c/big", dir, "big-hardlink", io, .{});

    var wide = try dir.openDir(io, "wide", .{});
    defer wide.close(io);
    var name_buffer: [64]u8 = undefined;
    for (0..3000) |file_index| {
        const name = try std.fmt.bufPrint(&name_buffer, "file-with-a-long-name-{d}", .{file_index});
        try wide.writeFile(io, .{ .sub_path = name, .data = "" });
    }
}

fn test_reference_totals(dir: std.Io.Dir) !Totals {
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(testing.allocator);

    var root_stat: linux.Statx = undefined;
    try testing.expect(
        linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, statx_mask, &root_stat) == 0,
    );
    var totals: Totals = .{ .size_blocks = root_stat.blocks };

    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        var stat: linux.Statx = undefined;
        const rc = linux.statx(entry.dir.handle, entry.basename, statx_flags, statx_mask, &stat);
        try testing.expect(rc == 0);
        totals.entry_count += 1;
        const is_directory = stat.mode & linux.S.IFMT == linux.S.IFDIR;
        if (!is_directory and stat.nlink > 1) {
            if ((try seen.fetchPut(testing.allocator, stat.ino, {})) != null) continue;
        }
        if (!is_directory) totals.size_bytes += stat.size;
        totals.size_blocks += stat.blocks;
    }
    return totals;
}

fn test_scan(index: *Index, root: []const u8) !void {
    try index.scan_start(root);
    index.scan_wait();
    try testing.expectEqual(State.complete, index.row_state(0));
}

test "scan totals match an independent reference walk" {
    var temp = testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try test_tree_create(temp.dir);
    const root = try temp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var index: Index = undefined;
    try index.init(testing.allocator, test_options);
    defer index.deinit(testing.allocator);
    try test_scan(&index, root);

    const reference = try test_reference_totals(temp.dir);
    try testing.expectEqual(reference, Totals{
        .size_bytes = index.size_bytes[0],
        .size_blocks = index.size_blocks[0],
        .entry_count = index.entry_count[0],
    });
    const test_tree_directories = [_][]const u8{ ".", "a", "a/b", "a/b/c", "empty", "wide" };
    try testing.expectEqual(test_tree_directories.len, index.row_count_used());
    try testing.expectEqual(reference.entry_count, index.entries_scanned.load(.acquire));
    try testing.expectEqual(@as(u32, 0), index.rows_dropped.load(.acquire));
    try testing.expectEqual(@as(u32, 0), index.error_count.load(.acquire));
    try testing.expect(!index.hardlinks_overflowed.load(.acquire));
}

test "scan rows form a tree whose totals add up" {
    var temp = testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try test_tree_create(temp.dir);
    const root = try temp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var index: Index = undefined;
    try index.init(testing.allocator, test_options);
    defer index.deinit(testing.allocator);
    try test_scan(&index, root);
    try test_scan(&index, root);

    var row: u32 = 0;
    while (row < index.row_count_used()) : (row += 1) {
        try testing.expectEqual(State.complete, index.row_state(row));
        var children_blocks: u64 = 0;
        var child = index.row_first_child(row);
        while (child != row_none) : (child = index.next_sibling[child]) {
            try testing.expectEqual(row, index.parent[child]);
            children_blocks += index.size_blocks[child];
        }
        try testing.expect(index.size_blocks[row] >= children_blocks);
    }
    const wide = test_row_find(&index, 0, "wide").?;
    try testing.expectEqual(@as(u64, 3000), index.entry_count[wide]);
    try testing.expectEqual(row_none, index.row_first_child(test_row_find(&index, 0, "empty").?));
}

test "scan past the row budget completes and marks dropped subtrees" {
    var temp = testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try test_tree_create(temp.dir);
    const root = try temp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var options = test_options;
    options.row_count_max = 3;
    var index: Index = undefined;
    try index.init(testing.allocator, options);
    defer index.deinit(testing.allocator);
    try test_scan(&index, root);

    try testing.expectEqual(@as(u32, 3), index.row_count_used());
    try testing.expect(index.rows_dropped.load(.acquire) > 0);
    var flagged: u32 = 0;
    for (index.flags[0..3]) |flags| {
        if (flags & Flag.children_dropped != 0) flagged += 1;
    }
    try testing.expect(flagged > 0);
}

test "scan cancellation stops the workers" {
    var temp = testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try test_tree_create(temp.dir);
    const root = try temp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var index: Index = undefined;
    try index.init(testing.allocator, test_options);
    defer index.deinit(testing.allocator);
    try index.scan_start(root);
    index.scan_cancel();
    index.scan_wait();
    try testing.expect(index.root_fd == -1);

    try test_scan(&index, root);
    const reference = try test_reference_totals(temp.dir);
    try testing.expectEqual(reference.size_blocks, index.size_blocks[0]);
    try testing.expectEqual(reference.entry_count, index.entry_count[0]);
}

fn test_row_find(index: *const Index, parent: u32, name: []const u8) ?u32 {
    var child = index.row_first_child(parent);
    while (child != row_none) : (child = index.next_sibling[child]) {
        if (std.mem.eql(u8, index.row_name(child), name)) return child;
    }
    return null;
}

test "row paths rebuild relative and absolute paths from parent links" {
    var temp = testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try test_tree_create(temp.dir);
    const root = try temp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var index: Index = undefined;
    try index.init(testing.allocator, test_options);
    defer index.deinit(testing.allocator);
    try test_scan(&index, root);

    const a = test_row_find(&index, 0, "a").?;
    const c = test_row_find(&index, test_row_find(&index, a, "b").?, "c").?;
    var buffer: [path_bytes_max]u8 = undefined;
    try testing.expectEqualStrings(".", index.row_path(0, .relative, &buffer).?);
    try testing.expectEqualStrings(root, index.row_path(0, .absolute, &buffer).?);
    try testing.expectEqualStrings("a/b/c", index.row_path(c, .relative, &buffer).?);
    const absolute = try std.fs.path.join(testing.allocator, &.{ root, "a/b/c" });
    defer testing.allocator.free(absolute);
    try testing.expectEqualStrings(absolute, index.row_path(c, .absolute, &buffer).?);
    const path_z_len = "a/b/c".len + 1;
    try testing.expectEqual(null, index.row_path(c, .relative, buffer[0 .. path_z_len - 1]));
    try testing.expectEqualStrings("a/b/c", index.row_path(c, .relative, buffer[0..path_z_len]).?);
}

test "scan of a chain deeper than any openable path completes" {
    var temp = testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    var dir = try temp.dir.openDir(io, ".", .{});
    var level: u32 = 0;
    while (level < depth_max + 1) : (level += 1) {
        try dir.createDir(io, "a", .default_dir);
        const next = try dir.openDir(io, "a", .{});
        dir.close(io);
        dir = next;
    }
    dir.close(io);
    const root = try temp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var options = test_options;
    options.row_count_max = 4096;
    var index: Index = undefined;
    try index.init(testing.allocator, options);
    defer index.deinit(testing.allocator);
    try test_scan(&index, root);

    try testing.expectEqual(depth_max + 2, index.row_count_used());
    try testing.expectEqual(@as(u32, 1), index.error_count.load(.acquire));
}
