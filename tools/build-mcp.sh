#!/bin/bash
# Builds macrdp-mcp, the MCP server that lets AI agents work Macs running
# macrdp, from mcp/ and the viewer's shared code (viewer/Core) with the Swift
# compiler alone, and packages it: macrdp-mcp-VERSION.pkg installs it as
# /usr/local/bin/macrdp-mcp (unsigned: sign it with your own Developer ID).
#
#   tools/build-mcp.sh VERSION OUTDIR [binary]
#
# With "binary", only the binary for this Mac is built (into OUTDIR).
set -euo pipefail

version=${1:?version}
out=${2:?output directory}
what=${3:-all}
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out"
out=$(cd "$out" && pwd)
cd "$root"

tmp=$(mktemp -d)
printf '// Written by tools/build-mcp.sh.\nlet macrdpMCPVersion = "%s"\n' "$version" > "$tmp/Version.swift"
sources=(viewer/Core/*.swift mcp/*.swift "$tmp/Version.swift")
swiftflags=(-swift-version 5 -O -whole-module-optimization)

transport() { # arch: compiles what viewer/Core needs of transport/ and sets "c" to what swiftc needs of it
	c=(-import-objc-header viewer/Core/transport.h)
	local f
	for f in dgram dglink fec; do
		xcrun -sdk macosx clang -target "$1-apple-macos14.0" -O2 -Wall -Wextra -c "transport/$f.c" -o "$tmp/$f-$1.o"
		c+=("$tmp/$f-$1.o")
	done
}

if [ "$what" = binary ]; then
	transport "$(uname -m)"
	xcrun -sdk macosx swiftc "${swiftflags[@]}" -target "$(uname -m)-apple-macos14.0" "${c[@]}" "${sources[@]}" -o "$out/macrdp-mcp"
	codesign --force --sign - --identifier io.github.t0rr3sp3dr0.macrdp.mcp "$out/macrdp-mcp"
	rm -rf "$tmp"
	exit 0
fi

for arch in arm64 x86_64; do
	transport "$arch"
	xcrun -sdk macosx swiftc "${swiftflags[@]}" -target "$arch-apple-macos14.0" "${c[@]}" "${sources[@]}" -o "$tmp/macrdp-mcp-$arch"
done
pkgroot="$tmp/root"
mkdir -p "$pkgroot/usr/local/bin"
lipo -create "$tmp/macrdp-mcp-arm64" "$tmp/macrdp-mcp-x86_64" -output "$pkgroot/usr/local/bin/macrdp-mcp"
codesign --force --sign - --identifier io.github.t0rr3sp3dr0.macrdp.mcp "$pkgroot/usr/local/bin/macrdp-mcp"
cp "$pkgroot/usr/local/bin/macrdp-mcp" "$out/macrdp-mcp"
rm -f "$out/macrdp-mcp-$version.pkg"
pkgbuild --root "$pkgroot" --identifier io.github.t0rr3sp3dr0.macrdp.mcp --version "$version" \
	--install-location / "$out/macrdp-mcp-$version.pkg"
rm -rf "$tmp"
"$out/macrdp-mcp" --version
ls -la "$out"
