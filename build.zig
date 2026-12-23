// skein-opns: the OpNS app `opns` on skein next — a topic manager (`tm_opns`) and a lookup service
// (`ls_opns`) the overlay app runs, built on skein-overlay's modules `topic` and `lookup` (the pattern
// of skein-overlay's test app `test/guest`), the page (`page`, a read serving the app's `www`) and the
// published profile (`profile`, a call function) — and, in `handles/`, the app `handles` (the registration
// of a name) with its type module `key`. Zig 0.16.0, wasm32-wasi. skein-overlay is a path dependency
// on the local skein-overlay `next` worktree while `next` is local; the SDK comes through it.
//
//   zig build         → zig-out/bin/{topic,lookup,page,profile,handles,key}.wasm
//   zig build bin     the same, written to bin/*.wasm and handles/bin/*.wasm (committed; the build is
//                     reproducible)
//   zig build test    natively: opns (the decoder, the topic, the lookup, the page, the profile, the
//                     manifest, over the mainnet fixtures in src/fixtures/opns) and handles
//   zig build dist    zig-out/dist/opns/ and zig-out/dist/handles/: each app's etc/app.json and its
//                     committed bin/*.wasm, the clean install folders an image's etc/apps.json can name
const std = @import("std");

/// An app's programs: the install folder in this tree ("" the root), and each program's name and root
/// source (its etc/app.json `programs`; `key` is a type module, its `types`).
const App = struct { name: []const u8, dir: []const u8, programs: []const [2][]const u8 };
const apps = [_]App{
    .{ .name = "opns", .dir = "", .programs = &.{
        .{ "topic", "src/topic.zig" },
        .{ "lookup", "src/lookup.zig" },
        .{ "page", "src/page.zig" },
        .{ "profile", "src/profile.zig" },
    } },
    .{ .name = "handles", .dir = "handles/", .programs = &.{
        .{ "handles", "handles/src/main.zig" },
        .{ "key", "handles/src/key.zig" },
    } },
};

const Imports = struct { sdk: *std.Build.Dependency, list: []const std.Build.Module.Import };

/// The modules a program or the tests import, for one target. The SDK is asked for with the SAME
/// arguments skein-overlay asks for it with (its build.zig `mods`), so there is one SDK instance and
/// the `topic` / `lookup` modules' cbor values are this app's.
fn imports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Imports {
    const ov = b.dependency("skein_overlay", .{ .target = target, .optimize = optimize });
    const sdk = ov.builder.dependency("skein_sdk", .{ .target = target, .optimize = optimize, .wallet = false, .chain = true });
    var list: std.ArrayList(std.Build.Module.Import) = .empty;
    for ([_][]const u8{ "topic", "lookup" }) |n| list.append(b.allocator, .{ .name = n, .module = ov.module(n) }) catch @panic("OOM");
    for ([_][]const u8{ "cbor", "sk", "chain", "inscription", "files", "app", "dagjson", "signer", "types", "bsvz" }) |n|
        list.append(b.allocator, .{ .name = n, .module = sdk.module(n) }) catch @panic("OOM");
    return .{ .sdk = sdk, .list = list.items };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    const wasi = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const w = imports(b, wasi, .ReleaseSafe);
    const bin = b.addUpdateSourceFiles();
    const dist = b.step("dist", "zig-out/dist/{opns,handles}/: each app's etc/app.json and its committed bin/*.wasm, the clean install folders");

    // The type module `key` first: its hash is its name (the raw CID of its bytes: skein-sdk
    // types/name.zig), which the program `handles` states its key fact with.
    const key = program(b, wasi, w.list, "key", "handles/src/key.zig");
    const namer = b.addExecutable(.{ .name = "type_name", .root_module = b.createModule(.{
        .root_source_file = w.sdk.path("types/name.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{.{ .name = "cid", .module = imports(b, b.graph.host, .Debug).sdk.module("cid") }},
    }) });
    const named = b.addRunArtifact(namer);
    named.addFileArg(key.getEmittedBin());
    const key_name = named.addOutputFileArg("key_type.zig");

    for (apps) |app| {
        dist.dependOn(&b.addInstallFile(b.path(b.fmt("{s}etc/app.json", .{app.dir})), b.fmt("dist/{s}/etc/app.json", .{app.name})).step);
        for (app.programs) |p| {
            const exe = if (std.mem.eql(u8, p[0], "key")) key else program(b, wasi, w.list, p[0], p[1]);
            if (std.mem.eql(u8, p[0], "handles")) exe.root_module.addAnonymousImport("key_type", .{ .root_source_file = key_name });
            b.installArtifact(exe);
            const file = b.fmt("{s}bin/{s}.wasm", .{ app.dir, p[0] });
            bin.addCopyFileToSource(exe.getEmittedBin(), file);
            dist.dependOn(&b.addInstallFile(b.path(file), b.fmt("dist/{s}/bin/{s}.wasm", .{ app.name, p[0] })).step);
        }
    }
    b.step("bin", "write the apps' programs into the tree: bin/*.wasm, handles/bin/*.wasm").dependOn(&bin.step);

    const n = imports(b, target, .Debug);
    const step = b.step("test", "natively: opns (the decoder, the topic, the lookup, the page, the profile, the manifest) and handles");
    for ([_][]const u8{ "test.zig", "handles/test.zig" }) |root| {
        const m = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = .Debug, .imports = n.list });
        m.addAnonymousImport("key_type", .{ .root_source_file = key_name });
        const run = b.addRunArtifact(b.addTest(.{ .root_module = m }));
        run.setCwd(b.path(".")); // the fixtures are read from src/fixtures/opns
        step.dependOn(&run.step);
    }
}

fn program(b: *std.Build, wasi: std.Build.ResolvedTarget, list: []const std.Build.Module.Import, name: []const u8, root: []const u8) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
        .root_source_file = b.path(root),
        .target = wasi,
        .optimize = .ReleaseSafe,
        .strip = true,
        .imports = list,
    }) });
}
