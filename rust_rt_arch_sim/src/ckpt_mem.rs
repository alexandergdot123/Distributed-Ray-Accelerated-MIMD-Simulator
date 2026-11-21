// AI [ckpt] (Alex): checkpoint save/restore for one stack's MemSystem (cache, MSHRs, DRAM channel model, link windows, router, stats).
//   Child module of memory/mod.rs (declared there with #[path]) so it can read the private fields. The configuration (cfg, and the
//   cycle conversions in `y`) is NOT restored: a restored run uses the latencies/sizes of the code it was built with. If the cache
//   or channel geometry changed, that part of the state is dropped (cold) with a warning instead of being loaded into the wrong shape.

use super::*;
use super::net::credit_board;
use crate::ckpt_fmt::{C, P, Rec, RecR};
use crate::core::ckpt_core;

fn kind_u8(k: MemKind) -> u8 { match k { MemKind::Read => 0, MemKind::Write => 1, MemKind::Atomic => 2 } }
fn kind_load(v: u8) -> MemKind { match v { 0 => MemKind::Read, 1 => MemKind::Write, _ => MemKind::Atomic } }
fn reply_save(r: &Reply, p: &mut P) { p.usize(r.origin_stack).u32(r.core_id).usize(r.register_index).u32(r.value); }
fn reply_load(c: &mut C) -> Reply { Reply { origin_stack: c.usize(), core_id: c.u32(), register_index: c.usize(), value: c.u32() } }
fn req_save(q: &MemReq, p: &mut P) {
    p.u64(q.arrival).usize(q.addr).u8(kind_u8(q.kind));
    match &q.reply { Some(r) => { p.u8(1); reply_save(r, p); } None => { p.u8(0); } }
}
fn req_load(c: &mut C) -> MemReq {
    let arrival = c.u64();
    let addr = c.usize();
    let kind = kind_load(c.u8());
    let reply = if c.u8() != 0 { Some(reply_load(c)) } else { None };
    MemReq { arrival, addr, kind, reply }
}
fn done_save(d: &Done, p: &mut P) { p.u64(d.ready); reply_save(&d.reply, p); }
fn done_load(c: &mut C) -> Done { Done { ready: c.u64(), reply: reply_load(c) } }
fn heap_save(h: &BinaryHeap<Reverse<(u64, u64)>>, p: &mut P) {
    let mut v: Vec<(u64, u64)> = h.iter().map(|r| r.0).collect();
    v.sort();
    p.u64(v.len() as u64);
    for (a, b) in v { p.u64(a).u64(b); }
}
fn heap_load(c: &mut C) -> BinaryHeap<Reverse<(u64, u64)>> {
    let n = c.u64() as usize;
    (0..n).map(|_| Reverse((c.u64(), c.u64()))).collect()
}
fn bw_save(w: &BwWindow, p: &mut P) {
    p.u64(w.buf.len() as u64);
    for v in w.buf.iter() { p.u32(*v); }
    p.u64(w.base).u64(w.n).u64(w.k).bool(w.on).u64(0).u64(w.held).u64(w.bytes); // 0: the removed reserve_fifo frontier
}
fn bw_load(w: &mut BwWindow, c: &mut C) {
    let n = c.u64() as usize;
    w.buf = (0..n).map(|_| c.u32()).collect();
    w.base = c.u64();
    let (_n, _k, _on) = (c.u64(), c.u64(), c.bool()); // window size / budget / on come from the current config
    let _frontier = c.u64(); // removed with reserve_fifo
    w.held = c.u64();
    w.bytes = c.u64();
}

// AI [308] / [310]: router state. v2 ("net2") adds each message's VC, 2 inputs per source stack, ring credits and the credit-board
//   entries on their way to this stack. "net" ([308] checkpoints) still loads: input i -> 2 i (VC 0).
fn msg_save(m: &NetMsg, p: &mut P) {
    p.u64(m.ready).u64(m.bytes).usize(m.dst);
    match &m.p {
        NetPayload::Req(r) => { p.u8(0); ckpt_core::req_save(r, p); p.usize(r.hop_from); p.u8(r.hop_vc); }
        NetPayload::Rep(o) => { p.u8(1); ckpt_core::op_save(o, p); p.u8(o.hop_vc); }
    }
}
fn msg_load(c: &mut C, v2: bool) -> NetMsg {
    let (ready, bytes, dst) = (c.u64(), c.u64(), c.usize());
    let p = if c.u8() == 0 {
        let mut r = ckpt_core::req_load(c); r.hop_from = c.usize(); if v2 { r.hop_vc = c.u8(); } NetPayload::Req(r)
    } else {
        let mut o = ckpt_core::op_load(c); if v2 { o.hop_vc = c.u8(); } NetPayload::Rep(o)
    };
    NetMsg { ready, bytes, dst, p }
}
fn port_save(pt: &NetPort, p: &mut P) {
    bw_save(&pt.win, p);
    p.usize(pt.rr).u64(pt.sent).u64(pt.stall).u64(pt.cstall).usize(pt.maxq).u64(pt.q.len() as u64);
    for q in pt.q.iter() { p.u64(q.len() as u64); for m in q.iter() { msg_save(m, p); } }
}
fn port_load(pt: &mut NetPort, c: &mut C, v2: bool) {
    bw_load(&mut pt.win, c);
    pt.rr = c.usize(); pt.sent = c.u64(); pt.stall = c.u64(); if v2 { pt.cstall = c.u64(); } pt.maxq = c.usize();
    let n = c.u64() as usize;
    let scale = if v2 || pt.q.len() == 1 { 1 } else { 2 }; // [308]: one input per source stack
    for i in 0..n {
        let m = c.u64() as usize;
        let v: VecDeque<NetMsg> = (0..m).map(|_| msg_load(c, v2)).collect();
        let j = i * scale;
        assert!(j < pt.q.len() || v.is_empty(), "CKPT: router port has more inputs than this build's stack count");
        if j < pt.q.len() { pt.q[j] = v; }
    }
    if pt.rr >= pt.q.len() { pt.rr = 0; } else { pt.rr *= scale; }
}

impl MemSystem {
    pub(crate) fn ckpt_save(&self, r: &mut Rec) {
        r.f("geometry", |p| { p.usize(self.tags.len()).usize(self.plru.len()).usize(self.chans.len()).usize(self.chans.first().map(|c| c.banks.len()).unwrap_or(0)).usize(self.bw_ring.len()); });
        r.f("cfg_text", |p| { p.str(&format!("{:?}", self.cfg)); }); // for reference only
        r.f("seq", |p| { p.u64(self.seq); });
        r.f("inq", |p| { p.u64(self.inq.len() as u64); for q in self.inq.iter() { req_save(q, p); } });
        r.f("tags", |p| { p.vu64(&self.tags); });
        r.f("dirty", |p| { p.vbool(&self.dirty); });
        r.f("plru", |p| { p.vu64(&self.plru); });
        r.f("mshr", |p| {
            let mut v: Vec<(&u64, &Mshr)> = self.mshr.iter().collect();
            v.sort_by_key(|x| *x.0);
            p.u64(v.len() as u64);
            for (line, m) in v {
                p.u64(*line).opt_u64(m.fill_done).bool(m.dirty).u64(m.accepted).u64(m.waiting.len() as u64);
                for (rep, k, t) in m.waiting.iter() { reply_save(rep, p); p.u8(kind_u8(*k)).u64(*t); }
            }
        });
        r.f("fills", |p| heap_save(&self.fills, p));
        r.f("chans", |p| {
            p.u64(self.chans.len() as u64);
            for ch in self.chans.iter() {
                p.u64(ch.bq.len() as u64);
                for q in ch.bq.iter() {
                    p.u64(q.len() as u64);
                    for t in q.iter() { p.u64(t.line).usize(t.bank).u64(t.row).bool(t.write).u64(t.ready).u64(t.seq); }
                }
                p.usize(ch.queued);
                p.u64(ch.banks.len() as u64);
                for b in ch.banks.iter() { p.opt_u64(b.open_row).f64(b.act_t).f64(b.next_act).f64(b.next_pre).f64(b.next_col).f64(b.busy_until); }
                p.u64(ch.bus.len() as u64);
                for (a, b) in ch.bus.iter() { p.f64(*a).f64(*b); }
            }
        });
        r.f("bw_ring", |p| { p.vu32(&self.bw_ring); });
        r.f("bw_cleared", |p| { p.u64(self.bw_cleared); });
        r.f("local_q", |p| { p.u64(self.local_q.len() as u64); for q in self.local_q.iter() { req_save(q, p); } });
        r.f("far_q", |p| { // AI [361]: the cache arbiter
            p.u64(self.far_q.len() as u64);
            for q in self.far_q.iter() { p.u64(q.len() as u64); for (s, x) in q.iter() { p.u64(*s); req_save(x, p); } }
            p.u64(self.far_seq).u64(self.arb_rr as u64).u64(self.credit.len() as u64);
            for c in self.credit.iter() { p.f64(*c); }
        });
        r.f("rep_local", |p| heap_save(&self.rep_local, p));
        r.f("rep_far", |p| heap_save(&self.rep_far, p));
        r.f("rep_store", |p| {
            let mut v: Vec<(&u64, &Done)> = self.rep_store.iter().collect();
            v.sort_by_key(|x| *x.0);
            p.u64(v.len() as u64);
            for (k, d) in v { p.u64(*k); done_save(d, p); }
        });
        r.f("core_in", |p| bw_save(&self.core_in, p));
        r.f("core_out", |p| bw_save(&self.core_out, p));
        r.f("net2", |p| { // AI [310]
            assert!(self.net.tx.is_empty() && self.net.ejected.is_empty());
            p.u64(self.net.inj.len() as u64);
            for c in 0..self.net.inj.len() {
                port_save(&self.net.inj[c], p);
                p.u64(self.net.out[c].len() as u64);
                for o in self.net.out[c].iter() { port_save(o, p); }
                port_save(&self.net.ej[c], p);
                p.u64(self.net.credits[c].len() as u64);
                for k in self.net.credits[c].iter() { p.u64(k[0] as u64).u64(k[1] as u64); }
            }
            let b = credit_board()[self.stack_id].lock().unwrap(); // all stack threads are between barriers here
            p.u64(b.len() as u64);
            for e in b.iter() { p.u64(e.0).usize(e.1).u8(e.2).u8(e.3); }
        });
        r.f("out", |p| { p.u64(self.out.len() as u64); for d in self.out.iter() { done_save(d, p); } });
        r.f("stats", |p| {
            let s = &self.stats;
            p.u64(s.accesses).u64(s.reads).u64(s.writes).u64(s.atomics).u64(s.hits).u64(s.misses).u64(s.merges).u64(s.fills)
                .u64(s.writebacks).u64(s.row_hits).u64(s.row_empty).u64(s.row_conflicts).u64(s.dram_bytes).u64(s.bw_delays)
                .u64(s.mshr_stall_cycles).u64(s.port_stall_cycles).usize(s.max_inq).u64(s.miss_lat_sum).u64(s.reply_lat_sum).u64(s.replies);
        });
    }

    pub(crate) fn ckpt_load(&mut self, r: &RecR) {
        // geometry check: only load the cache / channel state if the shapes still match the current config
        let mut cache_ok = true;
        let mut chan_ok = true;
        let mut ring_ok = true;
        r.g("geometry", |c| {
            let (t, s, ch, b, ring) = (c.usize(), c.usize(), c.usize(), c.usize(), c.usize());
            cache_ok = t == self.tags.len() && s == self.plru.len();
            chan_ok = ch == self.chans.len() && b == self.chans.first().map(|c| c.banks.len()).unwrap_or(0);
            ring_ok = ring == self.bw_ring.len();
        });
        if !cache_ok { println!("CKPT WARNING: stack {} cache geometry changed: cache and MSHRs start cold", self.stack_id); }
        if !chan_ok { println!("CKPT WARNING: stack {} DRAM channel/bank geometry changed: channel queues start empty", self.stack_id); }
        // pre-[308] checkpoints: far requests and replies waiting at this stack's incoming link (old model), moved in below
        let mut delayed: BinaryHeap<Reverse<(u64, u64)>> = BinaryHeap::new();
        let mut delayed_reqs: HashMap<u64, MemReq> = HashMap::new();
        let mut rep_in: BinaryHeap<Reverse<(u64, u64)>> = BinaryHeap::new();
        r.g("delayed", |c| delayed = heap_load(c));
        r.g("delayed_reqs", |c| {
            let n = c.u64() as usize;
            for _ in 0..n { let k = c.u64(); let q = req_load(c); delayed_reqs.insert(k, q); }
        });
        r.g("seq", |c| self.seq = c.u64());
        r.g("inq", |c| { let n = c.u64() as usize; self.inq = (0..n).map(|_| req_load(c)).collect(); });
        if cache_ok {
            r.g("tags", |c| self.tags = c.vu64());
            r.g("dirty", |c| self.dirty = c.vbool());
            r.g("plru", |c| self.plru = c.vu64());
            r.g("mshr", |c| {
                let n = c.u64() as usize;
                self.mshr = HashMap::new();
                for _ in 0..n {
                    let line = c.u64();
                    let fill_done = c.opt_u64();
                    let dirty = c.bool();
                    let accepted = c.u64();
                    let w = c.u64() as usize;
                    let waiting = (0..w).map(|_| { let rep = reply_load(c); let k = kind_load(c.u8()); let t = c.u64(); (rep, k, t) }).collect();
                    self.mshr.insert(line, Mshr { fill_done, dirty, accepted, waiting });
                }
            });
            r.g("fills", |c| self.fills = heap_load(c));
        }
        if chan_ok {
            r.g("chans", |c| {
                let n = c.u64() as usize;
                for i in 0..n {
                    let nb = c.u64() as usize;
                    let bq: Vec<VecDeque<DramTxn>> = (0..nb).map(|_| {
                        let m = c.u64() as usize;
                        (0..m).map(|_| DramTxn { line: c.u64(), bank: c.usize(), row: c.u64(), write: c.bool(), ready: c.u64(), seq: c.u64() }).collect()
                    }).collect();
                    let queued = c.usize();
                    let nbank = c.u64() as usize;
                    let banks: Vec<Bank> = (0..nbank).map(|_| Bank { open_row: c.opt_u64(), act_t: c.f64(), next_act: c.f64(), next_pre: c.f64(), next_col: c.f64(), busy_until: c.f64() }).collect();
                    let nbus = c.u64() as usize;
                    let bus: Vec<(f64, f64)> = (0..nbus).map(|_| (c.f64(), c.f64())).collect();
                    self.chans[i] = Channel { bq, queued, banks, bus };
                }
            });
        }
        if ring_ok { r.g("bw_ring", |c| self.bw_ring = c.vu32()); }
        r.g("bw_cleared", |c| self.bw_cleared = c.u64());
        r.g("local_q", |c| { let n = c.u64() as usize; self.local_q = (0..n).map(|_| req_load(c)).collect(); });
        r.g("far_q", |c| { // AI [361]; absent in older checkpoints (their far requests are all in inq)
            let n = c.u64() as usize;
            self.far_q = (0..n).map(|_| { let m = c.u64() as usize; (0..m).map(|_| { let s = c.u64(); (s, req_load(c)) }).collect() }).collect();
            self.far_seq = c.u64();
            self.arb_rr = c.u64() as usize;
            let k = c.u64() as usize;
            self.credit = (0..k).map(|_| c.f64()).collect();
        });
        r.g("rep_local", |c| self.rep_local = heap_load(c));
        r.g("rep_far", |c| self.rep_far = heap_load(c));
        r.g("rep_in", |c| rep_in = heap_load(c));
        r.g("rep_store", |c| {
            let n = c.u64() as usize;
            self.rep_store = HashMap::new();
            for _ in 0..n { let k = c.u64(); let d = done_load(c); self.rep_store.insert(k, d); }
        });
        r.g("core_in", |c| bw_load(&mut self.core_in, c));
        r.g("core_out", |c| bw_load(&mut self.core_out, c));
        let mut have_net2 = false; // AI [310]
        r.g("net2", |c| {
            have_net2 = true;
            let nc = c.u64() as usize;
            assert_eq!(nc, self.net.inj.len(), "CKPT: router class count changed");
            for k in 0..nc {
                port_load(&mut self.net.inj[k], c, true);
                let n = c.u64() as usize;
                for i in 0..n {
                    if i < self.net.out[k].len() { port_load(&mut self.net.out[k][i], c, true); }
                    else { let mut x = NetPort::new(0.0, 1.0, 1, 1); port_load(&mut x, c, true); assert!(x.queued() == 0, "CKPT: router link to a stack this build lacks"); }
                }
                port_load(&mut self.net.ej[k], c, true);
                let n = c.u64() as usize;
                for i in 0..n {
                    let (a, b) = (c.u64() as i64, c.u64() as i64);
                    if i < self.net.credits[k].len() { self.net.credits[k][i] = [a, b]; }
                }
            }
            let n = c.u64() as usize;
            let mut b = credit_board()[self.stack_id].lock().unwrap();
            b.clear();
            for _ in 0..n { let e = (c.u64(), c.usize(), c.u8(), c.u8()); b.push(e); }
        });
        if !have_net2 {
            r.g("net", |c| { // AI [308]: absent in older checkpoints (the router starts empty)
                let nc = c.u64() as usize;
                assert_eq!(nc, self.net.inj.len(), "CKPT: router class count changed");
                for k in 0..nc {
                    port_load(&mut self.net.inj[k], c, false);
                    let n = c.u64() as usize;
                    for i in 0..n {
                        if i < self.net.out[k].len() { port_load(&mut self.net.out[k][i], c, false); }
                        else { let mut x = NetPort::new(0.0, 1.0, 1, 1); port_load(&mut x, c, false); assert!(x.queued() == 0, "CKPT: router link to a stack this build lacks"); }
                    }
                    port_load(&mut self.net.ej[k], c, false);
                }
            });
        }
        r.g("out", |c| { let n = c.u64() as usize; self.out = (0..n).map(|_| done_load(c)).collect(); });
        { // AI [308]: a pre-[308] checkpoint's far requests and replies waiting at the old incoming link go straight in
            let mut v: Vec<(u64, u64)> = delayed.drain().map(|r| r.0).collect();
            v.sort();
            for (_, sq) in v { if let Some(q) = delayed_reqs.remove(&sq) { self.inq.push_back(q); } }
            let mut v: Vec<(u64, u64)> = rep_in.drain().map(|r| r.0).collect();
            v.sort();
            for (t, sq) in v { if let Some(mut d) = self.rep_store.remove(&sq) { d.ready = d.ready.max(t); self.out.push(d); } } // AI [356]: after "out" is loaded (it used to overwrite them)
        }
        r.g("stats", |c| {
            let s = &mut self.stats;
            s.accesses = c.u64(); s.reads = c.u64(); s.writes = c.u64(); s.atomics = c.u64(); s.hits = c.u64(); s.misses = c.u64();
            s.merges = c.u64(); s.fills = c.u64(); s.writebacks = c.u64(); s.row_hits = c.u64(); s.row_empty = c.u64();
            s.row_conflicts = c.u64(); s.dram_bytes = c.u64(); s.bw_delays = c.u64(); s.mshr_stall_cycles = c.u64();
            s.port_stall_cycles = c.u64(); s.max_inq = c.usize(); s.miss_lat_sum = c.u64(); s.reply_lat_sum = c.u64(); s.replies = c.u64();
        });
    }
}
