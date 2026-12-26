//! Content-addressed capture receipt verification and atomic publication.
const std = @import("std");
const files = @import("files");

const cwd = std.Io.Dir.cwd();

pub const Artifact = struct {
    file: []const u8,
    bytes: u64,
};

pub const Receipt = struct {
    captureKey: []const u8,
    ready: bool,
    stable: bool,
    artifacts: []const Artifact,
};

pub const ReusableOptions = struct {
    /// Minimum number of recorded artifacts required for a receipt to be reusable.
    min_artifacts: usize = 3,
    /// Maximum size of `{stem}-result.json` read during receipt verification.
    max_receipt_bytes: usize = 16 * 1024 * 1024,
};

pub const default_invalidate_suffixes = [_][]const u8{ "-result.json", "-states.json" };

/// Return lowercase hex SHA-256 of an in-memory byte slice.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Stream-hash a file on disk and return its lowercase hex SHA-256 digest.
pub fn fileSha256Hex(io: std.Io, path: []const u8) ![64]u8 {
    return std.fmt.bytesToHex(try files.sha256(io, path), .lower);
}

/// Check whether `{out_dir}/{stem}-result.json` contains a valid, ready, stable
/// receipt matching `expected_key` whose listed artifacts all exist inside
/// `out_dir` with matching non-zero file sizes.
pub fn reusable(
    allocator: std.mem.Allocator,
    io: std.Io,
    out_dir: []const u8,
    stem: []const u8,
    expected_key: ?[]const u8,
) !bool {
    return reusableWithOptions(allocator, io, out_dir, stem, expected_key, .{});
}

/// Configurable variant of `reusable`.
pub fn reusableWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    out_dir: []const u8,
    stem: []const u8,
    expected_key: ?[]const u8,
    options: ReusableOptions,
) !bool {
    const expected = expected_key orelse return false;
    if (expected.len == 0) return false;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const receipt_path = try std.fmt.allocPrint(a, "{s}/{s}-result.json", .{ out_dir, stem });
    const bytes = files.read(a, io, .{ .path = receipt_path, .limit = options.max_receipt_bytes }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };

    const receipt = std.json.parseFromSliceLeaky(Receipt, a, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    if (!receipt.ready or !receipt.stable or !std.mem.eql(u8, receipt.captureKey, expected) or receipt.artifacts.len < options.min_artifacts) {
        return false;
    }

    for (receipt.artifacts) |artifact| {
        if (!std.mem.eql(u8, std.fs.path.basename(artifact.file), artifact.file) or !std.mem.startsWith(u8, artifact.file, stem)) {
            return false;
        }
        const artifact_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ out_dir, artifact.file });
        const stat = cwd.statFile(io, artifact_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        if (stat.kind != .file or stat.size == 0 or stat.size != artifact.bytes) return false;
    }
    return true;
}

/// Remove `{stem}-result.json` and `{stem}-states.json` from `out_dir` if present.
pub fn invalidate(allocator: std.mem.Allocator, io: std.Io, out_dir: []const u8, stem: []const u8) !void {
    return invalidateSuffixes(allocator, io, out_dir, stem, &default_invalidate_suffixes);
}

/// Remove each `{out_dir}/{stem}{suffix}` file if present.
pub fn invalidateSuffixes(
    allocator: std.mem.Allocator,
    io: std.Io,
    out_dir: []const u8,
    stem: []const u8,
    suffixes: []const []const u8,
) !void {
    for (suffixes) |suffix| {
        const file_path = try std.fmt.allocPrint(allocator, "{s}/{s}{s}", .{ out_dir, stem, suffix });
        defer allocator.free(file_path);
        cwd.deleteFile(io, file_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
}

/// Collector for capture output files that verifies all recorded artifacts exist
/// and are non-empty before atomically publishing `{out_dir}/{stem}-result.json`.
pub const Files = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    out_dir: []const u8,
    entries: std.ArrayList(Artifact) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, out_dir: []const u8) Files {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .io = io,
            .out_dir = out_dir,
        };
    }

    pub fn deinit(self: *Files) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn artifacts(self: *const Files) []const Artifact {
        return self.entries.items;
    }

    /// Record `{stem}{suffix}` as an expected artifact and return its full path
    /// `{out_dir}/{stem}{suffix}` (owned by `Files` until `deinit`).
    pub fn path(self: *Files, stem: []const u8, suffix: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        const file = try std.fmt.allocPrint(a, "{s}{s}", .{ stem, suffix });
        try self.entries.append(a, .{ .file = file, .bytes = 0 });
        return std.fmt.allocPrint(a, "{s}/{s}", .{ self.out_dir, file });
    }

    fn verifyArtifacts(self: *Files, scratch: std.mem.Allocator) !void {
        for (self.entries.items) |*entry| {
            const full_path = try std.fmt.allocPrint(scratch, "{s}/{s}", .{ self.out_dir, entry.file });
            const stat = try cwd.statFile(self.io, full_path, .{});
            if (stat.kind != .file or stat.size == 0) return error.IncompleteCapture;
            entry.bytes = stat.size;
        }
    }

    fn writeResultAtomic(self: *Files, scratch: std.mem.Allocator, stem: []const u8, payload: []const u8) !void {
        const result_path = try std.fmt.allocPrint(scratch, "{s}/{s}-result.json", .{ self.out_dir, stem });
        const existing = cwd.statFile(self.io, result_path, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        try files.writeAtomic(self.io, .{
            .path = result_path,
            .replace = true,
            .permissions = if (existing) |stat| stat.permissions else .default_file,
        }, &.{payload});
    }

    /// Verify all collected artifacts, merge `"artifacts"` into a copy of `result`
    /// (which must be a JSON object), and atomically publish `{stem}-result.json`.
    pub fn publish(self: *Files, stem: []const u8, result: std.json.Value) !void {
        if (result != .object) return error.ExpectedObject;
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        const s = scratch.allocator();

        try self.verifyArtifacts(s);

        var merged: std.json.ObjectMap = .empty;
        var it = result.object.iterator();
        while (it.next()) |entry| {
            try merged.put(s, entry.key_ptr.*, entry.value_ptr.*);
        }
        var artifacts_arr = std.json.Array.init(s);
        for (self.entries.items) |entry| {
            var obj: std.json.ObjectMap = .empty;
            try obj.put(s, "file", .{ .string = entry.file });
            try obj.put(s, "bytes", .{ .integer = std.math.cast(i64, entry.bytes) orelse return error.FileTooLarge });
            try artifacts_arr.append(.{ .object = obj });
        }
        try merged.put(s, "artifacts", .{ .array = artifacts_arr });

        const payload = try std.json.Stringify.valueAlloc(s, std.json.Value{ .object = merged }, .{ .whitespace = .indent_2 });
        try self.writeResultAtomic(s, stem, payload);
    }

    /// Verify all collected artifacts and atomically publish a minimal `Receipt`
    /// JSON file at `{out_dir}/{stem}-result.json`.
    pub fn publishReceipt(self: *Files, stem: []const u8, capture_key: []const u8, ready: bool, stable: bool) !void {
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        const s = scratch.allocator();

        try self.verifyArtifacts(s);

        const receipt: Receipt = .{
            .captureKey = capture_key,
            .ready = ready,
            .stable = stable,
            .artifacts = self.entries.items,
        };
        const payload = try std.json.Stringify.valueAlloc(s, receipt, .{ .whitespace = .indent_2 });
        try self.writeResultAtomic(s, stem, payload);
    }
};

test "receipt verification rejects traversal, wrong stem, empty files, and missing artifacts" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);

    const stem = "r001-desktop-consumer";
    const key = sha256Hex("capture-inputs-v1");

    // Non-existent receipt and null key return false.
    try t.expect(!try reusable(t.allocator, t.io, root, stem, null));
    try t.expect(!try reusable(t.allocator, t.io, root, stem, &key));

    var collector = Files.init(t.allocator, t.io, root);
    defer collector.deinit();

    const p1 = try collector.path(stem, ".json");
    const p2 = try collector.path(stem, ".png");
    const p3 = try collector.path(stem, "-full.png");
    try cwd.writeFile(t.io, .{ .sub_path = p1, .data = "{}" });
    try cwd.writeFile(t.io, .{ .sub_path = p2, .data = "png1" });
    try cwd.writeFile(t.io, .{ .sub_path = p3, .data = "" }); // empty!

    // Empty file must fail with IncompleteCapture and leave no receipt behind.
    try t.expectError(error.IncompleteCapture, collector.publishReceipt(stem, &key, true, true));
    try t.expect(!try reusable(t.allocator, t.io, root, stem, &key));

    try cwd.writeFile(t.io, .{ .sub_path = p3, .data = "png2" });
    try collector.publishReceipt(stem, &key, true, true);
    try t.expect(try reusable(t.allocator, t.io, root, stem, &key));

    // Path traversal or mismatched stem inside a tampered receipt is rejected.
    const tampered_traversal = try std.fmt.allocPrint(
        t.allocator,
        "{{\"captureKey\":\"{s}\",\"ready\":true,\"stable\":true,\"artifacts\":[{{\"file\":\"../{s}.json\",\"bytes\":2}},{{\"file\":\"{s}.png\",\"bytes\":4}},{{\"file\":\"{s}-full.png\",\"bytes\":4}}]}}",
        .{ key, stem, stem, stem },
    );
    defer t.allocator.free(tampered_traversal);
    try tmp.dir.writeFile(t.io, .{ .sub_path = stem ++ "-result.json", .data = tampered_traversal });
    try t.expect(!try reusable(t.allocator, t.io, root, stem, &key));

    const tampered_stem = try std.fmt.allocPrint(
        t.allocator,
        "{{\"captureKey\":\"{s}\",\"ready\":true,\"stable\":true,\"artifacts\":[{{\"file\":\"other.json\",\"bytes\":2}},{{\"file\":\"{s}.png\",\"bytes\":4}},{{\"file\":\"{s}-full.png\",\"bytes\":4}}]}}",
        .{ key, stem, stem },
    );
    defer t.allocator.free(tampered_stem);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "other.json", .data = "{}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = stem ++ "-result.json", .data = tampered_stem });
    try t.expect(!try reusable(t.allocator, t.io, root, stem, &key));

    // File SHA-256 helper matches in-memory SHA-256 helper.
    const disk_hash = try fileSha256Hex(t.io, p2);
    try t.expectEqualStrings(&sha256Hex("png1"), &disk_hash);
}
