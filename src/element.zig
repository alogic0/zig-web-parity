//! Conservative observed-element matching and snapshot comparison.
//! Geometry never establishes identity.
const std = @import("std");
const casefold = @import("casefold.zig");

pub const Value = std.json.Value;
pub const Parsed = std.json.Parsed(Value);

/// Re-exported text normalization helpers used for accessible name and action matching.
pub const normalName = casefold.normalName;
pub const caseFold = casefold.caseFold;

pub const Options = struct {
    /// Additional hostnames (e.g. `&.{ "example.com", "www.example.com" }`) whose
    /// `http://` or `https://` origin prefixes are stripped during URL normalization
    /// alongside loopback origins (`localhost[:port]`, `127.0.0.1[:port]`).
    local_hosts: []const []const u8 = &.{},
};

const controls = [_][]const u8{
    "button",
    "link",
    "tab",
    "textbox",
    "checkbox",
    "radio",
    "combobox",
    "slider",
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn one(s: []const u8, items: []const []const u8) bool {
    for (items) |item| if (eq(s, item)) return true;
    return false;
}

fn get(v: Value, key: []const u8) Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}

fn hasKey(v: Value, key: []const u8) bool {
    return v == .object and v.object.contains(key);
}

fn str(v: Value) []const u8 {
    return if (v == .string) v.string else "";
}

fn textField(v: Value, key: []const u8) []const u8 {
    return str(get(v, key));
}

fn arr(v: Value) []const Value {
    return if (v == .array) v.array.items else &.{};
}

fn num(v: Value) i64 {
    return switch (v) {
        .integer => v.integer,
        .float => |f| if (std.math.isFinite(f) and f >= @as(f64, @floatFromInt(std.math.minInt(i64))) and f < @as(f64, @floatFromInt(std.math.maxInt(i64)))) @intFromFloat(f) else 0,
        else => 0,
    };
}

fn numeric(v: Value) f64 {
    return switch (v) {
        .integer => @floatFromInt(v.integer),
        .float => v.float,
        else => 0,
    };
}

fn emptyObject() Value {
    return .{ .object = .empty };
}

fn jsonAlloc(a: std.mem.Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

fn parseLeaky(a: std.mem.Allocator, bytes: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
}

fn toValue(a: std.mem.Allocator, value: anytype) !Value {
    return parseLeaky(a, try jsonAlloc(a, value));
}

fn setField(a: std.mem.Allocator, v: *Value, key: []const u8, value: Value) !void {
    try v.object.put(a, key, value);
}

fn incField(a: std.mem.Allocator, v: *Value, key: []const u8) !void {
    try setField(a, v, key, .{ .integer = num(get(v.*, key)) + 1 });
}

fn replaceAll(a: std.mem.Allocator, input: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var parts = std.mem.splitSequence(u8, input, needle);
    try out.writer.writeAll(parts.first());
    while (parts.next()) |part| {
        try out.writer.writeAll(replacement);
        try out.writer.writeAll(part);
    }
    return out.toOwnedSlice();
}

/// Recursively compare JSON values for exact structural equality.
pub fn valueEql(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => a.bool == b.bool,
        .integer => a.integer == b.integer,
        .float => a.float == b.float,
        .number_string => eq(a.number_string, b.number_string),
        .string => eq(a.string, b.string),
        .array => blk: {
            if (a.array.items.len != b.array.items.len) break :blk false;
            for (a.array.items, b.array.items) |x, y| if (!valueEql(x, y)) break :blk false;
            break :blk true;
        },
        .object => blk: {
            if (a.object.count() != b.object.count()) break :blk false;
            var it = a.object.iterator();
            while (it.next()) |p| if (!valueEql(p.value_ptr.*, b.object.get(p.key_ptr.*) orelse break :blk false)) break :blk false;
            break :blk true;
        },
    };
}

/// Strip `http://` and `https://` origin prefixes matching loopback hosts
/// (`localhost[:port]`, `127.0.0.1[:port]`) or any host in `options.local_hosts`.
/// Caller owns the returned slice.
pub fn normalizeUrlText(allocator: std.mem.Allocator, text: []const u8, options: Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < text.len) {
        var end = i;
        if (std.mem.startsWith(u8, text[i..], "http://")) {
            end = i + 7;
        } else if (std.mem.startsWith(u8, text[i..], "https://")) {
            end = i + 8;
        }
        if (end > i) {
            const host_start = end;
            while (end < text.len and text[end] != '/' and text[end] != '\'' and text[end] != '"' and text[end] != ')' and !std.ascii.isWhitespace(text[end])) {
                end += 1;
            }
            const authority = text[host_start..end];
            var parts = std.mem.splitScalar(u8, authority, ':');
            const first = parts.first();
            var local = false;
            if (eq(first, "localhost") or eq(first, "127.0.0.1")) {
                local = true;
                if (parts.next()) |port| {
                    if (port.len == 0) local = false;
                    for (port) |b| {
                        if (!std.ascii.isDigit(b)) {
                            local = false;
                            break;
                        }
                    }
                    if (parts.next() != null) local = false;
                }
            } else if (one(authority, options.local_hosts)) {
                local = true;
            }
            if (local and (end == text.len or text[end] == '/')) {
                i = end;
                continue;
            }
        }
        try out.writer.writeByte(text[i]);
        i += 1;
    }
    return out.toOwnedSlice();
}

/// Normalize local origin prefixes in a JSON string value. Non-string values are
/// returned unchanged; string results allocate their slice from `allocator`.
pub fn normalizeValue(allocator: std.mem.Allocator, value: Value, options: Options) !Value {
    if (value != .string) return value;
    return .{ .string = try normalizeUrlText(allocator, value.string, options) };
}

fn canonical(a: std.mem.Allocator, v: Value) !Value {
    if (v == .object) {
        const keys = try a.dupe([]const u8, v.object.keys());
        std.mem.sort([]const u8, keys, {}, less);
        var result = emptyObject();
        for (keys) |key| try setField(a, &result, key, try canonical(a, get(v, key)));
        return result;
    }
    if (v == .array) {
        var values = std.json.Array.init(a);
        for (arr(v)) |x| try values.append(try canonical(a, x));
        return .{ .array = values };
    }
    return v;
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn dim(box: Value, key: []const u8) f64 {
    return numeric(get(box, key));
}

fn numericString(v: Value, default: f64) f64 {
    return if (v == .string) std.fmt.parseFloat(f64, v.string) catch default else default;
}

const Snapshot = struct {
    a: std.mem.Allocator,
    options: Options,
    raw: Value,
    nodes: []const Value,
    styles: []Value,
    painted: []bool,
    names: [][]const u8,
    identity: []?[]const u8,
    parents: []?usize,
    children: []std.ArrayList(usize),
    visible: [][]const u8,

    fn init(a: std.mem.Allocator, raw: Value, options: Options) !Snapshot {
        const nodes = arr(get(raw, "nodes"));
        const raw_styles = arr(get(raw, "styles"));
        var s: Snapshot = .{
            .a = a,
            .options = options,
            .raw = raw,
            .nodes = nodes,
            .styles = try a.alloc(Value, raw_styles.len),
            .painted = try a.alloc(bool, nodes.len),
            .names = try a.alloc([]const u8, nodes.len),
            .identity = try a.alloc(?[]const u8, nodes.len),
            .parents = try a.alloc(?usize, nodes.len),
            .children = try a.alloc(std.ArrayList(usize), nodes.len),
            .visible = try a.alloc([]const u8, nodes.len),
        };
        @memset(s.children, .empty);
        const opacity = try a.alloc(bool, nodes.len);

        for (raw_styles, s.styles) |style, *decoded| {
            if (style == .object) {
                decoded.* = style;
                continue;
            }
            decoded.* = emptyObject();
            const props = arr(get(raw, "styleProperties"));
            const values = arr(get(raw, "styleValues"));
            const len = @min(props.len, arr(style).len);
            for (props[0..len], arr(style)[0..len]) |key, index| {
                if (index != .null) {
                    const n = num(index);
                    if (n < 0 or n >= values.len) return error.InvalidStyleIndex;
                    try setField(a, decoded, str(key), values[@intCast(n)]);
                }
            }
        }

        for (nodes, 0..) |node, i| {
            if (num(get(node, "index")) != @as(i64, @intCast(i))) return error.InvalidNodeIndex;
            const raw_parent = get(node, "parent");
            s.parents[i] = if (raw_parent == .null) null else blk: {
                const p = num(raw_parent);
                if (p < 0 or p >= @as(i64, @intCast(i))) return error.InvalidSnapshotParent;
                break :blk @intCast(p);
            };
            if (s.parents[i]) |p| {
                try s.children[p].append(a, i);
            }
            const style = try s.resolveStyle(node);
            opacity[i] = numericString(get(style, "opacity"), 1) <= 0 or (if (s.parents[i]) |p| opacity[p] else false);
            const box = get(node, "box");
            const clip = try replaceAll(a, textField(style, "clip"), " ", "");
            s.painted[i] = !(opacity[i] or
                one(textField(style, "visibility"), &.{ "hidden", "collapse" }) or
                eq(textField(style, "display"), "none") or
                eq(clip, "rect(0px,0px,0px,0px)") or
                dim(box, "x") + dim(box, "width") <= 0 or
                dim(box, "y") + dim(box, "height") <= 0);

            var left = dim(box, "x");
            var right = left + @max(dim(box, "width"), 0.1);
            var top = dim(box, "y");
            var bottom = top + @max(dim(box, "height"), 0.1);
            var branch = i;
            var parent = s.parents[i];
            while (parent) |p| {
                const pn = nodes[p];
                const pc = try s.resolveStyle(pn);
                const pb = get(pn, "box");
                if (eq(textField(pn, "tag"), "details") and !hasKey(get(pn, "attrs"), "open") and !eq(textField(nodes[branch], "tag"), "summary")) {
                    s.painted[i] = false;
                }
                if (one(textField(pc, "overflow-x"), &.{ "hidden", "clip", "auto", "scroll" })) {
                    left = @max(left, dim(pb, "x"));
                    right = @min(right, dim(pb, "x") + dim(pb, "width"));
                }
                if (one(textField(pc, "overflow-y"), &.{ "hidden", "clip", "auto", "scroll" })) {
                    top = @max(top, dim(pb, "y"));
                    bottom = @min(bottom, dim(pb, "y") + dim(pb, "height"));
                }
                if (right <= left or
                    bottom <= top or
                    (dim(pb, "height") <= 0 and one(textField(pc, "overflow-y"), &.{ "hidden", "clip" })) or
                    (dim(pb, "width") <= 0 and one(textField(pc, "overflow-x"), &.{ "hidden", "clip" })))
                {
                    s.painted[i] = false;
                }
                branch = p;
                parent = s.parents[p];
            }
        }

        var index = nodes.len;
        while (index > 0) {
            index -= 1;
            const node = nodes[index];
            var text: std.Io.Writer.Allocating = .init(a);
            errdefer text.deinit();
            if (s.painted[index] and !eq(textField(get(node, "attrs"), "aria-hidden"), "true")) {
                try text.writer.writeAll(textField(node, "text"));
                for (s.children[index].items) |child| {
                    try text.writer.writeByte(' ');
                    try text.writer.writeAll(s.visible[child]);
                }
            }
            s.visible[index] = try text.toOwnedSlice();
        }

        for (nodes, 0..) |node, i| {
            var name = textField(node, "name");
            const attrs = get(node, "attrs");
            const role = textField(node, "role");
            if (one(role, &.{ "button", "link", "tab" }) and !hasKey(attrs, "aria-label") and !hasKey(attrs, "aria-labelledby") and s.visible[i].len > 0) {
                name = s.visible[i];
            }
            s.names[i] = try casefold.normalName(a, name);
            s.identity[i] = try s.identityKey(i);
        }
        return s;
    }

    fn resolveStyle(s: Snapshot, node: Value) !Value {
        const i = num(get(node, "style"));
        if (i < 0 or i >= s.styles.len) return error.InvalidStyleIndex;
        return s.styles[@intCast(i)];
    }

    fn identityKey(s: Snapshot, i: usize) !?[]const u8 {
        const n = s.nodes[i];
        const role = textField(n, "role");
        const name = s.names[i];
        const tag = textField(n, "tag");
        if (one(role, &.{ "link", "button", "tab", "textbox", "combobox", "checkbox", "radio", "slider", "heading", "img", "columnheader", "cell" })) {
            return try jsonAlloc(s.a, .{
                "semantic",
                if (one(role, &.{ "link", "button", "tab" })) @as([]const u8, "action") else role,
                name,
                try normalizeValue(s.a, .{ .string = textField(get(n, "attrs"), "href") }, s.options),
            });
        }
        if (one(tag, &.{ "p", "li", "label", "dt", "dd", "figcaption" }) and name.len > 0) {
            return try jsonAlloc(s.a, .{ "content", tag, name });
        }
        if (textField(n, "text").len > 0) {
            return try jsonAlloc(s.a, .{ "text", tag, textField(n, "text") });
        }
        if (get(n, "icon") != .null) {
            return try jsonAlloc(s.a, .{ "icon", try jsonAlloc(s.a, try canonical(s.a, get(n, "icon"))) });
        }
        return null;
    }
};

const Matcher = struct {
    a_alloc: std.mem.Allocator,
    a: Snapshot,
    b: Snapshot,
    pairs: []?usize,
    used: []bool,
    confidence: [][]const u8,
    ambiguities: std.json.Array,

    fn pick(m: *Matcher, i: usize, candidates: []const usize, kind: []const u8) !void {
        if (candidates.len == 0) return;
        var local: std.ArrayList(usize) = .empty;
        if (m.a.parents[i]) |p| if (m.pairs[p]) |parent| {
            for (candidates) |j| if (m.b.parents[j] != null and m.b.parents[j].? == parent) try local.append(m.a_alloc, j);
        };
        const choices = if (local.items.len > 0) local.items else candidates;
        var chosen = choices[0];
        var distance: f64 = std.math.inf(f64);
        for (choices) |j| {
            const d = @abs(@as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(@max(1, m.b.nodes.len))) - @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(@max(1, m.a.nodes.len))));
            if (d < distance) {
                distance = d;
                chosen = j;
            }
        }
        m.pairs[i] = chosen;
        m.used[chosen] = true;
        m.confidence[i] = if (candidates.len == 1 and eq(kind, "semantic"))
            "unique semantic"
        else if (local.items.len > 0)
            "parent and order"
        else
            "ambiguous repeated identity";
        if (choices.len > 1) {
            try m.ambiguities.append(try toValue(m.a_alloc, .{ .reference = i, .consumer = chosen, .alternatives = choices }));
        }
    }

    fn findCandidates(m: *Matcher, i: usize, kind: enum { identity, label, field }) ![]const usize {
        var out: std.ArrayList(usize) = .empty;
        for (m.b.nodes, 0..) |b, j| {
            if (m.used[j] or !m.b.painted[j]) continue;
            const same = switch (kind) {
                .identity => m.a.identity[i] != null and m.b.identity[j] != null and eq(m.a.identity[i].?, m.b.identity[j].?),
                .label => one(textField(b, "role"), &.{ "button", "link", "tab" }) and eq(m.a.names[i], m.b.names[j]),
                .field => eq(textField(m.a.nodes[i], "role"), textField(b, "role")) and eq(fieldType(m.a.nodes[i]), fieldType(b)),
            };
            if (same) try out.append(m.a_alloc, j);
        }
        return out.items;
    }

    fn fingerprint(m: *Matcher, s: Snapshot, i: usize, reference: bool) ![]const usize {
        var out: std.ArrayList(usize) = .empty;
        if (reference) {
            if (m.pairs[i] != null) try out.append(m.a_alloc, i);
        } else {
            for (m.pairs, 0..) |pair, k| {
                if (pair != null and pair.? == i) {
                    try out.append(m.a_alloc, k);
                    break;
                }
            }
        }
        for (s.children[i].items) |child| try out.appendSlice(m.a_alloc, try m.fingerprint(s, child, reference));
        return out.items;
    }

    fn run(alloc: std.mem.Allocator, a: Snapshot, b: Snapshot) !Matcher {
        var m: Matcher = .{
            .a_alloc = alloc,
            .a = a,
            .b = b,
            .pairs = try alloc.alloc(?usize, a.nodes.len),
            .used = try alloc.alloc(bool, b.nodes.len),
            .confidence = try alloc.alloc([]const u8, a.nodes.len),
            .ambiguities = std.json.Array.init(alloc),
        };
        @memset(m.pairs, null);
        @memset(m.used, false);
        @memset(m.confidence, "");

        var counts: std.StringHashMap(usize) = .init(alloc);
        for (a.identity, a.painted) |key, painted| if (key != null and painted) {
            const entry = try counts.getOrPut(key.?);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        };
        for (a.nodes, 0..) |_, i| {
            if (!a.painted[i] or a.identity[i] == null) continue;
            const candidates = try m.findCandidates(i, .identity);
            if (counts.get(a.identity[i].?).? == 1 and candidates.len == 1) try m.pick(i, candidates, "semantic");
        }
        for (a.nodes, 0..) |_, i| {
            if (m.pairs[i] != null or !a.painted[i] or a.identity[i] == null) continue;
            try m.pick(i, try m.findCandidates(i, .identity), "semantic");
        }
        for ([_]enum { label, field }{ .label, .field }) |mode| {
            var count: std.StringHashMap(usize) = .init(alloc);
            for (a.nodes, 0..) |n, i| {
                if (m.pairs[i] != null or !a.painted[i] or !one(textField(n, "role"), if (mode == .label) &.{ "button", "link", "tab" } else &.{ "textbox", "checkbox", "radio", "combobox", "slider" })) continue;
                const key = if (mode == .label) a.names[i] else try jsonAlloc(alloc, .{ textField(n, "role"), fieldType(n) });
                const entry = try count.getOrPut(key);
                if (!entry.found_existing) entry.value_ptr.* = 0;
                entry.value_ptr.* += 1;
            }
            for (a.nodes, 0..) |n, i| {
                if (m.pairs[i] != null or !a.painted[i] or !one(textField(n, "role"), if (mode == .label) &.{ "button", "link", "tab" } else &.{ "textbox", "checkbox", "radio", "combobox", "slider" })) continue;
                const key = if (mode == .label) a.names[i] else try jsonAlloc(alloc, .{ textField(n, "role"), fieldType(n) });
                if (count.get(key).? != 1) continue;
                const candidates = try m.findCandidates(i, if (mode == .label) .label else .field);
                if (candidates.len == 1) {
                    try m.pick(i, candidates, "semantic");
                    m.confidence[i] = if (mode == .label) "unique label; role/destination differs" else "unique field type; label differs";
                }
            }
        }
        var wrappers: std.StringHashMap(std.ArrayList(usize)) = .init(alloc);
        for (b.nodes, 0..) |node, j| {
            if (m.used[j] or !b.painted[j] or b.identity[j] != null) continue;
            const ids = try m.fingerprint(b, j, false);
            if (ids.len == 0) continue;
            const key = try jsonAlloc(alloc, .{ textField(node, "tag"), ids });
            const entry = try wrappers.getOrPut(key);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(alloc, j);
        }
        for (a.nodes, 0..) |node, i| {
            if (m.pairs[i] != null or !a.painted[i] or a.identity[i] != null) continue;
            const ids = try m.fingerprint(a, i, true);
            if (ids.len == 0) continue;
            const key = try jsonAlloc(alloc, .{ textField(node, "tag"), ids });
            var candidates: std.ArrayList(usize) = .empty;
            if (wrappers.get(key)) |bucket| for (bucket.items) |j| if (!m.used[j]) try candidates.append(alloc, j);
            try m.pick(i, candidates.items, "wrapper");
        }
        for (a.nodes, 0..) |node, i| {
            if (m.pairs[i] != null or !a.painted[i] or a.identity[i] != null) continue;
            var parent: ?usize = null;
            if (a.parents[i]) |p| {
                parent = m.pairs[p] orelse continue;
            }
            var candidates: std.ArrayList(usize) = .empty;
            for (b.nodes, 0..) |other, j| {
                if (!m.used[j] and b.painted[j] and b.identity[j] == null and b.parents[j] == parent and eq(textField(node, "tag"), textField(other, "tag"))) {
                    try candidates.append(alloc, j);
                }
            }
            try m.pick(i, candidates.items, "wrapper");
        }
        return m;
    }
};

fn fieldType(node: Value) []const u8 {
    const v = get(get(node, "attrs"), "type");
    return if (v == .null) "text" else str(v);
}

fn category(key: []const u8) []const u8 {
    if (std.mem.startsWith(u8, key, "--")) return "css tokens (informational)";
    if (one(key, &.{ "color", "background-color", "fill", "stroke" }) or std.mem.startsWith(u8, key, "background")) return "color/background";
    for ([_][]const u8{ "font", "line-height", "letter-spacing", "text-", "word-", "white-space" }) |prefix| if (std.mem.startsWith(u8, key, prefix)) return "typography";
    for ([_][]const u8{ "padding", "margin", "gap", "row-gap", "column-gap" }) |prefix| if (std.mem.startsWith(u8, key, prefix)) return "spacing";
    if (std.mem.startsWith(u8, key, "border") or std.mem.startsWith(u8, key, "outline")) return "border/focus";
    if (std.mem.indexOf(u8, key, "shadow") != null or one(key, &.{ "filter", "opacity", "mix-blend-mode" })) return "effects";
    return "layout/other";
}

fn meaningful(node: Value) bool {
    if (one(textField(node, "role"), &controls) or one(textField(node, "role"), &.{ "heading", "img", "columnheader", "cell" })) return true;
    const text = textField(node, "text");
    for (text, 0..) |b, i| if (std.ascii.isAlphanumeric(b) and i + 1 < text.len and std.ascii.isAlphanumeric(text[i + 1])) return true;
    return false;
}

fn normalizedObject(a: std.mem.Allocator, v: Value, attributes: bool, options: Options) !Value {
    var out = emptyObject();
    if (v == .object) {
        var it = v.object.iterator();
        while (it.next()) |entry| {
            if (attributes and one(entry.key_ptr.*, &.{ "aria-controls", "aria-labelledby", "aria-describedby" })) continue;
            try setField(a, &out, entry.key_ptr.*, try normalizeValue(a, entry.value_ptr.*, options));
        }
    }
    return out;
}

fn pseudo(a: std.mem.Allocator, s: Snapshot, node: Value) !Value {
    var out = emptyObject();
    const raw = get(node, "pseudo");
    if (raw == .object) {
        var it = raw.object.iterator();
        while (it.next()) |entry| {
            try setField(a, &out, entry.key_ptr.*, try toValue(a, .{
                .content = get(entry.value_ptr.*, "content"),
                .style = try s.resolveStyle(entry.value_ptr.*),
            }));
        }
    }
    return out;
}

fn compareEncoded(scratch: std.mem.Allocator, raw_a: Value, raw_b: Value, options: Options) ![]u8 {
    const a = try Snapshot.init(scratch, raw_a, options);
    const b = try Snapshot.init(scratch, raw_b, options);
    const m = try Matcher.run(scratch, a, b);

    var changes = std.json.Array.init(scratch);
    var categories = emptyObject();
    var properties = emptyObject();
    var matched: usize = 0;
    var paint_changed: usize = 0;

    for (m.pairs, 0..) |pair, i| {
        const j = pair orelse continue;
        matched += 1;
        const x = a.nodes[i];
        const y = b.nodes[j];
        var diff = emptyObject();
        var geometry = emptyObject();
        inline for (.{ "x", "y", "width", "height" }) |key| {
            const vx = get(get(x, "box"), key);
            const vy = get(get(y, "box"), key);
            if (@abs(numeric(vx) - numeric(vy)) > 0.01) try setField(scratch, &geometry, key, try toValue(scratch, .{ vx, vy }));
        }
        if (geometry.object.count() > 0) {
            try setField(scratch, &diff, "geometry", geometry);
            try incField(scratch, &categories, "geometry");
        }

        const sx = try a.resolveStyle(x);
        const sy = try b.resolveStyle(y);
        var css = emptyObject();
        var keys: std.StringHashMap(void) = .init(scratch);
        if (sx == .object) for (sx.object.keys()) |key| try keys.put(key, {});
        if (sy == .object) for (sy.object.keys()) |key| try keys.put(key, {});
        var keylist: std.ArrayList([]const u8) = .empty;
        var it = keys.keyIterator();
        while (it.next()) |key| try keylist.append(scratch, key.*);
        std.mem.sort([]const u8, keylist.items, {}, less);
        var cats: std.StringHashMap(void) = .init(scratch);
        for (keylist.items) |key| {
            const vx = get(sx, key);
            const vy = get(sy, key);
            if (!valueEql(vx, vy) and !valueEql(try normalizeValue(scratch, vx, options), try normalizeValue(scratch, vy, options))) {
                try setField(scratch, &css, key, try toValue(scratch, .{ vx, vy }));
                try incField(scratch, &properties, key);
                try cats.put(category(key), {});
            }
        }
        if (css.object.count() > 0) {
            try setField(scratch, &diff, "css", css);
            var cit = cats.keyIterator();
            while (cit.next()) |key| try incField(scratch, &categories, key.*);
        }

        inline for (.{ "role", "tag", "name", "text", "value", "checked", "disabled", "heading", "focused", "image", "icon", "relationships" }) |key| {
            if (!(eq(key, "name") and eq(a.names[i], b.names[j]))) {
                const vx = if (eq(key, "image")) try normalizedObject(scratch, get(x, key), false, options) else get(x, key);
                const vy = if (eq(key, "image")) try normalizedObject(scratch, get(y, key), false, options) else get(y, key);
                if (!valueEql(vx, vy)) {
                    try setField(scratch, &diff, key, try toValue(scratch, .{ vx, vy }));
                    try incField(scratch, &categories, "content/semantics");
                }
            }
        }

        const ax = try normalizedObject(scratch, get(x, "attrs"), true, options);
        const ay = try normalizedObject(scratch, get(y, "attrs"), true, options);
        if (!valueEql(ax, ay)) {
            try setField(scratch, &diff, "attributes", try toValue(scratch, .{ ax, ay }));
            try incField(scratch, &categories, "control/accessibility attributes");
        }

        if (!valueEql(get(x, "pseudo"), get(y, "pseudo"))) {
            const px = try pseudo(scratch, a, x);
            const py = try pseudo(scratch, b, y);
            if (!valueEql(px, py)) {
                try setField(scratch, &diff, "pseudo", try toValue(scratch, .{ px, py }));
                try incField(scratch, &categories, "pseudo-elements");
            }
        }

        if (diff.object.count() > 0) {
            var relevant = diff.object.count() > 1 or !diff.object.contains("css");
            for (css.object.keys()) |key| if (!std.mem.startsWith(u8, key, "--")) {
                relevant = true;
                break;
            };
            if (relevant) paint_changed += 1;
            try changes.append(try toValue(scratch, .{
                .reference = i,
                .consumer = j,
                .confidence = m.confidence[i],
                .differences = diff,
            }));
        }
    }

    var missing: std.ArrayList(usize) = .empty;
    var extra: std.ArrayList(usize) = .empty;
    var semantic_missing: std.ArrayList(usize) = .empty;
    var semantic_extra: std.ArrayList(usize) = .empty;
    var missing_controls: std.ArrayList(usize) = .empty;
    var extra_controls: std.ArrayList(usize) = .empty;
    var top_missing: std.ArrayList(usize) = .empty;
    var top_extra: std.ArrayList(usize) = .empty;
    var painted_a: usize = 0;
    var painted_b: usize = 0;

    for (a.nodes, 0..) |node, i| {
        if (a.painted[i]) painted_a += 1;
        if (!a.painted[i] or m.pairs[i] != null) continue;
        try missing.append(scratch, i);
        if (meaningful(node)) try semantic_missing.append(scratch, i);
        if (one(textField(node, "role"), &controls)) try missing_controls.append(scratch, i);
        if (a.parents[i] == null or !a.painted[a.parents[i].?] or m.pairs[a.parents[i].?] != null) try top_missing.append(scratch, i);
    }
    for (b.nodes, 0..) |node, i| {
        if (b.painted[i]) painted_b += 1;
        if (!b.painted[i] or m.used[i]) continue;
        try extra.append(scratch, i);
        if (meaningful(node)) try semantic_extra.append(scratch, i);
        if (one(textField(node, "role"), &controls)) try extra_controls.append(scratch, i);
        if (b.parents[i] == null or !b.painted[b.parents[i].?] or m.used[b.parents[i].?]) try top_extra.append(scratch, i);
    }

    return jsonAlloc(scratch, .{
        .referenceElements = a.nodes.len,
        .consumerElements = b.nodes.len,
        .referencePainted = painted_a,
        .consumerPainted = painted_b,
        .matched = matched,
        .changed = changes.items.len,
        .paintRelevantChanged = paint_changed,
        .informationOnlyChanged = changes.items.len - paint_changed,
        .missing = missing.items,
        .extra = extra.items,
        .semanticMissing = semantic_missing.items,
        .semanticExtra = semantic_extra.items,
        .missingControls = missing_controls.items,
        .extraControls = extra_controls.items,
        .ambiguities = m.ambiguities.items,
        .categories = categories,
        .properties = properties,
        .changes = changes.items,
        .missingTopLevel = top_missing.items,
        .extraTopLevel = top_extra.items,
        .exactSnapshotEquivalent = changes.items.len == 0 and missing.items.len == 0 and extra.items.len == 0,
    });
}

/// Compare two parsed DOM/CSS observation snapshots. Returns an owned `Parsed`
/// JSON report whose memory is released by calling `result.deinit()`.
pub fn compare(allocator: std.mem.Allocator, reference_json: Value, consumer_json: Value, options: Options) !Parsed {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const encoded = try compareEncoded(scratch.allocator(), reference_json, consumer_json, options);
    return std.json.parseFromSlice(Value, allocator, encoded, .{ .allocate = .alloc_always });
}

/// Arena-allocated variant of `compare` for callers that already own an arena.
pub fn compareLeaky(arena: std.mem.Allocator, reference_json: Value, consumer_json: Value, options: Options) !Value {
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    const encoded = try compareEncoded(scratch.allocator(), reference_json, consumer_json, options);
    return parseLeaky(arena, encoded);
}

/// Parse two raw JSON snapshot byte slices and compare them. Caller releases
/// the returned report with `result.deinit()`.
pub fn compareBytes(allocator: std.mem.Allocator, reference_bytes: []const u8, consumer_bytes: []const u8, options: Options) !Parsed {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const s = scratch.allocator();
    const raw_a = try parseLeaky(s, reference_bytes);
    const raw_b = try parseLeaky(s, consumer_bytes);
    const encoded = try compareEncoded(s, raw_a, raw_b, options);
    return std.json.parseFromSlice(Value, allocator, encoded, .{ .allocate = .alloc_always });
}

test "normalizeUrlText strips loopback origins and caller-supplied local_hosts only" {
    const t = std.testing;

    const loopback = try normalizeUrlText(t.allocator, "http://127.0.0.1:5173/pricing", .{});
    defer t.allocator.free(loopback);
    try t.expectEqualStrings("/pricing", loopback);

    const localhost_css = try normalizeUrlText(t.allocator, "url(\"http://localhost:8080/assets/hero.png\")", .{});
    defer t.allocator.free(localhost_css);
    try t.expectEqualStrings("url(\"/assets/hero.png\")", localhost_css);

    const bad_port = try normalizeUrlText(t.allocator, "http://localhost:abc/pricing", .{});
    defer t.allocator.free(bad_port);
    try t.expectEqualStrings("http://localhost:abc/pricing", bad_port);

    const empty_port = try normalizeUrlText(t.allocator, "http://localhost:/pricing", .{});
    defer t.allocator.free(empty_port);
    try t.expectEqualStrings("http://localhost:/pricing", empty_port);

    // Without local_hosts configured, external domains stay intact.
    const untouched = try normalizeUrlText(t.allocator, "https://example.com/pricing", .{});
    defer t.allocator.free(untouched);
    try t.expectEqualStrings("https://example.com/pricing", untouched);

    // With local_hosts configured, matching domains are stripped cleanly.
    const stripped = try normalizeUrlText(t.allocator, "https://www.example.com/pricing", .{
        .local_hosts = &.{ "example.com", "www.example.com" },
    });
    defer t.allocator.free(stripped);
    try t.expectEqualStrings("/pricing", stripped);
}
