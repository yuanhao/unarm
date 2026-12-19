// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
export type Mode = 'jit' | 'decoded' | 'reference'
export interface Options {
  /** Complete argv, including the program name. */
  argv?: readonly string[]
  mode?: Mode
  /** Enable direct transfers between JIT modules on engines with Wasm tail calls. */
  chain?: boolean
  /** Combined stdout and stderr byte limit. */
  maxOutput?: number
}
export interface State {
  exitCode: number | null
  instructions: bigint
  syscalls: bigint
  pc: bigint
  sp: bigint
  x: bigint[]
  nzcv: number
  jit: {compiled: number, failures: number, bytes: number, chaining: boolean}
}
export interface Output {stdout: Uint8Array, stderr: Uint8Array}
export interface Guest {
  state(): State
  step(budget?: number): State
  output(): Output
}
export interface Engine {
  load(elf: Uint8Array, options?: Options): Guest
  run(elf: Uint8Array, options?: Options & {budget?: number}): State & Output
}
export declare function createEngine(source: BufferSource | WebAssembly.Module): Promise<Engine>
