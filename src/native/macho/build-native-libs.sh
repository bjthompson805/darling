#!/bin/sh
#
# build-native-libs.sh -- the host libraries src/native wraps, built as Mach-O.
#
# On Linux, Darling's wrap_elf() makes Mach-O stubs that call the host's ELF
# libraries (dbus, X11, Wayland, cairo, freetype, ...), loaded into the
# process by mldr. A native kernel (FreeBSD with darwin.ko) has no ELF loader
# in a Darwin process, so with DARLING_NATIVE_KERNEL these libraries are
# built from source as Mach-O dylibs against libSystem instead, and
# src/native/CMakeLists.txt links them (DARLING_NATIVE_MACHO_LIBS).
#
# Every library is installed as <out>/stage/usr/lib/native/<lib>.dylib with
# that path as its install name, so the Darwin root takes them at
# /usr/lib/native, where the wrappers lived.
#
# usage: build-native-libs.sh <out-dir> [package...]
#   out-dir   sources, builds and the stage go here
#   package   default: all, in dependency order
#
# Host: FreeBSD with clang19, ld64.lld19, llvm19 tools, meson, ninja,
# pkgconf, fetch. Sources are checked against the SHA-256 FreeBSD's ports
# record for the same version.
set -eu

OUT=${1:?usage: build-native-libs.sh <out-dir> [package...]}
shift
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
DARLING=$(cd "$HERE/../../.." && pwd)
SDK=$DARLING/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
# Headers come from the SDK; libraries are linked against an installed
# Darwin root (the SDK's usr/lib links point into an in-tree build/).
DARWIN_ROOT=${DARWIN_ROOT:-/compat/darwin}
DIST=$OUT/dist
SRC=$OUT/src
BLD=$OUT/build
STAGE=$OUT/stage
NATIVE=/usr/lib/native
mkdir -p "$DIST" "$SRC" "$BLD" "$STAGE$NATIVE/include" "$STAGE$NATIVE/pkgconfig"

# ---- the Darwin cross toolchain --------------------------------------------
CROSS=$OUT/darwin-arm64.cross
cat > "$CROSS" <<EOF
[binaries]
c = ['clang19', '-target', 'arm64-apple-macos11']
cpp = ['clang++19', '-target', 'arm64-apple-macos11']
objc = ['clang19', '-target', 'arm64-apple-macos11']
ar = 'llvm-ar19'
strip = 'llvm-strip19'
pkg-config = 'pkgconf'

[properties]
pkg_config_libdir = ['$STAGE$NATIVE/pkgconfig']

[built-in options]
c_args = ['-isysroot', '$SDK', '-I$STAGE$NATIVE/include']
c_link_args = ['-fuse-ld=lld', '--ld-path=/usr/local/bin/ld64.lld19', '-Wl,-syslibroot,$DARWIN_ROOT', '-L$STAGE$NATIVE']
cpp_args = ['-isysroot', '$SDK', '-I$STAGE$NATIVE/include']
cpp_link_args = ['-fuse-ld=lld', '--ld-path=/usr/local/bin/ld64.lld19', '-Wl,-syslibroot,$DARWIN_ROOT', '-L$STAGE$NATIVE']

[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
EOF

# ---- helpers ----------------------------------------------------------------
fetch_src() {	# name url sha256
	f=$DIST/$(basename "$2")
	if [ ! -f "$f" ]; then
		echo "==> fetching $2"
		fetch -q -o "$f.part" "$2"
		mv "$f.part" "$f"
	fi
	sum=$(sha256 -q "$f")
	if [ "$sum" != "$3" ]; then
		echo "FAIL: $f: sha256 $sum, expected $3"
		exit 1
	fi
	rm -rf "${SRC:?}/$1"
	mkdir -p "$SRC/$1"
	tar -xf "$f" -C "$SRC/$1" --strip-components 1
}

meson_build() {	# name meson-args...
	name=$1
	shift
	rm -rf "${BLD:?}/$name"
	meson setup "$BLD/$name" "$SRC/$name" --cross-file "$CROSS" \
	    --prefix="$NATIVE" --libdir=. --includedir=include \
	    --buildtype=release -Ddefault_library=shared "$@"
	ninja -C "$BLD/$name"
	DESTDIR=$STAGE meson install -C "$BLD/$name" --no-rebuild
}

# Install names: /usr/lib/native/<file>, and the same for references
# between these libraries (meson leaves @rpath/<file>).
fix_install_names() {
	for f in "$STAGE$NATIVE"/*.dylib; do
		[ -L "$f" ] && continue
		base=$(basename "$f")
		llvm-install-name-tool19 -id "$NATIVE/$base" "$f"
		llvm-objdump19 --macho --dylibs-used "$f" | awk 'NR > 1 { print $1 }' |
		while read -r dep; do
			case $dep in
			@rpath/*)
				llvm-install-name-tool19 -change "$dep" \
				    "$NATIVE/${dep#@rpath/}" "$f" ;;
			esac
		done
	done
}

# ---- packages (versions and SHA-256 as FreeBSD's ports) ----------------------
build_dbus() {
	# The client library only: src/native wraps libdbus-1 for LaunchServices,
	# usernoted and iokitd; the message bus is the host's.
	fetch_src dbus https://dbus.freedesktop.org/releases/dbus/dbus-1.16.4.tar.xz \
	    d08b05526c2cb7966a5fb79210d6112b1aca3d135f315c1b302e14b4b0297dac
	meson_build dbus -Dmessage_bus=false -Dtools=false \
	    -Dmodular_tests=disabled -Dinstalled_tests=false \
	    -Dx11_autolaunch=disabled -Dlaunchd=disabled -Dsystemd=disabled \
	    -Dapparmor=disabled -Dselinux=disabled -Dlibaudit=disabled \
	    -Ddoxygen_docs=disabled -Dducktype_docs=disabled \
	    -Dxml_docs=disabled -Dqt_help=disabled -Depoll=disabled \
	    -Dinotify=disabled -Dkqueue=disabled -Dvalgrind=disabled \
	    -Dasserts=false
}

ALL="dbus"
[ $# -eq 0 ] && set -- $ALL
for p in "$@"; do
	echo "==> $p"
	"build_$p"
done
fix_install_names
echo "==> done: $STAGE$NATIVE"
ls -l "$STAGE$NATIVE"/*.dylib
