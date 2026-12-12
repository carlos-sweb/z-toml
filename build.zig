const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zvalue_dep = b.dependency("zvalue", .{ .target = target, .optimize = optimize });
    const zvalue_module = zvalue_dep.module("zvalue");

    const ztoml_module = b.addModule("ztoml", .{
        .root_source_file = b.path("src/ztoml.zig"),
        .target = target,
        .optimize = optimize,
    });
    ztoml_module.addImport("zvalue", zvalue_module);

    const docs_library = b.addLibrary(.{
        .name = "ztoml",
        .root_module = ztoml_module,
    });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_library.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate Zig API documentation");
    docs_step.dependOn(&install_docs.step);

    const test_step = b.step("test", "Run all tests");

    const test_files = [_][]const u8{
        "tests/parse_test.zig",
        "tests/stringify_test.zig",
        "tests/roundtrip_test.zig",
        "tests/cross_check_test.zig",
        "tests/hardening_tests.zig",
    };

    inline for (test_files) |test_file| {
        const unit_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(test_file),
                .target = target,
                .optimize = optimize,
            }),
        });

        unit_tests.root_module.addImport("ztoml", ztoml_module);
        unit_tests.root_module.addImport("zvalue", zvalue_module);

        const run_unit_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_unit_tests.step);
    }

    const src_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ztoml.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    src_tests.root_module.addImport("zvalue", zvalue_module);
    const run_src_tests = b.addRunArtifact(src_tests);
    test_step.dependOn(&run_src_tests.step);

    // Cross-engine benchmark harness (bench/compare/ztoml_bench.zig).
    // Links libc ONLY on the benchmark binary so std.heap.c_allocator matches
    // glibc malloc used by tomlc17, toml++, and toml-rs; ztoml remains pure Zig.
    const xbench_mod = b.createModule(.{
        .root_source_file = b.path("bench/compare/ztoml_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    xbench_mod.addImport("ztoml", ztoml_module);
    xbench_mod.addImport("zvalue", zvalue_module);
    const xbench_exe = b.addExecutable(.{
        .name = "ztoml_xbench",
        .root_module = xbench_mod,
    });
    const install_xbench = b.addInstallArtifact(xbench_exe, .{});
    const xbench_step = b.step("xbench", "Build the cross-engine TOML benchmark binary");
    xbench_step.dependOn(&install_xbench.step);

    // Official `toml-lang/toml-test` decoder & encoder adapter.
    const tomltest_mod = b.createModule(.{
        .root_source_file = b.path("bench/compare/ztoml_tomltest.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tomltest_mod.addImport("ztoml", ztoml_module);
    const tomltest_exe = b.addExecutable(.{
        .name = "ztoml_tomltest",
        .root_module = tomltest_mod,
    });
    const install_tomltest = b.addInstallArtifact(tomltest_exe, .{});
    const tomltest_step = b.step("tomltest", "Build the official toml-test decoder/encoder adapter");
    tomltest_step.dependOn(&install_tomltest.step);

    // z-run Plugin C-ABI v1 library (`zig build lib -Doptimize=ReleaseFast`):
    // -Dlinkage=static (default): builds `zig-out/lib/libztoml.a` (zero libc, 7 targets)
    // -Dlinkage=dynamic|both:     also builds `zig-out/lib/libztoml.so` (Linux)
    const LibLinkage = enum { static, dynamic, both };
    const lib_linkage = b.option(LibLinkage, "linkage", "Library linkage for `zig build lib`: static (default), dynamic, or both") orelse .static;
    const strip_lib = optimize != .debug;

    const lib_step = b.step("lib", "Build precompiled z-run plugin libztoml (.a default, or -Dlinkage=dynamic|both)");
    {
        if (lib_linkage == .static or lib_linkage == .both) {
            const plugin_static_mod = b.createModule(.{
                .root_source_file = b.path("src/zrun_plugin.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_lib,
            });
            const static_lib = b.addLibrary(.{
                .name = "ztoml",
                .root_module = plugin_static_mod,
                .linkage = .static,
            });
            const install_static = b.addInstallArtifact(static_lib, .{});
            lib_step.dependOn(&install_static.step);
        }

        if (lib_linkage == .dynamic or lib_linkage == .both) {
            const plugin_dyn_mod = b.createModule(.{
                .root_source_file = b.path("src/zrun_plugin.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_lib,
                .link_libc = true,
            });
            const shared_lib = b.addLibrary(.{
                .name = "ztoml",
                .root_module = plugin_dyn_mod,
                .linkage = .dynamic,
            });
            shared_lib.linker_allow_shlib_undefined = true;
            const install_shared = b.addInstallArtifact(shared_lib, .{});
            lib_step.dependOn(&install_shared.step);
        }
    }

    b.default_step = test_step;
}
