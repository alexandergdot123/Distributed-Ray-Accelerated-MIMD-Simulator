//! The stack-to-stack network: one router per stack, modeled cycle by cycle, plus the k-bytes-per-n-cycles bandwidth window that
//! caps every link in the memory system (BwWindow, also used for the core <-> cache links in mod.rs).
//!
//! AI [308] (Alex: starvation must be impossible in every topology, including all-to-all; unbounded buffers are fine).
//!   Two classes, 0 = requests and 1 = replies, never share a queue or a bandwidth window (DRAEM_NET_CLASSES: vnet splits each
//!   link's stack_link_gbs between them, dual gives each the full amount). Each class of each stack's router has
//!     inj      injection port: this stack's far requests (in issue order) or far replies (in completion order) enter the router
//!     out[nb]  one output link per neighbour stack (every other stack when DRAEM_STACK_TOPO = all, i.e. direct pair links)
//!     ej       ejection port: messages for this stack leave the router (requests to the cache's input queue, replies to the cores)
//!   AI [360] (Alex: "we are pretending here that the bottleneck is wires, not routing"): only the output links, the wires between
//!   stacks, have a bandwidth cap. inj and ej are uncapped: everything this stack's wires deliver reaches its memory side, and its
//!   own traffic is limited only by the wires it leaves on (was: inj and ej each capped at one link's rate, so a stack with 2-5
//!   incoming wires could only take in one wire's worth).
//!   Every port has one input queue per source: per upstream stack and VC, plus this stack's own injection. Each cycle a port
//!   serves its inputs round-robin (a served input goes to the back of the rotation) while its window has room. So an input with a
//!   waiting message is served within (number of inputs) messages of that port, whatever the other inputs offer: in a -> b -> c,
//!   b's own traffic gets at least half of b -> c however much a sends. A port's window always refills, so every message is
//!   eventually served: no starvation. Routes are minimal (topo.rs), so they cannot livelock.
//!   Off the ring topologies buffers are unbounded (no credits / backpressure), so no message waits for buffer space and the network
//!   cannot deadlock. On the ring topologies:
//! AI [310] (Alex: "Entrance into the ring can be unbounded. But the ring itself should have fixed slots"): on ring_bi / ring_uni every
//!   directed ring link has, per class, 2 virtual channels with `slots[class]` message slots each at the receiving stack (credit flow
//!   control). A message starts on VC 0 and moves to VC 1 when it crosses the dateline link (Topo::dateline), so VC 0 waits never
//!   close a loop around the ring and VC 1 messages never cross the dateline again: no deadlock with the finite slots. A sender
//!   holds a credit per free downstream slot; the receiver returns the credit when the message leaves that slot (forwarded on, or
//!   ejected), and it reaches the sender far_cycles later (credit wire). Each stack's own injection queue stays unbounded, and
//!   ejection always accepts. Other topologies keep unbounded link buffers (VC 0 only).
//!   DRAEM_RING_SLOTS: slots per VC per class per link; default = the link's bandwidth-delay product (messages of 8 bytes per cycle
//!   x (2 far_cycles + 1)), so the slots alone never cap an uncongested link.
//!
//! Cross-stack timing: a message leaving a link at cycle t reaches the next stack's router at t + far_cycles (main.rs carries it
//! over the channel between the two stack threads and calls net_arrive there).

use std::cmp::Reverse;
use std::collections::VecDeque;
use std::sync::{Mutex, OnceLock};

use crate::core::{LongDramOp, LongDramRequest, MAX_STACKS, NPS};

use super::config::MemConfig;
use super::topo::{next_hop, topo};
use super::{op_kind, Done, MemSystem, Reply};

/// AI [131]: a bandwidth cap on one link direction: at most k bytes in any n consecutive cycles (k = GB/s / GHz * n; gbs 0 = no cap).
/// try_now() is asked once per message per cycle: it books the bytes in the current cycle if every n-cycle window containing it stays
/// within k, else the message waits (held counts those cycles). `bytes` and `held` feed the MEMSTAT GB/s and stall columns.
pub struct BwWindow {
    pub(super) buf: VecDeque<u32>, // AI [131b]: bytes per cycle from cycle `base` on; grows as far ahead as needed (unbounded FIFO)
    pub(super) base: u64,
    pub(super) n: u64,
    pub(super) k: u64,
    pub(super) on: bool,
    pub held: u64,  // cycles messages waited on this window
    pub bytes: u64,
}

impl BwWindow {
    pub fn new(gbs: f64, freq: f64, n: usize) -> BwWindow {
        let on = gbs > 0.0;
        BwWindow { buf: VecDeque::new(), base: 0, n: n as u64, k: (gbs / freq * n as f64).floor() as u64, on, held: 0, bytes: 0 }
    }

    fn clear(&mut self, now: u64) {
        while self.base + self.n + 1 < now {
            self.buf.pop_front();
            self.base += 1;
        }
    }

    fn at(&self, c: u64) -> u64 {
        if c < self.base { return 0; }
        self.buf.get((c - self.base) as usize).copied().unwrap_or(0) as u64
    }

    fn put(&mut self, c: u64, bytes: u64) {
        let i = (c - self.base) as usize;
        if self.buf.len() <= i {
            self.buf.resize(i + 1, 0);
        }
        self.buf[i] += bytes as u32;
    }

    fn fits(&self, s: u64, bytes: u64) -> bool {
        let n = self.n;
        let lo = s.saturating_sub(n - 1);
        let mut sum: u64 = (lo..=s).map(|c| self.at(c)).sum();
        if sum + bytes > self.k {
            return false;
        }
        let mut e = s;
        while e + 1 < s + n {
            e += 1;
            sum += self.at(e);
            if e >= n && e - n >= lo {
                sum -= self.at(e - n);
            }
            if sum + bytes > self.k {
                return false;
            }
        }
        true
    }

    pub fn try_now(&mut self, now: u64, bytes: u64) -> bool {
        self.bytes += bytes;
        if !self.on {
            return true;
        }
        self.clear(now);
        if self.fits(now, bytes) {
            self.put(now, bytes);
            true
        } else {
            self.bytes -= bytes;
            self.held += 1;
            false
        }
    }
}

// ============================================================================================================================
// The router
// ============================================================================================================================

/// What a network message carries: a far request (toward the stack that holds the address) or a far reply (back to the core).
pub enum NetPayload { Req(LongDramRequest), Rep(LongDramOp) }
pub struct NetMsg { pub ready: u64, pub bytes: u64, pub dst: usize, pub p: NetPayload }
pub struct NetPort {
    pub win: BwWindow,
    pub q: Vec<VecDeque<NetMsg>>, // AI [310]: one per input: 2 * source stack + VC (this stack's own 2 * id = local injection)
    pub rr: usize,                // next input in the rotation
    pub sent: u64,
    pub stall: u64,               // cycles a ready message waited on the window
    pub cstall: u64,              // AI [310]: cycles ready messages waited only on ring credits (downstream slots full)
    pub maxq: usize,
}
impl NetPort {
    pub(super) fn new(gbs: f64, freq: f64, n: usize, inputs: usize) -> NetPort {
        NetPort { win: BwWindow::new(gbs, freq, n), q: (0..inputs).map(|_| VecDeque::new()).collect(), rr: 0, sent: 0, stall: 0, cstall: 0, maxq: 0 }
    }
    pub(super) fn push(&mut self, input: usize, m: NetMsg) {
        self.q[input].push_back(m);
        let l = self.queued();
        if l > self.maxq { self.maxq = l; }
    }
    pub fn queued(&self) -> usize { self.q.iter().map(|q| q.len()).sum() }
    /// Round-robin over the inputs whose head is ready, while the window has room; served messages are appended to `out` with the
    ///   input they came from. AI [310]: `gate(m, commit)` says whether m may go now (ring: a downstream slot is free; commit takes
    ///   it). A gated input is skipped, so other inputs can still use the link; a full window ends the cycle for the port.
    pub(super) fn serve(&mut self, now: u64, out: &mut Vec<(usize, NetMsg)>, gate: &mut dyn FnMut(&NetMsg, bool) -> bool) {
        let n = self.q.len();
        let mut gated = false;
        loop {
            let mut pick = None;
            for j in 0..n {
                let k = (self.rr + j) % n;
                if let Some(m) = self.q[k].front() {
                    if m.ready <= now {
                        if gate(m, false) { pick = Some(k); break; }
                        gated = true;
                    }
                }
            }
            let Some(k) = pick else { if gated { self.cstall += 1; } break };
            let b = self.q[k].front().unwrap().bytes;
            if !self.win.try_now(now, b) { self.stall += 1; break; }
            gate(self.q[k].front().unwrap(), true);
            self.sent += 1;
            out.push((k, self.q[k].pop_front().unwrap()));
            self.rr = (k + 1) % n;
        }
    }
}
pub struct Net {
    pub inj: Vec<NetPort>,      // [class]
    pub out: Vec<Vec<NetPort>>, // [class][neighbour stack]
    pub ej: Vec<NetPort>,       // [class]
    pub tx: Vec<(usize, NetMsg)>,                  // sent this cycle: (neighbour, message); main.rs puts them on the channels
    pub ejected: Vec<LongDramRequest>, // requests for this stack ejected this cycle; main.rs services them
    pub ring: bool,                        // AI [310]
    pub slots: Vec<i64>,                   // AI [310]: [class] slots per VC per ring link
    pub credits: Vec<Vec<[i64; 2]>>,       // AI [310]: [class][downstream stack][VC] free downstream slots
}
/// AI [310]: slots per VC per class on each ring link (DRAEM_RING_SLOTS, else the bandwidth-delay product).
pub fn ring_slots(cfg: &MemConfig, class: usize) -> i64 {
    if let Some(s) = std::env::var("DRAEM_RING_SLOTS").ok().and_then(|v| v.trim().parse::<i64>().ok()) {
        assert!(s >= 1, "DRAEM_RING_SLOTS must be at least 1");
        return s;
    }
    let f = if class == 0 { cfg.req_frac() } else { cfg.rep_frac() };
    let msgs_per_cycle = cfg.stack_link_gbs * f / cfg.freq_ghz / 8.0;
    ((msgs_per_cycle * (2 * cfg.cyc().far + 1) as f64).ceil() as i64).max(1)
}
/// AI [310]: credits on their way back to each stack: (cycle they arrive, downstream stack, class, VC). A stack pushes onto its
///   upstream neighbour's list when a slot frees and drains its own list at the start of its router cycle; credits pushed in cycle
///   t arrive at t + far_cycles >= t + 1, after the end-of-cycle barrier, and are only counted, so thread timing cannot change them.
static CREDIT_BOARD: OnceLock<Vec<Mutex<Vec<(u64, usize, u8, u8)>>>> = OnceLock::new();
pub fn credit_board() -> &'static Vec<Mutex<Vec<(u64, usize, u8, u8)>>> {
    CREDIT_BOARD.get_or_init(|| (0..MAX_STACKS).map(|_| Mutex::new(Vec::new())).collect())
}
fn pvc(p: &NetPayload) -> u8 { match p { NetPayload::Req(r) => r.hop_vc, NetPayload::Rep(o) => o.hop_vc } }
fn set_pvc(p: &mut NetPayload, v: u8) { match p { NetPayload::Req(r) => r.hop_vc = v, NetPayload::Rep(o) => o.hop_vc = v } }
impl Net {
    pub(super) fn new(cfg: &MemConfig) -> Net {
        let nps = NPS;
        let g = |f: f64| cfg.stack_link_gbs * f;
        let fr = [cfg.req_frac(), cfg.rep_frac()];
        let ring = topo().map_or(false, |t| t.ring); // AI [310]
        let slots: Vec<i64> = (0..2).map(|c| ring_slots(cfg, c)).collect();
        Net {
            inj: (0..2).map(|_| NetPort::new(0.0, cfg.freq_ghz, cfg.bw_window, 1)).collect(), // AI [360]: uncapped (only wires are)
            out: (0..2).map(|c| (0..nps).map(|_| NetPort::new(g(fr[c]), cfg.freq_ghz, cfg.bw_window, 2 * nps)).collect()).collect(),
            ej: (0..2).map(|_| NetPort::new(0.0, cfg.freq_ghz, cfg.bw_window, 2 * nps)).collect(), // AI [360]: uncapped
            tx: Vec::new(),
            ejected: Vec::new(),
            ring,
            credits: (0..2).map(|c| vec![[slots[c]; 2]; nps]).collect(),
            slots,
        }
    }
}

/// The router side of MemSystem: where far traffic enters, crosses and leaves this stack.
impl MemSystem {
    /// AI [308]: a far request issued by one of this stack's cores at `now`, for stack `dst`, enters the request injection port.
    pub fn inject_far(&mut self, now: u64, r: LongDramRequest, dst: usize) {
        let b = self.req_bytes(op_kind(r.op));
        self.net.inj[0].push(0, NetMsg { ready: now, bytes: b, dst, p: NetPayload::Req(r) });
    }

    /// AI [308]: a message sent by neighbour `from` reaches this stack's router at `arrive`, bound for stack `dst`.
    pub fn net_arrive(&mut self, from: usize, p: NetPayload, dst: usize, arrive: u64) {
        let (c, b) = match &p { NetPayload::Req(r) => (0, self.req_bytes(op_kind(r.op))), NetPayload::Rep(_) => (1, self.cfg.reply_bytes) };
        let input = 2 * from + pvc(&p) as usize; // AI [310]: the slot (VC) it occupies on the link from `from`
        let m = NetMsg { ready: arrive, bytes: b, dst, p };
        if dst == self.stack_id {
            self.net.ej[c].push(input, m);
        } else {
            let nh = next_hop(self.stack_id, dst);
            self.net.out[c][nh].push(input, m);
        }
    }

    /// AI [308]: one router cycle: injection, every output link, ejection, for each class. Sent messages go to net.tx, ejected
    ///   requests to net.ejected, ejected replies (for this stack's cores) to `out`.
    pub fn net_tick(&mut self, now: u64) { // AI [310]: [308] router cycle + ring credits / dateline VCs
        let me = self.stack_id;
        let far = self.far_cycles();
        let ring = self.net.ring;
        if ring { // credits that have come back from downstream ring stacks
            let mut b = credit_board()[me].lock().unwrap();
            let mut keep = Vec::new();
            for e in b.drain(..) {
                if e.0 <= now {
                    let c = e.2 as usize;
                    self.net.credits[c][e.1][e.3 as usize] += 1;
                    assert!(self.net.credits[c][e.1][e.3 as usize] <= self.net.slots[c], "AI [310]: more ring credits than slots");
                } else { keep.push(e); }
            }
            *b = keep;
        }
        // replies this stack's memory finished for other stacks' cores enter the reply injection port
        while let Some(Reverse((t, sq))) = self.rep_far.peek().copied() {
            if t > now { break; }
            self.rep_far.pop();
            let d = self.rep_store.remove(&sq).unwrap();
            let op = LongDramOp { register_index: d.reply.register_index, calculated_val: d.reply.value, core_id: d.reply.core_id, ready_cycle: 0, sent_cycle: 0, src_stack: me, hop_vc: 0 };
            self.net.inj[1].push(0, NetMsg { ready: now, bytes: self.cfg.reply_bytes, dst: d.reply.origin_stack, p: NetPayload::Rep(op) });
        }
        let mut moved: Vec<(usize, NetMsg)> = Vec::new();
        let mut freed: Vec<(usize, u8, u8)> = Vec::new(); // (upstream stack, class, VC) slots freed this cycle
        for c in 0..2 {
            self.net.inj[c].serve(now, &mut moved, &mut |_, _| true);
            for (_, mut m) in moved.drain(..) {
                m.ready = now;
                set_pvc(&mut m.p, 0);
                let nh = next_hop(me, m.dst);
                self.net.out[c][nh].push(2 * me, m);
            }
            for nb in 0..self.net.out[c].len() {
                let dl = ring && topo().map_or(false, |t| t.dateline.contains(&(me, nb)));
                let net = &mut self.net;
                let cr = &mut net.credits[c][nb];
                net.out[c][nb].serve(now, &mut moved, &mut |m, commit| {
                    if !ring { return true; }
                    let v = if dl { 1 } else { pvc(&m.p) as usize };
                    if cr[v] <= 0 { return false; }
                    if commit { cr[v] -= 1; }
                    true
                });
                for (k, mut m) in moved.drain(..) {
                    if ring && k / 2 != me { freed.push((k / 2, c as u8, (k % 2) as u8)); }
                    if dl { set_pvc(&mut m.p, 1); }
                    self.net.tx.push((nb, m));
                }
            }
            self.net.ej[c].serve(now, &mut moved, &mut |_, _| true);
            for (k, m) in moved.drain(..) {
                if ring && k / 2 != me { freed.push((k / 2, c as u8, (k % 2) as u8)); }
                match m.p {
                    NetPayload::Req(r) => self.net.ejected.push(r),
                    NetPayload::Rep(o) => self.out.push(Done { ready: now, reply: Reply { origin_stack: me, core_id: o.core_id, register_index: o.register_index, value: o.calculated_val } }),
                }
            }
        }
        for (u, c, v) in freed { credit_board()[u].lock().unwrap().push((now + far, me, c, v)); } // credit back to the upstream stack
    }

    /// AI [308]: router ports per class: GB/s, stall cycles, messages queued now / max. Output links listed are this stack's topology
    ///   links (every other stack for all-to-all).
    pub(super) fn net_summary(&self, cycle: u64) -> String {
        let gbs = |p: &NetPort| p.win.bytes as f64 / cycle.max(1) as f64 * self.cfg.freq_ghz;
        let one = |p: &NetPort| if self.net.ring { format!("{:.1} (stall {}, credit-stall {}, q {}/{})", gbs(p), p.stall, p.cstall, p.queued(), p.maxq) } else { format!("{:.1} (stall {}, q {}/{})", gbs(p), p.stall, p.queued(), p.maxq) };
        let me = self.stack_id;
        let nbs: Vec<usize> = match topo() {
            Some(t) => t.links.iter().filter(|(a, _)| *a == me).map(|&(_, b)| b).collect(),
            None => (0..NPS).filter(|&b| b != me).collect(),
        };
        let mut s = String::new();
        for (c, name) in [(0usize, "requests"), (1, "replies")] {
            s += &format!(" | net {}: inj {} ej {} out", name, one(&self.net.inj[c]), one(&self.net.ej[c]));
            if self.net.ring { s += &format!(" (ring slots {}/VC, credits", self.net.slots[c]); for &b in nbs.iter() { s += &format!(" >{} {}+{}", b, self.net.credits[c][b][0], self.net.credits[c][b][1]); } s += ")"; } // AI [310]
            for &b in nbs.iter() { s += &format!(" >{} {}", b, one(&self.net.out[c][b])); }
        }
        s
    }
}
