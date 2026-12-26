# zig-web-parity

Independent Zig 0.17.1 library for web parity auditing: streaming tiled PNG pixel diffing, Unicode 15.0.0 full case folding, conservative observed-element snapshot matching, and content-addressed capture receipt verification.

Import the exported module named `web_parity`. Run `zig build test` to execute unit and regression tests.

## Submodules

### `pixel`

Streaming tiled PNG pixel diffing without allocating either union canvas:

- `compare(io, reference_paths, consumer_paths) !Stats`
- `compareWithOptions(allocator, io, reference_paths, consumer_paths, options) !Stats`
- `compareBytes(allocator, reference_pngs, consumer_pngs, options) !Stats`

Tiles are decoded one at a time via `zig-test-support`'s `png` module and released before reading the next tile. Shorter rows and shorter stacks are padded with white (`255, 255, 255`, configurable via `Options.padding_rgb`). `Stats` reports `referenceSize`, `consumerSize`, `unionSize`, `differentPixels`, `differentFraction`, `channelDifferenceAtLeast16`, and `padding`.

### `casefold`

Unicode 15.0.0 full case-folding table and accessible name helpers:

- `rows`: sorted `[]const Row` table (`cp: u21, text: []const u8`)
- `lookup(cp) ?[]const u8`
- `fold(allocator, text) ![]u8`
- `caseFold(allocator, text) ![]u8` (trims Unicode whitespace, then folds)
- `normalName(allocator, name) ![]u8` (preserves 0/1-codepoint names; trims whitespace and trailing disclosure/required markers `▾ ▴ ⌄ ⌃ ▼ ▲ ∨ ∧ *` on multi-codepoint names, then folds)
- `isWhitespace(cp) bool`, `isTrailingMarker(cp) bool`

### `element`

Conservative observed-element matching and DOM/CSS snapshot comparison (geometry never establishes identity):

- `compare(allocator, reference_json, consumer_json, options) !Parsed`
- `compareLeaky(arena, reference_json, consumer_json, options) !Value`
- `compareBytes(allocator, reference_bytes, consumer_bytes, options) !Parsed`
- `normalizeUrlText(allocator, text, options) ![]u8`
- `normalizeValue(allocator, value, options) !Value`
- `valueEql(a, b) bool`

Pass site-specific origin hostnames via `Options.local_hosts` (for example `.{ .local_hosts = &.{ "example.com", "www.example.com" } }`). Loopback origins (`localhost[:port]` and `127.0.0.1[:port]`) are always normalized.

### `receipt`

Content-addressed capture receipt verification and atomic publication backed by `zig-test-support`'s `files` module:

- `Artifact`, `Receipt`, `ReusableOptions`
- `reusable(allocator, io, out_dir, stem, expected_key) !bool`
- `reusableWithOptions(allocator, io, out_dir, stem, expected_key, options) !bool`
- `invalidate(allocator, io, out_dir, stem) !void`
- `invalidateSuffixes(allocator, io, out_dir, stem, suffixes) !void`
- `Files`: artifact collector with `init`, `deinit`, `artifacts`, `path`, `publish`, `publishReceipt`
- `sha256Hex(bytes) [64]u8`, `fileSha256Hex(io, path) ![64]u8`
