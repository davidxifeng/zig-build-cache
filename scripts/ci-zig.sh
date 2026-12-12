#!/usr/bin/env bash
# Pinned Zig release checksums from https://ziglang.org/download/index.json
set -euo pipefail
version=0.17.1
case "$(uname -sm)" in
    "Darwin arm64") target=aarch64-macos; sha=75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d ;;
    "Darwin x86_64") target=x86_64-macos; sha=9af07b20319fbd0c92ee46ad23e81d6a782b1aaea2cfb8dcbff35f1d2c7ddbb7 ;;
    "Linux x86_64") target=x86_64-linux; sha=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;;
    "Linux aarch64") target=aarch64-linux; sha=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;;
    *) echo "Unsupported runner" >&2; exit 1 ;;
esac
name="zig-$target-$version"
cd "$RUNNER_TEMP"
archive="$name.tar.xz"
verify() {
    printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c -
}
if [[ ! -f "$archive" ]] || ! verify; then
    for base in "https://ziglang.org/download/$version" "https://pkg.hexops.org/zig" "https://zigmirror.hryx.net/zig"; do
        if curl --fail --location --show-error --silent --connect-timeout 10 --max-time 90 \
            --output "$archive" "$base/$archive" && verify; then
            break
        fi
    done
    verify
fi
tar -xf "$archive"
test "$("$PWD/$name/zig" version)" = "$version"
echo "$PWD/$name" >> "$GITHUB_PATH"
