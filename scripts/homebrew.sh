#!/bin/sh
# Build one universal macOS release and its tap formula. No network writes.
set -eu
cd "$(dirname "$0")/.."
test "$(uname -s)" = Darwin || { echo "Run on macOS with Xcode command-line tools" >&2; exit 1; }
test "$(zig version)" = 0.17.1 || { echo "Zig 0.17.1 required" >&2; exit 1; }
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
for cpu in aarch64 x86_64; do
    zig build -Dtarget="$cpu-macos.14.0" -Dcpu=baseline -Doptimize=ReleaseSmall --prefix "$stage/$cpu"
done
binary="$stage/zig-cache"
lipo -create "$stage/aarch64/bin/zig-cache" "$stage/x86_64/bin/zig-cache" -output "$binary"
for cpu in arm64 x86_64; do lipo "$binary" -verify_arch "$cpu"; done
codesign --force --sign - --timestamp=none "$binary"
codesign --verify --strict --all-architectures "$binary"
version=$("$binary" --version | awk '{print $2}')
grep -Fq ".version = \"$version\"" build.zig.zon
name="zig-cache-$version-universal-macos"
mkdir -p dist "$stage/$name"
cp "$binary" scripts/zig-cache-shim README.md README.zh-CN.md LICENSE "$stage/$name/"
COPYFILE_DISABLE=1 tar -C "$stage" -czf "dist/$name.tar.gz" "$name"
cd dist
shasum -a 256 "$name.tar.gz" > "$name.tar.gz.sha256"
sha=$(awk '{print $1}' "$name.tar.gz.sha256")
cat > zig-cache.rb <<EOF
class ZigCache < Formula
  desc "Manage local Zig build caches under a shared disk budget"
  homepage "https://github.com/davidxifeng/zig-build-cache"
  url "https://github.com/davidxifeng/zig-build-cache/releases/download/v$version/$name.tar.gz"
  version "$version"
  sha256 "$sha"
  license "MIT"

  depends_on macos: :sonoma
  depends_on "zig"

  def install
    bin.install "zig-cache", "zig-cache-shim"
  end

  test do
    ENV["ZCACHE_HOME"] = (testpath/"managed").to_s
    assert_equal "zig-cache #{version}", shell_output("#{bin}/zig-cache --version").strip
    assert_match "zig-cache-shim install", shell_output("#{bin}/zig-cache-shim --help")
    assert_match "Build route: managed.", shell_output("#{bin}/zig-cache doctor .")
    refute_predicate testpath/"managed", :exist?
  end
end
EOF
cat "$name.tar.gz.sha256"
