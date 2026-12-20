// skein-opns: the OpNS app `opns` on skein next — a topic manager (`tm_opns`) and a lookup service
// (`ls_opns`) the overlay app runs, built on skein-overlay's modules `topic` and `lookup` (the pattern
// of skein-overlay's test app `test/guest`), and the page (`page`, a read serving the app's `www`). Zig 0.16.0, wasm32-wasi. skein-overlay is a path dependency
// on the local skein-overlay `next` worktree while `next` is local; the SDK comes through it.
//
//   zig build         → zig-out/bin/{topic,lookup,page}.wasm (the app's programs)
//   zig build bin     the same, written to bin/*.wasm (committed; the build is reproducible)
//   zig build test    natively: the decoder, the topic, the lookup, the page, the manifest, over the mainnet
//                     fixtures in src/fixtures/opns
//   zig build dist    zig-out/dist/opns/: etc/app.json and the committed bin/*.wasm, the clean install
//                     folder an image's etc/apps.json can name
const std = @import("std");

/// The app's programs: name and root source (etc/app.json `programs`).
const programs = [_][2][]const u8{
    .{ "topic", "src/topic.zig" },
    .{ "lookup", "src/lookup.zig" },
    .{ "page", "src/page.zig" },
};

/// The modules a program or the tests import, for one target. The SDK is asked for with the SAME
/// arguments skein-overlay asks for it with (its build.zig `mods`), so there is one SDK instance and
/// the `topic` / `lookup` modules' cbor values are this app's.
fn imports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) [7]std.Build.Module.Import {
    const ov = b.dependency("skein_overlay", .{ .target = target, .optimize = optimize });
    const sdk = ov.builder.dependency("skein_sdk", .{ .target = target, .optimize = optimize, .wallet = false, .chain = true });
    return .{
        .{ .name = "topic", .module = ov.module("topic") },
        .{ .name = "lookup", .module = ov.module("lookup") },
        .{ .name = "cbor", .module = sdk.module("cbor") },
        .{ .name = "sk", .module = sdk.module("sk") },
        .{ .name = "chain", .module = sdk.module("chain") },
        .{ .name = "inscription", .module = sdk.module("inscription") },
        .{ .name = "files", .module = sdk.module("files") },
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    const wasi = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const wimports = imports(b, wasi, .ReleaseSafe);
    const bin = b.addUpdateSourceFiles();
    const dist = b.step("dist", "zig-out/dist/opns/: etc/app.json and the committed bin/*.wasm, the clean install folder");
    dist.dependOn(&b.addInstallFile(b.path("etc/app.json"), "dist/opns/etc/app.json").step);
    for (programs) |p| {
        const exe = b.addExecutable(.{
            .name = p[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(p[1]),
                .target = wasi,
                .optimize = .ReleaseSafe,
                .strip = true,
                .imports = &wimports,
            }),
        });
        b.installArtifact(exe);
        bin.addCopyFileToSource(exe.getEmittedBin(), b.fmt("bin/{s}.wasm", .{p[0]}));
        dist.dependOn(&b.addInstallFile(b.path(b.fmt("bin/{s}.wasm", .{p[0]})), b.fmt("dist/opns/bin/{s}.wasm", .{p[0]})).step);
    }
    b.step("bin", "write the app's programs into the tree: bin/{topic,lookup,page}.wasm").dependOn(&bin.step);

    const nimports = imports(b, target, .Debug);
    const test_mod = b.createModule(.{
        .root_source_file = b.path("test.zig"),
        .target = target,
        .optimize = .Debug,
        .imports = &nimports,
    });
    const tests = b.addTest(.{ .root_module = test_mod });
    const trun = b.addRunArtifact(tests);
    trun.setCwd(b.path(".")); // the fixtures are read from src/fixtures/opns
    b.step("test", "natively: the decoder, the topic, the lookup, the page, the manifest").dependOn(&trun.step);
}
