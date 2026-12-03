# Darling for a native Darwin kernel (FreeBSD/arm64)

This branch (`m5-freebsd`) builds Darling's Mach-O userland — dyld, libSystem,
libc, libpthread, libmalloc, libdispatch, objc4, CoreFoundation and the rest of
the `core` component — on a **FreeBSD/arm64 host**, for a **kernel that
implements Darwin's system call ABI itself**, instead of Linux + darlingserver.

That kernel is FreeBSD with two modules, in
[bjthompson805/freebsd-src, branch `darwin`](https://github.com/bjthompson805/freebsd-src/tree/darwin):

- `mach.ko`: Mach IPC (NextBSD's `compat/mach`), loadable;
- `darwin.ko`: a Mach-O image activator, Darwin's arm64 syscall ABI
  (`svc #0x80`, x16), the commpage, dyld loading and a Darwin root at
  `/compat/darwin`.

It is part of running macOS programs natively on an Apple M5 MacBook Air under
FreeBSD. Upstream Darling is unchanged in behavior: everything here is behind
two options that default to Darling's normal build.

## Options

| Option | Default | Effect |
|---|---|---|
| `DARLING_BUILD_LINUX` | `ON` | `OFF` skips what runs on Linux (darlingserver, mldr, the launcher, desktop integration, host tools for Linux) but keeps the build-time tools (ld64, ar, MIG). |
| `DARLING_NATIVE_KERNEL` | `OFF` | `ON` (needs `DARLING_BUILD_LINUX=OFF`): libsystem_kernel is Apple's libsyscall with its own `svc #0x80` stubs, without Darling's emulation layer or libkqueue. Code keeps `DARLING` (Darling's build fixes); runtime hooks into the emulation layer test `DARLING_NATIVE_KERNEL` and take Apple's paths (TSD in `tpidrro_el0`, nanosleep, fork hooks, posix_spawn). dyld gets native answers for its emulation hooks (`src/external/dyld/darling/src/native_kernel.c`). |
| `DARLING_NATIVE_MACHO_LIBS` | empty | Native kernel: the stage of `src/native/macho/build-native-libs.sh <dir>` (`<dir>/stage`). There is no ELF loader in a Darwin process, so the host libraries `wrap_elf()` would wrap (dbus, and for the GUI X11, Wayland, cairo, freetype, ...) are built from source as Mach-O and re-exported at `/usr/lib/native`. Run the script before configuring. |

Left out with `DARLING_NATIVE_KERNEL`: darling-dmg and DiskImageMounter (host FUSE),
fseventsd (Linux fanotify; nothing starts it). FSEvents runs on kqueue
(`src/frameworks/CoreServices/src/FSEvents/native_inotify.c`).

FreeBSD host fixes (any FreeBSD host, either option): the compiler include
probe (FreeBSD's libc has its own `stddef.h`), libc++ header order for host
tools, cctools' `HAVE_*`, migcom's headers, `mig.sh` via `/usr/bin/env bash`.

## Build

```sh
git clone --recurse-submodules -b m5-freebsd https://github.com/bjthompson805/darling
mkdir build && cd build
cmake -G Ninja ../darling -DCOMPONENTS=core -DDARLING_ARCHS=arm64 \
    -DDARLING_BUILD_LINUX=OFF -DDARLING_NATIVE_KERNEL=ON \
    -DCMAKE_C_COMPILER=clang19 -DCMAKE_CXX_COMPILER=clang++19
ninja
DESTDIR=$PWD/stage ninja install     # the Darwin root is stage/usr/local/libexec/darling
```

Needs `cmake`, `ninja`, `bison`, `flex`, `python3` and LLVM 19 from ports (its
clang resource directory has the full set of compiler headers).

## Submodules changed here

Forks with an `m5-freebsd` branch (`.gitmodules` points at them; every other
submodule points at darlinghq):

| Submodule | Fork | What changed |
|---|---|---|
| `src/external/xnu` | [darling-xnu](https://github.com/bjthompson805/darling-xnu/tree/m5-freebsd) | `DARLING_NATIVE_KERNEL` libsystem_kernel; Apple's TSD/CPU number in `os/tsd.h` |
| `src/external/cctools-port` | [cctools-port](https://github.com/bjthompson805/cctools-port/tree/m5-freebsd) | ld64, ar, misc build on FreeBSD |
| `src/external/bootstrap_cmds` | [darling-bootstrap_cmds](https://github.com/bjthompson805/darling-bootstrap_cmds/tree/m5-freebsd) | migcom builds on FreeBSD |
| `src/external/libc` | [darling-Libc](https://github.com/bjthompson805/darling-Libc/tree/m5-freebsd) | Apple's nanosleep on a native kernel |
| `src/external/libsystem` | [darling-Libsystem](https://github.com/bjthompson805/darling-Libsystem/tree/m5-freebsd) | no emulation/libkqueue hooks on a native kernel |
| `src/external/dyld` | [darling-dyld](https://github.com/bjthompson805/darling-dyld/tree/m5-freebsd) | `native_kernel.c` |

## Known gaps

- ICU's data file (`src/external/icu/darling/data/icudt78l.dat.xz`) is a Git
  LFS object missing from Darling's LFS server; the build needs it. A stand-in
  is the official ICU 78.1 data (`icu4c-78.1-data-bin-l.zip`, xz-compressed into
  that path), which lacks Apple's additions.
- WebKit and OpenJDK are only needed for headers; a sparse checkout of their
  `darling/include` is enough for `COMPONENTS=core`.
