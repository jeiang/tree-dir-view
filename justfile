default:
  @just --list

check: lint test

lint:
  zig build lint

test:
  zig build test --summary all

run *args:
  zig build run -- {{args}}

app *args:
  zig build app -Doptimize=ReleaseSafe {{args}}

snapshot:
  zig build
  zig-out/bin/tree-dir-view --nanoui-snapshot=out.png --nanoui-script="live:45"

nix-check:
  nix build -L
