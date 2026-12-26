//! ls_opns: the OpNS lookup service, the program `lookup` of the app `opns` (root registers it with
//! the overlay as `opns.lookup`), on skein-overlay's module `lookup`. Its facts are its own app's,
//! under `opns` (a callee states under its own name), each `{txid: bytes(32) internal byte order,
//! vout}` (`opns/output` adds `name`):
//!
//!   opns/name/<name>               the name's ORIGIN: output 2 of the mint that made it, stated once
//!                                  when that mint is admitted; <name> is output 1's domain (by position)
//!   opns/origin/<txid hex>.<vout>  for an origin: the outpoint the name is in, one version per landing
//!                                  (the origin itself the first); the newest counting one is where the
//!                                  name is now
//!   opns/output/<txid hex>.<vout>  for an outpoint a name is in (an origin, every landing): its origin
//!                                  and the name, `{txid, vout, name: text}`; the name is the mint's
//!                                  child at a mint, carried forward from the spent outpoint's own fact
//!                                  at a transfer; read when that outpoint is spent, to know whose name
//!                                  moved
//!   opns/listed/<name>             an outpoint the name landed in whose script is an OrdLock v2 listing
//!                                  (ordlock.zig); nothing is stated when a listing ends: a listing is
//!                                  live exactly while its output is unspent in the topic (it is spent
//!                                  when it is purchased or cancelled)
//!   opns/mine/<prefix>             the outpoint of that mine as it stands now, stated again on each mint
//!                                  from it (output 0: the mine restated; output 1: the child mine)
//!   opns/mine                      the root mine (the empty prefix; a fact name has no empty segment):
//!                                  the genesis's output 0, then output 0 of each mint from the root
//!   opns/market/fee/<txid hex>.<vout>
//!                                  an output paying the marketplace fee key of the outpoint a name was
//!                                  spent from, `{satoshis, listing}` (not an outpoint record): market.zig
//!
//! `<txid hex>` is display order. It states only on `outputAdmittedByTopic` of tm_opns (a restore is
//! told as an admission again and states the same content again); it writes nothing on a spend or a
//! rollback. What an admitted output is comes from the topic's own record of the transaction (its
//! live admit fact, stated before the lookups are called) and the one reading tm_opns judges with
//! (rule.zig): a mint (it retained a coin) makes mines at outputs 0 and 1 and a name at output 2; any
//! other admitted output is where a spent name coin's satoshi landed (`ordinal.land`), and that coin's
//! `opns/output` names the origin and the name. A version counts while the overlay's admit fact of the transaction
//! it names is live (the latest `overlay/admit/tm_opns/<txid>` stated and not the zero hash). A name's
//! current output is BURNED when it has a live spender in the topic (`overlay/spent/tm_opns/<outpoint>`
//! names a transaction whose admit is live) and no newer counting outpoint.
//!
//! The queries (BRC-24, through `/overlay/lookup`):
//!   {type: "name", name}             the name's current output (no context), or none (never mined,
//!                                    or burned)
//!   {type: "mine", name}             the name mined: its origin (`<txid>.2`); else the mine of its
//!                                    longest prefix that stands (`<txid>.0` or `.1`), its context the
//!                                    prefix's bytes (empty for the root); else none
//!   {type: "listed", before?, limit?} the live listings (admitted, no live spender in the topic),
//!                                    newest first (by the version of the listed fact naming the
//!                                    output), each with context dag-cbor {name, version: {tick, i}}
//!                                    (that listed fact's version); `before` ({tick, i}) the version of
//!                                    the last row seen, `limit` the most rows (none given: all)
//!   {type: "spender", outpoints: ["<txid hex>.<vout>", …]}
//!                                    one output per asked outpoint that has a counting spender in the
//!                                    topic (its latest `overlay/spent` names a transaction whose admit
//!                                    is live, and its `chain/tx` is held), in the order asked: the
//!                                    spender at the index of its INPUT that spends that outpoint, no
//!                                    context; the caller matches an output by the BEEF's last
//!                                    transaction's `inputs[outputIndex]`; `outpoints` missing or not a
//!                                    list, or an element not text `<64 hex>.<u32>`: BadQuery
//! A name that is empty or has a character outside the covenant's `[-0-9a-z]` is answered as none.
//!
//! Also served, by the page program's read `output` (`outputAnswer`; the row `GET
//! /opns/output/<txid hex>.<vout>`, role anyone): 200 `{"name", "origin": "<txid hex>.<vout>"}` from
//! that outpoint's `opns/output` while the outpoint's own transaction counts, for an outpoint the name
//! has left too (the fact is never removed); 404 `{"status": "error", "message": "no name at
//! <outpoint>"}`: no fact, the transaction's admit rolled back, or a path that names no outpoint.
const std = @import("std");
const cbor = @import("cbor");
const sk = @import("sk");
const c = @import("chain");
const lookup = @import("lookup");
const topic = @import("topic");
const contract = @import("contract.zig");
const rule = @import("rule.zig");
const ordlock = @import("ordlock.zig");
const market = @import("market.zig");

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

pub const Outpoint = rule.Outpoint;

// ---------------------------------------------------------------- names

/// `opns/mine` for the root (""), else `opns/mine/<prefix>`.
pub fn mineName(a: Allocator, prefix: []const u8) ![]const u8 {
    if (prefix.len == 0) return a.dupe(u8, APP ++ "/mine");
    return std.fmt.allocPrint(a, APP ++ "/mine/{s}", .{prefix});
}

/// `opns/name/<name>`.
pub fn nameName(a: Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, APP ++ "/name/{s}", .{name});
}

/// `opns/origin/<origin txid hex>.<vout>`.
pub fn originName(a: Allocator, origin: Outpoint) ![]const u8 {
    return std.fmt.allocPrint(a, APP ++ "/origin/{s}.{d}", .{ &hdr.toHex(origin.txid), origin.vout });
}

/// `opns/output/<txid hex>.<vout>`.
pub fn outputName(a: Allocator, at: Outpoint) ![]const u8 {
    return std.fmt.allocPrint(a, APP ++ "/output/{s}.{d}", .{ &hdr.toHex(at.txid), at.vout });
}

pub const listed_prefix = APP ++ "/listed/";

/// `opns/listed/<name>`.
pub fn listedName(a: Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, listed_prefix ++ "{s}", .{name});
}

/// The overlay's spent fact of a coin in tm_opns: `overlay/spent/<topic>/<txid hex>.<vout>`
/// (skein-overlay src/state.zig `spentName`). The overlay app states it; this service only reads it.
pub fn spentName(a: Allocator, at: Outpoint) ![]const u8 {
    return std.fmt.allocPrint(a, "overlay/spent/" ++ TOPIC ++ "/{s}.{d}", .{ &hdr.toHex(at.txid), at.vout });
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

fn put(a: Allocator, svc: *Service, name: []const u8, o: Outpoint) !void {
    var m = cbor.MapBuilder.init(a);
    try m.put("event", cbor.string(name));
    try m.put("txid", .{ .bytes = try a.dupe(u8, &o.txid) });
    try m.put("vout", cbor.int(o.vout));
    try svc.state(m.value());
}

/// `opns/output/<at>` = `{txid, vout, name}`: the origin and the name.
fn putOutput(a: Allocator, svc: *Service, at: Outpoint, origin: Outpoint, name: []const u8) !void {
    var m = cbor.MapBuilder.init(a);
    try m.put("event", cbor.string(try outputName(a, at)));
    try m.put("txid", .{ .bytes = try a.dupe(u8, &origin.txid) });
    try m.put("vout", cbor.int(origin.vout));
    try m.put("name", cbor.string(name));
    try svc.state(m.value());
}

/// What `opns/output` states: the origin and the name.
pub const OutputFact = struct { origin: Outpoint, name: []const u8 };

/// A `{txid, vout, name}` record, or null (none, or the zero hash). error.BadFacts: another shape
/// (`name` missing or not text, as `outpointOf` for `txid` / `vout`).
pub fn outputOf(r: ?Value) !?OutputFact {
    const origin = (try outpointOf(r)) orelse return null;
    const name = Value.str(r.?.get("name")) orelse return error.BadFacts;
    return .{ .origin = origin, .name = name };
}

/// A `{txid, vout}` record, or null (none, or the zero hash). error.BadFacts: another shape.
fn outpointOf(r: ?Value) !?Outpoint {
    const x = r orelse return null;
    if (x == .null) return null;
    const t = Value.bytesOf(x.get("txid")) orelse return error.BadFacts;
    if (t.len != 32) return error.BadFacts;
    const v = std.math.cast(u32, Value.intOf(x.get("vout")) orelse return error.BadFacts) orelse return error.BadFacts;
    return .{ .txid = t[0..32].*, .vout = v };
}

fn readTx(p: *anyopaque, a: Allocator, txid: [32]u8) anyerror!?topic.Transaction {
    const svc: *Service = @ptrCast(@alignCast(p));
    return topic.followed(svc, a, txid);
}

fn readAdmit(p: *anyopaque, a: Allocator, t: []const u8, txid: [32]u8) anyerror!?topic.Admit {
    const svc: *Service = @ptrCast(@alignCast(p));
    return topic.admitOf(svc, a, t, txid);
}

/// The admitted transaction as tm_opns judged it: the same transaction, BEEF and reads (the BEEF, then
/// `chain/tx`; the topic's admit facts), so the count is the topic's.
fn callFor(a: Allocator, svc: *Service, ev: lookup.Admitted, previous: []const u32) topic.Call {
    return .{
        .arena = a,
        .topic = TOPIC,
        .txid = ev.txid,
        .tx = ev.tx,
        .beef = ev.beef,
        .previous_coins = previous,
        .reader = .{ .ctx = svc, .read = readTx },
        .admits = .{ .ctx = svc, .read = readAdmit },
    };
}

/// The name `name` of `origin` is now in output `ev.vout`: the origin's new version, the outpoint's
/// origin and name, and the listing when the output's script is an OrdLock v2 listing.
fn enter(a: Allocator, svc: *Service, ev: lookup.Admitted, origin: Outpoint, name: []const u8) !void {
    const at: Outpoint = .{ .txid = ev.txid, .vout = ev.vout };
    try put(a, svc, try originName(a, origin), at);
    try putOutput(a, svc, at, origin, name);
    if (ev.vout >= ev.tx.outputs.len) return;
    if ((try ordlock.decode(a, ev.tx.outputs[ev.vout].locking_script.bytes)) != null) try put(a, svc, try listedName(a, name), at);
}

/// An output tm_opns admitted. The genesis's output 0: the root mine. Of a mint (its admit fact
/// retains a coin): output 0 or 1 a mine, output 2 a new name (output 1's domain) and its origin.
/// Any other: where a spent name coin landed (the coin among those the topic removed whose count lands
/// here); its `opns/output` names the origin and the name, carried forward, and what the transaction
/// paid to the fee key of that coin is stated (market.zig). Outputs of a mint that do
/// not decode as the tree's state
/// nothing; the call does not fail.
fn admitted(a: Allocator, svc: *Service, ev: lookup.Admitted) anyerror!void {
    if (!eql(u8, ev.topic, TOPIC)) return;
    if (eql(u8, &ev.txid, &contract.genesis_txid)) {
        const domain = contract.nodeAt(ev.txid, ev.tx.outputs, ev.vout) orelse return;
        return put(a, svc, try mineName(a, domain), .{ .txid = ev.txid, .vout = ev.vout });
    }
    const ad = (try topic.admitOf(svc, a, TOPIC, ev.txid)) orelse return;
    if (rule.isMint(ad) and ev.vout <= 2) {
        switch (ev.vout) {
            0, 1 => {
                const domain = contract.nodeAt(ev.txid, ev.tx.outputs, ev.vout) orelse return;
                try put(a, svc, try mineName(a, domain), .{ .txid = ev.txid, .vout = ev.vout });
            },
            else => {
                const m = contract.mint(ev.tx.outputs) orelse return;
                const origin: Outpoint = .{ .txid = ev.txid, .vout = 2 };
                try put(a, svc, try nameName(a, m.child), origin);
                try enter(a, svc, ev, origin, m.child);
            },
        }
        return;
    }
    // The name coins are the coins the topic removed (a mint retains only its mines).
    const call = callFor(a, svc, ev, ad.removed);
    for (ad.removed) |i| {
        if (i >= ev.tx.inputs.len) continue;
        // A count the topic could make: the same BEEF and a superset of `chain/tx`.
        const to = switch (try rule.land(call, i)) {
            .to => |k| k,
            else => continue,
        };
        if (to != ev.vout) continue;
        const p = ev.tx.inputs[i].previous_outpoint;
        const from = (try outputOf(try svc.latest(try outputName(a, .{ .txid = p.txid.bytes, .vout = p.index })))) orelse return;
        try market.record(a, svc, ev.tx, ev.txid, .{ .txid = p.txid.bytes, .vout = p.index });
        return enter(a, svc, ev, from.origin, from.name);
    }
}

// ---------------------------------------------------------------- the reads

/// A fact version, `{tick, i}` (the running step's own have no tick: they sort last).
pub const Version = struct {
    tick: i64,
    i: i64,

    fn of(v: ?Value) Version {
        const x = v orelse return .{ .tick = std.math.maxInt(i64), .i = 0 };
        const t = Value.intOf(x.get("tick"));
        const i = Value.intOf(x.get("i")) orelse 0;
        return .{
            .tick = if (t) |y| std.math.cast(i64, y) orelse std.math.maxInt(i64) else std.math.maxInt(i64),
            .i = std.math.cast(i64, i) orelse 0,
        };
    }

    pub fn lessThan(x: Version, y: Version) bool {
        if (x.tick != y.tick) return x.tick < y.tick;
        return x.i < y.i;
    }
};

/// Whether the transaction a version names counts: its latest admit fact in tm_opns is stated and
/// is not the zero hash.
fn counts(a: Allocator, svc: *Service, txid: [32]u8) !bool {
    return (try topic.admitOf(svc, a, TOPIC, txid)) != null;
}

fn history(a: Allocator, svc: *Service, name: []const u8) ![]const Value {
    var q = cbor.MapBuilder.init(a);
    try q.put("name", cbor.string(name));
    const rows = try svc.facts(q.value());
    if (rows != .array) return error.BadFacts;
    return rows.array;
}

const Found = struct { at: Outpoint, version: Version };

/// The newest version of `name` whose transaction counts, or null.
fn newest(a: Allocator, svc: *Service, name: []const u8) !?Found {
    const rows = try history(a, svc, name);
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        const o = (try outpointOf(rows[i].get("record"))) orelse continue;
        if (try counts(a, svc, o.txid)) return .{ .at = o, .version = Version.of(rows[i].get("version")) };
    }
    return null;
}

/// The newest version of `name` whose transaction counts, or null.
pub fn current(a: Allocator, svc: *Service, name: []const u8) !?Outpoint {
    return if (try newest(a, svc, name)) |f| f.at else null;
}

/// The outpoint's live spender in tm_opns: the transaction its latest spent fact names, when that
/// transaction's admit is live; null otherwise (no spent fact, the zero hash, the spender rolled back).
fn spender(a: Allocator, svc: *Service, at: Outpoint) !?[32]u8 {
    var q = cbor.MapBuilder.init(a);
    try q.put("name", cbor.string(try spentName(a, at)));
    try q.put("latest", .{ .bool = true });
    const rows = try svc.facts(q.value());
    if (rows != .array or rows.array.len == 0) return null;
    const row = rows.array[rows.array.len - 1];
    const id = sk.Id.fromValue(row.get("id")) orelse return null;
    if (id.isZero()) return null;
    const by = c.store.bitcoinHash(Value.cidOf(row.get("id")) orelse return null) orelse return null;
    return if (try counts(a, svc, by)) by else null;
}

/// Whether the outpoint has a live spender in tm_opns.
fn spentLive(a: Allocator, svc: *Service, at: Outpoint) !bool {
    return (try spender(a, svc, at)) != null;
}

/// Where the name of `origin` is now: the newest counting version of `opns/origin/<origin>`, or null
/// (none, or burned: that output has a live spender and no newer counting outpoint).
pub fn whereNow(a: Allocator, svc: *Service, origin: Outpoint) !?Outpoint {
    const f = (try newest(a, svc, try originName(a, origin))) orelse return null;
    if (try spentLive(a, svc, f.at)) return null;
    return f.at;
}

/// The name's current output: its origin, then where that is now; null when never mined or burned.
pub fn nameNow(a: Allocator, svc: *Service, name: []const u8) !?Outpoint {
    const origin = (try current(a, svc, try nameName(a, name))) orelse return null;
    return whereNow(a, svc, origin);
}

fn one(a: Allocator, o: Outpoint, context: ?[]const u8) !lookup.Answer {
    return .{ .output_list = try a.dupe(lookup.Output, &.{.{ .txid = o.txid, .vout = o.vout, .context = context }}) };
}

const none: lookup.Answer = .{ .output_list = &.{} };

/// One version of an `opns/listed/<name>` fact; `newer` the place of the name's next version.
const Listing = struct { at: ?Outpoint, name: []const u8, version: Version, newer: ?usize = null };

/// Every version of every `opns/listed/<name>`, oldest first (the kernel's prefix read: version order),
/// by ONE read of the facts.
fn listings(a: Allocator, svc: *Service) ![]const Listing {
    var q = cbor.MapBuilder.init(a);
    try q.put("prefix", cbor.string(listed_prefix));
    const rows = try svc.facts(q.value());
    if (rows != .array) return error.BadFacts;
    const all = try a.alloc(Listing, rows.array.len);
    var last = std.StringHashMap(usize).init(a);
    for (rows.array, all, 0..) |r, *l, i| {
        const full = Value.str(r.get("name")) orelse return error.BadFacts;
        if (!std.mem.startsWith(u8, full, listed_prefix)) return error.BadFacts;
        const name = full[listed_prefix.len..];
        l.* = .{ .at = try outpointOf(r.get("record")), .name = name, .version = Version.of(r.get("version")) };
        const e = try last.getOrPut(name);
        if (e.found_existing) all[e.value_ptr.*].newer = i;
        e.value_ptr.* = i;
    }
    return all;
}

/// Whether a listing is live: its output is in the topic (its transaction counts) and unspent there.
fn live(a: Allocator, svc: *Service, at: Outpoint) !bool {
    return try counts(a, svc, at.txid) and !try spentLive(a, svc, at);
}

/// Whether a version of the same name on an earlier page (not before `before`) is live, so the name was
/// answered there. The same output stated again (a restore) is as live as `l`, which is live.
fn answeredBefore(a: Allocator, svc: *Service, all: []const Listing, l: Listing, before: Version) !bool {
    var next = l.newer;
    while (next) |j| : (next = all[j].newer) {
        if (all[j].version.lessThan(before)) continue;
        const at = all[j].at orelse continue;
        if (std.meta.eql(at, l.at.?) or try live(a, svc, at)) return true;
    }
    return false;
}

/// The live listings: per name, the newest version of `opns/listed/<name>` whose output is in the
/// topic (its transaction counts) and unspent there (no live spender: `overlay/spent/tm_opns/<outpoint>`),
/// placed by that version; newest first, those before `before`, the first `limit`. The listed facts are
/// read once; whether a listing is live is read from the newest down, from `before`, and no further than
/// the page's last row.
fn listed(a: Allocator, svc: *Service, query: Value) !lookup.Answer {
    var before: ?Version = null;
    if (query.get("before")) |b| if (b != .null) {
        if (b != .map) return error.BadQuery;
        const t = Value.intOf(b.get("tick")) orelse return error.BadQuery;
        const i = Value.intOf(b.get("i")) orelse return error.BadQuery;
        before = .{ .tick = std.math.cast(i64, t) orelse return error.BadQuery, .i = std.math.cast(i64, i) orelse return error.BadQuery };
    };
    var limit: usize = std.math.maxInt(usize);
    if (query.get("limit")) |l| if (l != .null) {
        limit = std.math.cast(usize, Value.intOf(l) orelse return error.BadQuery) orelse return error.BadQuery;
    };
    const all = try listings(a, svc);
    var answered = std.StringHashMap(void).init(a);
    var outs: std.ArrayList(lookup.Output) = .empty;
    var i = all.len;
    while (i > 0 and outs.items.len < limit) {
        i -= 1;
        const l = all[i];
        if (before) |b| if (!l.version.lessThan(b)) continue;
        const at = l.at orelse continue;
        if (answered.contains(l.name)) continue;
        if (!try live(a, svc, at)) continue;
        try answered.put(l.name, {});
        if (before) |b| if (try answeredBefore(a, svc, all, l, b)) continue;
        var v = cbor.MapBuilder.init(a);
        try v.put("tick", cbor.int(l.version.tick));
        try v.put("i", cbor.int(l.version.i));
        var m = cbor.MapBuilder.init(a);
        try m.put("name", cbor.string(l.name));
        try m.put("version", v.value());
        try outs.append(a, .{ .txid = at.txid, .vout = at.vout, .context = try cbor.encode(a, m.value()) });
    }
    return .{ .output_list = outs.items };
}

/// `{type: "spender", outpoints: ["<txid hex>.<vout>", …]}`: one output per asked outpoint that has
/// a counting spender (`spender`) whose transaction the instance holds (`chain/tx`), in the order
/// asked: the spender at the index of its INPUT that spends that outpoint, no context. The caller
/// matches an output to its outpoint by the BEEF's last transaction (the spender) and its
/// `inputs[outputIndex]`. error.BadQuery: `outpoints` missing or not a list, or an element not text
/// `<64 hex>.<u32>`.
fn spenderAnswer(a: Allocator, svc: *Service, query: Value) !lookup.Answer {
    const list = query.get("outpoints") orelse return error.BadQuery;
    if (list != .array) return error.BadQuery;
    const asked = try a.alloc(Outpoint, list.array.len);
    for (list.array, asked) |x, *o| o.* = parseOutpoint(Value.str(x) orelse return error.BadQuery) orelse return error.BadQuery;
    var outs: std.ArrayList(lookup.Output) = .empty;
    for (asked) |at| {
        const by = (try spender(a, svc, at)) orelse continue;
        const t = (try topic.followed(svc, a, by)) orelse continue;
        const i = for (t.inputs, 0..) |in, j| {
            if (eql(u8, &in.previous_outpoint.txid.bytes, &at.txid) and in.previous_outpoint.index == at.vout) break j;
        } else return error.BadFacts; // the spent fact names a transaction that does not spend it
        try outs.append(a, .{ .txid = by, .vout = @intCast(i) });
    }
    return .{ .output_list = outs.items };
}

pub fn answer(a: Allocator, svc: *Service, query: Value) anyerror!lookup.Answer {
    if (query != .map) return error.BadQuery;
    const typ = Value.str(query.get("type")) orelse return error.BadQuery;
    if (eql(u8, typ, "listed")) return listed(a, svc, query);
    if (eql(u8, typ, "spender")) return spenderAnswer(a, svc, query);
    const name = Value.str(query.get("name")) orelse return error.BadQuery;
    const is_name = eql(u8, typ, "name");
    if (!is_name and !eql(u8, typ, "mine")) return error.BadQuery;
    if (!mintable(name)) return none;
    if (is_name) return if (try nameNow(a, svc, name)) |o| one(a, o, null) else none;
    if (try current(a, svc, try nameName(a, name))) |o| return one(a, o, null);
    var k = name.len;
    while (k > 0) {
        k -= 1;
        const prefix = name[0..k];
        if (try current(a, svc, try mineName(a, prefix))) |o| return one(a, o, try a.dupe(u8, prefix));
    }
    return none;
}

// ---------------------------------------------------------------- the outpoint route

/// The read row's path, a prefix: `GET /opns/output/<txid hex>.<vout>` (etc/app.json).
pub const output_path = "/" ++ APP ++ "/output/";

/// `<64 hex>.<u32>` (the txid in display order, either case) as an outpoint, or null.
pub fn parseOutpoint(text: []const u8) ?Outpoint {
    if (text.len < 66 or text[64] != '.') return null;
    const txid = hdr.fromHex(text[0..64]) catch return null;
    const vout = std.fmt.parseInt(u32, text[65..], 10) catch return null;
    return .{ .txid = txid, .vout = vout };
}

/// A read's answer `{status, type: application/json, body}`, the body `value` as JSON.
fn jsonAnswer(a: Allocator, status: u16, value: anytype) !Value {
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(value, .{}, &out.writer);
    var m = cbor.MapBuilder.init(a);
    try m.put("status", cbor.int(status));
    try m.put("type", cbor.string("application/json"));
    try m.put("body", .{ .bytes = out.written() });
    return m.value();
}

/// The outpoint route's answer (the page program's read `output`), through a read's context `cx`
/// (`a`, and `facts` as the kernel answers it): for `<txid hex>.<vout>` after `/opns/output/`, 200
/// `{"name", "origin": "<txid hex>.<vout>"}` from that outpoint's `opns/output` while the outpoint's
/// own transaction counts (the rule every read here uses), also once the name has left it (the fact
/// is never removed); 404 `{"status": "error", "message": "no name at <outpoint>"}` for no fact, a
/// rolled-back admit, or a path that names no outpoint. It writes nothing.
pub fn outputAnswer(cx: anytype, req: sk.Request) !Value {
    const a = cx.a;
    const asked = if (std.mem.startsWith(u8, req.path, output_path)) req.path[output_path.len..] else req.path;
    const missing = .{ .status = "error", .message = try std.fmt.allocPrint(a, "no name at {s}", .{asked}) };
    if (!std.mem.startsWith(u8, req.path, output_path)) return jsonAnswer(a, 404, missing);
    const at = parseOutpoint(asked) orelse return jsonAnswer(a, 404, missing);
    var q = cbor.MapBuilder.init(a);
    try q.put("name", cbor.string(try outputName(a, at)));
    try q.put("latest", .{ .bool = true });
    const rows = try cx.facts(q.value());
    if (rows != .array or rows.array.len == 0) return jsonAnswer(a, 404, missing);
    const fact = (try outputOf(rows.array[rows.array.len - 1].get("record"))) orelse return jsonAnswer(a, 404, missing);
    if ((try topic.admitOf(cx, a, TOPIC, at.txid)) == null) return jsonAnswer(a, 404, missing);
    const origin = try std.fmt.allocPrint(a, "{s}.{d}", .{ &hdr.toHex(fact.origin.txid), fact.origin.vout });
    return jsonAnswer(a, 200, .{ .name = fact.name, .origin = origin });
}

pub fn metadata(_: Allocator, _: []const u8) anyerror!lookup.Metadata {
    return .{ .name = "OpNS", .short_description = "OpNS: where a name is now, which names are listed, and which mine to mine a name from", .version = "0.7.0" };
}

pub fn documentation(_: Allocator, _: []const u8) anyerror![]const u8 {
    return
    \\# OpNS lookup service (ls_opns)
    \\
    \\BRC-24 queries, answered as output-lists (each output with its BEEF):
    \\
    \\- `{"type": "name", "name": "<name>"}`: the output the name is in now (no context; read the
    \\  output's script for a listing or a published profile), or none (never mined, or burned).
    \\- `{"type": "mine", "name": "<name>"}`: the name already mined: its origin (output 2 of the
    \\  mint that made it); else the mine to mine it from, the longest prefix of the name that stands
    \\  (output 0 or 1), its context the prefix (empty for the root); else none.
    \\- `{"type": "listed", "before"?: {"tick", "i"}, "limit"?: <n>}`: the live listings (an OrdLock
    \\  v2 output a name landed in, not yet spent: purchased or cancelled), newest first, each with
    \\  context dag-cbor `{name, version: {tick, i}}` (the version of the listed fact it came from);
    \\  `before` the last row's version (the next page), `limit` the most rows (none given: all).
    \\- `{"type": "spender", "outpoints": ["<txid hex>.<vout>", ...]}`: for each asked outpoint
    \\  that a transaction admitted in the topic spends, in the order asked, that spending
    \\  transaction, `outputIndex` the index of its INPUT that spends the outpoint (no context; for an
    \\  OrdLock v2 purchase it is also the seller's payout output). Match an output to the outpoint
    \\  asked by its BEEF's last transaction (the spender): its `inputs[outputIndex]` is that
    \\  outpoint. An unspent outpoint (or one whose spender was rolled back) has no output.
    \\
    \\A name that is empty or has a character outside `-`, `0-9`, `a-z` is answered as none.
    \\
    \\Also served by the app (not a BRC-24 query): `GET /opns/output/<txid hex>.<vout>` answers 200
    \\`{"name", "origin": "<txid hex>.<vout>"}` for an outpoint a name is or was in (its transaction
    \\admitted and not rolled back), else 404.
    ;
}

pub fn main() u8 {
    return lookup.program(@This());
}
