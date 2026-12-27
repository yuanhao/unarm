// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
const variant = process.env.UNARM_TEST_IR ?? '0';
if (!['0', '1', 'selective', 'multicore'].includes(variant)) throw Error('Expected UNARM_TEST_IR=0, 1, selective or multicore');
const folder = variant === '1' ? 'ir/' : variant === '0' ? '' : variant + '/';
export const sdkPath = new URL('../zig-out/' + folder + 'unarm.wasm', import.meta.url);
