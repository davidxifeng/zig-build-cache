#!/bin/sh
# Package a native build without publishing anything.
set -eu
cd "$(dirname "$0")/.."
zig build -Doptimize=ReleaseSmall
version=$(zig-out/bin/zig-cache --version | awk '{print $2}')
case "$(uname -m)" in
    arm64|aarch64) arch=aarch64 ;;
    x86_64) arch=x86_64 ;;
    *) echo "Unsupported architecture" >&2; exit 1 ;;
esac
case "$(uname -s)" in
    Darwin) os=macos ;;
    Linux) os=linux ;;
    *) echo "Unsupported platform" >&2; exit 1 ;;
esac
name="zig-cache-$version-$arch-$os"
mkdir -p dist
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/$name"
cp zig-out/bin/zig-cache scripts/zig-cache-shim README.md README.zh-CN.md LICENSE "$stage/$name/"
export COPYFILE_DISABLE=1
tar -C "$stage" -czf "dist/$name.tar.gz" "$name"
cd dist
if command -v sha256sum >/dev/null; then
    sha256sum "$name.tar.gz" > "$name.tar.gz.sha256"
else
    shasum -a 256 "$name.tar.gz" > "$name.tar.gz.sha256"
fi
cat "$name.tar.gz.sha256"
