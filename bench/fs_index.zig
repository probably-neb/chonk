const std = @import("std");
const Index = @import("fs-index").Index;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.MissingPath;
    const runs: u32 = if (args.len > 2) try std.fmt.parseInt(u32, args[2], 10) else 5;
    const cpu_count: u32 = @intCast(try std.Thread.getCpuCount());
    const workers: u32 = if (args.len > 3)
        try std.fmt.parseInt(u32, args[3], 10)
    else
        std.math.clamp(cpu_count, 16, 32);
    const cold = init.environ_map.get("COLD") != null;

    var index: Index = undefined;
    try index.init(std.heap.page_allocator, .{
        .row_count_max = 1 << 22,
        .name_bytes_max = 1 << 27,
        .hardlink_slot_count = 1 << 20,
        .worker_count = workers,
    });
    defer index.deinit(std.heap.page_allocator);

    std.debug.print("path={s} workers={d} cold={}\n", .{ args[1], workers, cold });
    var run: u32 = 0;
    while (run < runs) : (run += 1) {
        if (cold) try caches_drop(io);
        const start = std.Io.Timestamp.now(io, .awake);
        try index.scan_start(args[1]);
        index.scan_wait();
        const elapsed_ns = start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
        const format = "run={d} ms={d:.1} rows={d} entries={d} blocks={d} bytes={d} " ++
            "errors={d} dropped={d}\n";
        std.debug.print(format, .{
            run,
            @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_ms,
            index.row_count_used(),
            index.entry_count[0],
            index.size_blocks[0],
            index.size_bytes[0],
            index.error_count.load(.acquire),
            index.rows_dropped.load(.acquire),
        });
    }
}

fn caches_drop(io: std.Io) !void {
    const command = "sync; echo 3 > /proc/sys/vm/drop_caches";
    var child = try std.process.spawn(io, .{ .argv = &.{ "sudo", "-n", "sh", "-c", command } });
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.CachesDropFailed;
}
