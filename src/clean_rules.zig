//! What is suggested for cleaning, and what never is.
const std = @import("std");

pub const Group = enum {
    app_caches,
    developer,
    logs,
    projects,
    installers,
    left_behind,
    backups,
    other_caches,

    pub const Info = struct {
        title: []const u8,
        /// What it is, and what deleting it costs.
        about: []const u8,
        /// It rebuilds itself, so it is chosen from the start.
        rebuilds: bool = false,
    };

    pub fn info(group: Group) Info {
        return switch (group) {
            .app_caches => .{
                .title = "App caches",
                .about = "Apps make these again. The first start afterwards can be slow.",
                .rebuilds = true,
            },
            .developer => .{
                .title = "Developer caches",
                .about = "Tools download or build these again when they need them.",
                .rebuilds = true,
            },
            .logs => .{
                .title = "Logs",
                .about = "What apps wrote down about their work, to look into a problem.",
                .rebuilds = true,
            },
            .projects => .{
                .title = "Project build folders",
                .about = "The next build or install makes them again, which takes its time.",
            },
            .installers => .{
                .title = "Installers and old downloads",
                .about = "They have probably done their job. Have a look first.",
            },
            .left_behind => .{
                .title = "Left behind",
                .about = "By apps that are gone, and by macOS updates. " ++
                    "Settings and documents can be in it.",
            },
            .backups => .{
                .title = "iPhone and iPad backups",
                .about = "Perhaps the only copy: check that iCloud has one.",
            },
            .other_caches => .{
                .title = "Other caches",
                .about = "Programs that tree-dir-view does not know keep these in ~/.cache.",
            },
        };
    }
};

/// A folder below the home that is a cache, or with `each` one of caches.
pub const Place = struct {
    path: []const u8,
    group: Group = .developer,
    each: bool = false,
    /// By default the folder's name.
    title: []const u8 = "",
    /// The app or program that must not be running. By default the folder's name.
    owner: []const u8 = "",
};

/// Earlier ones take precedence over the folders that hold them.
pub const places = [_]Place{
    .{ .path = "Library/Developer/Xcode/DerivedData", .each = true, .owner = "Xcode" },
    .{
        .path = "Library/Developer/CoreSimulator/Caches",
        .title = "Simulator",
        .owner = "Simulator",
    },
    .{ .path = "Library/Caches/com.apple.dt.Xcode", .title = "Xcode", .owner = "Xcode" },
    .{ .path = "Library/Caches/com.apple.python", .title = "Python", .owner = "python3" },
    .{ .path = "Library/Caches/CocoaPods", .owner = "pod" },
    .{ .path = "Library/Caches/Mozilla.sccache", .title = "sccache", .owner = "sccache" },
    .{ .path = "Library/Caches/Yarn", .owner = "node" },
    .{ .path = "Library/Caches/bun", .title = "Bun" },
    .{ .path = "Library/Caches/composer", .owner = "php" },
    .{ .path = "Library/Caches/deno" },
    .{ .path = "Library/Caches/electron", .owner = "node" },
    .{ .path = "Library/Caches/go-build", .title = "Go builds", .owner = "go" },
    .{ .path = "Library/Caches/goimports", .owner = "gopls" },
    .{ .path = "Library/Caches/gopls" },
    .{ .path = "Library/Caches/node-gyp", .owner = "node" },
    .{
        .path = "Library/Caches/org.swift.swiftpm",
        .title = "Swift packages",
        .owner = "swift-build",
    },
    .{ .path = "Library/Caches/pip", .owner = "python3" },
    .{ .path = "Library/Caches/pnpm", .owner = "node" },
    .{ .path = "Library/Caches/typescript", .owner = "node" },
    .{ .path = ".bun/install/cache", .title = "Bun packages", .owner = "bun" },
    .{ .path = ".cache/bazel" },
    .{ .path = ".cache/ccache" },
    .{ .path = ".cache/deno" },
    .{ .path = ".cache/electron", .owner = "node" },
    .{ .path = ".cache/gh" },
    .{ .path = ".cache/go-build", .title = "Go builds", .owner = "go" },
    .{ .path = ".cache/mypy" },
    .{ .path = ".cache/nix", .title = "Nix downloads" },
    .{ .path = ".cache/node-gyp", .owner = "node" },
    .{ .path = ".cache/pip", .owner = "python3" },
    .{ .path = ".cache/pre-commit" },
    .{ .path = ".cache/prek" },
    .{ .path = ".cache/ruff" },
    .{ .path = ".cache/sccache" },
    .{ .path = ".cache/terraform" },
    .{ .path = ".cache/typescript", .owner = "node" },
    .{ .path = ".cache/uv", .title = "uv packages" },
    .{ .path = ".cache/yarn", .owner = "node" },
    .{ .path = ".cache/zig", .title = "Zig builds and packages" },
    .{ .path = ".cargo/registry/cache", .title = "Cargo crates", .owner = "cargo" },
    .{ .path = ".gradle/caches/build-cache-1", .title = "Gradle builds", .owner = "java" },
    .{ .path = ".npm/_cacache", .title = "npm packages", .owner = "node" },
    .{ .path = ".npm/_npx", .title = "npx packages", .owner = "node" },
    .{ .path = "go/pkg/mod", .title = "Go modules", .owner = "go" },
    .{ .path = "Library/Caches", .each = true, .group = .app_caches },
    .{ .path = "Library/Logs", .each = true, .group = .logs },
    .{ .path = ".cache", .each = true, .group = .other_caches },
    .{
        .path = "Library/Application Support/MobileSync/Backup",
        .each = true,
        .group = .backups,
    },
};

/// Caches in the folder of a sandboxed app, or of apps that share one.
pub const sandbox_caches = [_][]const u8{ "Data/Library/Caches", "Data/tmp", "Library/Caches" };

/// What Chromium, and so every Electron app, calls its caches.
pub const chromium_caches = [_][]const u8{
    "Code Cache",           "GPUCache",      "DawnCache",         "DawnGraphiteCache",
    "DawnWebGPUCache",      "GrShaderCache", "GraphiteDawnCache", "ShaderCache",
    "CachedExtensionVSIXs", "CachedData",
};

/// The one whose name others use as well.
pub const chromium_cache: Artifact = .{
    .name = "Cache",
    .beside = &.{ "Code Cache", "GPUCache", "DawnGraphiteCache" },
};

/// A folder in a project that a tool makes, known by its name and by a file
/// that is beside it or in it.
pub const Artifact = struct {
    name: []const u8,
    beside: []const []const u8 = &.{},
    inside: []const []const u8 = &.{},
};

pub const artifacts = [_]Artifact{
    .{ .name = "node_modules", .beside = &.{"package.json"} },
    .{ .name = "target", .beside = &.{ "Cargo.toml", "pom.xml" } },
    .{ .name = ".build", .beside = &.{"Package.swift"} },
    .{ .name = ".zig-cache", .beside = &.{"build.zig"} },
    .{ .name = "zig-cache", .beside = &.{"build.zig"} },
    .{ .name = "zig-out", .beside = &.{"build.zig"} },
    .{ .name = "zig-pkg", .beside = &.{"build.zig"} },
    .{ .name = ".venv", .inside = &.{"pyvenv.cfg"} },
    .{ .name = "venv", .inside = &.{"pyvenv.cfg"} },
    .{ .name = ".tox", .beside = &.{ "tox.ini", "pyproject.toml", "setup.cfg" } },
    .{ .name = ".nox", .beside = &.{"noxfile.py"} },
    .{ .name = ".mypy_cache", .inside = &.{"CACHEDIR.TAG"} },
    .{ .name = ".pytest_cache", .inside = &.{"CACHEDIR.TAG"} },
    .{ .name = ".ruff_cache", .inside = &.{"CACHEDIR.TAG"} },
    .{ .name = ".next", .beside = &.{"package.json"} },
    .{ .name = ".nuxt", .beside = &.{"package.json"} },
    .{ .name = ".output", .beside = &.{"package.json"} },
    .{ .name = ".svelte-kit", .beside = &.{"package.json"} },
    .{ .name = ".astro", .beside = &.{"package.json"} },
    .{ .name = ".angular", .beside = &.{"package.json"} },
    .{ .name = ".turbo", .beside = &.{"package.json"} },
    .{ .name = ".parcel-cache", .beside = &.{"package.json"} },
    .{ .name = ".expo", .beside = &.{"package.json"} },
    .{ .name = "Pods", .beside = &.{"Podfile"} },
    .{ .name = "DerivedData", .inside = &.{ "ModuleCache.noindex", "Build" } },
    .{ .name = ".gradle", .beside = &gradle },
    .{ .name = "build", .beside = &gradle, .inside = &.{"CMakeCache.txt"} },
    .{ .name = "cmake-build-debug", .inside = &.{"CMakeCache.txt"} },
    .{ .name = "cmake-build-release", .inside = &.{"CMakeCache.txt"} },
    .{ .name = ".cxx", .beside = &gradle },
    .{ .name = ".dart_tool", .beside = &.{"pubspec.yaml"} },
    .{ .name = ".terraform", .inside = &.{"providers"} },
    .{ .name = ".stack-work", .beside = &.{"stack.yaml"} },
    .{ .name = "dist-newstyle", .inside = &.{"cache"} },
    .{ .name = "elm-stuff", .beside = &.{"elm.json"} },
    .{ .name = "_build", .beside = &.{ "mix.exs", "dune-project" } },
};
const gradle = [_][]const u8{
    "build.gradle",    "build.gradle.kts",
    "settings.gradle", "settings.gradle.kts",
};

/// Where no project is looked for.
pub const not_projects = [_][]const u8{ "Library", "Applications", "Pictures", "Music", "Movies" };

/// Where downloads are looked for.
pub const download_folders = [_][]const u8{ "Downloads", "Desktop", "Documents" };
pub const installer_endings = [_][]const u8{
    ".dmg",      ".pkg",        ".mpkg", ".iso", ".xip", ".ipsw",
    // Downloads that never finished.
    ".download", ".crdownload", ".part",
};
pub const macos_installer = "Install macOS ";
/// What a macOS update sets aside, in the disk's own folder.
pub const previous_system = "Previous System";

/// Where apps leave folders that carry their identifier.
pub const app_folders = [_][]const u8{
    "Library/Application Support",
    "Library/Containers",
    "Library/HTTPStorages",
    "Library/WebKit",
};

/// Names with one of these in them are never suggested, whatever folder they
/// are in: they only look like something that can be made again.
const never = [_][]const []const u8{ &macos_own, &secrets, &downloads, &slow };

/// macOS looks after its own.
const macos_own = [_][]const u8{
    "com.apple.", "cloudkit", "familycircle", "geoservices", "homekit", "passkit", "siritts",
};

/// Passwords, keys and wallets.
const secrets = [_][]const u8{
    "1password", "agilebits", "authy",  "bitcoin",  "bitwarden",  "dashlane", "electrum",
    "enpass",    "ethereum",  "exodus", "gnupg",    "keepass",    "keychain", "lastpass",
    "ledger",    "metamask",  "monero", "nordpass", "protonpass", "yubico",
};

/// Models and browsers that are gigabytes to download.
const downloads = [_][]const u8{
    "camoufox", "cypress",    "gpt4all",   "huggingface", "llama.cpp", "lm-studio", "lmstudio",
    "ollama",   "playwright", "puppeteer", "torch",       "whisper",
};

/// Slow to make again, or more than a cache.
const slow = [_][]const u8{
    "adobe", "claude", "codex", "docker", "homebrew", "jetbrains", "kitty", "orbstack", "steam",
};

pub fn is_never(name: []const u8) bool {
    for (never) |parts| {
        for (parts) |part| if (std.ascii.findIgnoreCase(name, part) != null) return true;
    }
    return false;
}

/// Work that its own tool does better: the user runs the command.
pub const Command = struct {
    title: []const u8,
    command: []const u8,
    about: []const u8,
    /// It is offered when the scan found this folder. `~` is the home.
    folder: []const u8,
};

pub const commands = [_]Command{
    .{
        .title = "Nix store",
        .command = "sudo nix-collect-garbage --delete-older-than 30d",
        .about = "Removes system generations older than 30 days, and what only they use.",
        .folder = "/nix/store",
    },
    .{
        .title = "Simulator runtimes",
        .command = "xcrun simctl runtime delete --notUsedSinceDays 90",
        .about = "Removes those that no simulator used for 90 days.",
        .folder = "/System/Volumes/Data/System/Library/AssetsV2/" ++
            "com_apple_MobileAsset_iOSSimulatorRuntime",
    },
    .{
        .title = "Simulated devices",
        .command = "xcrun simctl delete unavailable",
        .about = "Removes devices that no installed runtime can start.",
        .folder = "~/Library/Developer/CoreSimulator/Devices",
    },
    .{
        .title = "Homebrew",
        .command = "brew cleanup --prune=30",
        .about = "Removes old versions, and downloads older than 30 days.",
        .folder = "/opt/homebrew",
    },
    .{
        .title = "Docker",
        .command = "docker system prune",
        .about = "Removes stopped containers and images that none uses.",
        .folder = "~/Library/Containers/com.docker.docker",
    },
    .{
        .title = "OrbStack",
        .command = "docker system prune",
        .about = "Removes stopped containers and images that none uses.",
        .folder = "~/Library/Group Containers/HUAQ24HBR6.dev.orbstack",
    },
};
