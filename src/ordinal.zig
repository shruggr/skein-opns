//! BRC-159 sat ordering, the one ordinal logic of this app: where the satoshi of a 1-satoshi input
//! lands (BRCs `tokens/0159.md`, "Forward (spend)"):
//!
//!   For a 1-satoshi input, let S_in = (sum of earlier input values) + 1. Find the output where the
//!   running output total first reaches S_in. That output value is 1 → transfer; > 1 → no transfer
//!   (the chain ends); no output reaches S_in → burn (paid as fee).
//!
//! The topic counts a held name's input forward with it; the later validation walk checks each
//! (child, parent) step of a proof path with it (the parent's 1-satoshi output spent at `vin` lands on
//! the child's output: BRC-150 check 7). Nothing else here: the coin's own value is the caller's
//! precondition and is never read.
const std = @import("std");
const chain = @import("chain");

pub const Transaction = chain.bsvz.transaction.Transaction;
/// bsvz `primitives.money.Satoshis` (i64).
pub const Satoshis = chain.bsvz.primitives.money.Satoshis;

/// Where the satoshi of the coin at input `vin` lands.
pub const Landing = union(enum) {
    /// Output `to`, which is exactly 1 satoshi: a transfer.
    to: u32,
    /// The chain ends: the output it lands in holds more than 1 satoshi (its index), or no output
    /// reaches it (null: paid as fee).
    burned: ?u32,
    /// Input `missing` (one before `vin`) has no readable value; nothing is guessed.
    missing: u32,
};

/// The landing of the satoshi of the 1-satoshi coin spent at input `vin` of `tx`.
///
/// `sources`: any value with `fn satoshis(self, input_index: usize) !?Satoshis` — the value of the
/// output that input spends, or null when it cannot be read. It is asked for the inputs before
/// `vin` only, in order, and the first null answers `missing`. The outputs' values are the
/// transaction's own. Sums are `i128`: exact for any count of inputs and outputs and any i64 values.
///
/// error.NoSuchInput: `vin` is not an input of `tx` (the caller's mistake, never an answer).
pub fn land(tx: Transaction, vin: u32, sources: anytype) !Landing {
    if (vin >= tx.inputs.len) return error.NoSuchInput;
    var before: i128 = 0;
    var i: usize = 0;
    while (i < vin) : (i += 1) {
        const v = (try sources.satoshis(i)) orelse return .{ .missing = @intCast(i) };
        before += v;
    }
    const s_in = before + 1;
    var total: i128 = 0;
    for (tx.outputs, 0..) |o, j| {
        total += o.satoshis;
        if (total >= s_in) {
            if (o.satoshis == 1) return .{ .to = @intCast(j) };
            return .{ .burned = @intCast(j) };
        }
    }
    return .{ .burned = null };
}
