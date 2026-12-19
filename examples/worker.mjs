// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import {createEngine} from '../lib/index.mjs';

const bytes = async name => {
  const reply = await fetch(new URL('../zig-out/' + name, import.meta.url));
  if (!reply.ok) throw new Error('Run npm run build first');
  return new Uint8Array(await reply.arrayBuffer());
};
let guest, start, elapsed = 0;
self.onmessage = async ({data: {mode, steps}}) => {
  try {
    if (mode) {
      const [wasm, elf] = await Promise.all([bytes('unoarm.wasm'), bytes('sum.elf')]);
      guest = (await createEngine(wasm)).load(elf, {mode});
      start = guest.state().pc;
    }
    const before = performance.now();
    const state = steps ? guest.step(steps) : guest.state();
    if (steps) elapsed += performance.now() - before;
    postMessage({state, elapsed, start, result: new TextDecoder().decode(guest.output().stdout)});
  } catch (error) { postMessage({error: error.message}); }
};
