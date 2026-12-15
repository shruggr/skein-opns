//! tm_opns: the OpNS topic manager, the program `topic` of the app `opns` (root registers it with the
//! overlay as `opns.topic`), on skein-overlay's module `topic`.
//!
//! The rule:
//!
//! 1. The genesis transaction (`contract.genesis_txid`): output 0, the root mine, is admitted.
//! 2. A transaction that spends a mine the topic holds: outputs 0, 1, 2 are admitted (the mine
//!    restated, the child mine, the name) and the mine coin is retained.
//! 3. Anything else has nothing to do with the topic: nothing admitted, nothing retained.
//!
//! Read by position, with no script and no source transaction read: the engine's previous coins are
//! the inputs whose source outputs this topic admitted (skein-overlay src/submit.zig `previousCoins`),
//! and this topic admits only the genesis's output 0 and a mint's outputs 0, 1, 2. So a held coin at
//! output 0 or 1 is a mine, one at output 2 is a name. The covenant and its proof of work are the
//! chain's check (`chain.beef` runs the scripts). No MissingParents: a mint whose parent mine is not
//! held is nothing to do with the topic. The topic states no facts.
const std = @import("std");
const topic = @import("topic");
const contract = @import("contract.zig");

pub fn identify(a: std.mem.Allocator, call: topic.Call) anyerror!topic.Instructions {
    if (std.mem.eql(u8, &call.txid, &contract.genesis_txid)) return .{ .outputs_to_admit = &.{contract.genesis_vout} };
    var mines: std.ArrayList(u32) = .empty;
    for (call.previous_coins) |i| {
        if (i >= call.tx.inputs.len) continue;
        if (call.tx.inputs[i].previous_outpoint.index <= 1) try mines.append(a, i);
    }
    if (mines.items.len == 0) return .{};
    return .{ .outputs_to_admit = &.{ 0, 1, 2 }, .coins_to_retain = mines.items };
}

pub fn metadata(_: std.mem.Allocator, _: []const u8) anyerror!topic.Metadata {
    return .{ .name = "OpNS", .short_description = "The OpNS mint tree: the genesis and every mint from a held mine", .version = "0.3.0" };
}

pub fn documentation(_: std.mem.Allocator, _: []const u8) anyerror![]const u8 {
    return
    \\# OpNS topic manager (tm_opns)
    \\
    \\The mainnet OpNS tree (genesis
    \\`58b7558ea379f24266c7e2f5fe321992ad9a724fd7a87423ba412677179ccb25_0`):
    \\
    \\- the genesis transaction: output 0 (the root mine) is admitted;
    \\- a transaction spending a mine this topic holds: outputs 0 (the mine restated), 1 (the child
    \\  mine) and 2 (the name) are admitted, the mine coin retained;
    \\- anything else has nothing to do with the topic.
    \\
    \\Outputs are read by position. The covenant and its proof of work are checked by the chain.
    ;
}

pub fn main() u8 {
    return topic.program(@This());
}
