#!/bin/bash
# Builds linuxbtrfs.exe on Ubuntu. LKL and its compilers take long to build, so the workflow caches $OUT and them.
# Usage: LKL_SHA=... OUT=dir build.sh lkl
#        OUT=dir build.sh program <winfsp.msi> <output dir>
set -euxo pipefail
here=$(realpath "$(dirname "$0")/..")
cross=/opt/msys2-cross binutils=$HOME/lkl-binutils

if [ "$1" = lkl ]; then
    mkdir -p "$RUNNER_TEMP/lkl" && cd "$RUNNER_TEMP/lkl"
    git init -q .
    git fetch -q --depth 1 https://github.com/lkl/linux "$LKL_SHA"
    git checkout -q FETCH_HEAD
    for p in "$here"/patches/*.patch; do git apply -v "$p"; done
    # the packages it depends on have been split up since, so that some of their files are in two of them
    sed -i "s/-Sy --noconfirm/-Sy --overwrite '*' --noconfirm/" tools/lkl/scripts/win64-toolchain.sh
    grep -q overwrite tools/lkl/scripts/win64-toolchain.sh
    GITHUB_PATH= MSYS_CROSS_RELEASE=build-20261213.1 MSYS_CROSS_PREFIX=$cross BINUTILS_PREFIX=$binutils tools/lkl/scripts/win64-toolchain.sh
    export PATH="$binutils/bin:$cross/bin:$PATH"
    make -j"$(nproc)" -C tools/lkl CROSS_COMPILE=x86_64-w64-mingw32- "$PWD/tools/lkl/liblkl.a"
    grep -E 'CONFIG_(BTRFS_FS|ZSTD_COMPRESS|MMU|SMP|HZ|64BIT)=' .config || true
    mkdir -p "$OUT"
    cp -r tools/lkl/liblkl.a tools/lkl/include .config "$OUT/"
    exit 0
fi

msi=$(realpath "$2"); mkdir -p "$3"; dest=$(realpath "$3")

export PATH="$binutils/bin:$cross/bin:$PATH"
rm -rf "$RUNNER_TEMP/winfsp"; mkdir "$RUNNER_TEMP/winfsp"
msiextract -C "$RUNNER_TEMP/winfsp" "$msi" > /dev/null
dll=$(find "$RUNNER_TEMP/winfsp" -name winfsp-x64.dll | head -n1)
inc=$(dirname "$(find "$RUNNER_TEMP/winfsp" -path '*fuse/fuse.h' | head -n1)")/..

# the linker options are the ones LKL uses for its own Windows programs
x86_64-w64-mingw32-gcc -O2 -g -Wall -Wextra -Wno-unused-parameter -Wno-missing-field-initializers -fno-strict-aliasing \
    -D__USE_MINGW_ANSI_STDIO=1 -I"$OUT/include" -I"$OUT/include/mingw32" -I"$inc" \
    -Wl,--enable-auto-image-base -Wl,--image-base -Wl,0x10000000 -Wl,--enable-auto-import \
    -o "$dest/linuxbtrfs-symbols.exe" "$here/src/linuxbtrfs.c" "$OUT/liblkl.a" "$dll" -lws2_32
x86_64-w64-mingw32-strip -o "$dest/linuxbtrfs.exe" "$dest/linuxbtrfs-symbols.exe"
# TEMPORARY: the program before it had timings, to compare how long starting and stopping takes
x86_64-w64-mingw32-gcc -O2 -g -w -fno-strict-aliasing \
    -D__USE_MINGW_ANSI_STDIO=1 -I"$OUT/include" -I"$OUT/include/mingw32" -I"$inc" \
    -Wl,--enable-auto-image-base -Wl,--image-base -Wl,0x10000000 -Wl,--enable-auto-import \
    -o "$dest/old.exe" "$here/ci/old.c" "$OUT/liblkl.a" "$dll" -lws2_32
x86_64-w64-mingw32-strip "$dest/old.exe"
ls -l "$dest"
