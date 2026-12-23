//! The handle certificate (BRC-52, BRC-169 section 4), issued AS THE INSTANCE: its identity key is the
//! certifier, and the four key operations (a signature over each of the two copies, each field key
//! encrypted for the subject) are signing threads through the signer app.
//!
//! COPIED from skein-onboard `src/main.zig` (next 57a1157), which keeps its own: the draw, `Issue`, the four
//! key requests, the reading of their outcomes, the certificate as JSON, base64. What differs is the
//! REVOCATION OUTPOINT: here the certificate names the output that published the profile (`Issue.output`),
//! inside the signed bytes, so the certificate is revoked when that output is spent; onboard's names none.
const std = @import("std");
const cbor = @import("cbor");
const sk = @import("sk");
const signer = @import("signer");
const bsvz = @import("bsvz");
const certs = bsvz.auth.certificates;
const ec = bsvz.primitives.ec;
const kd = bsvz.primitives.key_deriver;
const wire = signer.wire;

const Value = cbor.Value;
const Allocator = std.mem.Allocator;
const b64 = std.base64.standard;

/// BRC-169 section 4.5: base64(SHA-256("metanet-handles handle certificate v1")).
pub const HANDLE_TYPE = "XgCFdUfxEcI+3xtDjsIuSAjMl5EwzCUjsQc45ds1lC8=";

/// An output, its txid in display order (as BRC-52 signs it and as it is written).
pub const Outpoint = certs.Outpoint;

/// `<txid hex>.<vout>`.
pub fn outpointText(a: Allocator, o: Outpoint) ![]u8 {
    return std.fmt.allocPrint(a, "{x}.{d}", .{ o.txid[0..], o.index });
}

pub fn base64(a: Allocator, b: []const u8) ![]u8 {
    const out = try a.alloc(u8, b64.Encoder.calcSize(b.len));
    return @constCast(b64.Encoder.encode(out, b));
}

pub fn unbase64(a: Allocator, s: []const u8) ?[]u8 {
    const n = b64.Decoder.calcSizeForSlice(s) catch return null;
    const out = a.alloc(u8, n) catch return null;
    b64.Decoder.decode(out, s) catch return null;
    return out;
}

/// A registration's certificate: the resolver's copy (fields base64 of the plaintext) and the holder's
/// `{certificate, keyringForSubject}` (fields encrypted, the field keys encrypted for the subject),
/// both as a BRC-169 resolution carries a certificate: `{type, serialNumber, subject, certifier,
/// revocationOutpoint, fields, signature}`, the keys and the signature hex.
pub const Issued = struct { certificate: Value, holder: Value };

/// The four key operations (BRC-100 15, 15, 11, 11), in the order `finish` reads their outcomes:
/// createSignature [2, "certificate signature"], key ID the issue's, counterparty anyone, over each
/// copy's preimage digest; encrypt [2, "certificate field encryption"], key ID the field's name,
/// counterparty the subject, each field key.
pub fn keyRequests(iss: *const Issue, u: *const Issue.Unsigned) ![4]signer.Request {
    const sig: kd.Protocol = .{ .security_level = 2, .name = SIGNATURE_PROTOCOL };
    const enc: kd.Protocol = .{ .security_level = 2, .name = FIELD_PROTOCOL };
    const anyone: kd.Counterparty = .{ .type_ = .anyone, .public_key = null };
    const subject: kd.Counterparty = .{ .type_ = .other, .public_key = try ec.PublicKey.fromSec1(&iss.subject) };
    var d: [2][32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(u.plain_preimage, &d[0], .{});
    std.crypto.hash.sha2.Sha256.hash(u.holder_preimage, &d[1], .{});
    return .{
        wire.signDigest(sig, &u.key_id, anyone, d[0]),
        wire.signDigest(sig, &u.key_id, anyone, d[1]),
        wire.withData(.encrypt, enc, FIELD_NAMES[0], subject, &iss.draw.keys[0]),
        wire.withData(.encrypt, enc, FIELD_NAMES[1], subject, &iss.draw.keys[1]),
    };
}

/// The four key operations' answers: the two copies' signatures (the resolver's, the holder's), and
/// each field key encrypted for the subject (FIELD_NAMES order).
pub const Answers = struct { signatures: [2]bsvz.crypto.DerSignature, keyring: [2][]const u8 };

/// The four outcomes, in keyRequests' order, as answers; a failed one fails the thread with the
/// wallet's message.
pub fn answersOf(a: Allocator, outs: []const sk.Outcome) !Answers {
    if (outs.len != 4) return sk.report("register: want four outcomes");
    var ans: Answers = undefined;
    for (0..2) |i| ans.signatures[i] = wire.signatureOf(try keyBody(a, outs[i])) catch return sk.report("register: a signature answer is not a DER signature");
    for (0..2) |i| ans.keyring[i] = try keyBody(a, outs[2 + i]);
    return ans;
}

/// A key operation's answer bytes, or the thread fails with the wallet's message.
fn keyBody(a: Allocator, o: sk.Outcome) ![]const u8 {
    return switch (signer.outcome(o)) {
        .ok => |x| x.body,
        .failed => |m| sk.report(try std.fmt.allocPrint(a, "register: a key operation failed: {s}", .{m})),
    };
}

/// The four key operations' purposes (the names this app is approved for: `2/<protocol>`).
pub const SIGNATURE_PROTOCOL = "certificate signature";
pub const FIELD_PROTOCOL = "certificate field encryption";
/// The certificate's fields, in their serialised order (by name); the draw's keys and IVs follow it.
pub const FIELD_NAMES = [2][]const u8{ "domain", "handle" };

/// What a registration draws from its first step's randomness (the kernel's, repeatable from the
/// log): the serial number, and for each field its key and IV. Carried in the thread's fields to
/// `finish`, never drawn again.
pub const Draw = struct { serial: [32]u8, keys: [2][32]u8, ivs: [2][32]u8 };

pub fn drawOf(b: [32 * 5]u8) Draw {
    return .{ .serial = b[0..32].*, .keys = .{ b[32..64].*, b[64..96].* }, .ivs = .{ b[96..128].*, b[128..160].* } };
}

/// One certificate to issue: the handle and domain, the subject, the certifier (the instance's
/// identity key), the published output (the revocation outpoint) and the draw.
pub const Issue = struct {
    handle: []const u8,
    domain: []const u8,
    subject: [33]u8,
    certifier: [33]u8,
    output: Outpoint,
    draw: Draw,

    /// The plaintexts, in FIELD_NAMES order.
    fn plaintexts(self: Issue) [2][]const u8 {
        return .{ self.domain, self.handle };
    }

    /// The resolver's copy's fields: base64 of each plaintext.
    pub fn plainFields(self: Issue, a: Allocator) ![]certs.Field {
        const fs = try a.alloc(certs.Field, 2);
        for (FIELD_NAMES, self.plaintexts(), 0..) |name, text, i| fs[i] = .{ .name = name, .value = try base64(a, text) };
        return fs;
    }

    /// The holder's copy's fields: base64 of each plaintext encrypted with its field key and IV.
    pub fn holderFields(self: Issue, a: Allocator) ![]certs.Field {
        const fs = try a.alloc(certs.Field, 2);
        for (FIELD_NAMES, self.plaintexts(), 0..) |name, text, i|
            fs[i] = .{ .name = name, .value = try base64(a, try certs.encryptField(a, self.draw.keys[i], self.draw.ivs[i], text)) };
        return fs;
    }

    pub fn certificate(self: Issue, fields: []const certs.Field, signature: ?[]const u8) certs.Certificate {
        return .{ .type_ = handleType(), .serial_number = self.draw.serial, .subject = self.subject, .certifier = self.certifier, .revocation_outpoint = self.output, .fields = fields, .signature = signature };
    }

    pub const Unsigned = struct {
        plain: []const certs.Field,
        holder: []const certs.Field,
        key_id: [certs.signature_key_id_len]u8,
        plain_preimage: []const u8,
        holder_preimage: []const u8,
    };

    /// Both copies unsigned: their fields, the signature key ID and what the certifier signs.
    pub fn unsigned(self: Issue, a: Allocator) !Unsigned {
        const plain = try self.plainFields(a);
        const holder = try self.holderFields(a);
        var u = Unsigned{ .plain = plain, .holder = holder, .key_id = undefined, .plain_preimage = undefined, .holder_preimage = undefined };
        _ = self.certificate(plain, null).signatureKeyId(&u.key_id);
        u.plain_preimage = try self.certificate(plain, null).toBinaryAlloc(a, false);
        u.holder_preimage = try self.certificate(holder, null).toBinaryAlloc(a, false);
        return u;
    }

    /// Both copies from the four answers, each checked against the certifier (the instance's
    /// identity key) as anyone checks a certificate (bsvz's Certificate.verify): refused when one
    /// does not verify.
    pub fn issued(self: Issue, a: Allocator, u: Unsigned, ans: Answers) !union(enum) { ok: Issued, refused: []const u8 } {
        const plain = self.certificate(u.plain, ans.signatures[0].asSlice());
        const held = self.certificate(u.holder, ans.signatures[1].asSlice());
        for ([_]certs.Certificate{ plain, held }, 0..) |c, i| if (!try c.verify(a))
            return .{ .refused = try std.fmt.allocPrint(a, "register: the {s} copy's signature does not verify against the instance's key", .{if (i == 0) "resolver's" else "holder's"}) };
        var ring = cbor.MapBuilder.init(a);
        for (FIELD_NAMES, ans.keyring) |name, k| try ring.put(name, cbor.string(try base64(a, k)));
        var holder = cbor.MapBuilder.init(a);
        try holder.put("certificate", try certValue(a, held));
        try holder.put("keyringForSubject", ring.value());
        return .{ .ok = .{ .certificate = try certValue(a, plain), .holder = holder.value() } };
    }
};

/// The handle certificate type's 32 bytes (HANDLE_TYPE).
pub fn handleType() [32]u8 {
    var t: [32]u8 = undefined;
    b64.Decoder.decode(&t, HANDLE_TYPE) catch unreachable;
    return t;
}

/// A certificate as a BRC-169 resolution carries it: {type, serialNumber, subject, certifier,
/// revocationOutpoint, fields, signature}, the keys and the signature hex.
pub fn certValue(a: Allocator, c: certs.Certificate) !Value {
    var fs = cbor.MapBuilder.init(a);
    for (c.fields) |f| try fs.put(f.name, cbor.string(f.value));
    var m = cbor.MapBuilder.init(a);
    try m.put("type", cbor.string(HANDLE_TYPE));
    try m.put("serialNumber", cbor.string(try base64(a, &c.serial_number)));
    try m.put("subject", cbor.string(try std.fmt.allocPrint(a, "{x}", .{c.subject[0..]})));
    try m.put("certifier", cbor.string(try std.fmt.allocPrint(a, "{x}", .{c.certifier[0..]})));
    try m.put("revocationOutpoint", cbor.string(try outpointText(a, c.revocation_outpoint)));
    try m.put("fields", fs.value());
    try m.put("signature", cbor.string(try std.fmt.allocPrint(a, "{x}", .{c.signature orelse ""})));
    return m.value();
}
