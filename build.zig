const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Patchelf source from build.zig.zon dependency
    const patchelf_dep = b.dependency("patchelf", .{});

    const exe = b.addExecutable(.{
        .name = "pack_venv",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
        }),
    });

    exe.root_module.addIncludePath(patchelf_dep.path("src"));

    exe.addCSourceFile(.{
        .file = b.path("src/patchelf_wrapper.cc"),
        .flags = &.{"-std=c++17"},
    });

    b.installArtifact(exe);
}
