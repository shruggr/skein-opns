//! skein-opns's native tests (`zig build test`; the working directory is the repo root, where the
//! fixtures are read from: src/fixtures/opns/<txid>.hex).
//!
//! The programs are called through skein-overlay's contract dispatch (`topic.handle`, `lookup.handle`)
//! over a small mocked kernel. The engine's part around them (the previous coins, the admit fact, the
//! lookup calls, a rollback, a restore) is played here in test code, each step as skein-overlay does it
//! (cited where it is played); the engine itself runs only in gohost's end-to-end test
//! (`TestOverlayOpNS`).
const std = @import("std");
const testing = std.testing;
const w = @import("chain");
const cbor = @import("cbor");
const sk = @import("sk");
const topic = @import("topic");
const lookup = @import("lookup");
const ins = @import("inscription");
const contract = @import("src/contract.zig");
const opns_topic = @import("src/topic.zig");
const opns_lookup = @import("src/lookup.zig");

const bsvz = w.bsvz;
const Value = cbor.Value;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const Tx = bsvz.transaction.Transaction;
const hdr = w.header;

// --- the fixtures ---

/// The 33 mainnet transactions, raw, by txid (internal order).
const Fixtures = struct {
    raws: std.AutoHashMap([32]u8, []const u8),

    fn load(a: std.mem.Allocator) !Fixtures {
        const io = testing.io;
        var dir = try std.Io.Dir.cwd().openDir(io, "src/fixtures/opns", .{ .iterate = true });
        defer dir.close(io);
        var raws = std.AutoHashMap([32]u8, []const u8).init(a);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".hex")) continue;
            const text = std.mem.trim(u8, try dir.readFileAlloc(io, e.name, a, .unlimited), " \r\n\t");
            const raw = try a.alloc(u8, text.len / 2);
            _ = try std.fmt.hexToBytes(raw, text);
            const txid = w.beef.txidOf(raw);
            try testing.expectEqualStrings(e.name[0..64], &w.header.toHex(txid));
            try raws.put(txid, raw);
        }
        return .{ .raws = raws };
    }

    /// The fixture whose display txid starts with `p` (exactly one).
    fn get(f: Fixtures, p: []const u8) []const u8 {
        var found: ?[]const u8 = null;
        var it = f.raws.iterator();
        while (it.next()) |kv| if (std.mem.startsWith(u8, &w.header.toHex(kv.key_ptr.*), p)) {
            if (found != null) @panic("two fixtures share the prefix");
            found = kv.value_ptr.*;
        };
        return found orelse @panic("no such fixture");
    }

    fn tx(f: Fixtures, a: std.mem.Allocator, p: []const u8) !Tx {
        return Tx.parse(a, f.get(p));
    }
};

fn txidOf(f: Fixtures, p: []const u8) [32]u8 {
    return w.beef.txidOf(f.get(p));
}

fn out(t: Tx, i: usize) []const u8 {
    return t.outputs[i].locking_script.bytes;
}

/// The mints among the fixtures: those whose output 1 is a node of the tree.
fn mints(a: std.mem.Allocator, f: Fixtures) ![]const Tx {
    var list: std.ArrayList(Tx) = .empty;
    var it = f.raws.valueIterator();
    while (it.next()) |raw| {
        const t = try Tx.parse(a, raw.*);
        if (t.outputs.len > 1 and contract.decode(out(t, 1)) != null) try list.append(a, t);
    }
    return list.items;
}

// The connected lineage (plan-opns-app.md section B): txid prefix, the name it mints.
const lineage = [_][2][]const u8{
    .{ "935e2a47", "s" }, .{ "2b00ff12", "j" }, .{ "29ad92e0", "sh" }, .{ "2b17a6c5", "shr" }, .{ "2320c9d7", "a" }, .{ "613a8a5d", "sc" },
};
// Some of the others (not connected to the genesis inside the fixtures).
const others = [_][2][]const u8{
    .{ "4953bef7", "bitcoinsa" }, .{ "c7a8c039", "bitcoinschema" }, .{ "3437b64b", "yoursp" }, .{ "2e96f3e0", "1satg" },
    .{ "397ccdfd", "zq" },        .{ "43ba09cc", "spacemonkey" },   .{ "d7e74f7e", "e-c" },    .{ "2df96a4d", "bsvdirect1" },
};

// --- P1: the contract-state decoder ---

test "contract: the prefix is 5,892 bytes and starts the genesis output, whose state is empty and does not decode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    try testing.expectEqual(@as(u32, 33), f.raws.count());
    try testing.expectEqual(@as(usize, 5892), contract.prefix.len);
    const g = try f.tx(a, "58b7558e");
    try testing.expectEqualSlices(u8, &contract.genesis_txid, &txidOf(f, "58b7558e"));
    const root = out(g, 0);
    try testing.expectEqual(@as(usize, 5904), root.len);
    try testing.expect(std.mem.startsWith(u8, root, &contract.prefix));
    try testing.expect(contract.decode(root) == null);
    const s = contract.state(root).?;
    try testing.expectEqual(@as(usize, 0), s.id.len);
    try testing.expectEqualSlices(u8, &.{0x00}, s.claimed);
    try testing.expectEqual(@as(usize, 0), s.domain.len);
    try testing.expectEqual(@as(usize, 0), s.pow.len);
    // Its other outputs are P2PKH: no node.
    for (1..g.outputs.len) |i| try testing.expect(contract.state(out(g, i)) == null);
}

test "contract: every mint's outputs 0 and 1 decode as nodes of the tree; output 1's domain extends output 0's by one character" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    const ms = try mints(a, f);
    try testing.expectEqual(@as(usize, 23), ms.len);
    for (ms) |t| {
        const n0 = contract.decode(out(t, 0)).?;
        const n1 = contract.decode(out(t, 1)).?;
        for ([_]contract.State{ n0, n1 }) |n| {
            try testing.expectEqualSlices(u8, &contract.genesisId(), n.id);
            try testing.expectEqual(@as(usize, 32), n.pow.len);
        }
        try testing.expectEqual(n0.domain.len + 1, n1.domain.len);
        try testing.expectEqualStrings(n0.domain, n1.domain[0 .. n1.domain.len - 1]);
        // Both new nodes carry the same proof of work (the new seed).
        try testing.expectEqualSlices(u8, n0.pow, n1.pow);
        // Output 2 is the name, not a node; the covenant's envelope in it inscribes output 1's domain.
        try testing.expect(contract.decode(out(t, 2)) == null);
        try testing.expectEqualStrings(n1.domain, ins.envelope(out(t, 2)).?.content);
        // Read by position: the mint is output 0's and output 1's domains.
        const m = contract.mint(t.outputs).?;
        try testing.expectEqualStrings(n0.domain, m.node);
        try testing.expectEqualStrings(n1.domain, m.child);
    }
    for (lineage ++ others) |x| {
        const t = try f.tx(a, x[0]);
        try testing.expectEqualStrings(x[1], contract.decode(out(t, 1)).?.domain);
    }
    // 935e2a47: the root restated (domain "") and `s`; 29ad92e0: `s` restated and `sh`.
    try testing.expectEqualStrings("", contract.decode(out(try f.tx(a, "935e2a47"), 0)).?.domain);
    try testing.expectEqualStrings("s", contract.decode(out(try f.tx(a, "29ad92e0"), 0)).?.domain);
}

test "contract: P2PKH outputs and a changed id do not decode; nodeAt reads by position" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    const fund = try f.tx(a, "0be75a1c");
    for (0..fund.outputs.len) |i| try testing.expect(contract.decode(out(fund, i)) == null);
    // One byte of the id flipped: the prefix and a state still, but not this tree's node.
    const m = try f.tx(a, "935e2a47");
    const flipped = try a.dupe(u8, out(m, 0));
    flipped[contract.prefix.len + 3] ^= 0x01; // OP_RETURN OP_FALSE 0x24 <id…>
    try testing.expect(contract.state(flipped) != null);
    try testing.expect(contract.decode(flipped) == null);
    // nodeAt: the genesis output is the root (""), its other outputs none; a mint's outputs 0 and 1
    // their domains, its output 2 none.
    const g = try f.tx(a, "58b7558e");
    try testing.expectEqualStrings("", contract.nodeAt(contract.genesis_txid, g.outputs, 0).?);
    try testing.expect(contract.nodeAt(contract.genesis_txid, g.outputs, 1) == null);
    try testing.expect(contract.mint(g.outputs) == null); // the genesis is no mint (its output 0 has an empty id)
    const mt = txidOf(f, "935e2a47");
    try testing.expectEqualStrings("", contract.nodeAt(mt, m.outputs, 0).?);
    try testing.expectEqualStrings("s", contract.nodeAt(mt, m.outputs, 1).?);
    try testing.expect(contract.nodeAt(mt, m.outputs, 2) == null);
    // A transaction whose output 0 does not decode (the id flipped) is no mint: none of its outputs is a node.
    var outs = try a.dupe(bsvz.transaction.Output, m.outputs);
    outs[0].locking_script = .init(flipped);
    try testing.expect(contract.mint(outs) == null);
    try testing.expect(contract.nodeAt(mt, outs, 1) == null);
}

test "contract: a fixture's name output is an ord envelope of application/op-ns with the marker and the tree's id after it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    for (try mints(a, f)) |t| {
        // (A fact about the fixtures' output 2, whose locks are plain: the app never reads output 2.)
        const e = ins.envelope(out(t, 2)).?;
        try testing.expectEqualStrings("application/op-ns", e.content_type.?);
        // The trailer: OP_RETURN <push33 marker> <push36 id> (report 01 §1.2).
        var pos: usize = 0;
        try testing.expectEqual(@as(u8, 0x6a), ins.readOp(e.suffix, &pos).?.op);
        try testing.expectEqualStrings("1opNSUJVbBc2Vf8LFNSoywGGK4jMcGVrC", ins.readOp(e.suffix, &pos).?.data);
        try testing.expectEqualSlices(u8, &contract.genesisId(), ins.readOp(e.suffix, &pos).?.data);
    }
    try testing.expectEqualStrings("shr", ins.envelope(out(try f.tx(a, "2b17a6c5"), 2)).?.content);
}

// --- the mocked kernel ---

const TOPIC = "tm_opns";

const Row = struct { name: []const u8, tick: i64, i: i64, record: Value, id: []const u8 };

/// The kernel as a program sees it: `facts` (`name` | `prefix`, `latest`), `state`, `stateId`.
const Kernel = struct {
    a: Allocator,
    rows: std.ArrayList(Row) = .empty,
    tick: i64 = 100,
    i: i64 = 0,

    fn rowValue(k: *Kernel, r: Row) !Value {
        var v = cbor.MapBuilder.init(k.a);
        try v.put("tick", cbor.int(r.tick));
        try v.put("i", cbor.int(r.i));
        var m = cbor.MapBuilder.init(k.a);
        try m.put("name", cbor.string(r.name));
        try m.put("version", v.value());
        try m.put("record", r.record);
        try m.put("id", cbor.cidv(r.id));
        return m.value();
    }

    pub fn facts(k: *Kernel, q: Value) !Value {
        var out_rows: std.ArrayList(Value) = .empty;
        const only_latest = if (q.get("latest")) |l| l == .bool and l.bool else false;
        const n = Value.str(q.get("name")) orelse return error.TestPrefixQuery;
        var last: ?Row = null;
        for (k.rows.items) |r| if (eql(u8, r.name, n)) {
            if (only_latest) last = r else try out_rows.append(k.a, try k.rowValue(r));
        };
        if (last) |r| try out_rows.append(k.a, try k.rowValue(r));
        return .{ .array = out_rows.items };
    }

    fn land(k: *Kernel, name: []const u8, rec: Value, id: []const u8) !void {
        k.i += 1;
        try k.rows.append(k.a, .{ .name = try k.a.dupe(u8, name), .tick = k.tick, .i = k.i, .record = rec, .id = try k.a.dupe(u8, id) });
    }

    pub fn state(k: *Kernel, fact: Value) !sk.Id {
        const content = try cbor.without(k.a, fact, "event");
        const id = try cbor.cidOfValue(k.a, content);
        try k.land(Value.str(fact.get("event")).?, content, id);
        return sk.Id.fromCid(id).?;
    }

    pub fn stateId(k: *Kernel, name: []const u8, id: sk.Id) !void {
        try k.land(name, .null, id.cid());
    }

    fn latest(k: *Kernel, name: []const u8) ?Row {
        var last: ?Row = null;
        for (k.rows.items) |r| if (eql(u8, r.name, name)) {
            last = r;
        };
        return last;
    }

    fn versions(k: *Kernel, name: []const u8) usize {
        var n: usize = 0;
        for (k.rows.items) |r| if (eql(u8, r.name, name)) {
            n += 1;
        };
        return n;
    }

    /// The rows stated under `prefix`, counted (how many facts a step added there).
    fn under(k: *Kernel, prefix: []const u8) usize {
        var n: usize = 0;
        for (k.rows.items) |r| if (std.mem.startsWith(u8, r.name, prefix)) {
            n += 1;
        };
        return n;
    }
};

// --- transactions and BEEFs ---

/// A transaction spending `ins_` (txid internal order, vout), its outputs `outs` (1000 satoshis each),
/// `salt` its lock time (to tell transactions apart).
const Out = struct { txid: [32]u8, vout: u32 };
fn mk(a: Allocator, ins_: []const Out, outs: []const []const u8, salt: u32) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, &.{ 1, 0, 0, 0, @intCast(ins_.len) });
    for (ins_) |in| {
        try o.appendSlice(a, &in.txid);
        try o.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, in.vout)));
        try o.appendSlice(a, &.{ 0, 0xff, 0xff, 0xff, 0xff });
    }
    try o.append(a, @intCast(outs.len));
    for (outs) |s| {
        try o.appendSlice(a, &.{ 0xe8, 0x03, 0, 0, 0, 0, 0, 0 });
        try o.append(a, @intCast(s.len)); // scripts under 0xfd bytes
        try o.appendSlice(a, s);
    }
    try o.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, salt)));
    return o.items;
}

/// `raw` with its lock time replaced by `salt`: the same inputs and outputs, another txid.
fn relocked(a: Allocator, raw: []const u8, salt: u32) ![]const u8 {
    const out_ = try a.dupe(u8, raw);
    std.mem.writeInt(u32, out_[out_.len - 4 ..][0..4], salt, .little);
    return out_;
}

/// A BEEF V2 of `raw` alone, unproven (no source transaction carried), as the BEEF type's object.
fn beefObject(a: Allocator, raw: []const u8) !Value {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, &.{ 2, 0, 0xbe, 0xef, 0, 1, 0 });
    try o.appendSlice(a, raw);
    const t = switch (try w.record.take(a, o.items)) {
        .ok => |x| x,
        .refused => |r| {
            std.debug.print("refused: {s}\n", .{r.reason});
            return error.TestBadBeef;
        },
    };
    const obj = (try w.record.Object.fromStored(a, t.stored)).value;
    return cbor.decode(a, try w.cbor.encode(a, obj));
}

fn hexOf(txid: [32]u8) [64]u8 {
    return hdr.toHex(txid);
}

// --- the engine's part, played ---

/// `overlay/admit/tm_opns/<txid hex>` (skein-overlay src/state.zig `admitName`).
fn admitName(a: Allocator, txid: [32]u8) ![]const u8 {
    return std.fmt.allocPrint(a, "overlay/admit/" ++ TOPIC ++ "/{s}", .{&hexOf(txid)});
}

fn uintsOf(a: Allocator, v: ?Value) ![]u32 {
    const x = v orelse return &.{};
    if (x != .array) return error.TestNotAList;
    const o = try a.alloc(u32, x.array.len);
    for (x.array, o) |it, *y| y.* = @intCast(Value.intOf(it).?);
    return o;
}

fn uintValues(a: Allocator, xs: []const u32) !Value {
    const o = try a.alloc(Value, xs.len);
    for (xs, o) |x, *v| v.* = cbor.int(x);
    return .{ .array = o };
}

/// The topic's live admit of `txid`: its outputs, or null (never, or the zero hash).
fn liveAdmit(k: *Kernel, txid: [32]u8) !?[]u32 {
    const r = k.latest(try admitName(k.a, txid)) orelse return null;
    if (r.record == .null) return null;
    return try uintsOf(k.a, r.record.get("outputsToAdmit"));
}

const Played = struct { txid: [32]u8, took: bool, outputs: []const u32, retained: []const u32, removed: []const u32 };

/// A submission of `raw` naming tm_opns, as skein-overlay's check and handler take it: the previous
/// coins (src/submit.zig `previousCoins`), the topic's `identify`, "takes" (src/state.zig
/// `Admit.takes`); when taken, the admit fact (src/state.zig `admitFact`) and the lookup service told
/// each output admitted and each previous coin spent (src/calls.zig `admitted`), in one step.
fn play(k: *Kernel, raw: []const u8) !Played {
    const a = k.a;
    const tx = try Tx.parse(a, raw);
    const txid = w.beef.txidOf(raw);
    var prev: std.ArrayList(u32) = .empty;
    for (tx.inputs, 0..) |in, i| {
        const outs = (try liveAdmit(k, in.previous_outpoint.txid.bytes)) orelse continue;
        if (std.mem.indexOfScalar(u32, outs, in.previous_outpoint.index) != null) try prev.append(a, @intCast(i));
    }
    const obj = try beefObject(a, raw);
    var arg = cbor.MapBuilder.init(a);
    try arg.put("topic", cbor.string(TOPIC));
    try arg.put("beef", obj);
    try arg.put("previousCoins", try uintValues(a, prev.items));
    const ans = try topic.handle(k, opns_topic, "identify", arg.value());
    const outputs = try uintsOf(a, ans.get("outputsToAdmit"));
    const retained = try uintsOf(a, ans.get("coinsToRetain"));
    var removed: std.ArrayList(u32) = .empty;
    for (prev.items) |p| if (std.mem.indexOfScalar(u32, retained, p) == null) try removed.append(a, p);
    const took = outputs.len > 0 or prev.items.len > 0;
    if (took) {
        k.tick += 1;
        var m = cbor.MapBuilder.init(a);
        try m.put("event", cbor.string(try admitName(a, txid)));
        try m.put("outputsToAdmit", try uintValues(a, outputs));
        try m.put("coinsToRetain", try uintValues(a, retained));
        try m.put("coinsRemoved", try uintValues(a, removed.items));
        _ = try k.state(m.value());
        try told(k, txid, tx, outputs, prev.items, obj);
    }
    return .{ .txid = txid, .took = took, .outputs = outputs, .retained = retained, .removed = removed.items };
}

const SERVICE = "ls_opns";

fn hexValue(a: Allocator, txid: [32]u8) !Value {
    return cbor.string(try a.dupe(u8, &hexOf(txid)));
}

/// ls_opns told of a transaction the topic took (skein-overlay src/calls.zig `admitted`): each output
/// admitted (`outputAdmittedByTopic`), then each previous coin spent (`outputSpent`).
fn told(k: *Kernel, txid: [32]u8, tx: Tx, outputs: []const u32, previous: []const u32, beef: Value) !void {
    const a = k.a;
    for (outputs) |v| {
        var m = cbor.MapBuilder.init(a);
        try m.put("service", cbor.string(SERVICE));
        try m.put("topic", cbor.string(TOPIC));
        try m.put("txid", try hexValue(a, txid));
        try m.put("outputIndex", cbor.int(v));
        try m.put("beef", beef);
        _ = try lookup.handle(k, opns_lookup, "outputAdmittedByTopic", m.value());
    }
    for (previous) |i| {
        const op = tx.inputs[i].previous_outpoint;
        var m = cbor.MapBuilder.init(a);
        try m.put("service", cbor.string(SERVICE));
        try m.put("topic", cbor.string(TOPIC));
        try m.put("txid", try hexValue(a, op.txid.bytes));
        try m.put("outputIndex", cbor.int(op.index));
        try m.put("spendingTxid", try hexValue(a, txid));
        try m.put("inputIndex", cbor.int(i));
        try m.put("beef", beef);
        _ = try lookup.handle(k, opns_lookup, "outputSpent", m.value());
    }
}

/// ROLLBACK as skein-overlay's src/submit.zig `rollback` ends: the admit fact to the dag-cbor zero
/// hash, then ls_opns told `transactionRolledBack` (the coins given back named).
fn rollback(k: *Kernel, raw: []const u8) !void {
    const a = k.a;
    const tx = try Tx.parse(a, raw);
    const txid = w.beef.txidOf(raw);
    const outs = (try liveAdmit(k, txid)) orelse return error.TestNotHeld;
    k.tick += 1;
    try k.stateId(try admitName(a, txid), sk.Id.zero(.dag_cbor));
    const gb = try a.alloc(Value, tx.inputs.len);
    for (tx.inputs, gb) |in, *x| {
        var m = cbor.MapBuilder.init(a);
        try m.put("txid", try hexValue(a, in.previous_outpoint.txid.bytes));
        try m.put("outputIndex", cbor.int(in.previous_outpoint.index));
        x.* = m.value();
    }
    var m = cbor.MapBuilder.init(a);
    try m.put("service", cbor.string(SERVICE));
    try m.put("topic", cbor.string(TOPIC));
    try m.put("txid", try hexValue(a, txid));
    try m.put("outputs", try uintValues(a, outs));
    try m.put("givenBack", .{ .array = gb });
    _ = try lookup.handle(k, opns_lookup, "transactionRolledBack", m.value());
}

/// RESTORE as skein-overlay's src/submit.zig `restore`: the admit fact's earlier content again (its
/// row's ID), then ls_opns told as an admission again.
fn restore(k: *Kernel, raw: []const u8) !void {
    const a = k.a;
    const tx = try Tx.parse(a, raw);
    const txid = w.beef.txidOf(raw);
    const name = try admitName(a, txid);
    var held: ?Row = null;
    for (k.rows.items) |r| if (eql(u8, r.name, name) and r.record != .null) {
        held = r;
    };
    const h = held orelse return error.TestNeverHeld;
    k.tick += 1;
    try k.land(name, h.record, h.id);
    var prev: std.ArrayList(u32) = .empty;
    for (tx.inputs, 0..) |in, i| {
        const outs = (try liveAdmit(k, in.previous_outpoint.txid.bytes)) orelse continue;
        if (std.mem.indexOfScalar(u32, outs, in.previous_outpoint.index) != null) try prev.append(a, @intCast(i));
    }
    try told(k, txid, tx, try uintsOf(a, h.record.get("outputsToAdmit")), prev.items, try beefObject(a, raw));
}

/// One output of a lookup answer.
const Got = struct { txid: [32]u8, vout: u32, context: ?[]const u8 };

/// `lookup {service, query: {type, name}}` (what /overlay/lookup calls): the output-list's outputs.
fn ask(k: *Kernel, typ: []const u8, name: []const u8) ![]const Got {
    const a = k.a;
    var q = cbor.MapBuilder.init(a);
    try q.put("type", cbor.string(typ));
    try q.put("name", cbor.string(name));
    var arg = cbor.MapBuilder.init(a);
    try arg.put("service", cbor.string(SERVICE));
    try arg.put("query", q.value());
    const ans = try lookup.handle(k, opns_lookup, "lookup", arg.value());
    try testing.expectEqualStrings("output-list", Value.str(ans.get("type")).?);
    const outs = ans.get("outputs").?.array;
    const got = try a.alloc(Got, outs.len);
    for (outs, got) |o, *g| g.* = .{
        .txid = try hdr.fromHex(Value.str(o.get("txid")).?),
        .vout = @intCast(Value.intOf(o.get("outputIndex")).?),
        .context = Value.bytesOf(o.get("context")),
    };
    return got;
}

/// The answer is exactly `<fixture p>.<vout>` with `context` (null: none).
fn expectOne(got: []const Got, txid: [32]u8, vout: u32, context: ?[]const u8) !void {
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualSlices(u8, &txid, &got[0].txid);
    try testing.expectEqual(vout, got[0].vout);
    if (context) |x| try testing.expectEqualStrings(x, got[0].context.?) else try testing.expect(got[0].context == null);
}

fn expectNone(got: []const Got) !void {
    try testing.expectEqual(@as(usize, 0), got.len);
}

/// Every version of the fact `name` as {txid, vout}, oldest first.
fn versionsOf(k: *Kernel, name: []const u8) ![]const Out {
    var o: std.ArrayList(Out) = .empty;
    for (k.rows.items) |r| if (eql(u8, r.name, name)) {
        const t = Value.bytesOf(r.record.get("txid")).?;
        try o.append(k.a, .{ .txid = t[0..32].*, .vout = @intCast(Value.intOf(r.record.get("vout")).?) });
    };
    return o.items;
}

fn expectVersions(k: *Kernel, f: Fixtures, name: []const u8, want: []const struct { []const u8, u32 }) !void {
    const got = try versionsOf(k, name);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |x, g| {
        try testing.expectEqualSlices(u8, &txidOf(f, x[0]), &g.txid);
        try testing.expectEqual(x[1], g.vout);
    }
}

/// Play `raws` in order, each expected taken.
fn playAll(k: *Kernel, raws: []const []const u8) !void {
    for (raws) |r| try testing.expect((try play(k, r)).took);
}

// The connected lineage from the genesis, in the order its mints depend on each other.
const tree = [_][]const u8{ "58b7558e", "935e2a47", "2b00ff12", "29ad92e0", "2b17a6c5", "2320c9d7", "613a8a5d" };

fn treeRaws(a: Allocator, f: Fixtures) ![]const []const u8 {
    const o = try a.alloc([]const u8, tree.len);
    for (tree, o) |p, *r| r.* = f.get(p);
    return o;
}

// --- the topic ---

test "topic: the genesis admits output 0 and retains nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    const g = try play(&k, f.get("58b7558e"));
    try testing.expect(g.took);
    try testing.expectEqualSlices(u32, &.{0}, g.outputs);
    try testing.expectEqualSlices(u32, &.{}, g.retained);
}

test "topic: a spend of a held mine (the genesis output; a mint's output 0; a mint's output 1) admits 0, 1, 2 and retains that coin; no source transaction is in the BEEF" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, &.{f.get("58b7558e")});
    // 935e2a47 spends the genesis output; 2b00ff12 spends 935e2a47:0; 29ad92e0 spends 935e2a47:1.
    for ([_][]const u8{ "935e2a47", "2b00ff12", "29ad92e0" }) |p| {
        const m = try play(&k, f.get(p));
        try testing.expect(m.took);
        try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, m.outputs);
        try testing.expectEqualSlices(u32, &.{0}, m.retained);
        try testing.expectEqualSlices(u32, &.{}, m.removed);
    }
}

test "topic: a transaction spending nothing the topic holds is not taken: a funding transaction; a mint whose parent mine is not held (397ccdfd, 2e96f3e0); no MissingParents" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const before = k.rows.items.len;
    for ([_][]const u8{ "0be75a1c", "25fc04e4", "397ccdfd", "2e96f3e0", "4183381e" }) |p| {
        const x = try play(&k, f.get(p));
        try testing.expect(!x.took);
        try testing.expectEqual(@as(usize, 0), x.outputs.len);
        try testing.expectEqual(@as(usize, 0), x.retained.len);
    }
    try testing.expectEqual(before, k.rows.items.len);
}

test "topic: a transfer of a held name output (output 2) admits nothing and retains nothing; the engine's part takes it as a spend only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const transfer = try mk(a, &.{.{ .txid = txidOf(f, "935e2a47"), .vout = 2 }}, &.{"\x51"}, 7);
    const facts_before = k.under("opns/");
    const x = try play(&k, transfer);
    try testing.expect(x.took);
    try testing.expectEqualSlices(u32, &.{}, x.outputs);
    try testing.expectEqualSlices(u32, &.{}, x.retained);
    try testing.expectEqualSlices(u32, &.{0}, x.removed);
    // ls_opns is told the name output spent and states nothing; the name still answers its origin.
    try testing.expectEqual(facts_before, k.under("opns/"));
    try expectOne(try ask(&k, "name", "s"), txidOf(f, "935e2a47"), 2, null);
}

test "metadata and documentation of both programs through the contracts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var k: Kernel = .{ .a = a };
    var arg = cbor.MapBuilder.init(a);
    try arg.put("topic", cbor.string(TOPIC));
    const md = try topic.handle(&k, opns_topic, "metadata", arg.value());
    try testing.expectEqualStrings("OpNS", Value.str(md.get("name")).?);
    try testing.expectEqualStrings("0.3.0", Value.str(md.get("version")).?);
    const doc = try topic.handle(&k, opns_topic, "documentation", arg.value());
    try testing.expect(std.mem.indexOf(u8, Value.str(doc.get("documentation")).?, "tm_opns") != null);
    var sarg = cbor.MapBuilder.init(a);
    try sarg.put("service", cbor.string(SERVICE));
    const lmd = try lookup.handle(&k, opns_lookup, "metadata", sarg.value());
    try testing.expectEqualStrings("OpNS", Value.str(lmd.get("name")).?);
    try testing.expectEqualStrings("0.3.0", Value.str(lmd.get("version")).?);
    const ldoc = try lookup.handle(&k, opns_lookup, "documentation", sarg.value());
    try testing.expect(std.mem.indexOf(u8, Value.str(ldoc.get("documentation")).?, "ls_opns") != null);
}

// --- the lookup ---

test "the tree from genesis: the connected lineage in order, each taken; per mint opns/mine/<node> (restated, vout 0), opns/mine/<child> (vout 1), opns/name/<child> (vout 2); the root opns/mine's four versions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    // The genesis states the root; each of the six mints states three facts.
    try testing.expectEqual(@as(usize, 1 + 6 * 3), k.under("opns/"));
    try expectVersions(&k, f, "opns/mine", &.{ .{ "58b7558e", 0 }, .{ "935e2a47", 0 }, .{ "2b00ff12", 0 }, .{ "2320c9d7", 0 } });
    try expectVersions(&k, f, "opns/mine/s", &.{ .{ "935e2a47", 1 }, .{ "29ad92e0", 0 }, .{ "613a8a5d", 0 } });
    try expectVersions(&k, f, "opns/mine/sh", &.{ .{ "29ad92e0", 1 }, .{ "2b17a6c5", 0 } });
    try expectVersions(&k, f, "opns/mine/shr", &.{.{ "2b17a6c5", 1 }});
    try expectVersions(&k, f, "opns/mine/j", &.{.{ "2b00ff12", 1 }});
    try expectVersions(&k, f, "opns/mine/a", &.{.{ "2320c9d7", 1 }});
    try expectVersions(&k, f, "opns/mine/sc", &.{.{ "613a8a5d", 1 }});
    for ([_][2][]const u8{ .{ "s", "935e2a47" }, .{ "j", "2b00ff12" }, .{ "sh", "29ad92e0" }, .{ "shr", "2b17a6c5" }, .{ "a", "2320c9d7" }, .{ "sc", "613a8a5d" } }) |x| {
        try expectVersions(&k, f, try std.fmt.allocPrint(a, "opns/name/{s}", .{x[0]}), &.{.{ x[1], 2 }});
    }
    // The content is {txid: 32 bytes, internal order, vout}.
    const r = k.latest("opns/name/shr").?;
    try testing.expectEqual(@as(usize, 2), r.record.map.len);
    try testing.expectEqualSlices(u8, &txidOf(f, "2b17a6c5"), Value.bytesOf(r.record.get("txid")).?);
}

test "read name: each minted name answers its output 2 with no context; an unminted name, an empty name, a name outside [-0-9a-z] answer an empty list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    for ([_][2][]const u8{ .{ "s", "935e2a47" }, .{ "j", "2b00ff12" }, .{ "sh", "29ad92e0" }, .{ "shr", "2b17a6c5" }, .{ "a", "2320c9d7" }, .{ "sc", "613a8a5d" } }) |x| {
        try expectOne(try ask(&k, "name", x[0]), txidOf(f, x[1]), 2, null);
    }
    for ([_][]const u8{ "b", "shrx", "", "S", "s/h", "s h" }) |n| try expectNone(try ask(&k, "name", n));
}

test "read mine: a minted name answers its own output 2; an unminted name the longest prefix's mine, context the prefix; down to the root (context empty); before the genesis: an empty list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try expectNone(try ask(&k, "mine", "b"));
    try playAll(&k, try treeRaws(a, f));
    try expectOne(try ask(&k, "mine", "s"), txidOf(f, "935e2a47"), 2, null);
    try expectOne(try ask(&k, "mine", "shr"), txidOf(f, "2b17a6c5"), 2, null);
    try expectOne(try ask(&k, "mine", "shrx"), txidOf(f, "2b17a6c5"), 1, "shr");
    try expectOne(try ask(&k, "mine", "shx"), txidOf(f, "2b17a6c5"), 0, "sh");
    try expectOne(try ask(&k, "mine", "sx"), txidOf(f, "613a8a5d"), 0, "s");
    try expectOne(try ask(&k, "mine", "scxyz"), txidOf(f, "613a8a5d"), 1, "sc");
    try expectOne(try ask(&k, "mine", "b"), txidOf(f, "2320c9d7"), 0, "");
    try expectOne(try ask(&k, "mine", "bitcoin"), txidOf(f, "2320c9d7"), 0, "");
    for ([_][]const u8{ "", "S", "s/x" }) |n| try expectNone(try ask(&k, "mine", n));
}

test "rollback: the reads skip a version whose admit fact is zeros and walk back; a rolled-back root mint walks opns/mine back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const facts_before = k.under("opns/");
    try rollback(&k, f.get("2b17a6c5"));
    try testing.expectEqual(facts_before, k.under("opns/")); // a rollback states nothing under opns/
    try expectNone(try ask(&k, "name", "shr"));
    try expectOne(try ask(&k, "mine", "shr"), txidOf(f, "29ad92e0"), 1, "sh");
    try expectOne(try ask(&k, "mine", "shrx"), txidOf(f, "29ad92e0"), 1, "sh");
    try expectOne(try ask(&k, "name", "sh"), txidOf(f, "29ad92e0"), 2, null);
    try rollback(&k, f.get("2320c9d7"));
    try expectNone(try ask(&k, "name", "a"));
    try expectOne(try ask(&k, "mine", "b"), txidOf(f, "2b00ff12"), 0, "");
    try expectOne(try ask(&k, "mine", "a"), txidOf(f, "2b00ff12"), 0, "");
}

test "re-mint after a rollback: another mint of the same name from the same mine answers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    try rollback(&k, f.get("2b17a6c5"));
    // R: 2b17a6c5's inputs (29ad92e0:1, its funding) and outputs, another lock time: another txid.
    const r = try relocked(a, f.get("2b17a6c5"), 1);
    const rid = w.beef.txidOf(r);
    const x = try play(&k, r);
    try testing.expect(x.took);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, x.outputs);
    try expectOne(try ask(&k, "name", "shr"), rid, 2, null);
    try expectOne(try ask(&k, "mine", "shrx"), rid, 1, "shr");
    try expectOne(try ask(&k, "mine", "shx"), rid, 0, "sh");
    try testing.expectEqual(@as(usize, 2), k.versions("opns/name/shr"));
}

test "restore: the rolled-back mint told as admitted again: the reads answer it again (a repeat version)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    try rollback(&k, f.get("2b17a6c5"));
    try expectNone(try ask(&k, "name", "shr"));
    try restore(&k, f.get("2b17a6c5"));
    try expectOne(try ask(&k, "name", "shr"), txidOf(f, "2b17a6c5"), 2, null);
    try expectOne(try ask(&k, "mine", "shx"), txidOf(f, "2b17a6c5"), 0, "sh");
    try testing.expectEqual(@as(usize, 2), k.versions("opns/name/shr"));
    try testing.expectEqual(@as(usize, 3), k.versions("opns/mine/sh"));
}

test "the lookup writes nothing on outputSpent or transactionRolledBack, and nothing for another topic's events" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, &.{f.get("58b7558e")});
    // 935e2a47 admitted: its outputSpent (the genesis output) states nothing; the three outputs do.
    try playAll(&k, &.{f.get("935e2a47")});
    try testing.expectEqual(@as(usize, 1 + 3), k.under("opns/"));
    try rollback(&k, f.get("935e2a47"));
    try testing.expectEqual(@as(usize, 4), k.under("opns/"));
    // The same admissions told for another topic: nothing.
    const raw = f.get("29ad92e0");
    for ([_]u32{ 0, 1, 2 }) |v| {
        var m = cbor.MapBuilder.init(a);
        try m.put("service", cbor.string(SERVICE));
        try m.put("topic", cbor.string("tm_other"));
        try m.put("txid", try hexValue(a, w.beef.txidOf(raw)));
        try m.put("outputIndex", cbor.int(v));
        try m.put("beef", try beefObject(a, raw));
        _ = try lookup.handle(&k, opns_lookup, "outputAdmittedByTopic", m.value());
    }
    try testing.expectEqual(@as(usize, 4), k.under("opns/"));
}

test "a mint-shaped admission whose output 0 does not decode (the id flipped): nothing stated, no failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, &.{f.get("58b7558e")});
    const raw = try a.dupe(u8, f.get("935e2a47"));
    // Output 0's script, found once in the raw transaction; one byte of its id flipped (as the
    // decoder test does): the prefix and a state still, not this tree's node.
    const s0 = out(try f.tx(a, "935e2a47"), 0);
    const at = std.mem.indexOf(u8, raw, s0).?;
    try testing.expectEqual(at, std.mem.lastIndexOf(u8, raw, s0).?);
    raw[at + contract.prefix.len + 3] ^= 0x01; // OP_RETURN OP_FALSE 0x24 <id…>
    try testing.expect(contract.mint((try Tx.parse(a, raw)).outputs) == null);
    const x = try play(&k, raw); // it spends the held genesis output: taken, told
    try testing.expect(x.took);
    try testing.expectEqual(@as(usize, 1), k.under("opns/"));
}

test "query: not a map, an unknown type, a name not a string: BadQuery" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var k: Kernel = .{ .a = a };
    var bad_type = cbor.MapBuilder.init(a);
    try bad_type.put("type", cbor.string("origin"));
    try bad_type.put("name", cbor.string("s"));
    var bad_name = cbor.MapBuilder.init(a);
    try bad_name.put("type", cbor.string("name"));
    try bad_name.put("name", cbor.int(1));
    var no_type = cbor.MapBuilder.init(a);
    try no_type.put("name", cbor.string("s"));
    for ([_]Value{ cbor.string("s"), bad_type.value(), bad_name.value(), no_type.value() }) |q| {
        var arg = cbor.MapBuilder.init(a);
        try arg.put("service", cbor.string(SERVICE));
        try arg.put("query", q);
        try testing.expectError(error.BadQuery, lookup.handle(&k, opns_lookup, "lookup", arg.value()));
    }
}

test "manifest: the app opns, its programs topic and lookup at bin/*.wasm, no routes, no types, no services" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const j = try std.json.parseFromSliceLeaky(std.json.Value, a, @embedFile("etc/app.json"), .{});
    try testing.expectEqualStrings("app", j.object.get("kind").?.string);
    try testing.expectEqualStrings("opns", j.object.get("name").?.string);
    try testing.expectEqualStrings("0.3.0", j.object.get("version").?.string);
    const ps = j.object.get("programs").?.object;
    try testing.expectEqual(@as(usize, 2), ps.count());
    try testing.expectEqualStrings("bin/topic.wasm", ps.get("topic").?.string);
    try testing.expectEqualStrings("bin/lookup.wasm", ps.get("lookup").?.string);
    try testing.expectEqual(@as(usize, 0), j.object.get("routes").?.array.items.len);
    try testing.expect(j.object.get("types") == null);
    try testing.expect(j.object.get("services") == null);
}
