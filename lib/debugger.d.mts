// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import type {Engine, Options, State, Guest} from './index.mjs'
export interface Replay {
  format: 'unarm/replay/1'
  instructions: number
  input: string
  state: string
}
export interface Debugger extends Pick<Guest, 'state' | 'output' | 'readMemory' | 'step'> {
  seek(index: bigint): State
  back(count?: number): State
  restart(): State
  resume(budget?: number): State
  breakpoints(): bigint[]
  setBreakpoint(pc: bigint, enabled?: boolean): boolean
  save(): Promise<Replay>
  restore(record: Replay | (Omit<Replay, 'format'> & {format: 'unoarm/replay/1'}), limit?: number): Promise<State>
}
export declare function createDebugger(engine: Engine, elf: Uint8Array, options?: Omit<Options, 'deterministic'>): Debugger
