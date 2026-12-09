#!/usr/bin/env bash
# Build the GNU toolchain for Renesas RX (GNURX) from Renesas's public sources.
#
# Produces, in $OUT_DIR:
#   gcc-<VERSION>-gnurx-elf-<arch>-linux.tar.xz   the toolchain
#   sources/                                     every source tarball used (GPL)
#
# The toolchain installs to $PREFIX, but it is relocatable: it can be extracted
# anywhere.
#
# Stages (ALL_STAGES below): binutils, a bootstrap GCC (C only), newlib,
# newlib-nano, the final GCC (C/C++, libgcc, libstdc++), libstdc++ again
# against newlib-nano, installing the nano libraries, stripping the target
# libraries, and GDB (with Python) with the RX simulator. Then packaging and
# scripts/check.sh.
#
# The target libraries are built to match Renesas's prebuilt toolchain object
# for object (scripts/compare-renesas.sh checks this): same flags, same source
# paths, same stripping.
#
# usage: build.sh              the whole build, then package and check
#        build.sh <stage> ...  only these stages ("package" and "run_checks"
#                              are also accepted); CI uses this to split the
#                              build into jobs
#
# Each finished stage leaves a stamp in $BUILD/.stamps and is skipped by later
# runs. To resume a failed build instead of starting over, keep $BUILD and the
# install directory between runs:
#   docker run --rm -v gnurx-build:/work/build -v gnurx-prefix:/opt/rbs/toolchain ...
# A stage that failed part way restarts from the beginning of that stage.
set -euo pipefail

VERSION=14.2.0.202607
TARGET=rx-elf
NAME=gcc-$VERSION-gnurx-elf
PREFIX=${PREFIX:-/opt/rbs/toolchain/$NAME}
ARCH=$(uname -m)
JOBS=${JOBS:-$(nproc)}
PKGVERSION="GNURX $VERSION source build"
PYTHON=${PYTHON:-/usr/bin/python3}

WORK=${WORK:-/work}
CACHE=${CACHE:-/cache}      # optional: reused source downloads
OUT_DIR=${OUT_DIR:-/out}
SRC=$WORK/src
BUILD=$WORK/build
# GCC and newlib are built from the same source paths as Renesas's build
# (`rx-elf-gcc -v` shows them). The paths end up in the target libraries, in
# __FILE__ strings such as assert() messages, so this keeps them identical.
RENESAS_ROOT=/builds/compiler_dev/gcc-rx
REPOS=$RENESAS_ROOT/build_scripts/../repos
GCC_SRC=$REPOS/gcc
NEWLIB_SRC=$REPOS/newlib-cygwin
NANO_PREFIX=$BUILD/nano-install
STAMPS=$BUILD/.stamps

# Flags for the target libraries, the ones Renesas used (no -g: their
# libraries have no debug info). newlib and libgloss, full and nano, are
# size-optimized with per-function sections; libgcc and libstdc++ use GCC's
# default -O2 (libstdc++ adds per-function sections itself).
NEWLIB_FLAGS="-Os -ffunction-sections -fdata-sections"
GCC_TARGET_FLAGS="-O2"

log() { printf '\n==> [%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

# Remove a finished build tree: a full build needs a lot of disk otherwise.
# Leave it first: GDB aborts when started from a deleted directory.
done_with() { cd "$WORK"; rm -rf "$1"; }

# Run a stage unless an earlier run already finished it.
stage() {
    if [[ -e "$STAMPS/$1" ]]; then
        log "$1: done in an earlier run, skipping"
        return
    fi
    "$1"
    mkdir -p "$STAMPS"
    touch "$STAMPS/$1"
}

fetch_sources() {
    log "Fetching sources"
    mkdir -p "$CACHE" "$SRC"
    local name sha url
    while read -r name sha url; do
        [[ -z "$name" || "$name" == \#* ]] && continue
        if ! echo "$sha  $CACHE/$name" | sha256sum -c --quiet - 2>/dev/null; then
            echo "downloading $name"
            curl -fsSL --retry 5 --retry-delay 10 -o "$CACHE/$name.part" "$url"
            mv "$CACHE/$name.part" "$CACHE/$name"
            echo "$sha  $CACHE/$name" | sha256sum -c -
        fi
    done < "$WORK/sources.txt"
}

extract_sources() {
    log "Extracting sources"
    # The Renesas archives have no top-level directory.
    local t dir
    mkdir -p "$RENESAS_ROOT/build_scripts" "$RENESAS_ROOT/repos"
    for t in binutils gcc newlib gdb; do
        case $t in
            gcc) dir=$GCC_SRC ;;
            newlib) dir=$NEWLIB_SRC ;;
            *) dir=$SRC/$t ;;
        esac
        rm -rf "${dir:?}"
        mkdir -p "$dir"
        tar xzf "$CACHE/$t.tar.gz" -C "$dir"
    done
    # GCC builds these in-tree, so the compiler doesn't depend on host
    # libraries. Same layout as gcc/contrib/download_prerequisites.
    local p
    for p in gmp-6.2.1.tar.bz2 mpfr-4.1.0.tar.bz2 mpc-1.2.1.tar.gz isl-0.24.tar.bz2; do
        tar xf "$CACHE/$p" -C "$GCC_SRC"
        ln -sfn "${p%.tar.*}" "$GCC_SRC/${p%%-*}"
    done
}

build_binutils() {
    log "binutils"
    rm -rf "$BUILD/binutils"
    mkdir -p "$BUILD/binutils" && cd "$BUILD/binutils"
    "$SRC/binutils/configure" --target=$TARGET --prefix="$PREFIX" \
        --with-pkgversion="$PKGVERSION" \
        --enable-plugins --enable-lto --disable-nls --disable-werror \
        --disable-gdb --disable-gdbserver --disable-sim
    make -j"$JOBS"
    make install-strip
    done_with "$BUILD/binutils"
}

# A C-only compiler with no libc, used to build newlib.
build_gcc_bootstrap() {
    log "bootstrap GCC"
    rm -rf "$BUILD/gcc1" "$BUILD/gcc1-install"
    mkdir -p "$BUILD/gcc1" && cd "$BUILD/gcc1"
    "$GCC_SRC/configure" --target=$TARGET --prefix="$BUILD/gcc1-install" \
        --with-pkgversion="$PKGVERSION" \
        --enable-languages=c --without-headers --with-newlib \
        --disable-shared --disable-libssp --disable-nls --disable-lto \
        --with-as="$PREFIX/bin/$TARGET-as" --with-ld="$PREFIX/bin/$TARGET-ld"
    make -j"$JOBS" all-gcc
    make install-gcc
}

# $1: build dir, $2: prefix, $3: target CFLAGS, rest: extra configure options
build_newlib() {
    local dir=$1 prefix=$2 cflags=$3
    shift 3
    rm -rf "$dir"
    mkdir -p "$dir" && cd "$dir"
    PATH="$BUILD/gcc1-install/bin:$PATH" \
    CFLAGS_FOR_TARGET="$cflags" \
    "$NEWLIB_SRC/configure" --target=$TARGET --prefix="$prefix" \
        --disable-nls "$@"
    PATH="$BUILD/gcc1-install/bin:$PATH" make -j"$JOBS"
    PATH="$BUILD/gcc1-install/bin:$PATH" make install
    done_with "$dir"
}

build_newlib_full() {
    log "newlib"
    # Matches the Renesas newlib.h (only _WANT_IO_LONG_LONG is non-default).
    build_newlib "$BUILD/newlib" "$PREFIX" "$NEWLIB_FLAGS" \
        --enable-newlib-io-long-long
}

build_newlib_nano() {
    log "newlib-nano"
    # Matches the Renesas include/newlib-nano/newlib.h.
    build_newlib "$BUILD/newlib-nano" "$NANO_PREFIX" "$NEWLIB_FLAGS" \
        --enable-newlib-io-long-long \
        --enable-newlib-reent-small \
        --enable-newlib-nano-malloc \
        --enable-newlib-nano-formatted-io \
        --disable-newlib-fvwrite-in-streamio \
        --disable-newlib-fseek-optimization \
        --disable-newlib-wide-orient \
        --disable-newlib-unbuf-stream-opt
}

# $1: build dir, $2: prefix, rest: extra configure options
configure_gcc() {
    local dir=$1 prefix=$2
    shift 2
    rm -rf "$dir"
    mkdir -p "$dir" && cd "$dir"
    # The options from the Renesas binary's `rx-elf-gcc -v`, plus --disable-nls.
    CFLAGS_FOR_TARGET="$GCC_TARGET_FLAGS" CXXFLAGS_FOR_TARGET="$GCC_TARGET_FLAGS" \
    "$GCC_SRC/configure" --target=$TARGET --prefix="$prefix" \
        --with-pkgversion="$PKGVERSION" \
        --enable-languages=c,c++ --disable-shared --with-newlib --enable-lto \
        --enable-plugins --enable-gold --disable-libssp --disable-libstdcxx-pch \
        --with-gnu-as --with-gnu-ld --disable-nls "$@"
}

build_gcc_final() {
    log "final GCC"
    configure_gcc "$BUILD/gcc2" "$PREFIX"
    make -j"$JOBS"
    make install-strip
    done_with "$BUILD/gcc2"
    done_with "$BUILD/gcc1"
    done_with "$BUILD/gcc1-install"
}

# libstdc++ built against the newlib-nano headers, for libstdc++_nano.a.
# Renesas's differs from the regular libstdc++.a in ios_init.o, whose stack
# frame depends on the size of newlib's FILE. GCC finds the nano headers and
# libraries because they are installed under its prefix.
build_libstdcxx_nano() {
    log "libstdc++ for newlib-nano"
    configure_gcc "$BUILD/gcc3" "$NANO_PREFIX" \
        --with-as="$PREFIX/bin/$TARGET-as" --with-ld="$PREFIX/bin/$TARGET-ld"
    make -j"$JOBS" all-gcc
    make -j"$JOBS" all-target-libgcc
    make -j"$JOBS" all-target-libstdc++-v3
    make install-target-libstdc++-v3
    done_with "$BUILD/gcc3"
}

# Install the nano libraries next to the full ones, under the names that
# nano.specs (from libgloss) links against.
install_nano_libs() {
    log "Installing newlib-nano libraries"
    local dir
    while IFS=';' read -r dir _; do
        local lib=$PREFIX/$TARGET/lib/$dir nlib=$NANO_PREFIX/$TARGET/lib/$dir
        cp "$nlib/libc.a" "$lib/libc_nano.a"
        cp "$nlib/libg.a" "$lib/libg_nano.a"
        cp "$nlib/libstdc++.a" "$lib/libstdc++_nano.a"
        cp "$nlib/libsupc++.a" "$lib/libsupc++_nano.a"
    done < <("$PREFIX/bin/$TARGET-gcc" -print-multi-lib)
    mkdir -p "$PREFIX/$TARGET/include/newlib-nano"
    cp "$NANO_PREFIX/$TARGET/include/newlib.h" "$PREFIX/$TARGET/include/newlib-nano/"
    done_with "$NANO_PREFIX"
}

# GDB uses the Renesas fork's big-endian code fixes and RXv2/RXv3 registers.
# The tarball is a combined binutils-gdb tree; only GDB and the simulator
# (rx-elf-run) are built from it.
build_gdb() {
    log "GDB"
    rm -rf "$BUILD/gdb"
    mkdir -p "$BUILD/gdb" && cd "$BUILD/gdb"
    # --with-python / --with-expat make configure fail rather than silently
    # building without them.
    "$SRC/gdb/configure" --target=$TARGET --prefix="$PREFIX" \
        --with-pkgversion="$PKGVERSION" \
        --with-python="$PYTHON" --with-expat --enable-tui \
        --disable-nls --disable-werror \
        --disable-binutils --disable-gas --disable-ld --disable-gold \
        --disable-gprof --disable-gprofng
    make -j"$JOBS" all-gdb all-sim
    make install-strip-gdb install-strip-sim
    done_with "$BUILD/gdb"
}

# Renesas's target libraries keep only the symbols that linking needs (no
# file or section symbols), as `strip --strip-unneeded` leaves them.
#
# newlib installs libg.a as a hard link to libc.a. strip rewrites a file with
# several links in place, so two strips running on the two names at once
# corrupt it. Strip each inode once: the other name sees the result.
strip_target_libs() {
    log "Stripping target libraries"
    find "$PREFIX/$TARGET/lib" "$PREFIX/lib/gcc/$TARGET" \
        -path "$PREFIX/lib/gcc/$TARGET/*/plugin" -prune -o \
        -type f \( -name '*.a' -o -name '*.o' \) -printf '%i\t%p\0' |
        sort -z -u -t $'\t' -k1,1 | cut -z -f2- |
        xargs -0 -P "$JOBS" -n 16 "$PREFIX/bin/$TARGET-strip" --strip-unneeded
}

install_notices() {
    log "Installing license notices"
    local doc=$PREFIX/share/doc/gnurx
    mkdir -p "$doc"
    cp "$GCC_SRC/COPYING" "$GCC_SRC/COPYING3" "$GCC_SRC/COPYING.LIB" \
       "$GCC_SRC/COPYING3.LIB" "$GCC_SRC/COPYING.RUNTIME" "$doc/"
    cp "$NEWLIB_SRC/COPYING.NEWLIB" "$NEWLIB_SRC/COPYING.LIBGLOSS" "$doc/"
    cat > "$doc/README" <<EOF
GNU toolchain for Renesas RX, version $VERSION, built from the GNURX sources
that Renesas publishes at https://llvm-gcc-renesas.com/rx/rx-latest-source-code/
(binutils 2.44, GCC 14.2, newlib 4.4.0, GDB 16.2).

The complete corresponding source code is attached to the release that this
build came from. GCC, binutils and GDB are under the GNU GPL (see COPYING3);
the GCC runtime libraries are covered by the GCC Runtime Library Exception
(COPYING.RUNTIME); newlib and libgloss are under the licenses in
COPYING.NEWLIB and COPYING.LIBGLOSS.

This is an independent build, not a Renesas or CyberThor product. Renesas's
own prebuilt toolchain and support are at https://llvm-gcc-renesas.com.
EOF
}

package() {
    log "Packaging"
    mkdir -p "$OUT_DIR/sources"
    local tarball=$OUT_DIR/$NAME-$ARCH-linux.tar.xz
    tar -C "$(dirname "$PREFIX")" -cf - "$NAME" | xz -T0 -6 > "$tarball"
    local name sha url
    while read -r name sha url; do
        [[ -z "$name" || "$name" == \#* ]] && continue
        cp "$CACHE/$name" "$OUT_DIR/sources/"
    done < "$WORK/sources.txt"
    # The container runs as root; OUT_OWNER=uid:gid hands the files back.
    if [[ -n "${OUT_OWNER:-}" ]]; then
        chown -R "$OUT_OWNER" "$OUT_DIR"
    fi
    ls -la "$OUT_DIR" "$OUT_DIR/sources"
}

run_checks() {
    log "Checking the toolchain"
    "$WORK/scripts/check.sh" "$PREFIX"
}

# The full build, in order. CI runs it in several jobs, a few stages each, so
# each job fits in the runners' time limit (see .github/workflows/build.yml).
ALL_STAGES=(
    build_binutils build_gcc_bootstrap build_newlib_full build_newlib_nano
    build_gcc_final build_libstdcxx_nano
    install_nano_libs strip_target_libs build_gdb
)

# usage: build.sh [stage ...]
# With no arguments, runs every stage, then packages and checks the result.
# With arguments, runs only the named stages (and "package" / "run_checks").
main() {
    export PATH="$PREFIX/bin:$PATH"
    mkdir -p "$BUILD"
    local s
    for s in "$@"; do
        if ! declare -F "$s" > /dev/null; then
            echo "unknown stage: $s (stages: ${ALL_STAGES[*]} package run_checks)" >&2
            exit 2
        fi
    done
    fetch_sources
    extract_sources
    if (( $# )); then
        for s in "$@"; do
            case $s in
                package|run_checks) install_notices; "$s" ;;
                *) stage "$s" ;;
            esac
        done
        log "Done: $*"
        return
    fi
    for s in "${ALL_STAGES[@]}"; do
        stage "$s"
    done
    install_notices
    # Package first, so a failed check still leaves the tarball to inspect.
    package
    run_checks
    log "Done"
}

# Sourcing the script (for experiments) defines the stages without running them.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
