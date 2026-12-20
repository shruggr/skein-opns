//! The one reading of a transaction by tm_opns, shared by the topic (its judgement) and the lookup
//! (which name lands where):
//!
//! - **Mine or name.** A held coin `(T, v)` is a MINE when `T` is the genesis and `v` is 0, or when
//!   `v` is 0 or 1 and `T` spent a validated mine. Every other held coin is a NAME, whatever its
//!   script says. "`T` spent a validated mine" is the topic's own record of `T`: its live admit fact
//!   `overlay/admit/tm_opns/<T>` retains a coin (a mint retains its mine coins; a name coin is never
//!   retained). By induction from the genesis every mine is a real one: a counterfeit has no real
//!   mine as its parent.
//! - **Where a name goes.** The satoshi of a name coin is counted forward with `ordinal.land`
//!   (BRC-159) over the values of the inputs before it (`Sources`: the BEEF, else the instance's
//!   `chain/tx`).
const std = @import("std");
const topic = @import("topic");
const contract = @import("contract.zig");
const ordinal = @import("ordinal.zig");

const eql = std.mem.eql;

pub const Outpoint = struct { txid: [32]u8, vout: u32 };

/// Whether the held coin `op` is a mine (the genesis output, or output 0 or 1 of a mint).
pub fn isMine(call: topic.Call, op: Outpoint) !bool {
    if (eql(u8, &op.txid, &contract.genesis_txid)) return op.vout == contract.genesis_vout;
    if (op.vout > 1) return false;
    const ad = (try call.admitted(op.txid)) orelse return false;
    return isMint(ad);
}

/// Whether the topic's record of a transaction is a mint's: it retained a coin (its mine).
pub fn isMint(ad: topic.Admit) bool {
    return ad.retained.len > 0;
}

/// The values of a call's input sources, as `ordinal.land` asks them: the output an input spends,
/// read from the BEEF, else the instance's `chain/tx`; null when neither has it.
pub const Sources = struct {
    call: topic.Call,

    pub fn satoshis(s: Sources, i: usize) !?ordinal.Satoshis {
        const o = (try s.call.sourceOutput(i)) orelse return null;
        return o.satoshis;
    }
};

/// Where the name coin at input `vin` lands.
pub fn land(call: topic.Call, vin: u32) !ordinal.Landing {
    return ordinal.land(call.tx, vin, Sources{ .call = call });
}

/// The input sources the count from input `vin` needs and cannot read (each once, in input order):
/// the inputs before `vin` whose source output is not readable.
pub fn needs(call: topic.Call, vin: u32, into: *std.ArrayList([32]u8)) !void {
    var i: usize = 0;
    outer: while (i < vin and i < call.tx.inputs.len) : (i += 1) {
        if ((try call.sourceOutput(i)) != null) continue;
        const t = call.tx.inputs[i].previous_outpoint.txid.bytes;
        for (into.items) |x| if (eql(u8, &x, &t)) continue :outer;
        try into.append(call.arena, t);
    }
}
