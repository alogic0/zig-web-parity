//! Streaming tiled PNG pixel comparison without allocating either union canvas.
const std = @import("std");
const png = @import("png");
const files = @import("files");

pub const Size = [2]usize;

pub const Stats = struct {
    referenceSize: Size,
    consumerSize: Size,
    unionSize: Size,
    differentPixels: usize,
    differentFraction: f64,
    channelDifferenceAtLeast16: f64,
    padding: []const u8 = "white; no masks or image resizing",
};

pub const Options = struct {
    /// Minimum per-channel absolute difference counted in `channelDifferenceAtLeast16`.
    channel_threshold: u8 = 16,
    /// RGB sample used to pad shorter rows and shorter vertical tile stacks.
    padding_rgb: png.Rgb = @splat(255),
    /// Maximum encoded PNG bytes read for a single tile file.
    max_file_bytes: usize = 512 * 1024 * 1024,
    /// Maximum decoded pixel count allowed for a single tile image.
    max_pixels: usize = 178_956_970,
    /// Conversion strategy for 16-bit grayscale PNGs.
    gray16: @FieldType(png.DecodeOptions, "gray16") = .saturate,
    /// Descriptive padding label stored in `Stats.padding`.
    padding_label: []const u8 = "white; no masks or image resizing",
};

const Source = union(enum) {
    paths: struct {
        io: std.Io,
        paths: []const []const u8,
    },
    bytes: []const []const u8,

    fn tileCount(self: Source) usize {
        return switch (self) {
            .paths => |p| p.paths.len,
            .bytes => |b| b.len,
        };
    }
};

const Rows = struct {
    allocator: std.mem.Allocator,
    source: Source,
    options: Options,
    size: Size = .{ 0, 0 },
    next_tile: usize = 0,
    row: usize = 0,
    image: ?png.Image = null,

    fn release(r: *Rows) void {
        if (r.image) |image| image.deinit(r.allocator);
        r.image = null;
    }

    fn next(r: *Rows) ![]const png.Rgb {
        if (r.image == null or r.row == r.image.?.size.height) {
            r.release();
            if (r.next_tile == r.source.tileCount()) return &.{};
            const decode_opts: png.DecodeOptions = .{
                .max_pixels = r.options.max_pixels,
                .gray16 = r.options.gray16,
            };
            r.image = switch (r.source) {
                .paths => |src| blk: {
                    const bytes = try files.read(r.allocator, src.io, .{
                        .path = src.paths[r.next_tile],
                        .limit = r.options.max_file_bytes,
                    });
                    defer r.allocator.free(bytes);
                    break :blk try png.decodeRgb(r.allocator, bytes, decode_opts);
                },
                .bytes => |slices| try png.decodeRgb(r.allocator, slices[r.next_tile], decode_opts),
            };
            r.next_tile += 1;
            r.row = 0;
            r.size[0] = @max(r.size[0], r.image.?.size.width);
            r.size[1] = try std.math.add(usize, r.size[1], r.image.?.size.height);
        }
        const img = r.image.?;
        const offset = r.row * img.size.width;
        r.row += 1;
        return img.pixels[offset..][0..img.size.width];
    }
};

fn compareStreams(allocator: std.mem.Allocator, reference: Source, consumer: Source, options: Options) !Stats {
    if (reference.tileCount() == 0 or consumer.tileCount() == 0) return error.EmptyTileList;
    var a: Rows = .{ .allocator = allocator, .source = reference, .options = options };
    defer a.release();
    var b: Rows = .{ .allocator = allocator, .source = consumer, .options = options };
    defer b.release();

    var changed: usize = 0;
    var at_least_threshold: usize = 0;
    while (true) {
        const left = try a.next();
        const right = try b.next();
        if (left.len == 0 and right.len == 0) break;
        for (0..@max(left.len, right.len)) |i| {
            const x: png.Rgb = if (i < left.len) left[i] else options.padding_rgb;
            const y: png.Rgb = if (i < right.len) right[i] else options.padding_rgb;
            var delta: u8 = 0;
            inline for (0..3) |k| delta = @max(delta, @max(x[k], y[k]) - @min(x[k], y[k]));
            changed += @intFromBool(delta != 0);
            at_least_threshold += @intFromBool(delta >= options.channel_threshold);
        }
    }

    const size: Size = .{ @max(a.size[0], b.size[0]), @max(a.size[1], b.size[1]) };
    const area: f64 = @floatFromInt(try std.math.mul(usize, size[0], size[1]));
    return .{
        .referenceSize = a.size,
        .consumerSize = b.size,
        .unionSize = size,
        .differentPixels = changed,
        .differentFraction = @as(f64, @floatFromInt(changed)) / area,
        .channelDifferenceAtLeast16 = @as(f64, @floatFromInt(at_least_threshold)) / area,
        .padding = options.padding_label,
    };
}

/// Compare vertically stacked PNG screenshot tiles from disk using default white
/// padding and a 16-level channel-difference threshold.
pub fn compare(io: std.Io, reference_paths: []const []const u8, consumer_paths: []const []const u8) !Stats {
    return compareWithOptions(std.heap.page_allocator, io, reference_paths, consumer_paths, .{});
}

/// Compare vertically stacked PNG screenshot tiles from disk with explicit
/// allocator and comparison options.
pub fn compareWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    reference_paths: []const []const u8,
    consumer_paths: []const []const u8,
    options: Options,
) !Stats {
    return compareStreams(
        allocator,
        .{ .paths = .{ .io = io, .paths = reference_paths } },
        .{ .paths = .{ .io = io, .paths = consumer_paths } },
        options,
    );
}

/// Compare vertically stacked in-memory PNG byte slices without touching disk.
pub fn compareBytes(
    allocator: std.mem.Allocator,
    reference_pngs: []const []const u8,
    consumer_pngs: []const []const u8,
    options: Options,
) !Stats {
    return compareStreams(
        allocator,
        .{ .bytes = reference_pngs },
        .{ .bytes = consumer_pngs },
        options,
    );
}

fn appendPngChunk(allocator: std.mem.Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(data.len), .big);
    try out.appendSlice(allocator, &len_buf);
    const crc_start = out.items.len;
    try out.appendSlice(allocator, kind);
    try out.appendSlice(allocator, data);
    var crc_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_buf, std.hash.Crc32.hash(out.items[crc_start..]), .big);
    try out.appendSlice(allocator, &crc_buf);
}

/// Minimal valid uncompressed RGB PNG encoder for self-contained unit tests.
fn encodeTestPng(allocator: std.mem.Allocator, width: u32, height: u32, pixels: []const png.Rgb) ![]u8 {
    std.debug.assert(pixels.len == @as(usize, width) * @as(usize, height));
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);
    for (0..height) |y| {
        try raw.append(allocator, 0); // filter type None
        for (0..width) |x| {
            const p = pixels[y * width + x];
            try raw.appendSlice(allocator, &p);
        }
    }
    std.debug.assert(raw.items.len <= std.math.maxInt(u16));

    // Zlib container with a single final stored (uncompressed) deflate block.
    var zlib: std.ArrayList(u8) = .empty;
    defer zlib.deinit(allocator);
    try zlib.appendSlice(allocator, &.{ 0x78, 0x01 }); // CMF/FLG (deflate, FCHECK valid)
    try zlib.append(allocator, 0x01); // BFINAL=1, BTYPE=00 (stored)
    const raw_len: u16 = @intCast(raw.items.len);
    var blk_hdr: [4]u8 = undefined;
    std.mem.writeInt(u16, blk_hdr[0..2], raw_len, .little);
    std.mem.writeInt(u16, blk_hdr[2..4], ~raw_len, .little);
    try zlib.appendSlice(allocator, &blk_hdr);
    try zlib.appendSlice(allocator, raw.items);
    var adler: std.hash.Adler32 = .{};
    adler.update(raw.items);
    var adler_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_buf, adler.adler, .big);
    try zlib.appendSlice(allocator, &adler_buf);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 2; // color type RGB
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendPngChunk(allocator, &out, "IHDR", &ihdr);
    try appendPngChunk(allocator, &out, "IDAT", zlib.items);
    try appendPngChunk(allocator, &out, "IEND", &.{});
    return out.toOwnedSlice(allocator);
}

test "streaming pixel diff handles identical, sub-threshold, threshold, and multi-tile white padding" {
    const t = std.testing;
    const red = try encodeTestPng(t.allocator, 2, 2, &.{
        .{ 200, 10, 10 }, .{ 200, 10, 10 },
        .{ 200, 10, 10 }, .{ 200, 10, 10 },
    });
    defer t.allocator.free(red);
    const near = try encodeTestPng(t.allocator, 2, 2, &.{
        .{ 205, 10, 10 }, .{ 205, 10, 10 },
        .{ 205, 10, 10 }, .{ 205, 10, 10 },
    });
    defer t.allocator.free(near);
    const far = try encodeTestPng(t.allocator, 2, 2, &.{
        .{ 20, 200, 20 },   .{ 255, 255, 255 },
        .{ 255, 255, 255 }, .{ 20, 200, 20 },
    });
    defer t.allocator.free(far);

    const same = try compareBytes(t.allocator, &.{red}, &.{red}, .{});
    try t.expectEqual(Size{ 2, 2 }, same.referenceSize);
    try t.expectEqual(Size{ 2, 2 }, same.consumerSize);
    try t.expectEqual(Size{ 2, 2 }, same.unionSize);
    try t.expectEqual(@as(usize, 0), same.differentPixels);
    try t.expectEqual(@as(f64, 0), same.differentFraction);
    try t.expectEqual(@as(f64, 0), same.channelDifferenceAtLeast16);

    const small = try compareBytes(t.allocator, &.{red}, &.{near}, .{});
    try t.expectEqual(@as(usize, 4), small.differentPixels);
    try t.expectEqual(@as(f64, 1.0), small.differentFraction);
    try t.expectEqual(@as(f64, 0.0), small.channelDifferenceAtLeast16);

    // Custom threshold counts delta=5 pixels when threshold=5.
    const strict = try compareBytes(t.allocator, &.{red}, &.{near}, .{ .channel_threshold = 5 });
    try t.expectEqual(@as(f64, 1.0), strict.channelDifferenceAtLeast16);

    // Stacked continuation tiles: reference has [red, far] (2x4), consumer has [far] (2x2) padded with white below.
    // Top 2x2: red vs far -> all 4 pixels differ >= 16.
    // Bottom 2x2: far vs white -> 2 green pixels differ >= 16, 2 white pixels match!
    const stacked = try compareBytes(t.allocator, &.{ red, far }, &.{far}, .{});
    try t.expectEqual(Size{ 2, 4 }, stacked.referenceSize);
    try t.expectEqual(Size{ 2, 2 }, stacked.consumerSize);
    try t.expectEqual(Size{ 2, 4 }, stacked.unionSize);
    try t.expectEqual(@as(usize, 6), stacked.differentPixels);
    try t.expectEqual(@as(f64, 0.75), stacked.differentFraction);
    try t.expectEqual(@as(f64, 0.75), stacked.channelDifferenceAtLeast16);
}

test "streaming pixel diff pads shorter rows horizontally with white and rejects empty lists" {
    const t = std.testing;
    const narrow = try encodeTestPng(t.allocator, 1, 2, &.{
        .{ 0, 0, 0 },
        .{ 255, 255, 255 },
    });
    defer t.allocator.free(narrow);
    const wide = try encodeTestPng(t.allocator, 3, 2, &.{
        .{ 0, 0, 0 },       .{ 255, 255, 255 }, .{ 10, 10, 10 },
        .{ 255, 255, 255 }, .{ 255, 255, 255 }, .{ 255, 255, 255 },
    });
    defer t.allocator.free(wide);

    const diff = try compareBytes(t.allocator, &.{narrow}, &.{wide}, .{});
    try t.expectEqual(Size{ 1, 2 }, diff.referenceSize);
    try t.expectEqual(Size{ 3, 2 }, diff.consumerSize);
    try t.expectEqual(Size{ 3, 2 }, diff.unionSize);
    // Only pixel (2, 0) differs from white padding.
    try t.expectEqual(@as(usize, 1), diff.differentPixels);
    try t.expectApproxEqAbs(@as(f64, 1.0 / 6.0), diff.channelDifferenceAtLeast16, 1e-12);

    try t.expectError(error.EmptyTileList, compareBytes(t.allocator, &.{}, &.{narrow}, .{}));
    try t.expectError(error.EmptyTileList, compareBytes(t.allocator, &.{narrow}, &.{}, .{}));
    try t.expectError(error.InvalidPng, compareBytes(t.allocator, &.{"not-a-png"}, &.{narrow}, .{}));
}

test "compareWithOptions reads PNG tiles from disk cleanly" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    const a_bytes = try encodeTestPng(t.allocator, 2, 1, &.{ .{ 100, 100, 100 }, .{ 255, 255, 255 } });
    defer t.allocator.free(a_bytes);
    const b_bytes = try encodeTestPng(t.allocator, 2, 1, &.{ .{ 100, 100, 100 }, .{ 0, 0, 0 } });
    defer t.allocator.free(b_bytes);

    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.png", .data = a_bytes });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.png", .data = b_bytes });

    const a_path = try tmp.dir.realPathFileAlloc(t.io, "a.png", t.allocator);
    defer t.allocator.free(a_path);
    const b_path = try tmp.dir.realPathFileAlloc(t.io, "b.png", t.allocator);
    defer t.allocator.free(b_path);

    const stats = try compareWithOptions(t.allocator, t.io, &.{a_path}, &.{b_path}, .{});
    try t.expectEqual(@as(usize, 1), stats.differentPixels);
    try t.expectEqual(@as(f64, 0.5), stats.differentFraction);
    try t.expectEqual(@as(f64, 0.5), stats.channelDifferenceAtLeast16);
}
