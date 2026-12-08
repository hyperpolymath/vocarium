// SPDX-License-Identifier: MPL-2.0
// Copyright (c) Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "voc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/store/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/store/store.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // The on-disk fixtures, so the unit tests exercise exactly what the gate
    // ingests (they live outside the module root, hence the named imports).
    tests.root_module.addAnonymousImport("canonical_fixture", .{ .root_source_file = b.path("examples/vocarium-ingest.jsonl") });
    tests.root_module.addAnonymousImport("unwarranted_fixture", .{ .root_source_file = b.path("tests/e2e/fixtures/unwarranted.jsonl") });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
