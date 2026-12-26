#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
set -eu
cd "$(dirname "$0")/.."
exec zig build "$@" -Dkwemu-path=direct -Dkwemu-path-learn=true \
  -Dkwemu-path-shift=2 -Dkwemu-jit-region=16 -Dkwemu-jit-targets=2 \
  -Dkwemu-jit-threshold=131072 -Dkwemu-fuse=true -Dkwemu-predecode=true
