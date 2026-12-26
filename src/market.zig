//! The marketplace fee: a buyer's payment to this instance beside the price, in the purchase itself.
//! Two facts of the app `opns`:
//!
//!   opns/market/rate               {rate}: the fee in basis points of a listing's price (500 is 5%),
//!                                  what the page asks a buyer to pay; root states it (the request
//!                                  `/opns/market/rate`), 0 ends the fee
//!   opns/market/fee/<txid hex>.<vout>
//!                                  {satoshis, listing: "<txid hex>.<vout>"}: an output that pays the fee
//!                                  key of `listing`, the name's outpoint its transaction spent; stated by
//!                                  the lookup when the name's landing is admitted (lookup.zig `admitted`)
//!
//! THE FEE KEY of a listing (BRC-42 / BRC-43): the child of the instance's identity key under the
//! protocol `[1, "opns market fee"]`, key ID the listing's outpoint `<txid display hex>.<vout>`,
//! counterparty `anyone`. Anyone derives its public key from the identity key (the page does); only the
//! instance's key has the private one. The fee is paid to its P2PKH.
//!
//! What is stated is what was paid: nothing here reads the rate when a purchase comes, judges an amount
//! or refuses a transaction.
const std = @import("std");
const cbor = @import("cbor");
const chain = @import("chain");
const sk = @import("sk");
const dagjson = @import("dagjson");
const lookup = @import("lookup");
const bind = @import("bind.zig");
const rule = @import("rule.zig");

const bsvz = chain.bsvz;
const ProtoWallet = bsvz.wallet.proto_wallet.ProtoWallet;
const Value = cbor.Value;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const rate_fact = "opns/market/rate";
pub const fee_prefix = "opns/market/fee/";
/// The instance's identity key, `{key: 33 bytes}`: the kernel's fact, stated at its first step.
pub const identity_fact = "kernel/identity";

pub const protocol: bsvz.primitives.key_deriver.Protocol = .{ .security_level = 1, .name = "opns market fee" };

// ---------------------------------------------------------------- the fee key

/// The public key a fee for `listing` is paid to, at the instance whose identity key is `identity`.
pub fn feeKey(a: Allocator, identity: [33]u8, listing: rule.Outpoint) !bsvz.primitives.ec.PublicKey {
    return ProtoWallet.anyone().getPublicKey(a, .{
        .protocol = protocol,
        .key_id = try outpointText(a, listing),
        .counterparty = .{ .type_ = .other, .public_key = try bsvz.primitives.ec.PublicKey.fromSec1(&identity) },
        .for_self = false,
    });
}

/// The locking script of a fee for `listing`: P2PKH of its fee key.
pub fn feeScript(a: Allocator, identity: [33]u8, listing: rule.Outpoint) ![25]u8 {
    return bsvz.script.templates.p2pkh.encode((try feeKey(a, identity, listing)).hash160());
}

fn outpointText(a: Allocator, o: rule.Outpoint) ![]u8 {
    return bind.keyId(a, .{ .txid = o.txid, .vout = o.vout });
}

// ---------------------------------------------------------------- the fees paid

/// Each output of `tx` that pays the fee key of `listing` (the outpoint a name was spent from), stated
/// as `opns/market/fee/<txid>.<vout>`. No identity key stated: nothing.
pub fn record(a: Allocator, svc: *lookup.Service, tx: lookup.Transaction, txid: [32]u8, listing: rule.Outpoint) !void {
    const known = (try svc.latest(identity_fact)) orelse return;
    const key = Value.bytesOf(known.get("key")) orelse return error.BadFacts;
    if (key.len != 33) return error.BadFacts;
    const script = try feeScript(a, key[0..33].*, listing);
    for (tx.outputs, 0..) |o, i| {
        if (!eql(u8, o.locking_script.bytes, &script)) continue;
        const at = try outpointText(a, .{ .txid = txid, .vout = @intCast(i) });
        var m = cbor.MapBuilder.init(a);
        try m.put("event", cbor.string(try std.mem.concat(a, u8, &.{ fee_prefix, at })));
        try m.put("satoshis", cbor.int(o.satoshis));
        try m.put("listing", cbor.string(try outpointText(a, listing)));
        try svc.state(m.value());
    }
}

// ---------------------------------------------------------------- the rate

/// The rate a request's body sets: JSON `{"rate": <whole number, zero or above>}`; null: another body.
fn bodyRate(a: Allocator, body: []const u8) !?i128 {
    const b = dagjson.decode(a, body) catch |e| return if (e == error.OutOfMemory) e else null;
    const rate = Value.intOf(b.get("rate")) orelse return null;
    return if (rate < 0) null else rate;
}

/// Root's request `/opns/market/rate`, over a step's context: `opns/market/rate` stated and 200
/// `{"rate": n}`; a body that sets no rate: 400, nothing stated.
pub fn setRate(s: anytype, body: []const u8) !Value {
    const a = s.a;
    const rate = (try bodyRate(a, body)) orelse
        return (sk.Refuse{ .status = 400, .code = "ERR_INVALID_RATE", .reason = "want {\"rate\": <basis points>}, a whole number, 0 for no fee" }).response(a);
    var m = cbor.MapBuilder.init(a);
    try m.put("event", cbor.string(rate_fact));
    try m.put("rate", cbor.int(rate));
    _ = try s.state(m.value());
    return rateAnswer(a, rate);
}

/// The read `GET /opns/market`, over a read's context: 200 `{"rate": n}`, 0 when none was ever set.
pub fn market(r: anytype) !Value {
    var q = cbor.MapBuilder.init(r.a);
    try q.put("name", cbor.string(rate_fact));
    try q.put("latest", .{ .bool = true });
    const rows = try r.facts(q.value());
    if (rows != .array) return error.BadFacts;
    if (rows.array.len == 0) return rateAnswer(r.a, 0);
    const fact: Value = rows.array[rows.array.len - 1].get("record") orelse return error.BadFacts;
    return rateAnswer(r.a, Value.intOf(fact.get("rate")) orelse return error.BadFacts);
}

fn rateAnswer(a: Allocator, rate: i128) !Value {
    var body = cbor.MapBuilder.init(a);
    try body.put("rate", cbor.int(rate));
    var m = cbor.MapBuilder.init(a);
    try m.put("status", cbor.int(200));
    try m.put("type", cbor.string("application/json"));
    try m.put("body", .{ .bytes = try dagjson.encode(a, body.value()) });
    return m.value();
}
