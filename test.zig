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
const ordinal = @import("src/ordinal.zig");
const ordlock = @import("src/ordlock.zig");
const bind = @import("src/bind.zig");
const opns_page = @import("src/page.zig");
const opns_profile = @import("src/profile.zig");
const opns_market = @import("src/market.zig");

test {
    _ = opns_page; // the page's read: its tests in src/page.zig
}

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

/// The kernel as a program sees it: `facts` (`name` | `prefix`, `latest`), `state`, `stateId`. Rows
/// land in version order (tick, then i), so a read answers them in that order, as the kernel's prefix
/// read does (skein kernel-zig src/index.zig `eventsRead`: sorted by version, oldest first).
const Kernel = struct {
    a: Allocator,
    rows: std.ArrayList(Row) = .empty,
    tick: i64 = 100,
    i: i64 = 0,
    /// The `facts` calls made.
    reads: usize = 0,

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
        k.reads += 1;
        var out_rows: std.ArrayList(Value) = .empty;
        const only_latest = if (q.get("latest")) |l| l == .bool and l.bool else false;
        if (Value.str(q.get("prefix"))) |p| {
            // Each name's rows (the last only, with `latest`), in version order.
            for (k.rows.items, 0..) |r, at| {
                if (!std.mem.startsWith(u8, r.name, p)) continue;
                if (only_latest) {
                    var later = false;
                    for (k.rows.items[at + 1 ..]) |x| if (eql(u8, x.name, r.name)) {
                        later = true;
                    };
                    if (later) continue;
                }
                try out_rows.append(k.a, try k.rowValue(r));
            }
            return .{ .array = out_rows.items };
        }
        const n = Value.str(q.get("name")) orelse return error.TestBadQuery;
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

    /// Every row of `name` removed: a fact the instance does not hold.
    fn drop(k: *Kernel, name: []const u8) void {
        var i: usize = 0;
        while (i < k.rows.items.len) {
            if (eql(u8, k.rows.items[i].name, name)) _ = k.rows.orderedRemove(i) else i += 1;
        }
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

/// An output: its locking script and satoshis.
const O = struct { script: []const u8, sats: i64 = 1 };

/// A transaction spending `ins_`, its outputs `outs` (any script length, any value), `salt` its lock
/// time.
fn mkv(a: Allocator, ins_: []const Out, outs: []const O, salt: u32) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, &.{ 1, 0, 0, 0, @intCast(ins_.len) });
    for (ins_) |in| {
        try o.appendSlice(a, &in.txid);
        try o.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, in.vout)));
        try o.appendSlice(a, &.{ 0, 0xff, 0xff, 0xff, 0xff });
    }
    try o.append(a, @intCast(outs.len));
    for (outs) |x| {
        try o.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(i64, x.sats)));
        if (x.script.len < 0xfd) {
            try o.append(a, @intCast(x.script.len));
        } else {
            try o.append(a, 0xfd);
            try o.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, @intCast(x.script.len))));
        }
        try o.appendSlice(a, x.script);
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
    return beefWith(a, &.{}, raw);
}

/// A BEEF V2 of `parents` (raw, in order) then `raw`, unproven, as the BEEF type's object.
fn beefWith(a: Allocator, parents: []const []const u8, raw: []const u8) !Value {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, &.{ 2, 0, 0xbe, 0xef, 0, @intCast(parents.len + 1) });
    for (parents) |p| {
        try o.append(a, 0);
        try o.appendSlice(a, p);
    }
    try o.append(a, 0);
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

/// The engine's previous coins of `tx` in tm_opns (src/submit.zig `previousCoins`): the inputs whose
/// source's live admit fact lists the source output.
fn previousOf(k: *Kernel, tx: Tx) ![]u32 {
    var prev: std.ArrayList(u32) = .empty;
    for (tx.inputs, 0..) |in, i| {
        const outs = (try liveAdmit(k, in.previous_outpoint.txid.bytes)) orelse continue;
        if (std.mem.indexOfScalar(u32, outs, in.previous_outpoint.index) != null) try prev.append(k.a, @intCast(i));
    }
    return prev.items;
}

/// tm_opns's `identify` on `raw` in a BEEF carrying `parents` raw, the previous coins `prev`.
fn identifyWith(k: *Kernel, raw: []const u8, parents: []const []const u8, prev: []const u32) !Value {
    var arg = cbor.MapBuilder.init(k.a);
    try arg.put("topic", cbor.string(TOPIC));
    try arg.put("beef", try beefWith(k.a, parents, raw));
    try arg.put("previousCoins", try uintValues(k.a, prev));
    return topic.handle(k, opns_topic, "identify", arg.value());
}

/// The error text tm_opns's `identify` fails with on `raw` (its BEEF carrying `parents`).
fn refusal(k: *Kernel, raw: []const u8, parents: []const []const u8) ![]const u8 {
    const tx = try Tx.parse(k.a, raw);
    _ = identifyWith(k, raw, parents, try previousOf(k, tx)) catch |e| return sk.errorText(e);
    return error.TestNotRefused;
}

/// The bitcoin-tx ID of a transaction (what a spent fact holds).
fn txId(txid: [32]u8) sk.Id {
    return sk.Id.fromCid(&w.store.hashCid(.tx, txid)).?;
}

/// `overlay/spent/tm_opns/<txid hex>.<vout>` (skein-overlay src/state.zig `spentName`).
fn spentName(a: Allocator, txid: [32]u8, vout: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "overlay/spent/" ++ TOPIC ++ "/{s}.{d}", .{ &hexOf(txid), vout });
}

fn play(k: *Kernel, raw: []const u8) !Played {
    return playWith(k, raw, &.{});
}

/// A submission of `raw` (its BEEF carrying `parents` raw) naming tm_opns, as skein-overlay's check
/// and handler take it: the previous coins (src/submit.zig `previousCoins`), the topic's `identify`,
/// "takes" (src/state.zig `Admit.takes`); when taken, `chain.beef`'s `chain/tx/<txid>` for every raw
/// transaction of the BEEF, then in the handler's step the admit fact (src/state.zig `admitFact`), the
/// spent fact of each previous coin = the subject's ID, and the lookup service told each output
/// admitted and each previous coin spent (src/calls.zig `admitted`).
fn playWith(k: *Kernel, raw: []const u8, parents: []const []const u8) !Played {
    const a = k.a;
    const tx = try Tx.parse(a, raw);
    const txid = w.beef.txidOf(raw);
    const prev = try previousOf(k, tx);
    const obj = try beefWith(a, parents, raw);
    const ans = try identifyWith(k, raw, parents, prev);
    const outputs = try uintsOf(a, ans.get("outputsToAdmit"));
    const retained = try uintsOf(a, ans.get("coinsToRetain"));
    var removed: std.ArrayList(u32) = .empty;
    for (prev) |p| if (std.mem.indexOfScalar(u32, retained, p) == null) try removed.append(a, p);
    const took = outputs.len > 0 or prev.len > 0;
    if (took) {
        k.tick += 1;
        for (parents) |p| try putTx(k, p);
        try putTx(k, raw);
        k.tick += 1;
        var m = cbor.MapBuilder.init(a);
        try m.put("event", cbor.string(try admitName(a, txid)));
        try m.put("outputsToAdmit", try uintValues(a, outputs));
        try m.put("coinsToRetain", try uintValues(a, retained));
        try m.put("coinsRemoved", try uintValues(a, removed.items));
        _ = try k.state(m.value());
        for (prev) |i| {
            const op = tx.inputs[i].previous_outpoint;
            try k.stateId(try spentName(a, op.txid.bytes, op.index), txId(txid));
        }
        try told(k, txid, tx, outputs, prev, obj);
    }
    return .{ .txid = txid, .took = took, .outputs = outputs, .retained = retained, .removed = removed.items };
}

/// `chain/tx/<txid>` = the transaction (the chain app's, as `chain.beef` states it), when it changes.
fn putTx(k: *Kernel, raw: []const u8) !void {
    const txid = w.beef.txidOf(raw);
    const name = try std.fmt.allocPrint(k.a, "chain/tx/{s}", .{&hexOf(txid)});
    const id = &w.store.hashCid(.tx, txid);
    if (k.latest(name)) |r| if (eql(u8, r.id, id)) return;
    try k.land(name, .{ .bytes = raw }, id);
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
/// hash, each coin it consumed given back (its spent fact to the bitcoin-tx zero hash: no other
/// spender here), then ls_opns told `transactionRolledBack` (the coins given back named).
fn rollback(k: *Kernel, raw: []const u8) !void {
    const a = k.a;
    const tx = try Tx.parse(a, raw);
    const txid = w.beef.txidOf(raw);
    const outs = (try liveAdmit(k, txid)) orelse return error.TestNotHeld;
    const held = k.latest(try admitName(a, txid)).?.record;
    const consumed = try std.mem.concat(a, u32, &.{ try uintsOf(a, held.get("coinsToRetain")), try uintsOf(a, held.get("coinsRemoved")) });
    k.tick += 1;
    try k.stateId(try admitName(a, txid), sk.Id.zero(.dag_cbor));
    const gb = try a.alloc(Value, consumed.len);
    for (consumed, gb) |i, *x| {
        const op = tx.inputs[i].previous_outpoint;
        try k.stateId(try spentName(a, op.txid.bytes, op.index), sk.Id.zero(.bitcoin_tx));
        var m = cbor.MapBuilder.init(a);
        try m.put("txid", try hexValue(a, op.txid.bytes));
        try m.put("outputIndex", cbor.int(op.index));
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
    const prev = try previousOf(k, tx);
    k.tick += 1;
    try k.land(name, h.record, h.id);
    for (prev) |i| {
        const op = tx.inputs[i].previous_outpoint;
        try k.stateId(try spentName(a, op.txid.bytes, op.index), txId(txid));
    }
    try told(k, txid, tx, try uintsOf(a, h.record.get("outputsToAdmit")), prev, try beefObject(a, raw));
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

test "topic: a held name spent onto a 1,000-sat output is burned: taken as a spend only (nothing admitted, nothing retained, the coin removed); name answers none, mine still the origin" {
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
    // ls_opns is told the name output spent and states nothing; the name is burned.
    try testing.expectEqual(facts_before, k.under("opns/"));
    try expectNone(try ask(&k, "name", "s"));
    try expectOne(try ask(&k, "mine", "s"), txidOf(f, "935e2a47"), 2, null);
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
    try testing.expectEqualStrings("0.7.0", Value.str(md.get("version")).?);
    const doc = try topic.handle(&k, opns_topic, "documentation", arg.value());
    try testing.expect(std.mem.indexOf(u8, Value.str(doc.get("documentation")).?, "tm_opns") != null);
    var sarg = cbor.MapBuilder.init(a);
    try sarg.put("service", cbor.string(SERVICE));
    const lmd = try lookup.handle(&k, opns_lookup, "metadata", sarg.value());
    try testing.expectEqualStrings("OpNS", Value.str(lmd.get("name")).?);
    try testing.expectEqualStrings("0.7.0", Value.str(lmd.get("version")).?);
    const ldoc = try lookup.handle(&k, opns_lookup, "documentation", sarg.value());
    try testing.expect(std.mem.indexOf(u8, Value.str(ldoc.get("documentation")).?, "ls_opns") != null);
}

// --- the lookup ---

test "the tree from genesis: the connected lineage in order, each taken; per mint opns/mine/<node> (restated, vout 0), opns/mine/<child> (vout 1), opns/name/<child> (vout 2), opns/origin/<txid>.2 and opns/output/<txid>.2 (the origin itself); the root opns/mine's four versions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    // The genesis states the root; each of the six mints states five facts.
    try testing.expectEqual(@as(usize, 1 + 6 * 5), k.under("opns/"));
    try testing.expectEqual(@as(usize, 0), k.under("opns/listed/"));
    try expectVersions(&k, f, "opns/mine", &.{ .{ "58b7558e", 0 }, .{ "935e2a47", 0 }, .{ "2b00ff12", 0 }, .{ "2320c9d7", 0 } });
    try expectVersions(&k, f, "opns/mine/s", &.{ .{ "935e2a47", 1 }, .{ "29ad92e0", 0 }, .{ "613a8a5d", 0 } });
    try expectVersions(&k, f, "opns/mine/sh", &.{ .{ "29ad92e0", 1 }, .{ "2b17a6c5", 0 } });
    try expectVersions(&k, f, "opns/mine/shr", &.{.{ "2b17a6c5", 1 }});
    try expectVersions(&k, f, "opns/mine/j", &.{.{ "2b00ff12", 1 }});
    try expectVersions(&k, f, "opns/mine/a", &.{.{ "2320c9d7", 1 }});
    try expectVersions(&k, f, "opns/mine/sc", &.{.{ "613a8a5d", 1 }});
    for ([_][2][]const u8{ .{ "s", "935e2a47" }, .{ "j", "2b00ff12" }, .{ "sh", "29ad92e0" }, .{ "shr", "2b17a6c5" }, .{ "a", "2320c9d7" }, .{ "sc", "613a8a5d" } }) |x| {
        try expectVersions(&k, f, try std.fmt.allocPrint(a, "opns/name/{s}", .{x[0]}), &.{.{ x[1], 2 }});
        const o = try std.fmt.allocPrint(a, "{s}.2", .{&hexOf(txidOf(f, x[1]))});
        try expectVersions(&k, f, try std.fmt.allocPrint(a, "opns/origin/{s}", .{o}), &.{.{ x[1], 2 }});
        try expectVersions(&k, f, try std.fmt.allocPrint(a, "opns/output/{s}", .{o}), &.{.{ x[1], 2 }});
    }
    // The content is {txid: 32 bytes, internal order, vout}.
    const r = k.latest("opns/name/shr").?;
    try testing.expectEqual(@as(usize, 2), r.record.map.len);
    try testing.expectEqualSlices(u8, &txidOf(f, "2b17a6c5"), Value.bytesOf(r.record.get("txid")).?);
    // opns/output adds the name, the minted child, as text: {txid, vout, name}.
    for ([_][2][]const u8{ .{ "s", "935e2a47" }, .{ "j", "2b00ff12" }, .{ "sh", "29ad92e0" }, .{ "shr", "2b17a6c5" }, .{ "a", "2320c9d7" }, .{ "sc", "613a8a5d" } }) |x| {
        try testing.expectEqualStrings(x[0], try nameAt(&k, originOf(f, x[1])));
    }
    const o = k.latest(try std.fmt.allocPrint(a, "opns/output/{s}.2", .{&hexOf(txidOf(f, "2b17a6c5"))})).?;
    try testing.expectEqual(@as(usize, 3), o.record.map.len);
    try testing.expectEqualStrings("shr", Value.str(o.record.get("name")).?);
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
    // 935e2a47 admitted: its outputSpent (the genesis output) states nothing; the three outputs do
    // (output 2 three facts: the name, its origin, the origin's output).
    try playAll(&k, &.{f.get("935e2a47")});
    try testing.expectEqual(@as(usize, 1 + 5), k.under("opns/"));
    try rollback(&k, f.get("935e2a47"));
    try testing.expectEqual(@as(usize, 6), k.under("opns/"));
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
    try testing.expectEqual(@as(usize, 6), k.under("opns/"));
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

test "query: not a map, an unknown type, a name not a string, a listed query's before or limit not as stated: BadQuery" {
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
    var bad_before = cbor.MapBuilder.init(a);
    try bad_before.put("type", cbor.string("listed"));
    try bad_before.put("before", cbor.int(3));
    var half_before = cbor.MapBuilder.init(a);
    try half_before.put("type", cbor.string("listed"));
    try half_before.put("before", try (struct {
        fn v(x: Allocator) !Value {
            var m = cbor.MapBuilder.init(x);
            try m.put("tick", cbor.int(3));
            return m.value();
        }
    }).v(a));
    var neg_limit = cbor.MapBuilder.init(a);
    try neg_limit.put("type", cbor.string("listed"));
    try neg_limit.put("limit", cbor.int(-1));
    var str_limit = cbor.MapBuilder.init(a);
    try str_limit.put("type", cbor.string("listed"));
    try str_limit.put("limit", cbor.string("20"));
    for ([_]Value{ cbor.string("s"), bad_type.value(), bad_name.value(), no_type.value(), bad_before.value(), half_before.value(), neg_limit.value(), str_limit.value() }) |q| {
        var arg = cbor.MapBuilder.init(a);
        try arg.put("service", cbor.string(SERVICE));
        try arg.put("query", q);
        try testing.expectError(error.BadQuery, lookup.handle(&k, opns_lookup, "lookup", arg.value()));
    }
}

test "manifest: the app opns, its programs topic, lookup, page and profile at bin/*.wasm, four rows (the reads /opns for the page, /opns/output/ for the outpoint route and /opns/market for the fee rate; root's request /opns/market/rate), no types, no services" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const j = try std.json.parseFromSliceLeaky(std.json.Value, a, @embedFile("etc/app.json"), .{});
    try testing.expectEqualStrings("app", j.object.get("kind").?.string);
    try testing.expectEqualStrings("opns", j.object.get("name").?.string);
    try testing.expectEqualStrings("0.7.0", j.object.get("version").?.string);
    const ps = j.object.get("programs").?.object;
    try testing.expectEqual(@as(usize, 4), ps.count());
    try testing.expectEqualStrings("bin/topic.wasm", ps.get("topic").?.string);
    try testing.expectEqualStrings("bin/lookup.wasm", ps.get("lookup").?.string);
    try testing.expectEqualStrings("bin/page.wasm", ps.get("page").?.string);
    try testing.expectEqualStrings("bin/profile.wasm", ps.get("profile").?.string);
    const rs = j.object.get("routes").?.array.items;
    try testing.expectEqual(@as(usize, 4), rs.len);
    const r = rs[0].object;
    try testing.expectEqualStrings("read", r.get("kind").?.string);
    try testing.expectEqualStrings("/opns", r.get("path").?.string);
    try testing.expect(r.get("prefix").?.bool);
    try testing.expectEqualStrings("anyone", r.get("role").?.string);
    try testing.expectEqualStrings("opns.page.get", r.get("handler").?.string);
    try testing.expectEqualStrings("www", r.get("root").?.string);
    const o = rs[1].object;
    try testing.expectEqual(@as(usize, 5), o.count());
    try testing.expectEqualStrings("read", o.get("kind").?.string);
    try testing.expectEqualStrings(opns_lookup.output_path, o.get("path").?.string);
    try testing.expectEqualStrings("/opns/output/", o.get("path").?.string);
    try testing.expect(o.get("prefix").?.bool);
    try testing.expectEqualStrings("anyone", o.get("role").?.string);
    try testing.expectEqualStrings("opns.page.output", o.get("handler").?.string);
    const set = rs[2].object;
    try testing.expectEqual(@as(usize, 5), set.count());
    try testing.expectEqualStrings("request", set.get("kind").?.string);
    try testing.expectEqualStrings("/opns/market/rate", set.get("path").?.string);
    try testing.expectEqualStrings("root", set.get("role").?.string);
    try testing.expectEqualStrings("kernel.brc104", set.get("door").?.string);
    try testing.expectEqualStrings("opns.page.setRate", set.get("handler").?.string);
    const mk_ = rs[3].object;
    try testing.expectEqual(@as(usize, 4), mk_.count());
    try testing.expectEqualStrings("read", mk_.get("kind").?.string);
    try testing.expectEqualStrings("/opns/market", mk_.get("path").?.string);
    try testing.expectEqualStrings("anyone", mk_.get("role").?.string);
    try testing.expectEqualStrings("opns.page.market", mk_.get("handler").?.string);
    try testing.expect(j.object.get("types") == null);
    try testing.expect(j.object.get("services") == null);
}

// --- names followed from their mint ---

/// A name's origin in the fixtures: output 2 of the mint `p`.
fn originOf(f: Fixtures, p: []const u8) Out {
    return .{ .txid = txidOf(f, p), .vout = 2 };
}

/// A funding transaction from nowhere (not held, never submitted): outputs of the given values.
fn funding(a: Allocator, sats: []const i64, salt: u32) ![]const u8 {
    const outs = try a.alloc(O, sats.len);
    for (sats, outs) |v, *o| o.* = .{ .script = "\x51", .sats = v };
    return mkv(a, &.{.{ .txid = @splat(@intCast(salt % 251 + 1)), .vout = 0 }}, outs, salt);
}

fn outAt(raw: []const u8, vout: u32) Out {
    return .{ .txid = w.beef.txidOf(raw), .vout = vout };
}

/// Every version of `opns/origin/<origin>`, oldest first.
fn landings(k: *Kernel, origin: Out) ![]const Out {
    return versionsOf(k, try std.fmt.allocPrint(k.a, "opns/origin/{s}.{d}", .{ &hexOf(origin.txid), origin.vout }));
}

fn expectOuts(want: []const Out, got: []const Out) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |x, g| {
        try testing.expectEqualSlices(u8, &x.txid, &g.txid);
        try testing.expectEqual(x.vout, g.vout);
    }
}

/// The latest `opns/output/<outpoint>`: the origin the outpoint names.
fn originAt(k: *Kernel, o: Out) !Out {
    const r = k.latest(try std.fmt.allocPrint(k.a, "opns/output/{s}.{d}", .{ &hexOf(o.txid), o.vout })).?;
    const t = Value.bytesOf(r.record.get("txid")).?;
    return .{ .txid = t[0..32].*, .vout = @intCast(Value.intOf(r.record.get("vout")).?) };
}

/// The latest `opns/output/<outpoint>`: the name the outpoint names.
fn nameAt(k: *Kernel, o: Out) ![]const u8 {
    const r = k.latest(try std.fmt.allocPrint(k.a, "opns/output/{s}.{d}", .{ &hexOf(o.txid), o.vout })).?;
    return Value.str(r.record.get("name")).?;
}

test "topic + lookup: a name followed from its mint: moved to output 0 (the name first), then to output 2 behind a funding input carried raw in the BEEF; each landing admitted, the coin removed, not retained; opns/origin one version per landing, opns/output per outpoint, opns/name once; name answers the newest, mine the origin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const s = originOf(f, "935e2a47");
    const fund = try funding(a, &.{ 10000, 500 }, 41);
    const t1 = try mkv(a, &.{ s, outAt(fund, 1) }, &.{ .{ .script = "\x51", .sats = 1 }, .{ .script = "\x51", .sats = 400 } }, 42);
    const x1 = try playWith(&k, t1, &.{fund});
    try testing.expectEqualSlices(u32, &.{0}, x1.outputs);
    try testing.expectEqualSlices(u32, &.{}, x1.retained);
    try testing.expectEqualSlices(u32, &.{0}, x1.removed);
    // The purchase's shape: front funding, the name, more funding; cushion, payout, receive, change.
    const front = try funding(a, &.{ 10000, 500 }, 43);
    const t2 = try mkv(a, &.{ outAt(front, 0), outAt(t1, 0), outAt(front, 1) }, &.{ .{ .script = "\x51", .sats = 9000 }, .{ .script = "\x52", .sats = 1000 }, .{ .script = "\x53", .sats = 1 }, .{ .script = "\x51", .sats = 499 } }, 44);
    const x2 = try playWith(&k, t2, &.{front});
    try testing.expectEqualSlices(u32, &.{2}, x2.outputs);
    try testing.expectEqualSlices(u32, &.{}, x2.retained);
    try testing.expectEqualSlices(u32, &.{1}, x2.removed);
    try expectOuts(&.{ s, outAt(t1, 0), outAt(t2, 2) }, try landings(&k, s));
    for ([_]Out{ s, outAt(t1, 0), outAt(t2, 2) }) |o| {
        try expectOuts(&.{s}, &.{try originAt(&k, o)});
        try testing.expectEqualStrings("s", try nameAt(&k, o));
    }
    try testing.expectEqual(@as(usize, 1), k.versions("opns/name/s"));
    try expectOne(try ask(&k, "name", "s"), outAt(t2, 2).txid, 2, null);
    try expectOne(try ask(&k, "mine", "s"), s.txid, 2, null);
    // The other names are where they were.
    try expectOne(try ask(&k, "name", "shr"), txidOf(f, "2b17a6c5"), 2, null);
}

test "lookup: an opns/output without a text name, read at a transfer of that outpoint: BadFacts (no fallback to the mint's chain/tx)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    for ([_]?Value{ null, cbor.int(1) }) |bad| {
        var k: Kernel = .{ .a = a };
        try playAll(&k, try treeRaws(a, f));
        const s = originOf(f, "935e2a47");
        // The origin's opns/output stated again without its name (null), or with a name that is no text.
        var m = cbor.MapBuilder.init(a);
        try m.put("event", cbor.string(try std.fmt.allocPrint(a, "opns/output/{s}.2", .{&hexOf(s.txid)})));
        try m.put("txid", .{ .bytes = &s.txid });
        try m.put("vout", cbor.int(2));
        if (bad) |x| try m.put("name", x);
        _ = try k.state(m.value());
        const t1 = try mkv(a, &.{s}, &.{.{ .script = "\x51", .sats = 1 }}, 151);
        try testing.expectError(error.BadFacts, play(&k, t1));
    }
}

test "topic + lookup: burns: into the payout (a larger output), all paid as fee: nothing admitted, the coin removed; name answers none, mine the origin; the burner rolled back: the name answers its last output again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const s = originOf(f, "935e2a47");
    const t1 = try mkv(a, &.{s}, &.{.{ .script = "\x51", .sats = 1 }}, 51);
    _ = try play(&k, t1);
    const fund = try funding(a, &.{5000}, 52);
    // The name onto the payout: inputs [name, funding], outputs [payout 1000, 1, change].
    const burn = try mkv(a, &.{ outAt(t1, 0), outAt(fund, 0) }, &.{ .{ .script = "\x51", .sats = 1000 }, .{ .script = "\x51", .sats = 1 }, .{ .script = "\x51", .sats = 3998 } }, 53);
    const before = k.under("opns/");
    const x = try play(&k, burn);
    try testing.expect(x.took);
    try testing.expectEqualSlices(u32, &.{}, x.outputs);
    try testing.expectEqualSlices(u32, &.{0}, x.removed);
    try testing.expectEqual(before, k.under("opns/"));
    try expectNone(try ask(&k, "name", "s"));
    try expectOne(try ask(&k, "mine", "s"), s.txid, 2, null);
    try rollback(&k, burn);
    try expectOne(try ask(&k, "name", "s"), outAt(t1, 0).txid, 0, null);
    // All paid as fee: no outputs reach it.
    const fee = try mkv(a, &.{outAt(t1, 0)}, &.{}, 54);
    const y = try play(&k, fee);
    try testing.expect(y.took);
    try testing.expectEqualSlices(u32, &.{}, y.outputs);
    try expectNone(try ask(&k, "name", "s"));
}

test "topic + lookup: a move rolled back: the name answers the output before it; restored: the move again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const s = originOf(f, "935e2a47");
    const t1 = try mkv(a, &.{s}, &.{.{ .script = "\x51", .sats = 1 }}, 61);
    const t2 = try mkv(a, &.{outAt(t1, 0)}, &.{ .{ .script = "\x52", .sats = 0 }, .{ .script = "\x51", .sats = 1 } }, 62);
    try playAll(&k, &.{ t1, t2 });
    try expectOne(try ask(&k, "name", "s"), outAt(t2, 1).txid, 1, null);
    const n = k.under("opns/");
    try rollback(&k, t2);
    try testing.expectEqual(n, k.under("opns/"));
    try expectOne(try ask(&k, "name", "s"), outAt(t1, 0).txid, 0, null);
    try rollback(&k, t1);
    try expectOne(try ask(&k, "name", "s"), s.txid, 2, null);
    try restore(&k, t1);
    try expectOne(try ask(&k, "name", "s"), outAt(t1, 0).txid, 0, null);
    try restore(&k, t2);
    try expectOne(try ask(&k, "name", "s"), outAt(t2, 1).txid, 1, null);
}

test "topic: two names spent after one funding input (a batch purchase) land on outputs 3 and 4" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const fund = try funding(a, &.{ 10000, 500 }, 71);
    const batch = try mkv(a, &.{ outAt(fund, 0), originOf(f, "935e2a47"), originOf(f, "2b00ff12"), outAt(fund, 1) }, &.{
        .{ .script = "\x51", .sats = 7000 }, .{ .script = "\x51", .sats = 1000 }, .{ .script = "\x51", .sats = 2000 },
        .{ .script = "\x51", .sats = 1 },    .{ .script = "\x51", .sats = 1 },    .{ .script = "\x51", .sats = 498 },
    }, 72);
    const x = try playWith(&k, batch, &.{fund});
    try testing.expectEqualSlices(u32, &.{ 3, 4 }, x.outputs);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, x.removed);
    try expectOne(try ask(&k, "name", "s"), outAt(batch, 3).txid, 3, null);
    try expectOne(try ask(&k, "name", "j"), outAt(batch, 4).txid, 4, null);
}

test "topic: a count that needs a value it cannot read fails MissingParents naming exactly that source (not an input after the name); the same transaction with it carried raw is admitted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const front = try funding(a, &.{ 10000, 500 }, 81);
    const after = try funding(a, &.{500}, 82);
    const t = try mkv(a, &.{ outAt(front, 0), originOf(f, "935e2a47"), outAt(after, 0) }, &.{ .{ .script = "\x51", .sats = 10000 }, .{ .script = "\x51", .sats = 1 }, .{ .script = "\x51", .sats = 499 } }, 83);
    const n = k.rows.items.len;
    const text = try refusal(&k, t, &.{});
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "MissingParents: {s}", .{&hexOf(w.beef.txidOf(front))}), text);
    try testing.expectEqual(n, k.rows.items.len);
    const x = try playWith(&k, t, &.{front});
    try testing.expectEqualSlices(u32, &.{1}, x.outputs);
    // A name that needs no source (input 0) is judged with nothing carried.
    const t2 = try mkv(a, &.{ outAt(t, 1), outAt(after, 0) }, &.{ .{ .script = "\x51", .sats = 1 }, .{ .script = "\x51", .sats = 400 } }, 84);
    try testing.expectEqualSlices(u32, &.{0}, (try play(&k, t2)).outputs);
}

test "topic + lookup: a name moved into an output whose script is the mine covenant with a forged state (a real node's script, copied) is a NAME; a spend of it is judged a transfer: no outputs 0, 1, 2 by position, no opns/mine or opns/name written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const s = originOf(f, "935e2a47");
    const m = try f.tx(a, "4953bef7"); // a mint not in the tree: node "bitcoins", child "bitcoinsa"
    const node = out(try f.tx(a, "935e2a47"), 0); // decodes as this tree's root node
    try testing.expect(contract.decode(node) != null);
    const t1 = try mkv(a, &.{s}, &.{.{ .script = node, .sats = 1 }}, 91);
    const x1 = try play(&k, t1);
    try testing.expectEqualSlices(u32, &.{0}, x1.outputs);
    try testing.expectEqualSlices(u32, &.{}, x1.retained);
    try expectOne(try ask(&k, "name", "s"), outAt(t1, 0).txid, 0, null);
    const mines = k.under("opns/mine");
    const names = k.under("opns/name/");
    // Spend it as a mint would be spent: outputs copied from a real mint (two nodes and a name).
    const t2 = try mkv(a, &.{outAt(t1, 0)}, &.{ .{ .script = out(m, 0), .sats = 1 }, .{ .script = out(m, 1), .sats = 1 }, .{ .script = out(m, 2), .sats = 1 } }, 92);
    const x2 = try play(&k, t2);
    try testing.expectEqualSlices(u32, &.{0}, x2.outputs);
    try testing.expectEqualSlices(u32, &.{}, x2.retained);
    try testing.expectEqualSlices(u32, &.{0}, x2.removed);
    try testing.expectEqual(mines, k.under("opns/mine"));
    try testing.expectEqual(names, k.under("opns/name/"));
    try expectNone(try ask(&k, "name", "bitcoinsa"));
    try expectOne(try ask(&k, "mine", "bitcoinsa"), txidOf(f, "2320c9d7"), 0, "");
    try expectOne(try ask(&k, "name", "s"), outAt(t2, 0).txid, 0, null);
}

test "topic + lookup: a mint that also spends a name: outputs 0, 1, 2 by position, the mine retained, the name removed; landing on output 1 the name gets no new output and reads as burned; landing on output 3 it moves there" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const m = try f.tx(a, "4953bef7");
    const mine: Out = .{ .txid = txidOf(f, "2b17a6c5"), .vout = 1 }; // the mine "shr", 1 sat
    const t = try mkv(a, &.{ mine, originOf(f, "935e2a47") }, &.{ .{ .script = out(m, 0), .sats = 1 }, .{ .script = out(m, 1), .sats = 1 }, .{ .script = out(m, 2), .sats = 1 } }, 101);
    const x = try play(&k, t);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, x.outputs);
    try testing.expectEqualSlices(u32, &.{0}, x.retained);
    try testing.expectEqualSlices(u32, &.{1}, x.removed);
    try expectNone(try ask(&k, "name", "s"));
    try expectOne(try ask(&k, "name", "bitcoinsa"), outAt(t, 2).txid, 2, null);
    try expectOne(try ask(&k, "mine", "bitcoinsx"), outAt(t, 0).txid, 0, "bitcoins");
    // Another: the mine "sh" restated at 2b17a6c5:0, a 2-sat funding input, the name "j": S = 4, output 3.
    const fund = try funding(a, &.{2}, 102);
    const t2 = try mkv(a, &.{ .{ .txid = txidOf(f, "2b17a6c5"), .vout = 0 }, outAt(fund, 0), originOf(f, "2b00ff12") }, &.{ .{ .script = out(m, 0), .sats = 1 }, .{ .script = out(m, 1), .sats = 1 }, .{ .script = out(m, 2), .sats = 1 }, .{ .script = "\x51", .sats = 1 } }, 103);
    const y = try playWith(&k, t2, &.{fund});
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, y.outputs);
    try testing.expectEqualSlices(u32, &.{0}, y.retained);
    try testing.expectEqualSlices(u32, &.{2}, y.removed);
    try expectOne(try ask(&k, "name", "j"), outAt(t2, 3).txid, 3, null);
}

test "topic: a rolled-back mint's children are no longer mines: a spend of its output 1 is not taken, and judged with that coin named it is a name (no outputs 0, 1, 2)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const child: Out = .{ .txid = txidOf(f, "2b17a6c5"), .vout = 1 };
    const t = try mkv(a, &.{child}, &.{ .{ .script = "\x51", .sats = 1 }, .{ .script = "\x51", .sats = 1 }, .{ .script = "\x51", .sats = 1 } }, 111);
    const live = try identifyWith(&k, t, &.{}, &.{0});
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, try uintsOf(a, live.get("outputsToAdmit")));
    try testing.expectEqualSlices(u32, &.{0}, try uintsOf(a, live.get("coinsToRetain")));
    try rollback(&k, f.get("2b17a6c5"));
    try testing.expect(!(try play(&k, t)).took);
    const judged = try identifyWith(&k, t, &.{}, &.{0});
    try testing.expectEqualSlices(u32, &.{0}, try uintsOf(a, judged.get("outputsToAdmit")));
    try testing.expectEqualSlices(u32, &.{}, try uintsOf(a, judged.get("coinsToRetain")));
}

/// `lookup {service, query: {type: "listed", before?, limit?}}`: the output-list's outputs.
fn askListed(k: *Kernel, before: ?[2]i64, limit: ?i64) ![]const Got {
    const a = k.a;
    var q = cbor.MapBuilder.init(a);
    try q.put("type", cbor.string("listed"));
    if (before) |b| {
        var v = cbor.MapBuilder.init(a);
        try v.put("tick", cbor.int(b[0]));
        try v.put("i", cbor.int(b[1]));
        try q.put("before", v.value());
    }
    if (limit) |l| try q.put("limit", cbor.int(l));
    var arg = cbor.MapBuilder.init(a);
    try arg.put("service", cbor.string(SERVICE));
    try arg.put("query", q.value());
    const ans = try lookup.handle(k, opns_lookup, "lookup", arg.value());
    const outs = ans.get("outputs").?.array;
    const got = try a.alloc(Got, outs.len);
    for (outs, got) |o, *g| g.* = .{
        .txid = try hdr.fromHex(Value.str(o.get("txid")).?),
        .vout = @intCast(Value.intOf(o.get("outputIndex")).?),
        .context = Value.bytesOf(o.get("context")),
    };
    return got;
}

/// A listed row's context: dag-cbor {name, version: {tick, i}}.
fn listedContext(a: Allocator, g: Got) !struct { name: []const u8, version: [2]i64 } {
    const v = try cbor.decode(a, g.context.?);
    try testing.expectEqual(@as(usize, 2), v.map.len);
    const ver = v.get("version").?;
    return .{ .name = Value.str(v.get("name")).?, .version = .{ @intCast(Value.intOf(ver.get("tick")).?), @intCast(Value.intOf(ver.get("i")).?) } };
}

fn expectListed(got: []const Got, want: []const struct { Out, []const u8 }) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(want.len, got.len);
    for (want, got) |x, g| {
        try testing.expectEqualSlices(u8, &x[0].txid, &g.txid);
        try testing.expectEqual(x[0].vout, g.vout);
        try testing.expectEqualStrings(x[1], (try listedContext(arena.allocator(), g)).name);
    }
}

/// The version of the latest `opns/listed/<name>`.
fn listedVersion(k: *Kernel, name: []const u8) ![2]i64 {
    const r = k.latest(try std.fmt.allocPrint(k.a, "opns/listed/{s}", .{name})).?;
    return .{ r.tick, r.i };
}

test "lookup: listings: a name landing on an OrdLock v2 output states opns/listed/<name>; listed answers the live ones (unspent in the topic) newest first, context {name, version}; bought, burned or cancelled (spent): left out, nothing written; a purchase rolled back: live again; listed again: the newest; before and limit page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    try expectListed(try askListed(&k, null, null), &.{});
    // Each listing's name is carried from the spent coin's opns/output: the mints' chain/tx are not
    // read at a transfer (dropped here, the names still stated).
    for ([_][]const u8{ "935e2a47", "2b00ff12", "29ad92e0", "2b17a6c5" }) |p| {
        const n = try std.fmt.allocPrint(a, "chain/tx/{s}", .{&hexOf(txidOf(f, p))});
        try testing.expectEqual(@as(usize, 1), k.versions(n));
        k.drop(n);
    }
    const vector = try hexFile(a, "src/fixtures/ordlock/v2_listing_vector.hex");
    var listings: [4][]const u8 = undefined;
    for ([_][]const u8{ "935e2a47", "2b00ff12", "29ad92e0", "2b17a6c5" }, &listings, 0..) |p, *l, i| {
        l.* = try mkv(a, &.{originOf(f, p)}, &.{.{ .script = vector, .sats = 1 }}, @intCast(120 + i));
        try testing.expectEqualSlices(u32, &.{0}, (try play(&k, l.*)).outputs);
    }
    try testing.expectEqual(@as(usize, 4), k.under("opns/listed/"));
    for ([_][]const u8{ "s", "j", "sh", "shr" }, listings) |name, l| {
        try testing.expectEqual(@as(usize, 1), k.versions(try std.fmt.allocPrint(a, "opns/listed/{s}", .{name})));
        try testing.expectEqualStrings(name, try nameAt(&k, outAt(l, 0)));
    }
    // The name query answers the listing output itself, no context.
    try expectOne(try ask(&k, "name", "sh"), outAt(listings[2], 0).txid, 0, null);
    try expectListed(try askListed(&k, null, null), &.{ .{ outAt(listings[3], 0), "shr" }, .{ outAt(listings[2], 0), "sh" }, .{ outAt(listings[1], 0), "j" }, .{ outAt(listings[0], 0), "s" } });
    // Bought: "j" moves on to the buyer (front funding 1000, the listing, more funding).
    const front = try funding(a, &.{ 1000, 500 }, 131);
    const buy = try mkv(a, &.{ outAt(front, 0), outAt(listings[1], 0), outAt(front, 1) }, &.{ .{ .script = "\x51", .sats = 0 }, .{ .script = "\x51", .sats = 1000 }, .{ .script = "\x53", .sats = 1 }, .{ .script = "\x51", .sats = 499 } }, 132);
    const n = k.under("opns/listed/");
    try testing.expectEqualSlices(u32, &.{2}, (try playWith(&k, buy, &.{front})).outputs);
    try testing.expectEqual(n, k.under("opns/listed/"));
    // Burned: "sh" paid as fee.
    _ = try play(&k, try mkv(a, &.{outAt(listings[2], 0)}, &.{}, 133));
    try expectListed(try askListed(&k, null, null), &.{ .{ outAt(listings[3], 0), "shr" }, .{ outAt(listings[0], 0), "s" } });
    // Paging: the first row, then the rows before its version.
    try expectListed(try askListed(&k, null, 1), &.{.{ outAt(listings[3], 0), "shr" }});
    try expectListed(try askListed(&k, try listedVersion(&k, "shr"), 1), &.{.{ outAt(listings[0], 0), "s" }});
    try expectListed(try askListed(&k, try listedVersion(&k, "s"), null), &.{});
    try expectListed(try askListed(&k, null, 0), &.{});
    // The purchase rolled back: "j" is listed again (its listing output current again).
    try rollback(&k, buy);
    try expectListed(try askListed(&k, null, null), &.{ .{ outAt(listings[3], 0), "shr" }, .{ outAt(listings[1], 0), "j" }, .{ outAt(listings[0], 0), "s" } });
    // Cancelled: "s" spent back to a plain 1-sat output; the listing is spent, nothing written for it.
    const m = k.under("opns/listed/");
    const cancel = try mkv(a, &.{ outAt(listings[0], 0), outAt(front, 1) }, &.{ .{ .script = "\x51", .sats = 1 }, .{ .script = "\x51", .sats = 490 } }, 134);
    try testing.expectEqualSlices(u32, &.{0}, (try playWith(&k, cancel, &.{front})).outputs);
    try testing.expectEqual(m, k.under("opns/listed/"));
    try expectListed(try askListed(&k, null, null), &.{ .{ outAt(listings[3], 0), "shr" }, .{ outAt(listings[1], 0), "j" } });
    try expectOne(try ask(&k, "name", "s"), outAt(cancel, 0).txid, 0, null);
    // Listed again by its owner: a new listing output, the newest row.
    const relist = try mkv(a, &.{outAt(cancel, 0)}, &.{.{ .script = vector, .sats = 1 }}, 135);
    _ = try play(&k, relist);
    try expectListed(try askListed(&k, null, null), &.{ .{ outAt(relist, 0), "s" }, .{ outAt(listings[3], 0), "shr" }, .{ outAt(listings[1], 0), "j" } });
}

test "lookup: listed pages with only what its answers give: three listings, two at a time, the next page `before` the last row's version from its context" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const vector = try hexFile(a, "src/fixtures/ordlock/v2_listing_vector.hex");
    var listings: [3][]const u8 = undefined;
    for ([_][]const u8{ "935e2a47", "2b00ff12", "29ad92e0" }, &listings, 0..) |p, *l, i| {
        l.* = try mkv(a, &.{originOf(f, p)}, &.{.{ .script = vector, .sats = 1 }}, @intCast(140 + i));
        _ = try play(&k, l.*);
    }
    var seen: std.ArrayList([]const u8) = .empty;
    var cursor: ?[2]i64 = null;
    var pages: usize = 0;
    while (true) {
        const page = try askListed(&k, cursor, 2);
        if (page.len == 0) break;
        pages += 1;
        try testing.expect(page.len <= 2);
        for (page) |g| try seen.append(a, (try listedContext(a, g)).name);
        cursor = (try listedContext(a, page[page.len - 1])).version;
    }
    try testing.expectEqual(@as(usize, 2), pages);
    try testing.expectEqual(@as(usize, 3), seen.items.len);
    for ([_][]const u8{ "sh", "j", "s" }, seen.items) |want, got| try testing.expectEqualStrings(want, got);
    // The context's version is the listed fact's own.
    const first = (try askListed(&k, null, 1))[0];
    try testing.expectEqual(try listedVersion(&k, "sh"), (try listedContext(a, first)).version);
}

test "lookup: listed between pages: a new listing, a sale and a relisting after page one leave page two the older rows, none twice; a rolled-back relisting answers the listing before it, in that one's place" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const vector = try hexFile(a, "src/fixtures/ordlock/v2_listing_vector.hex");
    var l: [4][]const u8 = undefined;
    for ([_][]const u8{ "935e2a47", "2b00ff12", "29ad92e0", "2b17a6c5" }, &l, 0..) |p, *x, i| {
        x.* = try mkv(a, &.{originOf(f, p)}, &.{.{ .script = vector, .sats = 1 }}, @intCast(150 + i));
        if (i < 3) _ = try play(&k, x.*);
    }
    // s, j, sh listed in that order; page one is "sh".
    const one = try askListed(&k, null, 1);
    try expectListed(one, &.{.{ outAt(l[2], 0), "sh" }});
    const cursor = (try listedContext(a, one[0])).version;
    // Then "shr" is listed, "j" sold, "s" cancelled and listed again.
    _ = try play(&k, l[3]);
    _ = try play(&k, try mkv(a, &.{outAt(l[1], 0)}, &.{.{ .script = "\x53", .sats = 1 }}, 160));
    const cancel = try mkv(a, &.{outAt(l[0], 0)}, &.{.{ .script = "\x51", .sats = 1 }}, 161);
    _ = try play(&k, cancel);
    const relist = try mkv(a, &.{outAt(cancel, 0)}, &.{.{ .script = vector, .sats = 1 }}, 162);
    _ = try play(&k, relist);
    try expectListed(try askListed(&k, cursor, 1), &.{});
    try expectListed(try askListed(&k, null, null), &.{ .{ outAt(relist, 0), "s" }, .{ outAt(l[3], 0), "shr" }, .{ outAt(l[2], 0), "sh" } });
    // The relisting and the cancel rolled back: the first listing of "s" is live again, last.
    try rollback(&k, relist);
    try rollback(&k, cancel);
    try expectListed(try askListed(&k, null, null), &.{ .{ outAt(l[3], 0), "shr" }, .{ outAt(l[2], 0), "sh" }, .{ outAt(l[0], 0), "s" } });
    try expectListed(try askListed(&k, cursor, 1), &.{.{ outAt(l[0], 0), "s" }});
}

/// A listing stated as facts alone: `name` listed at a made-up output, its transaction admitted.
fn stateListing(k: *Kernel, name: []const u8, txid: [32]u8) !void {
    k.tick += 1;
    var ad = cbor.MapBuilder.init(k.a);
    try ad.put("event", cbor.string(try admitName(k.a, txid)));
    try ad.put("outputsToAdmit", try uintValues(k.a, &.{0}));
    try ad.put("coinsToRetain", try uintValues(k.a, &.{}));
    try ad.put("coinsRemoved", try uintValues(k.a, &.{}));
    _ = try k.state(ad.value());
    var m = cbor.MapBuilder.init(k.a);
    try m.put("event", cbor.string(try std.fmt.allocPrint(k.a, "opns/listed/{s}", .{name})));
    try m.put("txid", .{ .bytes = try k.a.dupe(u8, &txid) });
    try m.put("vout", cbor.int(0));
    _ = try k.state(m.value());
}

fn madeTxid(n: u32) [32]u8 {
    var t: [32]u8 = @splat(0xab);
    std.mem.writeInt(u32, t[0..4], n, .little);
    return t;
}

test "lookup: a listed page reads what it answers: one read of the listed facts, two per live listing, the same with 40 or 400 names listed, on the first page and a later one; a sold listing passed over costs its spender's read more" {
    for ([_]u32{ 40, 400 }) |n| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var k: Kernel = .{ .a = a };
        for (0..n) |i| try stateListing(&k, try std.fmt.allocPrint(a, "n{d}", .{i}), madeTxid(@intCast(i)));
        k.reads = 0;
        const first = try askListed(&k, null, 10);
        try testing.expectEqual(@as(usize, 10), first.len);
        try testing.expectEqual(@as(usize, 1 + 2 * 10), k.reads);
        k.reads = 0;
        const second = try askListed(&k, (try listedContext(a, first[9])).version, 10);
        try testing.expectEqual(@as(usize, 10), second.len);
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "n{d}", .{n - 11}), (try listedContext(a, second[0])).name);
        try testing.expectEqual(@as(usize, 1 + 2 * 10), k.reads);
        // The newest sold: passed over, the page filled from the next.
        k.tick += 1;
        try k.stateId(try spentName(a, madeTxid(n - 1), 0), txId(madeTxid(0)));
        k.reads = 0;
        try testing.expectEqual(@as(usize, 10), (try askListed(&k, null, 10)).len);
        try testing.expectEqual(@as(usize, 1 + 3 + 2 * 10), k.reads);
    }
}

/// `listed` as it was answered before it read page by page (0.6.0): every name's newest live version
/// found first, then sorted, then cut. Kept as the measure of the answers.
fn listedWhole(k: *Kernel, before: ?[2]i64, limit: ?i64) ![]const Got {
    const a = k.a;
    const Found = struct {
        got: Got,
        version: [2]i64,
        fn less(x: [2]i64, y: [2]i64) bool {
            return x[0] < y[0] or (x[0] == y[0] and x[1] < y[1]);
        }
        fn newer(_: void, x: @This(), y: @This()) bool {
            return less(y.version, x.version);
        }
    };
    var found: std.ArrayList(Found) = .empty;
    var seen = std.StringHashMap(void).init(a);
    var i = k.rows.items.len;
    while (i > 0) {
        i -= 1;
        const r = k.rows.items[i];
        if (!std.mem.startsWith(u8, r.name, "opns/listed/") or seen.contains(r.name)) continue;
        const txid = Value.bytesOf(r.record.get("txid")).?[0..32].*;
        if ((try liveAdmit(k, txid)) == null) continue;
        if (k.latest(try spentName(a, txid, 0))) |s| {
            const by = w.store.bitcoinHash(s.id).?;
            if (!eql(u8, &by, &@as([32]u8, @splat(0))) and (try liveAdmit(k, by)) != null) continue;
        }
        try seen.put(r.name, {});
        const version: [2]i64 = .{ r.tick, r.i };
        if (before) |b| if (!Found.less(version, b)) continue;
        var v = cbor.MapBuilder.init(a);
        try v.put("tick", cbor.int(r.tick));
        try v.put("i", cbor.int(r.i));
        var m = cbor.MapBuilder.init(a);
        try m.put("name", cbor.string(r.name["opns/listed/".len..]));
        try m.put("version", v.value());
        try found.append(a, .{ .got = .{ .txid = txid, .vout = 0, .context = try cbor.encode(a, m.value()) }, .version = version });
    }
    std.mem.sort(Found, found.items, {}, Found.newer);
    const n = if (limit) |x| @min(@as(usize, @intCast(x)), found.items.len) else found.items.len;
    const out_ = try a.alloc(Got, n);
    for (found.items[0..n], out_) |x, *o| o.* = x.got;
    return out_;
}

test "lookup: listed answers what it answered when it read the whole market: 200 made-up markets (listed again, sold, rolled back, restored, in any order), every `before`, limits none, 0, 1, 3" {
    var prng = std.Random.DefaultPrng.init(20261223);
    const rnd = prng.random();
    for (0..200) |_| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var k: Kernel = .{ .a = a };
        var made: u32 = 0;
        for (0..30) |_| {
            const some = madeTxid(if (made == 0) 0 else rnd.uintLessThan(u32, made));
            switch (rnd.uintLessThan(u8, 6)) {
                0, 1, 2 => {
                    try stateListing(&k, &.{'a' + rnd.uintLessThan(u8, 5)}, madeTxid(made));
                    made += 1;
                },
                3 => { // sold, or the spender rolled back
                    k.tick += 1;
                    const by = if (rnd.boolean()) txId(madeTxid(rnd.uintLessThan(u32, made + 1))) else sk.Id.zero(.bitcoin_tx);
                    try k.stateId(try spentName(a, some, 0), by);
                },
                4 => { // the listing rolled back
                    k.tick += 1;
                    try k.stateId(try admitName(a, some), sk.Id.zero(.dag_cbor));
                },
                else => if (made > 0) { // restored: admitted and stated again
                    const name = for (k.rows.items) |r| {
                        if (std.mem.startsWith(u8, r.name, "opns/listed/") and eql(u8, Value.bytesOf(r.record.get("txid")).?, &some)) break r.name["opns/listed/".len..];
                    } else unreachable;
                    try stateListing(&k, name, some);
                },
            }
        }
        var befores: std.ArrayList(?[2]i64) = .empty;
        try befores.append(a, null);
        for (k.rows.items) |r| try befores.append(a, .{ r.tick, r.i });
        for (befores.items) |b| for ([_]?i64{ null, 0, 1, 3 }) |limit| {
            const want = try listedWhole(&k, b, limit);
            const got = try askListed(&k, b, limit);
            try testing.expectEqual(want.len, got.len);
            for (want, got) |x, g| {
                try testing.expectEqualSlices(u8, &x.txid, &g.txid);
                try testing.expectEqual(x.vout, g.vout);
                try testing.expectEqualSlices(u8, x.context.?, g.context.?);
            }
        };
    }
}

/// `lookup {service, query: {type: "spender", outpoints}}`, each outpoint as `<txid hex>.<vout>`: the
/// output-list's outputs.
fn askSpender(k: *Kernel, outpoints: []const Out) ![]const Got {
    const a = k.a;
    const xs = try a.alloc(Value, outpoints.len);
    for (outpoints, xs) |o, *x| x.* = cbor.string(try std.fmt.allocPrint(a, "{s}.{d}", .{ &hexOf(o.txid), o.vout }));
    var q = cbor.MapBuilder.init(a);
    try q.put("type", cbor.string("spender"));
    try q.put("outpoints", .{ .array = xs });
    return askQuery(k, q.value());
}

/// `lookup {service, query}`: the output-list's outputs.
fn askQuery(k: *Kernel, query: Value) ![]const Got {
    const a = k.a;
    var arg = cbor.MapBuilder.init(a);
    try arg.put("service", cbor.string(SERVICE));
    try arg.put("query", query);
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

/// The spender answer is exactly `want` (spender, input index), no context; and each output MATCHES
/// the outpoint asked as a caller matches it: the spender (the BEEF's last transaction: its
/// `chain/tx` here) has at `inputs[outputIndex]` that outpoint.
fn expectSpenders(k: *Kernel, got: []const Got, want: []const struct { []const u8, u32, Out }) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |x, g| {
        try testing.expectEqualSlices(u8, &w.beef.txidOf(x[0]), &g.txid);
        try testing.expectEqual(x[1], g.vout);
        try testing.expect(g.context == null);
        const raw = Value.bytesOf(k.latest(try std.fmt.allocPrint(k.a, "chain/tx/{s}", .{&hexOf(g.txid)})).?.record).?;
        const in = (try Tx.parse(k.a, raw)).inputs[g.vout].previous_outpoint;
        try testing.expectEqualSlices(u8, &x[2].txid, &in.txid.bytes);
        try testing.expectEqual(x[2].vout, in.index);
    }
}

test "lookup: spender: one query of four listings (one bought, one cancelled, two unspent) answers the purchase and the cancel in the order asked, each at its spending input; matched by inputs[outputIndex]; the purchase rolled back: no output, restored: again; an empty list: none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const vector = try hexFile(a, "src/fixtures/ordlock/v2_listing_vector.hex");
    var listings: [4]Out = undefined;
    for ([_][]const u8{ "935e2a47", "2b00ff12", "29ad92e0", "2b17a6c5" }, &listings, 0..) |p, *l, i| {
        const raw = try mkv(a, &.{originOf(f, p)}, &.{.{ .script = vector, .sats = 1 }}, @intCast(170 + i));
        try testing.expectEqualSlices(u32, &.{0}, (try play(&k, raw)).outputs);
        l.* = outAt(raw, 0);
    }
    try expectSpenders(&k, try askSpender(&k, &listings), &.{});
    // Bought: "j"'s listing at input 1 (front funding, the listing, more funding); the name lands on 2.
    const front = try funding(a, &.{ 1000, 500 }, 181);
    const buy = try mkv(a, &.{ outAt(front, 0), listings[1], outAt(front, 1) }, &.{ .{ .script = "\x51", .sats = 0 }, .{ .script = "\x51", .sats = 1000 }, .{ .script = "\x53", .sats = 1 }, .{ .script = "\x51", .sats = 499 } }, 182);
    try testing.expectEqualSlices(u32, &.{2}, (try playWith(&k, buy, &.{front})).outputs);
    // Cancelled: "s"'s listing at input 0, back to a plain 1-sat output.
    const fund = try funding(a, &.{500}, 183);
    const cancel = try mkv(a, &.{ listings[0], outAt(fund, 0) }, &.{ .{ .script = "\x51", .sats = 1 }, .{ .script = "\x51", .sats = 490 } }, 184);
    try testing.expectEqualSlices(u32, &.{0}, (try play(&k, cancel)).outputs);
    // Asked j, sh, s, shr: the purchase (input 1), then the cancel (input 0).
    const asked = [_]Out{ listings[1], listings[2], listings[0], listings[3] };
    try expectSpenders(&k, try askSpender(&k, &asked), &.{ .{ buy, 1, listings[1] }, .{ cancel, 0, listings[0] } });
    // Asked the other way round: the other order.
    try expectSpenders(&k, try askSpender(&k, &.{ listings[0], listings[1] }), &.{ .{ cancel, 0, listings[0] }, .{ buy, 1, listings[1] } });
    // The purchase rolled back: no output for "j"; restored: answered again.
    try rollback(&k, buy);
    try expectSpenders(&k, try askSpender(&k, &asked), &.{.{ cancel, 0, listings[0] }});
    try restore(&k, buy);
    try expectSpenders(&k, try askSpender(&k, &asked), &.{ .{ buy, 1, listings[1] }, .{ cancel, 0, listings[0] } });
    // The spender's chain/tx not held: no output for it.
    k.drop(try std.fmt.allocPrint(a, "chain/tx/{s}", .{&hexOf(w.beef.txidOf(cancel))}));
    try expectSpenders(&k, try askSpender(&k, &asked), &.{.{ buy, 1, listings[1] }});
    // An empty list: an empty output-list.
    try expectSpenders(&k, try askSpender(&k, &.{}), &.{});
}

test "lookup: spender: a batch purchase spending two asked names answers two outputs, the same txid at different input indexes; not listing-specific (a plain name's transfer); an outpoint the topic never held: no output" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const s = originOf(f, "935e2a47");
    const j = originOf(f, "2b00ff12");
    const fund = try funding(a, &.{ 10000, 500 }, 191);
    const batch = try mkv(a, &.{ outAt(fund, 0), s, j, outAt(fund, 1) }, &.{
        .{ .script = "\x51", .sats = 7000 }, .{ .script = "\x51", .sats = 1000 }, .{ .script = "\x51", .sats = 2000 },
        .{ .script = "\x51", .sats = 1 },    .{ .script = "\x51", .sats = 1 },    .{ .script = "\x51", .sats = 498 },
    }, 192);
    try testing.expectEqualSlices(u32, &.{ 3, 4 }, (try playWith(&k, batch, &.{fund})).outputs);
    try expectSpenders(&k, try askSpender(&k, &.{ s, j }), &.{ .{ batch, 1, s }, .{ batch, 2, j } });
    // A plain name output moved on: its spender.
    const sh = originOf(f, "29ad92e0");
    const t1 = try mkv(a, &.{sh}, &.{.{ .script = "\x51", .sats = 1 }}, 193);
    _ = try play(&k, t1);
    // Never held by the topic (a funding output the batch spent; an outpoint of nothing); unspent
    // (t1's landing): no output.
    try expectSpenders(&k, try askSpender(&k, &.{ outAt(fund, 0), .{ .txid = @splat(0x77), .vout = 0 }, outAt(t1, 0), sh, j }), &.{ .{ t1, 0, sh }, .{ batch, 2, j } });
}

test "lookup: spender: outpoints missing or not a list, an element of 63 hex, with no dot, a vout no number, or not text: BadQuery" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var k: Kernel = .{ .a = a };
    const h = hexOf(@splat(0x11));
    const good = cbor.string(try std.fmt.allocPrint(a, "{s}.0", .{&h}));
    const bad = [_]?Value{
        null,
        cbor.string("x"),
        .{ .map = &.{} },
        .{ .array = &.{ good, cbor.string(try std.fmt.allocPrint(a, "{s}.0", .{h[0..63]})) } },
        .{ .array = &.{cbor.string(try std.fmt.allocPrint(a, "{s}0", .{&h}))} },
        .{ .array = &.{cbor.string(try std.fmt.allocPrint(a, "{s}.x", .{&h}))} },
        .{ .array = &.{ good, cbor.int(1) } },
        .{ .array = &.{.{ .bytes = &h }} },
    };
    for (bad) |b| {
        var q = cbor.MapBuilder.init(a);
        try q.put("type", cbor.string("spender"));
        if (b) |x| try q.put("outpoints", x);
        var arg = cbor.MapBuilder.init(a);
        try arg.put("service", cbor.string(SERVICE));
        try arg.put("query", q.value());
        try testing.expectError(error.BadQuery, lookup.handle(&k, opns_lookup, "lookup", arg.value()));
    }
    // The same element well formed: answered (none spent here).
    var q = cbor.MapBuilder.init(a);
    try q.put("type", cbor.string("spender"));
    try q.put("outpoints", .{ .array = &.{good} });
    try testing.expectEqual(@as(usize, 0), (try askQuery(&k, q.value())).len);
}

// --- the outpoint route (src/lookup.zig `outputAnswer`, the page program's read `output`) ---

const Answered = struct { status: i128, type: []const u8, body: []const u8 };

/// `GET <path>` answered by the outpoint route over the kernel's facts, as the page's read `output`.
fn getOutput(k: *Kernel, path: []const u8) !Answered {
    const req: sk.Request = .{ .method = "GET", .path = path, .query = "", .headers = &.{}, .body = "", .sender = null, .passed = &.{} };
    const ans = try opns_lookup.outputAnswer(k, req);
    try testing.expectEqual(@as(usize, 3), ans.map.len);
    return .{ .status = Value.intOf(ans.get("status")).?, .type = Value.str(ans.get("type")).?, .body = Value.bytesOf(ans.get("body")).? };
}

fn outputPath(a: Allocator, o: Out) ![]const u8 {
    return std.fmt.allocPrint(a, "/opns/output/{s}.{d}", .{ &hexOf(o.txid), o.vout });
}

/// The route answers 200, exactly {"name":<name>,"origin":"<origin hex>.<vout>"}, application/json.
fn expectNamed(k: *Kernel, o: Out, name: []const u8, origin: Out) !void {
    const got = try getOutput(k, try outputPath(k.a, o));
    try testing.expectEqual(@as(i128, 200), got.status);
    try testing.expectEqualStrings("application/json", got.type);
    try testing.expectEqualStrings(try std.fmt.allocPrint(k.a, "{{\"name\":\"{s}\",\"origin\":\"{s}.{d}\"}}", .{ name, &hexOf(origin.txid), origin.vout }), got.body);
}

/// The route answers 404, exactly {"status":"error","message":"no name at <what the path asked>"}.
fn expectNoName(k: *Kernel, path: []const u8) !void {
    const got = try getOutput(k, path);
    try testing.expectEqual(@as(i128, 404), got.status);
    try testing.expectEqualStrings("application/json", got.type);
    const asked = if (std.mem.startsWith(u8, path, "/opns/output/")) path["/opns/output/".len..] else path;
    try testing.expectEqualStrings(try std.fmt.allocPrint(k.a, "{{\"status\":\"error\",\"message\":\"no name at {s}\"}}", .{asked}), got.body);
}

test "route: GET /opns/output/<outpoint>: an origin and a landing answer {name, origin}; still after the name moved on and after it was burned; a rolled-back landing, a funding output, a mine, malformed paths: 404; upper-case hex is found" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    // Before anything is admitted: no name anywhere.
    try expectNoName(&k, try outputPath(a, originOf(f, "935e2a47")));
    try playAll(&k, try treeRaws(a, f));
    const s = originOf(f, "935e2a47");
    // Every minted origin: its own name, itself the origin.
    for ([_][2][]const u8{ .{ "s", "935e2a47" }, .{ "j", "2b00ff12" }, .{ "sh", "29ad92e0" }, .{ "shr", "2b17a6c5" }, .{ "a", "2320c9d7" }, .{ "sc", "613a8a5d" } }) |x| {
        try expectNamed(&k, originOf(f, x[1]), x[0], originOf(f, x[1]));
    }
    // A landing: the same name and origin.
    const t1 = try mkv(a, &.{s}, &.{.{ .script = "\x51", .sats = 1 }}, 161);
    const t2 = try mkv(a, &.{outAt(t1, 0)}, &.{ .{ .script = "\x52", .sats = 0 }, .{ .script = "\x51", .sats = 1 } }, 162);
    try playAll(&k, &.{t1});
    try expectNamed(&k, outAt(t1, 0), "s", s);
    // Moved on: the outpoints it left still answer, the new one too.
    try playAll(&k, &.{t2});
    try expectNamed(&k, s, "s", s);
    try expectNamed(&k, outAt(t1, 0), "s", s);
    try expectNamed(&k, outAt(t2, 1), "s", s);
    // The move rolled back: its landing 404, the others still answer.
    try rollback(&k, t2);
    try expectNoName(&k, try outputPath(a, outAt(t2, 1)));
    try expectNamed(&k, outAt(t1, 0), "s", s);
    // Restored: it answers again.
    try restore(&k, t2);
    try expectNamed(&k, outAt(t2, 1), "s", s);
    // Burned (paid as fee): the outpoint it was last in still answers.
    const burn = try mkv(a, &.{outAt(t2, 1)}, &.{}, 163);
    try testing.expect((try play(&k, burn)).took);
    try expectNone(try ask(&k, "name", "s"));
    try expectNamed(&k, outAt(t2, 1), "s", s);
    try expectNamed(&k, s, "s", s);
    // No name: a funding output, a mine (a mint's output 0 and 1), the genesis output, an output of t2
    // the name never landed on.
    try expectNoName(&k, try outputPath(a, .{ .txid = txidOf(f, "0be75a1c"), .vout = 0 }));
    try expectNoName(&k, try outputPath(a, .{ .txid = s.txid, .vout = 0 }));
    try expectNoName(&k, try outputPath(a, .{ .txid = s.txid, .vout = 1 }));
    try expectNoName(&k, try outputPath(a, .{ .txid = contract.genesis_txid, .vout = 0 }));
    try expectNoName(&k, try outputPath(a, outAt(t2, 0)));
    // Malformed: 63 hex, 65 hex, no dot, no vout, a vout that is no number, one past u32, a trailing
    // slash, not hex, nothing after the prefix, another path.
    const h = hexOf(s.txid);
    for ([_][]const u8{
        try std.fmt.allocPrint(a, "/opns/output/{s}.2", .{h[0..63]}),
        try std.fmt.allocPrint(a, "/opns/output/{s}0.2", .{&h}),
        try std.fmt.allocPrint(a, "/opns/output/{s}2", .{&h}),
        try std.fmt.allocPrint(a, "/opns/output/{s}.", .{&h}),
        try std.fmt.allocPrint(a, "/opns/output/{s}.two", .{&h}),
        try std.fmt.allocPrint(a, "/opns/output/{s}.4294967296", .{&h}),
        try std.fmt.allocPrint(a, "/opns/output/{s}.2/", .{&h}),
        try std.fmt.allocPrint(a, "/opns/output/{s}x.2", .{h[0..63]}),
        "/opns/output/",
        try std.fmt.allocPrint(a, "/opns/name/{s}.2", .{&h}),
    }) |p| try expectNoName(&k, p);
    // Upper-case hex: the same outpoint.
    var upper = h;
    _ = std.ascii.upperString(&upper, &h);
    const got = try getOutput(&k, try std.fmt.allocPrint(a, "/opns/output/{s}.2", .{&upper}));
    try testing.expectEqual(@as(i128, 200), got.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{{\"name\":\"s\",\"origin\":\"{s}.2\"}}", .{&h}), got.body);
}

test "route: the root of an origin's transaction rolled back (the mint): its origin 404, restored: answered again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const shr = originOf(f, "2b17a6c5");
    try expectNamed(&k, shr, "shr", shr);
    try rollback(&k, f.get("2b17a6c5"));
    try expectNoName(&k, try outputPath(a, shr));
    try restore(&k, f.get("2b17a6c5"));
    try expectNamed(&k, shr, "shr", shr);
}

// --- the ordinal landing (src/ordinal.zig) ---

/// Input values by index (null: not readable), as `ordinal.land` asks them.
const Values = struct {
    v: []const ?i64,
    pub fn satoshis(s: Values, i: usize) !?i64 {
        return s.v[i];
    }
};

/// A source that must not be asked (the count reads no input before `vin`).
const NoReads = struct {
    pub fn satoshis(_: NoReads, _: usize) !?i64 {
        return error.TestSourceRead;
    }
};

/// A transaction with `inputs` inputs (distinct made-up sources, empty unlocking scripts) and outputs
/// of the given values (empty locking scripts).
fn valued(a: Allocator, inputs: usize, outputs: []const i64) !Tx {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, &.{ 1, 0, 0, 0, @intCast(inputs) });
    for (0..inputs) |i| {
        try o.appendSlice(a, &@as([32]u8, @splat(@intCast(i + 1))));
        try o.appendSlice(a, &.{ 0, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff });
    }
    try o.append(a, @intCast(outputs.len));
    for (outputs) |v| {
        try o.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(i64, v)));
        try o.append(a, 0);
    }
    try o.appendSlice(a, &.{ 0, 0, 0, 0 });
    return Tx.parse(a, o.items);
}

fn expectLanding(a: Allocator, inputs: []const ?i64, outputs: []const i64, vin: u32, want: ordinal.Landing) !void {
    const t = try valued(a, inputs.len, outputs);
    const got = try ordinal.land(t, vin, Values{ .v = inputs });
    try testing.expectEqualDeep(want, got);
}

const max = std.math.maxInt(i64);

test "land: BRC-159's examples (simple transfer; counts, not indexes; inside a larger output; two tokens)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectLanding(a, &.{ 1, 10000 }, &.{ 1, 4000, 5998 }, 0, .{ .to = 0 });
    try expectLanding(a, &.{ 3000, 1, 5000 }, &.{ 2000, 1000, 1, 4999 }, 1, .{ .to = 2 });
    try expectLanding(a, &.{ 3000, 1, 5000 }, &.{ 2000, 1001, 4999 }, 1, .{ .burned = 1 });
    try expectLanding(a, &.{ 1, 1, 10000 }, &.{ 1, 1, 9998 }, 0, .{ .to = 0 });
    try expectLanding(a, &.{ 1, 1, 10000 }, &.{ 1, 1, 9998 }, 1, .{ .to = 1 });
}

test "land: BRC-150's funding first (lands in the 5,000-sat output) and paid as fee (no output reaches it)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectLanding(a, &.{ 5000, 1 }, &.{ 1, 5000 }, 1, .{ .burned = 1 });
    try expectLanding(a, &.{ 5000, 1 }, &.{ 1, 4999 }, 1, .{ .burned = null });
}

test "land: the SDK's shapes: v2 purchase (output 2, also with a 0-sat filler), batch (3, 4), cancel (0), registration (0), the name onto the payout (burned)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectLanding(a, &.{ 10000, 1, 500 }, &.{ 9000, 1000, 1, 499 }, 1, .{ .to = 2 });
    try expectLanding(a, &.{ 1000, 1, 500 }, &.{ 0, 1000, 1, 499 }, 1, .{ .to = 2 });
    try expectLanding(a, &.{ 10000, 1, 1, 500 }, &.{ 7000, 1000, 2000, 1, 1, 498 }, 1, .{ .to = 3 });
    try expectLanding(a, &.{ 10000, 1, 1, 500 }, &.{ 7000, 1000, 2000, 1, 1, 498 }, 2, .{ .to = 4 });
    try expectLanding(a, &.{ 1, 1000 }, &.{ 1, 990 }, 0, .{ .to = 0 });
    try expectLanding(a, &.{ 1, 500 }, &.{ 1, 490 }, 0, .{ .to = 0 });
    try expectLanding(a, &.{ 1, 5000 }, &.{ 1000, 1, 3998 }, 0, .{ .burned = 0 });
}

test "land: edges: a 0-sat output at the position is passed over; no outputs; a missing value before vin; values after vin and of vin never read; i128 sums; vin out of range" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectLanding(a, &.{ 1, 500 }, &.{ 0, 1, 499 }, 0, .{ .to = 1 });
    try expectLanding(a, &.{1}, &.{}, 0, .{ .burned = null });
    try expectLanding(a, &.{ null, 1 }, &.{ 1, 1 }, 1, .{ .missing = 0 });
    try expectLanding(a, &.{ 1, null }, &.{ 1, 50 }, 0, .{ .to = 0 });
    try expectLanding(a, &.{ 5, null }, &.{ 5, 1 }, 1, .{ .to = 1 });
    try expectLanding(a, &.{ max, max, 1 }, &.{ max, max, 1 }, 2, .{ .to = 2 });
    const t = try valued(a, 1, &.{1});
    try testing.expectError(error.NoSuchInput, ordinal.land(t, 3, Values{ .v = &.{1} }));
}

test "land: every mainnet fixture mint's mine (input 0) lands on output 0, no source read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    const ms = try mints(a, f);
    try testing.expect(ms.len > 0);
    for (ms) |m| try testing.expectEqualDeep(ordinal.Landing{ .to = 0 }, try ordinal.land(m, 0, NoReads{}));
}

// --- the OrdLock v2 recogniser (src/ordlock.zig) ---

fn hexFile(a: Allocator, path: []const u8) ![]const u8 {
    const io = testing.io;
    const text = std.mem.trim(u8, try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited), " \r\n\t");
    const raw = try a.alloc(u8, text.len / 2);
    _ = try std.fmt.hexToBytes(raw, text);
    return raw;
}

fn push(a: Allocator, buf: *std.ArrayList(u8), data: []const u8) !void {
    try bsvz.script.templates.pushdrop.appendMinPush(a, buf, data);
}

/// The v2 template filled: `pay` pushed at slot 436, `seller` at slot 468.
fn listingScript(a: Allocator, seller: []const u8, pay: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, ordlock.template[0..ordlock.pay_output_slot]);
    try push(a, &o, pay);
    try o.appendSlice(a, ordlock.template[ordlock.pay_output_slot + 1 .. ordlock.seller_slot]);
    try push(a, &o, seller);
    try o.appendSlice(a, ordlock.template[ordlock.seller_slot + 1 ..]);
    return o.items;
}

const p2pkh22 = [_]u8{ 0x76, 0xa9, 0x14 } ++ @as([20]u8, @splat(0x22)) ++ [_]u8{ 0x88, 0xac };
/// The vector's payOutput: 1,000 satoshis to P2PKH of twenty 0x22 bytes.
const pay1000 = std.mem.toBytes(std.mem.nativeToLittle(i64, 1000)) ++ [_]u8{p2pkh22.len} ++ p2pkh22;

fn expectVectorListing(l: ordlock.Listing) !void {
    try testing.expectEqualSlices(u8, &@as([20]u8, @splat(0x11)), &l.seller);
    try testing.expectEqual(@as(i64, 1000), l.price);
    try testing.expectEqualSlices(u8, &p2pkh22, l.payout_script);
    try testing.expectEqualSlices(u8, &pay1000, l.pay_output);
}

test "ordlock: the template is ordlock-v2's 472 bytes, its slots OP_0 at 436 and 468" {
    try testing.expectEqual(@as(usize, 472), ordlock.template.len);
    try testing.expectEqual(@as(u8, 0), ordlock.template[ordlock.pay_output_slot]);
    try testing.expectEqual(@as(u8, 0), ordlock.template[ordlock.seller_slot]);
    try testing.expectEqual(@as(usize, 436), ordlock.prefix.len);
}

test "ordlock: the canonical vector (ordlock-v2 v2_listing_vector.hex) reads seller, price 1000 and the payout; the template filled the same way is the vector" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vector = try hexFile(a, "src/fixtures/ordlock/v2_listing_vector.hex");
    try testing.expectEqual(@as(usize, 526), vector.len);
    try expectVectorListing((try ordlock.decode(a, vector)).?);
    try testing.expectEqualSlices(u8, vector, try listingScript(a, &@as([20]u8, @splat(0x11)), &pay1000));
}

test "ordlock: bytes before the template (an inscription envelope) and after it (MAP-style OP_RETURN data) are not looked at" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vector = try hexFile(a, "src/fixtures/ordlock/v2_listing_vector.hex");
    var env: std.ArrayList(u8) = .empty;
    try env.appendSlice(a, &.{ 0x00, 0x63 }); // OP_FALSE OP_IF
    try push(a, &env, "ord");
    try env.append(a, 0x51); // OP_1
    try push(a, &env, "application/op-ns");
    try env.append(a, 0x00); // OP_0
    try push(a, &env, "shr");
    try env.append(a, 0x68); // OP_ENDIF
    try expectVectorListing((try ordlock.decode(a, try std.mem.concat(a, u8, &.{ env.items, vector }))).?);
    const map = [_]u8{ 0x6a, 0x04, 'm', 'a', 'p', '!' };
    try expectVectorListing((try ordlock.decode(a, try std.mem.concat(a, u8, &.{ env.items, vector, &map }))).?);
}

test "ordlock: near-misses are not listings: a v1 listing's shape, the template cut short, a 19- or 21-byte seller, a payout that is no output, a non-push at a slot, a template byte changed, a P2PKH" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vector = try hexFile(a, "src/fixtures/ordlock/v2_listing_vector.hex");
    const seller = @as([20]u8, @splat(0x11));

    // v1: the sCrypt OrdLock prefix, then the seller and payout pushes (zig-templates src/ordlock.zig:23-28).
    var v1: std.ArrayList(u8) = .empty;
    const v1_hex = "2097dfd76851bf465e8f715593b217714858bbe9570ff3bd5e33840a34e20ff0262102ba79df5f8ae7604a9830f03c7933028186aede0675a16f025dc4f8be8eec0382201008ce7480da41702918d1ec8e6849ba32b4d65b1e40dc669c31a1e6306b266c0000";
    var v1_prefix: [v1_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&v1_prefix, v1_hex);
    try v1.appendSlice(a, &v1_prefix);
    try push(a, &v1, &seller);
    try push(a, &v1, &pay1000);
    try testing.expect((try ordlock.decode(a, v1.items)) == null);

    try testing.expect((try ordlock.decode(a, vector[0..500])) == null);
    try testing.expect((try ordlock.decode(a, vector[0 .. vector.len - 1])) == null);
    try testing.expect((try ordlock.decode(a, ordlock.prefix)) == null);

    try testing.expect((try ordlock.decode(a, try listingScript(a, seller[0..19], &pay1000))) == null);
    try testing.expect((try ordlock.decode(a, try listingScript(a, &(seller ++ [_]u8{0x11}), &pay1000))) == null);
    try testing.expect((try ordlock.decode(a, try listingScript(a, &seller, pay1000[0..12]))) == null);
    try testing.expect((try ordlock.decode(a, try listingScript(a, &seller, pay1000[0..7]))) == null);

    var nonpush = try a.dupe(u8, vector);
    nonpush[ordlock.pay_output_slot] = 0x76; // OP_DUP where the payout push stands
    try testing.expect((try ordlock.decode(a, nonpush)) == null);

    var changed = try a.dupe(u8, vector);
    changed[vector.len - 2] = 0xad; // OP_CHECKSIGVERIFY for the final OP_CHECKSIG
    try testing.expect((try ordlock.decode(a, changed)) == null);

    try testing.expect((try ordlock.decode(a, &p2pkh22)) == null);
}

// --- the published profile (src/bind.zig) ---

const ProtoWallet = bsvz.wallet.proto_wallet.ProtoWallet;
const ec = bsvz.primitives.ec;

/// The name coin a bind is made by spending (txid internal order).
const coin: bind.Outpoint = .{ .txid = @splat(0xab), .vout = 2 };

fn keyOf(byte: u8) !ec.PrivateKey {
    var k: [32]u8 = @splat(0);
    k[31] = byte;
    k[0] = 0x42;
    return ec.PrivateKey.fromBytes(k);
}

fn profileBytes(a: Allocator, entries: []const cbor.Entry) ![]const u8 {
    return cbor.encode(a, .{ .map = entries });
}

/// What a bind is made of: the owner's key, the coin its keyID names, its key/value fields, and
/// what to break.
const Make = struct {
    owner: u8 = 7,
    /// The coin the lock key is derived for, and the one the signature is.
    lock_coin: bind.Outpoint = coin,
    sig_coin: bind.Outpoint = coin,
    fields: []const []const u8,
    /// Sign these bytes instead of the fields.
    sign_other: bool = false,
    /// Another derivation for both the lock and the signature (an earlier layout); null: the bind's.
    layout: ?struct { protocol: bsvz.primitives.key_deriver.Protocol, key_id: []const u8 } = null,
};

/// A bind script as 1sat-sdk `registerOpns` makes it: lock = the owner's child under
/// [1,"opns name"], keyID the coin's outpoint, counterparty anyone, for self; the signature over the
/// fields, the same derivation; PushDrop lock-before.
fn makeBind(a: Allocator, m: Make) ![]const u8 {
    const w_ = ProtoWallet.init(try keyOf(m.owner));
    const protocol = if (m.layout) |l| l.protocol else bind.protocol;
    const lock_key_id = if (m.layout) |l| l.key_id else try bind.keyId(a, m.lock_coin);
    const sig_key_id = if (m.layout) |l| l.key_id else try bind.keyId(a, m.sig_coin);
    const lock_pub = try w_.getPublicKey(a, .{ .protocol = protocol, .key_id = lock_key_id, .counterparty = .{ .type_ = .anyone }, .for_self = true });
    const data = if (m.sign_other) "something else" else try std.mem.concat(a, u8, m.fields);
    const sig = try w_.createSignature(a, .{ .protocol = protocol, .key_id = sig_key_id, .counterparty = .{ .type_ = .anyone }, .data = data });
    const all = try std.mem.concat(a, []const u8, &.{ m.fields, &.{try a.dupe(u8, sig.asSlice())} });
    return bsvz.script.templates.pushdrop.encodeLockBefore(a, &lock_pub.toCompressedSec1(), all);
}

fn identityOf(owner: u8) ![33]u8 {
    return (try (try keyOf(owner)).publicKey()).toCompressedSec1();
}

fn stdFields(a: Allocator, profile: []const u8) ![]const []const u8 {
    const id = try a.dupe(u8, &try identityOf(7));
    return a.dupe([]const u8, &.{ "identity", id, "profile", profile });
}

test "bind: the keyID is <txid display hex>.<vout>; the protocol [1, \"opns name\"]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: [32]u8 = undefined;
    for (&t, 0..) |*b, i| b.* = @intCast(i);
    const k = try bind.keyId(a, .{ .txid = t, .vout = 5 });
    try testing.expectEqualStrings("1f1e1d1c1b1a191817161514131211100f0e0d0c0b0a09080706050403020100.5", k);
    try testing.expectEqual(@as(u8, 1), bind.protocol.security_level);
    try testing.expectEqualStrings("opns name", bind.protocol.name);
}

test "bind: the earlier key/value layout, [0, \"onesat\"] with keyID opns:<txid>_<vout>, well made in that layout, is no bind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prof = try profileBytes(a, &.{.{ .key = "domain", .value = cbor.string("example.com") }});
    var display = coin.txid;
    std.mem.reverse(u8, &display);
    const old_id = try std.fmt.allocPrint(a, "opns:{s}_{d}", .{ &std.fmt.bytesToHex(display, .lower), coin.vout });
    const old = try makeBind(a, .{ .fields = try stdFields(a, prof), .layout = .{ .protocol = .{ .security_level = 0, .name = "onesat" }, .key_id = old_id } });
    try testing.expect((try bind.read(a, old, coin)) == null);
    // The same fields under the bind's own derivation: a bind.
    try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = try stdFields(a, prof) }), coin)) != null);
}

test "bind: a valid bind reads its identity and profile; without a profile; an unknown pair skipped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const avatar = @as([36]u8, @splat(0x5a));
    const prof = try profileBytes(a, &.{
        .{ .key = "domain", .value = cbor.string("example.com") },
        .{ .key = "name", .value = cbor.string("Shr") },
        .{ .key = "avatar", .value = .{ .bytes = &avatar } },
        .{ .key = "other", .value = cbor.int(1) },
    });
    const b = (try bind.read(a, try makeBind(a, .{ .fields = try stdFields(a, prof) }), coin)).?;
    try testing.expectEqualSlices(u8, &try identityOf(7), &b.identity);
    try testing.expectEqualStrings("example.com", b.profile.?.domain);
    try testing.expectEqualStrings("Shr", b.profile.?.name.?);
    try testing.expectEqualSlices(u8, &avatar, &b.profile.?.avatar.?);

    const id = try a.dupe(u8, &try identityOf(7));
    const only = (try bind.read(a, try makeBind(a, .{ .fields = &.{ "identity", id } }), coin)).?;
    try testing.expect(only.profile == null);

    const extra = (try bind.read(a, try makeBind(a, .{ .fields = &.{ "note", "hello", "identity", id, "profile", prof } }), coin)).?;
    try testing.expectEqualStrings("example.com", extra.profile.?.domain);
}

test "bind: no bind when the lock key is not the identity's child for this coin, or is read for another coin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prof = try profileBytes(a, &.{.{ .key = "domain", .value = cbor.string("example.com") }});
    const fields = try stdFields(a, prof);
    // The lock derived for another coin.
    try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = fields, .lock_coin = .{ .txid = coin.txid, .vout = 3 } }), coin)) == null);
    // Made by another key than the identity named.
    try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = fields, .owner = 9 }), coin)) == null);
    // A valid bind read as made by spending another coin.
    try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = fields }), .{ .txid = coin.txid, .vout = 0 })) == null);
}

test "bind: no bind for a bad signature, a dangling key, a second identity, an identity that is no key, fewer than three fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prof = try profileBytes(a, &.{.{ .key = "domain", .value = cbor.string("example.com") }});
    const id = try a.dupe(u8, &try identityOf(7));
    try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = try stdFields(a, prof), .sign_other = true }), coin)) == null);
    try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = &.{ "identity", id, "profile" } }), coin)) == null);
    try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = &.{ "identity", id, "identity", id } }), coin)) == null);
    var not_key = try a.dupe(u8, id);
    not_key[0] = 0x04;
    try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = &.{ "identity", not_key } }), coin)) == null);
    try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = &.{"identity"} }), coin)) == null);
    try testing.expect((try bind.read(a, &p2pkh22, coin)) == null);
}

test "bind: no bind for a malformed profile: not dag-cbor, not a map, no domain, an empty domain, a name that is no text, an avatar not 36 bytes, two profiles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = [_][]const u8{
        "not cbor",
        try cbor.encode(a, .{ .array = &.{cbor.string("example.com")} }),
        try profileBytes(a, &.{.{ .key = "name", .value = cbor.string("Shr") }}),
        try profileBytes(a, &.{.{ .key = "domain", .value = cbor.string("") }}),
        try profileBytes(a, &.{ .{ .key = "domain", .value = cbor.string("example.com") }, .{ .key = "name", .value = cbor.int(1) } }),
        try profileBytes(a, &.{ .{ .key = "domain", .value = cbor.string("example.com") }, .{ .key = "avatar", .value = .{ .bytes = "short" } } }),
    };
    for (bad) |p| try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = try stdFields(a, p) }), coin)) == null);
    const good = try profileBytes(a, &.{.{ .key = "domain", .value = cbor.string("example.com") }});
    const id = try a.dupe(u8, &try identityOf(7));
    try testing.expect((try bind.read(a, try makeBind(a, .{ .fields = &.{ "identity", id, "profile", good, "profile", good } }), coin)) == null);
}

test "bind: an inscription after the drops is read and checked like a plain bind (bsvz's PushDrop decoder stops at the first drop, as ts-sdk and go-sdk); a bad signature under it is still no bind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prof = try profileBytes(a, &.{.{ .key = "domain", .value = cbor.string("example.com") }});
    const plain = try makeBind(a, .{ .fields = try stdFields(a, prof) });
    try testing.expect((try bind.read(a, plain, coin)) != null);
    var env: std.ArrayList(u8) = .empty;
    try env.appendSlice(a, &.{ 0x00, 0x63 });
    try push(a, &env, "ord");
    try env.append(a, 0x51);
    try push(a, &env, "text/plain");
    try env.append(a, 0x00);
    try push(a, &env, "hi");
    try env.append(a, 0x68);
    const inscribed = try std.mem.concat(a, u8, &.{ plain, env.items });
    const b = (try bind.read(a, inscribed, coin)).?;
    try testing.expectEqualSlices(u8, &try identityOf(7), &b.identity);
    try testing.expectEqualStrings("example.com", b.profile.?.domain);
    // Checked all the same: a bad signature, or read for another coin, is no bind.
    const bad = try makeBind(a, .{ .fields = try stdFields(a, prof), .sign_other = true });
    try testing.expect((try bind.read(a, try std.mem.concat(a, u8, &.{ bad, env.items }), coin)) == null);
    try testing.expect((try bind.read(a, inscribed, .{ .txid = coin.txid, .vout = 0 })) == null);
}

// --- the published profile (src/profile.zig, the call `opns.profile.published`) ---

fn askPublished(k: *Kernel, o: Out) !Value {
    var arg = cbor.MapBuilder.init(k.a);
    try arg.put("outpoint", cbor.string(try std.fmt.allocPrint(k.a, "{s}.{d}", .{ &hexOf(o.txid), o.vout })));
    return opns_profile.publishedAnswer(k, arg.value());
}

/// The bind of `owner` for the domain x.test, made by spending `o`.
fn bindFor(a: Allocator, owner: u8, o: Out) ![]const u8 {
    const p = try profileBytes(a, &.{ .{ .key = "domain", .value = cbor.string("x.test") }, .{ .key = "name", .value = cbor.string("Dee") } });
    const id = try a.dupe(u8, &try identityOf(owner));
    const at: bind.Outpoint = .{ .txid = o.txid, .vout = o.vout };
    return makeBind(a, .{ .owner = owner, .lock_coin = at, .sig_coin = at, .fields = try a.dupe([]const u8, &.{ "identity", id, "profile", p }) });
}

fn expectProfile(k: *Kernel, o: Out, name: []const u8, owner: ?u8) !void {
    const got = try askPublished(k, o);
    try testing.expectEqualStrings(name, Value.str(got.get("name")).?);
    const p = got.get("profile").?;
    const w_ = owner orelse return testing.expect(p == .null);
    try testing.expectEqualSlices(u8, &try identityOf(w_), Value.bytesOf(p.get("identity")).?);
    try testing.expectEqualStrings("x.test", Value.str(p.get("domain")).?);
    try testing.expectEqualStrings("Dee", Value.str(p.get("name")).?);
    try testing.expect(p.get("avatar") == null);
}

test "published: a profile checked against the coin it was made from; the mint's output, a plain transfer and a profile made for another coin: null; an output spent since still answers; rolled back, a mine, an unknown outpoint: no name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const s = originOf(f, "935e2a47");
    try expectProfile(&k, s, "s", null);
    const t1 = try mkv(a, &.{s}, &.{.{ .script = try bindFor(a, 7, s) }}, 1);
    _ = try play(&k, t1);
    try expectProfile(&k, outAt(t1, 0), "s", 7);
    // A plain transfer, then a profile whose key ID names another coin than the one spent.
    const t2 = try mkv(a, &.{outAt(t1, 0)}, &.{.{ .script = "\x51" }}, 2);
    _ = try play(&k, t2);
    try expectProfile(&k, outAt(t2, 0), "s", null);
    try expectProfile(&k, outAt(t1, 0), "s", 7);
    const t3 = try mkv(a, &.{outAt(t2, 0)}, &.{.{ .script = try bindFor(a, 7, s) }}, 3);
    _ = try play(&k, t3);
    try expectProfile(&k, outAt(t3, 0), "s", null);
    try rollback(&k, t3);
    try testing.expect(try askPublished(&k, outAt(t3, 0)) == .null);
    for ([_]Out{ .{ .txid = s.txid, .vout = 0 }, .{ .txid = @splat(9), .vout = 0 } }) |o| try testing.expect(try askPublished(&k, o) == .null);
    try testing.expectError(error.BadArgs, opns_profile.publishedAnswer(&k, .{ .map = &.{} }));
}

test "published: two names spent in one transaction: each output's profile is checked against the coin of its own name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try playAll(&k, try treeRaws(a, f));
    const s = originOf(f, "935e2a47");
    const j = originOf(f, "2b00ff12");
    const t1 = try mkv(a, &.{ s, j }, &.{ .{ .script = try bindFor(a, 7, s) }, .{ .script = try bindFor(a, 8, j) } }, 1);
    const p = try play(&k, t1);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, p.removed);
    try expectProfile(&k, outAt(t1, 0), "s", 7);
    try expectProfile(&k, outAt(t1, 1), "j", 8);
}

// --- the marketplace fee (src/market.zig) ---

/// The vector's instance: its private key the byte 0x11, 32 times.
const fee_instance = "034f355bdcb7cc0af728ef3cceb9615d90684bb5b2ca5f859ab0f0b704075871aa";

fn unhex(comptime hex: []const u8) [hex.len / 2]u8 {
    var o: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&o, hex) catch unreachable;
    return o;
}

/// The kernel's `kernel/identity` {key}, landed as its first step states it.
fn stateIdentity(k: *Kernel) !void {
    var m = cbor.MapBuilder.init(k.a);
    try m.put("event", cbor.string("kernel/identity"));
    try m.put("key", .{ .bytes = try k.a.dupe(u8, &unhex(fee_instance)) });
    _ = try k.state(m.value());
}

/// The locking script of a fee for the listing `o`.
fn feeTo(a: Allocator, o: Out) ![]const u8 {
    return a.dupe(u8, &try opns_market.feeScript(a, unhex(fee_instance), .{ .txid = o.txid, .vout = o.vout }));
}

/// `opns/market/fee/<at>` was stated once, exactly {satoshis, listing: "<listing>"}.
fn expectFee(k: *Kernel, at: Out, sats: i64, listing: Out) !void {
    const name = try std.fmt.allocPrint(k.a, "opns/market/fee/{s}.{d}", .{ &hexOf(at.txid), at.vout });
    try testing.expectEqual(@as(usize, 1), k.versions(name));
    const r = k.latest(name).?.record;
    try testing.expectEqual(@as(usize, 2), r.map.len);
    try testing.expectEqual(@as(?i128, sats), Value.intOf(r.get("satoshis")));
    try testing.expectEqualStrings(try std.fmt.allocPrint(k.a, "{s}.{d}", .{ &hexOf(listing.txid), listing.vout }), Value.str(r.get("listing")).?);
}

/// The name at `from` listed by an OrdLock v2 output; the listing's outpoint.
fn listAt(k: *Kernel, from: Out, salt: u32) !Out {
    const raw = try mkv(k.a, &.{from}, &.{.{ .script = try hexFile(k.a, "src/fixtures/ordlock/v2_listing_vector.hex"), .sats = 1 }}, salt);
    try testing.expectEqualSlices(u32, &.{0}, (try play(k, raw)).outputs);
    return outAt(raw, 0);
}

test "market: the fee key: the vector the page and go-sdk check too; the owner's side derives the same key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listing: Out = .{ .txid = try hdr.fromHex("935e2a477bda8709874c548fda2d504d490891ccfa5f8443705a8b6a3f403fda"), .vout = 2 };
    const key = try opns_market.feeKey(a, unhex(fee_instance), .{ .txid = listing.txid, .vout = listing.vout });
    try testing.expectEqualSlices(u8, &unhex("023a812f2403a6d5a0b4be45ccb63282b081aae7d58b143434a7a86d6f1a63061d"), &key.toCompressedSec1());
    try testing.expectEqualSlices(u8, &unhex("76a914d5173d367daa04390e51962e787df17e05ce7f6288ac"), try feeTo(a, listing));
    const instance = ProtoWallet.init(try ec.PrivateKey.fromBytes(@splat(0x11)));
    const own = try instance.getPublicKey(a, .{ .protocol = opns_market.protocol, .key_id = "935e2a477bda8709874c548fda2d504d490891ccfa5f8443705a8b6a3f403fda.2", .counterparty = .{ .type_ = .anyone }, .for_self = true });
    try testing.expectEqualSlices(u8, &key.toCompressedSec1(), &own.toCompressedSec1());
}

test "market: a listing bought: its fee output stated once with the satoshis and the listing; without a fee, or with one paid to another listing's key: nothing; no identity stated: nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    // paid: 0 the listing's own key, 1 no fee, 2 another listing's key, 3 its own with no kernel/identity.
    for (0..4) |paid| {
        var k: Kernel = .{ .a = a };
        if (paid != 3) try stateIdentity(&k);
        try playAll(&k, try treeRaws(a, f));
        const s = try listAt(&k, originOf(f, "935e2a47"), 201);
        const j = try listAt(&k, originOf(f, "2b00ff12"), 202);
        const front = try funding(a, &.{ 1000, 500 }, 203);
        const fee: []const u8 = switch (paid) {
            1 => "\x51",
            2 => try feeTo(a, j),
            else => try feeTo(a, s),
        };
        const bought = try mkv(a, &.{ outAt(front, 0), s, outAt(front, 1) }, &.{
            .{ .script = "\x51", .sats = 0 }, .{ .script = "\x51", .sats = 1000 }, .{ .script = "\x53", .sats = 1 },
            .{ .script = fee, .sats = 50 },   .{ .script = "\x51", .sats = 449 },
        }, 204);
        try testing.expectEqualSlices(u32, &.{2}, (try playWith(&k, bought, &.{front})).outputs);
        try expectOne(try ask(&k, "name", "s"), outAt(bought, 2).txid, 2, null);
        try testing.expectEqual(@as(usize, if (paid == 0) 1 else 0), k.under("opns/market/"));
        if (paid == 0) try expectFee(&k, outAt(bought, 3), 50, s);
    }
}

test "market: two names bought in one transaction with two fees: two facts, each naming its own listing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try stateIdentity(&k);
    try playAll(&k, try treeRaws(a, f));
    const s = try listAt(&k, originOf(f, "935e2a47"), 211);
    const j = try listAt(&k, originOf(f, "2b00ff12"), 212);
    const fund = try funding(a, &.{ 10000, 500 }, 213);
    const batch = try mkv(a, &.{ outAt(fund, 0), s, j, outAt(fund, 1) }, &.{
        .{ .script = "\x51", .sats = 7000 },        .{ .script = "\x51", .sats = 1000 }, .{ .script = "\x51", .sats = 2000 },
        .{ .script = "\x51", .sats = 1 },           .{ .script = "\x51", .sats = 1 },    .{ .script = try feeTo(a, j), .sats = 100 },
        .{ .script = try feeTo(a, s), .sats = 50 },
    }, 214);
    try testing.expectEqualSlices(u32, &.{ 3, 4 }, (try playWith(&k, batch, &.{fund})).outputs);
    try testing.expectEqual(@as(usize, 2), k.under("opns/market/"));
    try expectFee(&k, outAt(batch, 5), 100, j);
    try expectFee(&k, outAt(batch, 6), 50, s);
}

test "market: a cancel states nothing; a purchase rolled back and restored states the same fee under the same name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    var k: Kernel = .{ .a = a };
    try stateIdentity(&k);
    try playAll(&k, try treeRaws(a, f));
    const s = try listAt(&k, originOf(f, "935e2a47"), 221);
    const j = try listAt(&k, originOf(f, "2b00ff12"), 222);
    _ = try play(&k, try mkv(a, &.{s}, &.{.{ .script = "\x51", .sats = 1 }}, 223));
    try testing.expectEqual(@as(usize, 0), k.under("opns/market/"));
    const bought = try mkv(a, &.{j}, &.{ .{ .script = "\x53", .sats = 1 }, .{ .script = try feeTo(a, j), .sats = 50 } }, 224);
    _ = try play(&k, bought);
    try expectFee(&k, outAt(bought, 1), 50, j);
    const name = try std.fmt.allocPrint(a, "opns/market/fee/{s}.1", .{&hexOf(outAt(bought, 1).txid)});
    const before = k.latest(name).?;
    try rollback(&k, bought);
    try testing.expectEqual(@as(usize, 1), k.under("opns/market/"));
    try restore(&k, bought);
    try testing.expectEqual(@as(usize, 2), k.under("opns/market/"));
    try testing.expectEqual(@as(usize, 2), k.versions(name));
    try testing.expectEqualSlices(u8, before.id, k.latest(name).?.id);
}

/// An answer of the rate's two handlers: its status and body, application/json.
fn expectAnswer(ans: Value, status: i128, body: ?[]const u8) !void {
    try testing.expectEqual(@as(?i128, status), Value.intOf(ans.get("status")));
    try testing.expectEqualStrings("application/json", Value.str(ans.get("type")).?);
    if (body) |b| try testing.expectEqualStrings(b, Value.bytesOf(ans.get("body")).?);
}

test "market: the rate: never set reads 0; 500; 0 again; there is no upper bound; a body with no whole number, zero or above: 400, nothing stated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var k: Kernel = .{ .a = arena.allocator() };
    try expectAnswer(try opns_market.market(&k), 200, "{\"rate\":0}");
    for ([_][2][]const u8{
        .{ "{\"rate\":500}", "{\"rate\":500}" },
        .{ "{\"rate\":0}", "{\"rate\":0}" },
        .{ "{ \"rate\": 1000000 }", "{\"rate\":1000000}" },
    }, 1..) |x, n| {
        try expectAnswer(try opns_market.setRate(&k, x[0]), 200, x[1]);
        try expectAnswer(try opns_market.market(&k), 200, x[1]);
        try testing.expectEqual(n, k.versions("opns/market/rate"));
        try testing.expectEqual(@as(usize, 1), k.latest("opns/market/rate").?.record.map.len);
    }
    for ([_][]const u8{ "", "x", "500", "null", "[500]", "{}", "{\"rate\":null}", "{\"rate\":\"500\"}", "{\"rate\":-1}", "{\"rate\":2.5}", "\xa0" }) |body| {
        try expectAnswer(try opns_market.setRate(&k, body), 400, null);
    }
    try testing.expectEqual(@as(usize, 3), k.rows.items.len);
}
