// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// A synthetic loop with a constant comparison and a runtime loop exit.
// The untaken branch must still cost one guest instruction per iteration.
.text
.global _start
_start:
    mov x19, #0
    mov x20, #65536
1:  mov w0, #-1
    cmn w0, #1
    csel x1, x20, xzr, eq
    b.cc 2f
    mov x2, #3
    mul x3, x1, x2
    add x19, x19, x3
    subs x20, x20, #1
    b.ne 1b
    mov x0, #0
    mov x8, #93
    svc #0
2:  mov x0, #1
    mov x8, #93
    svc #0
