//! The physical floor for a VFS disk usage scan of one tree.
//!
//! Usage: bench-floor <absolute path> <runs> <modes,csv> <threads,csv>
//! Modes: open, getdents, statx, full, uring.
//!
//! Discovery walks the tree once (same filesystem only) and records every
//! directory path and child name. Each timed run then replays only the kernel
//! work a scan cannot avoid, with threads pulling directories from an atomic
//! counter: no discovery dependency, no store, no locks. A real scan can
//! approach these times, not beat them, so compare `bench-fs-index` against
//! `full` at the same thread count.
//!
//!   open      open + close every directory
//!   getdents  open + getdents64 every directory (names only)
//!   statx     open + statx every entry, names known in advance
//!   full      open + getdents64 + statx every entry: what a scan must do
//!   uring     full, with statx pipelined through io_uring across directories
//!             (URING_DEPTH, default 256; IOWQ_MAX caps kernel workers)
//!
//! Warm runs follow one untimed warmup. With COLD=1 the page, dentry and inode
//! caches are dropped before every run, which needs passwordless sudo and slows
//! the whole host. Every run prints how many statx calls succeeded, so modes can
//! be checked for doing identical work.

const std = @import("std");
const linux = std.os.linux;
const assert = std.debug.assert;

const Directory = struct { path_offset: u32, names_offset: u32, names_count: u32 };

const Mode = enum { open, getdents, statx, full, uring };

var paths: std.ArrayList(u8) = .empty;
var names: std.ArrayList(u8) = .empty;
var name_offsets: std.ArrayList(u32) = .empty;
var directories: std.ArrayList(Directory) = .empty;

var directory_next: std.atomic.Value(u32) = .init(0);
var stat_ok: std.atomic.Value(u64) = .init(0);
var stat_failed: std.atomic.Value(u64) = .init(0);
var open_failed: std.atomic.Value(u64) = .init(0);
/// Sum of results, so the compiler cannot discard the syscalls' outputs.
var checksum: std.atomic.Value(u64) = .init(0);

const statx_mask = linux.STATX_TYPE | linux.STATX_SIZE | linux.STATX_BLOCKS | linux.STATX_INO;
const getdents_buffer_size = 64 * 1024;

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    const gpa = gpa_state.allocator();
    const args = try std.process.argsAlloc(gpa);
    if (args.len != 5) return error.Usage;
    const runs = try std.fmt.parseInt(u32, args[2], 10);
    if (runs == 0 or runs > 32) return error.RunsOutOfRange;
    const cold = std.posix.getenv("COLD") != null;

    try discover(gpa, args[1]);
    std.debug.print("path={s} directories={d} entries={d} cold={}\n", .{
        args[1], directories.items.len, name_offsets.items.len, cold,
    });
    std.debug.print("mode\tthreads\tmedian_ms\tmin_ms\tmax_ms\tns_per_entry\tstat_ok\n", .{});

    var mode_iterator = std.mem.tokenizeScalar(u8, args[3], ',');
    while (mode_iterator.next()) |mode_name| {
        const mode = std.meta.stringToEnum(Mode, mode_name) orelse return error.UnknownMode;
        var thread_iterator = std.mem.tokenizeScalar(u8, args[4], ',');
        while (thread_iterator.next()) |threads_text| {
            const threads = try std.fmt.parseInt(u32, threads_text, 10);
            try measure(gpa, mode, threads, runs, cold);
        }
    }
}

fn measure(gpa: std.mem.Allocator, mode: Mode, threads: u32, runs: u32, cold: bool) !void {
    var samples: [32]u64 = undefined;
    if (!cold) _ = try run(mode, threads);
    for (samples[0..runs]) |*sample| {
        if (cold) try caches_drop(gpa);
        stat_ok.store(0, .monotonic);
        stat_failed.store(0, .monotonic);
        open_failed.store(0, .monotonic);
        sample.* = try run(mode, threads);
    }
    std.mem.sort(u64, samples[0..runs], {}, std.sort.asc(u64));
    const median_ns = samples[runs / 2];
    const entries: f64 = @floatFromInt(name_offsets.items.len);
    std.debug.print("{s}\t{d}\t{d:.1}\t{d:.1}\t{d:.1}\t{d:.0}\t{d}\n", .{
        @tagName(mode),
        threads,
        ns_to_ms(median_ns),
        ns_to_ms(samples[0]),
        ns_to_ms(samples[runs - 1]),
        @as(f64, @floatFromInt(median_ns)) / entries,
        stat_ok.load(.monotonic),
    });
    const failures = stat_failed.load(.monotonic) + open_failed.load(.monotonic);
    if (failures > 0) std.debug.print("  failures: stat={d} open={d}\n", .{
        stat_failed.load(.monotonic), open_failed.load(.monotonic),
    });
}

fn run(mode: Mode, threads: u32) !u64 {
    assert(threads > 0);
    var handles: [256]std.Thread = undefined;
    if (threads > handles.len) return error.TooManyThreads;
    directory_next.store(0, .monotonic);
    var timer = try std.time.Timer.start();
    for (handles[0..threads]) |*handle| {
        handle.* = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, worker, .{mode});
    }
    for (handles[0..threads]) |handle| handle.join();
    return timer.read();
}

fn worker(mode: Mode) void {
    if (mode == .uring) return uring_worker();
    var buffer: [getdents_buffer_size]u8 align(8) = undefined;
    var sum: u64 = 0;
    while (true) {
        const index = directory_next.fetchAdd(1, .monotonic);
        if (index >= directories.items.len) break;
        const directory = directories.items[index];
        const fd = directory_open(directory) orelse continue;
        defer _ = linux.close(fd);
        switch (mode) {
            .open => sum +%= 1,
            .getdents, .full => sum +%= worker_enumerate(fd, &buffer, mode == .full),
            .statx => {
                const first = directory.names_offset;
                const offsets = name_offsets.items[first..][0..directory.names_count];
                for (offsets) |offset| {
                    sum +%= stat_count(fd, @ptrCast(names.items[offset..].ptr));
                }
            },
            .uring => unreachable,
        }
    }
    _ = checksum.fetchAdd(sum, .monotonic);
}

fn worker_enumerate(fd: i32, buffer: []align(8) u8, stat: bool) u64 {
    var sum: u64 = 0;
    while (true) {
        const rc = linux.getdents64(fd, buffer.ptr, buffer.len);
        if (linux.E.init(rc) != .SUCCESS or rc == 0) return sum;
        var offset: usize = 0;
        while (offset < rc) {
            const entry: *align(1) const linux.dirent64 = @ptrCast(&buffer[offset]);
            offset += entry.reclen;
            if (entry_is_dot(entry)) continue;
            sum +%= entry.ino;
            if (stat) sum +%= stat_count(fd, @ptrCast(&entry.name));
        }
    }
}

fn stat_count(fd: i32, name: [*:0]const u8) u64 {
    var stat: linux.Statx = undefined;
    const rc = linux.statx(fd, name, linux.AT.SYMLINK_NOFOLLOW, statx_mask, &stat);
    if (linux.E.init(rc) != .SUCCESS) {
        _ = stat_failed.fetchAdd(1, .monotonic);
        return 0;
    }
    _ = stat_ok.fetchAdd(1, .monotonic);
    return stat.blocks;
}

/// Open directories per io_uring thread. Each holds a descriptor until its
/// last statx completes, so this bounds descriptors at threads times this.
const uring_open_directories_max = 32;
const uring_depth_max = 1024;

const UringSlot = struct { name: [256]u8 align(8), directory: u32, stat: linux.Statx };
const UringDirectory = struct { fd: i32, outstanding: u32, enumerating: bool };

/// Keeps statx requests in flight across directories up to the ring depth.
/// Names are copied into per-request slots so the getdents buffer can be
/// reused at once; a directory closes when its last request completes.
const Uring = struct {
    ring: linux.IoUring,
    slots: [uring_depth_max]UringSlot,
    slots_free: [uring_depth_max]u32,
    slots_free_count: u32,
    open: [uring_open_directories_max]UringDirectory,
    open_free: [uring_open_directories_max]u32,
    open_free_count: u32,
    sum: u64,

    fn reap(uring: *Uring) void {
        _ = uring.ring.submit_and_wait(1) catch unreachable;
        var completions: [256]linux.io_uring_cqe = undefined;
        while (true) {
            const count = uring.ring.copy_cqes(&completions, 0) catch unreachable;
            if (count == 0) return;
            for (completions[0..count]) |completion| uring.reap_one(completion);
        }
    }

    fn reap_one(uring: *Uring, completion: linux.io_uring_cqe) void {
        const slot_index: u32 = @intCast(completion.user_data);
        const slot = &uring.slots[slot_index];
        if (completion.res < 0) {
            _ = stat_failed.fetchAdd(1, .monotonic);
        } else {
            _ = stat_ok.fetchAdd(1, .monotonic);
            uring.sum +%= slot.stat.blocks;
        }
        const directory = &uring.open[slot.directory];
        directory.outstanding -= 1;
        if (directory.outstanding == 0 and !directory.enumerating) uring.close(slot.directory);
        uring.slots_free[uring.slots_free_count] = slot_index;
        uring.slots_free_count += 1;
    }

    fn close(uring: *Uring, open_index: u32) void {
        _ = linux.close(uring.open[open_index].fd);
        uring.open_free[uring.open_free_count] = open_index;
        uring.open_free_count += 1;
    }
};

fn uring_worker() void {
    const depth = env_u32("URING_DEPTH", 256);
    assert(depth <= uring_depth_max);
    const uring = std.heap.page_allocator.create(Uring) catch unreachable;
    defer std.heap.page_allocator.destroy(uring);
    const flags = linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN;
    uring.ring = linux.IoUring.init(@intCast(depth), flags) catch unreachable;
    defer uring.ring.deinit();
    const iowq_max = env_u32("IOWQ_MAX", 0);
    if (iowq_max != 0) {
        var workers = [2]u32{ iowq_max, iowq_max };
        const rc = linux.io_uring_register(uring.ring.fd, .REGISTER_IOWQ_MAX_WORKERS, &workers, 2);
        assert(linux.E.init(rc) == .SUCCESS);
    }
    uring.slots_free_count = depth;
    for (uring.slots_free[0..depth], 0..) |*free, index| free.* = @intCast(index);
    uring.open_free_count = uring_open_directories_max;
    for (&uring.open_free, 0..) |*free, index| free.* = @intCast(index);
    uring.sum = 0;

    var buffer: [getdents_buffer_size]u8 align(8) = undefined;
    while (true) {
        const index = directory_next.fetchAdd(1, .monotonic);
        if (index >= directories.items.len) break;
        const fd = directory_open(directories.items[index]) orelse continue;
        while (uring.open_free_count == 0) uring.reap();
        uring.open_free_count -= 1;
        const open_index = uring.open_free[uring.open_free_count];
        uring.open[open_index] = .{ .fd = fd, .outstanding = 0, .enumerating = true };
        uring_enumerate(uring, open_index, &buffer);
        uring.open[open_index].enumerating = false;
        if (uring.open[open_index].outstanding == 0) uring.close(open_index);
    }
    while (uring.slots_free_count < depth) uring.reap();
    _ = checksum.fetchAdd(uring.sum, .monotonic);
}

fn uring_enumerate(uring: *Uring, open_index: u32, buffer: []align(8) u8) void {
    const fd = uring.open[open_index].fd;
    while (true) {
        const rc = linux.getdents64(fd, buffer.ptr, buffer.len);
        if (linux.E.init(rc) != .SUCCESS or rc == 0) return;
        var offset: usize = 0;
        while (offset < rc) {
            const entry: *align(1) const linux.dirent64 = @ptrCast(&buffer[offset]);
            offset += entry.reclen;
            if (entry_is_dot(entry)) continue;
            while (uring.slots_free_count == 0) uring.reap();
            uring.slots_free_count -= 1;
            const slot_index = uring.slots_free[uring.slots_free_count];
            const slot = &uring.slots[slot_index];
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
            @memcpy(slot.name[0..name.len], name);
            slot.name[name.len] = 0;
            slot.directory = open_index;
            uring.open[open_index].outstanding += 1;
            const name_z = slot.name[0..name.len :0];
            const flags = linux.AT.SYMLINK_NOFOLLOW;
            _ = uring.ring.statx(slot_index, fd, name_z, flags, statx_mask, &slot.stat) catch
                unreachable;
        }
        _ = uring.ring.submit() catch unreachable;
    }
}

fn directory_open(directory: Directory) ?i32 {
    const path: [*:0]const u8 = @ptrCast(paths.items[directory.path_offset..].ptr);
    const flags: linux.O = .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
        .NOFOLLOW = true,
    };
    const rc = linux.openat(linux.AT.FDCWD, path, flags, 0);
    if (linux.E.init(rc) != .SUCCESS) {
        _ = open_failed.fetchAdd(1, .monotonic);
        return null;
    }
    return @intCast(rc);
}

/// Breadth-first walk recording directory paths and child names, staying on
/// the root's filesystem.
fn discover(gpa: std.mem.Allocator, root: []const u8) !void {
    var root_stat: linux.Stat = undefined;
    const root_z = try gpa.dupeZ(u8, root);
    if (linux.E.init(linux.stat(root_z, &root_stat)) != .SUCCESS) return error.RootStatFailed;
    try directories.append(gpa, .{ .path_offset = 0, .names_offset = 0, .names_count = 0 });
    try paths.appendSlice(gpa, root_z[0 .. root.len + 1]);

    var buffer: [getdents_buffer_size]u8 align(8) = undefined;
    var index: usize = 0;
    while (index < directories.items.len) : (index += 1) {
        const fd = directory_open(directories.items[index]) orelse continue;
        defer _ = linux.close(fd);
        directories.items[index].names_offset = @intCast(name_offsets.items.len);
        while (true) {
            const rc = linux.getdents64(fd, &buffer, buffer.len);
            if (linux.E.init(rc) != .SUCCESS or rc == 0) break;
            var offset: usize = 0;
            while (offset < rc) {
                const entry: *align(1) const linux.dirent64 = @ptrCast(&buffer[offset]);
                offset += entry.reclen;
                if (entry_is_dot(entry)) continue;
                try discover_entry(gpa, index, fd, entry, root_stat.dev);
            }
        }
    }
}

fn discover_entry(
    gpa: std.mem.Allocator,
    index: usize,
    fd: i32,
    entry: *align(1) const linux.dirent64,
    device: u64,
) !void {
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
    try name_offsets.append(gpa, @intCast(names.items.len));
    try names.appendSlice(gpa, name);
    try names.append(gpa, 0);
    directories.items[index].names_count += 1;

    if (entry.type != linux.DT.DIR and entry.type != linux.DT.UNKNOWN) return;
    var stat: linux.Stat = undefined;
    const rc = linux.fstatat(fd, @ptrCast(&entry.name), &stat, linux.AT.SYMLINK_NOFOLLOW);
    if (linux.E.init(rc) != .SUCCESS) return;
    if (stat.mode & linux.S.IFMT != linux.S.IFDIR or stat.dev != device) return;

    // Appending may move `paths`, so reserve before slicing the parent path.
    const parent_offset = directories.items[index].path_offset;
    const parent_z: [*:0]const u8 = @ptrCast(paths.items[parent_offset..].ptr);
    const parent_length = std.mem.len(parent_z);
    try paths.ensureUnusedCapacity(gpa, parent_length + name.len + 2);
    const parent = paths.items[parent_offset..][0..parent_length];
    const path_offset: u32 = @intCast(paths.items.len);
    paths.appendSliceAssumeCapacity(parent);
    if (parent[parent.len - 1] != '/') paths.appendAssumeCapacity('/');
    paths.appendSliceAssumeCapacity(name);
    paths.appendAssumeCapacity(0);
    try directories.append(gpa, .{
        .path_offset = path_offset,
        .names_offset = 0,
        .names_count = 0,
    });
}

fn entry_is_dot(entry: *align(1) const linux.dirent64) bool {
    const name: [*]const u8 = @ptrCast(&entry.name);
    if (name[0] != '.') return false;
    return name[1] == 0 or (name[1] == '.' and name[2] == 0);
}

fn caches_drop(gpa: std.mem.Allocator) !void {
    const command = "sync; echo 3 > /proc/sys/vm/drop_caches";
    const argv = [_][]const u8{ "sudo", "-n", "sh", "-c", command };
    var child = std.process.Child.init(&argv, gpa);
    const term = try child.spawnAndWait();
    if (term != .Exited or term.Exited != 0) return error.CachesDropFailed;
}

fn env_u32(name: [:0]const u8, default: u32) u32 {
    const value = std.posix.getenv(name) orelse return default;
    return std.fmt.parseInt(u32, value, 10) catch default;
}

fn ns_to_ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}
