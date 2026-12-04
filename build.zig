// skein-opns: the OpNS overlay app on skein next (plans/opns-overlay/plan-opns-app-2.md). Zig 0.16.0,
// wasm32-wasi, over skein-overlay's topic and lookup contracts (a path dependency on the local
// skein-overlay `next` worktree while `next` is local; the SDK comes through it).
//
//   zig build         → zig-out/bin/*.wasm (the app's programs)
//   zig build bin     the same, written to bin/*.wasm (committed); and bin/overlay.wasm, the engine,
//                     copied from the skein_overlay dependency's committed bin/overlay.wasm (as
//                     skein-amm's `bin` step does)
//   zig build test    natively: the decoder, the topic, the lookup, the manifest; and that
//                     bin/overlay.wasm is skein-overlay's committed engine (the copy is not stale)
//   zig build dist    zig-out/dist/opns/: the app as a host installs it (etc/app.json and the
//                     committed bin/*.wasm, nothing else): a clean folder an image's
//                     etc/apps.json can name (the Go host hashes every file of an install entry
//                     and refuses a symbolic link in it, so a working tree is not one)
const std = @import("std");

/// The modules a program or the tests import, for one target.
fn imports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) [7]std.Build.Module.Import {
    const ov = b.dependency("skein_overlay", .{ .target = target, .optimize = optimize });
    const sdk = ov.builder.dependency("skein_sdk", .{ .target = target, .optimize = optimize });
    return .{
        .{ .name = "chain", .module = sdk.module("chain") },
        .{ .name = "topic", .module = ov.module("topic") },
        .{ .name = "lookup", .module = ov.module("lookup") },
        .{ .name = "overlay_sk", .module = ov.module("sk") },
        .{ .name = "sk", .module = sdk.module("sk") },
        .{ .name = "cbor", .module = sdk.module("cbor") },
        .{ .name = "inscription", .module = sdk.module("inscription") },
    };
}

/// The app's programs: name and root source.
const programs = [_][2][]const u8{
    .{ "opns-topic", "src/opns_topic.zig" },
    .{ "opns-lookup", "src/opns_lookup.zig" },
};

fn names(comptime ps: anytype) [ps.len][]const u8 {
    var out: [ps.len][]const u8 = undefined;
    for (ps, 0..) |p, i| out[i] = p[0];
    return out;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    const wasi = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const wimports = imports(b, wasi, .ReleaseSafe);
    const bin = b.addUpdateSourceFiles();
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
    }
    // The engine: a copy of skein-overlay's committed program, carried under this app's name.
    const ov_bin = b.dependency("skein_overlay", .{ .target = wasi, .optimize = .ReleaseSafe });
    bin.addCopyFileToSource(ov_bin.path("bin/overlay.wasm"), "bin/overlay.wasm");
    b.step("bin", "write the app's programs and the engine copy into the tree: bin/*.wasm").dependOn(&bin.step);

    const dist = b.step("dist", "zig-out/dist/opns/: etc/app.json and the committed bin/*.wasm, the clean install folder");
    dist.dependOn(&b.addInstallFile(b.path("etc/app.json"), "dist/opns/etc/app.json").step);
    for ([_][]const u8{"overlay"} ++ names(programs)) |p| {
        const f = b.fmt("bin/{s}.wasm", .{p});
        dist.dependOn(&b.addInstallFile(b.path(f), b.fmt("dist/opns/{s}", .{f})).step);
    }

    // skein-overlay's committed files the tests compare against, read from the dependency's tree at
    // build time: its engine program (bin/overlay.wasm, which this app carries as a copy) and its
    // manifest (etc/app.json, whose rows this app's manifest renames).
    const ov = b.dependency("skein_overlay", .{ .target = target, .optimize = .Debug });
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(ov.path("bin/overlay.wasm"), "overlay.wasm");
    _ = wf.addCopyFile(ov.path("etc/app.json"), "app.json");
    const ov_files = wf.add("ov_files.zig",
        \\//! skein-overlay's committed engine program and manifest (copied from the dependency at build time).
        \\pub const overlay_wasm = @embedFile("overlay.wasm");
        \\pub const app_json = @embedFile("app.json");
        \\
    );

    const nimports = imports(b, target, .Debug);
    const test_mod = b.createModule(.{
        .root_source_file = b.path("test.zig"),
        .target = target,
        .optimize = .Debug,
        .imports = &nimports,
    });
    test_mod.addImport("ov_files", b.createModule(.{ .root_source_file = ov_files }));
    const tests = b.addTest(.{ .root_module = test_mod });
    const trun = b.addRunArtifact(tests);
    trun.setCwd(b.path(".")); // the fixtures are read from src/fixtures/opns
    b.step("test", "natively: the decoder, the topic, the lookup, the manifest, the engine copy").dependOn(&trun.step);
}
