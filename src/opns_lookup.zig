//! The OpNS lookup service (`ls_opns`, P4), on skein-overlay's lookup contract. A port of 1sat-stack
//! pkg/opns/lookup.go (the index) and routes.go (the three reads), the baseline: a name's origin,
//! the mining frontier, the bulk origins check. No current-holder tracking.
//!
//! Its storage is its own FACTS (skein next, the overlay on facts: no maps, no head), emitted under
//! the app (`<app>` = the app the engine names, "opns") and read back by exact name with the
//! kernel's `events` (`Service.latest`). A later fact of a name replaces the earlier one; nothing is
//! taken away: an undone entry is a later fact with another state.
//!
//!   <app>/ls_opns/name/<name>    {txid: <hex display>, vout, state: "admitted" | "reverted"}
//!   <app>/ls_opns/node/<domain>  {txid, vout, state: "live" | "spent" | "reverted"}
//!   <app>/ls_opns/root           the same, for the root (the empty domain: a fact name may not end
//!                                in an empty segment)
//!
//! A mint is read BY POSITION (the owner, 2026-12-04; `contract.mint`, `contract.nodeAt`): the
//! genesis's output 0 is the root; any other admitted transaction's output 0 is its node restated
//! and output 1 the child node, each domain read from that output's own state (the covenant built
//! both); output 2 is the name output and its name is output 1's domain. Output 2's script is never
//! read (its lock is the miner's). A transaction whose output 0 or 1 does not decode as a node of
//! the tree is no mint (nothing the covenant produces): no fact is written for its outputs and the
//! step does not fail. So every name and domain in a fact name is the covenant's `[-0-9a-z]`
//! (`validateChar`), a valid name segment; the root has its own name.
//!
//! The hooks (each runs in the engine's step; reads only the instance's own facts and blocks):
//!   admitted  the genesis: root live (its output 0); a mint: node of output 0 live, node of output
//!             1 live, name of output 1's domain admitted (output 2), each for the outputs admitted
//!   spent     a node output (by position; its domain from its transaction, read from the
//!             instance's blocks): spent, only when the latest fact of its domain names it and is
//!             live (the engine runs the spender's `admitted` first, skein-overlay calls.zig, so a
//!             restated node is kept)
//!   rejected  the rejected transaction's nodes: reverted when the latest names them and is live;
//!             its name: reverted when the latest names its output 2 and is admitted; each given-back
//!             input (`svc.given_back`) that is a node by position: live again
//!
//! Go keeps append-only events and takes the latest (lookup.go:33-65, :106-176); on a chain without
//! rejections the answers are the same (PP-3). Go has no root entry before the genesis is first spent;
//! here the genesis output is the root frontier until then (PP-2). Go reads a name output's
//! inscription; this reads the name from the child node (the same text on every mint the covenant
//! made).
//!
//! Reads (read rows, any method; JSON as Go's Fiber routes answer, routes.go:34-151):
//!   /opns/origin/<name>  200 {"name","outpoint":"<txid>.<vout>"} | 404 {"error":"Name not registered"}
//!   /opns/mine/<name>    200 {"outpoint":"<txid>.<vout>","domain"} | 404 {"error":"No outpoint found"}
//!                        (the name taken, or no node on its path)
//!   /opns/origins        body: a JSON array of outpoint strings (`<txid>_<vout>` or `<txid>.<vout>`)
//!                        → 200 {"<txid>.<vout>": true, …} for those this overlay admitted (its fact
//!                        `<app>/topic/output/<txid>.<vout>`, latest not `reverted`; PP-10)
//!   an empty name: 400 {"error":"Missing name"}; a name with a `/`: 404 {"error":"Not found"}.
//!   A name with a character outside `[-0-9a-z]` is read as absent (no fact of it can exist).
//! BRC-24 (`/opns/lookup`, the engine's row): `{type: "origin", name}` → the name output;
//! `{type: "mine", name}` → the frontier node; output-lists, each output with its BEEF (PP-6: skein has
//! no "formula" answer; the BEEF is the lookup contract's, built from the node). Anything else: BadQuery.
const std = @import("std");
const c = @import("chain");
const lookup = @import("lookup");
const contract = @import("contract.zig");
const sk = @import("overlay_sk");

const Value = c.cbor.Value;
const Entry = c.cbor.Entry;
const Allocator = std.mem.Allocator;
const Service = lookup.Service;
const eql = std.mem.eql;

pub const service_name = "ls_opns";

pub const spec: lookup.Spec = .{
    .answer = answer,
    .admitted = admitted,
    .spent = spent,
    .rejected = rejected,
};

/// An outpoint a fact names.
pub const Outpoint = struct { txid: [32]u8, vout: u32 };

/// Whether `text` is all the covenant's characters (`-`, `0-9`, `a-z`; opns.ts:93-104).
fn covenantText(text: []const u8) bool {
    for (text) |ch| switch (ch) {
        '-', '0'...'9', 'a'...'z' => {},
        else => return false,
    };
    return true;
}

/// The fact name of `domain`'s node: `<app>/ls_opns/root` for "", else `<app>/ls_opns/node/<domain>`.
pub fn nodeName(a: Allocator, app: []const u8, domain: []const u8) ![]const u8 {
    if (domain.len == 0) return std.fmt.allocPrint(a, "{s}/ls_opns/root", .{app});
    return std.fmt.allocPrint(a, "{s}/ls_opns/node/{s}", .{ app, domain });
}

/// The fact name of `name`: `<app>/ls_opns/name/<name>`.
pub fn nameName(a: Allocator, app: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/ls_opns/name/{s}", .{ app, name });
}

fn emitAt(a: Allocator, svc: *Service, name: []const u8, op: Outpoint, state: []const u8) !void {
    try svc.emit(.{ .map = try a.dupe(Entry, &.{
        .{ .key = "event", .value = .{ .text = name } },
        .{ .key = "txid", .value = .{ .text = try a.dupe(u8, &c.header.toHex(op.txid)) } },
        .{ .key = "vout", .value = .{ .uint = op.vout } },
        .{ .key = "state", .value = .{ .text = state } },
    }) });
}

/// A fact's latest record read back: the outpoint it names and its state; null when there is none.
const Latest = struct { op: Outpoint, state: []const u8 };

fn latestAt(svc: *Service, name: []const u8) !?Latest {
    const r = (try svc.latest(name)) orelse return null;
    const txid = c.header.fromHex(r.getText("txid") orelse return error.BadEvents) catch return error.BadEvents;
    const vout = r.getUint("vout") orelse return error.BadEvents;
    if (vout > std.math.maxInt(u32)) return error.BadEvents;
    return .{ .op = .{ .txid = txid, .vout = @intCast(vout) }, .state = r.getText("state") orelse return error.BadEvents };
}

/// Whether the latest fact of `name` names `op` in `state`.
fn latestIs(svc: *Service, name: []const u8, op: Outpoint, state: []const u8) !bool {
    const e = (try latestAt(svc, name)) orelse return false;
    return eql(u8, &e.op.txid, &op.txid) and e.op.vout == op.vout and eql(u8, e.state, state);
}

fn hasVout(outs: []const u32, v: u32) bool {
    return std.mem.indexOfScalar(u32, outs, v) != null;
}

fn admitted(a: Allocator, svc: *Service, _: []const u8, tx: lookup.Tx, outs: []const u32, _: []const u32) anyerror!void {
    if (eql(u8, &tx.txid, &contract.genesis_txid)) {
        if (hasVout(outs, contract.genesis_vout)) try emitAt(a, svc, try nodeName(a, svc.app, ""), .{ .txid = tx.txid, .vout = contract.genesis_vout }, "live");
        return;
    }
    // Not a mint (output 0 or 1 no node of the tree): nothing the covenant makes; nothing written.
    const m = contract.mint(tx.tx.outputs) orelse return;
    if (hasVout(outs, 0)) try emitAt(a, svc, try nodeName(a, svc.app, m.node), .{ .txid = tx.txid, .vout = 0 }, "live");
    if (hasVout(outs, 1)) try emitAt(a, svc, try nodeName(a, svc.app, m.child), .{ .txid = tx.txid, .vout = 1 }, "live");
    if (hasVout(outs, 2)) try emitAt(a, svc, try nameName(a, svc.app, m.child), .{ .txid = tx.txid, .vout = 2 }, "admitted");
}

/// The node domain of the output `op` by position (its transaction read from the instance's
/// blocks), or null.
fn nodeDomain(svc: *Service, op: Outpoint) !?[]const u8 {
    if (eql(u8, &op.txid, &contract.genesis_txid)) return if (op.vout == contract.genesis_vout) "" else null;
    if (op.vout > 1) return null; // output 2 and later are never nodes: their transaction is not read
    const src = try svc.tx(&c.store.hashCid(.tx, op.txid));
    return contract.nodeAt(op.txid, src.tx.outputs, op.vout);
}

fn spent(a: Allocator, svc: *Service, _: []const u8, op: lookup.Outpoint, _: lookup.Tx) anyerror!void {
    const o: Outpoint = .{ .txid = op.txid, .vout = op.vout };
    const domain = (try nodeDomain(svc, o)) orelse return;
    const n = try nodeName(a, svc.app, domain);
    if (try latestIs(svc, n, o, "live")) try emitAt(a, svc, n, o, "spent");
}

fn rejected(a: Allocator, svc: *Service, _: []const u8, tx: lookup.Tx) anyerror!void {
    for ([_]u32{ 0, 1 }) |vout| {
        const domain = contract.nodeAt(tx.txid, tx.tx.outputs, vout) orelse continue;
        const n = try nodeName(a, svc.app, domain);
        const o: Outpoint = .{ .txid = tx.txid, .vout = vout };
        if (try latestIs(svc, n, o, "live")) try emitAt(a, svc, n, o, "reverted");
    }
    if (!eql(u8, &tx.txid, &contract.genesis_txid)) if (contract.mint(tx.tx.outputs)) |m| {
        const n = try nameName(a, svc.app, m.child);
        const o: Outpoint = .{ .txid = tx.txid, .vout = 2 };
        if (try latestIs(svc, n, o, "admitted")) try emitAt(a, svc, n, o, "reverted");
    };
    for (svc.given_back orelse &.{}) |i| {
        if (i >= tx.tx.inputs.len) continue;
        const po = tx.tx.inputs[i].previous_outpoint;
        const o: Outpoint = .{ .txid = po.txid.bytes, .vout = po.index };
        const domain = (try nodeDomain(svc, o)) orelse continue;
        try emitAt(a, svc, try nodeName(a, svc.app, domain), o, "live");
    }
}

/// The name output of `name`, or null (Go's `Origin`): the latest fact of the name, admitted.
pub fn origin(a: Allocator, svc: *Service, name: []const u8) !?Outpoint {
    if (name.len == 0 or !covenantText(name)) return null;
    const e = (try latestAt(svc, try nameName(a, svc.app, name))) orelse return null;
    return if (eql(u8, e.state, "admitted")) e.op else null;
}

/// The live node of `domain`, or null.
pub fn liveNode(a: Allocator, svc: *Service, domain: []const u8) !?Outpoint {
    if (!covenantText(domain)) return null;
    const e = (try latestAt(svc, try nodeName(a, svc.app, domain))) orelse return null;
    return if (eql(u8, e.state, "live")) e.op else null;
}

/// The mining frontier of `name` (Go's `Mine`, lookup.go:145-176): null when a node of `name` itself
/// is live (taken); else the live node of its longest proper prefix, down to the root "", or null.
pub const Frontier = struct { outpoint: Outpoint, domain: []const u8 };

pub fn frontier(a: Allocator, svc: *Service, name: []const u8) !?Frontier {
    if (try liveNode(a, svc, name) != null) return null;
    var n = name.len;
    while (n > 0) {
        n -= 1;
        if (try liveNode(a, svc, name[0..n])) |o| return .{ .outpoint = o, .domain = name[0..n] };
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
    return .{ .name = "OpNS", .short_description = "OpNS: a name's origin and the mining frontier", .version = "0.2.0" };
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
    var svc: Service = .{ .arena = a, .store = sk.store(), .name = service_name, .kernel = ReadKernel.kernel, .app = app };
    // A read row's handler answers {status, type, body} itself. These reads read only the
    // instance's own facts (no node, no chain state).
    try sk.answer(a, try route(a, &svc, req));
}

/// A call: fn "origin", "mine", "origins" (the read rows), else the lookup contract's (fn "lookup",
/// the hooks, "metadata", "documentation", "beat").
pub fn main() u8 {
    const rc = sk.main("opns-lookup", run);
    if (delegate) return lookup.main(spec);
    return rc;
}
