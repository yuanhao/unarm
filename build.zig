// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
const std = @import("std");
const PathEngine = enum { off, direct, structured };

// The guest CPU is AArch64: src/a64 on top of the MMU, block cache and JIT
// core in src/emu and the shared types and softfloat in src/cpu.

/// AArch64 guests (static aarch64-linux-musl C, test/guest/a64/), run under kwemu's
/// kw_a64_run and under qemu-aarch64 by test/a64-test.mjs (outputs must match).
const a64_guests = [_][]const u8{
    "hello",
    "inttest",
    "simdmovetest",
    "cryptotest",
    "atomictest",
    "lsetest",
    "simdtest",
    "fptest",
    "simdfptest",
    "dottest",
    "bench",
};
/// A64 builds of portable C guests outside test/guest/a64 (name, source).
const a64_ports = [_][2][]const u8{
    .{ "kbench", "test/guest/kbench.c" },
};
pub fn build(b: *std.Build) void {
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode for the native library and harness (default: ReleaseFast)") orelse .ReleaseFast;
    const native = b.standardTargetOptions(.{});

    // ---- kwemu: the CPU core as a library for the real kernel -----------------
    // wasm64 relocatable object + static archive with the C ABI of
    // include/kw_emu.h. wasm features: memory64 plus what the kernel's C
    // objects (clang's generic cpu) need anyway: bulk memory, sign-ext,
    // nontrapping-fptoint and mutable globals. No threads/atomics/TLS,
    // unless -Dkwemu-atomics (below).
    const lib_optimize = b.option(std.builtin.OptimizeMode, "lib-optimize", "Optimization mode for libkwemu (default: ReleaseFast)") orelse .ReleaseFast;
    const stats = b.option(bool, "kwemu-stats", "kwemu: block-cache counters (kw_debug_stats export, printed by the harness; default: false)") orelse false;
    // JIT tier (src/emu/jitcore.zig, src/a64/jit): hot blocks are compiled to wasm through the
    // optional host imports unkernel.kw_host_jit_{caps,compile,free}. wasm64
    // only; off by default (the object then has no `unkernel` imports). The
    // tests build a JIT-enabled harness and unit-test module regardless.
    const jit = b.option(bool, "kwemu-jit", "kwemu: wasm JIT tier, needs the unkernel.kw_host_jit_* host imports (default: false)") orelse false;
    const jit_threshold = b.option(u32, "kwemu-jit-threshold", "kwemu: retired instructions in a block before it is compiled (default: 131072)") orelse 1 << 17;
    const optimize_a64 = b.option(bool, "unarm-optimize", "Optimize A64 integer runs before emitting Wasm") orelse true;
    const full_pairs = b.option(bool, "unarm-full-pairs", "Inline the extended ARM64 pair set for comparison") orelse false;
    const adaptive = b.option(bool, "unarm-adaptive", "Adapt admission to loop cost and code cache pressure") orelse false;
    const baseline = b.option(bool, "unarm-baseline", "Lower short register-only ARM64 loops directly to Wasm") orelse adaptive;
    if (adaptive and !baseline) @panic("adaptive admission requires the baseline compiler");
    if (baseline and !optimize_a64) @panic("baseline requires -Dunarm-optimize=true");
    const multicore = b.option(bool, "unarm-multicore", "Coordinate A64 translation and share Wasm templates within a VM") orelse false;
    const compact_a64 = b.option(bool, "unarm-compact", "Use compact Wasm selection in the optimizing compiler") orelse false;
    if (compact_a64 and !optimize_a64) @panic("compact selection requires -Dunarm-optimize=true");
    // Omitted flags choose the proof-gated pipeline. Preserve existing explicit
    // experiments, including false as an opt-out for the build 422 control.
    const selective = b.option(bool, "unarm-selective", "Use the broader heuristic IR policy");
    const ir = b.option(bool, "unarm-ir", "Force full IR (true) or the build 422 integer optimizer (false)");
    const proven_ir = optimize_a64 and !compact_a64 and ir == null and selective == null;
    const selective_ir = selective orelse false;
    const unarm_ir = ir orelse (proven_ir or selective_ir);
    if (selective_ir and !unarm_ir) @panic("selective compilation requires the IR compiler");
    if (unarm_ir and !optimize_a64) @panic("the IR compiler requires -Dunarm-optimize=true");
    const jit_targets = b.option(u32, "kwemu-jit-targets", "kwemu: max inline JIT targets per indirect branch (default 16)") orelse 16;
    if (jit_targets > 16) @panic("kwemu-jit-targets must be 0..16");
    const path_engine = b.option(PathEngine, "kwemu-path", "ARM64 path compiler (off, direct, structured)") orelse .off;
    const path_learn = b.option(bool, "kwemu-path-learn", "Group observed ARM64 paths and specialize repeated exits") orelse false;
    const path_shift = b.option(u32, "kwemu-path-shift", "Try stable paths at threshold >> N (0..4, default 0)") orelse 0;
    const path_selective = b.option(bool, "kwemu-path-selective", "Compile early only for loops or register jumps, with a compact emitter") orelse false;
    if (path_selective and path_shift == 0) @panic("selective paths require an early path shift");
    if (path_shift > 4 or (path_shift != 0 and !path_learn) or (path_learn and path_engine == .off)) @panic("path learning needs a path engine; shift needs learning and must be 0..4");
    const learn_exit = b.option(bool, "kwemu-learn-exit", "A64: use early side exits to bound future decodes") orelse false;
    const predecode = b.option(bool, "kwemu-predecode", "kwemu: revalidate A64 remaps and reuse intact ops from the previous nursery (JIT builds)") orelse false;
    const interactive = b.option(bool, "kwemu-interactive", "kwemu: allow the host to accelerate JIT admission during interaction") orelse false;
    const runs = b.option(bool, "kwemu-runs", "kwemu: interpret A64 paired load, paired store and move runs with one dispatch") orelse false;
    const pairs = b.option(bool, "unarm-pairs", "Cache short A64 instruction groups before JIT compilation") orelse true;
    const fuse = b.option(bool, "kwemu-fuse", "kwemu: dispatch a consecutive A64 flag operation and conditional side exit together") orelse false;
    const jit_region = b.option(u32, "kwemu-jit-region", "kwemu: limit blocks per JIT region (1..16, default 16)") orelse 16;
    if (jit_region == 0 or jit_region > 16) @panic("kwemu-jit-region must be 1..16");
    const jit_dense = b.option(bool, "kwemu-jit-dense", "kwemu: trade unused region members for twice as many JIT slots (region <= 4)") orelse false;
    if (jit_dense and jit_region > 4) @panic("kwemu-jit-dense requires kwemu-jit-region <= 4");
    const jit_narrow = b.option(bool, "kwemu-jit-narrow", "kwemu: narrow TLB addends for memory32 (default false)") orelse false;
    const jit_grow = b.option(u32, "kwemu-jit-grow", "kwemu: exits from a region towards a compiled block before it joins the region (default: 32768 per KiB of the region's module; 0 = never)") orelse 32768;
    const jit_chain_grow_shift = b.option(u32, "kwemu-jit-chain-grow-shift", "kwemu: exits that stay in compiled code count 2^-N towards region growth (default 0)") orelse 0;
    // wasm atomics in the wasm64 objects, so that a kernel linked with
    // --shared-memory (wasm-ld refuses objects without atomics and bulk
    // memory) can include kwemu. With them (core.smp) exclusives and LSE atomics
    // are atomic, a store-exclusive a compare-and-swap against the value the
    // load-exclusive read, and barriers full barriers, for an SMP kernel's
    // CPUs on one memory.
    const atomics = b.option(bool, "kwemu-atomics", "kwemu: build the wasm64 objects with the atomics feature, for a shared-memory kernel (default: false)") orelse false;
    // Shared-memory Linux workloads pay for extra prologue loads and address
    // guards even on short paths. Keep reuse available as an explicit opt-in.
    const region_reuse = (b.option(bool, "unarm-region-reuse", "Reuse loop inputs and checked addresses across ARM64 blocks (default: off with kwemu-atomics, on otherwise)") orelse !atomics) and proven_ir;
    // kw_run = the A64 reference loop (src/a64/run.zig runRef) instead of
    // the decoded-op tier: the oracle, for comparisons in the kernel.
    const a64_ref = b.option(bool, "kwemu-a64-ref", "kwemu: kw_run runs the A64 reference interpreter instead of the decoded-op tier (default: false)") orelse false;
    // Programs of the A64 tier's randomized block fuzz (src/a64/tier_tests.zig)
    // in `zig build test`, and the first seed.
    const a64_fuzz = b.option(u32, "kwemu-a64-fuzz", "kwemu: programs in the A64 tier-vs-reference block fuzz of zig build test (default: 0 = 300)") orelse 0;
    const a64_fuzz_seed = b.option(u64, "kwemu-a64-fuzz-seed", "kwemu: first seed of the A64 block fuzz (default: 1)") orelse 1;
    const kw_opts_mod = kwOptions(b, stats, jit, jit_threshold, jit_grow, jit_chain_grow_shift, jit_region, jit_dense, jit_narrow, jit_targets, optimize_a64, compact_a64, unarm_ir, selective_ir, proven_ir, region_reuse, full_pairs, baseline, adaptive, multicore, predecode, path_engine, path_learn, path_shift, path_selective, learn_exit, pairs, fuse, runs, interactive, a64_ref, a64_fuzz, a64_fuzz_seed);
    const kw_opts_jit_mod = if (jit) kw_opts_mod else kwOptions(b, stats, true, jit_threshold, jit_grow, jit_chain_grow_shift, jit_region, jit_dense, jit_narrow, jit_targets, optimize_a64, compact_a64, unarm_ir, selective_ir, proven_ir, region_reuse, full_pairs, baseline, adaptive, multicore, predecode, path_engine, path_learn, path_shift, path_selective, learn_exit, pairs, fuse, runs, interactive, a64_ref, a64_fuzz, a64_fuzz_seed);
    const wasm64 = b.resolveTargetQuery(.{
        .cpu_arch = .wasm64,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
        .cpu_features_add = std.Target.wasm.featureSet(if (atomics)
            &.{ .bulk_memory, .sign_ext, .nontrapping_fptoint, .mutable_globals, .atomics }
        else
            &.{ .bulk_memory, .sign_ext, .nontrapping_fptoint, .mutable_globals }),
    });
    const kw_h_wasm = kwHeader(b, wasm64, lib_optimize);
    const kw_h_native = kwHeader(b, native, optimize);
    const lib_wasm_mod = kwemuModule(b, wasm64, lib_optimize, kw_h_wasm, kw_opts_mod);
    const lib_wasm = b.addLibrary(.{ .name = "kwemu", .linkage = .static, .root_module = lib_wasm_mod });
    b.installArtifact(lib_wasm); // zig-out/lib/libkwemu.a
    const obj_wasm = b.addObject(.{ .name = "kwemu", .root_module = lib_wasm_mod });
    b.getInstallStep().dependOn(&b.addInstallLibFile(obj_wasm.getEmittedBin(), "kwemu.o").step);
    b.getInstallStep().dependOn(&b.addInstallHeaderFile(b.path("include/kw_emu.h"), "kw_emu.h").step);
    const lib_native = b.addLibrary(.{ .name = "kwemu", .linkage = .static, .root_module = kwemuModule(b, native, optimize, kw_h_native, kw_opts_mod) });
    b.getInstallStep().dependOn(&b.addInstallArtifact(lib_native, .{ .dest_dir = .{ .override = .{ .custom = "lib/native" } } }).step);

    // Test harness ("kernel" driving the C ABI only), native and wasm64.
    const harness_native = b.addExecutable(.{
        .name = "kwemu-harness",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/emu/harness_native.zig"),
            .target = native,
            .optimize = optimize,
            .imports = &.{ .{ .name = "kw_h", .module = kw_h_native }, .{ .name = "kwemu_options", .module = kw_opts_mod } },
        }),
    });
    harness_native.root_module.linkLibrary(lib_native);
    b.installArtifact(harness_native);
    const harness_wasm = b.addExecutable(.{
        .name = "kwemu-harness",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/emu/harness_wasm.zig"),
            .target = wasm64,
            .optimize = lib_optimize,
            .strip = lib_optimize != .Debug,
            .imports = &.{ .{ .name = "kw_h", .module = kw_h_wasm }, .{ .name = "kwemu_options", .module = kw_opts_mod } },
        }),
    });
    harness_wasm.entry = .disabled;
    harness_wasm.rdynamic = true;
    harness_wasm.root_module.linkLibrary(lib_wasm);
    b.installArtifact(harness_wasm); // zig-out/bin/kwemu-harness.wasm
    // The wasm64 harness with the JIT tier (test/a64-test.mjs runs it with the
    // JS host of test/kwemu-jit-host.mjs): imports unkernel.kw_host_jit_* and
    // exports its function table.
    const lib_wasm_jit = if (jit) lib_wasm else b.addLibrary(.{
        .name = "kwemu-jit",
        .linkage = .static,
        .root_module = kwemuModule(b, wasm64, lib_optimize, kw_h_wasm, kw_opts_jit_mod),
    });
    const harness_jit = b.addExecutable(.{
        .name = "kwemu-harness-jit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/emu/harness_wasm.zig"),
            .target = wasm64,
            .optimize = lib_optimize,
            .strip = lib_optimize != .Debug,
            .imports = &.{ .{ .name = "kw_h", .module = kw_h_wasm }, .{ .name = "kwemu_options", .module = kw_opts_jit_mod } },
        }),
    });
    harness_jit.entry = .disabled;
    harness_jit.rdynamic = true;
    harness_jit.export_table = true;
    harness_jit.root_module.linkLibrary(lib_wasm_jit);
    const sdk = b.step("sdk", "Build the embeddable UnARM engine only");
    sdk.dependOn(&b.addInstallFile(harness_jit.getEmittedBin(), "unarm.wasm").step);
    b.step("cpu", "Build only the kernel-compatible CPU archive").dependOn(&b.addInstallArtifact(lib_wasm, .{}).step);
    b.installArtifact(harness_jit); // zig-out/bin/kwemu-harness-jit.wasm
    // The object a kernel links with the JIT (kernel/build.sh's default), so
    // that test/a64-test.mjs can check its imports too.
    const obj_wasm_jit = if (jit) obj_wasm else b.addObject(.{ .name = "kwemu-jit", .root_module = kwemuModule(b, wasm64, lib_optimize, kw_h_wasm, kw_opts_jit_mod) });
    b.getInstallStep().dependOn(&b.addInstallLibFile(obj_wasm_jit.getEmittedBin(), "kwemu-jit.o").step);

    // A64 guests: ARMv8.0-A (the generic cpu: FP and AdvSIMD, no LSE), no
    // auto-vectorization in the test code itself (libc is what it is).
    const a64_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .musl,
        .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.generic },
    });
    for (a64_guests) |name| addA64Guest(b, a64_target, name, b.fmt("test/guest/a64/{s}.c", .{name}));
    for (a64_ports) |p| addA64Guest(b, a64_target, p[0], p[1]);

    // A64 coverage classifier (test/a64-coverage.mjs): which raw words the
    // interpreter rejects as ILLEGAL, and the group each one is routed to.
    const a64_classify = b.addExecutable(.{
        .name = "kwemu-a64-classify",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/a64_classify.zig"),
            .target = native,
            .optimize = optimize,
            .imports = &.{ .{ .name = "kw_h", .module = kw_h_native }, .{ .name = "kwemu_options", .module = kw_opts_mod } },
        }),
    });
    b.installArtifact(a64_classify);

    const inspect = b.addExecutable(.{
        .name = "unarm-inspect-ir",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/inspect_ir.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{ .{ .name = "kw_h", .module = kw_h_native }, .{ .name = "kwemu_options", .module = kw_opts_mod } },
        }),
    });
    const show = b.addRunArtifact(inspect);
    if (b.args) |args| show.addArgs(args);
    b.step("inspect-ir", "Explain optimizations for a sequence of AArch64 words").dependOn(&show.step);

    // Build separately. The offline probe never enters a kernel bundle.
    // Match the SMP kernel's epoch polls, even when building the default
    // uniprocessor library in the same invocation.
    const offline_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm64,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
        .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .sign_ext, .nontrapping_fptoint, .mutable_globals, .atomics }),
    });
    const precompile = b.addExecutable(.{
        .name = "a64-precompile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/a64_precompile.zig"),
            .target = offline_target,
            .optimize = .ReleaseSafe,
            .single_threaded = true,
            .imports = &.{ .{ .name = "kw_h", .module = kw_h_wasm }, .{ .name = "kwemu_options", .module = kw_opts_jit_mod } },
        }),
    });
    precompile.entry = .disabled;
    precompile.rdynamic = true;
    const offline = b.step("a64-precompile", "Build the offline A64 block translation probe");
    offline.dependOn(&b.addInstallArtifact(precompile, .{}).step);

    // ---- tests -------------------------------------------------------------------
    // A64 guests under kwemu (native and wasm64) against qemu-aarch64 (the
    // comparison is skipped, with a note, without qemu-aarch64 on PATH).
    const a64_e2e = b.addSystemCommand(&.{"node"});
    a64_e2e.addFileArg(b.path("test/a64-test.mjs"));
    a64_e2e.addArg(b.getInstallPath(.prefix, ""));
    a64_e2e.step.dependOn(b.getInstallStep());
    a64_e2e.has_side_effects = true;
    const unit_a64 = b.addTest(.{
        .name = "a64-unit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests_a64.zig"),
            .target = native,
            // ReleaseSafe: the tier's block fuzz runs millions of
            // instructions on two machines; safety checks stay on.
            .optimize = .ReleaseSafe,
            .imports = &.{ .{ .name = "kw_h", .module = kw_h_native }, .{ .name = "kwemu_options", .module = kw_opts_mod } },
        }),
    });
    // The A64 unit tests that run code (the tier's and the JIT's) again as
    // wasm64 with the JIT tier, against an eager JS JIT host
    // (test/kwemu-unit-wasm.mjs): every block compiles on its first entry.
    const unit_a64_wasm = b.addTest(.{
        .name = "a64-unit-jit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests_a64_wasm.zig"),
            .target = wasm64,
            .optimize = .ReleaseSafe,
            .single_threaded = true,
            .imports = &.{ .{ .name = "kw_h", .module = kw_h_wasm }, .{ .name = "kwemu_options", .module = kw_opts_jit_mod } },
        }),
        .test_runner = .{ .path = b.path("src/test_runner_wasm.zig"), .mode = .simple },
        // Only these: the rest (softfloat, AdvSIMD primitives) is pulled in
        // through imports and does not depend on the JIT.
        .filters = &.{ "a64 tier", "a64 jit" },
    });
    unit_a64_wasm.entry = .disabled;
    unit_a64_wasm.rdynamic = true;
    unit_a64_wasm.export_table = true;
    // A quick compiler loop for contributors. The full suite above also
    // selects these tests and runs them under all JIT host configurations.
    const compiler_tests = b.addTest(.{
        .name = "unarm-compiler-tests",
        .root_module = unit_a64_wasm.root_module,
        .test_runner = .{ .path = b.path("src/test_runner_wasm.zig"), .mode = .simple },
        .filters = &.{ "a64 jit optimizing compiler", "a64 jit path:", "a64 tier: decoded", "a64 tier: a costly side exit" },
    });
    compiler_tests.entry = .disabled;
    compiler_tests.rdynamic = true;
    compiler_tests.export_table = true;
    const compiler_run = b.addSystemCommand(&.{"node"});
    compiler_run.addFileArg(b.path("test/kwemu-unit-wasm.mjs"));
    compiler_run.addFileArg(compiler_tests.getEmittedBin());
    compiler_run.addArgs(&.{ "--name", "unarm-compiler" });
    compiler_run.has_side_effects = true;
    b.step("test-compiler", "Run A64 integer compiler and path tests in Wasm").dependOn(&compiler_run.step);

    const unit_a64_wasm_run = b.addSystemCommand(&.{"node"});
    unit_a64_wasm_run.addFileArg(b.path("test/kwemu-unit-wasm.mjs"));
    unit_a64_wasm_run.addFileArg(unit_a64_wasm.getEmittedBin());
    unit_a64_wasm_run.addArgs(&.{ "--name", "a64" });
    unit_a64_wasm_run.has_side_effects = true;
    // Again with a host that offers no SIMD (jitcore.zig cap_simd): the
    // i64 register locals and generic calls instead of v128 code.
    const unit_a64_wasm_nosimd = b.addSystemCommand(&.{"node"});
    unit_a64_wasm_nosimd.addFileArg(b.path("test/kwemu-unit-wasm.mjs"));
    unit_a64_wasm_nosimd.addFileArg(unit_a64_wasm.getEmittedBin());
    unit_a64_wasm_nosimd.addArgs(&.{ "--name", "a64-nosimd" });
    unit_a64_wasm_nosimd.setEnvironmentVariable("KWEMU_JIT_SIMD", "0");
    unit_a64_wasm_nosimd.has_side_effects = true;
    // And with SIMD but no fused multiply-adds (jitcore.zig cap_fma; Safari,
    // or an x86-64 without FMA3): the FMA paths that need no relaxed SIMD.
    const unit_a64_wasm_nofma = b.addSystemCommand(&.{"node"});
    unit_a64_wasm_nofma.addFileArg(b.path("test/kwemu-unit-wasm.mjs"));
    unit_a64_wasm_nofma.addFileArg(unit_a64_wasm.getEmittedBin());
    unit_a64_wasm_nofma.addArgs(&.{ "--name", "a64-nofma" });
    unit_a64_wasm_nofma.setEnvironmentVariable("KWEMU_JIT_FMA", "0");
    unit_a64_wasm_nofma.has_side_effects = true;
    // Again with regions in module format v2 and chaining between modules
    // (jitcore.zig cap_v2, cap_chain), with tail calls and, for v2, without.
    const unit_a64_wasm_v2 = b.addSystemCommand(&.{"node"});
    unit_a64_wasm_v2.addFileArg(b.path("test/kwemu-unit-wasm.mjs"));
    unit_a64_wasm_v2.addFileArg(unit_a64_wasm.getEmittedBin());
    unit_a64_wasm_v2.addArgs(&.{ "--name", "a64-v2" });
    unit_a64_wasm_v2.setEnvironmentVariable("KWEMU_JIT_V2", "1");
    unit_a64_wasm_v2.setEnvironmentVariable("KWEMU_JIT_CHAIN", "1");
    unit_a64_wasm_v2.has_side_effects = true;
    const unit_a64_wasm_v2nt = b.addSystemCommand(&.{"node"});
    unit_a64_wasm_v2nt.addFileArg(b.path("test/kwemu-unit-wasm.mjs"));
    unit_a64_wasm_v2nt.addFileArg(unit_a64_wasm.getEmittedBin());
    unit_a64_wasm_v2nt.addArgs(&.{ "--name", "a64-v2-notail" });
    unit_a64_wasm_v2nt.setEnvironmentVariable("KWEMU_JIT_V2", "1");
    unit_a64_wasm_v2nt.setEnvironmentVariable("KWEMU_JIT_TAIL", "0");
    unit_a64_wasm_v2nt.has_side_effects = true;
    // And as jit.ts runs it by default: one-function regions with chaining.
    const unit_a64_wasm_chain = b.addSystemCommand(&.{"node"});
    unit_a64_wasm_chain.addFileArg(b.path("test/kwemu-unit-wasm.mjs"));
    unit_a64_wasm_chain.addFileArg(unit_a64_wasm.getEmittedBin());
    unit_a64_wasm_chain.addArgs(&.{ "--name", "a64-chain" });
    unit_a64_wasm_chain.setEnvironmentVariable("KWEMU_JIT_CHAIN", "1");
    unit_a64_wasm_chain.has_side_effects = true;
    const test_step = b.step("test", "Run the A64 unit tests (native, and wasm64 with the JIT) and the A64 guests (native, wasm64, wasm64 with the JIT) against qemu-aarch64");
    test_step.dependOn(&b.addRunArtifact(unit_a64).step);
    test_step.dependOn(&unit_a64_wasm_run.step);
    test_step.dependOn(&unit_a64_wasm_nosimd.step);
    test_step.dependOn(&unit_a64_wasm_nofma.step);
    test_step.dependOn(&unit_a64_wasm_v2.step);
    test_step.dependOn(&unit_a64_wasm_v2nt.step);
    test_step.dependOn(&unit_a64_wasm_chain.step);
    test_step.dependOn(&a64_e2e.step);
}

fn kwOptions(b: *std.Build, stats: bool, jit: bool, jit_threshold: u32, jit_grow: u32, jit_chain_grow_shift: u32, jit_region: u32, jit_dense: bool, jit_narrow: bool, jit_targets: u32, optimize_a64: bool, compact_a64: bool, unarm_ir: bool, selective_ir: bool, proven_ir: bool, region_reuse: bool, full_pairs: bool, baseline: bool, adaptive: bool, multicore: bool, predecode: bool, path_engine: PathEngine, path_learn: bool, path_shift: u32, path_selective: bool, learn_exit: bool, pairs: bool, fuse: bool, runs: bool, interactive: bool, a64_ref: bool, a64_fuzz: u32, a64_fuzz_seed: u64) *std.Build.Module {
    const o = b.addOptions();
    o.addOption(bool, "a64_ref", a64_ref);
    o.addOption(u32, "a64_fuzz", a64_fuzz);
    o.addOption(u64, "a64_fuzz_seed", a64_fuzz_seed);
    o.addOption(bool, "stats", stats);
    o.addOption(bool, "jit", jit);
    o.addOption(u32, "jit_threshold", jit_threshold);
    o.addOption(PathEngine, "path_engine", path_engine);
    o.addOption(bool, "path_learn", path_learn);
    o.addOption(u32, "path_shift", path_shift);
    o.addOption(bool, "path_selective", path_selective);
    o.addOption(bool, "learn_exit", learn_exit);
    o.addOption(bool, "predecode", predecode);
    o.addOption(bool, "pairs", pairs);
    o.addOption(bool, "fuse", fuse);
    o.addOption(bool, "runs", runs);
    o.addOption(bool, "interactive", interactive);
    o.addOption(u32, "jit_region", jit_region);
    o.addOption(bool, "jit_dense", jit_dense);
    o.addOption(bool, "jit_narrow", jit_narrow);
    o.addOption(bool, "compact_a64", compact_a64);
    o.addOption(bool, "optimize_a64", optimize_a64);
    o.addOption(bool, "unarm_ir", unarm_ir);
    o.addOption(bool, "selective_ir", selective_ir);
    o.addOption(bool, "proven_ir", proven_ir);
    o.addOption(bool, "region_reuse", region_reuse);
    o.addOption(bool, "full_pairs", full_pairs);
    o.addOption(bool, "baseline", baseline);
    o.addOption(bool, "adaptive", adaptive);
    o.addOption(bool, "multicore", multicore);
    o.addOption(u32, "jit_targets", jit_targets);
    o.addOption(u32, "jit_grow", jit_grow);
    o.addOption(u32, "jit_chain_grow_shift", jit_chain_grow_shift);
    return o.createModule();
}

fn kwHeader(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("include/kw_emu.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    return tc.createModule();
}

fn kwemuModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, kw_h: *std.Build.Module, opts: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/libkwemu.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
        .stack_protector = false,
        .strip = optimize != .Debug,
        .imports = &.{ .{ .name = "kw_h", .module = kw_h }, .{ .name = "kwemu_options", .module = opts } },
    });
}

fn addA64Guest(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, src: []const u8) void {
    const mod = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true });
    mod.addCSourceFile(.{ .file = b.path(src), .flags = &.{ "-std=gnu11", "-Wall", "-fno-vectorize", "-fno-slp-vectorize" } });
    mod.linkSystemLibrary("m", .{});
    const exe = b.addExecutable(.{ .name = b.fmt("a64-{s}", .{name}), .root_module = mod, .linkage = .static });
    installGuest(b, exe, b.fmt("a64/{s}", .{name}));
}

fn installGuest(b: *std.Build, exe: *std.Build.Step.Compile, name: []const u8) void {
    const inst = b.addInstallArtifact(exe, .{
        .dest_dir = .{ .override = .{ .custom = "guest" } },
        .dest_sub_path = b.fmt("{s}.elf", .{name}),
    });
    b.getInstallStep().dependOn(&inst.step);
}
