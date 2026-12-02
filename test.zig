//! skein-opns's native tests (`zig build test`).
const std = @import("std");
const testing = std.testing;
const ov_files = @import("ov_files");

// --- P0: the engine copy ---

test "bin/overlay.wasm is skein-overlay's committed engine program (the copy is not stale)" {
    const ours = @embedFile("bin/overlay.wasm");
    if (!std.mem.eql(u8, ours, ov_files.overlay_wasm)) {
        var h1: [32]u8 = undefined;
        var h2: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(ours, &h1, .{});
        std.crypto.hash.sha2.Sha256.hash(ov_files.overlay_wasm, &h2, .{});
        std.debug.print("bin/overlay.wasm ({d} B, sha256 {x}) differs from skein-overlay's bin/overlay.wasm ({d} B, sha256 {x}): copy it again (cp <skein-overlay>/bin/overlay.wasm bin/) and commit it\n", .{ ours.len, h1, ov_files.overlay_wasm.len, h2 });
        return error.StaleEngineCopy;
    }
}
