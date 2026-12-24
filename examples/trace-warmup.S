// SPDX-License-Identifier: GPL-2.0-or-later
// Independent three-way indirect cycles. Same arithmetic in each guest.
// The lengths bracket quarter- and eighth-threshold compilation.
.text
.global _start
_start:
  ldr x18,[sp]
  mov x12,#0
  mov x13,#0
  mov x14,#0
  mov x15,#0
  adr x9,lens
  sub x8,x18,#1
  ldr w20,[x9,x8,lsl #2]
  .rept 32
    mov x19,x20
    adr x9,1f
    adr x10,2f
    adr x11,3f
    br x9
1:  add x12,x12,#1
    eor x13,x13,x12
    add x14,x14,x13
    sub x15,x15,x12
    eor x13,x13,x15
    add x14,x14,#1
    add x15,x14,x15
    br x10
2:  eor x14,x14,x13
    add x13,x13,x15
    sub x15,x15,#2
    eor x13,x13,x12
    add x14,x14,x13
    add x13,x13,x14
    sub x15,x15,#1
    br x11
3:  add x15,x14,x15
    eor x13,x13,x15
    add x13,x13,x12
    add x14,x14,#1
    sub x15,x15,#2
    subs x19,x19,#1
    b.eq 4f
    br x9
4:
  .endr
  mov x0,#0
  mov x8,#93
  svc #0
.balign 4
lens:
 .word 512,1088,2048,2112,3072,4096,4224,6144,8192,8448,16384
