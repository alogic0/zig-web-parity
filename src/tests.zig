const std = @import("std");
const wp = @import("web_parity");

const t = std.testing;
const V = std.json.Value;

fn get(v: V, key: []const u8) V {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}

fn arr(v: V) []const V {
    return if (v == .array) v.array.items else &.{};
}

fn num(v: V) i64 {
    return switch (v) {
        .integer => v.integer,
        .float => @intFromFloat(v.float),
        else => 0,
    };
}

fn yes(v: V) bool {
    return v == .bool and v.bool;
}

fn str(v: V) []const u8 {
    return if (v == .string) v.string else "";
}

fn parseLeaky(a: std.mem.Allocator, bytes: []const u8) !V {
    return std.json.parseFromSliceLeaky(V, a, bytes, .{ .allocate = .alloc_always });
}

fn jsonAlloc(a: std.mem.Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

fn put(a: std.mem.Allocator, v: *V, key: []const u8, value: anytype) !void {
    try v.object.put(a, key, try parseLeaky(a, try jsonAlloc(a, value)));
}

fn clone(a: std.mem.Allocator, value: V) !V {
    return parseLeaky(a, try jsonAlloc(a, value));
}

fn fixture(a: std.mem.Allocator) !V {
    var nodes = std.json.Array.init(a);
    const empty_obj: V = .{ .object = .empty };
    inline for (.{
        .{ "main", "main", "", "" },
        .{ "h1", "heading", "Profile", "Profile" },
        .{ "button", "button", "Save", "Save" },
        .{ "button", "button", "Save", "Save" },
        .{ "img", "img", "Logo", "" },
    }, 0..) |row, i| {
        try nodes.append(try parseLeaky(a, try jsonAlloc(a, .{
            .index = i,
            .parent = if (i == 0) @as(?u8, null) else 0,
            .tag = row[0],
            .role = row[1],
            .name = row[2],
            .text = row[3],
            .attrs = empty_obj,
            .box = .{ .x = 0, .y = i * 50, .width = 120, .height = 40 },
            .style = 0,
            .pseudo = empty_obj,
            .value = @as(?u8, null),
            .checked = @as(?u8, null),
            .disabled = @as(?u8, null),
            .focused = false,
            .heading = if (i == 1) @as(?u8, 1) else null,
            .image = @as(?u8, null),
            .icon = @as(?u8, null),
        })));
    }
    return parseLeaky(a, try jsonAlloc(a, .{
        .nodes = nodes.items,
        .styles = .{.{ .color = "rgb(0, 0, 0)", .padding = "8px" }},
    }));
}

test "pixel fixture PNGs verify exact match, near delta, continuation tiles, and white padding" {
    const red = "testdata/pixels/red.png";
    const near = "testdata/pixels/near.png";
    const far = "testdata/pixels/far.png";

    const identical = try wp.pixel.compare(t.io, &.{red}, &.{red});
    try t.expectEqual(@as(usize, 0), identical.differentPixels);
    try t.expectEqual(@as(f64, 0), identical.differentFraction);
    try t.expectEqual(@as(f64, 0), identical.channelDifferenceAtLeast16);

    const small = try wp.pixel.compare(t.io, &.{red}, &.{near});
    try t.expectEqual(@as(usize, 4), small.differentPixels);
    try t.expectEqual(@as(f64, 0), small.channelDifferenceAtLeast16);

    const tiles = try wp.pixel.compare(t.io, &.{ red, far }, &.{far});
    try t.expectEqual(wp.pixel.Size{ 2, 4 }, tiles.unionSize);
    try t.expectEqual(@as(usize, 6), tiles.differentPixels);
    try t.expectEqual(@as(f64, 0.75), tiles.channelDifferenceAtLeast16);
    try t.expectEqualStrings("white; no masks or image resizing", tiles.padding);
}

test "element matching regression suite ported from element_tests.zig" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const base = try fixture(a);

    // 1. Exact snapshot equivalence on identical fixture.
    {
        const b = try clone(a, base);
        var res = try wp.element.compare(t.allocator, base, b, .{});
        defer res.deinit();
        const d = res.value;
        try t.expectEqual(@as(i64, 5), num(get(d, "matched")));
        try t.expectEqual(@as(i64, 0), num(get(d, "changed")));
        try t.expectEqual(@as(usize, 0), arr(get(d, "missing")).len);
        try t.expectEqual(@as(usize, 0), arr(get(d, "extra")).len);
        try t.expect(yes(get(d, "exactSnapshotEquivalent")));
    }

    // 2. Geometry + CSS property change detected and marked non-equivalent.
    {
        const b = try clone(a, base);
        try put(a, get(b, "nodes").array.items[1].object.getPtr("box").?, "y", 114);
        try put(a, &get(b, "styles").array.items[0], "color", "red");
        var res = try wp.element.compare(t.allocator, base, b, .{});
        defer res.deinit();
        const d = res.value;
        try t.expect(get(get(d, "properties"), "color") != .null);
        try t.expect(!yes(get(d, "exactSnapshotEquivalent")));
        try t.expectEqual(@as(i64, 1), num(get(get(d, "categories"), "geometry")));
    }

    // 3. Semantic button label change produces semanticMissing and semanticExtra.
    {
        const b = try clone(a, base);
        try put(a, &get(b, "nodes").array.items[2], "name", "Delete");
        try put(a, &get(b, "nodes").array.items[2], "text", "Delete");
        var res = try wp.element.compare(t.allocator, base, b, .{});
        defer res.deinit();
        const d = res.value;
        try t.expectEqual(@as(usize, 1), arr(get(d, "semanticMissing")).len);
        try t.expectEqual(@as(usize, 1), arr(get(d, "semanticExtra")).len);
    }

    // 4. Interned styles (styleProperties + styleValues + index table) decode identically.
    {
        var b = try clone(a, base);
        try put(a, &b, "styleProperties", .{ "color", "padding" });
        try put(a, &b, "styleValues", .{ "rgb(0, 0, 0)", "8px" });
        try put(a, &b, "styles", .{.{ 0, 1 }});
        var res = try wp.element.compare(t.allocator, base, b, .{});
        defer res.deinit();
        try t.expectEqual(@as(i64, 0), num(get(res.value, "changed")));
        try t.expect(yes(get(res.value, "exactSnapshotEquivalent")));
    }

    // 5. Opacity 0 marks node unpainted and exposes the counterpart as an extra control.
    {
        const transparent = try clone(a, base);
        try transparent.object.getPtr("styles").?.array.append(try parseLeaky(a, "{\"opacity\":\"0\"}"));
        try put(a, &get(transparent, "nodes").array.items[2], "style", 1);
        var res = try wp.element.compare(t.allocator, transparent, base, .{});
        defer res.deinit();
        const d = res.value;
        try t.expectEqual(@as(i64, 4), num(get(d, "referencePainted")));
        try t.expectEqual(@as(usize, 1), arr(get(d, "extraControls")).len);
    }

    // 6. Ancestor overflow-x clipping marks out-of-bounds child unpainted.
    {
        const clipped = try clone(a, base);
        try clipped.object.getPtr("styles").?.array.append(try parseLeaky(a, "{\"overflow-x\":\"hidden\",\"overflow-y\":\"visible\"}"));
        try put(a, &get(clipped, "nodes").array.items[0], "style", 1);
        try put(a, get(clipped, "nodes").array.items[2].object.getPtr("box").?, "x", 500);
        var res = try wp.element.compare(t.allocator, clipped, base, .{});
        defer res.deinit();
        const d = res.value;
        try t.expectEqual(@as(i64, 4), num(get(d, "referencePainted")));
        try t.expectEqual(@as(i64, 5), num(get(d, "referenceElements")));
    }

    // 7. Trailing disclosure marker matches the same control while surfacing raw text delta.
    {
        const disclosure = try clone(a, base);
        const b = try clone(a, base);
        try put(a, &get(disclosure, "nodes").array.items[2], "name", "More ▾");
        try put(a, &get(disclosure, "nodes").array.items[2], "text", "More ▾");
        try put(a, &get(b, "nodes").array.items[2], "name", "More");
        try put(a, &get(b, "nodes").array.items[2], "text", "More");
        var res = try wp.element.compare(t.allocator, disclosure, b, .{});
        defer res.deinit();
        const d = res.value;
        try t.expectEqual(@as(i64, 5), num(get(d, "matched")));
        try t.expectEqual(@as(usize, 0), arr(get(d, "missingControls")).len);
        try t.expect(num(get(d, "changed")) > 0);
    }

    // 8. Unicode case folding and disclosure label normalization.
    {
        const n1 = try wp.casefold.normalName(t.allocator, "click/How does this work? ▾");
        defer t.allocator.free(n1);
        const n2 = try wp.casefold.normalName(t.allocator, "click/How does this work?");
        defer t.allocator.free(n2);
        try t.expectEqualStrings(n2, n1);

        const del = try wp.casefold.normalName(t.allocator, "click/Delete");
        defer t.allocator.free(del);
        const sav = try wp.casefold.normalName(t.allocator, "click/Save");
        defer t.allocator.free(sav);
        try t.expect(!std.mem.eql(u8, del, sav));

        const uni = try wp.casefold.normalName(t.allocator, " Straße Σ ▾ ");
        defer t.allocator.free(uni);
        try t.expectEqualStrings("strasse σ", uni);

        const cf1 = try wp.casefold.caseFold(t.allocator, " More ▾ ");
        defer t.allocator.free(cf1);
        try t.expectEqualStrings("more ▾", cf1);

        const cf2 = try wp.casefold.caseFold(t.allocator, "A");
        defer t.allocator.free(cf2);
        try t.expectEqualStrings("a", cf2);
    }
}

test "element comparison local_hosts replaces hardcoded site origins" {
    const ref_bytes =
        \\{
        \\  "nodes": [
        \\    {
        \\      "index": 0, "parent": null, "tag": "a", "role": "link",
        \\      "name": "Pricing", "text": "Pricing",
        \\      "attrs": { "href": "https://example.org/pricing" },
        \\      "box": { "x": 10, "y": 10, "width": 80, "height": 24 },
        \\      "style": 0, "pseudo": {},
        \\      "value": null, "checked": null, "disabled": null,
        \\      "focused": false, "heading": null, "image": null, "icon": null
        \\    }
        \\  ],
        \\  "styles": [ { "background-image": "url(\"https://www.example.org/bg.png\")" } ]
        \\}
    ;
    const con_bytes =
        \\{
        \\  "nodes": [
        \\    {
        \\      "index": 0, "parent": null, "tag": "a", "role": "link",
        \\      "name": "Pricing", "text": "Pricing",
        \\      "attrs": { "href": "http://127.0.0.1:5173/pricing" },
        \\      "box": { "x": 10, "y": 10, "width": 80, "height": 24 },
        \\      "style": 0, "pseudo": {},
        \\      "value": null, "checked": null, "disabled": null,
        \\      "focused": false, "heading": null, "image": null, "icon": null
        \\    }
        \\  ],
        \\  "styles": [ { "background-image": "url(\"http://localhost:8080/bg.png\")" } ]
        \\}
    ;

    // Default options do NOT strip example.org.
    {
        var res = try wp.element.compareBytes(t.allocator, ref_bytes, con_bytes, .{});
        defer res.deinit();
        const d = res.value;
        try t.expectEqual(@as(i64, 1), num(get(d, "matched")));
        try t.expectEqual(@as(i64, 1), num(get(d, "changed")));
        try t.expect(!yes(get(d, "exactSnapshotEquivalent")));
        const change0 = arr(get(d, "changes"))[0];
        try t.expectEqualStrings("unique label; role/destination differs", str(get(change0, "confidence")));
    }

    // Passing local_hosts normalizes both href and CSS url(...) identically.
    {
        var res = try wp.element.compareBytes(t.allocator, ref_bytes, con_bytes, .{
            .local_hosts = &.{ "example.org", "www.example.org" },
        });
        defer res.deinit();
        const d = res.value;
        try t.expectEqual(@as(i64, 1), num(get(d, "matched")));
        try t.expectEqual(@as(i64, 0), num(get(d, "changed")));
        try t.expect(yes(get(d, "exactSnapshotEquivalent")));
    }
}

test "element comparison classifies CSS tokens, details visibility, aria refs, and malformed snapshots" {
    // CSS custom properties alone are information-only, not paint-relevant.
    const ref_token =
        \\{
        \\  "nodes": [
        \\    {
        \\      "index": 0, "parent": null, "tag": "div", "role": "region",
        \\      "name": "Box", "text": "Hello",
        \\      "attrs": { "aria-controls": "id-1", "data-kind": "card" },
        \\      "box": { "x": 0, "y": 0, "width": 100, "height": 50 },
        \\      "style": 0, "pseudo": {},
        \\      "value": null, "checked": null, "disabled": null,
        \\      "focused": false, "heading": null, "image": null, "icon": null
        \\    }
        \\  ],
        \\  "styles": [ { "--brand": "#111", "color": "rgb(0, 0, 0)" } ]
        \\}
    ;
    const con_token =
        \\{
        \\  "nodes": [
        \\    {
        \\      "index": 0, "parent": null, "tag": "div", "role": "region",
        \\      "name": "Box", "text": "Hello",
        \\      "attrs": { "aria-controls": "id-999", "data-kind": "card" },
        \\      "box": { "x": 0, "y": 0, "width": 100, "height": 50 },
        \\      "style": 0, "pseudo": {},
        \\      "value": null, "checked": null, "disabled": null,
        \\      "focused": false, "heading": null, "image": null, "icon": null
        \\    }
        \\  ],
        \\  "styles": [ { "--brand": "#222", "color": "rgb(0, 0, 0)" } ]
        \\}
    ;
    {
        var res = try wp.element.compareBytes(t.allocator, ref_token, con_token, .{});
        defer res.deinit();
        const d = res.value;
        try t.expectEqual(@as(i64, 1), num(get(d, "changed")));
        try t.expectEqual(@as(i64, 0), num(get(d, "paintRelevantChanged")));
        try t.expectEqual(@as(i64, 1), num(get(d, "informationOnlyChanged")));
        try t.expectEqual(@as(i64, 1), num(get(get(d, "categories"), "css tokens (informational)")));
        // aria-controls difference is ignored.
        try t.expect(get(get(d, "categories"), "control/accessibility attributes") == .null);
    }

    // Closed <details> hides non-<summary> body children from painted elements.
    const closed_details =
        \\{
        \\  "nodes": [
        \\    { "index": 0, "parent": null, "tag": "details", "role": "group", "name": "", "text": "", "attrs": {}, "box": { "x": 0, "y": 0, "width": 200, "height": 30 }, "style": 0, "pseudo": {} },
        \\    { "index": 1, "parent": 0, "tag": "summary", "role": "button", "name": "More", "text": "More", "attrs": {}, "box": { "x": 0, "y": 0, "width": 200, "height": 30 }, "style": 0, "pseudo": {} },
        \\    { "index": 2, "parent": 0, "tag": "p", "role": "paragraph", "name": "Hidden body", "text": "Hidden body", "attrs": {}, "box": { "x": 0, "y": 30, "width": 200, "height": 20 }, "style": 0, "pseudo": {} }
        \\  ],
        \\  "styles": [ {} ]
        \\}
    ;
    const open_details =
        \\{
        \\  "nodes": [
        \\    { "index": 0, "parent": null, "tag": "details", "role": "group", "name": "", "text": "", "attrs": { "open": "" }, "box": { "x": 0, "y": 0, "width": 200, "height": 50 }, "style": 0, "pseudo": {} },
        \\    { "index": 1, "parent": 0, "tag": "summary", "role": "button", "name": "More", "text": "More", "attrs": {}, "box": { "x": 0, "y": 0, "width": 200, "height": 30 }, "style": 0, "pseudo": {} },
        \\    { "index": 2, "parent": 0, "tag": "p", "role": "paragraph", "name": "Hidden body", "text": "Hidden body", "attrs": {}, "box": { "x": 0, "y": 30, "width": 200, "height": 20 }, "style": 0, "pseudo": {} }
        \\  ],
        \\  "styles": [ {} ]
        \\}
    ;
    {
        var res = try wp.element.compareBytes(t.allocator, closed_details, open_details, .{});
        defer res.deinit();
        try t.expectEqual(@as(i64, 2), num(get(res.value, "referencePainted")));
        try t.expectEqual(@as(i64, 3), num(get(res.value, "consumerPainted")));
    }

    // Invalid parent, invalid node index, and invalid style index return explicit errors.
    const bad_index =
        \\{"nodes":[{"index":1,"parent":null,"tag":"div","role":"","name":"","text":"","attrs":{},"box":{"x":0,"y":0,"width":10,"height":10},"style":0,"pseudo":{}}],"styles":[{}]}
    ;
    const bad_parent =
        \\{"nodes":[{"index":0,"parent":0,"tag":"div","role":"","name":"","text":"","attrs":{},"box":{"x":0,"y":0,"width":10,"height":10},"style":0,"pseudo":{}}],"styles":[{}]}
    ;
    const bad_style =
        \\{"nodes":[{"index":0,"parent":null,"tag":"div","role":"","name":"","text":"","attrs":{},"box":{"x":0,"y":0,"width":10,"height":10},"style":5,"pseudo":{}}],"styles":[{}]}
    ;
    try t.expectError(error.InvalidNodeIndex, wp.element.compareBytes(t.allocator, bad_index, bad_index, .{}));
    try t.expectError(error.InvalidSnapshotParent, wp.element.compareBytes(t.allocator, bad_parent, bad_parent, .{}));
    try t.expectError(error.InvalidStyleIndex, wp.element.compareBytes(t.allocator, bad_style, bad_style, .{}));
}

test "capture receipt lifecycle ported from capture_receipt_tests.zig" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = std.Io.Dir.cwd();

    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const stem = "r002-desktop-consumer";
    const key1 = wp.receipt.sha256Hex("route=/guide;viewport=desktop;mode=empty;states=false;build=v1");
    const key_moved = wp.receipt.sha256Hex("route=/new-guide;viewport=desktop;mode=empty;states=false;build=v1");
    const key_populated = wp.receipt.sha256Hex("route=/guide;viewport=desktop;mode=populated;states=false;build=v1");
    const key_states = wp.receipt.sha256Hex("route=/guide;viewport=desktop;mode=empty;states=true;build=v1");
    const key_rebuilt = wp.receipt.sha256Hex("route=/guide;viewport=desktop;mode=empty;states=false;build=v2");

    const marker = try std.fmt.allocPrint(t.allocator, "{s}/{s}-result.json", .{ root, stem });
    defer t.allocator.free(marker);

    // Partial or corrupted JSON marker is not reusable.
    try cwd.writeFile(t.io, .{ .sub_path = marker, .data = "{\"ready\":true}" });
    try t.expect(!try wp.receipt.reusable(t.allocator, t.io, root, stem, &key1));
    try cwd.writeFile(t.io, .{ .sub_path = marker, .data = "{" });
    try t.expect(!try wp.receipt.reusable(t.allocator, t.io, root, stem, &key1));

    var result = try parseLeaky(a, try jsonAlloc(a, .{
        .captureKey = &key1,
        .ready = true,
        .stable = false,
    }));

    var files = wp.receipt.Files.init(t.allocator, t.io, root);
    defer files.deinit();
    for ([_][]const u8{ ".json", ".png", "-full.png" }) |suffix| {
        try cwd.writeFile(t.io, .{ .sub_path = try files.path(stem, suffix), .data = "data" });
    }

    // Unstable capture publishes but is not reusable.
    try files.publish(stem, result);
    try t.expect(!try wp.receipt.reusable(t.allocator, t.io, root, stem, &key1));

    // Marking stable makes the capture reusable only for its exact key.
    try put(a, &result, "stable", true);
    try files.publish(stem, result);
    try t.expect(try wp.receipt.reusable(t.allocator, t.io, root, stem, &key1));
    try t.expect(!try wp.receipt.reusable(t.allocator, t.io, root, stem, &key_moved));
    try t.expect(!try wp.receipt.reusable(t.allocator, t.io, root, stem, &key_populated));
    try t.expect(!try wp.receipt.reusable(t.allocator, t.io, root, stem, &key_states));
    try t.expect(!try wp.receipt.reusable(t.allocator, t.io, root, stem, &key_rebuilt));

    // Invalidate removes receipt marker, and missing state tile aborts atomic publication.
    try wp.receipt.invalidate(t.allocator, t.io, root, stem);
    try put(a, &result, "captureKey", &key_states);
    const state_index = try files.path(stem, "-states.json");
    const tile = try files.path(stem, "-state01-tile1.png");
    try cwd.writeFile(t.io, .{ .sub_path = state_index, .data = "index" });
    try t.expect(!try wp.receipt.reusable(t.allocator, t.io, root, stem, &key1));
    try t.expectError(error.FileNotFound, files.publish(stem, result));
    try t.expectError(error.FileNotFound, cwd.access(t.io, marker, .{}));

    // Once the missing tile exists, publication succeeds and becomes reusable.
    try cwd.writeFile(t.io, .{ .sub_path = tile, .data = "tile" });
    try files.publish(stem, result);
    try t.expect(try wp.receipt.reusable(t.allocator, t.io, root, stem, &key_states));

    // Modifying byte size or deleting a recorded artifact invalidates reusability.
    try cwd.writeFile(t.io, .{ .sub_path = tile, .data = "t" });
    try t.expect(!try wp.receipt.reusable(t.allocator, t.io, root, stem, &key_states));
    try cwd.deleteFile(t.io, tile);
    try t.expect(!try wp.receipt.reusable(t.allocator, t.io, root, stem, &key_states));

    // Final invalidation deletes both -result.json and -states.json.
    try wp.receipt.invalidate(t.allocator, t.io, root, stem);
    try t.expectError(error.FileNotFound, cwd.access(t.io, marker, .{}));
    try t.expectError(error.FileNotFound, cwd.access(t.io, state_index, .{}));
}

test "element comparison covers field fallback, wrapper fingerprints, pseudo elements, icons, and compareLeaky" {
    const ref_bytes =
        \\{
        \\  "nodes": [
        \\    { "index": 0, "parent": null, "tag": "section", "role": "region", "name": "", "text": "", "attrs": {}, "box": { "x": 0, "y": 0, "width": 300, "height": 200 }, "style": 0, "pseudo": {} },
        \\    { "index": 1, "parent": 0, "tag": "div", "role": "generic", "name": "", "text": "", "attrs": {}, "box": { "x": 0, "y": 0, "width": 300, "height": 100 }, "style": 0, "pseudo": {} },
        \\    { "index": 2, "parent": 1, "tag": "input", "role": "textbox", "name": "Email", "text": "", "attrs": { "type": "email" }, "box": { "x": 10, "y": 10, "width": 200, "height": 32 }, "style": 0, "pseudo": {} },
        \\    { "index": 3, "parent": 1, "tag": "svg", "role": "", "name": "", "text": "", "attrs": {}, "box": { "x": 10, "y": 50, "width": 16, "height": 16 }, "style": 0, "pseudo": {}, "icon": { "b": 2, "a": 1 } },
        \\    { "index": 4, "parent": 0, "tag": "span", "role": "", "name": "", "text": "Badge", "attrs": {}, "box": { "x": 10, "y": 120, "width": 60, "height": 20 }, "style": 0, "pseudo": { "::before": { "content": "\"*\"", "style": 0 } } }
        \\  ],
        \\  "styles": [ { "color": "rgb(0, 0, 0)" }, { "color": "rgb(255, 0, 0)" } ]
        \\}
    ;
    const con_bytes =
        \\{
        \\  "nodes": [
        \\    { "index": 0, "parent": null, "tag": "section", "role": "region", "name": "", "text": "", "attrs": {}, "box": { "x": 0, "y": 0, "width": 300, "height": 200 }, "style": 0, "pseudo": {} },
        \\    { "index": 1, "parent": 0, "tag": "div", "role": "generic", "name": "", "text": "", "attrs": {}, "box": { "x": 0, "y": 0, "width": 300, "height": 100 }, "style": 0, "pseudo": {} },
        \\    { "index": 2, "parent": 1, "tag": "input", "role": "textbox", "name": "Work Email", "text": "", "attrs": { "type": "email" }, "box": { "x": 10, "y": 10, "width": 200, "height": 32 }, "style": 0, "pseudo": {} },
        \\    { "index": 3, "parent": 1, "tag": "svg", "role": "", "name": "", "text": "", "attrs": {}, "box": { "x": 10, "y": 50, "width": 16, "height": 16 }, "style": 0, "pseudo": {}, "icon": { "a": 1, "b": 2 } },
        \\    { "index": 4, "parent": 0, "tag": "span", "role": "", "name": "", "text": "Badge", "attrs": {}, "box": { "x": 10, "y": 120, "width": 60, "height": 20 }, "style": 0, "pseudo": { "::before": { "content": "\"*\"", "style": 1 } } }
        \\  ],
        \\  "styles": [ { "color": "rgb(0, 0, 0)" }, { "color": "rgb(255, 0, 0)" } ]
        \\}
    ;

    var res = try wp.element.compareBytes(t.allocator, ref_bytes, con_bytes, .{});
    defer res.deinit();
    const d = res.value;
    // All 5 nodes match: input by unique field type, svg by canonicalized icon, wrappers by fingerprint, span by text.
    try t.expectEqual(@as(i64, 5), num(get(d, "matched")));
    try t.expectEqual(@as(usize, 0), arr(get(d, "missing")).len);
    try t.expectEqual(@as(usize, 0), arr(get(d, "extra")).len);
    // Changes occur on node 2 (name differs, matched by field type) and node 4 (pseudo style differs); icon (node 3) is identical!
    try t.expectEqual(@as(i64, 2), num(get(d, "changed")));
    try t.expectEqual(@as(i64, 1), num(get(get(d, "categories"), "pseudo-elements")));
    const changes = arr(get(d, "changes"));
    try t.expectEqual(@as(i64, 2), num(get(changes[0], "reference")));
    try t.expectEqualStrings("unique field type; label differs", str(get(changes[0], "confidence")));
    try t.expectEqual(@as(i64, 4), num(get(changes[1], "reference")));

    // compareLeaky produces an identical JSON Value tree inside an arena.
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const leaky = try wp.element.compareLeaky(a, try parseLeaky(a, ref_bytes), try parseLeaky(a, con_bytes), .{});
    try t.expect(wp.element.valueEql(d, leaky));
}
