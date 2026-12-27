#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
# Build the two kernel libraries using the caller's unkernel ABI 9 sources.
# Run only with trusted source trees. No download or in-place patching.
set -eu
test_all=false
if [ "${1:-}" = --test ]; then
    test_all=true
    shift
fi
[ "$#" = 2 ] || { echo "usage: $0 [--test] UNKERNEL_SOURCE NEW_OUTPUT_DIRECTORY" >&2; exit 2; }
src=$(CDPATH= cd "$1" && pwd)
root=$(CDPATH= cd "$(dirname "$0")/.." && pwd)
out=$2
if ! grep -qx '#define KW_ABI_VERSION 9' "$src/include/kw_emu.h"; then
    echo "expected an unkernel tree with KW_ABI_VERSION 9" >&2
    exit 1
fi
if [ -e "$out" ] || [ -L "$out" ]; then
    echo "choose a new output directory: $out" >&2
    exit 1
fi
mkdir -p "$(dirname "$out")"
work=$(mktemp -d "$(dirname "$out")/.unoarm.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
(
    cd "$work"
    cp -R "$src/build.zig" "$src/build.zig.zon" "$src/src" "$src/include" "$src/test" .
    patch -f -F 0 -p1 < "$root/compat/abi9/compiler.patch"
    mkdir src/a64/compiler
    for part in ir lift optimize known_bits proven wasm; do
        cp "$root/src/a64/compiler/$part.zig" src/a64/compiler/
    done
    cp "$root/compat/abi9/abi9.zig" src/a64/compiler/
    cp "$root/src/a64/jit/optimizer.zig" src/a64/jit/
    mkdir -p pair/include
    cp include/kw_emu.h pair/include/
    # The kernel hashes both archives. Use a fixed member name so a
    # temporary Zig cache path never changes that identity.
    for variant in up smp; do
        atomics=false
        if [ "$variant" = smp ]; then atomics=true; fi
        zig build abi9-cpu -Dkwemu-jit=true -Dkwemu-atomics="$atomics" --prefix "$variant" -j"${JOBS:-2}"
        mkdir -p "pair/$variant/lib"
        zig ar rcsD "pair/$variant/lib/libkwemu.a" "$variant/lib/kwemu.o"
        zig build abi9-harness -Dkwemu-jit=true -Dkwemu-atomics="$atomics" -Dabi9-prebuilt=true --prefix "pair/$variant" -j"${JOBS:-2}"
    done
    cmp include/kw_emu.h "$src/include/kw_emu.h"
    node "$root/compat/abi9/verify.mjs" pair --record
    if "$test_all"; then
        zig build test -j"${JOBS:-2}"
    fi
)
mv "$work/pair" "$out"
