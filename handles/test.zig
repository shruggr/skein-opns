//! The handles app's native tests (`zig build test`): the rule, the class's two steps, resolve, the manifest
//! and the key type, over a small mocked kernel. The opns app's two functions are answered by the mock (what
//! each output publishes, where each name is); the signer app by a ProtoWallet of the instance's key. The
//! real ones run in server/cmd/skein-opns `TestBinaryHandles`.
const std = @import("std");
const testing = std.testing;
const cbor = @import("cbor");
const sk = @import("sk");
const dagjson = @import("dagjson");
const signer = @import("signer");
const types = @import("types");
const bsvz = @import("bsvz");
const key_type = @import("key_type");
const h = @import("src/main.zig");
const key = @import("src/key.zig");
const issue = h.issue;
const certs = bsvz.auth.certificates;
const ec = bsvz.primitives.ec;
const kd = bsvz.primitives.key_deriver;
const PW = bsvz.wallet.proto_wallet.ProtoWallet;

const Value = cbor.Value;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

fn privOf(b: u8) !ec.PrivateKey {
    return ec.PrivateKey.fromBytes(@as([32]u8, @splat(b)));
}
fn pubOf(b: u8) ![33]u8 {
    return (try (try privOf(b)).publicKey()).toCompressedSec1();
}

/// The instance's key and two owners'.
const INSTANCE = 0x42;
const K = 0x11;
const L = 0x12;

/// Outputs, by the letter that fills their txid.
fn out(comptime c: u8) []const u8 {
    return (&[_]u8{c} ** 64) ++ ".0";
}

const Row = struct { name: []const u8, tick: i64, i: i64, record: Value, id: []const u8 };
const Pub = struct { output: []const u8, name: []const u8, owner: ?u8, domain: []const u8 = "x.test" };

/// The kernel and the two other apps, as a step, a check or a read of this app sees them.
const Mock = struct {
    a: Allocator,
    app_json: []const u8 = "{\"kind\":\"app\",\"config\":{\"handles\":{\"domain\":\"X.test\",\"name\":\"X\"}}}",
    page: ?[]const u8 = null,
    identity: ?[33]u8,
    pubs: std.ArrayList(Pub) = .empty,
    /// Where each name is now: name → output.
    at: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    rows: std.ArrayList(Row) = .empty,
    tick: i64 = 1,
    i: i64 = 0,
    outcomes: std.ArrayList(sk.Outcome) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    /// The key the mocked wallet signs with (another than the instance's: signatures that do not verify).
    signs: u8 = INSTANCE,
    drawn: u8 = 1,

    fn init(a: Allocator) !Mock {
        return .{ .a = a, .identity = try pubOf(INSTANCE) };
    }

    fn publish(m: *Mock, p: Pub) !void {
        try m.pubs.append(m.a, p);
        try m.at.put(m.a, p.name, p.output);
    }

    pub fn context(m: *Mock) !sk.Context {
        return .{ .self = .{ .handle = "opns", .identity = m.identity } };
    }
    pub fn read(m: *Mock, path: []const u8) !?[]u8 {
        if (eql(u8, path, "handles/app/etc/app.json")) return try m.a.dupe(u8, m.app_json);
        if (eql(u8, path, h.PAGE_MANIFEST)) return if (m.page) |p| try m.a.dupe(u8, p) else null;
        return null;
    }
    pub fn random(m: *Mock, b: []u8) void {
        for (b, 0..) |*x, i| x.* = @truncate(i *% 7 +% m.drawn);
        m.drawn +%= 31;
    }

    pub fn call(m: *Mock, ref: []const u8, arg: Value) !Value {
        const a = m.a;
        if (eql(u8, ref, "opns.profile.published")) {
            const o = Value.str(arg.get("outpoint")).?;
            for (m.pubs.items) |p| if (eql(u8, p.output, o)) {
                var r = cbor.MapBuilder.init(a);
                try r.put("name", cbor.string(p.name));
                var q = cbor.MapBuilder.init(a);
                if (p.owner) |w| try q.put("identity", .{ .bytes = try a.dupe(u8, &try pubOf(w)) });
                try q.put("domain", cbor.string(p.domain));
                try r.put("profile", if (p.owner == null) .null else q.value());
                return r.value();
            };
            return .null;
        }
        if (eql(u8, ref, "opns.lookup.lookup")) {
            try testing.expectEqualStrings("ls_opns", Value.str(arg.get("service")).?);
            const q = arg.get("query").?;
            try testing.expectEqualStrings("name", Value.str(q.get("type")).?);
            var outs: []const Value = &.{};
            if (m.at.get(Value.str(q.get("name")).?)) |o| {
                var r = cbor.MapBuilder.init(a);
                try r.put("txid", cbor.string(o[0..64]));
                try r.put("outputIndex", cbor.int(try std.fmt.parseInt(i64, o[65..], 10)));
                outs = try a.dupe(Value, &.{r.value()});
            }
            var r = cbor.MapBuilder.init(a);
            try r.put("type", cbor.string("output-list"));
            try r.put("outputs", .{ .array = outs });
            return r.value();
        }
        return error.TestUnknownFunction;
    }

    /// The signer app: the frame's operation answered at once, its outcome kept for `end`.
    pub fn callAs(m: *Mock, ref: []const u8, name: []const u8, arg: Value) !Value {
        const a = m.a;
        try testing.expectEqualStrings("signer.sign", ref);
        try m.names.append(a, name);
        const q = try signer.decode(Value.bytesOf(arg.get("frame")).?);
        const pw = PW.init(try privOf(m.signs));
        const proto: kd.Protocol = .{ .security_level = q.level, .name = q.protocol };
        const cp: kd.Counterparty = switch (q.counterparty) {
            .anyone => .{ .type_ = .anyone, .public_key = null },
            .key => |k| .{ .type_ = .other, .public_key = try ec.PublicKey.fromSec1(&k) },
            else => return error.TestUnexpectedResult,
        };
        const body: []const u8 = switch (q.op) {
            .create_signature => try a.dupe(u8, (try pw.createSignature(a, .{ .protocol = proto, .key_id = q.key_id, .counterparty = cp, .hash_to_directly_sign = q.hash.? })).asSlice()),
            .encrypt => try pw.encrypt(a, .{ .protocol = proto, .key_id = q.key_id, .counterparty = cp, .plaintext = q.data.? }),
            else => return error.TestUnexpectedResult,
        };
        var v = cbor.MapBuilder.init(a);
        try v.put("frame", .{ .bytes = try signer.wire.okFrame(a, body) });
        try v.put("check", cbor.string("verified"));
        try m.outcomes.append(a, .{ .value = v.value() });
        var r = cbor.MapBuilder.init(a);
        try r.put("thread", cbor.cidv(try cbor.cidOfValue(a, cbor.int(m.outcomes.items.len))));
        return r.value();
    }

    fn land(m: *Mock, name: []const u8, record: Value, id: []const u8) !void {
        m.i += 1;
        try m.rows.append(m.a, .{ .name = name, .tick = m.tick, .i = m.i, .record = record, .id = id });
    }
    pub fn state(m: *Mock, fact: Value) !sk.Id {
        const content = try cbor.without(m.a, fact, "event");
        const id = try cbor.cidOfValue(m.a, content);
        try m.land(Value.str(fact.get("event")).?, content, id);
        return sk.Id.fromCid(id).?;
    }
    pub fn stateTyped(m: *Mock, name: []const u8, ty: []const u8, bytes: []const u8) !sk.Id {
        try testing.expectEqualSlices(u8, key_type.cid, ty);
        const stored = (try key.map(m.a, try m.a.dupe(u8, bytes), &.{})).stored.stored;
        const id = try cbor.cidOfValue(m.a, stored);
        try m.land(name, (try key.hydrate(m.a, stored, &.{})).object, id);
        return sk.Id.fromCid(id).?;
    }
    pub fn stateId(m: *Mock, name: []const u8, id: sk.Id) !void {
        const c = try m.a.dupe(u8, id.cid());
        var record: Value = .null;
        for (m.rows.items) |r| if (eql(u8, r.id, c)) {
            record = r.record;
        };
        try m.land(name, record, c);
    }
    pub fn facts(m: *Mock, q: Value) !Value {
        const name = Value.str(q.get("name")).?;
        const after: i128 = if (q.get("after")) |v| Value.intOf(v.get("tick")).? else 0;
        var list: std.ArrayList(Value) = .empty;
        for (m.rows.items) |r| if (eql(u8, r.name, name) and r.tick >= after) {
            var v = cbor.MapBuilder.init(m.a);
            try v.put("tick", cbor.int(r.tick));
            try v.put("i", cbor.int(r.i));
            var o = cbor.MapBuilder.init(m.a);
            try o.put("name", cbor.string(name));
            try o.put("version", v.value());
            try o.put("record", r.record);
            try o.put("id", cbor.cidv(r.id));
            try list.append(m.a, o.value());
        };
        const all = list.items;
        if (all.len == 0) return .{ .array = all };
        if (q.get("latest") != null) return .{ .array = all[all.len - 1 ..] };
        if (q.get("limit") != null) return .{ .array = all[0..1] };
        return .{ .array = all };
    }

    pub fn done(m: *Mock, v: Value) !sk.Next {
        _ = m;
        return .{ .done = v };
    }
    pub fn wait(m: *Mock, threads: []const sk.ThreadId, method: []const u8) !sk.Next {
        return .{ .wait = .{ .threads = try m.a.dupe(sk.ThreadId, threads), .method = method } };
    }

    /// The step settled: its record under kernel/step (its client's answer when it ended), the next tick.
    fn settle(m: *Mock, client: ?Value) !void {
        var r = cbor.MapBuilder.init(m.a);
        try r.put("tick", cbor.int(m.tick));
        try r.put("client", client);
        m.i = -1;
        try m.land("kernel/step", r.value(), try cbor.cidOfValue(m.a, r.value()));
        m.tick += 1;
        m.i = 0;
    }

    fn count(m: *Mock, prefix: []const u8) usize {
        var n: usize = 0;
        for (m.rows.items) |r| if (std.mem.startsWith(u8, r.name, prefix)) {
            n += 1;
        };
        return n;
    }

    /// A registration's thread from its first step: `between` runs while the signing threads do.
    fn register(m: *Mock, output: []const u8, between: ?*const fn (*Mock) anyerror!void) !Answer {
        var f: h.Register = undefined;
        m.outcomes.clearRetainingCapacity();
        const first = try h.begin(&f, m, h.parseOutpoint(output));
        if (first == .done) {
            try m.settle(first.done);
            return Answer.of(m.a, first.done);
        }
        try testing.expectEqualStrings("finish", first.wait.method);
        try testing.expectEqual(@as(usize, 4), first.wait.threads.len);
        try m.settle(null);
        // The fields cross the wait as the codec carries them.
        f = try sk.fields.decode(h.Register, m.a, try sk.fields.encode(m.a, f));
        const outcomes = try m.a.dupe(sk.Outcome, m.outcomes.items);
        if (between) |b| try b(m);
        const last = try h.end(&f, m, outcomes);
        try m.settle(last.done);
        return Answer.of(m.a, last.done);
    }
};

const Answer = struct {
    status: i128,
    body: Value,
    raw: []const u8,

    fn of(a: Allocator, v: Value) !Answer {
        const raw = Value.bytesOf(v.get("body")).?;
        try testing.expectEqualStrings("application/json", Value.str(v.get("type")).?);
        return .{ .status = Value.intOf(v.get("status")).?, .body = try dagjson.decode(a, raw), .raw = raw };
    }
    fn code(x: Answer) []const u8 {
        const e = x.body.get("error") orelse return Value.str(x.body.get("code")) orelse "";
        return Value.str(e.get("code")) orelse "";
    }
    fn expect(x: Answer, status: i128, c: []const u8) !void {
        try testing.expectEqual(status, x.status);
        try testing.expectEqualStrings(c, x.code());
    }
};

fn resolved(m: *Mock, query: []const u8) !Answer {
    return Answer.of(m.a, try h.resolution(m, query));
}

/// A certificate's JSON as bsvz's.
fn certBack(a: Allocator, v: Value) !certs.Certificate {
    const fs = v.get("fields").?.map;
    const fields = try a.alloc(certs.Field, fs.len);
    for (fs, fields) |e, *f| f.* = .{ .name = e.key, .value = Value.str(e.value).? };
    return .{
        .type_ = issue.unbase64(a, Value.str(v.get("type")).?).?[0..32].*,
        .serial_number = issue.unbase64(a, Value.str(v.get("serialNumber")).?).?[0..32].*,
        .subject = sk.unhex(a, Value.str(v.get("subject")).?).?[0..33].*,
        .certifier = sk.unhex(a, Value.str(v.get("certifier")).?).?[0..33].*,
        .revocation_outpoint = h.parseOutpoint(Value.str(v.get("revocationOutpoint")).?).?,
        .fields = fields,
        .signature = sk.unhex(a, Value.str(v.get("signature")).?).?,
    };
}

test "register: the two facts in one step, the key fact the key itself; both copies verify and name the published output; the owner's wallet decrypts the held copy; the signer asked under the two names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Mock.init(a);
    try m.publish(.{ .output = out('a'), .name = "david", .owner = K });
    const ans = try m.register(out('a'), null);
    try testing.expectEqual(@as(i128, 200), ans.status);
    try testing.expectEqual(@as(usize, 2), ans.body.map.len);
    for (m.names.items, [_][]const u8{ "2/certificate signature", "2/certificate signature", "2/certificate field encryption", "2/certificate field encryption" }) |got, want| try testing.expectEqualStrings(want, got);

    try testing.expectEqual(@as(usize, 2), m.count("handles/"));
    const k = try pubOf(K);
    const kf = (try m.facts(try nameQuery(a, try h.keyName(a, k)))).array[0];
    try testing.expectEqualSlices(u8, &k, Value.bytesOf(kf.get("record")).?);
    const cf = (try m.facts(try nameQuery(a, "handles/cert/david"))).array[0];
    try testing.expectEqual(Value.intOf(kf.get("version").?.get("tick")).?, Value.intOf(cf.get("version").?.get("tick")).?);
    const plain = try certBack(a, cf.get("record").?);
    const held = try certBack(a, ans.body.get("certificate").?);
    try testing.expectEqual(@as(usize, 7), cf.get("record").?.map.len);
    for ([_]certs.Certificate{ plain, held }) |c| {
        try testing.expect(try c.verify(a));
        try testing.expectEqualSlices(u8, &try pubOf(INSTANCE), &c.certifier);
        try testing.expectEqualSlices(u8, &k, &c.subject);
        try testing.expectEqualStrings(out('a'), try issue.outpointText(a, c.revocation_outpoint));
        try testing.expectEqualStrings(issue.HANDLE_TYPE, try issue.base64(a, &c.type_));
        // The outpoint is inside what is signed: another one does not verify.
        var moved = c;
        moved.revocation_outpoint.index = 1;
        try testing.expect(!try moved.verify(a));
    }
    try testing.expectEqualSlices(u8, &plain.serial_number, &held.serial_number);
    const owner = PW.init(try privOf(K));
    for (issue.FIELD_NAMES, [2][]const u8{ "x.test", "david" }) |name, text| {
        try testing.expectEqualStrings(text, issue.unbase64(a, Value.str(cf.get("record").?.get("fields").?.get(name)).?).?);
        const fk = try owner.decrypt(a, .{ .protocol = certs.field_encryption_protocol, .key_id = name, .counterparty = .{ .type_ = .other, .public_key = try ec.PublicKey.fromSec1(&try pubOf(INSTANCE)) }, .ciphertext = issue.unbase64(a, Value.str(ans.body.get("keyringForSubject").?.get(name)).?).? });
        const value = issue.unbase64(a, Value.str(ans.body.get("certificate").?.get("fields").?.get(name)).?).?;
        try testing.expectEqualStrings(text, try certs.decryptField(a, fk[0..32].*, value));
    }
}

fn nameQuery(a: Allocator, name: []const u8) !Value {
    var q = cbor.MapBuilder.init(a);
    try q.put("name", cbor.string(name));
    return q.value();
}

test "the refusals: each its status and code, nothing stated; the domain in another case passes; no domain configured fails" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Mock.init(a);
    try m.publish(.{ .output = out('a'), .name = "david", .owner = K });
    try m.publish(.{ .output = out('b'), .name = "david", .owner = null });
    try m.publish(.{ .output = out('c'), .name = "other", .owner = K, .domain = "y.test" });
    try m.publish(.{ .output = out('d'), .name = "case", .owner = K, .domain = "x.TEST" });
    try (try m.register("nonsense", null)).expect(400, "ERR_INVALID_REGISTRATION");
    try (try m.register(out('e'), null)).expect(404, "ERR_NOT_ADMITTED");
    try (try m.register(out('a'), null)).expect(409, "ERR_NOT_CURRENT");
    try (try m.register(out('b'), null)).expect(422, "ERR_NO_PROFILE");
    try (try m.register(out('c'), null)).expect(422, "ERR_OTHER_DOMAIN");
    try testing.expectEqual(@as(usize, 0), m.count("handles/"));
    try testing.expectEqual(@as(i128, 200), (try m.register(out('d'), null)).status);
    m.app_json = "{\"kind\":\"app\",\"config\":{\"handles\":{}}}";
    try testing.expectError(error.Reported, m.register(out('d'), null));
    try testing.expectEqualStrings("handles: config.handles.domain is not set", sk.errorText(error.Reported));

    // The body, as the check reads it.
    const want = h.parseOutpoint(out('a')).?;
    for ([_][]const u8{ "{\"outpoint\":\"" ++ comptime out('a') ++ "\"}", " {\"outpoint\": \"" ++ comptime out('A') ++ "\", \"x\": 1}" }) |b| try testing.expectEqual(want, (try h.bodyOutpoint(a, b)).?);
    for ([_][]const u8{ "", "{", "[]", "{}", "{\"outpoint\":1}", "{\"outpoint\":\"" ++ comptime out('g') ++ "\"}", "{\"outpoint\":\"" ++ comptime (out('a') ++ "_1") ++ "\"}", "{\"outpoint\":\"" ++ comptime (out('a')[0..64] ++ "_0") ++ "\"}", "{\"outpoint\":\"" ++ comptime (out('a')[0..65]) ++ "\"}" }) |b| try testing.expect((try h.bodyOutpoint(a, b)) == null);
}

test "a name whose shape BRC-169 does not allow registers and resolves; two names of one key: one key fact" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Mock.init(a);
    const long = "-" ++ "a" ** 70 ++ "-";
    try m.publish(.{ .output = out('a'), .name = long, .owner = K });
    try m.publish(.{ .output = out('b'), .name = "david", .owner = K });
    try testing.expectEqual(@as(i128, 200), (try m.register(out('a'), null)).status);
    try testing.expectEqual(@as(i128, 200), (try m.register(out('b'), null)).status);
    try testing.expectEqual(@as(i128, 200), (try resolved(&m, "handle=" ++ long)).status);
    try testing.expectEqual(@as(usize, 1), m.count("handles/key/"));
    try testing.expectEqual(@as(usize, 2), m.count("handles/cert/"));
}

test "the same output again (another thread): the first answer again, nothing signed, nothing stated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Mock.init(a);
    try m.publish(.{ .output = out('a'), .name = "david", .owner = K });
    const first = try m.register(out('a'), null);
    m.names.clearRetainingCapacity();
    const again = try m.register(out('a'), null);
    try testing.expectEqual(@as(i128, 200), again.status);
    try testing.expectEqualStrings(first.raw, again.raw);
    try testing.expectEqual(@as(usize, 0), m.names.items.len);
    try testing.expectEqual(@as(usize, 2), m.count("handles/"));
}

test "two threads for one output, signing at once: the second to finish answers the first's certificate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Mock.init(a);
    try m.publish(.{ .output = out('a'), .name = "david", .owner = K });
    const other = struct {
        var raw: []const u8 = "";
        fn run(x: *Mock) !void {
            raw = (try x.register(out('a'), null)).raw;
        }
    };
    const ans = try m.register(out('a'), other.run);
    try testing.expectEqualStrings(other.raw, ans.raw);
    try testing.expectEqual(@as(usize, 1), m.count("handles/cert/"));
}

test "finish: the name moved during the signing: 409, nothing stated; a signature that does not verify, a failed key operation: the thread fails, nothing stated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Mock.init(a);
    try m.publish(.{ .output = out('a'), .name = "david", .owner = K });
    const move = struct {
        fn run(x: *Mock) !void {
            try x.publish(.{ .output = out('b'), .name = "david", .owner = L });
        }
    };
    try (try m.register(out('a'), move.run)).expect(409, "ERR_NOT_CURRENT");
    m.signs = 0x43;
    try testing.expectError(error.Reported, m.register(out('b'), null));
    try testing.expect(std.mem.indexOf(u8, sk.errorText(error.Reported), "does not verify") != null);
    m.signs = INSTANCE;
    var f: h.Register = undefined;
    _ = try h.begin(&f, &m, h.parseOutpoint(out('b')));
    const failed: sk.Outcome = .{ .failed = .{ .kind = "error", .message = "not approved" } };
    try testing.expectError(error.Reported, h.end(&f, &m, &.{ failed, failed, failed, failed }));
    try testing.expectEqualStrings("register: a key operation failed: not approved", sk.errorText(error.Reported));
    try testing.expectEqual(@as(usize, 0), m.count("handles/"));
}

test "zeros in the key fact are not hosted: the next registration states the key again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Mock.init(a);
    const kn = try h.keyName(a, try pubOf(K));
    try m.stateId(kn, sk.Id.zero(.dag_cbor));
    try m.settle(null);
    try m.publish(.{ .output = out('a'), .name = "david", .owner = K });
    _ = try m.register(out('a'), null);
    try testing.expectEqual(@as(usize, 2), m.count(kn));
    try m.publish(.{ .output = out('b'), .name = "david", .owner = K });
    _ = try m.register(out('b'), null);
    try testing.expectEqual(@as(usize, 2), m.count(kn));
}

test "resolve: 200 for the current certificate; 410 once the name moved, was burned or awaits its new registration; 404 none or another domain; 400 malformed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Mock.init(a);
    try (try resolved(&m, "handle=david")).expect(404, "handle-not-found");
    try m.publish(.{ .output = out('a'), .name = "david", .owner = K });
    try (try resolved(&m, "handle=david")).expect(404, "handle-not-found");
    _ = try m.register(out('a'), null);
    for ([_][]const u8{ "handle=david", "?x=1&handle=%40David%2Btips%40X.TEST" }) |q| {
        const r = try resolved(&m, q);
        try testing.expectEqual(@as(i128, 200), r.status);
        try testing.expectEqualStrings("david", Value.str(r.body.get("handle")).?);
        try testing.expectEqualStrings("x.test", Value.str(r.body.get("domain")).?);
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{x}", .{(try pubOf(K))[0..]}), Value.str(r.body.get("identityKey")).?);
        try testing.expectEqualStrings("https://x.test/messagebox", Value.str(r.body.get("messagebox")).?);
        try testing.expectEqual(@as(i128, 300), Value.intOf(r.body.get("ttl")).?);
        try testing.expect(!r.body.get("revoked").?.bool);
        try testing.expect(try (try certBack(a, r.body.get("certificate").?)).verify(a));
    }
    for ([_][]const u8{ "", "handle=", "handle=@", "handle=da.vid", "handle=%2Btag" }) |q| try (try resolved(&m, q)).expect(400, "malformed-handle");
    try (try resolved(&m, "handle=david@y.test")).expect(404, "handle-not-found");
    // The owner edits the profile: 410 until it is registered, then the new certificate.
    try m.publish(.{ .output = out('b'), .name = "david", .owner = K });
    try (try resolved(&m, "handle=david")).expect(410, "handle-revoked");
    _ = try m.register(out('b'), null);
    try testing.expectEqualStrings(out('b'), Value.str((try resolved(&m, "handle=david")).body.get("certificate").?.get("revocationOutpoint")).?);
    // Burned: nowhere.
    _ = m.at.orderedRemove("david");
    try (try resolved(&m, "handle=david")).expect(410, "handle-revoked");
}

test "a later owner's registered publish rolled back: resolve answers the earlier owner's certificate again, no new request; a repeat of that registration gives the first answer and states nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Mock.init(a);
    try m.publish(.{ .output = out('a'), .name = "david", .owner = K });
    const first = try m.register(out('a'), null);
    const before = try resolved(&m, "handle=david");
    try m.publish(.{ .output = out('b'), .name = "david", .owner = L });
    try (try resolved(&m, "handle=david")).expect(410, "handle-revoked");
    _ = try m.register(out('b'), null);
    try testing.expectEqualStrings(out('b'), Value.str((try resolved(&m, "handle=david")).body.get("certificate").?.get("revocationOutpoint")).?);
    try m.at.put(a, "david", out('a'));
    for (0..2) |_| {
        const r = try resolved(&m, "handle=david");
        try testing.expectEqual(@as(i128, 200), r.status);
        try testing.expectEqualStrings(before.raw, r.raw);
        try testing.expectEqualStrings(first.raw, (try m.register(out('a'), null)).raw);
        try testing.expectEqual(@as(usize, 2), m.count("handles/cert/david"));
        try testing.expectEqual(@as(usize, 4), m.count("handles/"));
    }
}

test "the manifest: the page's file with trust and handles set, its permissions kept; those two alone with no page; 503 with no identity key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try Mock.init(a);
    const bare = try Answer.of(a, try h.manifestAnswer(&m));
    try testing.expectEqual(@as(i128, 200), bare.status);
    try testing.expectEqual(@as(usize, 1), bare.body.map.len);
    m.page = "{\"name\":\"1Sat.name\",\"metanet\":{\"groupPermissions\":{\"description\":\"d\"},\"trust\":{\"publicKey\":\"00\"}}}";
    const r = try Answer.of(a, try h.manifestAnswer(&m));
    try testing.expectEqualStrings("1Sat.name", Value.str(r.body.get("name")).?);
    const mt = r.body.get("metanet").?;
    try testing.expectEqualStrings("d", Value.str(mt.get("groupPermissions").?.get("description")).?);
    const trust = mt.get("trust").?;
    try testing.expectEqual(@as(usize, 2), trust.map.len);
    try testing.expectEqualStrings("X", Value.str(trust.get("name")).?);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{x}", .{(try pubOf(INSTANCE))[0..]}), Value.str(trust.get("publicKey")).?);
    const hs = mt.get("handles").?;
    try testing.expectEqual(@as(usize, 4), hs.map.len);
    try testing.expectEqualStrings("1.0", Value.str(hs.get("version")).?);
    try testing.expectEqualStrings("https://x.test/.well-known/metanet-handles/resolve", Value.str(hs.get("resolve")).?);
    try testing.expectEqualStrings("https://x.test/messagebox", Value.str(hs.get("messagebox")).?);
    try testing.expectEqualStrings("x.test", Value.str(hs.get("domain")).?);
    // The page's permissions gain the signed session with this instance's key, once.
    const key_hex = try std.fmt.allocPrint(a, "{x}", .{(try pubOf(INSTANCE))[0..]});
    const added = mt.get("groupPermissions").?.get("protocolPermissions").?;
    try testing.expectEqual(@as(usize, 1), added.array.len);
    try testing.expectEqual(@as(i128, 2), added.array[0].get("protocolID").?.array[0].int);
    try testing.expectEqualStrings("auth message signature", Value.str(added.array[0].get("protocolID").?.array[1]).?);
    try testing.expectEqualStrings(key_hex, Value.str(added.array[0].get("counterparty").?).?);
    m.page = try std.fmt.allocPrint(a, "{{\"metanet\":{{\"groupPermissions\":{{\"protocolPermissions\":[{{\"protocolID\":[1,\"opns name\"],\"description\":\"n\"}},{{\"protocolID\":[2,\"auth message signature\"],\"counterparty\":\"{s}\",\"description\":\"s\"}}]}}}}}}", .{key_hex});
    const kept = (try Answer.of(a, try h.manifestAnswer(&m))).body.get("metanet").?.get("groupPermissions").?.get("protocolPermissions").?;
    try testing.expectEqual(@as(usize, 2), kept.array.len);
    try testing.expectEqualStrings("opns name", Value.str(kept.array[0].get("protocolID").?.array[1]).?);
    // No page: no permissions are made up.
    m.page = null;
    try testing.expect((try Answer.of(a, try h.manifestAnswer(&m))).body.get("metanet").?.get("groupPermissions") == null);
    m.identity = null;
    try testing.expectEqual(@as(i128, 503), (try Answer.of(a, try h.manifestAnswer(&m))).status);
}

test "configFrom: origin and messagebox as given, else from the domain" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try h.configFrom(a, try dagjson.decode(a, "{\"config\":{\"handles\":{\"domain\":\"x.test\",\"origin\":\"https://id.x.test/\"}}}"));
    try testing.expectEqualStrings("https://id.x.test", c.origin);
    try testing.expectEqualStrings("https://id.x.test/messagebox", c.messagebox);
    const d = try h.configFrom(a, try dagjson.decode(a, "{\"config\":{\"handles\":{\"domain\":\"x.test\",\"messagebox\":\"https://mb.test/\"}}}"));
    try testing.expectEqualStrings("https://mb.test", d.messagebox);
}

test "the key type: 33 bytes in, the same bytes stored and handed; anything that is no compressed key refused; the module's answers through the SDK's dispatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spec = .{ .map = key.map, .hydrate = key.hydrate };
    const k = try pubOf(K);
    var in = cbor.MapBuilder.init(a);
    try in.put("op", cbor.string("map"));
    try in.put("body", .{ .bytes = &k });
    const mapped = try types.answer(spec, a, in.value());
    try testing.expectEqualSlices(u8, &k, Value.bytesOf(mapped.get("stored")).?);
    try testing.expectEqual(@as(usize, 0), mapped.get("blocks").?.array.len);
    var hy = cbor.MapBuilder.init(a);
    try hy.put("op", cbor.string("hydrate"));
    try hy.put("stored", mapped.get("stored").?);
    const got = try types.answer(spec, a, hy.value());
    for ([_][]const u8{ "bytes", "object" }) |n| try testing.expectEqualSlices(u8, &k, Value.bytesOf(got.get(n)).?);
    const zeros: [33]u8 = @splat(0);
    for ([_][]const u8{ "", k[0..32], &zeros }) |b| try testing.expectEqualStrings("ERR_KEY", (try key.map(a, b, &.{})).refuse.code);
}

test "etc/app.json: the row, its door, check and handler are in the program's tables; the signer's names; no domain; bin/key.wasm is the type the program states with" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const j = try dagjson.decode(a, @embedFile("etc/app.json"));
    try testing.expectEqualStrings("handles", Value.str(j.get("name")).?);
    const rows = j.get("routes").?.array;
    try testing.expectEqual(@as(usize, 1), rows.len);
    for ([_][2][]const u8{ .{ "kind", "request" }, .{ "path", "/handles/register" }, .{ "role", "anyone" }, .{ "door", "handles.noHeaders" }, .{ "handler", "handles.register" } }) |e|
        try testing.expectEqualStrings(e[1], Value.str(rows[0].get(e[0])).?);
    try testing.expectEqualStrings("handles.registrable", Value.str(rows[0].get("checks").?.array[0]).?);
    inline for (.{ "registrable", "noHeaders", "resolve", "manifest" }) |n| comptime std.debug.assert(@hasField(@TypeOf(h.spec.functions), n));
    for (j.get("calls").?.get("signer").?.array, [_][]const u8{ "2/" ++ issue.SIGNATURE_PROTOCOL, "2/" ++ issue.FIELD_PROTOCOL }) |got, want| try testing.expectEqualStrings(want, Value.str(got).?);
    try testing.expectEqual(@as(usize, 0), j.get("config").?.get("handles").?.map.len);
    try testing.expectEqualStrings("key", Value.str(j.get("types").?.array[0]).?);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(@embedFile("bin/key.wasm"), &digest, .{});
    try testing.expectEqualSlices(u8, &([_]u8{ 0x01, 0x55, 0x12, 0x20 } ++ digest), key_type.cid);
}
