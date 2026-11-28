const std = @import("std");
const assert = std.debug.assert;
const rl = @import("raylib");
const fs_index = @import("fs-index");
const text = @import("text");
const ui = @import("ui");
const Index = fs_index.Index;
const Color = ui.Color;

const theme = struct {
    const background: Color = .hex(0xf4f4f5);
    const surface: Color = .hex(0xffffff);
    const border: Color = .hex(0xe4e4e7);
    const foreground: Color = .hex(0x18181b);
    const muted: Color = .hex(0x71717a);
    const accent: Color = .hex(0x2563eb);
    const danger: Color = .hex(0xdc2626);
    const hover: Color = .hex(0xf1f1f3);
    const font_title_px = 30;
    const font_body_px = 17;
    const font_small_px = 14;
    const radius_px = 8;
    const header_height_px = 52;
    const row_height_px = 40;
    const gap_px = 16;
};

const listing_entry_count_max = 1 << 16;
const directory_entry_count_max = 1 << 16;
const entry_count_max = directory_entry_count_max + listing_entry_count_max + 2;
const nav_depth_max = 4096;
const path_bytes_max = std.Io.Dir.max_path_bytes;
const list_overscan_rows = 4;

const EntryKind = enum { directory, file, rest };

const Entry = struct {
    name: []const u8,
    disk_usage_bytes: u64,
    row: u32,
    kind: EntryKind,

    fn greater(_: void, a: Entry, b: Entry) bool {
        if (a.disk_usage_bytes > b.disk_usage_bytes) return true;
        if (a.disk_usage_bytes < b.disk_usage_bytes) return false;
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

const Page = enum { select, viewer };

const Request = union(enum) {
    none,
    select,
    scan: []const u8,
    enter: u32,
    crumb: u32,
    up,
};

const App = struct {
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    page: Page,
    request: Request,
    scan_error: ?anyerror,
    index: Index,
    listing: fs_index.Listing,
    listing_row: u32,
    top_level_paths: fs_index.TopLevelPaths,
    path_buffer: [path_bytes_max]u8,
    nav: [nav_depth_max]u32,
    nav_depth: u32,
    entries: [entry_count_max]Entry,
    entry_sizes: [entry_count_max]u64,
    entry_names: [entry_count_max][]const u8,
    entry_count: u32,
    entries_total_bytes: u64,
    entries_scanned_previous: u64,
    scan_rate_per_s: f64,
    stats_shown: bool,
    entries_row: u32,
    entries_final: bool,
    rest_folders_name: [64]u8,
    rest_files_name: [64]u8,
};

var app: App = undefined;

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.page_allocator;
    app.io = init.io;
    app.environ_map = init.environ_map;
    app.page = .select;
    app.request = .select;
    app.scan_error = null;
    app.listing_row = Index.row_none;
    app.nav_depth = 0;
    app.entry_count = 0;
    app.entries_row = Index.row_none;
    app.entries_final = false;
    app.entries_scanned_previous = 0;
    app.scan_rate_per_s = 0;
    app.stats_shown = init.environ_map.get("CHONK_STATS") != null;

    rl.setConfigFlags(.{ .window_resizable = true, .msaa_4x_hint = true, .vsync_hint = true });
    rl.initWindow(1100, 760, "chonk");
    defer rl.closeWindow();
    rl.setTargetFPS(60);
    rl.setExitKey(.null);

    try text.init(gpa);
    defer text.deinit(gpa);
    try ui.init(gpa, .{
        .box_count_max = 4096,
        .text_bytes_max = 64 * 1024,
        .measure_text = text.measure,
    });
    defer ui.deinit(gpa);
    const cpu_count: u32 = @intCast(try std.Thread.getCpuCount());
    try app.index.init(gpa, .{
        .row_count_max = 1 << 22,
        .name_bytes_max = 1 << 27,
        .hardlink_slot_count = 1 << 20,
        .worker_count = std.math.clamp(cpu_count, 16, 32),
    });
    defer app.index.deinit(gpa);
    try app.listing.init(gpa, .{
        .entry_count_max = listing_entry_count_max,
        .name_bytes_max = 1 << 22,
    });
    defer app.listing.deinit(gpa);

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1) app.request = .{ .scan = args[1] };

    while (!rl.windowShouldClose()) frame();
    if (app.page == .viewer) scan_stop();
}

fn frame() void {
    request_apply();
    ui.input.events_poll();
    const width: u16 = @intCast(std.math.clamp(rl.getScreenWidth(), 1, std.math.maxInt(u16)));
    const height: u16 = @intCast(std.math.clamp(rl.getScreenHeight(), 1, std.math.maxInt(u16)));
    _ = ui.begin_build(width, height, rl.getFrameTime());
    switch (app.page) {
        .select => select_build(),
        .viewer => viewer_build(),
    }
    ui.end_build();

    rl.beginDrawing();
    defer rl.endDrawing();
    rl.clearBackground(ui.treemap.rl_color(theme.background));
    ui.draw(ui.root_box().?);
}

fn request_apply() void {
    const request = app.request;
    app.request = .none;
    switch (request) {
        .none => {},
        .select => page_select_enter(),
        .scan => |path| scan_begin(path),
        .enter => |row| {
            assert(app.page == .viewer);
            if (app.nav_depth == nav_depth_max) return;
            app.nav[app.nav_depth] = row;
            app.nav_depth += 1;
        },
        .crumb => |depth| {
            assert(app.page == .viewer);
            assert(depth < app.nav_depth);
            app.nav_depth = depth + 1;
        },
        .up => {
            assert(app.page == .viewer);
            if (app.nav_depth > 1) app.nav_depth -= 1 else page_select_enter();
        },
    }
}

fn scan_stop() void {
    assert(app.page == .viewer);
    app.index.scan_cancel();
    app.index.scan_wait();
    app.listing_row = Index.row_none;
    app.entries_row = Index.row_none;
}

fn page_select_enter() void {
    if (app.page == .viewer) scan_stop();
    app.page = .select;
    app.top_level_paths.read(app.io, app.environ_map);
}

fn scan_begin(path: []const u8) void {
    if (app.page == .viewer) scan_stop();
    if (path.len == 0 or path.len >= path_bytes_max) {
        app.scan_error = error.NameTooLong;
        page_select_enter();
        return;
    }
    @memcpy(app.path_buffer[0..path.len], path);
    app.index.scan_start(app.path_buffer[0..path.len]) catch |err| {
        app.scan_error = err;
        page_select_enter();
        return;
    };
    app.scan_error = null;
    app.page = .viewer;
    app.nav[0] = 0;
    app.nav_depth = 1;
    app.entries_scanned_previous = 0;
    app.scan_rate_per_s = 0;
}

fn select_build() void {
    ui.set_next_size(.fill, .fill);
    ui.set_next(.child_align_x, .center);
    ui.set_next(.child_gap_px, 8);
    ui.set_next_padding(theme.gap_px, 64);
    const page = ui.push_parent_box("select", .{ .view_scroll = true, .clip = true });
    defer ui.pop_parent();
    _ = ui.box_signal(page);

    ui.set_next(.font_size_px, theme.font_title_px);
    _ = ui.label("chonk");
    ui.set_next(.fg_color, theme.muted);
    _ = ui.label("Choose a folder or drive to scan");
    if (app.scan_error) |err| {
        ui.set_next(.fg_color, theme.danger);
        _ = ui.label(ui.print("Could not scan: {t}", .{err}));
    }
    ui.spacer(.pixels(16, 1));

    ui.set_next_size(.fraction(0.5, 1), .fit);
    ui.set_next(.min_width, 420);
    ui.set_next(.child_gap_px, 8);
    _ = ui.push_parent_box("paths", .{});
    defer ui.pop_parent();
    for (app.top_level_paths.slice(), 0..) |path, path_index| {
        if (select_path_build(path, @intCast(path_index))) app.request = .{ .scan = path.path };
    }
}

fn select_path_build(path: fs_index.TopLevelPath, path_index: u32) bool {
    ui.set_next_size(.fraction(1, 1), .fit);
    ui.set_next_padding(theme.gap_px, 12);
    ui.set_next(.child_gap_px, 2);
    ui.set_next(.bg_color, theme.surface);
    ui.set_next(.hot_bg_color, theme.hover);
    ui.set_next(.border_color, theme.border);
    ui.set_next(.border_width_px, 1);
    ui.set_next(.corner_radius_px, theme.radius_px);
    const flags = ui.BoxFlags.merge(ui.BoxFlags.border_all, .{
        .clickable = true,
        .draw_background = true,
        .draw_hot_effects = true,
    });
    const card = ui.push_parent_box(ui.print("##path{d}", .{path_index}), flags);
    defer ui.pop_parent();
    _ = ui.label(path.path);
    if (path.device.len > 0) {
        ui.set_next(.font_size_px, theme.font_small_px);
        ui.set_next(.fg_color, theme.muted);
        _ = ui.label(path.device);
    }
    return ui.box_signal(card).clicked();
}

fn viewer_build() void {
    assert(app.nav_depth >= 1);
    const row = app.nav[app.nav_depth - 1];
    entries_collect(row);
    for (ui.interaction.events()) |*event| {
        if (event.consumed or event.kind != .key_press or event.key != .backspace) continue;
        event.consumed = true;
        app.request = .up;
    }

    ui.set_next_size(.fill, .fill);
    _ = ui.push_parent_box("viewer", .{});
    defer ui.pop_parent();
    header_build(row);

    const root = ui.root_box().?;
    const wide = root.rect.w >= root.rect.h;
    ui.set_next_size(.fill, .fill);
    ui.set_next(.child_layout_axis, if (wide) .x else .y);
    ui.set_next_padding(theme.gap_px, theme.gap_px);
    ui.set_next(.child_gap_px, theme.gap_px);
    _ = ui.push_parent_box("body", .{});
    defer ui.pop_parent();
    const panel_size: [2]ui.Size = if (wide) .{
        .fraction(0.5, 0),
        .fill,
    } else .{ .fill, .fraction(0.5, 0) };
    list_build(row, panel_size);
    treemap_build(panel_size);
}

fn panel_style_next(size: [2]ui.Size) void {
    ui.set_next_size(size[0], size[1]);
    ui.set_next(.bg_color, theme.surface);
    ui.set_next(.border_color, theme.border);
    ui.set_next(.border_width_px, 1);
    ui.set_next(.corner_radius_px, theme.radius_px);
}

const panel_flags = ui.BoxFlags.merge(ui.BoxFlags.border_all, .{
    .draw_background = true,
    .clip = true,
});

fn header_build(row: u32) void {
    ui.set_next_size(.fill, .pixels(theme.header_height_px, 1));
    ui.set_next(.child_layout_axis, .x);
    ui.set_next(.child_align_y, .center);
    ui.set_next_padding(12, 0);
    ui.set_next(.child_gap_px, 2);
    ui.set_next(.bg_color, theme.surface);
    ui.set_next(.border_color, theme.border);
    ui.set_next(.border_width_px, 1);
    _ = ui.push_parent_box("header", .{
        .draw_background = true,
        .draw_border = true,
        .draw_side_bottom = true,
        .clip = true,
    });
    defer ui.pop_parent();

    ui.set_next(.font_size_px, 22);
    ui.set_next(.text_align, .center);
    if (button_build("‹##back", .pixels(32, 1))) app.request = .up;
    ui.spacer(.pixels(8, 1));
    ui.set_next_size(.fill, .fraction(1, 1));
    ui.set_next(.child_layout_axis, .x);
    ui.set_next(.child_align_y, .center);
    ui.set_next(.child_gap_px, 2);
    _ = ui.push_parent_box("crumbs", .{ .clip = true, .allow_overflow_x = true });
    breadcrumbs_build();
    ui.pop_parent();
    ui.spacer(.pixels(12, 1));
    ui.set_next(.fg_color, theme.muted);
    ui.set_next(.font_size_px, theme.font_small_px);
    _ = ui.label(status_text(row));
}

fn button_build(string: []const u8, width: ui.Size) bool {
    ui.set_next_size(width, .pixels(32, 1));
    ui.set_next_padding(8, 0);
    ui.set_next(.hot_bg_color, theme.hover);
    ui.set_next(.corner_radius_px, 6);
    const button = ui.build_box(string, .{
        .clickable = true,
        .draw_text = true,
        .draw_background = true,
        .draw_hot_effects = true,
    });
    return ui.box_signal(button).clicked();
}

fn breadcrumbs_build() void {
    assert(app.nav_depth >= 1);
    var depth: u32 = 0;
    while (depth < app.nav_depth) : (depth += 1) {
        const crumb_row = app.nav[depth];
        const is_current = depth + 1 == app.nav_depth;
        if (depth > 0) {
            ui.set_next(.fg_color, theme.muted);
            _ = ui.label("›");
        }
        ui.set_next(.fg_color, if (is_current) theme.foreground else theme.muted);
        ui.set_next_size(.text(1), .pixels(32, 1));
        ui.set_next_padding(6, 0);
        ui.set_next(.hot_bg_color, if (is_current) Color.transparent else theme.hover);
        ui.set_next(.corner_radius_px, 6);
        const crumb = ui.build_box_display(
            ui.print("crumb{d}", .{depth}),
            app.index.row_name(crumb_row),
            .{
                .clickable = !is_current,
                .draw_text = true,
                .draw_background = true,
                .draw_hot_effects = true,
            },
        );
        if (!is_current and ui.box_signal(crumb).clicked()) app.request = .{ .crumb = depth };
    }
}

fn status_text(row: u32) []const u8 {
    const scanned = app.index.entries_scanned.load(.monotonic);
    const dt = rl.getFrameTime();
    if (dt > 0) {
        const rate = @as(f64, @floatFromInt(scanned -| app.entries_scanned_previous)) / dt;
        app.scan_rate_per_s = app.scan_rate_per_s * 0.9 + rate * 0.1;
    }
    app.entries_scanned_previous = scanned;
    const size = size_text(app.index.size_blocks[row] * fs_index.stat_block_bytes);
    const stats_suffix = if (app.stats_shown) ui.print(" · {d} fps", .{rl.getFPS()}) else "";
    if (app.index.row_state(0) != .complete) {
        return ui.print("Scanning · {s} items · {s}/s{s}", .{
            count_text(scanned), count_text(@intFromFloat(app.scan_rate_per_s)), stats_suffix,
        });
    }
    return ui.print("{s} · {s} items{s}", .{ size, count_text(scanned), stats_suffix });
}

fn list_build(row: u32, size: [2]ui.Size) void {
    panel_style_next(size);
    const list_flags = ui.BoxFlags.merge(panel_flags, .{ .view_scroll = true });
    const list = ui.push_parent_box(ui.print("##list{d}", .{row}), list_flags);
    defer ui.pop_parent();
    _ = ui.box_signal(list);

    if (app.listing.status == .open_failed or app.listing.status == .read_failed) {
        ui.set_next(.fg_color, theme.danger);
        ui.set_next_padding(14, 12);
        _ = ui.label("Some of this folder could not be read");
    }
    const row_height: f32 = theme.row_height_px;
    const first_visible: u32 = @intFromFloat(@max(list.view_offset[1], 0) / row_height);
    const visible_count: u32 = @intFromFloat(
        @ceil(@as(f32, @floatFromInt(@max(list.rect.h, 0))) / row_height),
    );
    const start = @min(first_visible -| list_overscan_rows, app.entry_count);
    const end = @min(first_visible + visible_count + list_overscan_rows, app.entry_count);
    assert(start <= end);

    if (start > 0) ui.spacer(.pixels(@as(f32, @floatFromInt(start)) * row_height, 1));
    for (app.entries[start..end], start..) |entry, entry_index| {
        if (entry_row_build(entry, entry_index + 1 == app.entry_count)) app.request = .{
            .enter = entry.row,
        };
    }
    if (end < app.entry_count) ui.spacer(
        .pixels(@as(f32, @floatFromInt(app.entry_count - end)) * row_height, 1),
    );
}

fn entry_row_build(entry: Entry, is_last: bool) bool {
    const is_directory = entry.kind == .directory;
    ui.set_next_size(.fraction(1, 1), .pixels(theme.row_height_px, 1));
    ui.set_next(.child_layout_axis, .x);
    ui.set_next(.child_align_y, .center);
    ui.set_next_padding(14, 0);
    ui.set_next(.child_gap_px, 12);
    ui.set_next(.hot_bg_color, theme.hover);
    ui.set_next(.border_color, theme.border);
    ui.set_next(.border_width_px, 1);
    const key = if (entry.kind == .rest) "##rest" else ui.print("##{s}", .{entry.name});
    const row_box = ui.push_parent_box(key, .{
        .clickable = is_directory,
        .draw_background = is_directory,
        .draw_hot_effects = is_directory,
        .draw_border = !is_last,
        .draw_side_bottom = !is_last,
    });
    defer ui.pop_parent();

    ui.set_next(.fg_color, if (entry.kind == .rest) theme.muted else theme.foreground);
    ui.set_next_size(.fill, .fraction(1, 1));
    _ = ui.label(entry.name);
    ui.set_next(.fg_color, theme.muted);
    ui.set_next(.font_size_px, theme.font_small_px);
    ui.set_next(.text_align, .end);
    ui.set_next_size(.pixels(44, 1), .fraction(1, 1));
    _ = ui.label(share_text(entry.disk_usage_bytes));
    ui.set_next(.text_align, .end);
    ui.set_next_size(.pixels(76, 1), .fraction(1, 1));
    _ = ui.label(size_text(entry.disk_usage_bytes));
    ui.set_next(.fg_color, if (is_directory) theme.accent else Color.transparent);
    ui.set_next_size(.pixels(10, 1), .fraction(1, 1));
    _ = ui.label("›");
    return ui.box_signal(row_box).clicked();
}

fn treemap_build(size: [2]ui.Size) void {
    panel_style_next(size);
    ui.set_next_padding(6, 6);
    _ = ui.push_parent_box("treemap-panel", panel_flags);
    defer ui.pop_parent();
    ui.set_next_size(.fill, .fill);
    const map = ui.build_box("treemap", .{ .draw_treemap = true });
    map.treemap_sizes = app.entry_sizes[0..app.entry_count];
    map.treemap_names = app.entry_names[0..app.entry_count];
}

fn entries_collect(row: u32) void {
    const scan_complete = app.index.row_state(0) == .complete;
    if (app.entries_row == row and app.entries_final and app.listing_row == row) return;
    app.entries_row = row;
    app.entries_final = scan_complete;
    if (app.listing_row != row) {
        var path_buffer: [path_bytes_max]u8 = undefined;
        if (app.index.row_path(row, .absolute, &path_buffer)) |path| {
            app.listing.read(path.ptr);
        } else {
            app.listing.status = .open_failed;
            app.listing.entry_count = 0;
            app.listing.rest = .{};
        }
        app.listing_row = row;
    }
    app.entry_count = 0;
    entries_collect_directories(row);
    entries_collect_files();
    const entries = app.entries[0..app.entry_count];
    std.sort.pdq(Entry, entries, {}, Entry.greater);
    app.entries_total_bytes = 0;
    const sizes = app.entry_sizes[0..app.entry_count];
    const names = app.entry_names[0..app.entry_count];
    for (entries, sizes, names) |entry, *size, *name| {
        size.* = entry.disk_usage_bytes;
        name.* = entry.name;
        app.entries_total_bytes += entry.disk_usage_bytes;
    }
}

fn entry_add(entry: Entry) void {
    assert(app.entry_count < entry_count_max);
    app.entries[app.entry_count] = entry;
    app.entry_count += 1;
}

fn entries_collect_directories(row: u32) void {
    var rest_count: u64 = 0;
    var rest_bytes: u64 = 0;
    var directory_count: u32 = 0;
    var child = app.index.row_first_child(row);
    while (child != Index.row_none) : (child = app.index.next_sibling[child]) {
        const bytes = @atomicLoad(
            u64,
            &app.index.size_blocks[child],
            .monotonic,
        ) * fs_index.stat_block_bytes;
        if (directory_count == directory_entry_count_max) {
            rest_count += 1;
            rest_bytes += bytes;
            continue;
        }
        entry_add(.{
            .name = app.index.row_name(child),
            .disk_usage_bytes = bytes,
            .row = child,
            .kind = .directory,
        });
        directory_count += 1;
    }
    if (rest_count > 0) {
        const name = std.fmt.bufPrint(&app.rest_folders_name, "{d} more folders", .{
            rest_count,
        }) catch "more folders";
        entry_add(.{
            .name = name,
            .disk_usage_bytes = rest_bytes,
            .row = Index.row_none,
            .kind = .rest,
        });
    }
}

fn entries_collect_files() void {
    const listing = &app.listing;
    for (listing.entries[0..listing.entry_count]) |*file| {
        const bytes = file.size_blocks * fs_index.stat_block_bytes;
        entry_add(.{
            .name = listing.entry_name(file),
            .disk_usage_bytes = bytes,
            .row = Index.row_none,
            .kind = .file,
        });
    }
    if (listing.rest.count > 0) {
        const name = std.fmt.bufPrint(&app.rest_files_name, "{d} more files", .{
            listing.rest.count,
        }) catch "more files";
        const bytes = listing.rest.size_blocks * fs_index.stat_block_bytes;
        entry_add(.{
            .name = name,
            .disk_usage_bytes = bytes,
            .row = Index.row_none,
            .kind = .rest,
        });
    }
}

fn share_text(bytes: u64) []const u8 {
    if (app.entries_total_bytes == 0) return "";
    if (bytes == 0) return "0%";
    const share = @as(f64, @floatFromInt(bytes)) * 100 / @as(
        f64,
        @floatFromInt(app.entries_total_bytes),
    );
    if (share < 0.1) return "<0.1%";
    return ui.print("{d:.1}%", .{share});
}

fn size_text(bytes: u64) []const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB", "PB", "EB" };
    var size: f64 = @floatFromInt(bytes);
    var unit_index: u32 = 0;
    while (size >= 1000 and unit_index + 1 < units.len) : (unit_index += 1) size /= 1000;
    if (unit_index == 0) return ui.print("{d} B", .{bytes});
    return ui.print("{d:.1} {s}", .{ size, units[unit_index] });
}

fn count_text(count: u64) []const u8 {
    const value: f64 = @floatFromInt(count);
    if (count >= 1_000_000) return ui.print("{d:.1}M", .{value / 1_000_000});
    if (count >= 10_000) return ui.print("{d:.0}k", .{value / 1_000});
    return ui.print("{d}", .{count});
}

test "size and count text use short units" {
    try ui.test_init();
    defer ui.test_deinit();
    _ = ui.begin_build(100, 100, 1.0 / 60.0);
    try std.testing.expectEqualStrings("999 B", size_text(999));
    try std.testing.expectEqualStrings("14.0 GB", size_text(14_001_224_483));
    try std.testing.expectEqualStrings("282k", count_text(282_190));
    try std.testing.expectEqualStrings("3.9M", count_text(3_850_000));
    ui.end_build();
}
