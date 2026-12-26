// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Three pages per lap. The linker selects the spacing between pages.
.text
.global _start
_start:
    mov x19, #0
    movz x20, #0x10, lsl #16
.Lhead:
    add x19, x19, #1
    b .Ltwo
.section .second, "ax"
.Ltwo:
    add x19, x19, #2
    b .Lthree
.section .third, "ax"
.Lthree:
    add x19, x19, #4
    subs x20, x20, #1
    b.eq .Ldone
    b .Lhead
.Ldone:
    mov x0, #0
    mov x8, #93
    svc #0
