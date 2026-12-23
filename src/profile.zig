//! profile: the program that answers what an outpoint PUBLISHES, for another app of the instance (the
//! `handles` app registers a name from it): the call function `opns.profile.published`, unnamed (no
//! grant), from a check, a read or a step alike. It reads this app's facts and the overlay's and runs the
//! profile check (bind.zig); it writes nothing.
//!
//!   published  {outpoint: "<txid hex>.<vout>"}
//!              → null: no name is (or was) in that outpoint, or its transaction is not admitted in
//!                tm_opns (never, or rolled back)
//!              → {name, profile: null | {identity: bytes(33), domain, name?, avatar?: bytes(36)}}
//!
//! `profile` is null when the output's script is no valid published profile: a mint's own output, a
//! transfer, a listing, a bind that names no profile, a bind that does not verify. Whether the outpoint
//! is where the name is NOW is not answered here: the lookup's query `name` says that.
const std = @import("std");
const cbor = @import("cbor");
const sk = @import("sk");
const topic = @import("topic");
const bind = @import("bind.zig");
const rule = @import("rule.zig");
const opns_lookup = @import("lookup.zig");

const Value = cbor.Value;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub fn main() u8 {
    return sk.program(.{ .functions = .{ .published = published } });
}

fn published(c: *sk.Call, arg: Value) anyerror!Value {
    return publishedAnswer(c, arg);
}

/// `opns/output/<at>`, latest: the origin and the name of the outpoint, or null.
fn outputAt(cx: anytype, at: rule.Outpoint) !?opns_lookup.OutputFact {
    const a = cx.a;
    var q = cbor.MapBuilder.init(a);
    try q.put("name", cbor.string(try opns_lookup.outputName(a, at)));
    try q.put("latest", .{ .bool = true });
    const rows = try cx.facts(q.value());
    if (rows != .array or rows.array.len == 0) return null;
    return opns_lookup.outputOf(rows.array[rows.array.len - 1].get("record"));
}

/// The answer over a context (`a`, `facts`: an `*sk.Call`, or a test's).
pub fn publishedAnswer(cx: anytype, arg: Value) !Value {
    const a = cx.a;
    const text = Value.str(arg.get("outpoint")) orelse return error.BadArgs;
    const at = opns_lookup.parseOutpoint(text) orelse return error.BadArgs;
    const fact = (try outputAt(cx, at)) orelse return .null;
    const admit = (try topic.admitOf(cx, a, opns_lookup.TOPIC, at.txid)) orelse return .null;
    var m = cbor.MapBuilder.init(a);
    try m.put("name", cbor.string(fact.name));
    try m.put("profile", try profileAt(cx, at, fact.origin, admit));
    return m.value();
}

/// The profile the output at `at` publishes, checked against the coin it was made from: among the
/// inputs the topic removed (the name coins it spent), the one that held this name (its `opns/output`
/// names the same origin; a name is in one coin at a time). None (a mint's own output): null.
fn profileAt(cx: anytype, at: rule.Outpoint, origin: rule.Outpoint, admit: topic.Admit) !Value {
    const a = cx.a;
    const tx = (try topic.followed(cx, a, at.txid)) orelse return .null;
    if (at.vout >= tx.outputs.len) return .null;
    for (admit.removed) |i| {
        if (i >= tx.inputs.len) continue;
        const p = tx.inputs[i].previous_outpoint;
        const from = (try outputAt(cx, .{ .txid = p.txid.bytes, .vout = p.index })) orelse continue;
        if (from.origin.vout != origin.vout or !eql(u8, &from.origin.txid, &origin.txid)) continue;
        const b = (try bind.read(a, tx.outputs[at.vout].locking_script.bytes, .{ .txid = p.txid.bytes, .vout = p.index })) orelse return .null;
        const pr = b.profile orelse return .null;
        var m = cbor.MapBuilder.init(a);
        try m.put("identity", .{ .bytes = try a.dupe(u8, &b.identity) });
        try m.put("domain", cbor.string(pr.domain));
        if (pr.name) |n| try m.put("name", cbor.string(n));
        if (pr.avatar) |v| try m.put("avatar", .{ .bytes = try a.dupe(u8, &v) });
        return m.value();
    }
    return .null;
}
