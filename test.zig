//! skein-opns's native tests (`zig build test`; the working directory is the repo root, where the
//! fixtures are read from: src/fixtures/opns/<txid>.hex).
const std = @import("std");
const testing = std.testing;
const ov_files = @import("ov_files");
const w = @import("chain");
const topic = @import("topic");
const ins = @import("inscription");
const contract = @import("src/contract.zig");
const opns_topic = @import("src/opns_topic.zig");

const bsvz = w.bsvz;
const Value = w.cbor.Value;
const Tx = bsvz.transaction.Transaction;

// --- P0: the engine copy ---

test "bin/overlay.wasm is skein-overlay's committed engine program (the copy is not stale)" {
    const ours = @embedFile("bin/overlay.wasm");
    if (!std.mem.eql(u8, ours, ov_files.overlay_wasm)) {
        var h1: [32]u8 = undefined;
        var h2: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(ours, &h1, .{});
        std.crypto.hash.sha2.Sha256.hash(ov_files.overlay_wasm, &h2, .{});
        std.debug.print("bin/overlay.wasm ({d} B, sha256 {x}) differs from skein-overlay's bin/overlay.wasm ({d} B, sha256 {x}): copy it again (cp <skein-overlay>/bin/overlay.wasm bin/) and commit it\n", .{ ours.len, h1, ov_files.overlay_wasm.len, h2 });
        return error.StaleEngineCopy;
    }
}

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
        // Output 2 is the name, not a node.
        try testing.expect(contract.decode(out(t, 2)) == null);
        try testing.expectEqualStrings(n1.domain, contract.name(out(t, 2)).?);
    }
    for (lineage ++ others) |x| {
        const t = try f.tx(a, x[0]);
        try testing.expectEqualStrings(x[1], contract.decode(out(t, 1)).?.domain);
    }
    // 935e2a47: the root restated (domain "") and `s`; 29ad92e0: `s` restated and `sh`.
    try testing.expectEqualStrings("", contract.decode(out(try f.tx(a, "935e2a47"), 0)).?.domain);
    try testing.expectEqualStrings("s", contract.decode(out(try f.tx(a, "29ad92e0"), 0)).?.domain);
}

test "contract: P2PKH outputs and a changed id do not decode; isNode" {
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
    // isNode: the genesis output is the root (""), a mint's nodes their domains, the name none.
    const g = try f.tx(a, "58b7558e");
    try testing.expectEqualStrings("", contract.isNode(contract.genesis_txid, 0, out(g, 0)).?);
    const mt = txidOf(f, "935e2a47");
    try testing.expectEqualStrings("", contract.isNode(mt, 0, out(m, 0)).?);
    try testing.expectEqualStrings("s", contract.isNode(mt, 1, out(m, 1)).?);
    try testing.expect(contract.isNode(mt, 2, out(m, 2)) == null);
    // The genesis output's bytes at another outpoint are no node (its id is empty).
    try testing.expect(contract.isNode(mt, 0, out(g, 0)) == null);
}

test "contract: a name output is an ord envelope of application/op-ns with the marker and the tree's id after it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    for (try mints(a, f)) |t| {
        const e = ins.envelope(out(t, 2)).?;
        try testing.expectEqualStrings(contract.name_type, e.content_type.?);
        // The trailer: OP_RETURN <push33 marker> <push36 id> (report 01 §1.2).
        var pos: usize = 0;
        try testing.expectEqual(@as(u8, 0x6a), ins.readOp(e.suffix, &pos).?.op);
        try testing.expectEqualStrings("1opNSUJVbBc2Vf8LFNSoywGGK4jMcGVrC", ins.readOp(e.suffix, &pos).?.data);
        try testing.expectEqualSlices(u8, &contract.genesisId(), ins.readOp(e.suffix, &pos).?.data);
        // Nodes and P2PKH outputs carry no name.
        try testing.expect(contract.name(out(t, 0)) == null);
        try testing.expect(contract.name(out(t, 1)) == null);
    }
    // Another content type: no name.
    const n = try f.tx(a, "2b17a6c5");
    const changed = try a.dupe(u8, out(n, 2));
    const at = std.mem.indexOf(u8, changed, contract.name_type).?;
    changed[at] = 'b';
    try testing.expect(contract.name(changed) == null);
    try testing.expectEqualStrings("shr", contract.name(out(n, 2)).?);
}

// --- P3: the topic manager, through the topic contract's `judge` over a store ---

fn callArgs(a: std.mem.Allocator, tx_cid: []const u8, previous: []const u32) !Value {
    const pc = try a.alloc(Value, previous.len);
    for (previous, pc) |p, *v| v.* = .{ .uint = p };
    return .{ .map = try a.dupe(w.cbor.Entry, &.{
        .{ .key = "kind", .value = .{ .text = "topic-call" } },
        .{ .key = "topic", .value = .{ .text = "tm_opns" } },
        .{ .key = "tx", .value = .{ .cid = tx_cid } },
        .{ .key = "previousCoins", .value = .{ .array = pc } },
    }) };
}

fn uintsOf(a: std.mem.Allocator, v: Value) ![]u32 {
    const o = try a.alloc(u32, v.array.len);
    for (v.array, o) |x, *y| y.* = @intCast(x.uint);
    return o;
}

const Judged = struct { admit: []const u32, retain: []const u32 };

fn judge(a: std.mem.Allocator, s: w.store.Store, raw: []const u8, previous: []const u32) !Judged {
    const cid = try s.putBitcoin(a, .tx, raw);
    const rec = try topic.judge(a, s, opns_topic.identify, try callArgs(a, cid, previous));
    try testing.expectEqualStrings("admittance", rec.getText("kind").?);
    return .{ .admit = try uintsOf(a, rec.get("outputsToAdmit").?), .retain = try uintsOf(a, rec.get("coinsToRetain").?) };
}

fn put(a: std.mem.Allocator, s: w.store.Store, f: Fixtures, ps: []const []const u8) !void {
    for (ps) |p| _ = try s.putBitcoin(a, .tx, f.get(p));
}

test "topic: the genesis, a mint of the root, a mint of a node" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = w.store.MemStore.init(testing.allocator);
    defer ms.deinit();
    const s = ms.store();
    const f = try Fixtures.load(a);

    const g = try judge(a, s, f.get("58b7558e"), &.{});
    try testing.expectEqualSlices(u32, &.{0}, g.admit);
    try testing.expectEqualSlices(u32, &.{}, g.retain);
    // 935e2a47 spends the genesis output (which decodes as no node: the genesis txid rule).
    try put(a, s, f, &.{"0be75a1c"});
    const m1 = try judge(a, s, f.get("935e2a47"), &.{0});
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, m1.admit);
    try testing.expectEqualSlices(u32, &.{0}, m1.retain);
    // 29ad92e0 spends node `s` (935e2a47:1).
    const m2 = try judge(a, s, f.get("29ad92e0"), &.{0});
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, m2.admit);
    try testing.expectEqualSlices(u32, &.{0}, m2.retain);
}

test "topic: no previous coins — input 0's source unreadable is MissingParents naming it alone; readable is a decline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixtures.load(a);
    {
        var ms = w.store.MemStore.init(testing.allocator);
        defer ms.deinit();
        const s = ms.store();
        // 2b17a6c5's funding (input 1, 0d5b5b63) is readable, its node parent 29ad92e0 is not.
        try put(a, s, f, &.{"0d5b5b63"});
        try testing.expectError(error.MissingParents, judge(a, s, f.get("2b17a6c5"), &.{}));
        try testing.expectEqual(@as(usize, 1), topic.lastNeeds().len);
        try testing.expectEqualSlices(u8, &txidOf(f, "29ad92e0"), &topic.lastNeeds()[0]);
        // A funding transaction whose input 0 source is absent: the same rule.
        const fund = try f.tx(a, "0be75a1c");
        try testing.expectError(error.MissingParents, judge(a, s, f.get("0be75a1c"), &.{}));
        try testing.expectEqualSlices(u8, &fund.inputs[0].previous_outpoint.txid.bytes, &topic.lastNeeds()[0]);
    }
    {
        var ms = w.store.MemStore.init(testing.allocator);
        defer ms.deinit();
        const s = ms.store();
        // With 29ad92e0 readable but nothing of it admitted (no previous coins): declined.
        try put(a, s, f, &.{"29ad92e0"});
        const d = try judge(a, s, f.get("2b17a6c5"), &.{});
        try testing.expectEqual(@as(usize, 0), d.admit.len);
        try testing.expectEqual(@as(usize, 0), d.retain.len);
        // 25fc04e4 (a funding) spends the genesis's change output 58b7558e:3, readable: declined.
        try put(a, s, f, &.{"58b7558e"});
        const fd = try judge(a, s, f.get("25fc04e4"), &.{});
        try testing.expectEqual(@as(usize, 0), fd.admit.len);
    }
}

/// A one-input, one-output transaction spending `src:vout` (no signature: identify reads no script of the spender).
fn spendOf(a: std.mem.Allocator, src: [32]u8, vout: u32) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, &.{ 1, 0, 0, 0, 1 });
    try b.appendSlice(a, &src);
    var v: [4]u8 = undefined;
    std.mem.writeInt(u32, &v, vout, .little);
    try b.appendSlice(a, &v);
    try b.appendSlice(a, &.{ 0, 0xff, 0xff, 0xff, 0xff, 1, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0x51, 0, 0, 0, 0 });
    return b.items;
}

test "topic: a previous coin that is no node (the name output spent) is consumed, nothing admitted, nothing retained" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = w.store.MemStore.init(testing.allocator);
    defer ms.deinit();
    const s = ms.store();
    const f = try Fixtures.load(a);
    try put(a, s, f, &.{"935e2a47"});
    const transfer = try spendOf(a, txidOf(f, "935e2a47"), 2);
    const j = try judge(a, s, transfer, &.{0});
    try testing.expectEqual(@as(usize, 0), j.admit.len);
    try testing.expectEqual(@as(usize, 0), j.retain.len);
    // The same spend of node `s` (935e2a47:1) is taken as a mint would be.
    const k = try judge(a, s, try spendOf(a, txidOf(f, "935e2a47"), 1), &.{0});
    try testing.expectEqualSlices(u32, &.{0}, k.retain);
}

test "topic: metadata and documentation through the topic contract's describe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const arg: Value = .{ .map = try a.dupe(w.cbor.Entry, &.{
        .{ .key = "kind", .value = .{ .text = "topic-describe" } },
        .{ .key = "topic", .value = .{ .text = "tm_opns" } },
    }) };
    const m = try topic.describe(a, opns_topic, "metadata", arg);
    try testing.expectEqualStrings("OpNS", m.getText("name").?);
    const d = try topic.describe(a, opns_topic, "documentation", arg);
    try testing.expect(std.mem.indexOf(u8, d.getText("documentation").?, contract.genesis_txid_hex) != null);
}

// --- P4: the lookup service, its hooks driven as the engine drives them ---

const ls = @import("src/opns_lookup.zig");
const lookup = @import("lookup");

/// The kernel's event index a lookup reads, over one log: `{name, latest?}` (exact names only: the
/// lookup reads no prefix).
const Ls = struct {
    a: std.mem.Allocator,
    s: w.store.Store,
    state: ?[]const u8 = null,
    log: std.ArrayList(struct { name: []const u8, record: Value }) = .empty,

    fn events(ctx: *anyopaque, a: std.mem.Allocator, q: Value) anyerror!Value {
        const self: *Ls = @ptrCast(@alignCast(ctx));
        const n = q.getText("name") orelse return error.BadQuery;
        var rows: std.ArrayList(Value) = .empty;
        for (self.log.items) |e| if (std.mem.eql(u8, e.name, n)) try rows.append(a, .{ .map = try a.dupe(w.cbor.Entry, &.{
            .{ .key = "name", .value = .{ .text = e.name } },
            .{ .key = "record", .value = e.record },
        }) });
        if ((q.getBool("latest") orelse false) and rows.items.len > 1) return .{ .array = rows.items[rows.items.len - 1 ..] };
        return .{ .array = rows.items };
    }
    fn emit(_: *anyopaque, _: std.mem.Allocator, _: Value) anyerror!void {
        return error.NoEmitExpected; // ls_opns raises no events
    }
    fn kernel(self: *Ls) lookup.Kernel {
        return .{ .ctx = self, .emitFn = emit, .eventsFn = events };
    }

    fn svc(self: *Ls) !*lookup.Service {
        const x = try self.a.create(lookup.Service);
        x.* = try lookup.Service.loadIndex(self.a, self.s, ls.service_name, ls.index_name, ls.spec.maps, self.state);
        x.kernel = self.kernel();
        x.app = "opns";
        return x;
    }

    fn hook(self: *Ls, func: []const u8, rest: []const w.cbor.Entry) !void {
        const head = [_]w.cbor.Entry{
            .{ .key = "kind", .value = .{ .text = "lookup-hook" } },
            .{ .key = "app", .value = .{ .text = "opns" } },
            .{ .key = "service", .value = .{ .text = ls.service_name } },
            .{ .key = "program", .value = .{ .text = "opns-lookup" } },
            .{ .key = "topic", .value = .{ .text = "tm_opns" } },
        };
        const arg: Value = .{ .map = try std.mem.concat(self.a, w.cbor.Entry, &.{ &head, rest }) };
        const h = try lookup.handleWith(self.a, ls.spec, self.s, .regtest, self.state, null, func, arg, self.kernel());
        if (h.state) |sc| self.state = sc;
    }

    fn outputFact(self: *Ls, txid: [32]u8, vout: u32, st: []const u8) !void {
        const n = try std.fmt.allocPrint(self.a, "opns/topic/output/{s}.{d}", .{ &w.header.toHex(txid), vout });
        try self.log.append(self.a, .{ .name = n, .record = .{ .map = try self.a.dupe(w.cbor.Entry, &.{.{ .key = "state", .value = .{ .text = st } }}) } });
    }

    /// One admission as the engine makes it (skein-overlay calls.zig:181-202): `admitted`, then `spent`
    /// for each consumed coin (here input 0 when `spends`), then its output facts.
    fn item(self: *Ls, raw: []const u8, outs: []const u32, spends: bool) !void {
        const cid = try self.s.putBitcoin(self.a, .tx, raw);
        const vs = try self.a.alloc(Value, outs.len);
        for (outs, vs) |o, *v| v.* = .{ .uint = o };
        try self.hook("admitted", &.{
            .{ .key = "tx", .value = .{ .cid = cid } },
            .{ .key = "outputsToAdmit", .value = .{ .array = vs } },
            .{ .key = "coinsRetained", .value = .{ .array = if (spends) try self.a.dupe(Value, &.{.{ .uint = 0 }}) else &.{} } },
        });
        const txid = w.beef.txidOf(raw);
        if (spends) {
            const t = try Tx.parse(self.a, raw);
            const po = t.inputs[0].previous_outpoint;
            try self.hook("spent", &.{
                .{ .key = "outpoint", .value = .{ .map = try self.a.dupe(w.cbor.Entry, &.{
                    .{ .key = "tx", .value = .{ .cid = try self.a.dupe(u8, &w.store.hashCid(.tx, po.txid.bytes)) } },
                    .{ .key = "vout", .value = .{ .uint = po.index } },
                }) } },
                .{ .key = "spendingTx", .value = .{ .cid = cid } },
            });
            try self.outputFact(po.txid.bytes, po.index, "spent");
        }
        for (outs) |o| try self.outputFact(txid, o, "admitted");
    }

    fn rejected(self: *Ls, raw: []const u8, given: []const u32) !void {
        const cid = try self.s.putBitcoin(self.a, .tx, raw);
        const vs = try self.a.alloc(Value, given.len);
        for (given, vs) |g, *v| v.* = .{ .uint = g };
        try self.hook("rejected", &.{ .{ .key = "tx", .value = .{ .cid = cid } }, .{ .key = "givenBack", .value = .{ .array = vs } } });
    }

    fn frontier(self: *Ls, name: []const u8) !?[]const u8 {
        const f = (try ls.frontier(self.a, try self.svc(), name)) orelse return null;
        return try std.fmt.allocPrint(self.a, "{s}|{s}", .{ try ls.opString(self.a, f.outpoint), f.domain });
    }
    fn origin(self: *Ls, name: []const u8) !?[]const u8 {
        const o = (try ls.origin(self.a, try self.svc(), name)) orelse return null;
        return try ls.opString(self.a, o);
    }
    fn mineOf(self: *Ls, domain: []const u8) !?[]const u8 {
        const v = (try (try self.svc()).map("mine").get(try ls.key(self.a, domain))) orelse return null;
        const o = try w.store.outpointOf(v.bytes);
        return try ls.opString(self.a, .{ .txid = o.txid, .vout = o.vout });
    }

    /// A read row's answer: {status, body}.
    fn read(self: *Ls, comptime route: anytype, row: []const u8, path: []const u8, body: ?[]const u8) !struct { status: u64, body: []const u8 } {
        var es: std.ArrayList(w.cbor.Entry) = .empty;
        try es.appendSlice(self.a, &.{
            .{ .key = "path", .value = .{ .text = path } },
            .{ .key = "row", .value = .{ .map = try self.a.dupe(w.cbor.Entry, &.{ .{ .key = "path", .value = .{ .text = row } }, .{ .key = "handler", .value = .{ .text = "opns.opns-lookup.x" } } }) } },
        });
        if (body) |b| try es.append(self.a, .{ .key = "body", .value = .{ .bytes = b } });
        const ans = try route(self.a, try self.svc(), .{ .map = es.items });
        try testing.expectEqualStrings("application/json", ans.getText("type").?);
        return .{ .status = ans.getUint("status").?, .body = ans.getBytes("body").? };
    }
};

fn dotted(f: Fixtures, p: []const u8, vout: u32) []const u8 {
    return std.fmt.allocPrint(testing.allocator, "{s}.{d}", .{ &w.header.toHex(txidOf(f, p)), vout }) catch @panic("OOM");
}

fn expectOpt(want: ?[]const u8, got: ?[]const u8) !void {
    if (want) |x| try testing.expectEqualStrings(x, got orelse return error.TestExpectedValue) else try testing.expect(got == null);
}

/// The connected lineage admitted in the engine's order (each mint spending its input 0's node).
fn lineageIn(l: *Ls, f: Fixtures) !void {
    try l.item(f.get("58b7558e"), &.{0}, false);
    for ([_][]const u8{ "935e2a47", "2b00ff12", "29ad92e0", "2b17a6c5", "2320c9d7", "613a8a5d" }) |p| try l.item(f.get(p), &.{ 0, 1, 2 }, true);
}

test "lookup: the genesis is the root frontier; a mint takes its name, restates its node, makes the child" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = w.store.MemStore.init(testing.allocator);
    defer ms.deinit();
    const f = try Fixtures.load(a);
    var l: Ls = .{ .a = a, .s = ms.store() };
    const sa = testing.allocator;

    try l.item(f.get("58b7558e"), &.{0}, false);
    const g0 = dotted(f, "58b7558e", 0);
    defer sa.free(g0);
    try expectOpt(try std.fmt.allocPrint(a, "{s}|", .{g0}), try l.frontier("b"));
    try expectOpt(null, try l.frontier("")); // the root itself: taken

    try l.item(f.get("935e2a47"), &.{ 0, 1, 2 }, true);
    const m0 = dotted(f, "935e2a47", 0);
    defer sa.free(m0);
    const m1 = dotted(f, "935e2a47", 1);
    defer sa.free(m1);
    const m2 = dotted(f, "935e2a47", 2);
    defer sa.free(m2);
    try expectOpt(m2, try l.origin("s"));
    try expectOpt(try std.fmt.allocPrint(a, "{s}|", .{m0}), try l.frontier("b"));
    try expectOpt(null, try l.frontier("s"));
    try expectOpt(try std.fmt.allocPrint(a, "{s}|s", .{m1}), try l.frontier("sq"));
}

test "lookup: the connected lineage — the frontier, the names; a spent node is kept when its spender restated it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = w.store.MemStore.init(testing.allocator);
    defer ms.deinit();
    const f = try Fixtures.load(a);
    var l: Ls = .{ .a = a, .s = ms.store() };
    try lineageIn(&l, f);
    const sa = testing.allocator;
    const Want = struct { []const u8, []const u8, u32 };
    for ([_]Want{ .{ "", "2320c9d7", 0 }, .{ "s", "613a8a5d", 0 }, .{ "sh", "2b17a6c5", 0 }, .{ "shr", "2b17a6c5", 1 }, .{ "j", "2b00ff12", 1 }, .{ "a", "2320c9d7", 1 }, .{ "sc", "613a8a5d", 1 } }) |x| {
        const d = dotted(f, x[1], x[2]);
        defer sa.free(d);
        try expectOpt(d, try l.mineOf(x[0]));
    }
    try testing.expectEqual(@as(usize, 7), try (try l.svc()).map("mine").count());
    for (lineage) |x| {
        const d = dotted(f, x[0], 2);
        defer sa.free(d);
        try expectOpt(d, try l.origin(x[1]));
    }
    try testing.expectEqual(@as(usize, 6), try (try l.svc()).map("names").count());
    const shr1 = dotted(f, "2b17a6c5", 1);
    defer sa.free(shr1);
    try expectOpt(try std.fmt.allocPrint(a, "{s}|shr", .{shr1}), try l.frontier("shrx"));
    const root = dotted(f, "2320c9d7", 0);
    defer sa.free(root);
    try expectOpt(try std.fmt.allocPrint(a, "{s}|", .{root}), try l.frontier("b"));
    try expectOpt(null, try l.frontier("sh")); // taken
}

test "lookup: a rejection takes back the name and the nodes, and gives back the node it spent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = w.store.MemStore.init(testing.allocator);
    defer ms.deinit();
    const f = try Fixtures.load(a);
    var l: Ls = .{ .a = a, .s = ms.store() };
    try lineageIn(&l, f);
    try l.rejected(f.get("2b17a6c5"), &.{0});
    try expectOpt(null, try l.origin("shr"));
    try expectOpt(null, try l.mineOf("shr"));
    const sh1 = dotted(f, "29ad92e0", 1);
    defer testing.allocator.free(sh1);
    try expectOpt(sh1, try l.mineOf("sh"));
    // Another transaction's entries are left alone.
    try testing.expect((try l.origin("sh")) != null);
}

test "lookup: the three reads answer as 1sat-stack's OpNS routes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = w.store.MemStore.init(testing.allocator);
    defer ms.deinit();
    const f = try Fixtures.load(a);
    var l: Ls = .{ .a = a, .s = ms.store() };
    try lineageIn(&l, f);
    const s_txid = w.header.toHex(txidOf(f, "935e2a47"));
    const shr_txid = w.header.toHex(txidOf(f, "2b17a6c5"));
    const a_txid = w.header.toHex(txidOf(f, "2320c9d7"));

    var r = try l.read(ls.originRoute, "/opns/origin/", "/opns/origin/s", null);
    try testing.expectEqual(@as(u64, 200), r.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{{\"name\":\"s\",\"outpoint\":\"{s}.2\"}}", .{&s_txid}), r.body);
    r = try l.read(ls.originRoute, "/opns/origin/", "/opns/origin/zzz", null);
    try testing.expectEqual(@as(u64, 404), r.status);
    try testing.expectEqualStrings("{\"error\":\"Name not registered\"}", r.body);
    r = try l.read(ls.originRoute, "/opns/origin/", "/opns/origin/", null);
    try testing.expectEqual(@as(u64, 400), r.status);
    try testing.expectEqualStrings("{\"error\":\"Missing name\"}", r.body);
    r = try l.read(ls.originRoute, "/opns/origin/", "/opns/origin/%73hr", null); // percent-decoded
    try testing.expectEqual(@as(u64, 200), r.status);

    r = try l.read(ls.mineRoute, "/opns/mine/", "/opns/mine/shrx", null);
    try testing.expectEqual(@as(u64, 200), r.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{{\"outpoint\":\"{s}.1\",\"domain\":\"shr\"}}", .{&shr_txid}), r.body);
    r = try l.read(ls.mineRoute, "/opns/mine/", "/opns/mine/b", null);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{{\"outpoint\":\"{s}.0\",\"domain\":\"\"}}", .{&a_txid}), r.body);
    r = try l.read(ls.mineRoute, "/opns/mine/", "/opns/mine/sh", null);
    try testing.expectEqual(@as(u64, 404), r.status);
    try testing.expectEqualStrings("{\"error\":\"No outpoint found\"}", r.body);
    r = try l.read(ls.mineRoute, "/opns/mine/", "/opns/mine/", null);
    try testing.expectEqual(@as(u64, 400), r.status);
    r = try l.read(ls.mineRoute, "/opns/mine/", "/opns/mine/a/b", null);
    try testing.expectEqual(@as(u64, 404), r.status);

    // origins: the admitted ones, keys `<txid>.<vout>` sorted; `_` or `.` accepted; a spent node is still admitted here.
    const body = try std.fmt.allocPrint(a, "[\"{s}_2\",\"{s}.1\",\"{s}_0\",\"{s}.9\"]", .{ &s_txid, &a_txid, &s_txid, &shr_txid });
    r = try l.read(ls.originsRoute, "/opns/origins", "/opns/origins", body);
    try testing.expectEqual(@as(u64, 200), r.status);
    var want: std.ArrayList([]const u8) = .empty;
    try want.appendSlice(a, &.{ try std.fmt.allocPrint(a, "{s}.1", .{&a_txid}), try std.fmt.allocPrint(a, "{s}.0", .{&s_txid}), try std.fmt.allocPrint(a, "{s}.2", .{&s_txid}) });
    std.mem.sort([]const u8, want.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{{\"{s}\":true,\"{s}\":true,\"{s}\":true}}", .{ want.items[0], want.items[1], want.items[2] }), r.body);
    r = try l.read(ls.originsRoute, "/opns/origins", "/opns/origins", try std.fmt.allocPrint(a, "[\"{s}_2\",\"x\"]", .{&s_txid}));
    try testing.expectEqual(@as(u64, 400), r.status);
    try testing.expectEqualStrings("{\"error\":\"Invalid outpoint: x\"}", r.body);
    r = try l.read(ls.originsRoute, "/opns/origins", "/opns/origins", "{}");
    try testing.expectEqualStrings("{\"error\":\"Invalid request body: expected array of outpoint strings\"}", r.body);
    r = try l.read(ls.originsRoute, "/opns/origins", "/opns/origins", "[]");
    try testing.expectEqualStrings("{}", r.body);

    // A rejection reverts its outputs: no longer an origin here.
    try l.rejected(f.get("2b17a6c5"), &.{0});
    try l.outputFact(txidOf(f, "2b17a6c5"), 2, "reverted");
    r = try l.read(ls.originsRoute, "/opns/origins", "/opns/origins", try std.fmt.allocPrint(a, "[\"{s}.2\"]", .{&shr_txid}));
    try testing.expectEqualStrings("{}", r.body);
}

test "lookup: BRC-24 answers — origin and mine as output-lists; anything else is BadQuery" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = w.store.MemStore.init(testing.allocator);
    defer ms.deinit();
    const f = try Fixtures.load(a);
    var l: Ls = .{ .a = a, .s = ms.store() };
    try lineageIn(&l, f);
    var ch = try lookup.Chain.load(a, l.s, null, .regtest);
    const q = struct {
        fn of(al: std.mem.Allocator, t: []const u8, n: []const u8) !Value {
            return .{ .map = try al.dupe(w.cbor.Entry, &.{ .{ .key = "type", .value = .{ .text = t } }, .{ .key = "name", .value = .{ .text = n } } }) };
        }
    };
    const o = (try ls.spec.answer(a, try l.svc(), &ch, try q.of(a, "origin", "shr"))).output_list;
    try testing.expectEqual(@as(usize, 1), o.len);
    try testing.expectEqualSlices(u8, &txidOf(f, "2b17a6c5"), &o[0].txid);
    try testing.expectEqual(@as(u32, 2), o[0].vout);
    const m = (try ls.spec.answer(a, try l.svc(), &ch, try q.of(a, "mine", "shrx"))).output_list;
    try testing.expectEqual(@as(u32, 1), m[0].vout);
    try testing.expectEqual(@as(usize, 0), (try ls.spec.answer(a, try l.svc(), &ch, try q.of(a, "origin", "nope"))).output_list.len);
    try testing.expectError(error.BadQuery, ls.spec.answer(a, try l.svc(), &ch, try q.of(a, "formula", "s")));
}

// --- P5: the manifest ---

/// skein-overlay's manifest value renamed into this app: `/overlay/` → `/opns/`, `overlay.overlay.` →
/// `opns.overlay.`, the callback `overlay/chain` → `opns/chain`.
fn renamed(a: std.mem.Allocator, v: std.json.Value) !std.json.Value {
    return switch (v) {
        .string => |s| blk: {
            const r1 = try std.mem.replaceOwned(u8, a, s, "/overlay/", "/opns/");
            const r2 = try std.mem.replaceOwned(u8, a, r1, "overlay.overlay.", "opns.overlay.");
            break :blk .{ .string = try std.mem.replaceOwned(u8, a, r2, "overlay/chain", "opns/chain") };
        },
        .array => |xs| blk: {
            var arr = std.json.Array.init(a);
            for (xs.items) |x| try arr.append(try renamed(a, x));
            break :blk .{ .array = arr };
        },
        .object => |o| blk: {
            var obj: std.json.ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |e| try obj.put(a, e.key_ptr.*, try renamed(a, e.value_ptr.*));
            break :blk .{ .object = obj };
        },
        else => v,
    };
}

fn jsonEql(x: std.json.Value, y: std.json.Value) bool {
    switch (x) {
        .object => |xo| {
            if (y != .object or xo.count() != y.object.count()) return false;
            var it = xo.iterator();
            while (it.next()) |e| if (!jsonEql(e.value_ptr.*, y.object.get(e.key_ptr.*) orelse return false)) return false;
            return true;
        },
        .array => |xa| {
            if (y != .array or xa.items.len != y.array.items.len) return false;
            for (xa.items, y.array.items) |p, q| if (!jsonEql(p, q)) return false;
            return true;
        },
        .string => |s| return y == .string and std.mem.eql(u8, s, y.string),
        .bool => |b| return y == .bool and b == y.bool,
        .integer => |n| return y == .integer and n == y.integer,
        .null => return y == .null,
        else => return false,
    }
}

test "manifest: skein-overlay's rows in this app's name, then the three reads; the chain service, no requires; the topic and lookup declared" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const j = (try std.json.parseFromSliceLeaky(std.json.Value, a, @embedFile("etc/app.json"), .{})).object;
    const ov = (try std.json.parseFromSliceLeaky(std.json.Value, a, ov_files.app_json, .{})).object;

    try testing.expectEqualStrings("app", j.get("kind").?.string);
    try testing.expectEqualStrings("opns", j.get("name").?.string);
    try testing.expect(j.get("requires") == null);
    try testing.expectEqual(@as(usize, 0), j.get("roles").?.object.count());
    try testing.expect(jsonEql(ov.get("services").?, j.get("services").?)); // ["chain"]
    try testing.expectEqual(@as(usize, 1), j.get("services").?.array.items.len);

    // Programs: the engine under its role `overlay`, and this app's two, each a committed file.
    const progs = j.get("programs").?.object;
    try testing.expectEqual(@as(usize, 3), progs.count());
    try testing.expectEqualStrings("bin/overlay.wasm", progs.get("overlay").?.string);
    try testing.expectEqualStrings("bin/opns-topic.wasm", progs.get("opns-topic").?.string);
    try testing.expectEqualStrings("bin/opns-lookup.wasm", progs.get("opns-lookup").?.string);
    _ = @embedFile("bin/opns-topic.wasm");
    _ = @embedFile("bin/opns-lookup.wasm");

    // The topic and the lookup, declared (no root registration).
    const cfg = j.get("config").?.object.get("overlay").?.object;
    try testing.expectEqual(@as(usize, 1), cfg.get("topics").?.object.count());
    try testing.expectEqualStrings("opns-topic", cfg.get("topics").?.object.get("tm_opns").?.string);
    const lk = cfg.get("lookups").?.object;
    try testing.expectEqual(@as(usize, 1), lk.count());
    try testing.expectEqualStrings("opns-lookup", lk.get("ls_opns").?.object.get("program").?.string);
    try testing.expectEqualStrings("tm_opns", lk.get("ls_opns").?.object.get("topics").?.array.items[0].string);

    // The routes: every row of skein-overlay's manifest, renamed, in its order; then this app's three.
    const rows = j.get("routes").?.array.items;
    const ov_rows = ov.get("routes").?.array.items;
    try testing.expectEqual(ov_rows.len + 3, rows.len);
    for (ov_rows, rows[0..ov_rows.len]) |o, r| {
        if (!jsonEql(try renamed(a, o), r)) {
            std.debug.print("row differs from skein-overlay's renamed: {s}\n", .{(r.object.get("path") orelse r.object.get("name").?).string});
            return error.TestUnexpectedResult;
        }
    }
    // The submit row as the engine names it here.
    try testing.expectEqualStrings("/opns/submit", rows[0].object.get("path").?.string);
    try testing.expectEqualStrings("opns/chain", rows[0].object.get("callback").?.string);
    try testing.expectEqualStrings("opns.overlay.admits", rows[0].object.get("checks").?.array.items[0].string);
    const Extra = struct { path: []const u8, prefix: bool, handler: []const u8 };
    const extra = [_]Extra{
        .{ .path = "/opns/origin/", .prefix = true, .handler = "opns.opns-lookup.origin" },
        .{ .path = "/opns/mine/", .prefix = true, .handler = "opns.opns-lookup.mine" },
        .{ .path = "/opns/origins", .prefix = false, .handler = "opns.opns-lookup.origins" },
    };
    for (extra, rows[ov_rows.len..]) |x, r| {
        const o = r.object;
        try testing.expectEqual(@as(usize, if (x.prefix) 5 else 4), o.count());
        try testing.expectEqualStrings("read", o.get("kind").?.string);
        try testing.expectEqualStrings(x.path, o.get("path").?.string);
        try testing.expectEqualStrings("anyone", o.get("role").?.string);
        try testing.expectEqualStrings(x.handler, o.get("handler").?.string);
        try testing.expectEqual(x.prefix, if (o.get("prefix")) |p| p.bool else false);
    }
    // Every handler and check of this app names one of its programs.
    for (rows) |r| {
        var names: std.ArrayList([]const u8) = .empty;
        if (r.object.get("handler")) |h| try names.append(a, h.string);
        if (r.object.get("checks")) |cs| for (cs.array.items) |x| try names.append(a, x.string);
        for (names.items) |n| {
            if (std.mem.startsWith(u8, n, "chain.")) continue; // the chain service's
            var it = std.mem.splitScalar(u8, n, '.');
            try testing.expectEqualStrings("opns", it.next().?);
            try testing.expect(progs.get(it.next().?) != null);
        }
    }
}
