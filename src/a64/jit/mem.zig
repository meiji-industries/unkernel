// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
//! A64 JIT, memory family (emit.zig; stream "memory"). Semantics:
//! opexec.zig (`ld`, `st`, `ld2`, `stN`, `ldrV`), field layout: ops.zig.
//! Every kind is translated.
//!
//! The rule: compute the address into
//! cm.l_va, check the data TLB inline (`e.tlbCheck`: tag == vpn of the
//! access's last byte, so a pair or a Q access checks its whole range
//! once), and on a miss hand the op back BEFORE it executes (no register,
//! no writeback, no store done): faults, page straddles (also an access
//! that wraps past 2^64), stores into pages holding decoded code
//! (code_flag), and an STP Q whose 32 bytes cross a page end all go back
//! to the interpreter, which keeps them exact; but a load into V registers
//! (LDP Q too) takes `e.tlbCheckSplit`, which on a miss reads it through
//! Cpu.jitLoadSplit and runs on unless it faults, except a literal within
//! its page and a load from a base computed from constants (`vCheck`,
//! `planMember`; a64/jit.md, Memory). Past the
//! check nothing can fail, so the reference's order of register writes (writeback, then
//! Rt, then Rt2) matters only where registers coincide: a writeback whose
//! base is also a loaded register is dropped, Rt2 is written after Rt.
//! Store data is read before the writeback (STR Xn, [Xn], #8 stores the
//! old base). Q registers move as one v128 where the host has SIMD, else as
//! two i64 locals (a64/jit.md, Memory). Guest data takes plain wasm loads and stores, also on a shared
//! memory, as the tier's fast path takes plain host accesses.

const std = @import("std");
const ops = @import("../ops.zig");
const kwemu = @import("../../emu/kwemu.zig");
const jc = @import("../../emu/jitcore.zig");
const jit = @import("emit.zig");
const cm = @import("common.zig");
const gen_ops = @import("generic.zig");
const atomic = @import("atomic.zig");
const vec = @import("vec.zig");
const crc = @import("crc.zig");
const Op = ops.Op;
const H = ops.H;
const Use = jit.Use;
const Emit = jit.Emit;
const At = jit.At;
const W = jc.W;

pub const kinds = [_]ops.H{
    .ldr8_i,  .ldr16_i, .ldr32_i, .ldr64_i, .ldr8_w,  .ldr16_w, .ldr32_w, .ldr64_w, .ldr8_r,  .ldr16_r,
    .ldr32_r, .ldr64_r, .str8_i,  .str16_i, .str32_i, .str64_i, .str8_w,  .str16_w, .str32_w, .str64_w,
    .str8_r,  .str16_r, .str32_r, .str64_r, .ldp32,   .ldp64,   .ldp32_w, .ldp64_w, .stp32,   .stp64,
    .stp32_w, .stp64_w, .ldr_v,   .ldr_q_i, .ldr_q_w, .ldr_q_r, .str_q_i, .str_q_w, .str_q_r, .ldp_q,
    .ldp_q_w, .stp_q,   .stp_q_w,
};

const max_plan_ops = 64;
const max_clusters = 16;
const n_cache_slots = cm.n_mem - 1; // l_mem + 1 .. l_mem + 5
const n_hoist_slots = cm.n_hoist; // l_hoist + 0 .. l_hoist + 3
const max_span_seg: i64 = 512;
const max_span_xseg: i64 = 256;
const max_span_hoist: i64 = 128;
const max_sym_off: i64 = 0x1000_0000; // 256 MiB: keeps i64 off arithmetic overflow-free

const PlanMode = enum(u3) { normal, head, use, hoist_use, rg_hoist_head, rg_hoist_use };

const Plan = packed struct(u32) {
    mode: PlanMode = .normal,
    slot: u3 = 0,
    is_write: bool = false,
    is_const: bool = false,
    _pad: u4 = 0,
    cluster: u4 = 0,
    delta: u16 = 0,
};

const RgHoist = struct {
    is_const: bool = false,
    is_write: bool = false,
    reg: u8 = 0, // 0..31 when !is_const
    span: u16 = 0,
    min_off: i64 = 0, // or const_page << 12 when is_const
};

/// This family's part of the module's emission state (`e.x.mem`):
/// intra-member symbolic SSA TLB coalescing plan + loop-invariant hoist state.
pub const Ext = struct {
    // Per-member state (reset on every beginMember)
    plan: [max_plan_ops]Plan = @splat(.{}),
    head_lo: [max_clusters]i64 = @splat(0),
    head_span: [max_clusters]u16 = @splat(0),
    // Region-wide loop-invariant hoist state (set once by beginRegion)
    rg_hoist: [n_hoist_slots]RgHoist = @splat(.{}),
    n_rg_hoist: u8 = 0,
    rg_in_loop: u16 = 0, // bit m = member m is in a region CFG loop
    // The planners' scratch, here rather than on the kernel stack (the Emit
    // lives in the CPU, jitcore.zig `newEmit`).
    tmp: Tmp = undefined,
};

/// The host address of a pair or Q access (i64), kept for its other parts.
const l_host: u32 = cm.l_mem;

/// Bytes of one element of kind h (one register of a pair, a Q half: 8).
fn width(h: H) u64 {
    return switch (h) {
        .ldr8_i, .ldr8_w, .ldr8_r, .str8_i, .str8_w, .str8_r => 1,
        .ldr16_i, .ldr16_w, .ldr16_r, .str16_i, .str16_w, .str16_r => 2,
        .ldr32_i, .ldr32_w, .ldr32_r, .str32_i, .str32_w, .str32_r, .ldp32, .ldp32_w, .stp32, .stp32_w => 4,
        else => 8,
    };
}

pub fn supported(o: Op) bool {
    return switch (o.h) {
        // What the decoder makes: zero extension (d = 0) or sign extension
        // from the access width (d = 64 - width), a W mask by g (0 or 1).
        .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => (o.d == 0 or o.d == 64 - 8 * width(o.h)) and o.g <= 1,
        .ldp32, .ldp32_w => o.d == 0 or o.d == 32,
        .ldr_v => o.d <= 3 and o.e <= 2,
        else => true,
    };
}

/// Data slot of a store or load: an X/SP slot or a V slot.
fn data(slot: u8) Use {
    return .{ .read = cm.xbit(slot), .vread = cm.vbit(slot) };
}

pub fn usage(o: Op) Use {
    const base = cm.xbit(o.b);
    return switch (o.h) {
        .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i => .{ .read = base, .write = cm.xbit(o.a) },
        .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w => .{ .read = base, .write = base | cm.xbit(o.a) },
        .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => .{ .read = base | cm.xbit(o.c), .write = cm.xbit(o.a) },
        .str8_i, .str16_i, .str32_i, .str64_i => blk: {
            var u = data(o.a);
            u.read |= base;
            break :blk u;
        },
        .str8_w, .str16_w, .str32_w, .str64_w => blk: {
            var u = data(o.a);
            u.read |= base;
            u.write = base;
            break :blk u;
        },
        .str8_r, .str16_r, .str32_r, .str64_r => blk: {
            var u = data(o.a);
            u.read |= base | cm.xbit(o.c);
            break :blk u;
        },
        .ldp32, .ldp64 => .{ .read = base, .write = cm.xbit(o.a) | cm.xbit(o.c) },
        .ldp32_w, .ldp64_w => .{ .read = base, .write = base | cm.xbit(o.a) | cm.xbit(o.c) },
        .stp32, .stp64, .stp32_w, .stp64_w => blk: {
            var u = data(o.a);
            u.add(data(o.c));
            u.read |= base;
            if (o.h == .stp32_w or o.h == .stp64_w) u.write = base;
            break :blk u;
        },
        .ldr_v, .ldr_q_i, .ldr_q_r => .{ .read = base | (if (o.h == .ldr_q_r or (o.h == .ldr_v and o.e == 2)) cm.xbit(o.c) else 0), .write = if (o.h == .ldr_v and o.e == 1) base else 0, .vwrite = cm.vbit(o.a) },
        .ldr_q_w => .{ .read = base, .write = base, .vwrite = cm.vbit(o.a) },
        .str_q_i, .str_q_r => .{ .read = base | (if (o.h == .str_q_r) cm.xbit(o.c) else 0), .vread = cm.vbit(o.a) },
        .str_q_w => .{ .read = base, .write = base, .vread = cm.vbit(o.a) },
        .ldp_q => .{ .read = base, .vwrite = cm.vbit(o.a) | cm.vbit(o.c) },
        .ldp_q_w => .{ .read = base, .write = base, .vwrite = cm.vbit(o.a) | cm.vbit(o.c) },
        .stp_q => .{ .read = base, .vread = cm.vbit(o.a) | cm.vbit(o.c) },
        .stp_q_w => .{ .read = base, .write = base, .vread = cm.vbit(o.a) | cm.vbit(o.c) },
        else => unreachable,
    };
}

// ---- addresses ----------------------------------------------------------------

/// l_va = slot b + off (b = XZR: a literal's absolute address).
fn vaImm(e: *Emit, b: u8, off: u64) void {
    if (b == ops.zr) {
        e.k64(off);
    } else {
        cm.get(e, b);
        if (off != 0) {
            e.k64(off);
            e.op(W.i64_add);
        }
    }
    e.set(cm.l_va);
}

/// l_va = slot b + op2(slot c), op2(v) = ((v << s1) >>a s2) & mask.
fn vaReg(e: *Emit, b: u8, c: u8, s1: u8, s2: u8, mask: u64) void {
    cm.get(e, b);
    cm.get(e, c);
    if (s1 & 63 != 0) {
        e.k64(s1 & 63);
        e.op(W.i64_shl);
    }
    if (s2 & 63 != 0) {
        e.k64(s2 & 63);
        e.op(W.i64_shr_s);
    }
    if (mask != std.math.maxInt(u64)) {
        e.k64(mask);
        e.op(W.i64_and);
    }
    e.op(W.i64_add);
    e.set(cm.l_va);
}

/// Pre/post index: l_va = b + (pre ? imm : 0).
fn vaIndex(e: *Emit, o: Op, pre: u8) void {
    vaImm(e, o.b, if (pre != 0) o.imm else 0);
}

/// b += imm (after the access).
fn writeback(e: *Emit, o: Op) void {
    if (o.imm == 0) return;
    cm.get(e, o.b);
    e.k64(o.imm);
    e.op(W.i64_add);
    cm.set(e, o.b);
}

/// After `e.tlbCheck`: keep the host address in l_host as well (on a
/// memory32 kernel it is an i32 operand by now: widen it for the i64
/// local) and leave it on the stack.
fn keepHost(e: *Emit) void {
    if (e.mem32) e.op(W.i64_ext_u);
    e.tee(l_host);
    e.addr();
}
/// Push the kept host address as a memory operand.
fn hostOf(e: *Emit, base: u32) void {
    e.get(base);
    e.addr();
}

const ResolvedAddr = struct {
    off: u64,
    base: u32,
};

fn isVLoad(h: H) bool {
    return switch (h) {
        .ldr_v, .ldr_q_i, .ldr_q_w, .ldr_q_r, .ldp_q, .ldp_q_w => true,
        else => false,
    };
}

/// Emit the address calculation and TLB check (or reuse a cached base local),
/// leaving the host address operand on the stack. For pairs/Q, `base` is the
/// local holding the host address (when `base == l_host`, caller must `keepHost`).
fn emitAddr(e: *Emit, o: Op, at: At, tlb_off: u64, size: u64, is_reg: bool, wb: bool, pre: u8) ResolvedAddr {
    const p: Plan = if (at.k < max_plan_ops) e.x.mem.plan[at.k] else .{};
    switch (p.mode) {
        .normal => {
            if (is_reg) {
                if (o.h == .ldr_v) vaReg(e, o.b, o.c, o.f, o.g, o.imm) else vaReg(e, o.b, o.c, o.e, o.f, o.imm);
            } else if (p.is_const) {
                e.k64(@bitCast(e.x.mem.head_lo[p.cluster]));
                e.set(cm.l_va);
            } else if (wb) {
                vaIndex(e, o, pre);
            } else {
                vaImm(e, o.b, o.imm);
            }
            if (isVLoad(o.h)) {
                if (p.is_const) {
                    e.tlbCheck(at.k, at.pc, tlb_off, size);
                } else {
                    vCheck(e, at, !is_reg and !wb and o.b == ops.zr, o.imm, size);
                }
            } else {
                e.tlbCheck(at.k, at.pc, tlb_off, size);
            }
            return .{ .off = 0, .base = l_host };
        },
        .head => {
            const lo = e.x.mem.head_lo[p.cluster];
            const span = e.x.mem.head_span[p.cluster];
            if (p.is_const) {
                e.k64(@bitCast(lo));
                e.set(cm.l_va);
            } else {
                vaImm(e, o.b, @bitCast(lo));
            }
            const chk_off: u64 = if (p.is_write) jc.tlb_w_off else jc.tlb_r_off;
            e.tlbCheck(at.k, at.pc, chk_off, @as(u64, span) + 1);
            const l_base: u32 = cm.l_mem + 1 + @as(u32, p.slot);
            if (e.mem32) e.op(W.i64_ext_u);
            e.tee(l_base);
            e.addr();
            return .{ .off = p.delta, .base = l_base };
        },
        .use => {
            const l_base: u32 = cm.l_mem + 1 + @as(u32, p.slot);
            e.get(l_base);
            e.addr();
            return .{ .off = p.delta, .base = l_base };
        },
        .hoist_use, .rg_hoist_use => {
            const l_base: u32 = cm.l_hoist + @as(u32, p.slot);
            e.get(l_base);
            e.addr();
            return .{ .off = p.delta, .base = l_base };
        },
        .rg_hoist_head => {
            // Check l_g bit (16 + slot): on the first iteration of the region loop,
            // run tlbCheck once and cache host_lo in l_hoist[slot]; all subsequent
            // iterations skip tlbCheck via a single predicted-not-taken branch.
            const h = e.x.mem.rg_hoist[p.slot];
            const l_base: u32 = cm.l_hoist + @as(u32, p.slot);
            const bit: u64 = @as(u64, 1) << @intCast(16 + @as(u32, p.slot));
            const l_g: u32 = cm.l_region + 3;
            e.get(l_g);
            e.k64(bit);
            e.op(W.i64_and);
            e.op(W.i64_eqz);
            e.open(W.@"if", W.void_t);
            if (h.is_const) {
                e.k64(@bitCast(h.min_off));
                e.set(cm.l_va);
            } else {
                vaImm(e, h.reg, @bitCast(h.min_off));
            }
            const chk_off: u64 = if (h.is_write) jc.tlb_w_off else jc.tlb_r_off;
            e.tlbCheck(at.k, at.pc, chk_off, @as(u64, h.span) + 1);
            if (e.mem32) e.op(W.i64_ext_u);
            e.set(l_base);
            e.get(l_g);
            e.k64(bit);
            e.op(W.i64_or);
            e.set(l_g);
            e.close();
            e.get(l_base);
            e.addr();
            return .{ .off = p.delta, .base = l_base };
        },
    }
}

/// With SIMD: a v128 load or store at the address operand on the stack.
fn vmem(e: *Emit, code: u32, off: u64) void {
    e.vop(code);
    e.uleb(0);
    e.uleb(off);
}
/// The V register whose low half is slot s.
fn vreg(s: u8) u8 {
    return (s - ops.v0_slot) / 2;
}

fn loadOp(size: u64, signed: bool) u8 {
    return switch (size) {
        1 => if (signed) W.i64_load8_s else W.i64_load8_u,
        2 => if (signed) W.i64_load16_s else W.i64_load16_u,
        4 => if (signed) W.i64_load32_s else W.i64_load32_u,
        else => W.i64_load,
    };
}
fn storeOp(size: u64) u8 {
    return switch (size) {
        1 => W.i64_store8,
        2 => W.i64_store16,
        4 => W.i64_store32,
        else => W.i64_store,
    };
}

// ---- emission -----------------------------------------------------------------

/// The TLB check of a load into V registers: `tlbCheckSplit`, but a plain
/// `tlbCheck` for a literal (`lit`: the address `va` is the op's) that
/// stays in its page, which saves the call's bytes in FP code full of
/// constant loads.
fn vCheck(e: *Emit, at: At, lit: bool, va: u64, n: u64) void {
    if (lit and (va & 4095) + n <= 4096) e.tlbCheck(at.k, at.pc, jc.tlb_r_off, n) else e.tlbCheckSplit(at.k, at.pc, n);
}

pub fn emit(e: *Emit, o: Op, at: At) void {
    const r_off = jc.tlb_r_off;
    const w_off = jc.tlb_w_off;
    const size = width(o.h);
    switch (o.h) {
        .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i, .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w, .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => {
            const wb = switch (o.h) {
                .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w => true,
                else => false,
            };
            const is_reg = switch (o.h) {
                .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => true,
                else => false,
            };
            const a = emitAddr(e, o, at, r_off, size, is_reg, wb, o.f);
            const signed = o.d != 0;
            e.mem(loadOp(size, signed), 0, a.off);
            if (signed and o.g & 1 != 0) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            // Writeback, then Rt: with Rt == Rn the loaded value stays.
            if (wb and o.a != o.b) writeback(e, o);
            cm.set(e, o.a);
        },
        .str8_i, .str16_i, .str32_i, .str64_i, .str8_w, .str16_w, .str32_w, .str64_w, .str8_r, .str16_r, .str32_r, .str64_r => {
            const wb = switch (o.h) {
                .str8_w, .str16_w, .str32_w, .str64_w => true,
                else => false,
            };
            const is_reg = switch (o.h) {
                .str8_r, .str16_r, .str32_r, .str64_r => true,
                else => false,
            };
            const a = emitAddr(e, o, at, w_off, size, is_reg, wb, o.f);
            cm.get(e, o.a);
            e.mem(storeOp(size), 0, a.off);
            if (wb) writeback(e, o);
        },
        .ldp32, .ldp64, .ldp32_w, .ldp64_w => {
            const wb = o.h == .ldp32_w or o.h == .ldp64_w;
            const a = emitAddr(e, o, at, r_off, 2 * size, false, wb, o.e);
            if (a.base == l_host) keepHost(e);
            const signed = o.d != 0; // LDPSW
            e.mem(loadOp(size, signed), 0, a.off);
            cm.set(e, o.a);
            hostOf(e, a.base);
            e.mem(loadOp(size, signed), 0, a.off + size);
            cm.set(e, o.c); // after Rt: Rt2 wins when they are equal
            if (wb and o.b != o.a and o.b != o.c) writeback(e, o);
        },
        .stp32, .stp64, .stp32_w, .stp64_w => {
            const wb = o.h == .stp32_w or o.h == .stp64_w;
            const a = emitAddr(e, o, at, w_off, 2 * size, false, wb, o.e);
            if (a.base == l_host) keepHost(e);
            cm.get(e, o.a);
            e.mem(storeOp(size), 0, a.off);
            hostOf(e, a.base);
            cm.get(e, o.c);
            e.mem(storeOp(size), 0, a.off + size);
            if (wb) writeback(e, o);
        },
        .ldr_v => {
            const n: u64 = @as(u64, 1) << @intCast(o.d);
            const a = emitAddr(e, o, at, r_off, n, o.e == 2, o.e == 1, o.f);
            e.mem(loadOp(n, false), 0, a.off);
            if (o.e == 1) writeback(e, o); // the base is an X register
            cm.setScalar(e, o.a);
        },
        .ldr_q_i, .ldr_q_w, .ldr_q_r => {
            const a = emitAddr(e, o, at, r_off, 16, o.h == .ldr_q_r, o.h == .ldr_q_w, o.f);
            if (e.simd) {
                vmem(e, cm.S.v128_load, a.off);
                cm.setV(e, vreg(o.a));
            } else {
                if (a.base == l_host) keepHost(e);
                e.mem(W.i64_load, 0, a.off);
                cm.set(e, o.a);
                hostOf(e, a.base);
                e.mem(W.i64_load, 0, a.off + 8);
                cm.set(e, o.a + 1);
            }
            if (o.h == .ldr_q_w) writeback(e, o);
        },
        .str_q_i, .str_q_w, .str_q_r => {
            const a = emitAddr(e, o, at, w_off, 16, o.h == .str_q_r, o.h == .str_q_w, o.f);
            if (e.simd) {
                cm.getV(e, vreg(o.a));
                vmem(e, cm.S.v128_store, a.off);
            } else {
                if (a.base == l_host) keepHost(e);
                cm.get(e, o.a);
                e.mem(W.i64_store, 0, a.off);
                hostOf(e, a.base);
                cm.get(e, o.a + 1);
                e.mem(W.i64_store, 0, a.off + 8);
            }
            if (o.h == .str_q_w) writeback(e, o);
        },
        .ldp_q, .ldp_q_w => {
            const a = emitAddr(e, o, at, r_off, 32, false, o.h == .ldp_q_w, o.e);
            if (a.base == l_host) keepHost(e);
            if (e.simd) {
                // Rt, then Rt2: Rt2 wins when they are equal.
                vmem(e, cm.S.v128_load, a.off);
                cm.setV(e, vreg(o.a));
                hostOf(e, a.base);
                vmem(e, cm.S.v128_load, a.off + 16);
                cm.setV(e, vreg(o.c));
            } else {
                e.mem(W.i64_load, 0, a.off);
                cm.set(e, o.a);
                // Rt's halves, then Rt2's: Rt2 wins when they are equal.
                const rest = [3]struct { u64, u8 }{ .{ 8, o.a + 1 }, .{ 16, o.c }, .{ 24, o.c + 1 } };
                for (rest) |p| {
                    hostOf(e, a.base);
                    e.mem(W.i64_load, 0, a.off + p[0]);
                    cm.set(e, p[1]);
                }
            }
            if (o.h == .ldp_q_w) writeback(e, o);
        },
        .stp_q, .stp_q_w => {
            const a = emitAddr(e, o, at, w_off, 32, false, o.h == .stp_q_w, o.e);
            if (a.base == l_host) keepHost(e);
            if (e.simd) {
                cm.getV(e, vreg(o.a));
                vmem(e, cm.S.v128_store, a.off);
                hostOf(e, a.base);
                cm.getV(e, vreg(o.c));
                vmem(e, cm.S.v128_store, a.off + 16);
            } else {
                cm.get(e, o.a);
                e.mem(W.i64_store, 0, a.off);
                const rest = [3]struct { u64, u8 }{ .{ 8, o.a + 1 }, .{ 16, o.c }, .{ 24, o.c + 1 } };
                for (rest) |p| {
                    hostOf(e, a.base);
                    cm.get(e, p[1]);
                    e.mem(W.i64_store, 0, a.off + p[0]);
                }
            }
            if (o.h == .stp_q_w) writeback(e, o);
        },
        else => unreachable,
    }
}

// ---- intra-member symbolic SSA TLB planner -----------------------------------

const SymKind = enum(u8) { reg_off, constant };

const SymVal = struct {
    kind: SymKind = .reg_off,
    root: u16 = 0,
    off: i64 = 0,
    val: u64 = 0,
};

const MemDesc = struct {
    is_write: bool,
    base: u8,
    off: i64,
    wb_delta: i64,
    size: u8,
    is_wb: bool,
    is_reg: bool,
    is_pair: bool,
};

fn memDesc(o0: Op) ?MemDesc {
    const o = if (jit.family(o0.h) == .mem) o0 else blk: {
        if (o0.h == .generic) {
            if (ops.xzrLoad(@truncate(o0.aux()), o0.imm)) |l| {
                if (supported(l)) break :blk l;
            }
        }
        return null;
    };
    const imm_s: i64 = @bitCast(o.imm);
    const w: u8 = @intCast(width(o.h));
    return switch (o.h) {
        .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i => .{ .is_write = false, .base = o.b, .off = imm_s, .wb_delta = 0, .size = w, .is_wb = false, .is_reg = false, .is_pair = false },
        .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w => .{ .is_write = false, .base = o.b, .off = if (o.f != 0) imm_s else 0, .wb_delta = imm_s, .size = w, .is_wb = true, .is_reg = false, .is_pair = false },
        .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => .{ .is_write = false, .base = o.b, .off = 0, .wb_delta = 0, .size = w, .is_wb = false, .is_reg = true, .is_pair = false },
        .str8_i, .str16_i, .str32_i, .str64_i => .{ .is_write = true, .base = o.b, .off = imm_s, .wb_delta = 0, .size = w, .is_wb = false, .is_reg = false, .is_pair = false },
        .str8_w, .str16_w, .str32_w, .str64_w => .{ .is_write = true, .base = o.b, .off = if (o.f != 0) imm_s else 0, .wb_delta = imm_s, .size = w, .is_wb = true, .is_reg = false, .is_pair = false },
        .str8_r, .str16_r, .str32_r, .str64_r => .{ .is_write = true, .base = o.b, .off = 0, .wb_delta = 0, .size = w, .is_wb = false, .is_reg = true, .is_pair = false },
        .ldp32, .ldp64 => .{ .is_write = false, .base = o.b, .off = imm_s, .wb_delta = 0, .size = 2 * w, .is_wb = false, .is_reg = false, .is_pair = true },
        .ldp32_w, .ldp64_w => .{ .is_write = false, .base = o.b, .off = if (o.e != 0) imm_s else 0, .wb_delta = imm_s, .size = 2 * w, .is_wb = true, .is_reg = false, .is_pair = true },
        .stp32, .stp64 => .{ .is_write = true, .base = o.b, .off = imm_s, .wb_delta = 0, .size = 2 * w, .is_wb = false, .is_reg = false, .is_pair = true },
        .stp32_w, .stp64_w => .{ .is_write = true, .base = o.b, .off = if (o.e != 0) imm_s else 0, .wb_delta = imm_s, .size = 2 * w, .is_wb = true, .is_reg = false, .is_pair = true },
        .ldr_v => .{
            .is_write = false,
            .base = o.b,
            .off = if (o.e == 0) imm_s else if (o.e == 1 and o.f != 0) imm_s else 0,
            .wb_delta = if (o.e == 1) imm_s else 0,
            .size = @as(u8, 1) << @intCast(o.d & 3),
            .is_wb = o.e == 1,
            .is_reg = o.e == 2,
            .is_pair = false,
        },
        .ldr_q_i => .{ .is_write = false, .base = o.b, .off = imm_s, .wb_delta = 0, .size = 16, .is_wb = false, .is_reg = false, .is_pair = false },
        .ldr_q_w => .{ .is_write = false, .base = o.b, .off = if (o.f != 0) imm_s else 0, .wb_delta = imm_s, .size = 16, .is_wb = true, .is_reg = false, .is_pair = false },
        .ldr_q_r => .{ .is_write = false, .base = o.b, .off = 0, .wb_delta = 0, .size = 16, .is_wb = false, .is_reg = true, .is_pair = false },
        .str_q_i => .{ .is_write = true, .base = o.b, .off = imm_s, .wb_delta = 0, .size = 16, .is_wb = false, .is_reg = false, .is_pair = false },
        .str_q_w => .{ .is_write = true, .base = o.b, .off = if (o.f != 0) imm_s else 0, .wb_delta = imm_s, .size = 16, .is_wb = true, .is_reg = false, .is_pair = false },
        .str_q_r => .{ .is_write = true, .base = o.b, .off = 0, .wb_delta = 0, .size = 16, .is_wb = false, .is_reg = true, .is_pair = false },
        .ldp_q => .{ .is_write = false, .base = o.b, .off = imm_s, .wb_delta = 0, .size = 32, .is_wb = false, .is_reg = false, .is_pair = true },
        .ldp_q_w => .{ .is_write = false, .base = o.b, .off = if (o.e != 0) imm_s else 0, .wb_delta = imm_s, .size = 32, .is_wb = true, .is_reg = false, .is_pair = true },
        .stp_q => .{ .is_write = true, .base = o.b, .off = imm_s, .wb_delta = 0, .size = 32, .is_wb = false, .is_reg = false, .is_pair = true },
        .stp_q_w => .{ .is_write = true, .base = o.b, .off = if (o.e != 0) imm_s else 0, .wb_delta = imm_s, .size = 32, .is_wb = true, .is_reg = false, .is_pair = true },
        else => null,
    };
}

pub fn isGenericCall(e: *Emit, o: Op) bool {
    if (jit.family(o.h) != .none) return false;
    if (gen_ops.decode(o.aux()) != null) return false;
    if (atomic.decode(o.aux())) |a| {
        if (atomic.enabled(e, a)) return false;
    }
    if (ops.xzrLoad(@truncate(o.aux()), o.imm)) |l| {
        if (supported(l)) return false;
    }
    if (vec.decode(o.aux())) |v| {
        if (vec.enabled(e, v)) return false;
    }
    if (crc.decode(o.aux())) |x| {
        if (crc.enabled(e, x)) return false;
    }
    return true;
}

fn inSymRange(x: i64) bool {
    return x >= -max_sym_off and x <= max_sym_off;
}

fn stepSym(syms: *[32]SymVal, o: Op, next_id: *u16) void {
    switch (o.h) {
        .nop, .b_f => return,
        .movi => {
            if (o.a < 32) syms[o.a] = .{ .kind = .constant, .val = o.imm };
            return;
        },
        .movk => {
            if (o.a < 32) {
                if (syms[o.a].kind == .constant) {
                    const piece: u64 = @as(u64, o.e) | (@as(u64, o.f) << 8);
                    syms[o.a].val = (syms[o.a].val & o.imm) | (piece << @intCast(o.d & 63));
                } else {
                    syms[o.a] = .{ .kind = .reg_off, .root = next_id.*, .off = 0 };
                    next_id.* += 1;
                }
            }
            return;
        },
        .mov => {
            if (o.a < 32) {
                if (o.imm == std.math.maxInt(u64) and o.b < 32) {
                    syms[o.a] = syms[o.b];
                } else {
                    syms[o.a] = .{ .kind = .reg_off, .root = next_id.*, .off = 0 };
                    next_id.* += 1;
                }
            }
            return;
        },
        .add_i => {
            if (o.a < 32) {
                if (o.d == 0 and o.b < 32) {
                    const sv = syms[o.b];
                    const delta: i64 = @bitCast(o.imm);
                    if (sv.kind == .constant) {
                        syms[o.a] = .{ .kind = .constant, .val = sv.val +% o.imm };
                        return;
                    } else if (sv.kind == .reg_off and inSymRange(delta)) {
                        const noff = sv.off + delta;
                        if (inSymRange(noff)) {
                            syms[o.a] = .{ .kind = .reg_off, .root = sv.root, .off = noff };
                            return;
                        }
                    }
                }
                syms[o.a] = .{ .kind = .reg_off, .root = next_id.*, .off = 0 };
                next_id.* += 1;
            }
            return;
        },
        else => {},
    }
    if (memDesc(o)) |mi| {
        var wm = jit.usage(o).write;
        if (mi.is_wb and mi.base < 32) {
            const loaded_into_base = !mi.is_write and ((o.a == mi.base) or (mi.is_pair and o.c == mi.base));
            if (!loaded_into_base) {
                const sv = &syms[mi.base];
                if (sv.kind == .constant) {
                    sv.val +%= @bitCast(mi.wb_delta);
                    wm &= ~(@as(u32, 1) << @intCast(mi.base));
                } else if (sv.kind == .reg_off and inSymRange(mi.wb_delta)) {
                    const noff = sv.off + mi.wb_delta;
                    if (inSymRange(noff)) {
                        sv.off = noff;
                        wm &= ~(@as(u32, 1) << @intCast(mi.base));
                    }
                }
            }
        }
        for (0..32) |r| {
            if (wm & (@as(u32, 1) << @intCast(r)) != 0) {
                syms[r] = .{ .kind = .reg_off, .root = next_id.*, .off = 0 };
                next_id.* += 1;
            }
        }
        return;
    }
    const wm = jit.usage(o).write;
    for (0..32) |r| {
        if (wm & (@as(u32, 1) << @intCast(r)) != 0) {
            syms[r] = .{ .kind = .reg_off, .root = next_id.*, .off = 0 };
            next_id.* += 1;
        }
    }
}

const Node = struct {
    eligible: bool = false,
    is_write: bool = false,
    is_const: bool = false,
    from_reg_const: bool = false, // base != zr and sym[base] was constant
    size: u8 = 0,
    seg: u8 = 0,
    epoch: u8 = 0,
    root: u16 = 0,
    sym_off: i64 = 0, // sym[base].off before op k
    eff_off: i64 = 0, // sym[base].off + mi.off (for !is_const)
    const_addr: u64 = 0, // full address (for is_const)
    cluster: u8 = 0xff,
};

const Cluster = struct {
    epoch: u8 = 0,
    seg: u8 = 0,
    is_write: bool = false,
    is_const: bool = false,
    root: u16 = 0,
    const_page: u64 = 0,
    min_off: i64 = 0,
    max_off: i64 = 0,
    first_k: u8 = 0,
    last_k: u8 = 0,
    count: u8 = 0,
    slot: u8 = 0xff,
};

/// A region-invariant base register's accesses (`beginRegion`).
const Cand = struct {
    valid: bool = false,
    is_write: bool = false,
    reg: u8 = 0,
    min_off: i64 = 0,
    max_off: i64 = 0,
    hits: u16 = 0,
};

/// A self-loop-invariant base's accesses (`loopPreheader`).
const HoistCand = struct {
    valid: bool = false,
    is_const: bool = false,
    is_write: bool = false,
    reg: u8 = 0,
    const_page: u64 = 0,
    min_off: i64 = 0,
    max_off: i64 = 0,
    count: u8 = 0,
    slot: u8 = 0xff,
};

/// Each planner's scratch (`Ext.tmp`), a part of its own: `loopPreheader`
/// calls `planMember` while it still needs its own.
const Tmp = struct {
    member: struct {
        syms: [32]SymVal,
        nodes: [max_plan_ops]Node,
        clusters: [max_clusters]Cluster,
    },
    pre: struct {
        syms: [32]SymVal,
        cands: [8]HoistCand,
        op_cand: [max_plan_ops]u8,
        op_off: [max_plan_ops]i64,
        op_const_off: [max_plan_ops]u16,
    },
    region: struct {
        syms: [32]SymVal,
        cands: [16]Cand,
    },
};

/// Region-level loop-invariant TLB hoisting planner (called once before
/// `emitMembers` for v1 regions). Finds up to 4 region-invariant base registers
/// (never written anywhere in the region, with no generic calls in the region)
/// accessed inside region CFG loops, and allocates `l_hoist + 0..3` slots for them.
pub fn beginRegion(e: *Emit, cpu: *kwemu.Cpu, rg: *const jc.Region, region_use: Use) void {
    e.x.mem.n_rg_hoist = 0;
    e.x.mem.rg_in_loop = 0;
    const n_m = rg.n;
    if (n_m < 2 or n_m > jc.max_members) return;

    // Step 1: Build region CFG reachability & verify no generic call exists in region.
    var succ: [jc.max_members]u32 = @splat(0);
    for (0..n_m) |m| {
        const blk = rg.block(m);
        const all = jit.ops(cpu, blk);
        var u: usize = 0;
        while (u < all.len and jit.supported(all[u])) u += 1;
        for (all[0..u]) |op| {
            if (isGenericCall(e, op)) return; // conservative: skip region hoisting if any generic call
            switch (op.h) {
                .bcond_x, .cbz_x, .tbz_x, .b, .bl, .goto => {
                    if (rg.memberAt(op.imm)) |t| succ[m] |= @as(u32, 1) << @intCast(t);
                },
                .bcond, .cbz, .tbz => {
                    for ([_]u64{ op.imm, blk.end_pc }) |pt| {
                        if (rg.memberAt(pt)) |t| succ[m] |= @as(u32, 1) << @intCast(t);
                    }
                },
                .br, .blr => {
                    succ[m] |= (@as(u32, 1) << @intCast(n_m)) - 1;
                },
                else => {},
            }
        }
    }
    var reach = succ;
    for (0..n_m) |k| {
        const kb = @as(u32, 1) << @intCast(k);
        for (0..n_m) |i| {
            if (reach[i] & kb != 0) reach[i] |= reach[k];
        }
    }
    var in_loop_mask: u16 = 0;
    for (0..n_m) |m| {
        if (reach[m] & (@as(u32, 1) << @intCast(m)) != 0) {
            in_loop_mask |= @as(u16, 1) << @intCast(m);
        }
    }
    if (in_loop_mask == 0) return;
    e.x.mem.rg_in_loop = in_loop_mask;

    // Step 2: Scan loop members for accesses via region-invariant registers (never written in region).
    // Keep R and W separate so a read never suffers a spurious write-TLB miss.
    const cands = &e.x.mem.tmp.region.cands;
    cands.* = @splat(.{});
    var n_cand: usize = 0;

    for (0..n_m) |m| {
        if (in_loop_mask & (@as(u16, 1) << @intCast(m)) == 0) continue;
        const blk = rg.block(m);
        const all = jit.ops(cpu, blk);
        var u: usize = 0;
        while (u < all.len and jit.supported(all[u])) u += 1;
        const lim = @min(u, max_plan_ops);

        const syms = &e.x.mem.tmp.region.syms;
        for (0..32) |r| syms[r] = .{ .kind = .reg_off, .root = @intCast(r), .off = 0 };
        var next_id: u16 = 32;
        for (all[0..lim]) |op| {
            if (memDesc(op)) |mi| {
                if (!mi.is_reg and mi.base < 32 and (!e.table or !isVLoad(op.h))) {
                    const sv = syms[mi.base];
                    if (sv.kind == .reg_off and sv.root < 32 and (region_use.write & (@as(u32, 1) << @intCast(sv.root))) == 0 and inSymRange(mi.off)) {
                        const eff = sv.off + mi.off;
                        if (inSymRange(eff)) {
                            const end_off = eff + @as(i64, mi.size) - 1;
                            const reg: u8 = @intCast(sv.root);
                            var found = false;
                            for (0..n_cand) |ci| {
                                const c = &cands[ci];
                                if (c.reg == reg and c.is_write == mi.is_write) {
                                    const lo = @min(c.min_off, eff);
                                    const hi = @max(c.max_off, end_off);
                                    if (hi - lo <= max_span_hoist) {
                                        c.min_off = lo;
                                        c.max_off = hi;
                                        c.hits += 1;
                                        found = true;
                                        break;
                                    }
                                }
                            }
                            if (!found and n_cand < cands.len) {
                                cands[n_cand] = .{
                                    .valid = true,
                                    .is_write = mi.is_write,
                                    .reg = reg,
                                    .min_off = eff,
                                    .max_off = end_off,
                                    .hits = 1,
                                };
                                n_cand += 1;
                            }
                        }
                    }
                }
            }
            stepSym(syms, op, &next_id);
        }
    }

    // Pick up to n_hoist_slots candidates with highest hit count
    var picked: usize = 0;
    while (picked < n_hoist_slots) {
        var best: ?usize = null;
        for (0..n_cand) |ci| {
            if (!cands[ci].valid) continue;
            if (best == null or cands[ci].hits > cands[best.?].hits) best = ci;
        }
        const bi = best orelse break;
        const c = cands[bi];
        cands[bi].valid = false;
        e.x.mem.rg_hoist[picked] = .{
            .is_const = false,
            .is_write = c.is_write,
            .reg = c.reg,
            .span = @intCast(c.max_off - c.min_off),
            .min_off = c.min_off,
        };
        picked += 1;
    }
    e.x.mem.n_rg_hoist = @intCast(picked);
}

/// Self-loop preheader TLB hoisting: called right BEFORE `e.open(W.loop, W.void_t)`
/// for standalone self-loops and region guest self-loops. Hoists loop-invariant
/// base TLB checks into the preheader (`l_hoist` locals) so the loop body has
/// ZERO TLB checks for those accesses.
pub fn loopPreheader(e: *Emit, b: *const kwemu.Block, o: []const Op) void {
    const n = @min(o.len, max_plan_ops);
    if (n == 0) return;
    const base_slot: usize = e.x.mem.n_rg_hoist;
    if (base_slot >= n_hoist_slots) return;

    // Compute written registers and check for generic calls across the whole self-loop
    var written: u32 = 0;
    for (o[0..n]) |op| {
        if (isGenericCall(e, op)) return;
        written |= jit.usage(op).write;
    }

    // Forward symbolic pass
    const t = &e.x.mem.tmp.pre;
    const syms = &t.syms;
    for (0..32) |r| syms[r] = .{ .kind = .reg_off, .root = @intCast(r), .off = 0 };
    var next_id: u16 = 32;
    var seg: u8 = 0;

    const cands = &t.cands;
    cands.* = @splat(.{});
    var n_cand: usize = 0;
    const op_cand = &t.op_cand;
    op_cand.* = @splat(0xff);
    const op_off = &t.op_off;
    op_off.* = @splat(0);
    const op_const_off = &t.op_const_off;
    op_const_off.* = @splat(0);

    for (o[0..n], 0..) |op, k| {
        if (memDesc(op)) |mi| {
            if (!mi.is_reg and seg <= 1) {
                if (mi.base == ops.zr or (mi.base < 32 and syms[mi.base].kind == .constant)) {
                    const addr: u64 = if (mi.base == ops.zr) @bitCast(mi.off) else syms[mi.base].val +% @as(u64, @bitCast(mi.off));
                    if ((addr & 0xfff) + mi.size <= 4096) {
                        const pg = addr >> 12;
                        var matched: ?usize = null;
                        for (0..n_cand) |ci| {
                            const c = &cands[ci];
                            if (c.is_const and c.const_page == pg and (c.is_write == mi.is_write or (c.is_write and !mi.is_write))) {
                                c.count += 1;
                                matched = ci;
                                break;
                            }
                        }
                        if (matched) |ci| {
                            op_cand[k] = @intCast(ci);
                            op_const_off[k] = @intCast(addr & 0xfff);
                        } else if (n_cand < cands.len) {
                            const ci = n_cand;
                            n_cand += 1;
                            cands[ci] = .{ .valid = true, .is_const = true, .is_write = mi.is_write, .const_page = pg, .count = 1 };
                            op_cand[k] = @intCast(ci);
                            op_const_off[k] = @intCast(addr & 0xfff);
                        }
                    }
                } else if (mi.base < 32) {
                    const sv = syms[mi.base];
                    if (sv.kind == .reg_off and sv.root < 32 and (written & (@as(u32, 1) << @intCast(sv.root))) == 0 and inSymRange(mi.off) and (!e.table or !isVLoad(op.h))) {
                        const eff = sv.off + mi.off;
                        if (inSymRange(eff)) {
                            const end_off = eff + @as(i64, mi.size) - 1;
                            const reg: u8 = @intCast(sv.root);
                            var matched: ?usize = null;
                            for (0..n_cand) |ci| {
                                const c = &cands[ci];
                                if (!c.is_const and c.reg == reg and (c.is_write == mi.is_write or (c.is_write and !mi.is_write))) {
                                    const lo = @min(c.min_off, eff);
                                    const hi = @max(c.max_off, end_off);
                                    if (hi - lo <= max_span_hoist) {
                                        c.min_off = lo;
                                        c.max_off = hi;
                                        c.count += 1;
                                        matched = ci;
                                        break;
                                    }
                                }
                            }
                            if (matched) |ci| {
                                op_cand[k] = @intCast(ci);
                                op_off[k] = eff;
                            } else if (n_cand < cands.len) {
                                const ci = n_cand;
                                n_cand += 1;
                                cands[ci] = .{ .valid = true, .is_const = false, .is_write = mi.is_write, .reg = reg, .min_off = eff, .max_off = end_off, .count = 1 };
                                op_cand[k] = @intCast(ci);
                                op_off[k] = eff;
                            }
                        }
                    }
                }
            }
        }
        stepSym(syms, op, &next_id);
        if (op.h == .bcond_x or op.h == .cbz_x or op.h == .tbz_x) seg +|= 1;
    }
    if (n_cand == 0) return;

    // Emit preheader tlbChecks into l_hoist[base_slot .. n_hoist_slots)
    var slot = base_slot;
    var hoisted_mask: u64 = 0;
    for (0..n_cand) |ci| {
        if (slot >= n_hoist_slots) break;
        const c = &cands[ci];
        c.slot = @intCast(slot);
        const l_base: u32 = cm.l_hoist + @as(u32, @intCast(slot));
        if (c.is_const) {
            e.k64(c.const_page << 12);
            e.set(cm.l_va);
            e.tlbCheck(0, b.pc, if (c.is_write) jc.tlb_w_off else jc.tlb_r_off, 1);
        } else {
            vaImm(e, c.reg, @bitCast(c.min_off));
            const span: u64 = @intCast(c.max_off - c.min_off);
            e.tlbCheck(0, b.pc, if (c.is_write) jc.tlb_w_off else jc.tlb_r_off, span + 1);
        }
        if (e.mem32) e.op(W.i64_ext_u);
        e.set(l_base);
        slot += 1;
    }

    for (0..n) |k| {
        const ci = op_cand[k];
        if (ci != 0xff and cands[ci].slot != 0xff) {
            hoisted_mask |= @as(u64, 1) << @intCast(k);
        }
    }
    if (hoisted_mask == 0) return;

    // Re-plan intra-block clustering skipping the hoisted ops (no orphaned .use locals!)
    planMember(e, o, hoisted_mask);

    // Stamp hoisted ops as .hoist_use (ZERO tlbCheck inside loop!)
    for (0..n) |k| {
        const ci = op_cand[k];
        if (ci != 0xff and cands[ci].slot != 0xff) {
            const c = cands[ci];
            const delta: u16 = if (c.is_const) op_const_off[k] else @intCast(op_off[k] - c.min_off);
            e.x.mem.plan[k] = .{
                .mode = .hoist_use,
                .slot = @intCast(c.slot),
                .delta = delta,
            };
        }
    }
}

pub fn beginMember(e: *Emit, o: []const Op) void {
    planMember(e, o, 0);
}

fn planMember(e: *Emit, o: []const Op, skip_mask: u64) void {
    const ext = &e.x.mem;
    ext.plan = @splat(.{});
    ext.head_lo = @splat(0);
    ext.head_span = @splat(0);
    const n = @min(o.len, max_plan_ops);
    if (n == 0) return;

    // Check if this member is in a region loop with region-hoisted bases
    const use_rg_hoist = blk: {
        if (ext.n_rg_hoist == 0) break :blk false;
        const rg = e.rg orelse break :blk false;
        break :blk (ext.rg_in_loop & (@as(u16, 1) << @intCast(rg.cur))) != 0;
    };
    var rg_hoist_seen: u8 = 0; // bit s = slot s already emitted rg_hoist_head in this member
    var eff_skip: u64 = skip_mask;

    const t = &ext.tmp.member;
    const syms = &t.syms;
    for (0..32) |r| syms[r] = .{ .kind = .reg_off, .root = @intCast(r), .off = 0 };
    var next_id: u16 = 32;
    var seg: u8 = 0;
    var epoch: u8 = 0;

    const nodes = &t.nodes;
    nodes.* = @splat(.{});
    var mem_count: usize = 0;

    for (o[0..n], 0..) |op, k| {
        if (isGenericCall(e, op)) {
            epoch +|= 1;
            for (0..32) |r| {
                syms[r] = .{ .kind = .reg_off, .root = next_id, .off = 0 };
                next_id += 1;
            }
            continue;
        }
        if ((eff_skip & (@as(u64, 1) << @intCast(k))) == 0) {
            if (memDesc(op)) |mi| {
                // First check if claimed by a region-level loop-invariant hoist slot
                var claimed_rg = false;
                if (use_rg_hoist and !mi.is_reg and mi.base < 32 and (!e.table or !isVLoad(op.h))) {
                    const sv = syms[mi.base];
                    if (sv.kind == .reg_off and sv.root < 32 and inSymRange(mi.off)) {
                        const eff = sv.off + mi.off;
                        if (inSymRange(eff)) {
                            const end_off = eff + @as(i64, mi.size) - 1;
                            for (0..ext.n_rg_hoist) |s| {
                                const h = ext.rg_hoist[s];
                                if (!h.is_const and h.reg == sv.root and (h.is_write == mi.is_write or (h.is_write and !mi.is_write))) {
                                    if (eff >= h.min_off and end_off <= h.min_off + @as(i64, h.span)) {
                                        const sbit = @as(u8, 1) << @intCast(s);
                                        const is_first = (rg_hoist_seen & sbit) == 0;
                                        rg_hoist_seen |= sbit;
                                        ext.plan[k] = .{
                                            .mode = if (is_first) .rg_hoist_head else .rg_hoist_use,
                                            .slot = @intCast(s),
                                            .delta = @intCast(eff - h.min_off),
                                        };
                                        eff_skip |= @as(u64, 1) << @intCast(k);
                                        claimed_rg = true;
                                        break;
                                    }
                                }
                            }
                        }
                    }
                }
                if (!claimed_rg and !mi.is_reg) {
                    if (mi.base == ops.zr) {
                        const addr: u64 = @bitCast(mi.off);
                        if ((addr & 0xfff) + mi.size <= 4096) {
                            nodes[k] = .{
                                .eligible = true,
                                .is_write = mi.is_write,
                                .is_const = true,
                                .size = mi.size,
                                .seg = seg,
                                .epoch = epoch,
                                .const_addr = addr,
                            };
                            mem_count += 1;
                        }
                    } else if (mi.base < 32) {
                        const sv = syms[mi.base];
                        if (sv.kind == .constant) {
                            const addr = sv.val +% @as(u64, @bitCast(mi.off));
                            nodes[k] = .{
                                .eligible = (addr & 0xfff) + mi.size <= 4096,
                                .is_write = mi.is_write,
                                .is_const = true,
                                .from_reg_const = true,
                                .size = mi.size,
                                .seg = seg,
                                .epoch = epoch,
                                .const_addr = addr,
                            };
                            mem_count += 1;
                        } else if (inSymRange(mi.off) and (!e.table or !isVLoad(op.h))) {
                            const eff = sv.off + mi.off;
                            if (inSymRange(eff)) {
                                nodes[k] = .{
                                    .eligible = true,
                                    .is_write = mi.is_write,
                                    .is_const = false,
                                    .size = mi.size,
                                    .seg = seg,
                                    .epoch = epoch,
                                    .root = sv.root,
                                    .sym_off = sv.off,
                                    .eff_off = eff,
                                };
                                mem_count += 1;
                            }
                        }
                    }
                }
            }
        }
        stepSym(syms, op, &next_id);
        if (op.h == .bcond_x or op.h == .cbz_x or op.h == .tbz_x) seg +|= 1;
    }
    if (mem_count == 0 or n < 2) return;

    // Form clusters greedily
    const clusters = &t.clusters;
    var n_cl: usize = 0;

    for (0..n) |k| {
        const nd = &nodes[k];
        if (!nd.eligible) continue;
        var matched: ?usize = null;
        for (0..n_cl) |ci| {
            const c = &clusters[ci];
            if (c.epoch != nd.epoch or c.is_const != nd.is_const) continue;
            // R/W compatibility: same RW, W->R anywhere (ARMv8 EL0 write implies read,
            // kwemu.zig translate rejects pte_w without pte_r), or R->W in same segment.
            const need_rw_upgrade = (!c.is_write and nd.is_write);
            if (need_rw_upgrade and nd.seg != c.seg) continue;

            if (nd.is_const) {
                if ((nd.const_addr >> 12) != c.const_page) continue;
                if (need_rw_upgrade) c.is_write = true;
                c.last_k = @intCast(k);
                c.count += 1;
                matched = ci;
                break;
            } else {
                if (nd.root != c.root) continue;
                const end_off = nd.eff_off + @as(i64, nd.size) - 1;
                const lo = @min(c.min_off, nd.eff_off);
                const hi = @max(c.max_off, end_off);
                const span = hi - lo;
                if (nd.seg == c.seg) {
                    if (span > max_span_seg) continue;
                } else {
                    const inside = (nd.eff_off >= c.min_off and end_off <= c.max_off);
                    if (!inside) {
                        if (span > max_span_xseg) continue;
                        if (c.min_off >= 0 and lo < 0) continue;
                    }
                }
                c.min_off = lo;
                c.max_off = hi;
                if (need_rw_upgrade) c.is_write = true;
                c.last_k = @intCast(k);
                c.count += 1;
                matched = ci;
                break;
            }
        }
        if (matched) |ci| {
            nd.cluster = @intCast(ci);
        } else if (n_cl < max_clusters) {
            const ci = n_cl;
            n_cl += 1;
            clusters[ci] = .{
                .epoch = nd.epoch,
                .seg = nd.seg,
                .is_write = nd.is_write,
                .is_const = nd.is_const,
                .root = nd.root,
                .const_page = nd.const_addr >> 12,
                .min_off = nd.eff_off,
                .max_off = nd.eff_off + @as(i64, nd.size) - 1,
                .first_k = @intCast(k),
                .last_k = @intCast(k),
                .count = 1,
            };
            nd.cluster = @intCast(ci);
        }
    }

    // Linear-scan assign the 5 cache locals to multi-op clusters (ordered by first_k!)
    var slot_until: [n_cache_slots]i16 = @splat(-1);
    var head_used: usize = 0;
    var cl_head_idx: [max_clusters]u8 = @splat(0xff);

    for (0..n_cl) |ci| {
        const c = &clusters[ci];
        if (c.count < 2) continue;
        for (0..n_cache_slots) |s| {
            if (slot_until[s] < @as(i16, c.first_k)) {
                c.slot = @intCast(s);
                slot_until[s] = @intCast(c.last_k);
                const hi = head_used;
                head_used += 1;
                cl_head_idx[ci] = @intCast(hi);
                if (c.is_const) {
                    ext.head_lo[hi] = @bitCast(c.const_page << 12);
                    ext.head_span[hi] = 0;
                } else {
                    const fk = c.first_k;
                    ext.head_lo[hi] = c.min_off - nodes[fk].sym_off;
                    ext.head_span[hi] = @intCast(c.max_off - c.min_off);
                }
                break;
            }
        }
    }

    // Populate ext.plan for clustered ops and opportunistic 1-op const address folding
    for (0..n) |k| {
        const nd = &nodes[k];
        if (nd.cluster != 0xff) {
            const ci = nd.cluster;
            const c = &clusters[ci];
            if (c.slot != 0xff) {
                const hi = cl_head_idx[ci];
                const delta: u16 = if (c.is_const) @intCast(nd.const_addr & 0xfff) else @intCast(nd.eff_off - c.min_off);
                ext.plan[k] = .{
                    .mode = if (k == c.first_k) .head else .use,
                    .slot = @intCast(c.slot),
                    .is_write = c.is_write,
                    .is_const = c.is_const,
                    .cluster = @intCast(hi),
                    .delta = delta,
                };
                continue;
            }
        }
        // Single-op constant address (e.g. ADRP + LDR): fold va into i64.const
        if (nd.from_reg_const and head_used < max_clusters) {
            const hi = head_used;
            head_used += 1;
            ext.head_lo[hi] = @bitCast(nd.const_addr);
            ext.plan[k] = .{
                .mode = .normal,
                .is_const = true,
                .cluster = @intCast(hi),
            };
        }
    }
}

pub fn sync(e: *Emit) void {
    _ = e;
}

// ---- tests (kindtest.zig: one line per kind) ----------------------------------
//
// Each generator makes only its kind, in every variant the decoder gives it
// (sizes, extensions, W/X and B/H/S/D/Q data, every addressing mode), with
// a setup word or two before it (ADR for the base, MOVZ/MOVN for an index:
// `movi` ops, so the compiled prefix reaches the access). The base is
// chosen so the access lands where the generator wants: mostly inside the
// RW pages, else at a page end (straddling into the next RW page, which
// the interpreter performs and the JIT must hand back, or for a V load
// read through Cpu.jitLoadSplit; or into the unmapped page), on the
// read-only page (stores fault), on the code page
// (stores fault, or with `rwx_code` hit decoded code), unmapped, or
// wrapping past 2^64. Rt is now and then the base or the index register
// (writeback with Rn == Rt, Rt == Rt2), store data XZR.

const kt = @import("kindtest.zig");

const Mode = enum { uimm, unscaled, unpriv, post, pre, regoff, literal, pair_off, pair_nt, pair_post, pair_pre };

/// One encoding of a kind: its fixed fields and how it addresses memory.
const Form = struct {
    /// The word without Rt, Rn, Rt2/Rm and the offset fields.
    word: u32,
    mode: Mode,
    /// log2 of the immediate scale (single: the access size, pairs: one
    /// register).
    scale: u5,
    /// Bytes accessed.
    n: u64,
    load: bool,
    v: bool,
};

fn one(comptime T: type, r: std.Random, xs: []const T) T {
    return xs[r.uintLessThan(usize, xs.len)];
}

/// A random encoding that decodes to kind h.
fn form(comptime h: H, r: std.Random) Form {
    const single = struct {
        fn f(size: u32, v: u32, opc: u32, m: Mode, load: bool) Form {
            const scale: u5 = if (v == 1 and opc >= 2) 4 else @intCast(size);
            const base: u32 = switch (m) {
                .uimm => 0x3900_0000,
                .unscaled => 0x3800_0000,
                .post => 0x3800_0400,
                .unpriv => 0x3800_0800,
                .pre => 0x3800_0c00,
                .regoff => 0x3820_0800,
                else => unreachable,
            };
            return .{ .word = base | (size << 30) | (v << 26) | (opc << 22), .mode = m, .scale = scale, .n = @as(u64, 1) << scale, .load = load, .v = v == 1 };
        }
        fn lit(opc: u32, v: u32, n: u64) Form {
            return .{ .word = 0x1800_0000 | (opc << 30) | (v << 26), .mode = .literal, .scale = 0, .n = n, .load = true, .v = v == 1 };
        }
        fn pair(opc: u32, v: u32, l: u32, m: Mode, scale: u5) Form {
            const idx: u32 = switch (m) {
                .pair_nt => 0,
                .pair_post => 1,
                .pair_off => 2,
                .pair_pre => 3,
                else => unreachable,
            };
            return .{ .word = 0x2800_0000 | (opc << 30) | (v << 26) | (idx << 23) | (l << 22), .mode = m, .scale = scale, .n = @as(u64, 2) << scale, .load = l == 1, .v = v == 1 };
        }
    };
    const S = single;
    const size: u32 = switch (width(h)) {
        1 => 0,
        2 => 1,
        4 => 2,
        else => 3,
    };
    // Integer load opc: 1 zero-extend, 2 sign-extend to X (not 64-bit), 3
    // sign-extend to W (8 and 16 bits).
    const ld_opc: []const u32 = switch (size) {
        0, 1 => &.{ 1, 2, 3 },
        2 => &.{ 1, 2 },
        else => &.{1},
    };
    return switch (h) {
        .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i => blk: {
            if (size >= 2 and r.uintLessThan(u32, 5) == 0) break :blk if (size == 2)
                (if (r.boolean()) S.lit(0, 0, 4) else S.lit(2, 0, 4)) // LDR W, LDRSW (literal)
            else
                S.lit(1, 0, 8);
            break :blk S.f(size, 0, one(u32, r, ld_opc), one(Mode, r, &.{ .uimm, .uimm, .unscaled, .unpriv }), true);
        },
        .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w => S.f(size, 0, one(u32, r, ld_opc), one(Mode, r, &.{ .post, .pre }), true),
        .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => S.f(size, 0, one(u32, r, ld_opc), .regoff, true),
        // Stores: integer, or STR B/H/S/D (V = 1, opc 0).
        .str8_i, .str16_i, .str32_i, .str64_i => blk: {
            // STTR exists for integer data only (V = 1 there is generic).
            const v = r.uintLessThan(u32, 2);
            break :blk S.f(size, v, 0, if (v == 1) one(Mode, r, &.{ .uimm, .unscaled }) else one(Mode, r, &.{ .uimm, .uimm, .unscaled, .unpriv }), false);
        },
        .str8_w, .str16_w, .str32_w, .str64_w => S.f(size, r.uintLessThan(u32, 2), 0, one(Mode, r, &.{ .post, .pre }), false),
        .str8_r, .str16_r, .str32_r, .str64_r => S.f(size, r.uintLessThan(u32, 2), 0, .regoff, false),
        .ldp32 => if (r.boolean()) S.pair(1, 0, 1, .pair_off, 2) else S.pair(0, 0, 1, one(Mode, r, &.{ .pair_off, .pair_nt }), 2),
        .ldp32_w => S.pair(r.uintLessThan(u32, 2), 0, 1, one(Mode, r, &.{ .pair_post, .pair_pre }), 2),
        .ldp64 => S.pair(2, 0, 1, one(Mode, r, &.{ .pair_off, .pair_nt }), 3),
        .ldp64_w => S.pair(2, 0, 1, one(Mode, r, &.{ .pair_post, .pair_pre }), 3),
        // STP W / S (opc 0), X / D (opc 2 / V opc 1).
        .stp32 => S.pair(0, r.uintLessThan(u32, 2), 0, one(Mode, r, &.{ .pair_off, .pair_nt }), 2),
        .stp32_w => S.pair(0, r.uintLessThan(u32, 2), 0, one(Mode, r, &.{ .pair_post, .pair_pre }), 2),
        .stp64, .stp64_w => blk: {
            const v = r.uintLessThan(u32, 2);
            const m: Mode = if (h == .stp64) one(Mode, r, &.{ .pair_off, .pair_nt }) else one(Mode, r, &.{ .pair_post, .pair_pre });
            break :blk S.pair(if (v == 1) 1 else 2, v, 0, m, 3);
        },
        .ldr_v => blk: {
            if (r.uintLessThan(u32, 6) == 0) break :blk if (r.boolean()) S.lit(0, 1, 4) else S.lit(1, 1, 8);
            break :blk S.f(r.uintLessThan(u32, 4), 1, 1, one(Mode, r, &.{ .uimm, .unscaled, .post, .pre, .regoff }), true);
        },
        .ldr_q_i => if (r.uintLessThan(u32, 5) == 0) S.lit(2, 1, 16) else S.f(0, 1, 3, one(Mode, r, &.{ .uimm, .unscaled }), true),
        .ldr_q_w => S.f(0, 1, 3, one(Mode, r, &.{ .post, .pre }), true),
        .ldr_q_r => S.f(0, 1, 3, .regoff, true),
        .str_q_i => S.f(0, 1, 2, one(Mode, r, &.{ .uimm, .unscaled }), false),
        .str_q_w => S.f(0, 1, 2, one(Mode, r, &.{ .post, .pre }), false),
        .str_q_r => S.f(0, 1, 2, .regoff, false),
        .ldp_q => S.pair(2, 1, 1, one(Mode, r, &.{ .pair_off, .pair_nt }), 4),
        .ldp_q_w => S.pair(2, 1, 1, one(Mode, r, &.{ .pair_post, .pair_pre }), 4),
        .stp_q => S.pair(2, 1, 0, one(Mode, r, &.{ .pair_off, .pair_nt }), 4),
        .stp_q_w => S.pair(2, 1, 0, one(Mode, r, &.{ .pair_post, .pair_pre }), 4),
        else => comptime unreachable,
    };
}

/// Where an access of n bytes should land (see above).
fn target(r: std.Random, n: u64) u64 {
    const page = r.uintLessThan(u64, 4);
    const cut = if (n > 1) r.intRangeAtMost(u64, 1, n - 1) else 0;
    return switch (r.uintLessThan(u32, 100)) {
        0...57 => kt.data_va + page * 4096 + r.uintLessThan(u64, 4096 - n + 1),
        58...63 => kt.data_va + page * 4096 + (if (r.boolean()) 4096 - n else 0), // a page's last or first bytes
        64...71 => kt.data_va + r.uintLessThan(u64, 3) * 4096 + 4096 - cut, // straddles two RW pages
        72...74 => kt.lazy_va - cut, // straddles into the unmapped page
        75...80 => kt.ro_va + r.uintLessThan(u64, 4096 - n + 1),
        81...82 => kt.ro_va + 4096 - cut, // straddles out of the read-only page
        83...89 => kt.code_va + r.uintLessThan(u64, 2 * 4096 - n + 1),
        90...92 => kt.lazy_va + r.uintLessThan(u64, 4096),
        93...96 => 0 -% (if (r.boolean()) cut else r.uintLessThan(u64, 64)), // wraps past 2^64
        else => r.uintLessThan(u64, 4096), // page 0
    };
}

/// ADR xd, t (t within 1 MiB of pc).
fn adr(rd: u32, pc: u64, t: u64) ?u32 {
    const d: i64 = @bitCast(t -% pc);
    if (d < -(1 << 20) or d >= 1 << 20) return null;
    const u: u32 = @truncate(@as(u64, @bitCast(d)));
    return 0x1000_0000 | ((u & 3) << 29) | (((u >> 2) & 0x7ffff) << 5) | rd;
}

fn sext(v: u64, comptime bits: u7) u64 {
    const s: u6 = @intCast(64 - bits);
    return @bitCast(@as(i64, @bitCast(v << s)) >> s);
}

/// After the n words at out (from pc0), now and then B code_va: the block
/// (from code_va) becomes a compiled self-loop, whose later passes find the
/// data TLB filled by the first one (a program's first access to a page
/// always misses and hands back). Returns the word count.
fn closeLoop(r: std.Random, out: []u32, pc0: u64, n: usize) usize {
    if (r.uintLessThan(u32, 8) != 0) return n;
    out[n] = 0x1400_0000 | (@as(u32, @truncate((kt.code_va -% (pc0 + 4 * n)) >> 2)) & 0x3ff_ffff);
    return n + 1;
}

/// The generator of kind h's test.
fn gen(comptime h: H) kt.Gen {
    return struct {
        fn g(r: std.Random, out: []u32, pc0: u64) usize {
            const f = form(h, r);
            var i: usize = 0;
            const t = target(r, f.n);
            // Registers: B the base (set by ADR), I an index (MOVZ/MOVN).
            const b_reg = kt.dst(r);
            var i_reg = kt.dst(r);
            while (i_reg == b_reg) i_reg = kt.dst(r);
            // Rt, Rt2: X loads never 31 (a load into XZR is generic).
            const pick = struct {
                fn rt(rr: std.Random, ff: Form, bb: u32, ii: u32) u32 {
                    return switch (rr.uintLessThan(u32, 10)) {
                        0 => bb,
                        1 => if (ff.mode == .regoff) ii else bb,
                        2 => if (ff.load and !ff.v) kt.dst(rr) else 31,
                        else => if (ff.v) rr.uintLessThan(u32, 32) else kt.dst(rr),
                    };
                }
            }.rt;
            const rt = pick(r, f, b_reg, i_reg);
            var w = f.word | rt;
            // Offset: the access is at base + off (post-index: at base).
            var off: u64 = 0;
            var use_reg_base = true;
            switch (f.mode) {
                .literal => {
                    const d: i64 = @bitCast((t & ~@as(u64, 3)) -% pc0);
                    // Out of reach: offset 0, the literal is the word itself.
                    if (d >= -(1 << 20) and d < 1 << 20) w |= (@as(u32, @truncate(@as(u64, @bitCast(d)) >> 2)) & 0x7ffff) << 5;
                    out[0] = w;
                    return closeLoop(r, out, pc0, 1);
                },
                .uimm => {
                    const imm = if (r.boolean()) r.uintLessThan(u32, 64) else r.uintLessThan(u32, 4096);
                    off = @as(u64, imm) << f.scale;
                    w |= imm << 10;
                },
                .unscaled, .unpriv, .pre, .post => {
                    const imm = r.intRangeAtMost(i32, -256, 255);
                    w |= (@as(u32, @bitCast(imm)) & 0x1ff) << 12;
                    if (f.mode != .post) off = @bitCast(@as(i64, imm));
                },
                .pair_off, .pair_nt, .pair_pre, .pair_post => {
                    const imm = r.intRangeAtMost(i32, -64, 63);
                    // Rt2: like Rt, sometimes equal to it.
                    const rt2 = if (r.uintLessThan(u32, 6) == 0) rt else pick(r, f, b_reg, i_reg);
                    w |= ((@as(u32, @bitCast(imm)) & 0x7f) << 15) | (rt2 << 10);
                    if (f.mode != .pair_post) off = @as(u64, @bitCast(@as(i64, imm))) << f.scale;
                },
                .regoff => {
                    const option = one(u32, r, &.{ 2, 3, 6, 7 }); // UXTW, LSL, SXTW, SXTX
                    const s = r.uintLessThan(u32, 2);
                    const xzr_index = r.uintLessThan(u32, 10) == 0;
                    var v: u64 = 0;
                    if (!xzr_index) {
                        const k = r.uintLessThan(u32, 300);
                        const neg = option != 2 and r.boolean() or r.uintLessThan(u32, 20) == 0;
                        const wide = r.uintLessThan(u32, 4) != 0; // else a W MOVN: 0x0000_0000_ffff_xxxx
                        out[i] = if (neg)
                            (if (wide) @as(u32, 0x9280_0000) else 0x1280_0000) | (k << 5) | i_reg // movn
                        else
                            0xd280_0000 | (k << 5) | i_reg; // movz
                        v = if (!neg) k else if (wide) ~@as(u64, k) else ~@as(u64, k) & 0xffff_ffff;
                        i += 1;
                    }
                    const shift: u6 = if (s == 1) f.scale else 0;
                    off = switch (option) {
                        2 => (v & 0xffff_ffff) << shift,
                        6 => sext(v, 32) << shift,
                        else => v << shift,
                    };
                    w |= ((if (xzr_index) 31 else i_reg) << 16) | (option << 13) | (s << 12);
                },
            }
            // The base: ADR to t - off, or (now and then, and when that is
            // out of reach) one of the fixed bases with this offset.
            if (r.uintLessThan(u32, 7) != 0) {
                if (adr(b_reg, pc0 + 4 * i, t -% off)) |a| {
                    out[i] = a;
                    i += 1;
                } else use_reg_base = false;
            } else use_reg_base = false;
            const rn = if (use_reg_base) b_reg else kt.base(r);
            out[i] = w | (rn << 5);
            return closeLoop(r, out, pc0, i + 1);
        }
    }.g;
}

// Loops end at the budget (or a fault). Half the programs start with
// filled data TLBs, so that also a first access runs compiled (a page end
// straddle into an unmapped page must still hand back).
const mem_opt: kt.Opt = .{ .rounds = 200, .budget = 3000 };
const warm_opt: kt.Opt = .{ .rounds = 200, .budget = 3000, .warm_tlb = true, .seed = 3 };

fn both(comptime h: H) !void {
    try kt.kind(h, gen(h), mem_opt);
    try kt.kind(h, gen(h), warm_opt);
}

test "a64 jit mem: ldr8_i" {
    try both(.ldr8_i);
}
test "a64 jit mem: ldr16_i" {
    try both(.ldr16_i);
}
test "a64 jit mem: ldr32_i" {
    try both(.ldr32_i);
}
test "a64 jit mem: ldr64_i" {
    try both(.ldr64_i);
}
test "a64 jit mem: ldr8_w" {
    try both(.ldr8_w);
}
test "a64 jit mem: ldr16_w" {
    try both(.ldr16_w);
}
test "a64 jit mem: ldr32_w" {
    try both(.ldr32_w);
}
test "a64 jit mem: ldr64_w" {
    try both(.ldr64_w);
}
test "a64 jit mem: ldr8_r" {
    try both(.ldr8_r);
}
test "a64 jit mem: ldr16_r" {
    try both(.ldr16_r);
}
test "a64 jit mem: ldr32_r" {
    try both(.ldr32_r);
}
test "a64 jit mem: ldr64_r" {
    try both(.ldr64_r);
}
test "a64 jit mem: str8_i" {
    try both(.str8_i);
}
test "a64 jit mem: str16_i" {
    try both(.str16_i);
}
test "a64 jit mem: str32_i" {
    try both(.str32_i);
}
test "a64 jit mem: str64_i" {
    try both(.str64_i);
}
test "a64 jit mem: str8_w" {
    try both(.str8_w);
}
test "a64 jit mem: str16_w" {
    try both(.str16_w);
}
test "a64 jit mem: str32_w" {
    try both(.str32_w);
}
test "a64 jit mem: str64_w" {
    try both(.str64_w);
}
test "a64 jit mem: str8_r" {
    try both(.str8_r);
}
test "a64 jit mem: str16_r" {
    try both(.str16_r);
}
test "a64 jit mem: str32_r" {
    try both(.str32_r);
}
test "a64 jit mem: str64_r" {
    try both(.str64_r);
}
test "a64 jit mem: ldp32" {
    try both(.ldp32);
}
test "a64 jit mem: ldp64" {
    try both(.ldp64);
}
test "a64 jit mem: ldp32_w" {
    try both(.ldp32_w);
}
test "a64 jit mem: ldp64_w" {
    try both(.ldp64_w);
}
test "a64 jit mem: stp32" {
    try both(.stp32);
}
test "a64 jit mem: stp64" {
    try both(.stp64);
}
test "a64 jit mem: stp32_w" {
    try both(.stp32_w);
}
test "a64 jit mem: stp64_w" {
    try both(.stp64_w);
}
test "a64 jit mem: ldr_v" {
    try both(.ldr_v);
}
test "a64 jit mem: ldr_q_i" {
    try both(.ldr_q_i);
}
test "a64 jit mem: ldr_q_w" {
    try both(.ldr_q_w);
}
test "a64 jit mem: ldr_q_r" {
    try both(.ldr_q_r);
}
test "a64 jit mem: str_q_i" {
    try both(.str_q_i);
}
test "a64 jit mem: str_q_w" {
    try both(.str_q_w);
}
test "a64 jit mem: str_q_r" {
    try both(.str_q_r);
}
test "a64 jit mem: ldp_q" {
    try both(.ldp_q);
}
test "a64 jit mem: ldp_q_w" {
    try both(.ldp_q_w);
}
test "a64 jit mem: stp_q" {
    try both(.stp_q);
}
test "a64 jit mem: stp_q_w" {
    try both(.stp_q_w);
}

// Stores into the code pages, mapped writable: a store into the decoded
// block (or the page it is on) hands back, and the interpreter's store ends
// the block (SMC); the next instruction is the stored word.
const smc_opt: kt.Opt = .{ .rounds = 300, .budget = 3000, .rwx_code = true, .warm_tlb = true, .seed = 2 };

test "a64 jit mem: str32_i into decoded code" {
    try kt.kind(.str32_i, gen(.str32_i), smc_opt);
}
test "a64 jit mem: str64_r into decoded code" {
    try kt.kind(.str64_r, gen(.str64_r), smc_opt);
}
test "a64 jit mem: stp64_w into decoded code" {
    try kt.kind(.stp64_w, gen(.stp64_w), smc_opt);
}
test "a64 jit mem: stp_q into decoded code" {
    try kt.kind(.stp_q, gen(.stp_q), smc_opt);
}
