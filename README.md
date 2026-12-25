<p align="center"><img src="macos/icon.png" alt="tree-dir-view's icon" width="128" height="128"></p>

# tree-dir-view

A Mac app that shows what fills the startup disk, suggests what could go, and deletes what you
pick. Written in Zig on [nanoui](https://github.com/justrach/nanoui). It scans when you open it
and when you ask, and does nothing in the background.

- **Map**: the whole disk as blocks, each as large as the space it takes, and beside it a list
  with the largest first. Click selects, double-click opens a folder, right-click has the rest.
- **Clean Up**: what can be made again or has done its job, by group: app and developer caches,
  logs, project build folders, installers, what removed apps and macOS updates left behind,
  device backups. Each group says what deleting it costs. Only what rebuilds itself is ticked
  from the start, and nothing that an open app uses.
- **Deleting**: a dialog lists what goes and works out how much space that really frees. It
  moves to the Trash, or deletes at once with **Delete Now**.
- **Scan as Administrator**: select the **Not readable** block to read the rest of the disk as
  root, after macOS's own password dialog. That scan only reads. tree-dir-view never deletes as
  root: what belongs to someone else goes to Finder, which asks for the password.

## What the sizes mean

The blocks add up to what the disk says is used.

| On the disk | In tree-dir-view |
|---|---|
| Symlinks | Take their own few bytes. Neither a scan nor a deletion follows them |
| Hard links and APFS clones | Share their space among the names or copies. The dialog says what deleting some of them frees |
| Sparse and compressed files | Count the space they take, not their length |
| Files that are only in iCloud or another cloud | Count nothing, and their length is told apart. They are never downloaded |
| Files that are in iCloud and here | Count. Deleting one deletes it from iCloud and your other devices, and the dialog says so. **Remove Download** frees the space and keeps the file |
| Firmlinks, mounted disk images, a volume mounted twice | Count once |
| The other volumes on the disk, such as Preboot, swap or a Nix store | Count, each as a block |
| Local snapshots | Hold on to what is deleted until macOS removes them, and the dialog says so |
| Purgeable space | Is the paler part of the bar: macOS frees it by itself |
| What tree-dir-view cannot read, and the file system's own records | Is the block **Not readable** |

External and network drives are not shown.

## What cannot be deleted

macOS, the folders that every account needs, passwords and keys, the Nix store, and folders
with a volume mounted in them. Right before each deletion tree-dir-view looks again: when something
else is at that place now, it stays.

## Install

```sh
nix develop
zig build app -Doptimize=ReleaseSafe -Dsign="Apple Development: you@example.com (XXXXXXXXXX)"
cp -R zig-out/tree-dir-view.app /Applications
```

`security find-identity -v -p codesigning` lists your signing identities. macOS ties Full Disk
Access to the signature: a signed app keeps it when you build again, and without `-Dsign` you
have to give it to every build. tree-dir-view asks for the access when it opens. It works
without it, but macOS then hides parts of the disk.

`nix build` gives `result/Applications/tree-dir-view.app`, which is not signed with an identity.

It needs Apple Silicon, and Nix for the toolchain or Zig 0.17.1. A build runs on the version of
macOS it was made on and on later ones. It was tested on macOS 27.2.1.

On an M3 Pro a scan of 7.5 million files and folders takes about 40 seconds and at most 250 MB
of memory, of which it keeps 90 MB.

## Contributing

[AGENTS.md](AGENTS.md) has the layout and the commands. The code follows
[TigerStyle](docs/TIGER_STYLE.md), with the adaptations its first section lists.

## License

MIT, in [LICENSE](LICENSE). [docs/TIGER_STYLE.md](docs/TIGER_STYLE.md) is TigerBeetle's, under
the Apache License 2.0 in [docs/TIGER_STYLE.LICENSE](docs/TIGER_STYLE.LICENSE). The licenses of
nanoui and of the code it carries are in the app, in `Contents/Resources/licenses`.
