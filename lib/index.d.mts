// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
export type Mode = 'jit' | 'decoded' | 'reference'
export interface Options {
  /** Complete argv, including the program name. */
  argv?: readonly string[]
  /** Fixed stdin bytes. Strings are UTF-8. Reads after the last byte return EOF. */
  stdin?: string | Uint8Array
  /** Explicit guest environment. Replaces the built-in defaults if provided. */
  env?: Readonly<Record<string, string>>
  /** Read-only memory files indexed by absolute guest path. */
  files?: Readonly<Record<string, string | Uint8Array>>
  /** Drive clock_gettime from retired instructions at 10 ns per instruction. */
  deterministic?: boolean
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
  /** Stop before executing any of up to 256 PCs, including the initial PC. */
  runUntil(budget: number, breakpoints: readonly bigint[]): State
  /** Copy up to 1 MiB of readable guest virtual memory without changing guest state. */
  readMemory(address: bigint, length: number): Uint8Array
  output(): Output
}
export interface Engine {
  load(elf: Uint8Array, options?: Options): Guest
  run(elf: Uint8Array, options?: Options & {budget?: number}): State & Output
}
export interface CodeCacheOptions {
  /** 1–8,192 entries. Default 512. */
  maxEntries?: number
  /** Generated Wasm bytes, excluding host memory overhead. 1 byte to 64 MiB. Default 4 MiB. */
  maxBytes?: number
}
export interface CodeWarmup {
  /** Maximum modules to compile, newest first. Default 8. Zero defers all work. */
  maxModules?: number
  /** Maximum total input bytes to compile. Default 64 KiB. */
  maxBytes?: number
}
export interface CodeCache {
  stats(): {entries: number, bytes: number, resident: number, hits: number, misses: number,
    evictions: number, bypassed: number, precompiled: number, lazyCompiles: number}
  /** Snapshot of generated Wasm bytecode in least-to-most recently used order. */
  snapshot(): Promise<Uint8Array>
  /** Validate a trusted snapshot, warm recent modules within the budget and replace entries atomically. */
  restore(snapshot: Uint8Array, budget?: CodeWarmup): Promise<void>
  /** Compile another bounded batch without changing recency order. */
  warmup(budget?: CodeWarmup): Promise<{modules: number, bytes: number}>
  /** Discard entries. Cumulative counters and running instances are unaffected. */
  clear(): void
}
export declare function createCodeCache(options?: CodeCacheOptions): CodeCache
export declare function createEngine(source: BufferSource | WebAssembly.Module, options?: {cache?: CodeCache}): Promise<Engine>
