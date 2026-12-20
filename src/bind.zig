//! The published profile of an OpNS name (the "bind"), read and CHECKED from a locking script: the
//! 1sat-sdk head format only (`docs/protocols/opns-paymail-bind.md`, key/value PushDrop fields). The
//! earlier positional bind is not read (the spec: "verifiers treat it as no bind").
//!
//!   <lock pubkey> OP_CHECKSIG
//!   "identity" <33-byte identity pubkey>
//!   "profile"  <dag-cbor {domain, name?, avatar?}>
//!   <field signature>
//!   OP_2DROP … OP_DROP
//!   [ OP_FALSE OP_IF "ord" … OP_ENDIF ]   ← optional
//!
//! The spec's "Verify" 3-7, with the field rules of its "Fields" section and of the reference
//! verifier (1sat-sdk `packages/wallet-server/src/paymail/resolve.ts:55-151`, `readBindFields`,
//! `verifyPushDropBind`; `packages/utils/src/fields.ts` `isIdentityKey`, `fieldPairs`,
//! `decodeProfile`):
//!
//! 1. PushDrop lock-before decode (bsvz `script.templates.pushdrop.decodeLockBefore`); at least
//!    three fields (a pair and the signature).
//! 2. The last field is the signature; the rest are key/value pairs (an odd count: a dangling key).
//! 3. Exactly one `identity`: 33 bytes, first byte 0x02 or 0x03. At most one `profile`: dag-cbor, a
//!    map, `domain` a non-empty text, `name` a text when present, `avatar` 36 bytes when present,
//!    other members ignored. Other keys are skipped.
//! 4. keyID `opns:<txid>_<vout>` of the name coin spent to make this output (the caller supplies it:
//!    the coin the name's satoshi came from; the reference verifier assumes `tx.inputs[0]`).
//! 5. The lock pubkey equals the identity's child under protocol `[0, "onesat"]`, that keyID,
//!    counterparty `anyone` (bsvz `ProtoWallet.anyone().getPublicKey`, counterparty = the identity,
//!    for_self false), and the signature verifies over the concatenation of every field before it
//!    with the same derivation (`ProtoWallet.anyone().verifySignature`).
//!
//! Anything that fails is "no bind" (null). The spec sets no other rule and none is added.
//!
//! As pinned, bsvz's `decodeLockBefore` refuses a script with anything after the drops, where ts-sdk
//! `PushDrop.decode` and go-sdk `pushdrop.Decode` stop at the first drop: a bind carrying the optional
//! inscription reads as no bind until the pin moves (test "bind: an inscription after the drops …").
const std = @import("std");
const chain = @import("chain");
const cbor = @import("cbor");

const bsvz = chain.bsvz;
const pushdrop = bsvz.script.templates.pushdrop;
const ProtoWallet = bsvz.wallet.proto_wallet.ProtoWallet;
const ec = bsvz.primitives.ec;
const Value = cbor.Value;

/// The protocol of the lock key and the field signature (1sat-sdk `P1SAT_PROTOCOL`).
pub const protocol: bsvz.primitives.key_deriver.Protocol = .{ .security_level = 0, .name = "onesat" };
pub const identity_field = "identity";
pub const profile_field = "profile";

/// An outpoint: txid in internal byte order (as a parsed transaction's input names it), vout.
pub const Outpoint = struct { txid: [32]u8, vout: u32 };

pub const Profile = struct {
    domain: []const u8,
    name: ?[]const u8 = null,
    /// The avatar's origin outpoint: txid internal order ‖ vout little-endian.
    avatar: ?[36]u8 = null,
};

pub const Bind = struct {
    identity: [33]u8,
    profile: ?Profile = null,
};

/// The keyID: `opns:<txid display hex>_<vout>` (1sat-sdk `opnsRegisterKeyId`).
pub fn keyId(a: std.mem.Allocator, coin: Outpoint) ![]u8 {
    var display = coin.txid;
    std.mem.reverse(u8, &display);
    return std.fmt.allocPrint(a, "opns:{s}_{d}", .{ &std.fmt.bytesToHex(display, .lower), coin.vout });
}

/// The checked bind `script` holds, made by spending the name coin `coin`, or null: no bind.
pub fn read(a: std.mem.Allocator, script: []const u8, coin: Outpoint) !?Bind {
    const decoded = (pushdrop.decodeLockBefore(a, bsvz.script.Script.init(script)) catch |e| {
        if (e == error.OutOfMemory) return e;
        return null;
    }) orelse return null;
    const fields = decoded.fields;
    if (fields.len < 3) return null;
    const signature = fields[fields.len - 1];
    const pairs = fields[0 .. fields.len - 1];
    if (pairs.len % 2 != 0) return null;

    var identity: ?[33]u8 = null;
    var profile: ?Profile = null;
    var saw_profile = false;
    var i: usize = 0;
    while (i < pairs.len) : (i += 2) {
        const key = pairs[i];
        const value = pairs[i + 1];
        if (std.mem.eql(u8, key, identity_field)) {
            if (identity != null) return null;
            if (value.len != 33 or (value[0] != 0x02 and value[0] != 0x03)) return null;
            identity = value[0..33].*;
        } else if (std.mem.eql(u8, key, profile_field)) {
            if (saw_profile) return null;
            saw_profile = true;
            profile = (try profileOf(a, value)) orelse return null;
        }
    }
    const id = identity orelse return null;

    const id_key = ec.PublicKey.fromSec1(&id) catch return null;
    const key_id = try keyId(a, coin);
    const counterparty: bsvz.primitives.key_deriver.Counterparty = .{ .type_ = .other, .public_key = id_key };
    const anyone = ProtoWallet.anyone();
    const want = anyone.getPublicKey(a, .{ .protocol = protocol, .key_id = key_id, .counterparty = counterparty, .for_self = false }) catch |e| {
        if (e == error.OutOfMemory) return e;
        return null;
    };
    if (!std.mem.eql(u8, &want.toCompressedSec1(), &decoded.locking_pubkey.bytes)) return null;

    const data = try std.mem.concat(a, u8, pairs);
    anyone.verifySignature(a, .{ .protocol = protocol, .key_id = key_id, .counterparty = counterparty, .data = data, .signature = signature }) catch |e| {
        if (e == error.OutOfMemory) return e;
        return null;
    };
    return .{ .identity = id, .profile = profile };
}

/// The `profile` value read as 1sat-sdk `decodeProfile` reads it, or null when it is malformed.
fn profileOf(a: std.mem.Allocator, bytes: []const u8) !?Profile {
    const m = cbor.decode(a, bytes) catch |e| {
        if (e == error.OutOfMemory) return e;
        return null;
    };
    if (m != .map) return null;
    const domain = Value.str(m.get("domain")) orelse return null;
    if (domain.len == 0) return null;
    var p: Profile = .{ .domain = domain };
    if (m.get("name")) |n| p.name = Value.str(n) orelse return null;
    if (m.get("avatar")) |v| {
        const b = Value.bytesOf(v) orelse return null;
        if (b.len != 36) return null;
        p.avatar = b[0..36].*;
    }
    return p;
}
