const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.linkSystemLibrary("objc", .{});
    for ([_][]const u8{ "AppKit", "QuartzCore", "CoreGraphics", "CoreFoundation", "ImageIO" }) |f| mod.linkFramework(f, .{});
    const exe = b.addExecutable(.{ .name = "folio", .root_module = mod });
    b.installArtifact(exe);

    // Folio.app: the bundle Launch Services needs to offer folio for .djvu files.
    const app_step = b.step("app", "Assemble zig-out/Folio.app");
    app_step.dependOn(&b.addInstallFile(b.path("res/Info.plist"), "Folio.app/Contents/Info.plist").step);
    app_step.dependOn(&b.addInstallFile(b.path("res/Folio.icns"), "Folio.app/Contents/Resources/Folio.icns").step);
    app_step.dependOn(&b.addInstallFile(exe.getEmittedBin(), "Folio.app/Contents/MacOS/folio").step);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run folio").dependOn(&run.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addAnonymousImport("meditations.bzz", .{ .root_source_file = b.path("testdata/meditations.bzz") });
    test_mod.addAnonymousImport("meditations.txt", .{ .root_source_file = b.path("testdata/meditations.txt") });
    const tests = b.addTest(.{ .root_module = test_mod });
    const test_step = b.step("test", "Run decoder and macOS viewer tests (book-dependent ones need FOLIO_BOOK)");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const viewer_tests = b.addTest(.{ .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(viewer_tests).step);
}
