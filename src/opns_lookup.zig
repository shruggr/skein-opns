//! The OpNS lookup service (`ls_opns`, P4), on skein-overlay's lookup contract. A port of 1sat-stack
//! pkg/opns/lookup.go (the index) and routes.go (the three reads), the baseline: a name's origin,
//! the mining frontier, the bulk origins check. No current-holder tracking.
//!
//! Its index, under the head `<app>/ls_opns`, two maps (each key `0x00 ‖ text`, so the root's empty
//! domain is a non-empty key):
//!
//!   names  name   → the name output's outpoint (36 bytes: txid internal ‖ vout big-endian,
//!                   skein-sdk `store.outpointKey`) — written by `admitted` for an output that
//!                   inscribes an `application/op-ns` name; removed by `rejected` when it is that output
//!   mine   domain → the domain's LIVE node outpoint — written by `admitted` for each node output
//!                   (the genesis output 0 is the root, domain ""); `spent` removes it only when it
//!                   still names the spent output (the engine runs the spender's `admitted` first,
//!                   skein-overlay calls.zig:181-202, so a restated node is kept); `rejected` removes
//!                   the rejected transaction's nodes and puts back the nodes it gave back
//!
//! Go keeps append-only events and takes the latest (lookup.go:33-65, :106-176); on a chain without
//! rejections the answers are the same (PP-3). Go has no root entry before the genesis is first spent;
//! here the genesis output is the root frontier until then (PP-2).
//!
//! Reads (read rows, any method; JSON as Go's Fiber routes answer, routes.go:34-151):
//!   /opns/origin/<name>  200 {"name","outpoint":"<txid>.<vout>"} | 404 {"error":"Name not registered"}
//!   /opns/mine/<name>    200 {"outpoint":"<txid>.<vout>","domain"} | 404 {"error":"No outpoint found"}
//!                        (the name taken, or no node on its path)
//!   /opns/origins        body: a JSON array of outpoint strings (`<txid>_<vout>` or `<txid>.<vout>`)
//!                        → 200 {"<txid>.<vout>": true, …} for those this overlay admitted (its fact
//!                        `<app>/topic/output/<txid>.<vout>`, latest not `reverted`; PP-10)
//!   an empty name: 400 {"error":"Missing name"}; a name with a `/`: 404 {"error":"Not found"}.
//! BRC-24 (`/opns/lookup`, the engine's row): `{type: "origin", name}` → the name output;
//! `{type: "mine", name}` → the frontier node; output-lists, each output with its BEEF (PP-6: skein has
//! no "formula" answer). Anything else: BadQuery.
const std = @import("std");
const c = @import("chain");
const lookup = @import("lookup");
const contract = @import("contract.zig");
const sk = @import("overlay_sk");

const Value = c.cbor.Value;
/// A map's value (the MST's dag-cbor value).
const MValue = c.store.MValue;
const Allocator = std.mem.Allocator;
const Service = lookup.Service;
const eql = std.mem.eql;

pub const service_name = "ls_opns";
pub const index_name = "ls_opns";

pub const spec: lookup.Spec = .{
    .maps = &.{ "names", "mine" },
    .index = index_name,
    .answer = answer,
    .admitted = admitted,
    .spent = spent,
    .rejected = rejected,
};

/// A map key: 0x00 ‖ text.
pub fn key(a: Allocator, text: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ &.{0x00}, text });
}

fn opValue(a: Allocator, txid: [32]u8, vout: u32) !MValue {
    return .{ .bytes = try a.dupe(u8, &c.store.outpointKey(txid, vout)) };
}

fn isOp(v: ?MValue, txid: [32]u8, vout: u32) bool {
    const x = v orelse return false;
    return x == .bytes and eql(u8, x.bytes, &c.store.outpointKey(txid, vout));
}

/// An outpoint a map holds.
pub const Outpoint = struct { txid: [32]u8, vout: u32 };

fn opOf(v: MValue) !Outpoint {
    if (v != .bytes) return error.BadIndex;
    const o = try c.store.outpointOf(v.bytes);
    return .{ .txid = o.txid, .vout = o.vout };
}

fn admitted(a: Allocator, svc: *Service, _: []const u8, tx: lookup.Tx, outs: []const u32, _: []const u32) anyerror!void {
    for (outs) |vout| {
        if (vout >= tx.tx.outputs.len) continue;
        const script = tx.tx.outputs[vout].locking_script.bytes;
        if (contract.isNode(tx.txid, vout, script)) |domain| {
            try svc.map("mine").put(try key(a, domain), try opValue(a, tx.txid, vout));
        } else if (contract.name(script)) |n| {
            try svc.map("names").put(try key(a, n), try opValue(a, tx.txid, vout));
        }
    }
}

/// The node domain of the output `op`, read from its transaction in the store, or null.
fn nodeDomain(svc: *Service, op: Outpoint) !?[]const u8 {
    const src = try svc.tx(&c.store.hashCid(.tx, op.txid));
    if (op.vout >= src.tx.outputs.len) return null;
    return contract.isNode(op.txid, op.vout, src.tx.outputs[op.vout].locking_script.bytes);
}

fn spent(a: Allocator, svc: *Service, _: []const u8, op: lookup.Outpoint, _: lookup.Tx) anyerror!void {
    const domain = (try nodeDomain(svc, .{ .txid = op.txid, .vout = op.vout })) orelse return;
    const k = try key(a, domain);
    if (isOp(try svc.map("mine").get(k), op.txid, op.vout)) _ = try svc.map("mine").remove(k);
}

fn rejected(a: Allocator, svc: *Service, _: []const u8, tx: lookup.Tx) anyerror!void {
    for (tx.tx.outputs, 0..) |o, i| {
        const vout: u32 = @intCast(i);
        const script = o.locking_script.bytes;
        const m: []const u8, const text = if (contract.isNode(tx.txid, vout, script)) |d| .{ "mine", d } else if (contract.name(script)) |n| .{ "names", n } else continue;
        const k = try key(a, text);
        if (isOp(try svc.map(m).get(k), tx.txid, vout)) _ = try svc.map(m).remove(k);
    }
    for (svc.given_back orelse &.{}) |i| {
        if (i >= tx.tx.inputs.len) continue;
        const po = tx.tx.inputs[i].previous_outpoint;
        const domain = (try nodeDomain(svc, .{ .txid = po.txid.bytes, .vout = po.index })) orelse continue;
        try svc.map("mine").put(try key(a, domain), try opValue(a, po.txid.bytes, po.index));
    }
}

/// The name output of `name`, or null (Go's `Origin`).
pub fn origin(a: Allocator, svc: *Service, name: []const u8) !?Outpoint {
    const v = (try svc.map("names").get(try key(a, name))) orelse return null;
    return try opOf(v);
}

/// The mining frontier of `name` (Go's `Mine`, lookup.go:145-176): null when a node of `name` itself
/// exists (taken); else the live node of its longest proper prefix, down to the root "", or null.
pub const Frontier = struct { outpoint: Outpoint, domain: []const u8 };

pub fn frontier(a: Allocator, svc: *Service, name: []const u8) !?Frontier {
    if (try svc.map("mine").has(try key(a, name))) return null;
    var n = name.len;
    while (n > 0) {
        n -= 1;
        if (try svc.map("mine").get(try key(a, name[0..n]))) |v| return .{ .outpoint = try opOf(v), .domain = name[0..n] };
    }
    return null;
}

fn answer(a: Allocator, svc: *Service, _: *lookup.Chain, query: Value) anyerror!lookup.Answer {
    if (query != .map) return error.BadQuery;
    const t = query.getText("type") orelse return error.BadQuery;
    const name = query.getText("name") orelse return error.BadQuery;
    const op: ?Outpoint = if (eql(u8, t, "origin"))
        try origin(a, svc, name)
    else if (eql(u8, t, "mine"))
        if (try frontier(a, svc, name)) |f| f.outpoint else null
    else
        return error.BadQuery;
    const outs: []const lookup.Output = if (op) |o| try a.dupe(lookup.Output, &.{.{ .txid = o.txid, .vout = o.vout }}) else &.{};
    return .{ .output_list = outs };
}

pub fn metadata(_: Allocator, _: []const u8) !lookup.Metadata {
    return .{ .name = "OpNS", .short_description = "OpNS: a name's origin and the mining frontier", .version = "0.1.0" };
}

pub fn documentation(_: Allocator, _: []const u8) ![]const u8 {
    return
    \\# OpNS lookup service
    \\
    \\BRC-24 queries (output-lists, each output with its BEEF):
    \\
    \\- `{"type": "origin", "name": "<name>"}`: the output that inscribed the name, or none.
    \\- `{"type": "mine", "name": "<name>"}`: the live node to mine `<name>` from (its longest
    \\  existing prefix), or none when the name is taken or nothing is on its path.
    \\
    \\Reads: `/opns/origin/<name>`, `/opns/mine/<name>`, `POST /opns/origins` (a JSON array of
    \\outpoints), as 1sat-stack's OpNS routes answer them.
    ;
}

// ------------------------------------------------------------------ the read rows

fn respond(a: Allocator, status: u64, body: []const u8) !Value {
    return .{ .map = try a.dupe(c.cbor.Entry, &.{
        .{ .key = "status", .value = .{ .uint = status } },
        .{ .key = "type", .value = .{ .text = "application/json" } },
        .{ .key = "body", .value = .{ .bytes = body } },
    }) };
}

fn jsonOf(a: Allocator, v: anytype) ![]const u8 {
    var wr: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(v, .{}, &wr.writer);
    return wr.written();
}

/// `<txid display hex>.<vout>` (go-sdk `Outpoint.String`).
pub fn opString(a: Allocator, o: Outpoint) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}.{d}", .{ &c.header.toHex(o.txid), o.vout });
}

/// The part of the route past its prefix row's path (as skein-1color color_lookup.zig `restOf`).
fn restOf(req: Value) ?[]const u8 {
    const route = req.getText("path") orelse return null;
    const row = req.get("row") orelse return null;
    const p = row.getText("path") orelse return null;
    if (!std.mem.startsWith(u8, route, p)) return null;
    return route[p.len..];
}

/// The name a read names past its row: percent-decoded; null when it holds a `/` or a bad escape.
fn nameOf(a: Allocator, req: Value) !?[]const u8 {
    const rest = restOf(req) orelse return null;
    if (std.mem.indexOfScalar(u8, rest, '/') != null) return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] != '%') {
            try out.append(a, rest[i]);
            continue;
        }
        if (i + 2 >= rest.len) return null;
        const b = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch return null;
        try out.append(a, b);
        i += 2;
    }
    return out.items;
}

const missing_name = "{\"error\":\"Missing name\"}";
const not_found = "{\"error\":\"Not found\"}";

pub fn originRoute(a: Allocator, svc: *Service, req: Value) !Value {
    const name = (try nameOf(a, req)) orelse return respond(a, 404, not_found);
    if (name.len == 0) return respond(a, 400, missing_name);
    const o = (try origin(a, svc, name)) orelse return respond(a, 404, "{\"error\":\"Name not registered\"}");
    return respond(a, 200, try jsonOf(a, .{ .name = name, .outpoint = try opString(a, o) }));
}

pub fn mineRoute(a: Allocator, svc: *Service, req: Value) !Value {
    const name = (try nameOf(a, req)) orelse return respond(a, 404, not_found);
    if (name.len == 0) return respond(a, 400, missing_name);
    const f = (try frontier(a, svc, name)) orelse return respond(a, 404, "{\"error\":\"No outpoint found\"}");
    return respond(a, 200, try jsonOf(a, .{ .outpoint = try opString(a, f.outpoint), .domain = f.domain }));
}

/// go-sdk `transaction.OutpointFromString`: at least 66 characters, 64 hex (display order), any one
/// separator, a decimal vout that fits 32 bits.
pub fn parseOutpoint(s: []const u8) ?Outpoint {
    if (s.len < 66) return null;
    const txid = c.header.fromHex(s[0..64]) catch return null;
    // strconv.ParseUint(_, 10, 32): decimal digits only (no sign, no `_`), at least one.
    for (s[65..]) |ch| if (!std.ascii.isDigit(ch)) return null;
    const vout = std.fmt.parseInt(u32, s[65..], 10) catch return null;
    return .{ .txid = txid, .vout = vout };
}

/// The overlay's standing of an output (skein-overlay submit.zig:535-537): its latest fact, or null.
fn admittedHere(a: Allocator, svc: *Service, o: Outpoint) !bool {
    const n = try std.fmt.allocPrint(a, "{s}/topic/output/{s}.{d}", .{ svc.app, &c.header.toHex(o.txid), o.vout });
    const r = (try svc.latest(n)) orelse return false;
    const st = r.getText("state") orelse return error.BadEvents;
    return !eql(u8, st, "reverted");
}

pub fn originsRoute(a: Allocator, svc: *Service, req: Value) !Value {
    const bad_body = "{\"error\":\"Invalid request body: expected array of outpoint strings\"}";
    const body = req.getBytes("body") orelse "";
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return respond(a, 400, bad_body);
    if (parsed != .array) return respond(a, 400, bad_body);
    var ops: std.ArrayList(Outpoint) = .empty;
    for (parsed.array.items) |x| {
        if (x != .string) return respond(a, 400, bad_body);
        const o = parseOutpoint(x.string) orelse return respond(a, 400, try jsonOf(a, .{ .@"error" = try std.mem.concat(a, u8, &.{ "Invalid outpoint: ", x.string }) }));
        try ops.append(a, o);
    }
    // Go's `c.JSON(map[string]bool)`: the keys sorted (encoding/json sorts a map's keys), each once.
    var keys: std.ArrayList([]const u8) = .empty;
    for (ops.items) |o| if (try admittedHere(a, svc, o)) try keys.append(a, try opString(a, o));
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '{');
    for (keys.items, 0..) |k, i| {
        if (i > 0 and eql(u8, k, keys.items[i - 1])) continue;
        if (out.items.len > 1) try out.append(a, ',');
        try out.print(a, "\"{s}\":true", .{k});
    }
    try out.append(a, '}');
    return respond(a, 200, out.items);
}

/// The app a read's row names (`<app>.<role>.<fn>`, the text before the first dot), else "opns".
fn appOfRead(req: Value) []const u8 {
    const row = req.get("row") orelse return "opns";
    const h = row.getText("handler") orelse return "opns";
    const dot = std.mem.indexOfScalar(u8, h, '.') orelse return "opns";
    return if (dot == 0) "opns" else h[0..dot];
}

/// The VM's kernel for a read's service (the event index read), as `lookup.main` gives a hook's.
const ReadKernel = struct {
    var dummy: u8 = 0;
    fn emit(_: *anyopaque, a: Allocator, ev: Value) anyerror!void {
        _ = try sk.emitEvent(a, ev);
    }
    fn events(_: *anyopaque, a: Allocator, q: Value) anyerror!Value {
        return sk.events(a, q);
    }
    const kernel: lookup.Kernel = .{ .ctx = &dummy, .emitFn = emit, .eventsFn = events };
};

var delegate = false;

fn run(a: Allocator) anyerror!void {
    const in = try sk.input(a);
    const func = in.getText("fn") orelse "";
    const route = if (eql(u8, func, "origin")) &originRoute else if (eql(u8, func, "mine")) &mineRoute else if (eql(u8, func, "origins")) &originsRoute else {
        delegate = true;
        return;
    };
    const req = try sk.callArg(a, in);
    const app = appOfRead(req);
    var svc = try Service.loadIndex(a, sk.store(), service_name, index_name, spec.maps, try sk.head(a, try lookup.headName(a, app, index_name)));
    svc.kernel = ReadKernel.kernel;
    svc.app = app;
    // A read row's handler answers {status, type, body} itself. These reads open no chain state.
    try sk.answer(a, try route(a, &svc, req));
}

/// A call: fn "origin", "mine", "origins" (the read rows), else the lookup contract's (fn "lookup",
/// the hooks, "metadata", "documentation", "beat").
pub fn main() u8 {
    const rc = sk.main("opns-lookup", run);
    if (delegate) return lookup.main(spec);
    return rc;
}
