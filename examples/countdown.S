// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Build an ASCII countdown in guest memory and write it to stdout.
.text
.global _start
_start:
    sub sp, sp, #16
    mov x1, sp
    mov x2, #5
1:  add w3, w2, #48
    strb w3, [x1], #1
    subs x2, x2, #1
    b.ne 1b
    mov w3, #10
    strb w3, [x1]
    mov x0, #1
    mov x1, sp
    mov x2, #6
    mov x8, #64
    svc #0
    mov x0, #0
    mov x8, #93
    svc #0
