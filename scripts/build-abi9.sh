#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
# Build the two kernel libraries using the caller's unkernel ABI 9 sources.
# Run only with trusted source trees. No download or in-place patching.
set -eu
test_all=false
multicore=false
baseline=false
adaptive=false
mode=proven
usage() {
    echo "usage: $0 [--test] [--control|--compact|--selective|--ir] [--baseline] [--adaptive] [--multicore] UNKERNEL_SOURCE NEW_OUTPUT_DIRECTORY" >&2
    exit 2
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --test) test_all=true ;;
        --control|--compact|--selective|--ir)
            [ "$mode" = proven ] || usage
            mode=${1#--}
            ;;
        --baseline) baseline=true ;;
        --adaptive) baseline=true; adaptive=true ;;
        --multicore) multicore=true ;;
        --) shift; break ;;
        -*) usage ;;
        *) break ;;
    esac
    shift
done
[ "$#" = 2 ] || usage
src=$(CDPATH= cd "$1" && pwd)
root=$(CDPATH= cd "$(dirname "$0")/.." && pwd)
out=$2
if ! grep -qx '#define KW_ABI_VERSION 9' "$src/include/kw_emu.h"; then
    echo "expected an unkernel tree with KW_ABI_VERSION 9" >&2
    exit 1
fi
# The ABI number stayed at 9 when kwemu reserved two i32 locals and
# packed the member into cur_slot. Reject pre-change sources explicitly.
if ! grep -q '^pub const l_x32:' "$src/src/a64/jit/common.zig" ||
    ! grep -q '^pub const l_e32:' "$src/src/a64/jit/common.zig"; then
    echo "expected kwemu with memory32 locals and packed members (unkernel 9778918)" >&2
    exit 1
fi
if [ -e "$out" ] || [ -L "$out" ]; then
    echo "choose a new output directory: $out" >&2
    exit 1
fi
mkdir -p "$(dirname "$out")"
work=$(mktemp -d "$(dirname "$out")/.unarm.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
(
    cd "$work"
    cp -R "$src/build.zig" "$src/build.zig.zon" "$src/src" "$src/include" "$src/test" .
    patch -f -F 0 -p1 < "$root/compat/abi9/compiler.patch"
    mkdir src/a64/compiler
    for part in ir lift optimize known_bits proven wasm pipeline policy baseline adaptive region_inputs templates; do
        cp "$root/src/a64/compiler/$part.zig" src/a64/compiler/
    done
    patch -f -F 0 -p1 < "$root/compat/abi9/templates.patch"
    cp "$root/compat/abi9/abi9.zig" src/a64/compiler/
    cp "$root/src/a64/jit/optimizer.zig" src/a64/jit/
    mkdir -p pair/include
    cp include/kw_emu.h pair/include/
    # The kernel hashes both archives. Use a fixed member name so a
    # temporary Zig cache path never changes that identity.
    build_abi9() {
        zig build "$@" -Dunarm-mode="$mode" -Dunarm-baseline="$baseline" -Dunarm-adaptive="$adaptive" -j"${JOBS:-2}"
    }
    for variant in up smp; do
        atomics=false
        sharing=false
        if [ "$variant" = smp ]; then
            atomics=true
            sharing=$multicore
        fi
        build_abi9 abi9-cpu -Dkwemu-jit=true -Dkwemu-atomics="$atomics" -Dunarm-multicore="$sharing" --prefix "$variant"
        mkdir -p "pair/$variant/lib"
        zig ar rcsD "pair/$variant/lib/libkwemu.a" "$variant/lib/kwemu.o"
        build_abi9 abi9-harness -Dkwemu-jit=true -Dkwemu-atomics="$atomics" -Dunarm-multicore="$sharing" -Dabi9-prebuilt=true --prefix "pair/$variant"
    done
    cmp include/kw_emu.h "$src/include/kw_emu.h"
    printf '{"mode":"%s","baseline":%s,"adaptive":%s,"multicore":%s}\n' "$mode" "$baseline" "$adaptive" "$multicore" > pair/policy.json
    node "$root/compat/abi9/verify.mjs" pair --record
    if "$test_all"; then
        build_abi9 test -Dunarm-multicore="$multicore"
    fi
)
mv "$work/pair" "$out"
