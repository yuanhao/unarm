// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Sum 1..1,000,000. x19 retains the answer when the program exits.
.text
.global _start
_start:
    movz x20, #0x4240
    movk x20, #0xf, lsl #16
    mov x19, #0
1:  add x19, x19, x20
    subs x20, x20, #1
    b.ne 1b

    // Format the actual sum as decimal and write it to standard output.
    sub sp, sp, #32
    add x1, sp, #31
    mov w2, #10
    strb w2, [x1]
    mov x3, x19
    mov x4, #10
2:  udiv x5, x3, x4
    msub x6, x5, x4, x3
    add x6, x6, #48
    strb w6, [x1, #-1]!
    mov x3, x5
    cbnz x3, 2b
    add x2, sp, #32
    sub x2, x2, x1
    mov x0, #1
    mov x8, #64
    svc #0
    mov x0, #0
    mov x8, #93
    svc #0
