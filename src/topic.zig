//! tm_opns: the OpNS topic manager, the program `topic` of the app `opns` (root registers it with the
//! overlay as `opns.topic`), on skein-overlay's module `topic`. The one topic follows every name from
//! its mint forward.
//!
//! The rule:
//!
//! 1. The genesis transaction (`contract.genesis_txid`): output 0, the root mine, is admitted.
//! 2. Each held coin it spends (the engine's previous coins) is a mine or a name (`rule.isMine`: the
//!    genesis output, or output 0 or 1 of a transaction the topic took as a mint, by its own admit
//!    fact; never by the script).
//! 3. A transaction spending a mine (a MINT): outputs 0, 1, 2 are admitted by position (the mine
//!    restated, the child mine, the name) and the mine coins are retained.
//! 4. Each name coin it spends is counted forward (BRC-159, `ordinal.land`): landing on an output of
//!    exactly 1 satoshi admits that output (the name moved there); landing in a larger output or in
//!    none admits nothing (the name is burned; the coin is consumed). In a mint, a name landing on
//!    output 0, 1 or 2 adds nothing: those outputs are what the mint makes them, and the name gets no
//!    new output. Name coins are never retained.
//! 5. A count that needs an input's value it cannot read (the BEEF does not carry that source and the
//!    instance holds no `chain/tx` of it) fails with MissingParents naming exactly those sources.
//! 6. Nothing held spent: nothing to do with the topic.
//!
//! The covenant and its proof of work are the chain's check (`chain.beef` runs the scripts). The
//! topic states no facts.
const std = @import("std");
const topic = @import("topic");
const contract = @import("contract.zig");
const rule = @import("rule.zig");

pub fn identify(a: std.mem.Allocator, call: topic.Call) anyerror!topic.Instructions {
    if (std.mem.eql(u8, &call.txid, &contract.genesis_txid)) return .{ .outputs_to_admit = &.{contract.genesis_vout} };
    var mines: std.ArrayList(u32) = .empty;
    var names: std.ArrayList(u32) = .empty;
    for (call.previous_coins) |i| {
        if (i >= call.tx.inputs.len) continue;
        const op = call.tx.inputs[i].previous_outpoint;
        if (try rule.isMine(call, .{ .txid = op.txid.bytes, .vout = op.index })) try mines.append(a, i) else try names.append(a, i);
    }
    var outs: std.ArrayList(u32) = .empty;
    if (mines.items.len > 0) try outs.appendSlice(a, &.{ 0, 1, 2 });
    var lacking: std.ArrayList([32]u8) = .empty;
    for (names.items) |i| switch (try rule.land(call, i)) {
        .to => |k| if (std.mem.indexOfScalar(u32, outs.items, k) == null) try outs.append(a, k),
        .burned => {},
        .missing => try rule.needs(call, i, &lacking),
    };
    if (lacking.items.len > 0) return topic.missingParents(lacking.items);
    std.mem.sort(u32, outs.items, {}, std.sort.asc(u32));
    return .{ .outputs_to_admit = outs.items, .coins_to_retain = mines.items };
}

pub fn metadata(_: std.mem.Allocator, _: []const u8) anyerror!topic.Metadata {
    return .{ .name = "OpNS", .short_description = "The OpNS tree and its names: the genesis, every mint from a held mine, every name from its mint forward", .version = "0.7.0" };
}

pub fn documentation(_: std.mem.Allocator, _: []const u8) anyerror![]const u8 {
    return
    \\# OpNS topic manager (tm_opns)
    \\
    \\The mainnet OpNS tree (genesis
    \\`58b7558ea379f24266c7e2f5fe321992ad9a724fd7a87423ba412677179ccb25_0`) and every name it mints:
    \\
    \\- the genesis transaction: output 0 (the root mine) is admitted;
    \\- a held coin is a mine when it is the genesis output, or output 0 or 1 of a transaction this
    \\  topic took as a mint; every other held coin is a name, whatever its script;
    \\- a transaction spending a mine: outputs 0 (the mine restated), 1 (the child mine) and 2 (the
    \\  name) are admitted, the mine coins retained;
    \\- a name spent: its satoshi is counted forward (BRC-159); landing on a 1-satoshi output admits
    \\  that output, landing anywhere else burns the name (in a mint, landing on output 0, 1 or 2
    \\  burns it too); name coins are not retained;
    \\- a count that needs an input value it cannot read is refused with MissingParents naming
    \\  those sources: send the transaction again with them carried raw in its BEEF.
    \\
    \\The covenant and its proof of work are checked by the chain.
    ;
}

pub fn main() u8 {
    return topic.program(@This());
}
