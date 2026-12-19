// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Exercise the integer optimizer. This deliberately redundant program tests
// code selection and architectural equivalence, not application performance.
.text
.global _start
_start:
    mov x19, #0
    mov x20, #0x4000
    movk x20, #3, lsl #16
1:  movz x1, #0x8001
    movk x1, #0xabcd, lsl #16
    movk x1, #0xcdef, lsl #32
    movk x1, #0xfedc, lsl #48
    add x2, x19, x1
    add x3, x19, x1
    add x2, x2, x2
    add w2, w2, #1
    eor x4, x3, x2
    add x19, x4, x20
    subs x20, x20, #1
    b.ne 1b
    mov x0, #0
    mov x8, #93
    svc #0
