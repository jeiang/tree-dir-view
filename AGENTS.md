# tree-dir-view agent guide

tree-dir-view is a macOS app in Zig 0.17.1 that shows what fills the startup disk, suggests what
could go, and deletes what the user picks. Its window is drawn by
[nanoui](https://github.com/justrach/nanoui), pinned in `build.zig.zon` and the only dependency.

**It deletes files.** While testing, delete only what the test itself made. A scripted run
clicks for real.

## Environment

Every command needs the flake devshell: pi's `run` is already inside it; elsewhere
`nix develop -c <command>`. The shell hook unsets `NIX_CFLAGS_COMPILE` and `NIX_LDFLAGS`; with
them set, Zig searches only Nix paths. `build.zig` adds the SDK's framework and library paths
itself for the same reason.

| Task | Command |
|---|---|
| Unit tests | `zig build test --summary all` |
| Format and TigerStyle check | `zig build lint` |
| Run | `zig build run` |
| macOS bundle | `zig build app -Doptimize=ReleaseSafe -Dsign=IDENTITY` (gives `zig-out/tree-dir-view.app`) |
| Nix package | `nix build -L` |
| Picture of the window, without showing it | `zig-out/bin/tree-dir-view --nanoui-snapshot=out.png --nanoui-script="live:45"` |
| The same in dark mode | add `--nanoui-dark` |

When `build.zig.zon` changes its dependencies, set `outputHash` in `flake.nix` to the one that
the failed `nix build` prints. A new file must be `git add`ed before Nix sees it.

A script's steps are separated by `;`. `live:SECONDS` runs the real event loop, which a scan
needs; `click:TEXT` clicks a whole text, `at:X,Y` a point, `rat:X,Y` right-clicks one, and
`snap:PNG` takes a picture on the way. Run it from a terminal with Full Disk Access. macOS gives
a hidden run less CPU than a window.

## Layout

| File | Role |
|---|---|
| `src/main.zig` | Startup: the app, the window, and the other process of an administrator scan |
| `src/constants.zig` | Every limit and threshold |
| `src/disk.zig`, `src/sweep.zig`, `src/scan.zig` | The volumes, reading their catalogs, and one whole scan |
| `src/tree.zig` | What was found: folders and large files with their totals |
| `src/admin.zig` | The scan as root: starting it, and reading what it sends |
| `src/entry.zig`, `src/listing.zig`, `src/darwin.zig` | The kernel's records of a file, a folder's listing, the calls std lacks |
| `src/browser.zig`, `src/contents.zig`, `src/treemap.zig` | The folder on screen, what is in it now, and its blocks |
| `src/clean_rules.zig`, `src/clean.zig` | What is suggested, and finding it |
| `src/guard.zig`, `src/measure.zig` | What must stay, and what deleting the rest frees |
| `src/delete.zig`, `src/remove.zig` | One deletion from the question to the result, and deleting for good |
| `src/mac.zig` | What macOS offers only through Objective-C |
| `src/view.zig`, `src/view_*.zig` | The window's frame and actions, and its parts |
| `src/fixture.zig` | Real files for the tests, in the build's cache |
| `tools/lint.zig`, `tools/icon.zig` | TigerStyle's mechanical rules, and the icon |

How a scan runs, on threads of its own:

1. `Disk.load` finds the volumes that share the startup disk's space.
2. `sweep.zig` reads every object of every volume with `searchfs`, in the order of the IDs. A
   folder's record can come after those of its contents, so `tree.zig` links it when it comes.
3. Folders that show the contents of a mounted image are emptied: the image is counted.
4. `searchfs` does not tell of clones. The folders that hold the bytes are listed once more,
   until a volume turns out to have few.
5. `Scan.finish` keeps what has at least `detail_bytes_min`, and adds as "Not readable" what the
   disk says is used and nothing accounts for. A folder's smaller contents are read when it is
   opened (`contents.zig`).

`Scan.lock` guards the tree, the suggestions and the deletion. The view holds it while it builds a
frame. A node's index is good until `Scan.generation` changes; keep a `browser.Key` instead.
No folder may take less than what is in it: change totals only through `Tree`'s functions.

## Deleting

- A scan can be hours old. `Guard.check` looks again right before each deletion: the same
  volume and ID at the same path, no symlink on the way, and nothing that must stay.
- `remove.zig` deletes with `removefileat`, which follows no symlink. `mac.move_to_trash` is the
  default.
- tree-dir-view never deletes as root. What the user may not delete goes to Finder.
- Describe a file by its attributes. Opening one, or listing a folder that is only in the cloud,
  downloads it unless the thread called `darwin.never_download`.
- To suggest something new, add it to `clean_rules.zig`. Only what rebuilds itself belongs in a
  group with `rebuilds`, which is ticked from the start.

## Administrator scan

`AuthorizationExecuteWithPrivileges` is deprecated, and it starts whatever program is at the
app's path. The way Apple recommends is a daemon (`SMAppService`) that stays installed as root,
which is more than a scan now and then needs. The process that runs as root only reads and
writes to its output. `read_node` checks everything it sends.

## Code rules

[docs/TIGER_STYLE.md](docs/TIGER_STYLE.md) is the style guide. Read its section "How tree-dir-view
applies TigerStyle" first; an adapted rule applies in its adapted form. `zig build lint` checks
the 70-line functions and the 100-column lines.

Tests cover what can lose data: the checks before a deletion, the accounting of links and
clones, the suggestions, and the parsing of what the administrator scan sends. They work on real
files in `Fixture`. Add one only for those.
