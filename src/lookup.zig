//! ls_opns: the OpNS lookup service, the program `lookup` of the app `opns` (root registers it with
//! the overlay as `opns.lookup`), on skein-overlay's module `lookup`. Its facts are its own app's,
//! under `opns` (a callee states under its own name), each `{txid: bytes(32) internal byte order,
//! vout}`:
//!
//!   opns/name/<name>     the name's outpoint (<mint txid>.2), stated when the mint making it is
//!                        admitted; <name> is output 1's domain (read by position)
//!   opns/mine/<prefix>   the outpoint of that mine as it stands now, stated again on each mint from it
//!                        (output 0: the mine restated; output 1: the child mine)
//!   opns/mine            the root mine (the empty prefix; a fact name has no empty segment): the
//!                        genesis's output 0, then output 0 of each mint from the root
//!
//! It states only on `outputAdmittedByTopic` of tm_opns (a restore is told as an admission again and
//! states the same content again); it writes nothing on a spend or a rollback. Whether a version
//! counts is read from the overlay's admit fact of the transaction that version names: the latest
//! `overlay/admit/tm_opns/<txid>` stated and not the zero hash. A read takes the newest version that
//! counts.
//!
//! The query (BRC-24, through `/overlay/lookup`): `{type: "name" | "mine", name}`.
//!   name   the name's output (`<txid>.2`, no context), or none
//!   mine   the name mined: its output (`<txid>.2`); else the mine of its longest prefix that stands
//!          (`<txid>.0` or `.1`), its context the prefix's bytes (empty for the root); else none
//! A name that is empty or has a character outside the covenant's `[-0-9a-z]` is answered as none.
const std = @import("std");
const cbor = @import("cbor");
const sk = @import("sk");
const c = @import("chain");
const lookup = @import("lookup");
const contract = @import("contract.zig");

const Value = cbor.Value;
const Allocator = std.mem.Allocator;
const Service = lookup.Service;
const eql = std.mem.eql;
const hdr = c.header;

/// The topic this service serves: the events it takes and the admit facts it reads. A lookup
/// registration names no topic, and the engine tells every registered service every topic's events.
pub const TOPIC = "tm_opns";

/// The app its facts are stated under (this program's).
pub const APP = "opns";

pub const spec: lookup.Spec = .{
    .answer = answer,
    .admitted = admitted,
};

pub const Outpoint = struct { txid: [32]u8, vout: u32 };

// ---------------------------------------------------------------- names

/// The overlay's admit fact of `txid` in tm_opns: `overlay/admit/<topic>/<txid hex, display order>`
/// (skein-overlay docs/OVERLAY.md, "The facts"). The overlay app states it; this service only reads it.
pub fn admitName(a: Allocator, txid: [32]u8) ![]const u8 {
    return std.fmt.allocPrint(a, "overlay/admit/" ++ TOPIC ++ "/{s}", .{&hdr.toHex(txid)});
}

/// `opns/mine` for the root (""), else `opns/mine/<prefix>`.
pub fn mineName(a: Allocator, prefix: []const u8) ![]const u8 {
    if (prefix.len == 0) return a.dupe(u8, APP ++ "/mine");
    return std.fmt.allocPrint(a, APP ++ "/mine/{s}", .{prefix});
}

/// `opns/name/<name>`.
pub fn nameName(a: Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, APP ++ "/name/{s}", .{name});
}

/// Whether `name` is a name the covenant can mint: not empty, all `-`, `0-9`, `a-z`
/// (contract.zig `Mint`).
pub fn mintable(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| switch (ch) {
        '-', '0'...'9', 'a'...'z' => {},
        else => return false,
    };
    return true;
}

// ---------------------------------------------------------------- the hooks

fn put(a: Allocator, svc: *Service, name: []const u8, txid: [32]u8, vout: u32) !void {
    var m = cbor.MapBuilder.init(a);
    try m.put("event", cbor.string(name));
    try m.put("txid", .{ .bytes = try a.dupe(u8, &txid) });
    try m.put("vout", cbor.int(vout));
    try svc.state(m.value());
}

/// An output tm_opns admitted: output 0 or 1 is a mine (the genesis's output 0 the root), output 2 a
/// mint's name (output 1's domain). Outputs that do not decode as the tree's (nothing the covenant
/// makes) state nothing; the call does not fail.
fn admitted(a: Allocator, svc: *Service, ev: lookup.Admitted) anyerror!void {
    if (!eql(u8, ev.topic, TOPIC)) return;
    switch (ev.vout) {
        0, 1 => {
            const domain = contract.nodeAt(ev.txid, ev.tx.outputs, ev.vout) orelse return;
            try put(a, svc, try mineName(a, domain), ev.txid, ev.vout);
        },
        2 => {
            const m = contract.mint(ev.tx.outputs) orelse return;
            try put(a, svc, try nameName(a, m.child), ev.txid, 2);
        },
        else => {},
    }
}

// ---------------------------------------------------------------- the reads

/// Whether the transaction a version names counts: its latest admit fact in tm_opns is stated and
/// is not the zero hash (skein-overlay src/state.zig `isZero`).
fn counts(a: Allocator, svc: *Service, txid: [32]u8) !bool {
    var q = cbor.MapBuilder.init(a);
    try q.put("name", cbor.string(try admitName(a, txid)));
    try q.put("latest", .{ .bool = true });
    const rows = try svc.facts(q.value());
    if (rows != .array or rows.array.len == 0) return false;
    const id = sk.Id.fromValue(rows.array[rows.array.len - 1].get("id")) orelse return false;
    return !id.isZero();
}

/// The newest version of `name` whose transaction counts, or null.
pub fn current(a: Allocator, svc: *Service, name: []const u8) !?Outpoint {
    var q = cbor.MapBuilder.init(a);
    try q.put("name", cbor.string(name));
    const rows = try svc.facts(q.value());
    if (rows != .array) return error.BadFacts;
    var i = rows.array.len;
    while (i > 0) {
        i -= 1;
        const r = rows.array[i].get("record") orelse continue;
        if (r == .null) continue;
        const t = Value.bytesOf(r.get("txid")) orelse return error.BadFacts;
        if (t.len != 32) return error.BadFacts;
        const v = std.math.cast(u32, Value.intOf(r.get("vout")) orelse return error.BadFacts) orelse return error.BadFacts;
        const txid: [32]u8 = t[0..32].*;
        if (try counts(a, svc, txid)) return .{ .txid = txid, .vout = v };
    }
    return null;
}

fn one(a: Allocator, o: Outpoint, context: ?[]const u8) !lookup.Answer {
    return .{ .output_list = try a.dupe(lookup.Output, &.{.{ .txid = o.txid, .vout = o.vout, .context = context }}) };
}

const none: lookup.Answer = .{ .output_list = &.{} };

pub fn answer(a: Allocator, svc: *Service, query: Value) anyerror!lookup.Answer {
    if (query != .map) return error.BadQuery;
    const typ = Value.str(query.get("type")) orelse return error.BadQuery;
    const name = Value.str(query.get("name")) orelse return error.BadQuery;
    const is_name = eql(u8, typ, "name");
    if (!is_name and !eql(u8, typ, "mine")) return error.BadQuery;
    if (!mintable(name)) return none;
    if (try current(a, svc, try nameName(a, name))) |o| return one(a, o, null);
    if (is_name) return none;
    var k = name.len;
    while (k > 0) {
        k -= 1;
        const prefix = name[0..k];
        if (try current(a, svc, try mineName(a, prefix))) |o| return one(a, o, try a.dupe(u8, prefix));
    }
    return none;
}

pub fn metadata(_: Allocator, _: []const u8) anyerror!lookup.Metadata {
    return .{ .name = "OpNS", .short_description = "OpNS: where a name's outpoint is, and which mine to mine a name from", .version = "0.3.0" };
}

pub fn documentation(_: Allocator, _: []const u8) anyerror![]const u8 {
    return
    \\# OpNS lookup service (ls_opns)
    \\
    \\BRC-24 queries, answered as output-lists (each output with its BEEF):
    \\
    \\- `{"type": "name", "name": "<name>"}`: the name's output (output 2 of the mint that made it),
    \\  or none.
    \\- `{"type": "mine", "name": "<name>"}`: the name already mined: its output (output 2); else the
    \\  mine to mine it from, the longest prefix of the name that stands (output 0 or 1), its context
    \\  the prefix (empty for the root); else none.
    \\
    \\A name that is empty or has a character outside `-`, `0-9`, `a-z` is answered as none.
    ;
}

pub fn main() u8 {
    return lookup.program(@This());
}
