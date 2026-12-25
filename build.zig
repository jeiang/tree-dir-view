//! tree-dir-view: see what fills this Mac and clean it, drawn by nanoui.
//!
//!   zig build run    build and open it
//!   zig build app    zig-out/tree-dir-view.app, for /Applications
//!   zig build test   the accounting, the delete checks and the parsers
//!   zig build lint   zig fmt's check and TigerStyle's mechanical rules
//!   zig build icon   redraws macos/icon.png and macos/AppIcon.icns
const std = @import("std");

/// The notices of the code that ships in the program: tree-dir-view's own, then
/// nanoui's and those of the code nanoui takes from others (nanoui's
/// THIRD_PARTY_NOTICES.md says which).
const nanoui_notices = [_][]const u8{
    "LICENSE",
    "THIRD_PARTY_NOTICES.md",
    "third_party/licenses/mygo-MIT.txt",
    "third_party/licenses/GPUI-Apache-2.0.txt",
    "third_party/licenses/GPUI-Kit-Apache-2.0.txt",
    "third_party/licenses/gpui-motion-MIT.txt",
    "third_party/licenses/brotli-MIT.txt",
    "third_party/licenses/Unicode-3.0.txt",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const nanoui_dep = b.dependency("nanoui", .{ .target = target, .optimize = optimize });
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "nanoui", .module = nanoui_dep.module("nanoui") }},
    });
    add_frameworks(b, module, target);

    const exe = b.addExecutable(.{ .name = "tree-dir-view", .root_module = module });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run tree-dir-view").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = module });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);

    add_app_step(b, exe, nanoui_dep);
    add_lint_step(b);
    add_icon_step(b);
}

/// Authorization Services, for the administrator scan. With `NIX_CFLAGS_COMPILE`
/// set, Zig searches only the Nix paths and finds none of the SDK's frameworks.
fn add_frameworks(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    module.linkFramework("Security", .{});
    const sdk = std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result) orelse return;
    const frameworks = b.pathJoin(&.{ sdk, "System/Library/Frameworks" });
    module.addSystemFrameworkPath(b.graph.cwdRelativePath(frameworks));
    module.addLibraryPath(b.graph.cwdRelativePath(b.pathJoin(&.{ sdk, "usr/lib" })));
}

/// zig-out/tree-dir-view.app. macOS ties Full Disk Access to the signature:
/// with `-Dsign=IDENTITY` a rebuilt app keeps the access it was given, and
/// with the linker's ad hoc signature every build has to be given it again.
fn add_app_step(b: *std.Build, exe: *std.Build.Step.Compile, nanoui: *std.Build.Dependency) void {
    const identity = b.option([]const u8, "sign", "Sign the app with this codesigning identity");
    const contents = "tree-dir-view.app/Contents";
    const bundle_exe = b.addInstallArtifact(exe, .{
        .dest_dir = .{ .override = .{ .custom = contents ++ "/MacOS" } },
    });
    const files = [_]struct { std.Build.LazyPath, []const u8 }{
        .{ b.path("macos/Info.plist"), contents ++ "/Info.plist" },
        .{ b.path("macos/AppIcon.icns"), contents ++ "/Resources/AppIcon.icns" },
        .{ b.path("LICENSE"), contents ++ "/Resources/licenses/LICENSE" },
    };
    const app = b.step("app", "Build zig-out/tree-dir-view.app");
    const bundle = if (identity) |name| sign_bundle(b, name) else app;
    bundle.dependOn(&bundle_exe.step);
    for (files) |file| bundle.dependOn(&b.addInstallFile(file[0], file[1]).step);
    for (nanoui_notices) |name| {
        // The same paths as in nanoui, which its notices' links use.
        const to = b.pathJoin(&.{ contents, "Resources/licenses/nanoui", name });
        bundle.dependOn(&b.addInstallFile(nanoui.path(name), to).step);
    }
    if (identity != null) app.dependOn(bundle);
}

fn sign_bundle(b: *std.Build, identity: []const u8) *std.Build.Step {
    const sign = b.addSystemCommand(&.{ "/usr/bin/codesign", "--force" });
    sign.addArgs(&.{ "--sign", identity });
    // Or any program could load its code into this one and use its access.
    sign.addArgs(&.{ "--options", "runtime", "--entitlements" });
    sign.addFileArg(b.path("macos/tree-dir-view.entitlements"));
    sign.addDirectoryArg(b.graph.path(.install_prefix, "tree-dir-view.app"));
    // It changes the installed bundle, which the cache cannot see.
    sign.has_side_effects = true;
    return &sign.step;
}

/// `zig build lint`: zig fmt's check, and the TigerStyle rules a machine can
/// check (tools/lint.zig, docs/TIGER_STYLE.md).
fn add_lint_step(b: *std.Build) void {
    const lint = b.addExecutable(.{ .name = "lint", .root_module = tool_module(b, "lint.zig") });
    const lint_run = b.addRunArtifact(lint);
    lint_run.addArgs(&.{ "build.zig", "src", "tools" });
    lint_run.setCwd(b.path("."));
    // It reads the tree, not declared inputs.
    lint_run.has_side_effects = true;
    const paths = b.pathList(&.{ "build.zig", "src", "tools" });
    const fmt = b.addFmt(.{ .paths = paths, .check = true });
    const step = b.step("lint", "Check formatting and TigerStyle's mechanical rules");
    step.dependOn(&fmt.step);
    step.dependOn(&lint_run.step);
}

fn add_icon_step(b: *std.Build) void {
    const icon = b.addExecutable(.{ .name = "icon", .root_module = tool_module(b, "icon.zig") });
    const icon_run = b.addRunArtifact(icon);
    // It writes the icon's files in the source tree, which the cache cannot see.
    icon_run.setCwd(b.path("."));
    icon_run.has_side_effects = true;
    b.step("icon", "Redraw macos/icon.png and macos/AppIcon.icns").dependOn(&icon_run.step);
}

fn tool_module(b: *std.Build, comptime name: []const u8) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("tools/" ++ name),
        .target = b.graph.host,
        .optimize = .safe,
        .link_libc = true,
    });
}
