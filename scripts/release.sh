#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(grep -oP '\.version = "\K[^"]+' build.zig.zon)
tag="v$version"
out=dist
rm -rf "$out"
mkdir -p "$out"

build() {
  name=$1
  target=$2
  rm -rf zig-out
  zig build -Dtarget="$target" -Doptimize=ReleaseSafe
  tar -C zig-out/bin -czf "$out/plastiq-$name.tar.gz" plastiq
}

build linux-x86_64 x86_64-linux-gnu.2.31
build linux-aarch64 aarch64-linux-gnu.2.31

if [ "$(uname -s)" = "Darwin" ]; then
  rm -rf zig-out
  zig build -Doptimize=ReleaseSafe
  tar -C zig-out/bin -czf "$out/plastiq-macos-$(uname -m).tar.gz" plastiq
else
  echo "macOS builds need a Mac; skipped"
fi

gh release create "$tag" "$out"/* --repo kneoio/plastiq_cli --target master --title "$tag" --generate-notes
echo "Released $tag"
