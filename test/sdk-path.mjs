// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
const variant = process.env.UNOARM_TEST_IR ?? '0';
if (!['0', '1', 'selective'].includes(variant)) throw Error('Expected UNOARM_TEST_IR=0, 1 or selective');
const folder = variant === '1' ? 'ir/' : variant === 'selective' ? 'selective/' : '';
export const sdkPath = new URL('../zig-out/' + folder + 'unoarm.wasm', import.meta.url);
