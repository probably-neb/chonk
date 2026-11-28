//! Disk usage index: one row per directory, holding exact subtree totals.
//!
//! Why directories only: a disk usage view needs exact subtree totals plus the
//! names of whatever is on screen. Totals aggregate into directory rows, while
//! file names and per-file sizes are re-read from the filesystem when a
//! directory is shown, which takes about a millisecond for a typical
//! directory. On a 3.85M entry home directory this keeps the index at 414k
//! rows, about a tenth of the entries, and the filesystem itself serves as the
//! name store without spilling anything to disk.
//!
//! Throughput model, measured on ext4, bcachefs and tmpfs: the floor is one
//! `getdents64` per directory plus one `statx` per entry. With a warm cache
//! this is CPU bound and scales with physical cores. With a cold cache it is
//! bound by storage latency times requests in flight, so the worker count
//! exceeds the core count. `statx` through io_uring always runs on a kernel
//! worker thread (`REQ_F_FORCE_ASYNC`), and measured no faster, so workers make
//! plain blocking syscalls.
//!
//! Scheduling: rows double as the work queue. Workers claim the next row with
//! one atomic increment and wait for it to be queued, so there are no task
//! allocations, locks or descriptor leases. Each directory is opened with
//! `openat2` from the root descriptor using a path rebuilt from parent links.
//! Worker threads are spawned once at init. Between scans they sleep on a
//! futex; during a scan an idle worker polls, since a queued row is usually
//! microseconds away and a futex handoff per row would cost more than it saves.
//!
//! Aggregation: a row is complete once it and every child row are complete.
//! `pending` counts the row itself while it enumerates, plus each incomplete
//! child. The row that completes last adds its totals into its parent exactly
//! once, walking upward in a bounded loop.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const assert = std.debug.assert;

const Index = @This();

// Rows, as parallel arrays indexed by row. Row 0 is the root.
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
hardlink_inodes: []u64,

row_count: std.atomic.Value(u32),
row_cursor: std.atomic.Value(u32),
name_bytes_used: std.atomic.Value(u32),
cancelled: std.atomic.Value(bool),

/// Entries scanned so far, for progress display. Updated once per directory.
entries_scanned: std.atomic.Value(u64),
/// Rows that could not be stored because the row or name budget was exhausted.
/// Their subtrees are missing from the totals.
rows_dropped: std.atomic.Value(u32),
/// Entries whose metadata could not be read, or directories that could not be
/// opened. Never fatal.
error_count: std.atomic.Value(u32),
/// Set when the hard link table filled and some hard links were counted more
/// than once.
hardlinks_overflowed: std.atomic.Value(bool),

root_fd: i32,
root_mount_id: u64,
root_path_buffer: [path_bytes_max]u8,
root_path_length: u32,
worker_count: u32,
workers: [worker_count_max]std.Thread,
/// Incremented to start a scan, or to stop the workers once `stopping` is set.
/// Workers sleep on it between scans.
scan_generation: std.atomic.Value(u32),
/// Workers still running the current scan. `scan_wait` sleeps on it.
workers_busy: std.atomic.Value(u32),
stopping: std.atomic.Value(bool),

pub const Options = struct {
    row_count_max: u32,
    name_bytes_max: u32,
    /// Must be a power of two.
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
/// Longest name a row can store. Linux filesystems cap names at 255 bytes, but
/// a few (ntfs3, vfat with utf8) can return longer UTF-8 names; directories
/// with such names are dropped and flagged, files are counted normally.
pub const name_length_max = std.math.maxInt(u8);
pub const worker_count_max = 64;
const path_bytes_max = std.fs.max_path_bytes;
/// A path of `path_bytes_max` bytes holds at most this many components.
const depth_max = path_bytes_max / 2;
/// Rows exist one level below the deepest openable directory: a directory at
/// `depth_max` is enumerated, and its subdirectories get rows that fail to open.
const row_depth_max = depth_max + 1;
const getdents_buffer_size = 64 * 1024;
const hardlink_probe_max = 32;
const worker_stack_size = 256 * 1024;

const statx_mask = linux.STATX_TYPE | linux.STATX_MODE | linux.STATX_NLINK | linux.STATX_INO |
    linux.STATX_SIZE | linux.STATX_BLOCKS | statx_mount_id;
/// Never follow symlinks, and never trigger an automount just by looking.
const statx_flags = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT;
/// `STATX_MNT_ID`, missing from the Zig standard library.
const statx_mount_id = 0x1000;

comptime {
    assert(std.math.isPowerOfTwo(getdents_buffer_size));
    assert(depth_max * 2 <= path_bytes_max);
    // A worker's stack must hold its getdents and path buffers.
    assert(@sizeOf(Worker) < worker_stack_size / 2);
}

/// Allocates every buffer and spawns the worker threads. Workers keep a pointer
/// to `index`, so it must not move until `deinit`.
pub fn init(index: *Index, gpa: std.mem.Allocator, options: Options) !void {
    assert(options.row_count_max > 0);
    // Workers reserve before checking, so the row and name counters can pass
    // their budgets by one reservation per worker; keep that clear of overflow.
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
        .hardlink_inodes = try gpa.alloc(u64, options.hardlink_slot_count),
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
    @memset(index.state, @intFromEnum(State.free));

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
    gpa.free(index.hardlink_inodes);
    index.* = undefined;
}

/// Starts scanning `path` on the worker threads. Rows become readable as
/// they are queued; totals of a row are final once its state is `complete`.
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
    const stat_failed = linux.E.init(rc) != .SUCCESS;
    if (stat_failed or stat.mask & statx_mount_id == 0) {
        _ = linux.close(fd);
        return if (stat_failed) error.RootStatFailed else error.MountIdUnsupported;
    }
    // From here the descriptor belongs to the index and `scan_wait` closes it.
    index.root_fd = fd;
    index.root_mount_id = statx_mount_id_get(&stat);
    index.row_write(0, .{
        .parent = row_none,
        .name_offset = 0,
        .name_length = 0,
        .size_blocks = stat.blocks,
    });
    index.row_count.store(1, .release);

    assert(index.workers_busy.load(.acquire) == 0);
    index.workers_busy.store(index.worker_count, .release);
    // Release publishes the reset and the root row to every worker.
    _ = index.scan_generation.fetchAdd(1, .release);
    std.Thread.Futex.wake(&index.scan_generation, worker_count_max);
}

/// Waits for the scan to finish or for cancellation to take effect.
pub fn scan_wait(index: *Index) void {
    assert(index.root_fd != -1);
    while (true) {
        const busy = index.workers_busy.load(.acquire);
        if (busy == 0) break;
        std.Thread.Futex.wait(&index.workers_busy, busy);
    }
    _ = linux.close(index.root_fd);
    index.root_fd = -1;
}

pub fn scan_cancel(index: *Index) void {
    index.cancelled.store(true, .release);
}

pub fn row_state(index: *const Index, row: u32) State {
    assert(row < index.row_count_used());
    return @enumFromInt(@atomicLoad(u8, &index.state[row], .acquire));
}

pub fn row_name(index: *const Index, row: u32) []const u8 {
    assert(row < index.row_count_used());
    if (row == 0) return index.root_path();
    return index.names[index.name_offset[row]..][0..index.name_length[row]];
}

/// Children are a singly linked list, newest first, readable while the row is
/// still being enumerated.
pub fn row_first_child(index: *const Index, row: u32) u32 {
    assert(row < index.row_count_used());
    return @atomicLoad(u32, &index.first_child[row], .acquire);
}

/// Rows in use. The row counter can pass the row budget by up to one per
/// worker, since workers reserve before checking.
pub fn row_count_used(index: *const Index) u32 {
    return @min(index.row_count.load(.acquire), @as(u32, @intCast(index.state.len)));
}

fn reset(index: *Index) void {
    @memset(index.state[0..index.row_count_used()], @intFromEnum(State.free));
    @memset(index.hardlink_inodes, 0);
    index.row_count.store(0, .release);
    index.row_cursor.store(0, .release);
    index.name_bytes_used.store(0, .release);
    index.cancelled.store(false, .release);
    index.entries_scanned.store(0, .release);
    index.rows_dropped.store(0, .release);
    index.error_count.store(0, .release);
    index.hardlinks_overflowed.store(false, .release);
}

/// Stops and joins the first `count` workers. Only called between scans.
fn workers_stop(index: *Index, count: u32) void {
    assert(count <= index.worker_count);
    assert(index.workers_busy.load(.acquire) == 0);
    index.stopping.store(true, .release);
    _ = index.scan_generation.fetchAdd(1, .release);
    std.Thread.Futex.wake(&index.scan_generation, worker_count_max);
    for (index.workers[0..count]) |worker| worker.join();
}

/// A directory's own inode adds its allocated blocks to the totals, but not
/// its apparent size: `st_size` of a directory is filesystem bookkeeping, not
/// data, and `du --apparent-size` counts it as zero too.
const RowInit = struct {
    parent: u32,
    name_offset: u32,
    name_length: u8,
    size_blocks: u64,
};

/// Fills a reserved row and publishes it as queued. Release ordering makes
/// every field visible to the worker that claims the row.
fn row_write(index: *Index, row: u32, init_values: RowInit) void {
    assert(row < index.state.len);
    assert(@atomicLoad(u8, &index.state[row], .acquire) == @intFromEnum(State.free));

    index.parent[row] = init_values.parent;
    index.first_child[row] = row_none;
    index.next_sibling[row] = row_none;
    index.name_offset[row] = init_values.name_offset;
    index.name_length[row] = init_values.name_length;
    index.flags[row] = 0;
    index.pending[row] = 1; // The row's own enumeration.
    index.size_bytes[row] = 0;
    index.size_blocks[row] = init_values.size_blocks;
    index.entry_count[row] = 0;
    @atomicStore(u8, &index.state[row], @intFromEnum(State.queued), .release);
}

const Worker = struct {
    getdents_buffer: [getdents_buffer_size]u8 align(8),
    path_buffer: [path_bytes_max]u8,
};

fn worker_main(index: *Index) void {
    var worker: Worker = undefined;
    var generation_seen: u32 = 0;
    while (true) {
        // Sleep until the next scan, or until told to stop.
        while (true) {
            const generation = index.scan_generation.load(.acquire);
            if (generation != generation_seen) {
                generation_seen = generation;
                break;
            }
            std.Thread.Futex.wait(&index.scan_generation, generation);
        }
        if (index.stopping.load(.acquire)) return;

        index.worker_scan(&worker);
        // Release makes this worker's row writes visible to `scan_wait`.
        if (index.workers_busy.fetchSub(1, .acq_rel) == 1) {
            std.Thread.Futex.wake(&index.workers_busy, 1);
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

/// Waits until `row` is queued. Returns false when the scan completes or is
/// cancelled first, meaning the row will never be queued. This is the one
/// unbounded wait: it ends when the root completes, which every queued row
/// eventually causes.
fn worker_wait_queued(index: *Index, row: u32) bool {
    assert(row < index.state.len);
    var spins: u32 = 0;
    while (true) {
        const state_row = @atomicLoad(u8, &index.state[row], .acquire);
        const state_root = @atomicLoad(u8, &index.state[0], .acquire);
        if (state_row == @intFromEnum(State.queued)) return true;
        if (state_root == @intFromEnum(State.complete)) return false;
        if (index.cancelled.load(.acquire)) return false;
        spins += 1;
        if (spins < 128) {
            std.atomic.spinLoopHint();
        } else {
            std.Thread.sleep(20 * std.time.ns_per_us);
        }
    }
}

/// Totals of the entries directly inside one directory, kept in registers
/// while it is enumerated and added to the row once.
const Totals = struct {
    size_bytes: u64 = 0,
    size_blocks: u64 = 0,
    entry_count: u64 = 0,
};

fn worker_scan_directory(index: *Index, worker: *Worker, row: u32) void {
    assert(row < index.row_count_used());
    assert(@atomicLoad(u8, &index.state[row], .acquire) == @intFromEnum(State.queued));

    var totals: Totals = .{};
    const fd = index.worker_open_row(worker, row) orelse {
        index.worker_finish_directory(row, totals);
        return;
    };
    defer _ = linux.close(fd);

    while (true) {
        // Checked per batch so cancelling waits for at most one batch of statx
        // calls, not a whole directory of millions of entries.
        if (index.cancelled.load(.acquire)) break;
        const rc = linux.getdents64(fd, &worker.getdents_buffer, worker.getdents_buffer.len);
        if (linux.E.init(rc) != .SUCCESS) {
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
        switch (linux.E.init(rc)) {
            .SUCCESS => {},
            .NOENT => continue, // Removed since getdents.
            else => {
                index.flag_set(row, Flag.stat_failed);
                continue;
            },
        }
        // Mount points report the mounted root; that filesystem is not ours.
        if (statx_mount_id_get(&stat) != index.root_mount_id) continue;

        totals.entry_count += 1;
        if (stat.mode & linux.S.IFMT == linux.S.IFDIR) {
            if (name.len > name_length_max) {
                index.flag_set(row, Flag.name_too_long);
                index.worker_drop_child(row);
                continue;
            }
            index.worker_add_child(row, name, &stat);
        } else if (stat.nlink > 1 and !index.hardlink_first(hardlink_key(&stat))) {
            // Another name of an inode already counted.
        } else {
            totals.size_bytes += stat.size;
            totals.size_blocks += stat.blocks;
        }
    }
    assert(offset == buffer.len);
}

/// Reserves, fills and queues a row for a subdirectory. The parent's pending
/// count is raised before the child is queued, so a child can never complete
/// and decrement it first.
fn worker_add_child(index: *Index, row: u32, name: []const u8, stat: *const linux.Statx) void {
    assert(name.len > 0);
    assert(name.len <= name_length_max);

    // The name is reserved before the row, so a row that is reserved is
    // always written and queued; a worker waiting on it is never stranded.
    // Checking before adding keeps both counters from growing without bound.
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
    // Only this worker writes the child list of `row`, so the head needs no
    // compare-and-swap; the store publishes the fully written child.
    index.next_sibling[child] = index.first_child[row];
    @atomicStore(u32, &index.first_child[row], child, .release);
}

/// Subtrees that do not fit the budget are left out, and the parent is marked
/// so totals can be shown as lower bounds.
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

/// Releases one pending reference on `row`. The release that reaches zero
/// marks the row complete and folds its totals into the parent, repeating up
/// the tree. Acquire-release ordering on `pending` makes each child's totals
/// visible to whichever thread completes the parent.
fn row_complete_one(index: *Index, row_first: u32) void {
    var row = row_first;
    var depth: u32 = 0;
    // The cascade visits a row at each depth from `row_first` up to the root.
    while (depth <= row_depth_max) : (depth += 1) {
        assert(row < index.state.len);
        const pending_before = @atomicRmw(u32, &index.pending[row], .Sub, 1, .acq_rel);
        assert(pending_before > 0);
        if (pending_before > 1) return;

        @atomicStore(u8, &index.state[row], @intFromEnum(State.complete), .release);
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
    unreachable; // Deeper than any path can be.
}

/// Opens the directory of `row` relative to the root descriptor. Returns null,
/// with the row flagged, when the path is too long or the open fails.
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

/// Writes the path of `row` into `buffer`, NUL terminated, either relative to
/// the scan root or absolute. Returns null when it does not fit. The path is
/// written back to front from parent links, so no stack of rows is needed.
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
    // The root path without trailing separators, so "/" contributes nothing.
    const prefix = if (base == .absolute) std.mem.trimRight(u8, index.root_path(), "/") else "";

    // Each component costs its name plus one separator. A relative path has
    // no leading separator; an absolute path puts one after the prefix.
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

/// Identifies an inode across the devices one mount can span (btrfs and
/// bcachefs subvolumes reuse inode numbers). Device and inode are mixed into
/// 64 bits; for a million hard-linked inodes the chance of any collision is
/// below one in ten million, and a collision undercounts one file.
fn hardlink_key(stat: *const linux.Statx) u64 {
    const device = (@as(u64, stat.dev_major) << 32) | stat.dev_minor;
    var key = stat.ino ^ (device *% 0x9E3779B97F4A7C15);
    key ^= key >> 31;
    key *%= 0xBF58476D1CE4E5B9;
    key ^= key >> 29;
    return key;
}

/// Returns true the first time a key is seen, so each hard-linked inode is
/// counted once. Lock free: slots go from zero to a key exactly once.
fn hardlink_first(index: *Index, inode: u64) bool {
    assert(std.math.isPowerOfTwo(index.hardlink_inodes.len));
    if (inode == 0) return true; // Zero marks an empty slot.

    const mask = index.hardlink_inodes.len - 1;
    var slot: usize = @intCast((inode *% 0x9E3779B97F4A7C15) >> 32 & mask);
    var probe: u32 = 0;
    while (probe < hardlink_probe_max) : (probe += 1) {
        const slot_pointer = &index.hardlink_inodes[slot];
        const previous = @cmpxchgStrong(u64, slot_pointer, 0, inode, .monotonic, .monotonic);
        if (previous == null) return true;
        if (previous.? == inode) return false;
        slot = (slot + 1) & mask;
    }
    index.hardlinks_overflowed.store(true, .monotonic);
    return true;
}

/// Resolution stays beneath the starting directory, never follows symlinks and
/// never crosses into another mount, all enforced by the kernel during lookup.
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
    return switch (linux.E.init(rc)) {
        .SUCCESS => @intCast(rc),
        .ACCES, .PERM => error.AccessDenied,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .XDEV => error.CrossesMount,
        .NOSYS => error.Openat2Unsupported,
        // ELOOP (a symlink swapped in mid-scan), EMFILE, ENOMEM, EIO, ESTALE:
        // all mean this directory cannot be read right now.
        else => error.OpenFailed,
    };
}

fn statx_mount_id_get(stat: *const linux.Statx) u64 {
    // `stx_mnt_id` follows `stx_dev_minor`; the Zig struct folds it into padding.
    return stat.__pad2[0];
}

fn name_is_dot(name: []const u8) bool {
    if (name.len == 1) return name[0] == '.';
    if (name.len == 2) return name[0] == '.' and name[1] == '.';
    return false;
}

comptime {
    assert(@offsetOf(linux.Statx, "__pad2") == 0x90);
}

const testing = std.testing;

const test_options: Options = .{
    .row_count_max = 1024,
    .name_bytes_max = 64 * 1024,
    .hardlink_slot_count = 1024,
    .worker_count = 4,
};

/// Builds a tree that exercises the walker: nested directories, an empty
/// directory, a directory larger than one getdents buffer, a symlink (never
/// followed) and a hard link (counted once).
fn test_tree_create(dir: std.fs.Dir) !void {
    try dir.makePath("a/b/c");
    try dir.makePath("empty");
    try dir.makePath("wide");
    try dir.writeFile(.{ .sub_path = "a/one", .data = "1" });
    try dir.writeFile(.{ .sub_path = "a/b/two", .data = "22" });
    try dir.writeFile(.{ .sub_path = "a/b/c/big", .data = "x" ** 20_000 });
    try dir.symLink("a/b/c/big", "link", .{});
    try std.posix.linkat(dir.fd, "a/b/c/big", dir.fd, "big-hardlink", 0);

    var wide = try dir.openDir("wide", .{});
    defer wide.close();
    var name_buffer: [64]u8 = undefined;
    for (0..3000) |file_index| {
        const name = try std.fmt.bufPrint(&name_buffer, "file-with-a-long-name-{d}", .{file_index});
        try wide.writeFile(.{ .sub_path = name, .data = "" });
    }
}

/// Independent reference: std's directory walker plus statx, with hard links
/// deduplicated through a hash set.
fn test_reference_totals(dir: std.fs.Dir) !Totals {
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(testing.allocator);

    var root_stat: linux.Statx = undefined;
    try testing.expect(linux.statx(dir.fd, "", linux.AT.EMPTY_PATH, statx_mask, &root_stat) == 0);
    var totals: Totals = .{ .size_blocks = root_stat.blocks };

    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    while (try walker.next()) |entry| {
        var stat: linux.Statx = undefined;
        const rc = linux.statx(entry.dir.fd, entry.basename, statx_flags, statx_mask, &stat);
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
    const root = try temp.dir.realpathAlloc(testing.allocator, ".");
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
    // Root, a, a/b, a/b/c, empty, wide.
    try testing.expectEqual(@as(u32, 6), index.row_count_used());
    try testing.expectEqual(reference.entry_count, index.entries_scanned.load(.acquire));
    try testing.expectEqual(@as(u32, 0), index.rows_dropped.load(.acquire));
    try testing.expectEqual(@as(u32, 0), index.error_count.load(.acquire));
    try testing.expect(!index.hardlinks_overflowed.load(.acquire));
}

test "scan rows form a tree whose totals add up" {
    var temp = testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try test_tree_create(temp.dir);
    const root = try temp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(root);

    var index: Index = undefined;
    try index.init(testing.allocator, test_options);
    defer index.deinit(testing.allocator);
    // Scanning twice checks that reset leaves no state behind.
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
    const root = try temp.dir.realpathAlloc(testing.allocator, ".");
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
    const root = try temp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(root);

    var index: Index = undefined;
    try index.init(testing.allocator, test_options);
    defer index.deinit(testing.allocator);
    try index.scan_start(root);
    index.scan_cancel();
    index.scan_wait();
    try testing.expect(index.root_fd == -1);

    // The same workers then run a full scan with nothing left over.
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
    const root = try temp.dir.realpathAlloc(testing.allocator, ".");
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
    // Too small for "a/b/c" plus its terminator.
    try testing.expectEqual(null, index.row_path(c, .relative, buffer[0..5]));
    try testing.expectEqualStrings("a/b/c", index.row_path(c, .relative, buffer[0..6]).?);
}

test "scan of a chain deeper than any openable path completes" {
    // 2049 one-byte components: the deepest openable directory is 2048 deep,
    // its child is recorded but cannot be opened, and completion must still
    // cascade from that row to the root.
    var temp = testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    var dir = try temp.dir.openDir(".", .{});
    var level: u32 = 0;
    while (level < depth_max + 1) : (level += 1) {
        try dir.makeDir("a");
        const next = try dir.openDir("a", .{});
        dir.close();
        dir = next;
    }
    dir.close();
    const root = try temp.dir.realpathAlloc(testing.allocator, ".");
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
