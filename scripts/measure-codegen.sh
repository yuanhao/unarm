#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
set -eu
cd "$(dirname "$0")/.."
if [ "$#" -eq 0 ]; then
  sh scripts/fixture.sh
  set -- zig-out/integer.elf
fi
sh scripts/engine.sh a64-precompile -Dunoarm-optimize=false --prefix zig-out/codegen/baseline
sh scripts/engine.sh a64-precompile --prefix zig-out/codegen/opt
sh scripts/engine.sh a64-precompile -Dunoarm-compact=true --prefix zig-out/codegen/compact
sh scripts/engine.sh a64-precompile -Dunoarm-ir=true --prefix zig-out/codegen/ir
exec node examples/measure-codegen.mjs "$@"
