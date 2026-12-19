#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Yuanhao Li
set -eu
cd "$(dirname "$0")/.."
exec zig build "$@" -Dkwemu-path=direct -Dkwemu-path-learn=true \
  -Dkwemu-path-shift=2 -Dkwemu-jit-region=4 -Dkwemu-jit-targets=0 \
  -Dkwemu-jit-threshold=262144 -Dkwemu-fuse=true -Dkwemu-predecode=true
