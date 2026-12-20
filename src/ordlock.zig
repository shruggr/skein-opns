//! The OrdLock v2 listing, recognised from a locking script alone (the canonical v2: the 472-byte
//! template, SIGHASH_SINGLE payout binding). A listing holds two things: the hash160 of the key that
//! may cancel (`seller`) and one complete serialized output (`payOutput`: 8-byte price ‖ varint ‖
//! payout script) that a purchase must pay at the listing's own input index. Nothing in it is signed;
//! it is read, not verified.
//!
//! Read as both references read it: 1sat-stack `pkg/template/ordlock/ordlock_v2.go:23-89`
//! (`DecodeV2`) and 1sat-sdk `packages/templates/src/ordlock/ordlockV2.ts:294-323` (`decode`, slots
//! read by `runar/slots.ts` `readSlots`):
//!
//! 1. find the 436-byte invariant prefix anywhere in the script (bytes before it, such as an
//!    inscription envelope, are not looked at);
//! 2. walk the template against the script byte for byte, reading ONE push at each constructor slot
//!    (template offset 436: `payOutput`; 468: `seller`), every other byte equal to the template's;
//!    bytes after the template (such as MAP metadata) are not looked at;
//! 3. `seller` is 20 bytes; `payOutput` reads as one serialized output (bsvz `Output.parse`, as the
//!    Go reference's `TransactionOutput.ReadFrom`): its satoshis are the price, its script the payout.
//!
//! The slot push is any push opcode, 0x00 to OP_PUSHDATA4 (the SDK's `readPush`, slots.ts:38-68).
//! The Go reference's `readPushAt` (ordlock_v2.go:96-129) refuses OP_0 and OP_PUSHDATA4 at a slot;
//! OP_0 gives an empty push that step 3 refuses anyway, so the two differ only on a payout of more
//! than 65,535 bytes pushed with OP_PUSHDATA4, which this reads as the SDK does.
const std = @import("std");
const chain = @import("chain");
const ins = @import("inscription");

const Output = chain.bsvz.transaction.Output;
pub const Satoshis = chain.bsvz.primitives.money.Satoshis;

/// The full v2 locking script with OP_0 (0x00) placeholders at each constructor slot: the `script`
/// of ordlock-v2 `runar/artifacts/OrdLockV2Batch.head.json` (bbbb794), byte-identical to 1sat-stack
/// `pkg/template/ordlock/constants_v2.go:16` (`OrdLockV2Template`) and the SDK's vendored artifact.
pub const template_hex = "76009c637576ab76aa517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f517f7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e01007e8100011f80517e9321414136d08c5ed2bf3ba048afe6dcaebafeffffffffffffffffffffffffffffff007d97785296789f527952798d9495937776927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f76927f7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e7c7e827c7e23022079be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798027c7e827c7e01307c7e01c37e2102b405d7f0322a89d0f9f3a98e6f938fdc1c969a8d1382a2bf66a71ae74a1e83b0ad6900aa7c820128947f7701207f758767519d7b0a6f6c323a63616e63656c8876a90088ac68";
pub const template: [template_hex.len / 2]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var out: [template_hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, template_hex) catch unreachable;
    break :blk out;
};

/// The constructor slots (the artifact's `constructorSlots`): template offset → which argument.
pub const pay_output_slot: usize = 436;
pub const seller_slot: usize = 468;

/// The invariant leading run up to the first slot, identical in every v2 listing.
pub const prefix = template[0..pay_output_slot];

pub const Listing = struct {
    /// hash160 of the key that may cancel.
    seller: [20]u8,
    /// The payout output's satoshis: the price.
    price: Satoshis,
    /// The payout output's locking script.
    payout_script: []const u8,
    /// The `payOutput` push as it stands: the serialized output a purchase must pay.
    pay_output: []const u8,
};

/// The OrdLock v2 listing `script` holds, or null when it holds none. `a` holds the payout script
/// (bsvz `Output.parse` copies it).
pub fn decode(a: std.mem.Allocator, script: []const u8) !?Listing {
    const start = std.mem.indexOf(u8, script, prefix) orelse return null;
    var seller: ?[]const u8 = null;
    var pay: ?[]const u8 = null;
    var ti: usize = 0;
    var di: usize = start;
    while (ti < template.len) {
        if (ti == pay_output_slot or ti == seller_slot) {
            if (di >= script.len or script[di] > 0x4e) return null; // not a push opcode
            const op = ins.readOp(script, &di) orelse return null;
            if (ti == pay_output_slot) pay = op.data else seller = op.data;
            ti += 1;
            continue;
        }
        if (di >= script.len or script[di] != template[ti]) return null;
        ti += 1;
        di += 1;
    }
    const s = seller.?;
    if (s.len != 20) return null;
    const p = pay.?;
    const parsed = Output.parse(a, p) catch |e| {
        if (e == error.OutOfMemory) return e;
        return null;
    };
    return .{
        .seller = s[0..20].*,
        .price = parsed.output.satoshis,
        .payout_script = parsed.output.locking_script.bytes,
        .pay_output = p,
    };
}
