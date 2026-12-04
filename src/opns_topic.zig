//! The OpNS topic manager (`tm_opns`, P3): a port of 1sat-stack pkg/opns/topic.go:18-65 onto
//! skein-overlay's topic contract (`topic.Call`). The rules, in order:
//!
//! 1. The genesis transaction (`contract.genesis_txid`): admit output 0 (the root node).
//! 2. No previous coins (it spends nothing this topic admitted): no inputs → nothing; input 0's
//!    source cannot be read here → `MissingParents` naming that source alone (Go's
//!    `IdentifyNeededInputs`, topic.go:67-82); readable → nothing (declined: it spends no node).
//!    Why MissingParents and not a decline (skein-overlay WP-O4): a decline is recorded at the
//!    callback and the overlay's check then refuses that transaction for good; MissingParents records
//!    nothing (the check answers 422 Unknown, the sender sends the parent first).
//! 3. For each previous coin that is a node BY POSITION — the genesis output (genesis txid, vout 0),
//!    or output 0 or 1 of its transaction whose script decodes as a node of this tree — retain that
//!    coin and admit outputs 0, 1, 2 (the restated node, the child node, the name). Other previous
//!    coins are consumed and not retained: a coin at output 2 is a name output being spent, whatever
//!    its script looks like (its lock is the miner's and may start like a node; the owner,
//!    2026-12-04: a mint is read by position). Go compares the genesis txid only and decodes any
//!    output (topic.go:44-62); this is narrower.
//!
//! No proof-of-work check (PP-9): the covenant enforces it on an unmined mint, a block on a mined one;
//! Go checks neither.
const std = @import("std");
const topic = @import("topic");
const contract = @import("contract.zig");

pub fn identify(a: std.mem.Allocator, call: topic.Call) anyerror!topic.Instructions {
    if (std.mem.eql(u8, &call.txid, &contract.genesis_txid)) return .{ .outputs_to_admit = &.{0} };

    if (call.previous_coins.len == 0) {
        if (call.tx.inputs.len == 0) return .{};
        if (call.sourceOutput(0) == null) return topic.missingParents(&.{call.tx.inputs[0].previous_outpoint.txid.bytes});
        return .{};
    }

    var retain: std.ArrayList(u32) = .empty;
    for (call.previous_coins) |vin| {
        if (vin >= call.tx.inputs.len) continue;
        const src = call.sourceOutput(vin) orelse continue;
        const po = call.tx.inputs[vin].previous_outpoint;
        const genesis_output = std.mem.eql(u8, &po.txid.bytes, &contract.genesis_txid) and po.index == contract.genesis_vout;
        const node_position = po.index == 0 or po.index == 1;
        if (genesis_output or (node_position and contract.decode(src.locking_script.bytes) != null)) try retain.append(a, vin);
    }
    if (retain.items.len == 0) return .{};
    return .{ .outputs_to_admit = &.{ 0, 1, 2 }, .coins_to_retain = retain.items };
}

pub fn metadata(_: std.mem.Allocator, _: []const u8) !topic.Metadata {
    return .{ .name = "OpNS", .short_description = "OpNS names: the mint transactions of the mainnet OpNS tree", .version = "0.2.0" };
}

pub fn documentation(_: std.mem.Allocator, _: []const u8) ![]const u8 {
    return
    \\# OpNS topic manager
    \\
    \\Admits the mint transactions of the mainnet OpNS tree (genesis
    \\`58b7558ea379f24266c7e2f5fe321992ad9a724fd7a87423ba412677179ccb25_0`):
    \\
    \\- the genesis transaction: output 0, the root node;
    \\- a transaction that spends a node of the tree admitted here: outputs 0 (the node restated),
    \\  1 (the child node) and 2 (the name inscription), the node coin retained. A node is read by
    \\  position: the genesis output, or output 0 or 1 of a mint (decoding as a node of the tree);
    \\  an output 2 is a name output, never a node, whatever its script;
    \\- a transaction spending nothing admitted here whose input 0 cannot be read yet: not judged
    \\  (MissingParents, naming input 0's source); send that parent first.
    \\
    \\The covenant proves the proof of work and the outputs' shape; this topic checks the lineage.
    ;
}

pub fn main() u8 {
    return topic.main(identify);
}
