//! handles: the registration of an OpNS name as a handle of this site (skein next). The owner publishes the
//! name's profile on chain (its identity key and this site's domain, signed: the opns app's bind.zig),
//! and one unsigned request naming that output has the instance host the key and certify the handle.
//! Everything a registration rests on is read from facts; the request states nothing but the output.
//!
//! The rows (etc/app.json; the image's own at the root, image/etc/apps.json):
//!
//!   POST /handles/register   request, anyone, door handles.noHeaders, check handles.registrable → class register
//!   GET  /.well-known/metanet-handles/resolve   (the image's row) read, anyone → resolve   (BRC-169 5.2, 5.3)
//!   GET  /manifest.json                         (the image's row) read, anyone → manifest  (BRC-169 5.1)
//!
//! The facts, both stated by the registration's last step, together or not at all:
//!
//!   handles/key/<key hex>   THE KEY (33 bytes, the type key.zig) while the key is hosted here, ZEROS (the
//!                           zero hash) when it is not: as `chain/tx/<txid>` is the transaction or zeros. A
//!                           reader takes zeros as "not hosted", like no fact at all. Stated when the key
//!                           is not hosted already. Nothing states zeros yet. The messagebox reads it
//!                           (config.messagebox.hosted = "handles/key").
//!   handles/cert/<name>     the name's handle certificate, the readable copy `resolve` answers: {type,
//!                           serialNumber, subject, certifier, revocationOutpoint, fields, signature}. Its
//!                           subject is the key; its revocation outpoint is the published output.
//!
//! THE RULE (`decide`), asked by the check and again by both of the class's steps, each over what it reads:
//! the body names an output (400); a name's output, admitted in the topic (404, `opns.profile.published`);
//! where the name is now (409, `opns.lookup.lookup`); publishing a valid profile (422); for this site's
//! domain, whatever the case (422). No other refusal.
//!
//! The class: `start` decides, answers a certificate already stated for this output again, else draws and
//! launches the four signing threads (issue.zig) and waits, stating nothing. `finish` checks both signed
//! copies, decides AGAIN (a name that moved on during the signing answers 409, nothing stated), states the
//! facts and answers the wallet's copy, {certificate, keyringForSubject}. A failed key operation fails the
//! thread: no facts.
//!
//! The configuration, `config.handles`: `domain` (required: no default), `origin` (default
//! https://<domain>), `messagebox` (default <origin>/messagebox), `name`, `note`, `icon` (the manifest's).
const std = @import("std");
const cbor = @import("cbor");
const sk = @import("sk");
const app = @import("app");
const dagjson = @import("dagjson");
const signer = @import("signer");
const key_type = @import("key_type");
pub const issue = @import("issue.zig");

const Value = cbor.Value;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const NAME = "handles";
pub const KEY_FACT = NAME ++ "/key/";
pub const CERT_FACT = NAME ++ "/cert/";

pub const HANDLES_VERSION = "1.0";
/// BRC-169 5.4: how long a resolution may be cached (s).
pub const RESOLUTION_TTL = 300;
pub const RESOLVE_PATH = "/.well-known/metanet-handles/resolve";
/// The page's manifest, in the opns app's install (the image's `www`).
pub const PAGE_MANIFEST = "opns/app/www/manifest.json";

pub fn main() u8 {
    return sk.program(spec);
}

pub const spec = .{
    .classes = .{ .register = sk.Class(Register, .{ .start = start, .finish = finish }) },
    .functions = .{ .registrable = registrable, .noHeaders = sk.doors.noHeaders, .resolve = resolve, .manifest = manifest },
};

// ---------------------------------------------------------------- configuration

pub const Config = struct {
    domain: []const u8,
    origin: []const u8,
    messagebox: []const u8,
    name: ?[]const u8 = null,
    note: ?[]const u8 = null,
    icon: ?[]const u8 = null,
};

/// `config.handles` of the installed manifest, through any context.
fn config(c: anytype) !Config {
    return configFrom(c.a, try app.manifestOf(c, NAME));
}

pub fn configFrom(a: Allocator, record: Value) !Config {
    const all: Value = record.get("config") orelse .null;
    const h: Value = all.get(NAME) orelse .null;
    const domain = try std.ascii.allocLowerString(a, nonEmpty(h.get("domain")) orelse return sk.report("handles: config.handles.domain is not set"));
    const origin = std.mem.trimEnd(u8, nonEmpty(h.get("origin")) orelse try std.fmt.allocPrint(a, "https://{s}", .{domain}), "/");
    return .{
        .domain = domain,
        .origin = origin,
        .messagebox = std.mem.trimEnd(u8, nonEmpty(h.get("messagebox")) orelse try std.fmt.allocPrint(a, "{s}/messagebox", .{origin}), "/"),
        .name = nonEmpty(h.get("name")),
        .note = nonEmpty(h.get("note")),
        .icon = nonEmpty(h.get("icon")),
    };
}

fn nonEmpty(v: ?Value) ?[]const u8 {
    const s = Value.str(v) orelse return null;
    return if (s.len == 0) null else s;
}

// ---------------------------------------------------------------- facts

pub fn keyName(a: Allocator, key: [33]u8) ![]u8 {
    return std.fmt.allocPrint(a, KEY_FACT ++ "{x}", .{key[0..]});
}

pub fn certName(a: Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, CERT_FACT ++ "{s}", .{name});
}

/// Every statement of `name`, oldest first; only the latest with `latest`.
fn rowsOf(c: anytype, name: []const u8, latest: bool) ![]const Value {
    var q = cbor.MapBuilder.init(c.a);
    try q.put("name", cbor.string(name));
    if (latest) try q.put("latest", .{ .bool = true });
    const rows = try c.facts(q.value());
    return if (rows == .array) rows.array else &.{};
}

/// Whether `key` is hosted: its fact is stated and its latest statement is not zeros.
fn isHosted(c: anytype, key: [33]u8) !bool {
    const rows = try rowsOf(c, try keyName(c.a, key), true);
    if (rows.len == 0) return false;
    const id = sk.Id.fromValue(rows[rows.len - 1].get("id")) orelse return sk.report("handles: a key fact's row has no ID");
    return !id.isZero();
}

/// The key hosted: its fact stated (the key, typed), unless it is already.
fn host(s: anytype, key: [33]u8) !void {
    if (try isHosted(s, key)) return;
    _ = try s.stateTyped(try keyName(s.a, key), key_type.cid, &key);
}

/// A member of a value that may be absent.
fn field(v: ?Value, key: []const u8) ?Value {
    return (v orelse return null).get(key);
}

/// The output a certificate names as its revocation outpoint.
fn outputOf(cert: Value) []const u8 {
    return Value.str(cert.get("revocationOutpoint")) orelse "";
}

// ---------------------------------------------------------------- the rule

/// What a registration is of: the name, the key its owner published, the output.
pub const Published = struct { name: []const u8, key: [33]u8, output: issue.Outpoint };

pub const Decision = union(enum) { ok: Published, refused: sk.Refuse };

fn no(status: u16, code: []const u8, reason: []const u8) Decision {
    return .{ .refused = .{ .status = status, .code = code, .reason = reason } };
}

/// `<64 hex>.<vout>` (the txid in display order, either case), or null.
pub fn parseOutpoint(text: []const u8) ?issue.Outpoint {
    if (text.len < 66 or text[64] != '.') return null;
    var o: issue.Outpoint = .{};
    _ = std.fmt.hexToBytes(&o.txid, text[0..64]) catch return null;
    for (text[65..]) |ch| if (!std.ascii.isDigit(ch)) return null;
    o.index = std.fmt.parseInt(u32, text[65..], 10) catch return null;
    return o;
}

/// The output a request's body names: JSON {outpoint}.
pub fn bodyOutpoint(a: Allocator, body: []const u8) !?issue.Outpoint {
    const b = dagjson.decode(a, body) catch |e| return if (e == error.OutOfMemory) e else null;
    if (b != .map) return null;
    return parseOutpoint(Value.str(b.get("outpoint")) orelse return null);
}

/// The one rule (the header), over what the context reads: the called functions' reads included, each is
/// a condition of the write.
pub fn decide(c: anytype, cfg: Config, output: ?issue.Outpoint) !Decision {
    const a = c.a;
    const at = output orelse return no(400, "ERR_INVALID_REGISTRATION", "want {\"outpoint\": \"<txid hex>.<vout>\"}");
    const text = try issue.outpointText(a, at);
    var arg = cbor.MapBuilder.init(a);
    try arg.put("outpoint", cbor.string(text));
    const published = try c.call("opns.profile.published", arg.value());
    if (published == .null) return no(404, "ERR_NOT_ADMITTED", try std.fmt.allocPrint(a, "no name is at {s} here: submit its transaction to the overlay first", .{text}));
    const name = Value.str(published.get("name")) orelse return sk.report("handles: opns.profile.published answered no name");
    const now = (try currentOutput(c, name)) orelse "";
    if (!eql(u8, now, text)) return no(409, "ERR_NOT_CURRENT", try std.fmt.allocPrint(a, "{s} is no longer at {s}", .{ name, text }));
    const profile = published.get("profile") orelse .null;
    if (profile == .null) return no(422, "ERR_NO_PROFILE", try std.fmt.allocPrint(a, "{s} publishes no valid profile at {s}", .{ name, text }));
    const domain = Value.str(profile.get("domain")) orelse "";
    if (!std.ascii.eqlIgnoreCase(domain, cfg.domain)) return no(422, "ERR_OTHER_DOMAIN", try std.fmt.allocPrint(a, "{s} is published for {s}; this site registers for {s}", .{ name, domain, cfg.domain }));
    const key = Value.bytesOf(profile.get("identity")) orelse "";
    if (key.len != 33) return sk.report("handles: opns.profile.published answered no identity key");
    return .{ .ok = .{ .name = name, .key = key[0..33].*, .output = at } };
}

/// Where `name` is now, `<txid hex>.<vout>`: the opns lookup's query `name`; null when it is nowhere
/// (never mined, burned).
fn currentOutput(c: anytype, name: []const u8) !?[]const u8 {
    const a = c.a;
    var q = cbor.MapBuilder.init(a);
    try q.put("type", cbor.string("name"));
    try q.put("name", cbor.string(name));
    var arg = cbor.MapBuilder.init(a);
    try arg.put("service", cbor.string("ls_opns"));
    try arg.put("query", q.value());
    const ans = try c.call("opns.lookup.lookup", arg.value());
    const outs = ans.get("outputs") orelse return sk.report("handles: opns.lookup.lookup answered no outputs");
    if (outs != .array or outs.array.len == 0) return null;
    const o = outs.array[0];
    return try std.fmt.allocPrint(a, "{s}.{d}", .{ Value.str(o.get("txid")) orelse "", Value.intOf(o.get("outputIndex")) orelse return null });
}

// ---------------------------------------------------------------- register

/// The register row's check: the rule at the admitting step; a pass hands on the output.
fn registrable(c: *sk.Check, in: sk.CheckInput) anyerror!sk.Verdict {
    return switch (try decide(c, try config(c), try bodyOutpoint(c.a, in.body))) {
        .ok => |p| .{ .pass = cbor.string(try issue.outpointText(c.a, p.output)) },
        .refused => |r| .{ .refuse = r },
    };
}

/// The class's fields: what `start` drew and for what, for `finish`.
pub const Register = struct { issue: issue.Issue };

fn start(f: *Register, in: sk.Arrival, s: *sk.Step) anyerror!sk.Next {
    const req = switch (in.kind) {
        .request => |r| r,
        else => return sk.report("register: a request row's class"),
    };
    if (req.passed.len < 1) return sk.report("register: the check handles.registrable handed on nothing");
    const text = Value.str(req.passed[0]) orelse return sk.report("register: the check handles.registrable handed on nothing");
    return begin(f, s, parseOutpoint(text));
}

/// The first step (the header), over a step's context.
pub fn begin(f: *Register, s: anytype, output: ?issue.Outpoint) !sk.Next {
    const a = s.a;
    const cfg = try config(s);
    const p = switch (try decide(s, cfg, output)) {
        .ok => |p| p,
        .refused => |r| return s.done(try r.response(a)),
    };
    if (try answeredBefore(s, p)) |ans| return s.done(ans);
    const identity = (try s.context()).self.identity orelse return sk.report("register: no identity key (context().self.identity)");
    var b: [32 * 5]u8 = undefined;
    s.random(&b);
    f.* = .{ .issue = .{ .handle = p.name, .domain = cfg.domain, .subject = p.key, .certifier = identity, .output = p.output, .draw = issue.drawOf(b) } };
    const u = try f.issue.unsigned(a);
    var ids: [4]sk.ThreadId = undefined;
    for (try issue.keyRequests(&f.issue, &u), &ids) |q, *id| id.* = try signer.launch(s, try signer.encode(a, q));
    return s.wait(&ids, "finish");
}

fn finish(f: *Register, in: sk.Arrival, s: *sk.Step) anyerror!sk.Next {
    return switch (in.kind) {
        .continuation => |c| end(f, s, c.outcomes),
        else => sk.report("register: finish runs on the four key operations' outcomes"),
    };
}

/// The last step (the header), over a step's context.
pub fn end(f: *Register, s: anytype, outcomes: []const sk.Outcome) !sk.Next {
    const a = s.a;
    const issued = switch (try f.issue.issued(a, try f.issue.unsigned(a), try issue.answersOf(a, outcomes))) {
        .ok => |x| x,
        .refused => |why| return sk.report(why),
    };
    const p = switch (try decide(s, try config(s), f.issue.output)) {
        .ok => |p| p,
        .refused => |r| return s.done(try r.response(a)),
    };
    if (try answeredBefore(s, p)) |ans| return s.done(ans);
    try host(s, p.key);
    var m = cbor.MapBuilder.init(a);
    try m.put("event", cbor.string(try certName(a, p.name)));
    for (issued.certificate.map) |e| try m.put(e.key, e.value);
    _ = try s.state(m.value());
    return s.done(try jsonAnswer(a, 200, issued.holder));
}

/// The row of the certificate stated for the output `text`, among a name's (its history, newest first).
fn certOf(rows: []const Value, text: []const u8) ?Value {
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        if (eql(u8, outputOf(rows[i].get("record") orelse .null), text)) return rows[i];
    }
    return null;
}

/// The answer of the registration that certified this output already, given again, nothing stated; null:
/// none did. One output has one certificate. The wallet's copy is in no fact: it is read from the step
/// that stated the certificate, whose client's answer it is.
fn answeredBefore(s: anytype, p: Published) !?Value {
    const a = s.a;
    const row = certOf(try rowsOf(s, try certName(a, p.name), false), try issue.outpointText(a, p.output)) orelse return null;
    const tick = Value.intOf(field(row.get("version"), "tick")) orelse return sk.report("handles: a certificate's row has no tick");
    const steps = try s.facts(try sk.stepQuery(a, @intCast(tick)));
    if (steps != .array or steps.array.len == 0) return sk.report("handles: no step at a certificate's tick");
    const client = field(steps.array[0].get("record"), "client") orelse return sk.report("handles: the step that stated a certificate answered no client");
    var m = cbor.MapBuilder.init(a);
    for ([_][]const u8{ "status", "type", "body" }) |k| try m.put(k, client.get(k));
    return m.value();
}

// ---------------------------------------------------------------- answers

fn jsonAnswer(a: Allocator, status: u16, v: Value) !Value {
    return bytesAnswer(a, status, try dagjson.encode(a, v));
}

fn bytesAnswer(a: Allocator, status: u16, body: []const u8) !Value {
    var m = cbor.MapBuilder.init(a);
    try m.put("status", cbor.int(status));
    try m.put("type", cbor.string("application/json"));
    try m.put("body", .{ .bytes = body });
    return m.value();
}

// ---------------------------------------------------------------- resolve
// The query's reading and the answers' shapes are COPIED from skein-onboard `src/main.zig` (queryParam,
// unescape, parseHandle, resolutionError).

/// BRC-169 5.3: an error answer.
fn resolutionError(a: Allocator, status: u16, code: []const u8, message: []const u8) !Value {
    var e = cbor.MapBuilder.init(a);
    try e.put("code", cbor.string(code));
    try e.put("message", cbor.string(message));
    var m = cbor.MapBuilder.init(a);
    try m.put("metanetHandles", cbor.string(HANDLES_VERSION));
    try m.put("error", e.value());
    return jsonAnswer(a, status, m.value());
}

/// One query parameter, percent-decoded as URLSearchParams decodes it ("+" a space), or null.
pub fn queryParam(a: Allocator, query: []const u8, key: []const u8) !?[]u8 {
    const q = if (query.len > 0 and query[0] == '?') query[1..] else query;
    var it = std.mem.splitScalar(u8, q, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const k = try unescape(a, pair[0 .. eq orelse pair.len]);
        if (!eql(u8, k, key)) continue;
        return try unescape(a, if (eq) |i| pair[i + 1 ..] else "");
    }
    return null;
}

fn unescape(a: Allocator, s: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '+') {
            try out.append(' ');
        } else if (c == '%' and i + 2 < s.len and std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) {
            try out.append(std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch unreachable);
            i += 2;
        } else {
            try out.append(c);
        }
    }
    return out.items;
}

/// A `handle` query (BRC-169 5.2): `[@]handle[+tag][@domain]`, any case → (handle, domain), the tag
/// dropped.
pub fn parseHandle(a: Allocator, q: []const u8, own: []const u8) !struct { handle: []const u8, domain: []const u8 } {
    const s = if (q.len > 0 and q[0] == '@') q[1..] else q;
    const at_ = std.mem.indexOfScalar(u8, s, '@');
    const h0 = s[0 .. at_ orelse s.len];
    const d = if (at_) |i| s[i + 1 ..] else own;
    const h = h0[0 .. std.mem.indexOfScalar(u8, h0, '+') orelse h0.len];
    return .{ .handle = try std.ascii.allocLowerString(a, h), .domain = try std.ascii.allocLowerString(a, d) };
}

/// The characters an OpNS name can have.
fn isName(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

fn resolve(r: *sk.Read, req: sk.Request) anyerror!Value {
    return resolution(r, req.query);
}

/// The resolution, over a read's context: of the certificates stated for the name over time, newest
/// first, the one whose revocation outpoint is where the name is now (an earlier one again when a later
/// owner's publish was rolled back); 410 when none is; 404 when none was ever stated.
pub fn resolution(c: anytype, query: []const u8) !Value {
    const a = c.a;
    const cfg = try config(c);
    const p = try parseHandle(a, (try queryParam(a, query, "handle")) orelse "", cfg.domain);
    if (!isName(p.handle)) return resolutionError(a, 400, "malformed-handle", "want ?handle=<handle>, of a-z, 0-9 and -");
    const missing = try std.fmt.allocPrint(a, "no handle {s}@{s} here", .{ p.handle, p.domain });
    if (!eql(u8, p.domain, cfg.domain)) return resolutionError(a, 404, "handle-not-found", missing);
    const rows = try rowsOf(c, try certName(a, p.handle), false);
    if (rows.len == 0) return resolutionError(a, 404, "handle-not-found", missing);
    const row = certOf(rows, (try currentOutput(c, p.handle)) orelse "") orelse
        return resolutionError(a, 410, "handle-revoked", try std.fmt.allocPrint(a, "{s}@{s} was registered, and its name has moved since", .{ p.handle, p.domain }));
    const cert = row.get("record") orelse .null;
    var m = cbor.MapBuilder.init(a);
    try m.put("metanetHandles", cbor.string(HANDLES_VERSION));
    try m.put("handle", cbor.string(p.handle));
    try m.put("domain", cbor.string(p.domain));
    try m.put("identityKey", cert.get("subject"));
    try m.put("certificate", cert);
    try m.put("messagebox", cbor.string(cfg.messagebox));
    try m.put("ttl", cbor.int(RESOLUTION_TTL));
    try m.put("revoked", .{ .bool = false });
    return jsonAnswer(a, 200, m.value());
}

// ---------------------------------------------------------------- the manifest

fn manifest(r: *sk.Read, _: sk.Request) anyerror!Value {
    return manifestAnswer(r);
}

/// The one `/manifest.json`, over a read's context: the page's file (its wallet permissions, plus the
/// signed session with this instance's key: `sessionPermission`) with
/// `metanet.trust` (the certifier: this instance's identity key) and `metanet.handles` set; those two
/// alone when the image holds no page. `domain` is no member of BRC-169's (clients ignore what they do
/// not know): the page reads there which domain a name is published for.
pub fn manifestAnswer(c: anytype) !Value {
    const a = c.a;
    const cfg = try config(c);
    const identity = (try c.context()).self.identity orelse {
        var m = cbor.MapBuilder.init(a);
        try m.put("error", cbor.string("no identity key (context().self.identity)"));
        return jsonAnswer(a, 503, m.value());
    };
    var doc: std.json.Value = .{ .object = .empty };
    var page = false;
    if (try c.read(PAGE_MANIFEST)) |bytes| {
        doc = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return sk.report("handles: the page's manifest.json is not JSON");
        if (doc != .object) return sk.report("handles: the page's manifest.json is not a JSON object");
        page = true;
    }
    const metanet = try objectIn(a, &doc.object, "metanet");
    const identity_hex = try std.fmt.allocPrint(a, "{x}", .{identity[0..]});
    if (page) try sessionPermission(a, metanet, identity_hex);
    var trust: std.json.ObjectMap = .empty;
    for ([_]struct { []const u8, ?[]const u8 }{ .{ "name", cfg.name }, .{ "note", cfg.note }, .{ "icon", cfg.icon } }) |e|
        if (e[1]) |v| try trust.put(a, e[0], .{ .string = v });
    try trust.put(a, "publicKey", .{ .string = identity_hex });
    var handles: std.json.ObjectMap = .empty;
    try handles.put(a, "version", .{ .string = HANDLES_VERSION });
    try handles.put(a, "resolve", .{ .string = try std.mem.concat(a, u8, &.{ cfg.origin, RESOLVE_PATH }) });
    try handles.put(a, "messagebox", .{ .string = cfg.messagebox });
    try handles.put(a, "domain", .{ .string = cfg.domain });
    try metanet.put(a, "trust", .{ .object = trust });
    try metanet.put(a, "handles", .{ .object = handles });
    return bytesAnswer(a, 200, try std.json.Stringify.valueAlloc(a, doc, .{ .whitespace = .indent_2 }));
}

/// The page's wallet permissions gain the one entry only this instance can write: a signed session
/// (BRC-103/104, `[2,"auth message signature"]`) with THIS instance's identity key, which the page's
/// static file cannot know. A wallet then asks for it at connect with the rest, not at the first signed
/// request to this site or to a mailbox it hosts. An entry already naming this key is left alone.
fn sessionPermission(a: Allocator, metanet: *std.json.ObjectMap, identity_hex: []const u8) !void {
    const group = try objectIn(a, metanet, "groupPermissions");
    const g = try group.getOrPut(a, "protocolPermissions");
    if (!g.found_existing or g.value_ptr.* != .array) g.value_ptr.* = .{ .array = std.json.Array.init(a) };
    for (g.value_ptr.array.items) |e| {
        if (e != .object) continue;
        const id = e.object.get("protocolID") orelse continue;
        const cp = e.object.get("counterparty") orelse continue;
        if (id != .array or id.array.items.len != 2 or id.array.items[1] != .string or cp != .string) continue;
        if (std.mem.eql(u8, id.array.items[1].string, SESSION_PROTOCOL) and std.mem.eql(u8, cp.string, identity_hex)) return;
    }
    var id = std.json.Array.init(a);
    try id.append(.{ .integer = 2 });
    try id.append(.{ .string = SESSION_PROTOCOL });
    var entry: std.json.ObjectMap = .empty;
    try entry.put(a, "protocolID", .{ .array = id });
    try entry.put(a, "counterparty", .{ .string = identity_hex });
    try entry.put(a, "description", .{ .string = "Open a signed session with this site and the mailboxes it hosts" });
    try g.value_ptr.array.append(.{ .object = entry });
}

const SESSION_PROTOCOL = "auth message signature";

/// The object at `key` in `o`, made (empty) when absent or not an object (1sat-accounts `src/main.zig`).
fn objectIn(a: Allocator, o: *std.json.ObjectMap, key: []const u8) !*std.json.ObjectMap {
    const g = try o.getOrPut(a, key);
    if (!g.found_existing or g.value_ptr.* != .object) g.value_ptr.* = .{ .object = .empty };
    return &g.value_ptr.object;
}
