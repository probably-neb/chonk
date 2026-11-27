const std = @import("std");
const Thread = std.Thread;
const Allocator = std.mem.Allocator;

const fs_index = @import("fs-index");
const text = @import("text");
const ui = @import("ui");

const rl = @import("raylib");
const rgui = @import("raygui");
const clay = @import("clay");

const alloc_state = std.heap.page_allocator;
var frame_arena = std.heap.ArenaAllocator.init(alloc_state);
pub const frame_arena_alloc: Allocator = frame_arena.allocator();

var page_current: Page = Page.create_select();
var page_next: ?Page = null;
var row_next: ?u32 = null;

/// One index and one listing for the life of the app; both allocate their
/// fixed budgets once at startup.
var index: fs_index.Index = undefined;
var listing: fs_index.Listing = undefined;
/// The row whose files `listing` currently holds.
var listing_row: u32 = fs_index.Index.row_none;
var listing_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
const screenWidth = 600;
const screenHeight = 800;

var win_dims: clay.Dimensions = .{
    .w = @floatFromInt(screenWidth),
    .h = @floatFromInt(screenHeight),
};

const Page = union(enum) {
    select: struct {
        paths: ?[]fs_index.TopLevelPath = null,
    },
    viewer: struct {
        path: [:0]const u8,
        row_cur: u32 = 0,
        nav_stack: std.ArrayList(u32) = .empty,
        dbg: struct {
            files_indexed_prev: u64 = 0,
        } = .{},
    },

    const ViewerData = @FieldType(Page, "viewer");
    const SelectData = @FieldType(Page, "select");

    pub fn create_viewer(path: [:0]const u8) Page {
        return .{ .viewer = .{ .path = path } };
    }
    pub fn create_select() Page {
        return .{ .select = .{} };
    }
};

pub fn main() anyerror!void {
    rl.setConfigFlags(.{
        .window_undecorated = true,
        .window_unfocused = true,
        .window_resizable = true,
        .window_topmost = false,
    });
    rl.initWindow(screenWidth, screenHeight, "CHONK");
    defer rl.closeWindow();

    rl.setTargetFPS(60);
    try text.init(alloc_state);

    const clay_min_mem_amount: u32 = clay.minMemorySize();
    const clay_memory = try alloc_state.alloc(u8, clay_min_mem_amount);
    const clay_arena: clay.Arena = clay.createArenaWithCapacityAndMemory(clay_memory);
    _ = clay.initialize(clay_arena, .{ .h = screenHeight, .w = screenWidth }, .{});

    clay.setMeasureTextFunction(void, {}, text.clay_measure_text);

    const cpu_count: u32 = @intCast(try Thread.getCpuCount());
    try index.init(alloc_state, .{
        .row_count_max = 1 << 22,
        .name_bytes_max = 1 << 27,
        .hardlink_slot_count = 1 << 20,
        // Measured: warm scans want about one worker per core, cold scans want
        // more requests in flight than cores; 16 to 32 serves both.
        .worker_count = std.math.clamp(cpu_count, 16, 32),
    });
    defer index.deinit(alloc_state);
    try listing.init(alloc_state, .{ .entry_count_max = 1 << 16, .name_bytes_max = 1 << 22 });
    defer listing.deinit(alloc_state);

    // `chonk <path>` opens straight into the viewer.
    const args = try std.process.argsAlloc(alloc_state);
    defer std.process.argsFree(alloc_state, args);
    if (args.len > 1) page_next = Page.create_viewer(try alloc_state.dupeZ(u8, args[1]));

    // Main loop
    while (!rl.windowShouldClose()) { // Detect window close button or ESC key
        // TODO: max water mark
        defer _ = frame_arena.reset(.retain_capacity);
        // ui.interaction.fill_events_from_raylib();
        if (page_next) |pn| page_swap: {
            defer page_next = null;
            // Signal cancellation and wait for worker thread BEFORE swapping pages,
            // while the pointers the thread holds are still valid
            // Clean up current page BEFORE swapping, while we have mutable access
            switch (page_current) {
                .select => {},
                .viewer => |*viewer_data| {
                    index.scan_cancel();
                    index.scan_wait();
                    listing_row = fs_index.Index.row_none;
                    viewer_data.nav_stack.deinit(alloc_state);
                    viewer_data.nav_stack = .empty;
                    alloc_state.free(viewer_data.path);
                },
            }
            page_current = pn;
            switch (pn) {
                .select => {},
                .viewer => {
                    index.scan_start(pn.viewer.path) catch |err| {
                        std.debug.print("ERROR: failed to scan {s}: {any}\n", .{ pn.viewer.path, err });
                        alloc_state.free(pn.viewer.path);
                        // The previous page was torn down above, so fall back
                        // to selection rather than restoring it.
                        page_current = Page.create_select();
                        break :page_swap;
                    };
                    page_current.viewer.nav_stack.append(alloc_state, 0) catch unreachable;
                },
            }
        }

        rl.beginDrawing();
        defer rl.endDrawing();

        win_dims = .{
            .w = @floatFromInt(rl.getRenderWidth()),
            .h = @floatFromInt(rl.getRenderHeight()),
        };

        // ui.interaction.fill_events_from_raylib();

        clay.setLayoutDimensions(win_dims);
        const pointer_pos = rl.getMousePosition();
        clay.setPointerState(
            .{
                .x = pointer_pos.x,
                .y = pointer_pos.y,
            },
            rl.isMouseButtonDown(.left),
        );

        const scroll_delta = rl.getMouseWheelMoveV();
        clay.updateScrollContainers(true, .{
            .x = scroll_delta.x * 4,
            .y = scroll_delta.y * 4,
        }, rl.getFrameTime());

        rl.clearBackground(rl.Color.white);

        clay.beginLayout();

        switch (page_current) {
            .select => |*select_data| {
                try render_select(select_data);
            },
            .viewer => |*viewer_data| {
                try render_viewer(viewer_data);
            },
        }

        try ui.draw();

        const show_dbg_info = true;
        if (show_dbg_info) dbg: {
            const frame_rate = rl.getFPS();
            const frame_time = rl.getFrameTime();

            const files_per_second, const files_total = switch (page_current) {
                .viewer => |*viewer_data| fps: {
                    const files_indexed = index.entries_scanned.load(.monotonic);
                    const files_per_second = @as(f64, @floatFromInt(files_indexed -| viewer_data.dbg.files_indexed_prev)) / frame_time;
                    viewer_data.dbg.files_indexed_prev = files_indexed;

                    break :fps .{ files_per_second, files_indexed };
                },
                .select => .{ 0, 0 },
            };

            const debug_text_size = 32;

            rgui.setStyle(.default, .{ .default = .text_size }, debug_text_size);

            const dbg_text = std.fmt.allocPrintSentinel(frame_arena_alloc, "FPS={: >4} | FT={: >4}ms | FILES={} | IDX={: >5}/s", .{
                frame_rate,
                round_to_decimal_places(frame_time / std.time.ms_per_s, 5),
                files_total,
                round_to_decimal_places(files_per_second, 5),
            }, 0) catch {
                break :dbg;
            };
            rl.drawText(dbg_text, 0, rl.getRenderHeight() - debug_text_size - 5, debug_text_size, rl.Color.black);
        }
    }
}

fn render_select(select_data: *Page.SelectData) !void {
    // FIXME: cache
    // FIXME: ensure no unessecary dupeZ in lib.get_top_level_paths
    select_data.paths = fs_index.get_top_level_paths(frame_arena_alloc, frame_arena_alloc) catch |err| err: {
        std.debug.print("ERROR: Failed to retrieve file paths: {any}\n", .{err});
        break :err &.{};
    };
    clay.UI()(.{
        .id = .ID("Page_Select"),
        .layout = .{
            .direction = .top_to_bottom,
            .sizing = .{ .h = .grow, .w = .grow },
            .child_alignment = .{ .x = .center, .y = .top },
            .child_gap = 32,
        },
    })({
        clay.UI()(.{
            .id = .ID("Select_Title"),
            .layout = .{
                .padding = .all(16),
                .sizing = .{ .w = .fit, .h = .fit },
            },
        })({
            clay.text("Select Path or Drive to View", .{
                .font_size = 48,
                .letter_spacing = 4,
            });
        });
        clay.UI()(.{
            .id = clay.ElementId.ID("Select_Paths"),
            .layout = .{
                .direction = .top_to_bottom,
                .child_alignment = .{ .x = .left, .y = .top },
                .sizing = .{
                    .w = .percent(0.6),
                    .h = .fit,
                },
                .padding = clay.Padding.all(8),
                .child_gap = 16,
            },
        })({
            for (select_data.paths.?, 0..) |path, path_index| {
                render_select_entry(path, path_index);
            }
        });
    });
}

fn render_select_entry(path: fs_index.TopLevelPath, path_index: usize) void {
    const top_level_path_id = clay.ElementId.IDI("TopLevelPath", @intCast(path_index));
    clay.UI()(.{
        .id = top_level_path_id,
        .layout = .{
            .direction = .left_to_right,
            .padding = clay.Padding.all(16),
            .sizing = .{
                .w = .grow,
                .h = .grow,
            },
        },
        .border = clay_border_all(
            ui.rl_color_to_arr(rl.Color.light_gray.brightness(0.25)),
            3,
            3.0,
        ),
        .background_color = if (is_hovered(top_level_path_id)) ui.rl_color_to_arr(rl.Color.gray.brightness(0.8)) else .{ 0, 0, 0, 0 },
    })({
        if (is_clicked(top_level_path_id)) {
            std.debug.print("Clicked: {s}\n", .{path.path});
            page_next = Page.create_viewer(alloc_state.dupeZ(u8, path.path) catch unreachable);
        }
        clay.UI()(.{
            .layout = .{
                .direction = .top_to_bottom,
                .child_gap = 8,
                .child_alignment = .{
                    .x = .left,
                    .y = .center,
                },
            },
        })({
            clay.text(path.path, .{
                .color = ui.rl_color_to_arr(rl.Color.black),
                .letter_spacing = 2,
                .font_size = 32,
            });
            if (path.device) |device| {
                clay.text(device, .{
                    .color = ui.rl_color_to_arr(rl.Color.black.brightness(0.5)),
                    .letter_spacing = 2,
                    .font_size = 24,
                });
            }
        });
    });
}

fn render_viewer(viewer_data: *Page.ViewerData) !void {
    if (row_next) |row| {
        viewer_data.row_cur = row;
        row_next = null;
    }
    const dir_entries = try viewer_dir_entries(viewer_data.row_cur);

    const page_select_id = clay.ElementId.ID("Page_Select");
    clay.UI()(.{
        .id = page_select_id,
        .layout = .{
            .direction = .top_to_bottom,
            .sizing = .{ .h = .grow, .w = .grow },
            .child_alignment = .{ .x = .center, .y = .top },
            .child_gap = 32,
            .padding = clay.Padding.all(16),
        },
    })({
        render_top_bar(viewer_data);
        render_dir_entries(viewer_data, dir_entries);
    });
}

/// Child directories come from the index, which keeps their totals current
/// while the scan runs. Files come from a live listing, re-read whenever the
/// current directory changes.
fn viewer_dir_entries(row: u32) ![]DirEntry {
    if (listing_row != row) {
        if (index.row_path(row, .absolute, &listing_path_buffer)) |path| {
            listing.read(path.ptr);
        } else {
            listing.status = .open_failed;
            listing.entry_count = 0;
            listing.rest = .{};
        }
        listing_row = row;
    }

    // Workers push new children at the head while a directory is enumerated,
    // so both walks start from one snapshot of the head; everything reachable
    // from it is fully published and its links never change.
    const child_head = index.row_first_child(row);
    var child_count: usize = 0;
    var child = child_head;
    while (child != fs_index.Index.row_none) : (child = index.next_sibling[child]) child_count += 1;

    const rest_count: usize = if (listing.rest.count > 0) 1 else 0;
    const dir_entries = try frame_arena_alloc.alloc(DirEntry, child_count + listing.entry_count + rest_count);
    var dir_entry_count: usize = 0;
    child = child_head;
    while (child != fs_index.Index.row_none) : (child = index.next_sibling[child]) {
        dir_entries[dir_entry_count] = .{
            .name = index.row_name(child),
            .size_bytes = @atomicLoad(u64, &index.size_blocks[child], .monotonic) * 512,
            .row = child,
        };
        dir_entry_count += 1;
    }
    for (listing.entries[0..listing.entry_count]) |*entry| {
        dir_entries[dir_entry_count] = .{
            .name = listing.entry_name(entry),
            .size_bytes = entry.size_blocks * 512,
            .row = fs_index.Index.row_none,
        };
        dir_entry_count += 1;
    }
    if (rest_count > 0) {
        dir_entries[dir_entry_count] = .{
            .name = try std.fmt.allocPrint(frame_arena_alloc, "{d} more files", .{listing.rest.count}),
            .size_bytes = listing.rest.size_blocks * 512,
            .row = fs_index.Index.row_none,
        };
        dir_entry_count += 1;
    }
    std.debug.assert(dir_entry_count == dir_entries.len);
    std.sort.pdq(DirEntry, dir_entries, {}, DirEntry.gt_than);
    return dir_entries;
}

fn render_dir_entries(viewer_data: *Page.ViewerData, dir_entries: []DirEntry) void {
    const orientation: clay.LayoutDirection = if (win_dims.w > win_dims.h) .left_to_right else .top_to_bottom;
    const dir_entry_row_height: f32 = 56;
    const dir_entry_overscan_rows: usize = 4;

    clay.UI()(.{
        .layout = .{
            .direction = orientation,
            .child_gap = 48,
            .child_alignment = .{
                .x = .center,
                .y = .center,
            },
            .sizing = .{ .w = .grow, .h = .grow },
            .padding = clay.Padding.all(32),
        },
    })({
        const scroll_container_id: clay.ElementId = .ID("Viewer_Dir_Entries_Scroll");
        var scroll_data = clay.getScrollContainerData(scroll_container_id);
        if (!scroll_data.found) {
            var zero = clay.Vector2{ .x = 0, .y = 0 };
            scroll_data.scroll_position = &zero;
        }

        const child_sizing = switch (orientation) {
            .top_to_bottom => clay.Sizing{ .w = .grow, .h = .percent(0.5) },
            .left_to_right => clay.Sizing{ .w = .percent(0.5), .h = .grow },
        };

        const list_height = if (scroll_data.found) scroll_data.content_dimensions.h else switch (orientation) {
            .top_to_bottom => (win_dims.h - 64.0 - 48.0) * 0.5,
            .left_to_right => win_dims.h - 64.0,
        };
        const viewport_height = if (scroll_data.found) scroll_data.scroll_container_dimensions.h else @max(0.0, list_height - 32.0);
        const scroll_offset_y = @max(0.0, -scroll_data.scroll_position.y);

        const total_rows = dir_entries.len;
        const visible_rows = if (viewport_height > 0) @as(usize, @intFromFloat(@ceil(viewport_height / dir_entry_row_height))) else total_rows;
        const first_visible_row: usize = @intFromFloat(@floor(scroll_offset_y / dir_entry_row_height));
        const start_index = first_visible_row -| dir_entry_overscan_rows;
        const end_index = @min(total_rows, first_visible_row + visible_rows + dir_entry_overscan_rows);

        const top_spacer_height = @as(f32, @floatFromInt(start_index)) * dir_entry_row_height;
        const bottom_spacer_height = @as(f32, @floatFromInt(total_rows - end_index)) * dir_entry_row_height;

        clay.UI()(.{
            .id = scroll_container_id,
            .layout = .{
                .sizing = child_sizing,
                .direction = .top_to_bottom,
                .padding = clay.Padding.axes(16, 8),
            },
            .border = border: {
                const color = ui.rl_color_to_arr(rl.Color.gray.brightness(0.8));
                var config = clay_border_all(color, 4, 8);
                config.width.between_children = 3;
                break :border config;
            },
            .clip = .{
                .vertical = true,
                .child_offset = scroll_data.scroll_position.*,
            },
        })({
            if (top_spacer_height > 0) {
                clay.UI()(.{ .layout = .{ .sizing = .{ .h = .fixed(top_spacer_height), .w = .grow } } })({});
            }

            for (dir_entries[start_index..end_index], start_index..) |entry, entry_index| {
                render_dir_entry(viewer_data, entry, entry_index);
            }

            if (bottom_spacer_height > 0) {
                clay.UI()(.{ .layout = .{ .sizing = .{ .h = .fixed(bottom_spacer_height), .w = .grow } } })({});
            }
        });

        const dir_entries_data = frame_arena_alloc.create(ui.ClayCustom) catch {
            std.debug.print("ERROR: failed to allocate ClayCustom in frame arena\n", .{});
            return;
        };
        dir_entries_data.* = .{ .squarified_treemap = .{
            .dir_entries = dir_entries,
        } };
        clay.UI()(.{
            .layout = .{
                .sizing = child_sizing,
            },
            .background_color = ui.rl_color_to_arr(rl.Color.gray.brightness(0.5)),
            .custom = .{
                .custom_data = @ptrCast(@constCast(dir_entries_data)),
            },
        })({});
    });
}

fn render_dir_entry(viewer_data: *Page.ViewerData, entry: DirEntry, entry_index: usize) void {
    clay.UI()(.{
        .id = clay.ElementId.IDI("DirEntry", @intCast(entry_index)),
        .layout = .{
            .padding = clay.Padding.all(8),
            .direction = .left_to_right,
            .child_alignment = .{ .y = .center },
            .sizing = .{ .w = .grow, .h = .fixed(56) },
        },
    })({
        clay.text(entry.name, .{
            .font_size = 24,
            .letter_spacing = 4,
        });

        clay.UI()(.{
            .layout = .{
                .sizing = .{ .w = .grow },
            },
        })({});

        const size_str = fmt_file_size(frame_arena_alloc, entry.size_bytes);
        clay.text(size_str, .{ .letter_spacing = 4, .wrap_mode = .none });
        clay.UI()(.{ .layout = .{ .sizing = .{ .w = .fixed(20) } } })({});

        const nav_button_id = clay.ElementId.IDI("Dir_Entry_Nav_Button", @intCast(entry_index));
        const is_directory = entry.row != fs_index.Index.row_none;

        clay.UI()(.{
            .id = nav_button_id,
            .layout = .{
                .sizing = .{ .w = .percent(0.10), .h = .grow },
                .child_alignment = .{ .x = .center },
                .padding = clay.Padding.axes(4, 8),
            },
            .background_color = if (is_directory) ui.rl_color_to_arr(rl.Color.sky_blue) else .{ 0, 0, 0, 0 },
            .corner_radius = clay.CornerRadius.all(4),
        })({
            if (is_directory) {
                if (is_clicked(nav_button_id)) {
                    row_next = entry.row;
                    viewer_data.nav_stack.append(alloc_state, entry.row) catch |err| {
                        std.debug.print("ERROR: failed to append nav stack entry: {any}\n", .{err});
                    };
                }
                clay.text("->", .{ .letter_spacing = 4 });
            }
        });
    });
}

fn render_top_bar(viewer_data: *Page.ViewerData) void {
    clay.UI()(.{
        .layout = .{
            .direction = .left_to_right,
            .child_alignment = .{ .x = .left, .y = .center },
            .child_gap = 8,
            .sizing = .{ .w = .grow },
            .padding = clay.Padding.axes(0, 56),
        },
    })({
        const back_button_id = clay.ElementId.ID("Viewer_Back_Btn");
        clay.UI()(.{
            .id = back_button_id,
            .layout = .{
                .sizing = .{ .w = .fixed(36), .h = .fixed(36) },
                .padding = clay.Padding.all(4),
                .child_alignment = .{
                    .x = .center,
                    .y = .center,
                },
            },
            .background_color = ui.rl_color_to_arr(rl.Color.gray.brightness(if (is_hovered(back_button_id)) 0.9 else 0.8)),
            .corner_radius = clay.CornerRadius.all(1.0),
        })({
            if (is_hovered(back_button_id) and rl.isMouseButtonPressed(.left)) {
                page_next = Page.create_select();
            }
            clay.text("<", .{
                .font_size = 32,
            });
        });
        render_breadcrumbs(viewer_data);
    });
}

fn render_breadcrumbs(viewer_data: *Page.ViewerData) void {
    for (viewer_data.nav_stack.items, 0..) |crumb_row, crumb_render_idx| {
        const crumb_is_current = crumb_row == viewer_data.row_cur;
        const crumb_button_id = clay.ElementId.IDI("Breadcrumb_Item", @intCast(crumb_render_idx));

        clay.UI()(.{
            .id = crumb_button_id,
            .layout = .{
                .child_gap = 8,
                .padding = clay.Padding.axes(4, 6),
            },
            .background_color = if (is_hovered(crumb_button_id) and !crumb_is_current) ui.rl_color_to_arr(rl.Color.gray.brightness(0.92)) else .{ 0, 0, 0, 0 },
            .corner_radius = clay.CornerRadius.all(3),
        })({
            if (is_hovered(crumb_button_id) and rl.isMouseButtonPressed(.left) and !crumb_is_current) {
                viewer_data.row_cur = crumb_row;
                while (viewer_data.nav_stack.items.len > 0 and viewer_data.nav_stack.items[viewer_data.nav_stack.items.len - 1] != crumb_row) {
                    _ = viewer_data.nav_stack.pop();
                }
            }
            const crumb_name = index.row_name(crumb_row);

            clay.text(crumb_name, .{
                .letter_spacing = 2,
                .font_size = 26,
                .color = ui.rl_color_to_arr(rl.Color.black.brightness(if (crumb_is_current) 0.4 else 0.2)),
            });
            if (!std.mem.endsWith(u8, crumb_name, "/")) {
                clay.text("/", .{
                    .letter_spacing = 2,
                    .font_size = 26,
                    .color = ui.rl_color_to_arr(rl.Color.black.brightness(if (crumb_is_current) 0.4 else 0.2)),
                });
            }
        });
    }
}

fn is_clicked(id: clay.ElementId) bool {
    return is_hovered(id) and rl.isMouseButtonPressed(.left);
}

fn is_hovered(id: clay.ElementId) bool {
    return clay.pointerOver(id);
}

pub const DirEntry = struct {
    name: []const u8,
    /// Disk usage: allocated blocks, matching `du`.
    size_bytes: u64,
    /// The index row of a directory, or `row_none` for a file.
    row: u32,

    pub fn gt_than(_: void, lhs: DirEntry, rhs: DirEntry) bool {
        return lhs.size_bytes > rhs.size_bytes or
            (lhs.size_bytes == rhs.size_bytes and std.mem.lessThan(u8, lhs.name, rhs.name));
    }
};

// https://cgl.ethz.ch/teaching/scivis_common/Literature/squarifiedTreeMaps.pdf
// https://github.com/nicopolyptic/treemap/blob/master/src/main/ts/squarifier.ts

fn fmt_file_size(alloc: Allocator, bytes: u64) [:0]const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB", "PB" };
    var size: f64 = @floatFromInt(bytes);
    var unit_idx: usize = 0;

    while (size >= 1000.0 and unit_idx < units.len - 1) {
        size /= 1000.0;
        unit_idx += 1;
    }

    if (unit_idx == 0) {
        return std.fmt.allocPrintSentinel(alloc, "{d} {s}", .{ bytes, units[0] }, 0) catch "";
    } else {
        return std.fmt.allocPrintSentinel(alloc, "{d:.1} {s}", .{ size, units[unit_idx] }, 0) catch "";
    }
}

fn round_to_decimal_places(value: f64, decimal_places: usize) f64 {
    const factor = std.math.pow(f64, 10.0, @floatFromInt(decimal_places));
    return std.math.round(value * factor) / factor;
}

fn pad(original: rl.Rectangle, padding: rl.Vector2) rl.Rectangle {
    var rect = original;
    rect.x += padding.x;
    rect.width -= padding.x * 2;
    rect.y += padding.y;
    rect.height -= padding.y * 2;
    return rect;
}

fn divide_in_2_with_padding(rect: rl.Rectangle, padding: f32) struct { rl.Rectangle, rl.Rectangle } {
    const vertical = rect.height > rect.width;
    var left = rect;
    var right = rect;
    if (vertical) {
        left.height /= 2;
        right.y += left.height;
        right.height = left.height;
        left.height -= padding;
        right.y += padding;
        right.height -= padding;
    } else {
        left.width /= 2;
        right.x += left.width;
        right.width = left.width;
        left.width -= padding;
        right.x += padding;
        right.width -= padding;
    }
    return .{ left, right };
}

fn clay_border_all(color: clay.Color, width: u16, _: f32) clay.BorderElementConfig {
    return clay.BorderElementConfig{
        .color = color,
        .width = clay.BorderWidth.outside(width),
    };
}
