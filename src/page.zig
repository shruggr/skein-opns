//! page: the 1sat.name page as the opns app's third program (skein next). A program of the step model
//! (`sk.program`) with three reads, `fn (r: *sk.Read, req: sk.Request)`, the request's fields and the
//! row that matched (`r.row`), and one request:
//!
//!   output  the outpoint route `GET /opns/output/<txid hex>.<vout>` (the app's row {kind: "read",
//!           path: "/opns/output/", prefix: true, role: "anyone", handler: "opns.page.output"}):
//!           `{"name", "origin"}` from the lookup's fact `opns/output/<outpoint>`, or 404; the work is
//!           lookup.zig's `outputAnswer`, beside the facts it reads
//!   market  `GET /opns/market` (the app's row {kind: "read", path: "/opns/market", role: "anyone",
//!           handler: "opns.page.market"}): `{"rate": n}`, the marketplace fee in basis points, 0 when
//!           never set (market.zig)
//!   setRate the class behind root's `POST /opns/market/rate` (the row {kind: "request", path:
//!           "/opns/market/rate", role: "root", door: "kernel.brc104", handler: "opns.page.setRate"}):
//!           states `opns/market/rate` (market.zig)
//!   get     the handler of the read rows that serve the page. It
//! answers the file from the app's own install, the directory at the path `opns/app`, with the SDK's
//! `files.serve` under the row's `root` (`www`), read by path through the read's context, as the
//! read's answer `{status, type, headers, body}`. The pattern of 1sat-accounts' `src/main.zig`, without
//! its manifest rewrite.
//!
//!   the app's row   {kind: "read", path: "/opns", prefix: true, role: "anyone",
//!                    handler: "opns.page.get", root: "www"}
//!   the image's     {kind: "read", path: "/", prefix: true, role: "anyone",
//!   root row         handler: "opns.page.get", root: "www"}: the page at the instance's root
//!
//! The page itself is 1sat-name's `frontend` built (`bun run build`, relative base, hash routes: a
//! deep link is the index, `files.serve` has no fallback), copied into `www` of the app's install. The
//! overlay's exact rows (`/overlay/...`) win over the root row's prefix.
//!
//! A read writes nothing, and nothing is logged. No install at `opns/app`: every path is a 404.
//! What `files.serve` answers (index, a relative 301 for a directory without its `/`, ETag, 404, 405)
//! is skein-sdk's `lib/files.zig`.
const std = @import("std");
const cbor = @import("cbor");
const sk = @import("sk");
const files = @import("files");
const opns_lookup = @import("lookup.zig");
const opns_market = @import("market.zig");

const Value = cbor.Value;

/// The directory served: the app's own install, `opns/app`.
pub const INSTALL = "opns/app";

pub fn main() u8 {
    return sk.program(.{
        .classes = .{ .setRate = sk.Class(None, .{ .start = setRate }) },
        .functions = .{ .get = get, .output = output, .market = market },
    });
}

/// The class `setRate` ends in one step: no fields.
const None = struct {};

/// Root's request: the marketplace fee's rate (market.zig `setRate`).
fn setRate(_: *None, in: sk.Arrival, s: *sk.Step) anyerror!sk.Next {
    const req = switch (in.kind) {
        .request => |r| r,
        else => return sk.report("setRate: a request row's class"),
    };
    return s.done(try opns_market.setRate(s, req.body));
}

/// The read: the marketplace fee's rate (market.zig `market`).
fn market(r: *sk.Read, _: sk.Request) anyerror!Value {
    return opns_market.market(r);
}

/// The read: the outpoint route's answer (lookup.zig `outputAnswer`).
fn output(r: *sk.Read, req: sk.Request) anyerror!Value {
    return opns_lookup.outputAnswer(r, req);
}

/// The read: the file from the app's install.
fn get(r: *sk.Read, req: sk.Request) anyerror!Value {
    return answerOf(r, req);
}

/// The answer to `req` through the read's context `c` (`a`, `row`, and `read` and `list` by path, as
/// `*sk.Read` has them).
pub fn answerOf(c: anytype, req: sk.Request) !Value {
    return files.serve(c, c.row, req, INSTALL, files.rowOptions(c.row));
}

const t = std.testing;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

fn rowOf(a: Allocator, path: []const u8) !Value {
    var r = cbor.MapBuilder.init(a);
    try r.put("kind", cbor.string("read"));
    try r.put("path", cbor.string(path));
    try r.put("prefix", .{ .bool = true });
    try r.put("role", cbor.string("anyone"));
    try r.put("handler", cbor.string("opns.page.get"));
    try r.put("root", cbor.string("www"));
    return r.value();
}

/// A read's context over a few files by path (an install's), `read` and `list` as the kernel answers.
const Stub = struct {
    a: Allocator,
    row: Value,
    files: []const [2][]const u8,
    reads: std.ArrayList([]const u8) = .empty,
    pub fn read(s: *Stub, path: []const u8) !?[]u8 {
        try s.reads.append(s.a, try s.a.dupe(u8, path));
        for (s.files) |f| if (eql(u8, f[0], path)) return try s.a.dupe(u8, f[1]);
        return null;
    }
    pub fn list(s: *Stub, dir: []const u8) !?[]sk.DirEntry {
        var out: std.ArrayList(sk.DirEntry) = .empty;
        for (s.files) |f| if (f[0].len > dir.len + 1 and std.mem.startsWith(u8, f[0], dir) and f[0][dir.len] == '/') {
            const tail = f[0][dir.len + 1 ..];
            const end = std.mem.indexOfScalar(u8, tail, '/');
            try out.append(s.a, .{ .name = tail[0 .. end orelse tail.len], .kind = if (end != null) .dir else .file, .size = f[1].len });
        };
        return if (out.items.len == 0) null else out.items;
    }
};

fn request(path: []const u8) sk.Request {
    return .{ .method = "GET", .path = path, .query = "", .headers = &.{}, .body = "", .sender = null, .passed = &.{} };
}

test "page: the files are read by path from the app's install, opns/app, under the row's root, at the root row and the app's row" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = Stub{ .a = a, .row = try rowOf(a, "/"), .files = &.{
        .{ "opns/app/www/index.html", "<p>1sat.name</p>" },
        .{ "opns/app/www/assets/a.js", "x()" },
        .{ "opns/app/etc/app.json", "{}" },
    } };
    // The page: the directory's index, under the root `www` of the install.
    const index = try answerOf(&s, request("/"));
    try t.expectEqual(@as(?i128, 200), Value.intOf(index.get("status")));
    try t.expectEqualStrings("<p>1sat.name</p>", Value.bytesOf(index.get("body")).?);
    try t.expectEqualStrings("text/html; charset=utf-8", Value.str(index.get("type")).?);
    try t.expectEqualStrings("opns/app/www", s.reads.items[0]);
    try t.expectEqualStrings("opns/app/www/index.html", s.reads.items[1]);
    // An asset by path, typed.
    const js = try answerOf(&s, request("/assets/a.js"));
    try t.expectEqual(@as(?i128, 200), Value.intOf(js.get("status")));
    try t.expectEqualStrings("x()", Value.bytesOf(js.get("body")).?);
    try t.expect(std.mem.startsWith(u8, Value.str(js.get("type")).?, "text/javascript"));
    // No such file, outside the root: 404.
    try t.expectEqual(@as(?i128, 404), Value.intOf((try answerOf(&s, request("/missing"))).get("status")));
    try t.expectEqual(@as(?i128, 404), Value.intOf((try answerOf(&s, request("/../etc/app.json"))).get("status")));
    // HEAD: the headers, no body; POST: 405.
    var hd = request("/assets/a.js");
    hd.method = "HEAD";
    const h = try answerOf(&s, hd);
    try t.expectEqual(@as(?i128, 200), Value.intOf(h.get("status")));
    try t.expectEqualStrings("", Value.bytesOf(h.get("body")).?);
    hd.method = "POST";
    try t.expectEqual(@as(?i128, 405), Value.intOf((try answerOf(&s, hd)).get("status")));
    // The app's row `/opns`: the same files under it.
    s.row = try rowOf(a, "/opns");
    try t.expectEqualStrings("x()", Value.bytesOf((try answerOf(&s, request("/opns/assets/a.js"))).get("body")).?);
    try t.expectEqualStrings("<p>1sat.name</p>", Value.bytesOf((try answerOf(&s, request("/opns/"))).get("body")).?);
    // No install: every path is a 404.
    s.files = &.{};
    try t.expectEqual(@as(?i128, 404), Value.intOf((try answerOf(&s, request("/opns/"))).get("status")));
}
