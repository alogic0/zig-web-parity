//! Independent web-parity verification primitives:
//! - `pixel`: streaming tiled PNG pixel comparison without allocating union canvases
//! - `casefold`: Unicode 15.0.0 full case folding and accessible name normalization
//! - `element`: conservative observed-element matching and snapshot comparison
//! - `receipt`: content-addressed capture receipt verification and atomic publication

pub const pixel = @import("pixel.zig");
pub const casefold = @import("casefold.zig");
pub const element = @import("element.zig");
pub const receipt = @import("receipt.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
