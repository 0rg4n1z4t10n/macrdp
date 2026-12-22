#!/bin/bash
# Builds the FreeRDP libraries macrdp links against, with RDP over UDP
# (MS-RDPEUDP multitransport) switched on. Homebrew's FreeRDP leaves UDP out,
# and UDP is how Windows' own RDP server carries the picture on a LAN.
#
#   tools/build-freerdp.sh PREFIX
#
# Needs Homebrew's cmake, pkgconf, openssl@3 and ffmpeg. The build is
# for CI; people installing macrdp get these libraries inside the app.
set -euo pipefail

prefix=${1:?install prefix}
version=${FREERDP_VERSION:-3.35.0}
src=$(mktemp -d)

curl -fsSL "https://github.com/FreeRDP/FreeRDP/archive/refs/tags/$version.tar.gz" | tar -xz -C "$src" --strip-components 1

cmake -S "$src" -B "$src/build" -G "Unix Makefiles" \
	-DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_INSTALL_PREFIX="$prefix" \
	-DCMAKE_INSTALL_NAME_DIR="$prefix/lib" \
	-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
	-DBUILD_SHARED_LIBS=ON \
	-DBUILD_TESTING=OFF \
	-DOPENSSL_ROOT_DIR="$(brew --prefix openssl@3)" \
	-DWITH_RDPEUDP=ON \
	-DWITH_RDPEUDP_SERVER=ON \
	-DWITH_SERVER=ON \
	-DWITH_CLIENT_COMMON=ON \
	-DWITH_CLIENT=OFF \
	-DWITH_CLIENT_SDL=OFF \
	-DWITH_CLIENT_MAC=OFF \
	-DWITH_SAMPLE=OFF \
	-DWITH_SHADOW=OFF \
	-DWITH_PROXY=OFF \
	-DWITH_X11=OFF \
	-DWITH_WAYLAND=OFF \
	-DWITH_MANPAGES=OFF \
	-DWITH_FFMPEG=ON \
	-DWITH_SWSCALE=ON \
	-DWITH_JPEG=OFF \
	-DWITH_CUPS=OFF \
	-DWITH_PCSC=OFF \
	-DWITH_FUSE=OFF \
	-DWITH_KRB5=OFF \
	-DWITH_WEBVIEW=OFF \
	-DWITH_AAD=OFF \
	-DWITH_CCACHE=OFF \
	-DWITH_CLANG_FORMAT=OFF \
	-DCHANNEL_URBDRC=OFF \
	-DCHANNEL_RDPEWA=OFF

cmake --build "$src/build" -j "$(sysctl -n hw.ncpu)"
cmake --install "$src/build"
grep -q 'WITH_RDPEUDP_SERVER' "$prefix"/include/freerdp3/freerdp/config.h ||
	{ echo "error: this FreeRDP has no UDP server" >&2; exit 1; }
rm -rf "$src"
echo "FreeRDP $version with UDP in $prefix"
