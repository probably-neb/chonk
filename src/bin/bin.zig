const std = @import("std");
const assert = std.debug.assert;
const rl = @import("raylib");
const fs_index = @import("fs-index");
const text = @import("text");
const ui = @import("ui");
const Index = fs_index.Index;
const Color = ui.Color;

const theme = struct {
    const background: Color = .hex(0x17131f);
    const surface: Color = .hex(0x221c2e);
    const surface_hover: Color = .hex(0x30283f);
    const border: Color = .hex(0x342b47);
    const foreground: Color = .hex(0xfff6e9);
    const muted: Color = .hex(0x9d92b3);
    const accent: Color = .hex(0xff7a59);
    const danger: Color = .hex(0xff5d73);
    const tooltip: Color = .hex(0x2c2439);
    const palette = [_]Color{
        .hex(0xff7a59), .hex(0xffc93c), .hex(0x6ee7b7), .hex(0x60a5fa), .hex(0xa78bfa),
        .hex(0xf472b6), .hex(0xa3e635), .hex(0xfb923c), .hex(0x2dd4bf), .hex(0xc4b5fd),
    };
    const rest: Color = .hex(0x4a4163);
    const file_dim = 0.45;
    const font_body_px = 15;
    const font_small_px = 13;
    const font_crumb_px = 17;
    const radius_px = 12;
    const header_height_px = 60;
    const row_height_px = 40;
    const gap_px = 14;
    const sidebar_share = 0.27;
    const sidebar_min_px = 260;
    const sidebar_max_px = 400;

    fn color_for(rank: usize, kind: EntryKind) Color {
        if (kind == .rest) return rest;
        const hue = palette[rank % palette.len];
        return if (kind == .file) Color.lerp(hue, background, file_dim) else hue;
    }
};

const listing_entry_count_max = 1 << 16;
const directory_entry_count_max = 1 << 16;
const entry_count_max = directory_entry_count_max + listing_entry_count_max + 2;
const nav_depth_max = 4096;
const path_bytes_max = std.Io.Dir.max_path_bytes;
const list_overscan_rows = 4;
const nested_entry_count_max = 64;
const nested_children_per_entry_max = 1024;
const nested_child_count_max = nested_entry_count_max * nested_children_per_entry_max / 4;

const Child = struct {
    size: u64,
    name: []const u8,

    fn greater(_: void, a: Child, b: Child) bool {
        return a.size > b.size;
    }
};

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
    entry_colors: [entry_count_max]Color,
    entry_children: [entry_count_max]ui.treemap.Range,
    child_sizes: [nested_child_count_max]u64,
    child_names: [nested_child_count_max][]const u8,
    child_scratch: [nested_children_per_entry_max]Child,
    hover_entry: ?u32,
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
    app.hover_entry = null;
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
    ui.set_next(.child_gap_px, 10);
    ui.set_next_padding(theme.gap_px, 72);
    const page = ui.push_parent_box("select", .{ .view_scroll = true, .clip = true });
    defer ui.pop_parent();
    _ = ui.box_signal(page);

    ui.set_next(.font_face, .display);
    ui.set_next(.font_size_px, 96);
    ui.set_next(.fg_color, theme.accent);
    _ = ui.label("chonk");
    ui.set_next(.font_size_px, 19);
    ui.set_next(.fg_color, theme.muted);
    _ = ui.label("what's eating your disk?");
    if (app.scan_error) |err| {
        ui.set_next(.fg_color, theme.danger);
        _ = ui.label(ui.print("couldn't scan that: {t}", .{err}));
    }
    ui.spacer(.pixels(28, 1));

    ui.set_next_size(.fraction(0.5, 1), .fit);
    ui.set_next(.min_width, 440);
    ui.set_next(.child_gap_px, 12);
    _ = ui.push_parent_box("paths", .{});
    defer ui.pop_parent();
    for (app.top_level_paths.slice(), 0..) |path, path_index| {
        if (select_path_build(path, @intCast(path_index))) app.request = .{ .scan = path.path };
    }
}

fn select_path_build(path: fs_index.TopLevelPath, path_index: u32) bool {
    ui.set_next_size(.fraction(1, 1), .pixels(76, 1));
    ui.set_next(.child_layout_axis, .x);
    ui.set_next(.child_align_y, .center);
    ui.set_next_padding(22, 0);
    ui.set_next(.child_gap_px, 16);
    ui.set_next(.bg_color, theme.surface);
    ui.set_next(.hot_bg_color, theme.surface_hover);
    ui.set_next(.corner_radius_px, 18);
    const card = ui.push_parent_box(ui.print("##path{d}", .{path_index}), .{
        .clickable = true,
        .draw_background = true,
        .draw_hot_effects = true,
    });
    defer ui.pop_parent();
    swatch_build(theme.color_for(path_index, .directory), 18);

    ui.set_next_size(.fill, .fit);
    ui.set_next(.child_gap_px, 2);
    _ = ui.push_parent_box("", .{});
    ui.set_next(.font_face, .display);
    ui.set_next(.font_size_px, 22);
    ui.set_next(.fg_color, theme.foreground);
    _ = ui.label(path.path);
    if (path.device.len > 0) {
        ui.set_next(.font_size_px, theme.font_small_px);
        ui.set_next(.fg_color, theme.muted);
        _ = ui.label(path.device);
    }
    ui.pop_parent();

    const signal = ui.box_signal(card);
    ui.set_next(.font_face, .display);
    ui.set_next(.fg_color, ui.Color.lerp(theme.muted, theme.accent, card.hot_t));
    _ = ui.label("scan ›");
    return signal.clicked();
}

fn swatch_build(color: Color, side_px: f32) void {
    ui.set_next_size(.pixels(side_px, 1), .pixels(side_px, 1));
    ui.set_next(.bg_color, color);
    ui.set_next(.corner_radius_px, side_px / 2);
    _ = ui.build_box("", .{ .draw_background = true });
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
    const viewer = ui.push_parent_box("viewer", .{});
    defer ui.pop_parent();
    header_build(row);

    ui.set_next_size(.fill, .fill);
    ui.set_next(.child_layout_axis, .x);
    ui.set_next_padding(theme.gap_px, 0);
    ui.set_next(.child_gap_px, theme.gap_px);
    _ = ui.push_parent_box("body", .{});
    const hover_previous = app.hover_entry;
    app.hover_entry = null;
    const map = treemap_build();
    sidebar_build(row, viewer.rect.w, hover_previous);
    map.treemap_highlight = app.hover_entry;
    ui.pop_parent();
    ui.spacer(.pixels(theme.gap_px, 1));
    tooltip_build(map);
}

fn header_build(row: u32) void {
    ui.set_next_size(.fill, .pixels(theme.header_height_px, 1));
    ui.set_next(.child_layout_axis, .x);
    ui.set_next(.child_align_y, .center);
    ui.set_next_padding(theme.gap_px + 4, 0);
    ui.set_next(.child_gap_px, 4);
    _ = ui.push_parent_box("header", .{ .clip = true });
    defer ui.pop_parent();

    ui.set_next(.font_face, .display);
    ui.set_next(.font_size_px, 30);
    ui.set_next(.fg_color, theme.accent);
    _ = ui.label("chonk");
    ui.spacer(.pixels(14, 1));
    if (back_button_build()) app.request = .up;
    ui.spacer(.pixels(6, 1));
    ui.set_next_size(.fill, .fraction(1, 1));
    ui.set_next(.child_layout_axis, .x);
    ui.set_next(.child_align_y, .center);
    ui.set_next(.child_gap_px, 2);
    _ = ui.push_parent_box("crumbs", .{ .clip = true, .allow_overflow_x = true });
    breadcrumbs_build();
    ui.pop_parent();
    ui.spacer(.pixels(12, 1));
    status_build(row);
}

fn back_button_build() bool {
    ui.set_next_size(.pixels(36, 1), .pixels(36, 1));
    ui.set_next(.font_face, .display);
    ui.set_next(.font_size_px, 22);
    ui.set_next(.text_align, .center);
    ui.set_next(.fg_color, theme.foreground);
    ui.set_next(.bg_color, theme.surface);
    ui.set_next(.hot_bg_color, theme.surface_hover);
    ui.set_next(.corner_radius_px, 18);
    const button = ui.build_box("‹##back", .{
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
            ui.set_next(.font_face, .display);
            ui.set_next(.font_size_px, theme.font_crumb_px);
            ui.set_next(.fg_color, theme.muted);
            _ = ui.label("›");
        }
        ui.set_next(.font_face, .display);
        ui.set_next(.font_size_px, theme.font_crumb_px);
        ui.set_next(.fg_color, if (is_current) theme.foreground else theme.muted);
        ui.set_next_size(.text(1), .pixels(34, 1));
        ui.set_next_padding(8, 0);
        ui.set_next(.hot_bg_color, theme.surface_hover);
        ui.set_next(.corner_radius_px, 10);
        const crumb = ui.build_box_display(
            ui.print("crumb{d}", .{depth}),
            app.index.row_name(crumb_row),
            .{
                .clickable = !is_current,
                .draw_text = true,
                .draw_background = !is_current,
                .draw_hot_effects = !is_current,
            },
        );
        if (!is_current and ui.box_signal(crumb).clicked()) app.request = .{ .crumb = depth };
    }
}

fn status_build(row: u32) void {
    const scanning = app.index.row_state(0) != .complete;
    ui.set_next_size(.fit, .pixels(32, 1));
    ui.set_next(.child_layout_axis, .x);
    ui.set_next(.child_align_y, .center);
    ui.set_next_padding(14, 0);
    ui.set_next(.child_gap_px, 8);
    ui.set_next(.bg_color, theme.surface);
    ui.set_next(.corner_radius_px, 16);
    _ = ui.push_parent_box("status", .{ .draw_background = true });
    defer ui.pop_parent();
    if (scanning) {
        const pulse = (@sin(@as(f32, @floatCast(rl.getTime())) * 6) + 1) / 2;
        swatch_build(Color.lerp(theme.accent, theme.palette[1], pulse), 8);
    }
    ui.set_next(.fg_color, theme.muted);
    ui.set_next(.font_size_px, theme.font_small_px);
    _ = ui.label(status_text(row, scanning));
}

fn status_text(row: u32, scanning: bool) []const u8 {
    const scanned = app.index.entries_scanned.load(.monotonic);
    const dt = rl.getFrameTime();
    if (dt > 0) {
        const rate = @as(f64, @floatFromInt(scanned -| app.entries_scanned_previous)) / dt;
        app.scan_rate_per_s = app.scan_rate_per_s * 0.9 + rate * 0.1;
    }
    app.entries_scanned_previous = scanned;
    const stats_suffix = if (app.stats_shown) ui.print(" · {d} fps", .{rl.getFPS()}) else "";
    if (scanning) {
        return ui.print("scanning · {s} items · {s}/s{s}", .{
            count_text(scanned), count_text(@intFromFloat(app.scan_rate_per_s)), stats_suffix,
        });
    }
    const size = size_text(app.index.size_blocks[row] * fs_index.stat_block_bytes);
    return ui.print("{s} · {s} items{s}", .{ size, count_text(scanned), stats_suffix });
}

fn treemap_build() *ui.Box {
    ui.set_next_size(.fill, .fill);
    const map = ui.build_box("treemap", .{ .draw_treemap = true, .clickable = true });
    map.treemap_sizes = app.entry_sizes[0..app.entry_count];
    map.treemap_names = app.entry_names[0..app.entry_count];
    map.treemap_colors = app.entry_colors[0..app.entry_count];
    map.treemap_children = app.entry_children[0..app.entry_count];
    map.treemap_child_sizes = &app.child_sizes;
    map.treemap_child_names = &app.child_names;
    const signal = ui.box_signal(map);
    if (!signal.hovering()) return map;
    const item = ui.treemap.item_at(signal.mouse_position) orelse return map;
    if (item >= app.entry_count) return map;
    app.hover_entry = item;
    const entry = app.entries[item];
    if (signal.clicked() and entry.kind == .directory) app.request = .{ .enter = entry.row };
    return map;
}

fn sidebar_build(row: u32, viewer_width: i32, hover_previous: ?u32) void {
    const width = std.math.clamp(
        @as(f32, @floatFromInt(viewer_width)) * theme.sidebar_share,
        theme.sidebar_min_px,
        theme.sidebar_max_px,
    );
    ui.set_next_size(.pixels(width, 1), .fill);
    ui.set_next(.bg_color, theme.surface);
    ui.set_next(.corner_radius_px, theme.radius_px * 1.5);
    ui.set_next_padding(8, 8);
    _ = ui.push_parent_box("sidebar", .{ .draw_background = true, .clip = true });
    defer ui.pop_parent();

    ui.set_next_size(.fill, .fit);
    ui.set_next_padding(10, 10);
    _ = ui.push_parent_box("summary", .{});
    ui.set_next(.font_face, .display);
    ui.set_next(.font_size_px, 34);
    ui.set_next(.fg_color, theme.foreground);
    _ = ui.label(size_text(app.entries_total_bytes));
    ui.set_next(.font_size_px, theme.font_small_px);
    ui.set_next(.fg_color, theme.muted);
    const noun = if (app.entry_count == 1) "thing" else "things";
    _ = ui.label(ui.print("{d} {s} in {s}", .{
        app.entry_count, noun, app.index.row_name(row),
    }));
    ui.pop_parent();
    list_build(row, hover_previous);
}

fn list_build(row: u32, hover_previous: ?u32) void {
    ui.set_next_size(.fill, .fill);
    const list = ui.push_parent_box(ui.print("##list{d}", .{row}), .{
        .view_scroll = true,
        .clip = true,
    });
    defer ui.pop_parent();
    _ = ui.box_signal(list);

    if (app.listing.status == .open_failed or app.listing.status == .read_failed) {
        ui.set_next(.fg_color, theme.danger);
        ui.set_next_padding(10, 8);
        _ = ui.label("some of this folder couldn't be read");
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
        const index: u32 = @intCast(entry_index);
        const signal = entry_row_build(entry, index, hover_previous == index);
        if (signal.hovering()) app.hover_entry = index;
        if (signal.clicked()) app.request = .{ .enter = entry.row };
    }
    if (end < app.entry_count) ui.spacer(
        .pixels(@as(f32, @floatFromInt(app.entry_count - end)) * row_height, 1),
    );
}

fn entry_row_build(entry: Entry, index: u32, linked: bool) ui.Signal {
    const is_directory = entry.kind == .directory;
    const color = app.entry_colors[index];
    ui.set_next_size(.fraction(1, 1), .pixels(theme.row_height_px, 1));
    ui.set_next_padding(10, 0);
    ui.set_next(.child_align_y, .center);
    ui.set_next(.child_gap_px, 5);
    ui.set_next(.bg_color, if (linked) theme.surface_hover else Color.transparent);
    ui.set_next(.hot_bg_color, theme.surface_hover);
    ui.set_next(.corner_radius_px, 10);
    const key = if (entry.kind == .rest) "##rest" else ui.print("##{s}", .{entry.name});
    const row_box = ui.push_parent_box(key, .{
        .clickable = true,
        .draw_background = true,
        .draw_hot_effects = true,
    });
    defer ui.pop_parent();

    ui.set_next_size(.fraction(1, 1), .fit);
    ui.set_next(.child_layout_axis, .x);
    ui.set_next(.child_align_y, .center);
    ui.set_next(.child_gap_px, 10);
    _ = ui.push_parent_box("", .{});
    swatch_build(color, 10);
    ui.set_next(.fg_color, if (entry.kind == .rest) theme.muted else theme.foreground);
    ui.set_next(.font_size_px, theme.font_body_px);
    ui.set_next_size(.fill, .text(1));
    _ = ui.label(entry.name);
    ui.set_next(.fg_color, theme.muted);
    ui.set_next(.font_size_px, theme.font_small_px);
    ui.set_next(.text_align, .end);
    ui.set_next_size(.pixels(70, 1), .text(1));
    _ = ui.label(size_text(entry.disk_usage_bytes));
    ui.set_next(.fg_color, if (is_directory) theme.muted else Color.transparent);
    ui.set_next(.font_face, .display);
    ui.set_next_size(.pixels(8, 1), .text(1));
    _ = ui.label("›");
    ui.pop_parent();

    ui.set_next_size(.fraction(1, 1), .pixels(3, 1));
    ui.set_next(.child_layout_axis, .x);
    _ = ui.push_parent_box("", .{});
    ui.set_next_size(.fraction(share_fraction(entry.disk_usage_bytes), 1), .fill);
    ui.set_next(.bg_color, color);
    ui.set_next(.corner_radius_px, 1.5);
    _ = ui.build_box("", .{ .draw_background = true });
    ui.pop_parent();

    const signal = ui.box_signal(row_box);
    var result = signal;
    if (!is_directory) result.flags.left_clicked = false;
    if (!is_directory) result.flags.keyboard_pressed = false;
    return result;
}

fn share_fraction(bytes: u64) f32 {
    if (app.entries_total_bytes == 0 or bytes == 0) return 0;
    const share = @as(f64, @floatFromInt(bytes)) / @as(
        f64,
        @floatFromInt(app.entries_total_bytes),
    );
    return @floatCast(@max(share, 0.004));
}

fn tooltip_build(map: *ui.Box) void {
    const index = app.hover_entry orelse return;
    if (!map.hit(ui.interaction.mouse_position()[0], ui.interaction.mouse_position()[1])) return;
    const entry = app.entries[index];
    const mouse = ui.interaction.mouse_position();
    const previous = ui.box_table_lookup(ui.BoxKey.from_string(ui.root_box().?.key, "tooltip"));
    const size: [2]i32 = if (previous) |box| .{ box.rect.w, box.rect.h } else .{ 0, 0 };
    const root = ui.root_box().?.rect;
    var x = mouse[0] + 18;
    var y = mouse[1] + 20;
    if (x + size[0] > root.w - 8) x = mouse[0] - size[0] - 12;
    if (y + size[1] > root.h - 8) y = mouse[1] - size[1] - 12;

    ui.push_parent(ui.root_box().?);
    defer ui.pop_parent();
    ui.set_next(.fixed_x, @floatFromInt(@max(x, 8)));
    ui.set_next(.fixed_y, @floatFromInt(@max(y, 8)));
    ui.set_next(.bg_color, theme.tooltip);
    ui.set_next(.border_color, theme.border);
    ui.set_next(.border_width_px, 1);
    ui.set_next(.corner_radius_px, 12);
    ui.set_next_padding(14, 10);
    ui.set_next(.child_gap_px, 2);
    _ = ui.push_parent_box("tooltip", ui.BoxFlags.merge(ui.BoxFlags.border_all, .{
        .floating_x = true,
        .floating_y = true,
        .draw_background = true,
    }));
    defer ui.pop_parent();
    ui.set_next(.font_face, .display);
    ui.set_next(.font_size_px, 18);
    ui.set_next(.fg_color, app.entry_colors[index]);
    _ = ui.label(entry.name);
    ui.set_next(.font_size_px, theme.font_small_px);
    ui.set_next(.fg_color, theme.foreground);
    const bytes = entry.disk_usage_bytes;
    _ = ui.label(ui.print("{s} · {s}", .{ size_text(bytes), share_text(bytes) }));
    if (entry.kind == .directory) {
        ui.set_next(.font_size_px, theme.font_small_px);
        ui.set_next(.fg_color, theme.muted);
        _ = ui.label("click to dive in");
    }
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
    const colors = app.entry_colors[0..app.entry_count];
    for (entries, sizes, names, colors, 0..) |entry, *size, *name, *color, rank| {
        size.* = entry.disk_usage_bytes;
        name.* = entry.name;
        color.* = theme.color_for(rank, entry.kind);
        app.entries_total_bytes += entry.disk_usage_bytes;
    }
    children_collect();
}

fn children_collect() void {
    var child_count: u32 = 0;
    for (app.entries[0..app.entry_count], app.entry_children[0..app.entry_count], 0..) |
        entry,
        *range,
        rank,
    | {
        range.* = .{ .start = child_count, .count = 0 };
        if (rank >= nested_entry_count_max or entry.kind != .directory) continue;
        const scratch = children_gather(entry);
        const room = nested_child_count_max - child_count;
        const kept: u32 = @intCast(@min(scratch.len, room));
        for (scratch[0..kept], 0..) |child, offset| {
            app.child_sizes[child_count + offset] = child.size;
            app.child_names[child_count + offset] = child.name;
        }
        range.count = kept;
        child_count += kept;
    }
}

fn children_gather(entry: Entry) []Child {
    assert(entry.kind == .directory);
    var count: usize = 0;
    var children_bytes: u64 = 0;
    var child = app.index.row_first_child(entry.row);
    while (child != Index.row_none and count + 1 < app.child_scratch.len) : ({
        child = app.index.next_sibling[child];
    }) {
        const blocks = @atomicLoad(u64, &app.index.size_blocks[child], .monotonic);
        const bytes = blocks * fs_index.stat_block_bytes;
        app.child_scratch[count] = .{ .size = bytes, .name = app.index.row_name(child) };
        children_bytes += bytes;
        count += 1;
    }
    if (count == 0) return app.child_scratch[0..0];
    const loose_bytes = entry.disk_usage_bytes -| children_bytes;
    if (loose_bytes > 0) {
        app.child_scratch[count] = .{ .size = loose_bytes, .name = "" };
        count += 1;
    }
    const children = app.child_scratch[0..count];
    std.sort.pdq(Child, children, {}, Child.greater);
    return children;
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
