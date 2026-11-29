const std = @import("std");
const assert = std.debug.assert;

pub const layout = @import("layout.zig").layout;
pub const interaction = @import("interaction.zig");
pub const draw = @import("draw.zig").draw;
pub const rl_color = @import("draw.zig").rl_color;
pub const input = @import("input.zig");
pub const Face = @import("text").Face;

pub const CustomDraw = struct {
    function: *const fn (box: *const Box, data: *anyopaque) void,
    data: *anyopaque,
};

pub const BoxKey = enum(u64) {
    none = 0,
    _,

    pub fn from_string(seed: BoxKey, string: []const u8) BoxKey {
        if (string.len == 0) return .none;
        const hash = std.hash.Wyhash.hash(@backingInt(seed), string);
        return @fromBackingInt(@intCast(if (hash == 0) 1 else hash));
    }
};

pub const Tag = struct {
    display: []const u8,
    hash_string: []const u8,
};

pub fn parse_tag(string: []const u8) Tag {
    const separator = std.mem.indexOf(u8, string, "##") orelse {
        return .{ .display = string, .hash_string = string };
    };
    assert(separator + 2 <= string.len);
    const is_triple = separator + 2 < string.len and string[separator + 2] == '#';
    return .{
        .display = string[0..separator],
        .hash_string = if (is_triple) string else string[separator + 2 ..],
    };
}

pub const Axis = enum(u1) {
    x = 0,
    y = 1,

    pub fn other(axis: Axis) Axis {
        return if (axis == .x) .y else .x;
    }
};

pub const Align = enum {
    start,
    center,
    end,

    pub fn factor(alignment: Align) f32 {
        return switch (alignment) {
            .start => 0,
            .center => 0.5,
            .end => 1,
        };
    }
};

pub const SizeKind = enum {
    none,
    pixels,
    text,
    parent_fraction,
    children_sum,
};

pub const Size = struct {
    kind: SizeKind = .none,
    value: f32 = 0,
    strictness: f32 = 1,

    pub fn pixels(value_px: f32, strictness: f32) Size {
        assert(value_px >= 0);
        return .{ .kind = .pixels, .value = value_px, .strictness = strictness };
    }

    pub fn text(strictness: f32) Size {
        return .{ .kind = .text, .strictness = strictness };
    }

    pub fn fraction(value: f32, strictness: f32) Size {
        assert(value >= 0 and value <= 1);
        return .{ .kind = .parent_fraction, .value = value, .strictness = strictness };
    }

    pub fn children(strictness: f32) Size {
        return .{ .kind = .children_sum, .strictness = strictness };
    }

    pub const fill: Size = .fraction(1, 0);
    pub const fit: Size = .children(1);
};

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn contains(rect: Rect, x: i32, y: i32) bool {
        assert(rect.w >= 0 and rect.h >= 0);
        return x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h;
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        assert(a.w >= 0 and a.h >= 0 and b.w >= 0 and b.h >= 0);
        const left = @max(a.x, b.x);
        const top_edge = @max(a.y, b.y);
        const right = @min(a.x + a.w, b.x + b.w);
        const bottom = @min(a.y + a.h, b.y + b.h);
        if (left >= right or top_edge >= bottom) return .{};
        return .{ .x = left, .y = top_edge, .w = right - left, .h = bottom - top_edge };
    }

    pub fn is_empty(rect: Rect) bool {
        return rect.w <= 0 or rect.h <= 0;
    }
};

pub const BoxFlags = packed struct(u32) {
    clickable: bool = false,
    keyboard_clickable: bool = false,
    view_scroll: bool = false,
    focus_hot: bool = false,
    focus_active: bool = false,
    disabled: bool = false,
    focus_nav_skip: bool = false,

    draw_background: bool = false,
    draw_border: bool = false,
    draw_text: bool = false,
    draw_hot_effects: bool = false,
    draw_side_top: bool = false,
    draw_side_bottom: bool = false,
    draw_side_left: bool = false,
    draw_side_right: bool = false,

    clip: bool = false,
    floating_x: bool = false,
    floating_y: bool = false,
    allow_overflow_x: bool = false,
    allow_overflow_y: bool = false,

    _padding: u12 = 0,

    pub const border_all: BoxFlags = .{
        .draw_border = true,
        .draw_side_top = true,
        .draw_side_bottom = true,
        .draw_side_left = true,
        .draw_side_right = true,
    };

    pub fn merge(a: BoxFlags, b: BoxFlags) BoxFlags {
        const raw_a: u32 = @bitCast(a);
        const raw_b: u32 = @bitCast(b);
        return @bitCast(raw_a | raw_b);
    }
};

pub const Signal = struct {
    flags: SignalFlags = .{},
    mouse_position: [2]i32 = .{ 0, 0 },
    scroll: [2]i16 = .{ 0, 0 },

    pub fn clicked(signal: Signal) bool {
        return signal.flags.left_clicked or signal.flags.keyboard_pressed;
    }

    pub fn pressed(signal: Signal) bool {
        return signal.flags.left_pressed or signal.flags.keyboard_pressed;
    }

    pub fn hovering(signal: Signal) bool {
        return signal.flags.hovering;
    }

    pub fn dragging(signal: Signal) bool {
        return signal.flags.dragging;
    }
};

pub const SignalFlags = packed struct(u16) {
    left_pressed: bool = false,
    left_released: bool = false,
    left_clicked: bool = false,
    right_pressed: bool = false,
    right_released: bool = false,
    right_clicked: bool = false,
    keyboard_pressed: bool = false,
    hovering: bool = false,
    mouse_over: bool = false,
    dragging: bool = false,
    commit: bool = false,
    _padding: u5 = 0,
};

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    pub const black: Color = .hex(0x000000);

    pub fn hex(rgb: u24) Color {
        return .{ .r = @truncate(rgb >> 16), .g = @truncate(rgb >> 8), .b = @truncate(rgb) };
    }

    pub fn lerp(a: Color, b: Color, t: f32) Color {
        assert(t >= 0 and t <= 1);
        const alpha_a: f32 = @floatFromInt(a.a);
        const alpha_b: f32 = @floatFromInt(b.a);
        const alpha = alpha_a + (alpha_b - alpha_a) * t;
        if (alpha == 0) return .transparent;
        return .{
            .r = lerp_channel(a.r, alpha_a, b.r, alpha_b, t, alpha),
            .g = lerp_channel(a.g, alpha_a, b.g, alpha_b, t, alpha),
            .b = lerp_channel(a.b, alpha_a, b.b, alpha_b, t, alpha),
            .a = @intFromFloat(@round(alpha)),
        };
    }

    fn lerp_channel(a: u8, alpha_a: f32, b: u8, alpha_b: f32, t: f32, alpha: f32) u8 {
        assert(alpha > 0);
        const premultiplied_a = @as(f32, @floatFromInt(a)) * alpha_a;
        const premultiplied_b = @as(f32, @floatFromInt(b)) * alpha_b;
        const premultiplied = premultiplied_a + (premultiplied_b - premultiplied_a) * t;
        return @intFromFloat(std.math.clamp(@round(premultiplied / alpha), 0, 255));
    }

    pub fn alpha_set(color: Color, alpha: u8) Color {
        return .{ .r = color.r, .g = color.g, .b = color.b, .a = alpha };
    }

    pub fn eql(a: Color, b: Color) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
    }
};

pub const Box = struct {
    hash_next: ?*Box = null,
    hash_prev: ?*Box = null,

    first: ?*Box = null,
    last: ?*Box = null,
    next: ?*Box = null,
    prev: ?*Box = null,
    parent: ?*Box = null,
    child_count: u32 = 0,

    key: BoxKey = .none,
    flags: BoxFlags = .{},
    display_string: []const u8 = "",
    text_align: Align = .start,
    text_size_px: [2]f32 = .{ 0, 0 },
    text_cap_height_px: f32 = 0,
    text_baseline_y: i32 = 0,
    laid_out_origin: ?[2]i32 = null,
    font_face: Face = .body,
    font_size_px: f32 = 0,
    text_spacing_px: f32 = 0,
    pref_size: [2]Size = .{ .{}, .{} },
    child_layout_axis: Axis = .y,
    child_align: [2]Align = .{ .start, .start },
    padding_px: [2]f32 = .{ 0, 0 },
    child_gap_px: f32 = 0,
    border_width_px: f32 = 0,
    corner_radius_px: f32 = 0,
    fixed_position: [2]f32 = .{ 0, 0 },
    fixed_size: [2]f32 = .{ 0, 0 },
    min_size: [2]f32 = .{ 0, 0 },

    bg_color: Color = .transparent,
    hot_bg_color: Color = .transparent,
    fg_color: Color = .black,
    border_color: Color = .transparent,
    custom_draw: ?CustomDraw = null,

    rect: Rect = .{},
    clip_rect: Rect = .{},

    first_touched_build_index: u64 = 0,
    last_touched_build_index: u64 = 0,
    hot_t: f32 = 0,
    active_t: f32 = 0,
    disabled_t: f32 = 0,
    focus_hot_t: f32 = 0,
    focus_active_t: f32 = 0,
    view_offset: [2]f32 = .{ 0, 0 },
    view_offset_target: [2]f32 = .{ 0, 0 },
    view_bounds: [2]f32 = .{ 0, 0 },

    pub fn hit(box: *const Box, x: i32, y: i32) bool {
        return box.rect.intersect(box.clip_rect).contains(x, y);
    }
};

pub fn push_child(parent: *Box, child: *Box) void {
    assert(parent != child);
    assert(child.parent == null);
    child.parent = parent;
    child.next = null;
    child.prev = parent.last;
    if (parent.last) |last| {
        last.next = child;
    } else {
        parent.first = child;
    }
    parent.last = child;
    parent.child_count += 1;
}

pub fn tree_next_pre_order(current: *Box, root: *const Box) ?*Box {
    if (current.first) |first| return first;
    var node = current;
    while (node != root) {
        if (node.next) |sibling| return sibling;
        node = node.parent orelse return null;
    }
    return null;
}

pub fn tree_first_post_order(root: *Box) *Box {
    var node = root;
    while (node.first) |first| node = first;
    return node;
}

pub fn tree_next_post_order(current: *Box, root: *const Box) ?*Box {
    if (current == root) return null;
    if (current.next) |sibling| return tree_first_post_order(sibling);
    return current.parent;
}

pub fn Stack(comptime T: type) type {
    return struct {
        const StackSelf = @This();
        pub const Value = T;
        const depth_max = 64;

        values: [depth_max]T = undefined,
        auto_pop: [depth_max]bool = undefined,
        depth: u32 = 0,

        fn init(default: T) StackSelf {
            var stack: StackSelf = .{};
            stack.values[0] = default;
            stack.auto_pop[0] = false;
            stack.depth = 1;
            return stack;
        }

        pub fn push(stack: *StackSelf, value: T) void {
            assert(stack.depth >= 1);
            assert(stack.depth < depth_max);
            stack.values[stack.depth] = value;
            stack.auto_pop[stack.depth] = false;
            stack.depth += 1;
        }

        pub fn pop(stack: *StackSelf) T {
            assert(stack.depth > 1);
            assert(!stack.auto_pop[stack.depth - 1]);
            stack.depth -= 1;
            return stack.values[stack.depth];
        }

        pub fn top(stack: *const StackSelf) T {
            assert(stack.depth >= 1);
            return stack.values[stack.depth - 1];
        }

        pub fn set_next(stack: *StackSelf, value: T) void {
            assert(stack.depth >= 1);
            if (stack.auto_pop[stack.depth - 1]) {
                stack.values[stack.depth - 1] = value;
                return;
            }
            assert(stack.depth < depth_max);
            stack.values[stack.depth] = value;
            stack.auto_pop[stack.depth] = true;
            stack.depth += 1;
        }

        fn auto_pop_if_set(stack: *StackSelf) void {
            assert(stack.depth >= 1);
            if (stack.depth > 1 and stack.auto_pop[stack.depth - 1]) stack.depth -= 1;
        }
    };
}

const stack_declarations = .{
    .{ "parent", ?*Box, @as(?*Box, null) },
    .{ "child_layout_axis", Axis, Axis.y },
    .{ "child_align_x", Align, Align.start },
    .{ "child_align_y", Align, Align.start },
    .{ "pref_width", Size, Size.fit },
    .{ "pref_height", Size, Size.fit },
    .{ "flags", BoxFlags, BoxFlags{} },
    .{ "bg_color", Color, Color.transparent },
    .{ "hot_bg_color", Color, Color.transparent },
    .{ "fg_color", Color, Color.black },
    .{ "border_color", Color, Color.transparent },
    .{ "border_width_px", f32, @as(f32, 0) },
    .{ "corner_radius_px", f32, @as(f32, 0) },
    .{ "padding_x_px", f32, @as(f32, 0) },
    .{ "padding_y_px", f32, @as(f32, 0) },
    .{ "child_gap_px", f32, @as(f32, 0) },
    .{ "text_align", Align, Align.start },
    .{ "font_face", Face, Face.body },
    .{ "font_size_px", f32, @as(f32, 16) },
    .{ "text_spacing_px", f32, @as(f32, 0) },
    .{ "fixed_x", f32, @as(f32, 0) },
    .{ "fixed_y", f32, @as(f32, 0) },
    .{ "min_width", f32, @as(f32, 0) },
    .{ "min_height", f32, @as(f32, 0) },
};

pub const Stacks = blk: {
    var field_names: [stack_declarations.len][]const u8 = undefined;
    var field_types: [stack_declarations.len]type = undefined;
    for (stack_declarations, &field_names, &field_types) |declaration, *name, *field_type| {
        name.* = declaration[0];
        field_type.* = Stack(declaration[1]);
    }
    break :blk @Struct(.auto, null, &field_names, &field_types, &@splat(.{}));
};

pub const StackName = std.meta.FieldEnum(Stacks);

fn StackValue(comptime name: StackName) type {
    return @FieldType(Stacks, @tagName(name)).Value;
}

fn stacks_init() Stacks {
    var stacks: Stacks = undefined;
    inline for (stack_declarations) |declaration| {
        @field(stacks, declaration[0]) = Stack(declaration[1]).init(declaration[2]);
    }
    return stacks;
}

fn stacks_auto_pop(stacks: *Stacks) void {
    inline for (stack_declarations) |declaration| {
        @field(stacks, declaration[0]).auto_pop_if_set();
    }
}

pub const MeasureText = *const fn (
    face: Face,
    text: []const u8,
    font_size_px: f32,
    spacing_px: f32,
) @import("text").Metrics;

pub const Options = struct {
    box_count_max: u32,
    text_bytes_max: u32,
    measure_text: MeasureText,
};

const box_table_slot_count = 4096;

const State = struct {
    boxes: [2][]Box,
    box_count: u32,
    boxes_dropped: u32,
    box_overflow: Box,
    texts: [2][]u8,
    text_bytes_used: u32,
    frame_parity: u1,
    build_index: u64,
    box_table: [box_table_slot_count]?*Box,
    stacks: Stacks,
    root: ?*Box,
    screen_size: [2]u16,
    dt: f32,
    animating: bool,
    building: bool,
    measure_text: MeasureText,
};

var g: State = undefined;

comptime {
    assert(std.math.isPowerOfTwo(box_table_slot_count));
}

pub fn init(gpa: std.mem.Allocator, options: Options) !void {
    assert(options.box_count_max > 0);
    assert(options.text_bytes_max > 0);

    const boxes_even = try gpa.alloc(Box, options.box_count_max);
    errdefer gpa.free(boxes_even);
    const boxes_odd = try gpa.alloc(Box, options.box_count_max);
    errdefer gpa.free(boxes_odd);
    const texts_even = try gpa.alloc(u8, options.text_bytes_max);
    errdefer gpa.free(texts_even);
    const texts_odd = try gpa.alloc(u8, options.text_bytes_max);

    g = .{
        .boxes = .{ boxes_even, boxes_odd },
        .box_count = 0,
        .boxes_dropped = 0,
        .box_overflow = .{},
        .texts = .{ texts_even, texts_odd },
        .text_bytes_used = 0,
        .frame_parity = 0,
        .build_index = 0,
        .box_table = @splat(null),
        .stacks = stacks_init(),
        .root = null,
        .screen_size = .{ 0, 0 },
        .dt = 1.0 / 60.0,
        .animating = false,
        .building = false,
        .measure_text = options.measure_text,
    };
    interaction.reset();
}

pub fn deinit(gpa: std.mem.Allocator) void {
    assert(!g.building);
    for (g.boxes) |boxes| gpa.free(boxes);
    for (g.texts) |texts| gpa.free(texts);
    g = undefined;
}

pub fn begin_build(screen_width_px: u16, screen_height_px: u16, dt: f32) *Box {
    assert(!g.building);
    assert(dt >= 0);
    if (g.root) |root_previous| interaction.process_events(root_previous);

    g.build_index += 1;
    g.frame_parity ^= 1;
    box_table_assert_no_stale();
    g.box_count = 0;
    g.boxes_dropped = 0;
    g.box_overflow = .{};
    g.text_bytes_used = 0;
    g.stacks = stacks_init();
    g.screen_size = .{ screen_width_px, screen_height_px };
    g.dt = dt;
    g.animating = false;
    g.building = true;

    set_next(.pref_width, .pixels(@floatFromInt(screen_width_px), 1));
    set_next(.pref_height, .pixels(@floatFromInt(screen_height_px), 1));
    const box_root = build_box("root###", .{});
    push_parent(box_root);
    g.root = box_root;
    return box_root;
}

pub fn end_build() void {
    assert(g.building);
    const box_root = g.root.?;
    assert(g.stacks.parent.top() == box_root);

    layout(box_root, g.screen_size[0], g.screen_size[1]);
    view_offsets_animate();
    box_table_prune();
    g.building = false;
}

pub fn layout_now(box: *Box) void {
    assert(g.building);
    @import("layout.zig").layout_now(box);
}

pub fn root_box() ?*Box {
    return g.root;
}

pub fn frame_dt() f32 {
    return g.dt;
}

pub fn animate(value: *f32, target: f32, halvings_per_s: f32, epsilon: f32) void {
    assert(halvings_per_s > 0 and epsilon > 0);
    value.* += (target - value.*) * (1 - std.math.pow(f32, 2, -halvings_per_s * g.dt));
    if (@abs(target - value.*) <= epsilon) {
        value.* = target;
    } else {
        g.animating = true;
    }
}

pub fn set_animating() void {
    g.animating = true;
}

pub fn is_animating() bool {
    return g.animating;
}

pub fn boxes_dropped() u32 {
    return g.boxes_dropped;
}

fn view_offsets_animate() void {
    const halvings_per_s: f32 = 35;
    for (g.boxes[g.frame_parity][0..g.box_count]) |*box| {
        if (!box.flags.view_scroll) continue;
        for (&box.view_offset, box.view_offset_target) |*offset, target| {
            animate(offset, target, halvings_per_s, 0.5);
        }
    }
}

fn box_table_slot(key: BoxKey) u32 {
    assert(key != .none);
    return @intCast(@backingInt(key) & (box_table_slot_count - 1));
}

pub fn box_table_lookup(key: BoxKey) ?*Box {
    var node = g.box_table[box_table_slot(key)];
    var probes: u32 = 0;
    while (node) |box| : (node = box.hash_next) {
        assert(probes <= g.boxes[0].len * 2);
        probes += 1;
        if (box.key == key) return box;
    }
    return null;
}

fn box_table_insert(box: *Box) void {
    assert(box.hash_next == null and box.hash_prev == null);
    const slot = box_table_slot(box.key);
    box.hash_next = g.box_table[slot];
    if (g.box_table[slot]) |head| head.hash_prev = box;
    g.box_table[slot] = box;
}

fn box_table_remove(box: *Box) void {
    const slot = box_table_slot(box.key);
    if (box.hash_prev) |prev| {
        prev.hash_next = box.hash_next;
    } else {
        assert(g.box_table[slot] == box);
        g.box_table[slot] = box.hash_next;
    }
    if (box.hash_next) |next| next.hash_prev = box.hash_prev;
    box.hash_next = null;
    box.hash_prev = null;
}

fn box_table_prune() void {
    for (&g.box_table) |*slot| {
        var node = slot.*;
        while (node) |box| {
            const next = box.hash_next;
            if (box.last_touched_build_index < g.build_index) box_table_remove(box);
            node = next;
        }
    }
}

fn box_table_assert_no_stale() void {
    if (!std.debug.runtime_safety) return;
    const boxes_reused = g.boxes[g.frame_parity];
    for (g.box_table) |slot| {
        var node = slot;
        while (node) |box| : (node = box.hash_next) {
            const address = @intFromPtr(box);
            const start = @intFromPtr(boxes_reused.ptr);
            assert(address < start or address >= start + boxes_reused.len * @sizeOf(Box));
        }
    }
}

pub fn push(comptime name: StackName, value: StackValue(name)) void {
    @field(&g.stacks, @tagName(name)).push(value);
}

pub fn pop(comptime name: StackName) void {
    _ = @field(&g.stacks, @tagName(name)).pop();
}

pub fn top(comptime name: StackName) StackValue(name) {
    return @field(&g.stacks, @tagName(name)).top();
}

pub fn set_next(comptime name: StackName, value: StackValue(name)) void {
    @field(&g.stacks, @tagName(name)).set_next(value);
}

pub fn set_next_size(width: Size, height: Size) void {
    set_next(.pref_width, width);
    set_next(.pref_height, height);
}

pub fn set_next_padding(x_px: f32, y_px: f32) void {
    set_next(.padding_x_px, x_px);
    set_next(.padding_y_px, y_px);
}

pub fn push_parent(box: *Box) void {
    push(.parent, box);
}

pub fn pop_parent() void {
    pop(.parent);
}

fn box_allocate() *Box {
    if (g.box_count == g.boxes[g.frame_parity].len) {
        g.boxes_dropped += 1;
        g.box_overflow = .{};
        return &g.box_overflow;
    }
    const box = &g.boxes[g.frame_parity][g.box_count];
    g.box_count += 1;
    box.* = .{};
    return box;
}

pub fn build_box(string: []const u8, flags_extra: BoxFlags) *Box {
    const tag = parse_tag(string);
    return build_box_display(tag.hash_string, tag.display, flags_extra);
}

pub fn build_box_display(hash_string: []const u8, display: []const u8, flags_extra: BoxFlags) *Box {
    assert(g.building);
    const box = box_allocate();
    const parent = top(.parent);
    box.display_string = display;
    box.key = BoxKey.from_string(if (parent) |p| p.key else .none, hash_string);
    if (box == &g.box_overflow) {
        stacks_auto_pop(&g.stacks);
        return box;
    }

    box_persistent_restore(box);
    box_style_apply(box, flags_extra);
    if (box.flags.draw_text and box.display_string.len > 0) {
        const metrics = g.measure_text(
            box.font_face,
            box.display_string,
            box.font_size_px,
            box.text_spacing_px,
        );
        box.text_size_px = metrics.size_px;
        box.text_cap_height_px = metrics.cap_height_px;
    }
    if (box.key != .none) box_table_insert(box);
    if (parent) |p| push_child(p, box);
    stacks_auto_pop(&g.stacks);
    return box;
}

fn box_persistent_restore(box: *Box) void {
    box.last_touched_build_index = g.build_index;
    box.first_touched_build_index = g.build_index;
    if (box.key == .none) return;
    const previous = box_table_lookup(box.key) orelse return;
    if (previous.last_touched_build_index == g.build_index) {
        box.key = .none;
        return;
    }
    box.first_touched_build_index = previous.first_touched_build_index;
    box.hot_t = previous.hot_t;
    box.active_t = previous.active_t;
    box.disabled_t = previous.disabled_t;
    box.focus_hot_t = previous.focus_hot_t;
    box.focus_active_t = previous.focus_active_t;
    box.view_offset = previous.view_offset;
    box.view_offset_target = previous.view_offset_target;
    box.view_bounds = previous.view_bounds;
    box.rect = previous.rect;
    box.clip_rect = previous.clip_rect;
    box_table_remove(previous);
}

fn box_style_apply(box: *Box, flags_extra: BoxFlags) void {
    box.flags = BoxFlags.merge(top(.flags), flags_extra);
    box.child_layout_axis = top(.child_layout_axis);
    box.child_align = .{ top(.child_align_x), top(.child_align_y) };
    box.pref_size = .{ top(.pref_width), top(.pref_height) };
    box.bg_color = top(.bg_color);
    box.hot_bg_color = top(.hot_bg_color);
    box.fg_color = top(.fg_color);
    box.border_color = top(.border_color);
    box.border_width_px = top(.border_width_px);
    box.corner_radius_px = top(.corner_radius_px);
    box.padding_px = .{ top(.padding_x_px), top(.padding_y_px) };
    box.child_gap_px = top(.child_gap_px);
    box.text_align = top(.text_align);
    box.font_face = top(.font_face);
    box.font_size_px = top(.font_size_px);
    box.text_spacing_px = top(.text_spacing_px);
    box.fixed_position = .{ top(.fixed_x), top(.fixed_y) };
    box.min_size = .{ top(.min_width), top(.min_height) };
}

pub fn push_parent_box(string: []const u8, flags_extra: BoxFlags) *Box {
    const box = build_box(string, flags_extra);
    push_parent(box);
    return box;
}

pub fn label(display: []const u8) *Box {
    if (top(.pref_width).kind == .children_sum) set_next(.pref_width, .text(1));
    if (top(.pref_height).kind == .children_sum) set_next(.pref_height, .text(1));
    return build_box_display("", display, .{ .draw_text = true });
}

pub fn spacer(size: Size) void {
    const axis = if (top(.parent)) |parent| parent.child_layout_axis else .y;
    switch (axis) {
        .x => set_next_size(size, .pixels(0, 1)),
        .y => set_next_size(.pixels(0, 1), size),
    }
    _ = build_box("", .{});
}

pub fn box_signal(box: *Box) Signal {
    return interaction.signal_from_box(box);
}

pub fn print(comptime format: []const u8, args: anytype) []const u8 {
    assert(g.building);
    const texts = g.texts[g.frame_parity];
    const written = std.fmt.bufPrint(texts[g.text_bytes_used..], format, args) catch return "";
    g.text_bytes_used += @intCast(written.len);
    assert(g.text_bytes_used <= texts.len);
    return written;
}

const testing = std.testing;

fn test_measure_text(
    face: Face,
    string: []const u8,
    font_size_px: f32,
    spacing_px: f32,
) @import("text").Metrics {
    _ = face;
    _ = spacing_px;
    const glyph_count: f32 = @floatFromInt(string.len);
    return .{
        .size_px = .{ glyph_count * font_size_px / 2, font_size_px },
        .cap_height_px = font_size_px * 0.7,
    };
}

pub fn test_init() !void {
    try init(testing.allocator, .{
        .box_count_max = 256,
        .text_bytes_max = 4096,
        .measure_text = test_measure_text,
    });
}

pub fn test_deinit() void {
    deinit(testing.allocator);
}

test {
    _ = @import("layout.zig");
    _ = interaction;
}

test "stack push, pop and set_next" {
    var stack = Stack(i32).init(0);
    try testing.expectEqual(@as(i32, 0), stack.top());
    stack.push(10);
    stack.push(20);
    try testing.expectEqual(@as(i32, 20), stack.pop());
    try testing.expectEqual(@as(i32, 10), stack.top());
    stack.set_next(42);
    stack.set_next(43);
    try testing.expectEqual(@as(i32, 43), stack.top());
    stack.auto_pop_if_set();
    try testing.expectEqual(@as(i32, 10), stack.top());
}

test "build_box applies stack tops and auto-pops set_next" {
    try test_init();
    defer test_deinit();
    _ = begin_build(800, 600, 1.0 / 60.0);

    push(.bg_color, .hex(0x112233));
    set_next_size(.pixels(20, 1), .pixels(3, 1));
    const box = build_box("hello", .{ .draw_text = true });
    try testing.expect(box.flags.draw_text);
    try testing.expect(box.bg_color.eql(.hex(0x112233)));
    try testing.expectEqual(@as(f32, 20), box.pref_size[0].value);
    try testing.expectEqual(@as(f32, 5 * 8), box.text_size_px[0]);
    try testing.expectEqual(SizeKind.children_sum, top(.pref_width).kind);
    pop(.bg_color);
    end_build();
}

test "push_parent_box links children" {
    try test_init();
    defer test_deinit();
    _ = begin_build(800, 600, 1.0 / 60.0);

    const parent = push_parent_box("parent", .{});
    _ = build_box("child1", .{});
    _ = build_box("child2", .{});
    pop_parent();
    end_build();

    try testing.expectEqual(@as(u32, 2), parent.child_count);
    try testing.expect(parent.first.?.key == BoxKey.from_string(parent.key, "child1"));
    try testing.expect(parent.last.?.key == BoxKey.from_string(parent.key, "child2"));
}

test "lerp from transparent keeps the opaque color's hue" {
    const hover: Color = .hex(0xf1f1f3);
    const halfway = Color.lerp(.transparent, hover, 0.5);
    try testing.expectEqual(hover.r, halfway.r);
    try testing.expectEqual(hover.b, halfway.b);
    try testing.expect(halfway.a == 128 or halfway.a == 127);
    try testing.expect(Color.eql(Color.lerp(.transparent, .transparent, 0.3), .transparent));
}

test "parse_tag separators" {
    const double = parse_tag("Click Me##button_id");
    try testing.expectEqualStrings("Click Me", double.display);
    try testing.expectEqualStrings("button_id", double.hash_string);

    const triple = parse_tag("Click Me###unique");
    try testing.expectEqualStrings("Click Me", triple.display);
    try testing.expectEqualStrings("Click Me###unique", triple.hash_string);

    const plain = parse_tag("plain");
    try testing.expectEqualStrings("plain", plain.display);
    try testing.expectEqualStrings("plain", plain.hash_string);
}

test "rect intersect" {
    const overlap = Rect.intersect(.{
        .x = 0,
        .y = 0,
        .w = 10,
        .h = 10,
    }, .{ .x = 5, .y = 5, .w = 10, .h = 10 });
    try testing.expectEqual(Rect{ .x = 5, .y = 5, .w = 5, .h = 5 }, overlap);
    const none = Rect.intersect(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{
        .x = 10,
        .y = 10,
        .w = 5,
        .h = 5,
    });
    try testing.expect(none.is_empty());
}

test "persistent state carries across frames and stale boxes are pruned" {
    try test_init();
    defer test_deinit();

    _ = begin_build(80, 24, 1.0 / 60.0);
    const first = build_box("persist##stable", .{});
    first.hot_t = 0.75;
    first.view_offset_target = .{ 10, 20 };
    const key = first.key;
    _ = build_box("ephemeral##gone", .{});
    const gone_key = BoxKey.from_string(g.root.?.key, "gone");
    end_build();

    _ = begin_build(80, 24, 1.0 / 60.0);
    const second = build_box("persist##stable", .{});
    try testing.expect(second.key == key);
    try testing.expectEqual(@as(f32, 0.75), second.hot_t);
    try testing.expectEqual(@as(f32, 20), second.view_offset_target[1]);
    end_build();

    try testing.expect(box_table_lookup(gone_key) == null);
    try testing.expect(box_table_lookup(key) == second);
}

test "animate covers the same distance at any frame rate" {
    try test_init();
    defer test_deinit();
    var coarse: f32 = 0;
    g.dt = 1.0 / 30.0;
    animate(&coarse, 100, 35, 0.01);
    var fine: f32 = 0;
    g.dt = 1.0 / 240.0;
    for (0..8) |_| animate(&fine, 100, 35, 0.01);
    try testing.expectApproxEqAbs(coarse, fine, 0.001);
    try testing.expect(coarse > 50 and coarse < 100);
}

test "boxes past the budget are dropped, not linked" {
    try init(testing.allocator, .{
        .box_count_max = 4,
        .text_bytes_max = 64,
        .measure_text = test_measure_text,
    });
    defer test_deinit();
    _ = begin_build(80, 24, 1.0 / 60.0);
    var index: u32 = 0;
    while (index < 10) : (index += 1) _ = build_box(print("box{d}", .{index}), .{});
    end_build();
    try testing.expectEqual(@as(u32, 3), g.root.?.child_count);
    try testing.expectEqual(@as(u32, 7), boxes_dropped());
}

test "print fails soft when the frame text budget is spent" {
    try init(testing.allocator, .{
        .box_count_max = 4,
        .text_bytes_max = 8,
        .measure_text = test_measure_text,
    });
    defer test_deinit();
    _ = begin_build(80, 24, 1.0 / 60.0);
    try testing.expectEqualStrings("abcd", print("abcd", .{}));
    try testing.expectEqualStrings("", print("efghij", .{}));
    end_build();
}
