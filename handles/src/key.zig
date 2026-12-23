//! The KEY type (a type module, skein-sdk `lib/types.zig`): what the fact `handles/key/<key hex>` is stated
//! with (`stateTyped`), so that its content is the key itself, as `chain/tx/<txid>` is the transaction
//! itself. `state` takes only a map (it carries the fact's name); a typed fact's content is what its type
//! maps the bytes to.
//!
//!   map      33 bytes, a compressed public key → the stored form, the same bytes; no blocks. Else
//!            refused (400 ERR_KEY).
//!   hydrate  the stored form → the bytes, the object the same bytes; no ids.
//!
//! ZEROS (the key is not hosted) are no body of this type: they are the zero hash, stated with
//! `stateId(name, Id.zero(.dag_cbor))` as the chain app states a rejected transaction's zeros.
const std = @import("std");
const cbor = @import("cbor");
const sk = @import("sk");
const types = @import("types");

const Value = cbor.Value;
const Allocator = std.mem.Allocator;

pub fn main() u8 {
    return types.module(.{ .map = map, .hydrate = hydrate });
}

pub fn map(_: Allocator, body: []const u8, _: []const sk.Header) anyerror!types.Mapped {
    if (!sk.isKey(body)) return .{ .refuse = .{ .status = 400, .code = "ERR_KEY", .description = "not a compressed public key (33 bytes)" } };
    return .{ .stored = .{ .stored = .{ .bytes = body }, .blocks = &.{} } };
}

pub fn hydrate(_: Allocator, stored: Value, _: []const types.Block) anyerror!types.Hydrated {
    const key = Value.bytesOf(stored) orelse return sk.report("key: the stored form is not bytes");
    return .{ .bytes = key, .object = stored, .ids = &.{} };
}
