// AI [ckpt] (Alex): checkpoint save/restore for everything that lives inside a Core (and the queue types it owns). This file is a
//   child module of core.rs (declared there with #[path]), so it can read the private fields without changing any of them to pub.
//   Nothing here runs unless a checkpoint is being written or loaded.

use super::*;
use crate::ckpt_fmt::{C, P, Rec, RecR};
use std::sync::atomic::Ordering as O;

// ---------------------------------------------------------------- ring buffers

/// Contents of one SPSC ring (oldest first) plus its pop mark. Head/tail absolute values are not kept: only their difference matters.
fn ring_save<T>(q: &Inner<T>, p: &mut P, f: impl Fn(&T, &mut P)) {
    let t = q.tail.load(O::Acquire);
    let h = q.head.load(O::Acquire);
    let n = h.wrapping_sub(t);
    p.u64(n as u64);
    p.u64(q.pop_mark.load(O::Acquire));
    for i in 0..n {
        let idx = (t.wrapping_add(i)) % q.capacity;
        let v = unsafe { (*q.buffer[idx].get()).assume_init_ref() };
        f(v, p);
    }
}
/// Empty the ring, then refill it from the checkpoint. Entries that no longer fit (capacity changed in the code) are dropped with a warning.
fn ring_load<T>(q: &Inner<T>, c: &mut C, f: impl Fn(&mut C) -> T, what: &str) {
    while q.pop().is_some() {}
    let n = c.u64() as usize;
    let pm = c.u64();
    let mut lost = 0;
    for _ in 0..n {
        let v = f(c);
        if q.push(v).is_err() { lost += 1; }
    }
    q.pop_mark.store(pm, O::Release);
    if lost > 0 { println!("CKPT WARNING: {} entries of {} did not fit (capacity changed?)", lost, what); }
}

// ---------------------------------------------------------------- element codecs

fn flit_save(f: &Flit, p: &mut P) {
    p.u64(f.cycle_to_read).u32(f.value_to_send).u16(f.mailbox_id).u16(f.destination_x).u16(f.destination_y)
        .u16(f.origin_x).u16(f.origin_y).u8(0).u8(0).u16(0).u64(0); // zeros: the removed sender-debug fields (keeps the format)
}
fn flit_load(c: &mut C) -> Flit {
    let f = Flit {
        cycle_to_read: c.u64(), value_to_send: c.u32(), mailbox_id: c.u16(), destination_x: c.u16(), destination_y: c.u16(),
        origin_x: c.u16(), origin_y: c.u16(),
    };
    let _ = (c.u8(), c.u8(), c.u16(), c.u64()); // the removed sender-debug fields
    f
}
fn stage_save(s: &PipelineStage, p: &mut P) { p.u64(s.cycle_to_read).u32(s.calculated_val).usize(s.register_index); }
fn stage_load(c: &mut C) -> PipelineStage { PipelineStage { cycle_to_read: c.u64(), calculated_val: c.u32(), register_index: c.usize() } }
pub(crate) fn op_save(o: &LongDramOp, p: &mut P) {
    p.usize(o.register_index).u32(o.calculated_val).u32(o.core_id).u64(o.ready_cycle).u64(o.sent_cycle).usize(o.src_stack);
}
pub(crate) fn op_load(c: &mut C) -> LongDramOp {
    LongDramOp { register_index: c.usize(), calculated_val: c.u32(), core_id: c.u32(), ready_cycle: c.u64(), sent_cycle: c.u64(), src_stack: c.usize(), hop_vc: 0 } // AI [310]: hop_vc saved separately
}

/// Every Operation variant, so an operation can be stored by name (robust to reordering the enum). Keep in sync with `enum Operation`.
const ALL_OPS: [Operation; 57] = {
    use Operation::*;
    [Add, Sub, And, Or, Xor, Sll, Srl, Sra, Mul, Div, Mod, FPAdd, FPMul, FPSub, FPMac, FPEQ, FPLT, FPSetAccumulator, FPStoreAccumulator,
     FPMinMax, StoreByte, StoreHalf, StoreWord, LoadByteSigned, LoadByteUnsigned, LoadHalfSigned, LoadHalfUnsigned, LoadWord, AtomicAdd,
     BranchEq, BranchNe, BranchLTE, BranchGT, BranchLTEU, BranchGTU, Jump, BlockVal, NonBlockVal, Yield, GetThreadOwnership, SetCtx,
     RelinquishOwnership, EnableInterrupts, DisableInterrupts, SetMemoryBits, SwitchCtx, ReadSignedByteDram, ReadUnsignedByteDram,
     ReadSignedHalfDram, ReadUnsignedHalfDram, ReadWordDram, StoreWordDram, StoreHalfDram, StoreByteDram, AtomicAddDram, SendFlit, GetLowClock]
};
fn opname_load(n: &str) -> Operation {
    ALL_OPS.iter().copied().find(|o| format!("{:?}", o) == n).unwrap_or_else(|| panic!("checkpoint: unknown Operation {}", n))
}
pub(crate) fn req_save(r: &LongDramRequest, p: &mut P) {
    p.usize(r.register_index).usize(r.address).str(&format!("{:?}", r.op)).u32(r.value_to_write).u32(r.core_id)
        .usize(r.origin_stack).u64(r.issue_cycle).u16(r.dbg_pc);
}
pub(crate) fn req_load(c: &mut C) -> LongDramRequest {
    let register_index = c.usize();
    let address = c.usize();
    let op = opname_load(&c.str());
    //AI[308] LongDramRequest { register_index, address, op, value_to_write: c.u32(), core_id: c.u32(), origin_stack: c.usize(), issue_cycle: c.u64(), dbg_pc: c.u16() }
    let (value_to_write, core_id, origin_stack, issue_cycle, dbg_pc) = (c.u32(), c.u32(), c.usize(), c.u64(), c.u16());
    LongDramRequest { register_index, address, op, value_to_write, core_id, origin_stack, issue_cycle, dbg_pc, hop_from: origin_stack, hop_vc: 0 } // AI [308] / [310]: hop_from saved separately
}

fn pq_save(q: &PrioritizedInner, p: &mut P) { for l in 0..2 { ring_save(&q.lanes[l], p, flit_save); } }
fn pq_load(q: &PrioritizedInner, c: &mut C, what: &str) { for l in 0..2 { ring_load(&q.lanes[l], c, flit_load, what); } }

// ---------------------------------------------------------------- Core

impl Core {
    pub(crate) fn ckpt_id(&self) -> u32 { self.core_id }

    /// All of this core's state. Incoming NoC links are saved by the receiving core (its eater), so every link is saved exactly once.
    pub(crate) fn ckpt_save(&self, r: &mut Rec) {
        r.f("core_id", |p| { p.u32(self.core_id); });
        // pipeline and architectural state
        // lane 0 under the old names (a LANES = 1 checkpoint reads the same as before)
        r.f("fetch_pc", |p| { p.opt_u64(self.fetch_pc[0].map(|v| v as u64)); });
        r.f("fetched_value", |p| { p.opt_u64(self.fetched_value[0].map(|v| v as u64)); });
        r.f("decoded", |p| { match &self.decoded_instruction[0] { Some(d) => { p.u8(1).u32(d.raw_instruction).u16(d.pc); } None => { p.u8(0); } } });
        r.f("context_cnt", |p| { p.usize(self.context_cnt); });
        r.f("context_in_progress", |p| { p.usize(self.lane_ctx[0]); });
        // every lane (lane count, then per lane: context, fetch_pc, fetched word, decoded word, pending atomic write-back), owner_exclusive
        r.f("lanes", |p| {
            p.u64(LANES as u64);
            for l in 0..LANES {
                p.usize(self.lane_ctx[l]);
                p.opt_u64(self.fetch_pc[l].map(|v| v as u64));
                p.opt_u64(self.fetched_value[l].map(|v| v as u64));
                match &self.decoded_instruction[l] { Some(d) => { p.u8(1).u32(d.raw_instruction).u16(d.pc); } None => { p.u8(0); } }
                p.opt_u64(self.atomic_buffer[l].map(|v| v as u64));
            }
            p.u8(self.owner_exclusive as u8);
        });
        r.f("sleep_until", |p| { p.u64(CTX_CNT as u64); for v in self.sleep_until.iter() { p.u64(*v); } }); // AI [376]
        r.f("ctx_ownership", |p| { p.i8(self.ctx_ownership); });
        r.f("fp_accumulation", |p| { p.vu32(&self.fp_accumulation); });
        r.f("register_file", |p| { p.vu32(&self.register_file); });
        r.f("register_ready", |p| { p.vbool(&self.register_ready); });
        r.f("memory_bits", |p| { p.vu32(&self.memory_bits); });
        r.f("pc", |p| { p.u64(self.pc.len() as u64); for v in self.pc.iter() { p.u16(*v); } });
        r.f("runnable", |p| { p.vbool(&self.runnable); });
        r.f("sram", |p| { p.bytes(&self.sram); });
        r.f("cycle", |p| { p.u64(self.cycle); });
        r.f("interrupt_enable", |p| { p.u64(self.interrupt_enable.len() as u64); for v in self.interrupt_enable.iter() { p.vbool(v); } });
        // queues owned by the core
        r.f("dram_pending", |p| { p.u64(self.dram_pending.len() as u64); for o in self.dram_pending.iter() { op_save(o, p); } });
        r.f("fp_pipe", |p| ring_save(&self.fp_pipe.inner, p, stage_save));
        r.f("div_seq", |p| ring_save(&self.div_seq.inner, p, stage_save));
        r.f("noc_recv_fifo", |p| { p.u64(self.noc_recv_fifo.len() as u64); for q in self.noc_recv_fifo.iter() { ring_save(&q.inner, p, |v, p| { p.u32(*v); }); } });
        r.f("output_noc_send", |p| pq_save(&self.output_noc_send.inner, p));
        r.f("reject_send", |p| pq_save(&self.reject_send.inner, p));
        // rings shared with other threads: saved from the consumer side
        if let Some(e) = &self.dram_long_response { r.f("dram_long_response", |p| ring_save(&e.q, p, op_save)); }
        for (name, link) in [("noc_in_up", &self.up_noc), ("noc_in_down", &self.down_noc), ("noc_in_left", &self.left_noc), ("noc_in_right", &self.right_noc)] {
            if let Some(l) = link { r.f(name, |p| pq_save(&l.eater.q, p)); }
        }
        // statistics (end-of-run sim_logs plots)
        for (name, v) in [("up_noc_util", &self.up_noc_util), ("up_noc_congestion", &self.up_noc_congestion), ("down_noc_util", &self.down_noc_util),
            ("down_noc_congestion", &self.down_noc_congestion), ("left_noc_util", &self.left_noc_util), ("left_noc_congestion", &self.left_noc_congestion),
            ("right_noc_util", &self.right_noc_util), ("right_noc_congestion", &self.right_noc_congestion), ("mailbox_congestion", &self.mailbox_congestion),
            ("core_busy", &self.core_busy)] {
            r.f(name, |p| { p.vusize(v); });
        }
        if let Some(h) = &self.ready_hist { r.f("ready_hist", |p| { p.vu64(h); }); } // DRAEM_READY_HIST
        if let Some(h) = &self.reg_ready_hist { r.f("reg_ready_hist", |p| { p.vu64(h); }); } // AI [374] DRAEM_MONITOR
        r.f("counters", |p| {
            p.usize(self.dram_bytes_read_close).usize(self.dram_bytes_read_far).usize(self.dram_bytes_wrote_close).usize(self.dram_bytes_wrote_far)
                .usize(self.flits_sent).usize(self.flits_received).usize(self.flit_sent_manhattan_distance_traversed)
                .usize(self.flit_received_manhattan_distance_traversed).usize(self.auto_rejects);
        });
        // debug history (only affects debug prints)
        if let Some(d) = &self.debug { // DRAEM_DEBUG_HIST
            r.f("pc_hist", |p| { p.u64(d.pc.len() as u64); for (a, b) in d.pc.iter() { p.u16(*a).u32(*b); } });
            r.f("pc_hist_idx", |p| { p.vusize(&d.pc_idx); });
            r.f("mbox_last", |p| { for (a, b, c, e) in d.mbox_last.iter() { p.u16(*a).u16(*b).u32(*c).u64(*e); } });
        }
        r.f("mailbox_full_reported", |p| { p.vbool(&self.mailbox_full_reported); });
    }

    /// Restore from a checkpoint record. Fields missing from the record keep the value the freshly built core has.
    pub(crate) fn ckpt_load(&mut self, r: &RecR) {
        r.g("fetch_pc", |c| self.fetch_pc[0] = c.opt_u64().map(|v| v as u16));
        r.g("fetched_value", |c| self.fetched_value[0] = c.opt_u64().map(|v| v as u32));
        r.g("decoded", |c| { self.decoded_instruction[0] = if c.u8() != 0 { let raw = c.u32(); let pc = c.u16(); Some(decode_instruction(raw, pc)) } else { None }; });
        r.g("context_cnt", |c| self.context_cnt = c.usize());
        r.g("context_in_progress", |c| self.context_in_progress = c.usize());
        self.lane_ctx[0] = self.context_in_progress;
        r.g("ctx_ownership", |c| self.ctx_ownership = c.i8());
        r.g("fp_accumulation", |c| self.fp_accumulation = c.vu32());
        r.g("register_file", |c| self.register_file = c.vu32());
        r.g("register_ready", |c| self.register_ready = c.vbool());
        r.g("memory_bits", |c| { let v = c.vu32(); for (i, x) in v.iter().enumerate().take(self.memory_bits.len()) { self.memory_bits[i] = *x; } });
        r.g("pc", |c| { let n = c.u64() as usize; for i in 0..n { let v = c.u16(); if i < self.pc.len() { self.pc[i] = v; } } });
        r.g("runnable", |c| self.runnable = c.vbool());
        r.g("sram", |c| { let b = c.bytes(); let n = b.len().min(self.sram.len()); self.sram[..n].copy_from_slice(&b[..n]); });
        r.g("cycle", |c| self.cycle = c.u64());
        r.g("interrupt_enable", |c| { let n = c.u64() as usize; self.interrupt_enable = (0..n).map(|_| c.vbool()).collect(); });
        r.g("dram_pending", |c| { let n = c.u64() as usize; self.dram_pending = (0..n).map(|_| op_load(c)).collect(); });
        r.g("fp_pipe", |c| ring_load(&self.fp_pipe.inner, c, stage_load, "fp_pipe"));
        r.g("div_seq", |c| ring_load(&self.div_seq.inner, c, stage_load, "div_seq"));
        r.g("noc_recv_fifo", |c| {
            let n = c.u64() as usize;
            for i in 0..n {
                if i < self.noc_recv_fifo.len() { ring_load(&self.noc_recv_fifo[i].inner, c, |c| c.u32(), "noc_recv_fifo"); }
                else { let mut tmp: Inner<u32> = Inner::with_capacity(1 << 16); ring_load(&mut tmp, c, |c| c.u32(), "noc_recv_fifo (extra pipe)"); }
            }
        });
        r.g("output_noc_send", |c| pq_load(&self.output_noc_send.inner, c, "output_noc_send"));
        r.g("reject_send", |c| pq_load(&self.reject_send.inner, c, "reject_send"));
        if let Some(e) = &self.dram_long_response { r.g("dram_long_response", |c| ring_load(&e.q, c, op_load, "dram_long_response")); }
        for (name, link) in [("noc_in_up", &self.up_noc), ("noc_in_down", &self.down_noc), ("noc_in_left", &self.left_noc), ("noc_in_right", &self.right_noc)] {
            if let Some(l) = link { r.g(name, |c| pq_load(&l.eater.q, c, name)); }
        }
        r.g("up_noc_util", |c| self.up_noc_util = c.vusize());
        r.g("up_noc_congestion", |c| self.up_noc_congestion = c.vusize());
        r.g("down_noc_util", |c| self.down_noc_util = c.vusize());
        r.g("down_noc_congestion", |c| self.down_noc_congestion = c.vusize());
        r.g("left_noc_util", |c| self.left_noc_util = c.vusize());
        r.g("left_noc_congestion", |c| self.left_noc_congestion = c.vusize());
        r.g("right_noc_util", |c| self.right_noc_util = c.vusize());
        r.g("right_noc_congestion", |c| self.right_noc_congestion = c.vusize());
        r.g("mailbox_congestion", |c| self.mailbox_congestion = c.vusize());
        r.g("core_busy", |c| self.core_busy = c.vusize());
        if let Some(h) = self.ready_hist.as_mut() { r.g("ready_hist", |c| { let v = c.vu64(); for (i, x) in v.iter().enumerate().take(16) { h[i] = *x; } }); }
        if let Some(h) = self.reg_ready_hist.as_mut() { r.g("reg_ready_hist", |c| { let v = c.vu64(); for (i, x) in v.iter().enumerate().take(16) { h[i] = *x; } }); } // AI [374]
        r.g("counters", |c| {
            self.dram_bytes_read_close = c.usize(); self.dram_bytes_read_far = c.usize(); self.dram_bytes_wrote_close = c.usize();
            self.dram_bytes_wrote_far = c.usize(); self.flits_sent = c.usize(); self.flits_received = c.usize();
            self.flit_sent_manhattan_distance_traversed = c.usize(); self.flit_received_manhattan_distance_traversed = c.usize();
            self.auto_rejects = c.usize();
        });
        if let Some(d) = self.debug.as_mut() { // DRAEM_DEBUG_HIST: restored only when on in this run (and saved by the checkpointed run)
            r.g("pc_hist", |c| { let n = c.u64() as usize; let v: Vec<(u16, u32)> = (0..n).map(|_| (c.u16(), c.u32())).collect(); if v.len() == d.pc.len() { d.pc = v; } });
            r.g("pc_hist_idx", |c| { let v = c.vusize(); for (i, x) in v.iter().enumerate().take(16) { d.pc_idx[i] = *x; } });
            r.g("mbox_last", |c| { for i in 0..16 { d.mbox_last[i] = (c.u16(), c.u16(), c.u32(), c.u64()); } });
        }
        r.g("mailbox_full_reported", |c| { let v = c.vbool(); for (i, x) in v.iter().enumerate().take(self.mailbox_full_reported.len()) { self.mailbox_full_reported[i] = *x; } });
        self.ckpt_load_lanes(r);
        r.g("sleep_until", |c| { let n = c.u64() as usize; for i in 0..n { let v = c.u64(); if i < CTX_CNT { self.sleep_until[i] = v; } } }); // AI [376]
    }

    /// Lane state: the "lanes" record if its lane count matches LANES; otherwise (a LANES = 1 checkpoint, or another lane count) the
    /// running context and its pipeline go to their own lane (ctx % LANES), the other lanes start empty on their first context, and
    /// owner_exclusive is taken as "an owner exists and nothing is runnable" (true from the end of its getowner wait to its setctx).
    fn ckpt_load_lanes(&mut self, r: &RecR) {
        let mut done = false;
        r.g("lanes", |c| {
            let n = c.u64() as usize;
            let mut v = Vec::new();
            for _ in 0..n {
                let ctx = c.usize();
                let fpc = c.opt_u64().map(|v| v as u16);
                let fval = c.opt_u64().map(|v| v as u32);
                let dec = if c.u8() != 0 { let raw = c.u32(); let pc = c.u16(); Some(decode_instruction(raw, pc)) } else { None };
                let atom = c.opt_u64().map(|v| v as u16);
                v.push((ctx, fpc, fval, dec, atom));
            }
            let excl = c.u8() != 0;
            if n == LANES {
                for (l, (ctx, fpc, fval, dec, atom)) in v.into_iter().enumerate() {
                    self.lane_ctx[l] = ctx;
                    self.fetch_pc[l] = fpc;
                    self.fetched_value[l] = fval;
                    self.decoded_instruction[l] = dec;
                    self.atomic_buffer[l] = atom;
                }
                self.owner_exclusive = excl;
                done = true;
            }
        });
        if !done {
            let c0 = self.context_in_progress;
            let (fpc, fval, dec) = (self.fetch_pc[0], self.fetched_value[0], self.decoded_instruction[0]);
            for l in 0..LANES {
                self.lane_ctx[l] = l;
                self.fetch_pc[l] = None;
                self.fetched_value[l] = None;
                self.decoded_instruction[l] = None;
                self.atomic_buffer[l] = None;
            }
            let l0 = c0 % LANES;
            self.lane_ctx[l0] = c0;
            self.fetch_pc[l0] = fpc;
            self.fetched_value[l0] = fval;
            self.decoded_instruction[l0] = dec;
            self.owner_exclusive = self.ctx_ownership >= 0 && !self.runnable.iter().any(|&x| x);
        }
        self.context_in_progress = self.lane_ctx[0];
    }

    // patch-file helpers (used after a restore, before the run starts)
    pub(crate) fn ckpt_poke_sram(&mut self, addr: usize, v: u32) { for i in 0..4 { if addr + i < self.sram.len() { self.sram[addr + i] = (v >> (8 * i)) as u8; } } }
    pub(crate) fn ckpt_poke_reg(&mut self, ctx: usize, reg: usize, v: u32) { self.register_file[ctx * REGS_PER_CONTEXT + reg] = v; }
    pub(crate) fn ckpt_poke_pc(&mut self, ctx: usize, v: u16) { self.pc[ctx] = v; }
}

/// A stack's StackStats (thread.bin). The histogram records keep their old names, so older checkpoints load; a histogram of the
/// wrong length (an older layout) is left at zero.
pub(crate) fn ckpt_stats_save(s: &StackStats, r: &mut Rec) {
    r.f("pc_exec_hist", |p| { p.vu64(&s.pc_exec); });
    r.f("dram_pc_hist", |p| { p.vu64(&s.dram_pc); });
    let mut v: Vec<u64> = Vec::with_capacity(2 * s.br_taken.len());
    for (k, n) in s.br_taken.iter() { v.push(*k as u64); v.push(*n); }
    r.f("br_taken_hist", |p| { p.vu64(&v); });
    r.f("stack_hits", |p| { p.u64(s.leaf_hits).u64(s.branch_hits).u64(s.real_done); });
}
pub(crate) fn ckpt_stats_load(s: &mut StackStats, r: &RecR) {
    r.g("pc_exec_hist", |c| { let v = c.vu64(); if v.len() == s.pc_exec.len() { s.pc_exec = v; } });
    r.g("dram_pc_hist", |c| { let v = c.vu64(); if v.len() == s.dram_pc.len() { s.dram_pc = v; } });
    r.g("br_taken_hist", |c| { let v = c.vu64(); s.br_taken.clear(); for p in v.chunks(2) { if p.len() == 2 { s.br_taken.insert(p[0] as u32, p[1]); } } });
    r.g("stack_hits", |c| { s.leaf_hits = c.u64(); s.branch_hits = c.u64(); s.real_done = c.u64(); }); // absent in older checkpoints (see load_global)
}
