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
pkg_config_libdir = ['$STAGE$NATIVE/pkgconfig', '$STAGE$NATIVE/share/pkgconfig']
sys_root = '$STAGE'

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

# The same toolchain for CMake and for autoconf's configure. CMake gets
# compiler wrappers that carry the target, since some projects run the
# compiler themselves without CMAKE_<LANG>_COMPILER_TARGET (libpng's genout).
LDARGS="-fuse-ld=lld --ld-path=/usr/local/bin/ld64.lld19 -Wl,-syslibroot,$DARWIN_ROOT -L$STAGE$NATIVE"
mkdir -p "$OUT/bin"
for cc in clang19:darwin-cc clang++19:darwin-c++; do
	printf '#!/bin/sh\nexec %s -target arm64-apple-macos11 "$@"\n' \
	    "${cc%%:*}" > "$OUT/bin/${cc#*:}"
	chmod +x "$OUT/bin/${cc#*:}"
done
CMAKE_TC=$OUT/darwin-arm64.cmake
cat > "$CMAKE_TC" <<EOF
set(CMAKE_SYSTEM_NAME Darwin)
set(CMAKE_SYSTEM_PROCESSOR arm64)
set(CMAKE_C_COMPILER $OUT/bin/darwin-cc)
set(CMAKE_CXX_COMPILER $OUT/bin/darwin-c++)
set(CMAKE_ASM_COMPILER $OUT/bin/darwin-cc)
set(CMAKE_OSX_SYSROOT $SDK)
set(CMAKE_OSX_ARCHITECTURES arm64)
set(CMAKE_OSX_DEPLOYMENT_TARGET 11.0)
set(CMAKE_AR /usr/local/bin/llvm-ar19)
set(CMAKE_RANLIB /usr/local/bin/llvm-ranlib19)
set(CMAKE_INSTALL_NAME_TOOL /usr/local/bin/llvm-install-name-tool19)
set(CMAKE_C_FLAGS_INIT "-I$STAGE$NATIVE/include")
set(CMAKE_EXE_LINKER_FLAGS_INIT "$LDARGS")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "$LDARGS")
set(CMAKE_MODULE_LINKER_FLAGS_INIT "$LDARGS")
# Look only in the stage, the Darwin root and the SDK, never at the host's
# ELF libraries; ours sit directly in /usr/lib/native.
set(CMAKE_FIND_ROOT_PATH "$STAGE;$DARWIN_ROOT;$SDK")
set(CMAKE_LIBRARY_PATH $NATIVE)
set(CMAKE_INCLUDE_PATH $NATIVE/include)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
EOF

export PKG_CONFIG=pkgconf
# Architecture-independent packages (xorgproto, xcb-proto) put theirs in
# share/pkgconfig.
export PKG_CONFIG_LIBDIR=$STAGE$NATIVE/pkgconfig:$STAGE$NATIVE/share/pkgconfig
export PKG_CONFIG_SYSROOT_DIR=$STAGE

# ---- helpers ----------------------------------------------------------------
fetch_src() {	# name url sha256 [file name, when the URL's isn't one]
	f=$DIST/${4:-$(basename "$2")}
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
	# Our Darwin changes to a package, when it has any (patches/<name>.patch).
	if [ -f "$HERE/patches/$1.patch" ]; then
		patch -s -p1 -d "$SRC/$1" < "$HERE/patches/$1.patch"
	fi
}

meson_build() {	# name meson-args...
	name=$1
	shift
	rm -rf "${BLD:?}/$name"
	# The cross file points pkg-config at the stage; the environment's
	# settings would also hide the host's .pc files from native lookups
	# (wayland-scanner).
	env -u PKG_CONFIG_LIBDIR -u PKG_CONFIG_SYSROOT_DIR \
	meson setup "$BLD/$name" "$SRC/$name" --cross-file "$CROSS" \
	    --prefix="$NATIVE" --libdir=. --includedir=include \
	    --buildtype=release -Ddefault_library=shared "$@"
	ninja -C "$BLD/$name"
	DESTDIR=$STAGE meson install -C "$BLD/$name" --no-rebuild
}

cmake_build() {	# name cmake-args...
	name=$1
	shift
	rm -rf "${BLD:?}/$name"
	cmake -G Ninja -S "$SRC/$name" -B "$BLD/$name" \
	    -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TC" -DCMAKE_BUILD_TYPE=Release \
	    -DCMAKE_INSTALL_PREFIX="$NATIVE" -DCMAKE_INSTALL_LIBDIR="$NATIVE" \
	    -DCMAKE_INSTALL_INCLUDEDIR="$NATIVE/include" \
	    -DCMAKE_INSTALL_NAME_DIR="$NATIVE" -DBUILD_SHARED_LIBS=ON "$@"
	ninja -C "$BLD/$name"
	DESTDIR=$STAGE ninja -C "$BLD/$name" install
}

# configure from the release tarball (no autoreconf). libtool archives are
# removed after the install: their absolute libdir would point the next link
# at the host's /usr/lib/native.
autotools_build() {	# name configure-args...
	name=$1
	shift
	rm -rf "${BLD:?}/$name"
	mkdir -p "$BLD/$name"
	(cd "$BLD/$name" && "$SRC/$name/configure" \
	    --host=aarch64-apple-darwin20 --build=aarch64-unknown-freebsd \
	    --prefix="$NATIVE" --libdir="$NATIVE" --includedir="$NATIVE/include" \
	    --datarootdir="$NATIVE/share" --enable-shared --disable-static \
	    CC="clang19 -target arm64-apple-macos11" \
	    CXX="clang++19 -target arm64-apple-macos11" \
	    CPPFLAGS="-isysroot $SDK -I$STAGE$NATIVE/include" \
	    CFLAGS="-O2" LDFLAGS="$LDARGS" CC_FOR_BUILD=cc \
	    LD=/usr/local/bin/ld64.lld19 \
	    AR=llvm-ar19 RANLIB=llvm-ranlib19 NM=llvm-nm19 STRIP=llvm-strip19 \
	    OTOOL=llvm-otool19 OTOOL64=llvm-otool19 "$@")
	gmake -C "$BLD/$name" -j10
	gmake -C "$BLD/$name" install DESTDIR="$STAGE"
	rm -f "$STAGE$NATIVE"/*.la
}

# A library the Darwin root already has (Darling builds it into libSystem's
# neighbours, as macOS ships it): only a .pc file, so pkg-config finds it.
# Headers come from the SDK through -isysroot, the library through -syslibroot.
system_pc() {	# name version libs
	cat > "$STAGE$NATIVE/pkgconfig/$1.pc" <<EOF
Name: $1
Description: $1 from the Darwin root (/usr/lib)
Version: $2
Libs: $3
Cflags:
EOF
}

# Install names: /usr/lib/native/<file>, and the same for references
# between these libraries (meson leaves @rpath/<file>).
fix_install_names() {
	for f in "$STAGE$NATIVE"/*.dylib; do
		[ -L "$f" ] && continue
		base=$(basename "$f")
		# Keep an id the build already put under /usr/lib/native (CMake's
		# libpng16.16.dylib, not the file name libpng16.16.59.0.dylib).
		id=$(llvm-objdump19 --macho --dylib-id "$f" | awk 'NR > 1 { print $1 }')
		case $id in
		"$NATIVE"/*) ;;
		*) llvm-install-name-tool19 -id "$NATIVE/$base" "$f"
		   id=$NATIVE/$base ;;
		esac
		llvm-objdump19 --macho --dylibs-used "$f" | awk 'NR > 1 { print $1 }' |
		while read -r dep; do
			case $dep in
			@rpath/*)
				llvm-install-name-tool19 -change "$dep" \
				    "$NATIVE/${dep#@rpath/}" "$f" ;;
			esac
		done
		# meson keeps run paths to the stage for pkg-config dependencies;
		# the install names are absolute, so no run path is needed.
		llvm-objdump19 --macho --rpaths "$f" | awk 'NR > 1 { print $1 }' |
		while read -r rp; do
			case $rp in
			"$OUT"/*) llvm-install-name-tool19 -delete_rpath "$rp" "$f" ;;
			esac
		done
		# The real file takes its install name (libpng16.16.dylib), the
		# other names become links to it. The Darwin root gets only the
		# real files: the unversioned development links (libpng.dylib)
		# are where Darling installs its wrapper libraries.
		idbase=$(basename "$id")
		if [ "$idbase" != "$base" ]; then
			mv -f "$f" "$STAGE$NATIVE/$idbase"
			ln -sf "$idbase" "$f"
		fi
	done
}

# ---- packages (versions and SHA-256 as FreeBSD's ports) ----------------------
build_dbus() {
	# The client library only: src/native wraps libdbus-1 for LaunchServices,
	# usernoted and iokitd; the message bus is the host's, so its paths are
	# the host's (/var/run/dbus/system_bus_socket, /var/lib/dbus/machine-id).
	fetch_src dbus https://dbus.freedesktop.org/releases/dbus/dbus-1.16.4.tar.xz \
	    d08b05526c2cb7966a5fb79210d6112b1aca3d135f315c1b302e14b4b0297dac
	meson_build dbus -Dlocalstatedir=/var -Dmessage_bus=false -Dtools=false \
	    -Dmodular_tests=disabled -Dinstalled_tests=false \
	    -Dx11_autolaunch=disabled -Dlaunchd=disabled -Dsystemd=disabled \
	    -Dapparmor=disabled -Dselinux=disabled -Dlibaudit=disabled \
	    -Ddoxygen_docs=disabled -Dducktype_docs=disabled \
	    -Dxml_docs=disabled -Dqt_help=disabled -Depoll=disabled \
	    -Dinotify=disabled -Dkqueue=disabled -Dvalgrind=disabled \
	    -Dasserts=false
}

build_system() {
	# Versions as the SDK headers say.
	system_pc zlib 1.2.11 -lz
	system_pc expat 2.2.8 -lexpat
	system_pc bzip2 1.0.6 -lbz2
}

build_png() {
	# Without the APNG patch FreeBSD's port adds (my choice: Darling's wrapped
	# host library is used for plain PNG).
	fetch_src png https://download.sourceforge.net/libpng/libpng-1.6.59.tar.xz \
	    d80dd2a38a37f803cb9b6ac7b14bd6e74ddc3b654780a8380bdf93523fdb4389
	cmake_build png -DPNG_STATIC=OFF -DPNG_TESTS=OFF -DPNG_TOOLS=OFF \
	    -DPNG_FRAMEWORK=OFF
}

build_jpeg() {
	fetch_src jpeg https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/3.2.1/libjpeg-turbo-3.2.1.tar.gz \
	    c27ad72a68da151177929aa969ae773a2da5ac2af9ce946079314fdac8cece7f
	cmake_build jpeg -DENABLE_STATIC=OFF -DWITH_TURBOJPEG=OFF -DWITH_TOOLS=OFF \
	    -DWITH_TESTS=OFF
}

build_tiff() {
	fetch_src tiff https://download.osgeo.org/libtiff/tiff-4.7.2.tar.xz \
	    4996f0c4f93094719b1ca5c6279b20e588773ba8a247533e486416fb662ddb88
	cmake_build tiff -Dtiff-tools=OFF -Dtiff-tests=OFF -Dtiff-contrib=OFF \
	    -Dtiff-docs=OFF -Dtiff-cxx=OFF -Djbig=OFF -Dlerc=OFF -Dlzma=OFF \
	    -Dwebp=OFF -Dzstd=OFF -Dlibdeflate=OFF -Djpeg=ON -Dzlib=ON
}

build_gif() {
	# giflib has only a GNU Makefile keyed on the build host's uname; the
	# library is compiled here the way its Darwin branch does (SOURCES,
	# -std=gnu99, libgif.<major>.dylib, version 7.2.0).
	fetch_src gif https://downloads.sourceforge.net/project/giflib/giflib-6.x/giflib-6.1.3.tar.gz \
	    b65b66b99f0424b93525f987386f22fc5efb9da2bfc92ad4a532249aaffbab0e
	rm -rf "${BLD:?}/gif"
	mkdir -p "$BLD/gif"
	for s in dgif_lib egif_lib gifalloc gif_err gif_font gif_hash \
	    openbsd-reallocarray quantize; do
		clang19 -target arm64-apple-macos11 -isysroot "$SDK" -std=gnu99 \
		    -fPIC -O2 -Wall -c "$SRC/gif/$s.c" -o "$BLD/gif/$s.o"
	done
	clang19 -target arm64-apple-macos11 -dynamiclib $LDARGS \
	    -install_name "$NATIVE/libgif.7.dylib" -compatibility_version 7 \
	    -current_version 7.2.0 -o "$STAGE$NATIVE/libgif.7.dylib" "$BLD"/gif/*.o
	ln -sf libgif.7.dylib "$STAGE$NATIVE/libgif.dylib"
	cp "$SRC/gif/gif_lib.h" "$STAGE$NATIVE/include/"
}

build_freetype() {
	# No HarfBuzz (it depends on FreeType) and no Brotli (WOFF2), my choice.
	fetch_src freetype https://downloads.sourceforge.net/project/freetype/freetype2/2.14.3/freetype-2.14.3.tar.xz \
	    36bc4f1cc413335368ee656c42afca65c5a3987e8768cc28cf11ba775e785a5f
	meson_build freetype -Dzlib=system -Dbzip2=enabled -Dpng=enabled \
	    -Dharfbuzz=disabled -Dbrotli=disabled -Dtests=disabled
}

build_pixman() {
	# pixman's NEON code is GNU as syntax for ELF; plain C here (my choice).
	fetch_src pixman https://cairographics.org/releases/pixman-0.46.4.tar.xz \
	    a098c33924754ad43f981b740f6d576c70f9ed1006e12221b1845431ebce1239
	meson_build pixman -Dtests=disabled -Ddemos=disabled -Dgtk=disabled \
	    -Dlibpng=disabled -Da64-neon=disabled
}

build_fontconfig() {
	# The host's configuration, fonts and cache (my choice, as Darling on Linux
	# uses the host's library with its /etc/fonts): a Darwin process finds
	# /usr/local/etc/fonts through the Darwin root's fallback to /. FreeBSD's
	# fontconfig port is this same version and keeps its cache in
	# /var/db/fontconfig.
	fetch_src fontconfig https://gitlab.freedesktop.org/api/v4/projects/890/packages/generic/fontconfig/2.18.3/fontconfig-2.18.3.tar.xz \
	    4f7b554a38cdf78c033f666c8871f3749e14a094f65a07f630c91ed0b43d35e3
	meson_build fontconfig -Dsysconfdir=/usr/local/etc \
	    -Dcache-dir=/var/db/fontconfig \
	    -Dtemplate-dir=/usr/local/etc/fonts/conf.avail \
	    -Ddoc=disabled -Dnls=disabled \
	    -Dtests=disabled -Dtools=disabled -Dcache-build=disabled \
	    -Dxml-backend=expat
	# The host's configuration and cache are used; drop what meson installed
	# there.
	rm -rf "${STAGE:?}/usr/local" "${STAGE:?}/var"
}

build_cairo() {
	# Only the image, PNG and FreeType/fontconfig parts (my choice): nothing in
	# Darling links cairo; it is built because src/native wraps it.
	fetch_src cairo https://cairographics.org/releases/cairo-1.18.6.tar.xz \
	    1c767308174337a74694da0f3ec069c271452163a1ef4540964c50c301f157d4
	meson_build cairo -Dxlib=disabled -Dxcb=disabled -Dquartz=disabled \
	    -Dtee=disabled -Dpng=enabled -Dfreetype=enabled -Dfontconfig=enabled \
	    -Dglib=disabled -Dspectre=disabled -Dsymbol-lookup=disabled \
	    -Dtests=disabled -Dlzo=disabled -Dgtk2-utils=disabled \
	    -Dgtk_doc=false -Ddwrite=disabled
}

build_ffi() {
	# wayland-client's dependency. Darling's own libffi (src/external/libffi)
	# is built only with the python and ruby components, and is older.
	fetch_src ffi https://github.com/libffi/libffi/releases/download/v3.8.0/libffi-3.8.0.tar.gz \
	    7da3e2d9a171eb0a038f592ecad3ff2bb2550f3496d87b3b29ad0cf4430c0db4
	autotools_build ffi --disable-docs --disable-multi-os-directory
}

build_epollshim() {
	# epoll, signalfd and timerfd on kqueue for wayland, as FreeBSD's wayland
	# port uses it; epoll-shim supports macOS. Its run-time probe of kqueue
	# can't run in a cross build: the workaround for "oneshot timer with
	# timeout 0 refused" is taken (my choice; correct either way).
	fetch_src epollshim https://codeload.github.com/jiixyj/epoll-shim/tar.gz/v0.0.20240608 \
	    8f5125217e4a0eeb96ab01f9dfd56c38f85ac3e8f26ef2578e538e72e87862cb \
	    epoll-shim-0.0.20240608.tar.gz
	cmake_build epollshim -DALLOWS_ONESHOT_TIMERS_WITH_TIMEOUT_ZERO=OFF \
	    -DALLOWS_ONESHOT_TIMERS_WITH_TIMEOUT_ZERO_EXITCODE=1 -DBUILD_TESTING=OFF \
	    -DCMAKE_INSTALL_PKGCONFIGDIR="$NATIVE/pkgconfig"
}

build_wayland() {
	# The client libraries; wayland-scanner is the host's (the same version).
	fetch_src wayland https://gitlab.freedesktop.org/wayland/wayland/-/releases/1.26.0/downloads/wayland-1.26.0.tar.xz \
	    64176eaa46e4969903e286f8e5ef8331affc17fdf03ac9b58381d2b23162b7a3
	# Cursor themes: the host's /usr/local/share/icons (my choice, as fonts).
	meson_build wayland -Dlibraries=true -Dscanner=false -Dtests=false \
	    -Ddocumentation=false -Ddtd_validation=false \
	    -Dicon_directory=/usr/local/share/icons
}

build_xkbcommon() {
	# The keymaps and Compose data are the host's xkeyboard-config and libX11
	# (my choice), found by a Darwin process through the Darwin root's
	# fallback to /; the paths are those FreeBSD's libxkbcommon of the same
	# version has.
	fetch_src xkbcommon https://github.com/xkbcommon/libxkbcommon/archive/xkbcommon-1.13.2.tar.gz \
	    acc4d5f7c3cbba5f9f8d08d8bdbeede84ecede46792f47929aa9321873385528
	meson_build xkbcommon -Denable-x11=false -Denable-wayland=false \
	    -Denable-tools=false -Denable-docs=false -Denable-xkbregistry=false \
	    -Denable-bash-completion=false \
	    -Dxkb-config-root=/usr/local/share/xkeyboard-config-2 \
	    -Dxkb-config-versioned-extensions-path=/usr/local/share/xkeyboard-config-2.d \
	    -Dxkb-config-unversioned-extensions-path=/usr/local/share/xkeyboard-config.d \
	    -Dxkb-config-extra-path=/usr/local/etc/xkb \
	    -Dx-locale-root=/usr/local/lib/X11/locale \
	    -Ddatadir=/usr/local/share
	# datadir only gives the last-resort X11/xkb root (the host's xkb_base);
	# nothing of the library's is installed there.
	rm -rf "${STAGE:?}/usr/local"
}

# The X11 client libraries, from x.org's release tarballs. XORG_ARGS are the
# documentation switches FreeBSD's ports pass; malloc(0) returns a pointer
# on Darwin.
XORG=https://www.x.org/releases/individual
XORG_ARGS="--disable-specs --disable-docs --without-xmlto --without-fop
    --without-xsltproc --disable-malloc0returnsnull"

build_xorgproto() {
	fetch_src xorgproto $XORG/proto/xorgproto-2026.1.tar.xz \
	    f9bfe4a9ed8c8ab9d2a3b0d49797f046052dadd06b7a8b45dbffaffb137e8290
	meson_build xorgproto
}

build_xcbproto() {
	# The protocol XML and the Python generator libxcb builds with.
	fetch_src xcbproto $XORG/proto/xcb-proto-1.17.0.tar.xz \
	    2c1bacd2110f4799f74de6ebb714b94cf6f80fb112316b1219480fd22562148c
	autotools_build xcbproto
}

build_xau() {
	fetch_src xau $XORG/lib/libXau-1.0.12.tar.xz \
	    74d0e4dfa3d39ad8939e99bda37f5967aba528211076828464d2777d477fc0fb
	autotools_build xau $XORG_ARGS
}

build_xtrans() {
	# With the upstream commit FreeBSD's port adds (patches/xtrans.patch).
	fetch_src xtrans $XORG/lib/xtrans-1.6.0.tar.xz \
	    faafea166bf2451a173d9d593352940ec6404145c5d1da5c213423ce4d359e92
	autotools_build xtrans $XORG_ARGS
}

build_xcb() {
	fetch_src xcb $XORG/lib/libxcb-1.17.0.tar.xz \
	    599ebf9996710fea71622e6e184f3a8ad5b43d0e5fa8c4e407123c88a59a6d55
	autotools_build xcb $XORG_ARGS --disable-devel-docs --without-doxygen \
	    --enable-xinput --enable-xkb --without-launchd
}

build_x11() {
	# Locale data, XErrorDB and Xcms.txt are the host's (my choice), where
	# FreeBSD's libX11 of the same version keeps them (--datadir=/usr/local/lib,
	# as its port).
	fetch_src x11 $XORG/lib/libX11-1.8.14.tar.xz \
	    bbc78c46217174655c2b32b138ad119f3ac15f50808b4d0b3a2677a4b1afc950
	autotools_build x11 $XORG_ARGS --datadir=/usr/local/lib --with-perl=no \
	    --without-launchd
	rm -rf "${STAGE:?}/usr/local"
}

build_xext() {
	fetch_src xext $XORG/lib/libXext-1.3.7.tar.xz \
	    6c643c7035cdacf67afd68f25d01b90ef889d546c9fcd7c0adf7c2cf91e3a32d
	autotools_build xext $XORG_ARGS
}

build_xrender() {
	fetch_src xrender $XORG/lib/libXrender-0.9.13.tar.xz \
	    3fe88c609df6782e1e7af2e4de36b2563d70cd70ff7dcb1cda561ad64912bb64
	autotools_build xrender $XORG_ARGS
}

build_xfixes() {
	fetch_src xfixes $XORG/lib/libXfixes-6.0.2.tar.xz \
	    39f115d72d9c5f8111e4684164d3d68cc1fd21f9b27ff2401b08fddfc0f409ba
	autotools_build xfixes $XORG_ARGS
}

build_xrandr() {
	fetch_src xrandr $XORG/lib/libXrandr-1.5.5.tar.xz \
	    72b922c2e765434e9e9f0960148070bd4504b288263e2868a4ccce1b7cf2767a
	autotools_build xrandr $XORG_ARGS
}

build_xi() {
	fetch_src xi $XORG/lib/libXi-1.8.4.tar.xz \
	    ddd6057b89a91903bc2f884d55c8467440906945e482c36547260dff28661afc
	autotools_build xi $XORG_ARGS
}

build_xcursor() {
	# Cursor themes: the user's, then the host's /usr/local/share (my choice,
	# as for wayland-cursor), in the library's default order.
	fetch_src xcursor $XORG/lib/libXcursor-1.2.3.tar.xz \
	    fde9402dd4cfe79da71e2d96bb980afc5e6ff4f8a7d74c159e1966afb2b2c2c0
	autotools_build xcursor $XORG_ARGS \
	    --with-cursorpath='~/.local/share/icons:~/.icons:/usr/local/share/icons:/usr/local/share/pixmaps'
}

build_xkbfile() {
	fetch_src xkbfile $XORG/lib/libxkbfile-1.2.0.tar.xz \
	    7f71884e5faf56fb0e823f3848599cf9b5a9afce51c90982baeb64f635233ebf
	meson_build xkbfile
}

build_xshmfence() {
	# For Mesa's X11 platform (DRI3 fences); the same version and checksum
	# as FreeBSD's port (x11/libxshmfence distinfo).
	fetch_src xshmfence $XORG/lib/libxshmfence-1.3.3.tar.xz \
	    d4a4df096aba96fea02c029ee3a44e11a47eb7f7213c1a729be83e85ec3fde10
	autotools_build xshmfence $XORG_ARGS
}

build_sndfile() {
	# libpulse's dependency. FreeBSD's port: a git snapshot plus one upstream
	# commit (patches/sndfile.patch, MP3 encoding). Without the external codecs
	# (FLAC, MP3, Vorbis, Opus), my choice: libpulse uses the basic formats.
	fetch_src sndfile https://codeload.github.com/libsndfile/libsndfile/tar.gz/68f6c16 \
	    f5f9de38b23b7c69d31c2fc083ab1e1edfb2026f0785bef4e38bca8b3b7e1c03 \
	    libsndfile-libsndfile-1.2.2.20251216-68f6c16_GH0.tar.gz
	cmake_build sndfile -DENABLE_EXTERNAL_LIBS=OFF -DENABLE_MPEG=OFF \
	    -DBUILD_PROGRAMS=OFF -DBUILD_EXAMPLES=OFF -DBUILD_TESTING=OFF \
	    -DINSTALL_MANPAGES=OFF -DCMAKE_DISABLE_FIND_PACKAGE_ALSA=ON \
	    -DCMAKE_DISABLE_FIND_PACKAGE_Sndio=ON \
	    -DCMAKE_DISABLE_FIND_PACKAGE_Speex=ON \
	    -DCMAKE_DISABLE_FIND_PACKAGE_SQLite3=ON \
	    -DCMAKE_INSTALL_PKGCONFIGDIR="$NATIVE/pkgconfig"
}

build_gettext() {
	# libintl for libpulse (libSystem has no dgettext), from gettext-runtime
	# as FreeBSD's port builds it; no libasprintf (C++, unused; my choice).
	fetch_src gettext https://ftp.gnu.org/gnu/gettext/gettext-1.0.tar.xz \
	    71132a3fb71e68245b8f2ac4e9e97137d3e5c02f415636eb508ae607bc01add7
	autotools_build gettext/gettext-runtime --disable-csharp --disable-java \
	    --disable-libasprintf
}

build_pulse() {
	# The client library only; the server is the host's PipeWire pulse server
	# ($XDG_RUNTIME_DIR/pulse/native). Options otherwise as FreeBSD's port.
	fetch_src pulse https://freedesktop.org/software/pulseaudio/releases/pulseaudio-17.0.tar.xz \
	    053794d6671a3e397d849e478a80b82a63cb9d8ca296bd35b73317bb5ceb87b5
	meson_build pulse -Ddaemon=false -Dclient=true -Ddoxygen=false \
	    -Dman=false -Dtests=false -Ddatabase=simple -Dasyncns=disabled \
	    -Davahi=disabled -Dbluez5=disabled -Dbluez5-gstreamer=disabled \
	    -Dconsolekit=disabled -Ddbus=disabled -Delogind=disabled \
	    -Dfftw=disabled -Dglib=disabled -Dgsettings=disabled \
	    -Dgstreamer=disabled -Dgtk=disabled -Djack=disabled -Dlirc=disabled \
	    -Dopenssl=disabled -Dorc=disabled -Doss-output=disabled \
	    -Dsamplerate=disabled -Dsoxr=disabled -Dspeex=disabled \
	    -Dsystemd=disabled -Dtcpwrap=disabled -Dudev=disabled \
	    -Dvalgrind=disabled -Dx11=disabled -Dalsa=disabled \
	    -Dwebrtc-aec=disabled -Dbashcompletiondir=no -Dzshcompletiondir=no \
	    -Dlocalstatedir=/var -Dsysconfdir=/usr/local/etc
	# libpulsecommon goes to <libdir>/pulseaudio; here it sits beside
	# libpulse with the other libraries (my choice: install names are
	# absolute, every real library is in /usr/lib/native).
	mv -f "$STAGE$NATIVE"/pulseaudio/libpulsecommon-*.dylib "$STAGE$NATIVE/"
	rm -rf "${STAGE:?}$NATIVE/pulseaudio" "${STAGE:?}/usr/local"
}

build_khronos() {
	# The Khronos EGL, KHR, GL and Vulkan headers only, from the Mesa release
	# FreeBSD's mesa-dri port builds: src/frameworks/OpenGL compiles against
	# them, QuartzCore's CAMetalLayer against the Vulkan ones in
	# include/khronos-vulkan (IndiumKit's VkSurfaceKHR; no Vulkan library is
	# used). Without Mesa's own Mach-O
	# build the libraries are Darling's placeholders (cmake/wrap_elf.cmake,
	# DARLING_NATIVE_PLACEHOLDERS); egl.pc and gl.pc here carry the headers
	# only (my choice). m1n1-env's mesa-darwin-gl.sh, run after this script,
	# installs Mesa's EGL and GL with their own .pc files over these.
	f=$DIST/mesa-26.2.2.tar.xz
	if [ ! -f "$f" ]; then
		echo "==> fetching mesa-26.2.2.tar.xz"
		fetch -q -o "$f.part" https://mesa.freedesktop.org/archive/mesa-26.2.2.tar.xz
		mv "$f.part" "$f"
	fi
	sum=$(sha256 -q "$f")
	if [ "$sum" != eeb29ca7e56cfaa8e8a79538dcf834e3b18e501c31bef5145e959ea437cc4216 ]; then
		echo "FAIL: $f: sha256 $sum"
		exit 1
	fi
	rm -rf "${SRC:?}/khronos"
	mkdir -p "$SRC/khronos"
	tar -xf "$f" -C "$SRC/khronos" --strip-components 2 \
	    mesa-26.2.2/include/EGL mesa-26.2.2/include/KHR mesa-26.2.2/include/GL \
	    mesa-26.2.2/include/vulkan mesa-26.2.2/include/vk_video
	rm -rf "$SRC/khronos/GL/internal"
	cp -R "$SRC/khronos/EGL" "$SRC/khronos/KHR" "$SRC/khronos/GL" \
	    "$STAGE$NATIVE/include/"
	# in a directory of their own, so that a target can take them alone
	rm -rf "${STAGE:?}$NATIVE/include/khronos-vulkan"
	mkdir -p "$STAGE$NATIVE/include/khronos-vulkan"
	cp -R "$SRC/khronos/vulkan" "$SRC/khronos/vk_video" \
	    "$STAGE$NATIVE/include/khronos-vulkan/"
	for pc in egl:EGL gl:GL; do
		cat > "$STAGE$NATIVE/pkgconfig/${pc%%:*}.pc" <<EOF
prefix=$NATIVE
includedir=\${prefix}/include

Name: ${pc%%:*}
Description: Khronos ${pc#*:} headers (Mesa 26.2.2); the library is a placeholder
Version: 26.2.2
Libs:
Cflags: -I\${includedir}
EOF
	done
}

build_libdrm() {
	# Core libdrm for the Metal driver on agxdrm (mesa-aurora m5-metal,
	# src/asahi), which a Darwin process reaches through darwin.ko's DRM
	# pass-through. No driver-specific libraries, tests or man pages (my
	# choice: asahi needs only the core).
	fetch_src libdrm https://dri.freedesktop.org/libdrm/libdrm-2.4.134.tar.xz \
	    ac5e74d157830eb8bee44c6a6bf3ad49774ef0dd2a72bdad74a8f20308b52a95
	meson_build libdrm -Dintel=disabled -Dradeon=disabled -Damdgpu=disabled \
	    -Dnouveau=disabled -Dvmwgfx=disabled -Domap=disabled \
	    -Dexynos=disabled -Dfreedreno=disabled -Dtegra=disabled \
	    -Dvc4=disabled -Detnaviv=disabled -Dcairo-tests=disabled \
	    -Dman-pages=disabled -Dvalgrind=disabled -Dtests=false \
	    -Dudev=false -Dinstall-test-programs=false
}

build_ffmpeg() {
	# The five libraries CoreAudio wraps (OPTIONAL there). No autodetection
	# (my choice): on Darwin it would take AudioToolbox, VideoToolbox and
	# CoreImage, which are Darling's own frameworks above this, and host
	# codec libraries. configure still links CoreFoundation, CoreMedia,
	# CoreVideo and CoreAudio whenever their headers compile as Objective-C;
	# nothing built here uses them (VideoToolbox is off), so --objcc=false
	# makes those probes fail (my choice). LGPL (no --enable-gpl; nothing GPL
	# is built).
	fetch_src ffmpeg https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz \
	    8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e
	rm -rf "${BLD:?}/ffmpeg"
	mkdir -p "$BLD/ffmpeg"
	(cd "$BLD/ffmpeg" && "$SRC/ffmpeg/configure" \
	    --prefix="$NATIVE" --libdir="$NATIVE" --shlibdir="$NATIVE" \
	    --incdir="$NATIVE/include" --pkgconfigdir="$NATIVE/pkgconfig" \
	    --install-name-dir="$NATIVE" \
	    --enable-cross-compile --target-os=darwin --arch=aarch64 \
	    --cc="clang19 -target arm64-apple-macos11" \
	    --cxx="clang++19 -target arm64-apple-macos11" --objcc=false \
	    --ar=llvm-ar19 --nm=llvm-nm19 --ranlib=llvm-ranlib19 \
	    --strip=llvm-strip19 --host-cc=cc \
	    --extra-cflags="-isysroot $SDK" --extra-ldflags="$LDARGS" \
	    --enable-shared --disable-static --enable-pic --disable-autodetect \
	    --disable-programs --disable-doc --disable-avdevice \
	    --disable-avfilter --disable-mbedtls)
	gmake -C "$BLD/ffmpeg" -j10
	gmake -C "$BLD/ffmpeg" install DESTDIR="$STAGE"
}

ALL="system dbus png jpeg tiff gif freetype pixman fontconfig cairo ffi
    epollshim wayland xkbcommon xorgproto xcbproto xau xtrans xcb x11 xext
    xrender xfixes xrandr xi xcursor xkbfile xshmfence sndfile gettext pulse
    ffmpeg khronos libdrm"
[ $# -eq 0 ] && set -- $ALL
for p in "$@"; do
	echo "==> $p"
	"build_$p"
done
fix_install_names

# .pc files for builds outside this script (Darling's CMake, test programs):
# paths into the stage instead of a pkg-config sysroot, so that pkg-config
# still finds host-only packages (wayland-scanner, wayland-protocols) with
# their own paths.
rm -rf "${STAGE:?}/pkgconfig"
mkdir -p "$STAGE/pkgconfig"
for pc in "$STAGE$NATIVE"/pkgconfig/*.pc "$STAGE$NATIVE"/share/pkgconfig/*.pc; do
	[ -f "$pc" ] || continue
	sed "s|$NATIVE|$STAGE$NATIVE|g" "$pc" > "$STAGE/pkgconfig/$(basename "$pc")"
done

echo "==> done: $STAGE$NATIVE"
ls -l "$STAGE$NATIVE"/*.dylib
