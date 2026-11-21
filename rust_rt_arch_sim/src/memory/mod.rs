//! Per-stack memory timing: the stack's memory-side cache and its DRAM, the links between the stack and its own cores, and the
//! stack's router in the stack-to-stack network. One MemSystem per stack (Stack::mem), ticked by that stack's thread in main.rs.
//!
//! Timing only. The data lives in Stack::dram_stack and is read or written outside this module, the moment a request reaches the
//! stack that holds the address: a local request when the core issues it (core.rs), a far request when it leaves the target stack's
//! router (main.rs service_far_dram_request). This module only decides WHEN a load's or atomic's result is handed back to the core,
//! and accounts for the traffic every request (stores included) generates.
//!
//! Files:
//!   mod.rs     MemSystem: the request lifecycle, the cache (sets x ways, tree-PLRU, write-back, write-allocate, MSHRs that merge
//!              requests to a line, a per-cycle port limit) and the DRAM behind it (channels x banks, FR-FCFS per channel, open or
//!              closed page, a k-bytes-per-n-cycles bandwidth cap)
//!   config.rs  MemConfig: DRAM profiles (DRAEM_MEM_PROFILE) and their environment overrides; Cyc: the same in core cycles
//!   topo.rs    the stack network's shape (DRAEM_STACK_TOPO) and routing tables
//!   net.rs     the router (one per stack, two classes: requests and replies) and BwWindow, the link bandwidth cap
//!   qcheck.rs  DRAEM_QUEUE_CHECK: a tripwire on the firmware's ray-queue headers (prints only)
//!   ../ckpt_mem.rs  checkpoint save / restore of a MemSystem
//!
//! A request's life. Addresses are full firmware addresses until they reach their stack; from there on, offsets in that stack.
//!   Local (the address is on the issuing core's own stack):
//!     core.rs -> submit_local -> local_q -> core_in link window -> inq -> (tick, up to `ports` per cycle) access():
//!       hit: reply ready after the hit latency;  pending miss to the same line: merged into its MSHR;
//!       new miss: MSHR + DRAM read queued on its channel / bank -> schedule_channel issues it (FR-FCFS, bus and bandwidth cap)
//!       -> issue() books the data burst; the fill lands (fills -> install(), evicting a dirty victim = a DRAM write)
//!     reply_at() -> rep_local -> core_out link window -> `out` -> main.rs advance_memory hands it to the core at Done::ready.
//!   Far (the address is on another stack):
//!     core.rs -> inject_far -> this stack's router (net_tick: injection port, output link toward the next hop) -> net.tx ->
//!     main.rs sends it to that neighbour -> its net_arrive (far_cycles later) -> ... hop by hop ... -> the target's ejection port
//!     -> net.ejected -> main.rs services the data and calls submit_far -> inq -> the same cache / DRAM path as above ->
//!     reply_at() -> rep_far -> net_tick puts it on the reply injection port -> hop by hop back -> the origin stack's ejection port
//!     -> `out` -> the core.
//!   Stores have no reply: they pay the links, the cache port, and (on a miss or eviction) DRAM traffic, and nothing waits on them.
//!
//! Per cycle, from main.rs advance_memory (after every core of the stack has ticked):
//!   net_tick (router: arrivals, injection, links, ejection) -> main.rs services the ejected far requests (submit_far) -> tick
//!   (core link in, fills, cache accepts, DRAM scheduling, replies out) -> main.rs takes `out` and sends net.tx to the neighbours.
//! Everything a stack thread touches here is its own, except the ring credit board (net.rs), whose entries are only read a cycle
//! after they are written (end-of-cycle barrier), so the simulation is deterministic.

use std::cmp::Reverse;
use std::collections::{BinaryHeap, VecDeque};

use hashbrown::HashMap;

use crate::core::Operation;

mod config;
mod net;
mod qcheck;
mod topo;
#[path = "../ckpt_mem.rs"]
mod ckpt_mem; // checkpoint save / restore of MemSystem (a child module, so it can read the private fields)

pub use config::{cfg, Cyc, MemConfig, PagePolicy};
pub use net::{BwWindow, Net, NetMsg, NetPayload, NetPort};
pub use qcheck::{QDbg, QINV_N, QNEG_N};
pub use topo::{describe_topo, next_hop, topo, Topo};

// ============================================================================================================================
// Requests and replies
// ============================================================================================================================

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum MemKind {
    Read,
    Write,
    Atomic,
}

fn op_kind(op: Operation) -> MemKind {
    use Operation::*;
    match op {
        StoreByteDram | StoreHalfDram | StoreWordDram => MemKind::Write,
        AtomicAddDram => MemKind::Atomic,
        _ => MemKind::Read,
    }
}

/// Where a load's or atomic's result goes.
#[derive(Clone, Copy, Debug)]
pub struct Reply {
    pub origin_stack: usize,
    pub core_id: u32,
    pub register_index: usize,
    pub value: u32, // the value, already read from DRAM when the request reached its stack
}

/// A request at the stack that holds its address.
#[derive(Clone, Copy, Debug)]
pub struct MemReq {
    pub arrival: u64, // cycle the request reaches this stack's cache
    pub addr: usize,  // byte offset within the stack
    pub kind: MemKind,
    pub reply: Option<Reply>, // None for stores
}

/// A finished request: the reply may be consumed at cycle `ready`.
#[derive(Clone, Copy, Debug)]
pub struct Done {
    pub ready: u64,
    pub reply: Reply,
}

// ============================================================================================================================
// Cache and DRAM state
// ============================================================================================================================

/// An outstanding missed line.
struct Mshr {
    fill_done: Option<u64>, // when the fill lands (known once its DRAM read is issued)
    dirty: bool,            // a write or atomic merged into the miss: the installed line is dirty
    accepted: u64,          // when the miss was accepted (miss latency statistic)
    waiting: Vec<(Reply, MemKind, u64)>, // (reply, kind, arrival) of requests waiting for the fill to be scheduled
}

/// A line read (fill) or write (writeback) queued for DRAM.
#[derive(Clone, Copy)]
struct DramTxn {
    line: u64,
    bank: usize,
    row: u64,
    write: bool,
    ready: u64, // earliest cycle it may be scheduled (after tag lookup + half the io trip)
    seq: u64,   // age, for FR-FCFS
}

/// One DRAM bank's timing state (times in fractional core cycles).
#[derive(Clone, Copy)]
struct Bank {
    open_row: Option<u64>,
    act_t: f64,      // last activate
    next_act: f64,   // earliest next activate
    next_pre: f64,   // earliest next precharge
    next_col: f64,   // earliest next column command
    busy_until: f64, // the bank takes no new command before this
}

struct Channel {
    bq: Vec<VecDeque<DramTxn>>, // AI [134]: per-bank queues (scales to thousands of outstanding misses)
    queued: usize,
    banks: Vec<Bank>,
    bus: Vec<(f64, f64)>, // booked data-bus intervals [start, end), sorted; later commands may fill earlier gaps
}

/// Cumulative counts for the MEMSTAT line (accesses / misses also go into STATEHASH).
#[derive(Default, Clone, Debug)]
pub struct MemStats {
    pub accesses: u64,
    pub reads: u64,
    pub writes: u64,
    pub atomics: u64,
    pub hits: u64,
    pub misses: u64,
    pub merges: u64,
    pub fills: u64,
    pub writebacks: u64,
    pub row_hits: u64,
    pub row_empty: u64,
    pub row_conflicts: u64,
    pub dram_bytes: u64,
    pub bw_delays: u64,     // channel-cycles a transfer was held back by the bandwidth cap
    pub mshr_stall_cycles: u64,
    pub port_stall_cycles: u64, // cycles with requests left in the input queue
    pub max_inq: usize,
    pub miss_lat_sum: u64,  // accept -> fill_done, over misses
    pub reply_lat_sum: u64, // arrival -> ready, over replies
    pub replies: u64,
}

const BW_RING: usize = 1 << 16; // cycles of DRAM bandwidth bookings kept (bw_ring), far more than any booking runs ahead

pub struct MemSystem {
    pub stack_id: usize,
    pub qdbg: Option<QDbg>, // DRAEM_QUEUE_CHECK=1: queue-header invariant tripwire (QNEG / QINV lines); None = off
    cfg: MemConfig,
    y: Cyc,
    seq: u64, // sequence numbers: request / reply heap keys and DRAM transaction age
    // cache
    inq: VecDeque<MemReq>, // requests at the cache, accepted in order up to `ports` per cycle (AI [361]: the arbiter fills it to `ports`)
    tags: Vec<u64>,        // [set * ways + way] = line + 1, 0 = invalid
    dirty: Vec<bool>,
    plru: Vec<u64>, // tree-PLRU bits per set
    mshr: HashMap<u64, Mshr>,
    fills: BinaryHeap<Reverse<(u64, u64)>>, // (fill_done, line): fills on their way into the cache
    // DRAM
    chans: Vec<Channel>,
    bw_ring: Vec<u32>, // bytes booked per cycle (mod BW_RING) under the DRAM bandwidth cap
    bw_cleared: u64,
    // AI [131] links between the stack and its own cores
    local_q: VecDeque<MemReq>,                  // local requests waiting for the core->cache link
    rep_local: BinaryHeap<Reverse<(u64, u64)>>, // (ready, seq) replies to this stack's cores, waiting for the cache->core link
    rep_far: BinaryHeap<Reverse<(u64, u64)>>,   // (ready, seq) replies to other stacks' cores, waiting for the router
    rep_store: HashMap<u64, Done>,              // seq -> the reply, for both heaps
    // AI [361] (Alex): the cache's request arbiter (arbitrate). Local requests (local_q, through the core->cache link) and far
    //   requests (far_q, one FIFO per origin stack) are granted into inq, which holds at most `ports` requests: home_share of the
    //   free slots to this stack's own cores, the rest split evenly between the origin stacks with requests waiting. Unused
    //   shares go round-robin to whoever still has requests. Fractions of a slot carry over to the next cycle (credit).
    far_q: Vec<VecDeque<(u64, MemReq)>>, // [origin stack] (far_seq, request): far requests waiting for the arbiter
    far_seq: u64,                        // arrival order of far requests; the far grants enter inq in this order
    credit: Vec<f64>,                    // [0] home, [1 + origin stack] far: slots owed (+) or overdrawn (-) carried to the next cycle, in [-1, 1]
    arb_rr: usize,                       // where the round for unused shares starts (0 home, 1 + origin stack far)
    arb_far: Vec<(u64, MemReq)>,         // scratch: this cycle's far grants (empty between cycles, not checkpointed)
    arb_home: Vec<MemReq>,               // scratch: this cycle's local grants
    pub core_in: BwWindow,
    pub core_out: BwWindow,
    pub net: Net,       // AI [308]: this stack's router (net.rs)
    pub out: Vec<Done>, // replies for this stack's cores, finished this cycle; main.rs hands them to the cores
    pub stats: MemStats,
}

/// Tree-PLRU: mark `way` as most recently used.
fn plru_touch(bits: &mut u64, ways: usize, way: usize) {
    // bit = 1: the victim is in the right half of this node
    let (mut node, mut lo, mut size) = (0usize, 0usize, ways);
    while size > 1 {
        let half = size / 2;
        if way < lo + half {
            *bits |= 1u64 << node; // used left -> victim right
            node = 2 * node + 1;
        } else {
            *bits &= !(1u64 << node); // used right -> victim left
            lo += half;
            node = 2 * node + 2;
        }
        size = half;
    }
}

/// Tree-PLRU: the way to evict.
fn plru_victim(bits: u64, ways: usize) -> usize {
    let (mut node, mut lo, mut size) = (0usize, 0usize, ways);
    while size > 1 {
        let half = size / 2;
        if (bits >> node) & 1 == 1 {
            lo += half;
            node = 2 * node + 2;
        } else {
            node = 2 * node + 1;
        }
        size = half;
    }
    lo
}

impl MemSystem {
    pub fn new(stack_id: usize) -> MemSystem {
        MemSystem::with_config(stack_id, cfg().clone())
    }

    pub fn with_config(stack_id: usize, cfg: MemConfig) -> MemSystem {
        cfg.validate();
        let y = cfg.cyc();
        let bank0 = Bank { open_row: None, act_t: -1e18, next_act: 0.0, next_pre: 0.0, next_col: 0.0, busy_until: 0.0 };
        MemSystem {
            stack_id,
            qdbg: if std::env::var("DRAEM_QUEUE_CHECK").map(|v| v.trim() == "1").unwrap_or(false) { Some(QDbg::default()) } else { None },
            y,
            seq: 0,
            inq: VecDeque::new(),
            tags: vec![0; cfg.sets * cfg.ways],
            dirty: vec![false; cfg.sets * cfg.ways],
            plru: vec![0; cfg.sets],
            mshr: HashMap::new(),
            fills: BinaryHeap::new(),
            chans: (0..cfg.channels).map(|_| Channel { bq: (0..cfg.banks).map(|_| VecDeque::new()).collect(), queued: 0, banks: vec![bank0; cfg.banks], bus: Vec::new() }).collect(),
            bw_ring: vec![0; BW_RING],
            bw_cleared: 0,
            local_q: VecDeque::new(),
            far_q: Vec::new(),
            far_seq: 0,
            credit: Vec::new(),
            arb_rr: 0,
            arb_far: Vec::new(),
            arb_home: Vec::new(),
            rep_local: BinaryHeap::new(),
            rep_far: BinaryHeap::new(),
            rep_store: HashMap::new(),
            core_in: BwWindow::new(cfg.core_link_gbs, cfg.freq_ghz, cfg.bw_window),
            core_out: BwWindow::new(cfg.core_link_gbs, cfg.freq_ghz, cfg.bw_window),
            net: Net::new(&cfg),
            out: Vec::new(),
            stats: MemStats::default(),
            cfg,
        }
    }

    /// One stack-to-stack hop, in cycles.
    pub fn far_cycles(&self) -> u64 {
        self.y.far
    }

    fn req_bytes(&self, k: MemKind) -> u64 {
        self.cfg.req_hdr_bytes + if k == MemKind::Read { 0 } else { 4 }
    }

    /// A request from one of this stack's own cores; it crosses the core->cache link.
    pub fn submit_local(&mut self, req: MemReq) {
        self.local_q.push_back(req);
    }

    /// A far request for this stack from `origin`'s cores, ejected from this stack's router this cycle (net_tick); it waits in
    ///   its origin's queue for the cache arbiter (AI [361]: was straight into inq).
    pub fn submit_far(&mut self, origin: usize, req: MemReq) {
        if origin >= self.far_q.len() {
            self.far_q.resize_with(origin + 1, VecDeque::new);
        }
        self.far_seq += 1;
        self.far_q[origin].push_back((self.far_seq, req));
    }

    /// AI [361]: far requests waiting for the arbiter.
    fn far_waiting(&self) -> usize {
        self.far_q.iter().map(|q| q.len()).sum()
    }

    /// AI [361]: move up to `n` local requests through the core->cache link window into `out`; returns how many moved.
    fn take_local(&mut self, now: u64, n: usize, out: &mut Vec<MemReq>) -> usize {
        let mut got = 0;
        while got < n {
            let k = match self.local_q.front() {
                Some(r) => r.kind,
                None => break,
            };
            if !self.core_in.try_now(now, self.req_bytes(k)) {
                break;
            }
            out.push(self.local_q.pop_front().unwrap());
            got += 1;
        }
        got
    }

    /// AI [361] (Alex): the cache's request arbiter. Fills inq up to `ports` requests from the local requests and the far ones.
    ///   1. Shares: home_share of the free slots to this stack's cores (if any local request is waiting), the rest split evenly
    ///      between the origin stacks with far requests waiting (all of it to one side when the other has nothing). Each
    ///      requester gets floor(its share + its credit) slots; the fraction left is its credit for the next cycle (dropped when
    ///      it runs out of requests or does not use its whole share).
    ///   2. Slots still free go one at a time, round-robin from arb_rr, to whoever still has requests (work conserving); each such
    ///      slot is taken off the requester's credit, so over many cycles everyone gets its share.
    ///   The far grants enter inq in their arrival order, then the local ones: with no contention this is exactly the old order
    ///   (far requests as ejected, then the local requests the core->cache link let through).
    fn arbitrate(&mut self, now: u64) {
        let room = self.cfg.ports.saturating_sub(self.inq.len());
        let nf = self.far_q.len();
        if self.credit.len() < 1 + nf {
            self.credit.resize(1 + nf, 0.0);
        }
        if room == 0 {
            return;
        }
        let home = !self.local_q.is_empty();
        let n_far = self.far_q.iter().filter(|q| !q.is_empty()).count();
        if !home && n_far == 0 {
            self.credit.iter_mut().for_each(|c| *c = 0.0);
            return;
        }
        let h = if n_far == 0 { 1.0 } else if !home { 0.0 } else { self.cfg.home_share };
        let fs = if n_far == 0 { 0.0 } else { (1.0 - h) / n_far as f64 };
        let mut far = std::mem::take(&mut self.arb_far);
        let mut mine = std::mem::take(&mut self.arb_home);
        let mut left = room;
        // 1. shares
        let mut home_open = home; // false once the local requests or the core->cache link window run out
        if home {
            let want = self.credit[0] + room as f64 * h;
            let q = (want.floor() as usize).min(left);
            let got = self.take_local(now, q, &mut mine);
            left -= got;
            if got < q {
                home_open = false;
                self.credit[0] = 0.0;
            } else {
                self.credit[0] = (want - q as f64).min(1.0);
            }
        } else {
            self.credit[0] = 0.0;
        }
        for i in 0..nf {
            if self.far_q[i].is_empty() {
                self.credit[1 + i] = 0.0;
                continue;
            }
            let want = self.credit[1 + i] + room as f64 * fs;
            let q = (want.floor() as usize).min(left);
            let got = q.min(self.far_q[i].len());
            far.extend(self.far_q[i].drain(..got));
            left -= got;
            self.credit[1 + i] = if got < q { 0.0 } else { (want - q as f64).min(1.0) };
        }
        // 2. unused shares, round-robin
        let n_src = 1 + nf;
        let mut s = self.arb_rr % n_src;
        let mut idle = 0; // requesters passed in a row with nothing to give
        while left > 0 && idle < n_src {
            let gave = if s == 0 {
                home_open && self.take_local(now, 1, &mut mine) == 1
            } else if let Some(x) = self.far_q[s - 1].pop_front() {
                far.push(x);
                true
            } else {
                false
            };
            if gave {
                left -= 1;
                idle = 0;
                self.credit[s] = (self.credit[s] - 1.0).max(-1.0); // an extra slot is paid back from its next share
            } else {
                idle += 1;
                if s == 0 {
                    home_open = false;
                }
            }
            s = (s + 1) % n_src;
        }
        self.arb_rr = s;
        far.sort_unstable_by_key(|x| x.0);
        self.inq.extend(far.drain(..).map(|x| x.1));
        self.inq.extend(mine.drain(..));
        self.arb_far = far;
        self.arb_home = mine;
    }

    /// A request's result is known: its reply is ready at `ready` (an atomic a little later) at this stack, and waits for its link
    ///   (rep_local: the cache->core link, rep_far: the router).
    fn reply_at(&mut self, r: Reply, kind: MemKind, ready: u64, arrival: u64) {
        let ready = if kind == MemKind::Atomic { ready + self.cfg.atomic_extra_cycles } else { ready };
        self.stats.replies += 1;
        self.stats.reply_lat_sum += ready.saturating_sub(arrival);
        self.seq += 1;
        if r.origin_stack == self.stack_id {
            self.rep_local.push(Reverse((ready, self.seq)));
        } else {
            self.rep_far.push(Reverse((ready, self.seq)));
        }
        self.rep_store.insert(self.seq, Done { ready, reply: r });
    }

    /// AI [151]: cache set of a line. Plain `line % sets` put every queue header (64 KB apart = 1024 lines) into 4 of the
    ///   4096 sets (period 256 KB), so ~950 polled headers per stack fought over 64 lines. Like [130]'s channel hash, the
    ///   set is rotated by a hash of the bits above the index: consecutive lines still go to consecutive sets, but
    ///   power-of-2 strides spread out. Tags hold the full line number, so lookups stay exact.
    fn set_of(&self, line: u64) -> usize {
        let s = self.cfg.sets as u64;
        if !self.cfg.set_hash {
            return (line % s) as usize;
        }
        let mut z = (line / s).wrapping_add(0x9E37_79B9_7F4A_7C15);
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^= z >> 31;
        ((line % s + z % s) % s) as usize
    }

    /// DRAM location of a line: (channel, bank, row).
    fn map(&self, line: u64) -> (usize, usize, u64) {
        // line-interleaved across channels, then a row's worth of lines, then banks, then rows.
        // AI [130]: channel and bank are offset by a hash of the higher bits (like the XOR hashing real controllers use), so
        //   power-of-2 strided structures (per-core / per-queue arrays 64 KB apart) do not all land on one channel and bank.
        //   Still a bijection: for a fixed row group the channel offset is a rotation, for a fixed row the bank offset is too.
        fn h(x: u64) -> u64 {
            let mut z = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^ (z >> 31)
        }
        let c = self.cfg.channels as u64;
        let nb = self.cfg.banks as u64;
        let lines_per_row = (self.cfg.row_bytes / self.cfg.line) as u64;
        let rr = line / c / lines_per_row; // row group: bank_raw + banks * row
        let ch = ((line % c + h(rr)) % c) as usize;
        let row = rr / nb;
        let bank = ((rr % nb + h(row ^ 0x5555)) % nb) as usize;
        (ch, bank, row)
    }

    fn enqueue_dram(&mut self, line: u64, write: bool, ready: u64) {
        let (ch, bank, row) = self.map(line);
        self.seq += 1;
        let sq = self.seq;
        self.chans[ch].bq[bank].push_back(DramTxn { line, bank, row, write, ready, seq: sq });
        self.chans[ch].queued += 1;
    }

    /// One cycle of the cache and DRAM (the router runs before it, in net_tick).
    pub fn tick(&mut self, now: u64) {
        // keep the bandwidth ring clean behind the window
        let n = self.cfg.bw_window as u64;
        while self.bw_cleared + n + 1 < now {
            self.bw_ring[(self.bw_cleared as usize) % BW_RING] = 0;
            self.bw_cleared += 1;
        }
        // 1. AI [361]: the arbiter grants local requests (over the core->cache link) and far requests (submit_far) into inq
        //   (far replies leave the router's ejection port straight to `out`: net_tick)
        self.arbitrate(now);
        // 2. fills that have landed
        while let Some(Reverse((t, line))) = self.fills.peek().copied() {
            if t > now {
                break;
            }
            self.fills.pop();
            self.install(line, now);
        }
        // 3. accept up to `ports` requests, in order
        let mut accepted = 0;
        while accepted < self.cfg.ports {
            let req = match self.inq.front() {
                Some(r) => *r,
                None => break,
            };
            if !self.access(req, now) {
                self.stats.mshr_stall_cycles += 1;
                break;
            }
            self.inq.pop_front();
            accepted += 1;
        }
        let far_wait = self.far_waiting(); // AI [361]: far requests held at the arbiter count as waiting at the cache
        if !self.inq.is_empty() || far_wait > 0 {
            self.stats.port_stall_cycles += 1;
            self.stats.max_inq = self.stats.max_inq.max(self.inq.len() + far_wait);
        }
        // 4. DRAM: one command per channel per cycle, FR-FCFS among ready banks
        for ch in 0..self.chans.len() {
            self.schedule_channel(ch, now);
        }
        // 5. finished replies to this stack's cores leave over the cache->core link
        while let Some(Reverse((t, sq))) = self.rep_local.peek().copied() {
            if t > now || !self.core_out.try_now(now, self.cfg.reply_bytes) {
                break;
            }
            self.rep_local.pop();
            let mut d = self.rep_store.remove(&sq).unwrap();
            d.ready = now;
            self.out.push(d);
        }
        // (replies for other stacks' cores wait in rep_far until net_tick puts them on the reply injection port)
    }

    /// The cache takes request `req`: hit, merge into a pending miss, or a new miss (MSHR + DRAM read). Returns false if it cannot be
    ///   accepted this cycle (MSHRs full); the request then stays at the head of inq.
    fn access(&mut self, req: MemReq, now: u64) -> bool {
        let line = (req.addr / self.cfg.line) as u64;
        let set = self.set_of(line);
        let base = set * self.cfg.ways;
        let writes = req.kind != MemKind::Read;
        // hit?
        for w in 0..self.cfg.ways {
            if self.tags[base + w] == line + 1 {
                self.count(req.kind);
                self.stats.hits += 1;
                plru_touch(&mut self.plru[set], self.cfg.ways, w);
                if writes {
                    self.dirty[base + w] = true;
                }
                if let Some(r) = req.reply {
                    self.reply_at(r, req.kind, now + self.y.hit, req.arrival);
                }
                return true;
            }
        }
        // pending miss to the same line?
        if let Some(m) = self.mshr.get_mut(&line) {
            m.dirty |= writes;
            let fd = m.fill_done;
            if let Some(r) = req.reply {
                match fd {
                    Some(t) => {
                        let ready = t.max(now + self.y.hit);
                        self.reply_at(r, req.kind, ready, req.arrival);
                    }
                    None => self.mshr.get_mut(&line).unwrap().waiting.push((r, req.kind, req.arrival)),
                }
            }
            self.count(req.kind);
            self.stats.merges += 1;
            return true;
        }
        // new miss
        if self.mshr.len() >= self.cfg.mshrs {
            return false;
        }
        self.count(req.kind);
        self.stats.misses += 1;
        let mut m = Mshr { fill_done: None, dirty: writes, accepted: now, waiting: Vec::new() };
        if let Some(r) = req.reply {
            m.waiting.push((r, req.kind, req.arrival));
        }
        self.mshr.insert(line, m);
        let ready = now + self.y.hit + self.y.io_half.ceil() as u64;
        self.enqueue_dram(line, false, ready);
        true
    }

    fn count(&mut self, k: MemKind) {
        self.stats.accesses += 1;
        match k {
            MemKind::Read => self.stats.reads += 1,
            MemKind::Write => self.stats.writes += 1,
            MemKind::Atomic => self.stats.atomics += 1,
        }
    }

    /// A fill lands: the line goes into its set (an invalid way, else the PLRU victim; a dirty victim is written back).
    fn install(&mut self, line: u64, now: u64) {
        let m = self.mshr.remove(&line).expect("fill without MSHR");
        debug_assert!(m.waiting.is_empty());
        let set = self.set_of(line);
        let base = set * self.cfg.ways;
        let way = (0..self.cfg.ways).find(|w| self.tags[base + w] == 0).unwrap_or_else(|| plru_victim(self.plru[set], self.cfg.ways));
        let old = self.tags[base + way];
        if old != 0 && self.dirty[base + way] {
            self.stats.writebacks += 1;
            let ready = now + self.y.io_half.ceil() as u64;
            self.enqueue_dram(old - 1, true, ready);
        }
        self.tags[base + way] = line + 1;
        self.dirty[base + way] = m.dirty;
        plru_touch(&mut self.plru[set], self.cfg.ways, way);
    }

    /// Earliest cycle >= `start` at which `bytes` can start without any n-cycle window exceeding k bytes.
    fn bw_find(&self, start: f64, bytes: u32, now: u64) -> u64 {
        let n = self.cfg.bw_window as u64;
        let k = self.y.bw_bytes;
        let mut s = start.floor().max(now as f64) as u64;
        loop {
            assert!(s + n < now + (BW_RING as u64) - n - 2, "bandwidth ring horizon exceeded (stack {}, now {}, s {})", self.stack_id, now, s);
            // windows ending at e = s .. s+n-1; window e covers [e-n+1, e]
            let lo = s.saturating_sub(n - 1);
            let mut sum: u64 = (lo..=s).map(|c| self.bw_ring[(c as usize) % BW_RING] as u64).sum();
            let mut ok = sum + bytes as u64 <= k;
            let mut e = s;
            while ok && e + 1 < s + n {
                e += 1;
                sum += self.bw_ring[(e as usize) % BW_RING] as u64;
                if e >= n {
                    let drop = e - n;
                    if drop >= lo {
                        sum -= self.bw_ring[(drop as usize) % BW_RING] as u64;
                    }
                }
                ok = sum + bytes as u64 <= k;
            }
            if ok {
                return s;
            }
            s += 1;
        }
    }

    /// Timing of issuing txn `x` on its bank at cycle t: (col, activation time if any, row case 0 hit / 1 empty / 2 conflict, data want).
    fn plan(&self, ch: usize, x: &DramTxn, t: f64) -> (f64, Option<f64>, u8, f64) {
        let y = &self.y;
        let b = &self.chans[ch].banks[x.bank];
        let rcd = if x.write { y.rcd_wr } else { y.rcd_rd };
        let (col, act, case) = match b.open_row {
            Some(r) if r == x.row => (t.max(b.next_col), None, 0u8),
            Some(_) => {
                let pre = t.max(b.next_pre);
                let act = (pre + y.rp).max(b.next_act);
                (act + rcd, Some(act), 2u8)
            }
            None => {
                let act = t.max(b.next_act);
                (act + rcd, Some(act), 1u8)
            }
        };
        let lat = if x.write { y.cwl } else { y.cl };
        (col, act, case, self.bus_slot(ch, col + lat))
    }

    /// Earliest start >= `from` where one burst fits between booked bus intervals.
    fn bus_slot(&self, ch: usize, from: f64) -> f64 {
        let mut c = from;
        for &(s, e) in self.chans[ch].bus.iter() {
            if c + self.y.burst <= s + 1e-9 {
                break;
            }
            if e > c {
                c = e;
            }
        }
        c
    }

    /// One DRAM command on channel `ch` this cycle, if any transaction can go.
    fn schedule_channel(&mut self, ch: usize, now: u64) {
        let t = now as f64;
        self.chans[ch].bus.retain(|iv| iv.1 > t);
        let open = self.cfg.page == PagePolicy::Open;
        let lat_min = self.y.cl.min(self.y.cwl);
        // FR-FCFS: ready txns on idle banks, row hits first, then by age. One command per channel per cycle.
        // A txn is held back if its data would wait more than one burst for the bus (the controller does not
        // issue a command whose data cannot go out), or if the bandwidth cap would push it more than a cycle.
        // candidates: per idle bank, its oldest row hit among the first 16 queued, else its oldest ready txn
        let mut order: Vec<(u64, usize, usize)> = Vec::new(); // (age seq, bank, index in the bank queue)
        {
            let c = &self.chans[ch];
            if c.queued == 0 {
                return;
            }
            let mut rest: Vec<(u64, usize, usize)> = Vec::new();
            for (bk, q) in c.bq.iter().enumerate() {
                if q.is_empty() || c.banks[bk].busy_until > t {
                    continue;
                }
                let mut any = None;
                let mut hit = None;
                for (i, x) in q.iter().take(16).enumerate() {
                    if x.ready > now {
                        continue;
                    }
                    if any.is_none() {
                        any = Some((x.seq, bk, i));
                    }
                    if open && c.banks[bk].open_row == Some(x.row) {
                        hit = Some((x.seq, bk, i));
                        break;
                    }
                }
                if let Some(h) = hit {
                    order.push(h);
                } else if let Some(a) = any {
                    rest.push(a);
                }
            }
            order.sort_unstable();
            rest.sort_unstable();
            order.extend(rest);
        }
        let mut held_by_bw = false;
        for (_, bk, i) in order {
            let x = self.chans[ch].bq[bk][i];
            let (col, act, case, want) = self.plan(ch, &x, t);
            let natural = col + if x.write { self.y.cwl } else { self.y.cl };
            if want > natural + self.y.burst && want > t + lat_min + self.y.burst {
                continue; // bus booked too far ahead for this one
            }
            let s_ok = self.bw_find(want, self.cfg.line as u32, now);
            if s_ok > want.floor() as u64 {
                held_by_bw = true;
                continue;
            }
            self.issue(ch, (bk, i), x, col, act, case, want, s_ok);
            return;
        }
        if held_by_bw {
            self.stats.bw_delays += 1;
        }
    }

    #[allow(clippy::too_many_arguments)]
    /// Issue DRAM transaction x (queue position i) now: update the bank, book the data burst and the bandwidth, and for a read
    ///   schedule the fill and the replies of every request waiting on its MSHR.
    fn issue(&mut self, ch: usize, i: (usize, usize), x: DramTxn, col: f64, act: Option<f64>, case: u8, want: f64, s_ok: u64) {
        let y = self.y.clone();
        let open = self.cfg.page == PagePolicy::Open;
        self.chans[ch].bq[i.0].remove(i.1);
        self.chans[ch].queued -= 1;
        match case {
            0 => self.stats.row_hits += 1,
            1 => self.stats.row_empty += 1,
            _ => self.stats.row_conflicts += 1,
        }
        self.bw_ring[(s_ok as usize) % BW_RING] += self.cfg.line as u32;
        let data_start = want.max(s_ok as f64);
        let data_end = data_start + y.burst;
        let bus = &mut self.chans[ch].bus;
        let pos = bus.iter().position(|iv| iv.0 > data_start).unwrap_or(bus.len());
        bus.insert(pos, (data_start, data_end));
        self.stats.dram_bytes += self.cfg.line as u64;
        let mut b = self.chans[ch].banks[x.bank];
        if let Some(a) = act {
            b.act_t = a;
        }
        b.next_col = col + y.burst;
        b.busy_until = col;
        let pre_ok = (b.act_t + y.ras).max(if x.write { data_end + y.wr } else { col + y.burst });
        if open {
            b.open_row = Some(x.row);
            b.next_pre = pre_ok;
        } else {
            b.open_row = None;
            b.next_act = pre_ok + y.rp;
        }
        self.chans[ch].banks[x.bank] = b;
        if x.write {
            return;
        }
        // fill: data reaches the cache after the return half of the io trip
        let fill_done = (data_end + y.io_half).ceil() as u64;
        self.stats.fills += 1;
        self.fills.push(Reverse((fill_done, x.line)));
        let m = self.mshr.get_mut(&x.line).expect("fill txn without MSHR");
        m.fill_done = Some(fill_done);
        let waiting = std::mem::take(&mut m.waiting);
        let accepted = m.accepted;
        for (r, k, arr) in waiting {
            self.reply_at(r, k, fill_done, arr);
        }
        self.stats.miss_lat_sum += fill_done - accepted;
    }

    /// The MEMSTAT line (DRAEM_MONITOR): cache, DRAM, link and router statistics so far.
    pub fn summary(&self, cycle: u64) -> String {
        let s = &self.stats;
        let hr = if s.accesses > 0 { 100.0 * s.hits as f64 / s.accesses as f64 } else { 0.0 };
        let rows = (s.row_hits + s.row_empty + s.row_conflicts).max(1) as f64;
        format!(
            "MEMSTAT stack {} cycle {} acc {} (rd {} wr {} at {}) hit {:.1}% miss {} merge {} wb {} | row hit {:.1}% empty {:.1}% conflict {:.1}% | \
             dram {} MB = {:.1} GB/s | avg miss {:.0} cyc avg reply {:.1} cyc | bw-held {} ch-cyc mshr-stall {} port-stall {} max inq {} | mshr now {} inq now {} | \
             links GB/s (held): core-in {:.1} ({}) core-out {:.1} ({}) | waiting: core-in {} replies-out {} far-in {}",
            self.stack_id, cycle, s.accesses, s.reads, s.writes, s.atomics, hr, s.misses, s.merges, s.writebacks,
            100.0 * s.row_hits as f64 / rows, 100.0 * s.row_empty as f64 / rows, 100.0 * s.row_conflicts as f64 / rows,
            s.dram_bytes >> 20, if cycle > 0 { s.dram_bytes as f64 / cycle as f64 * self.cfg.freq_ghz } else { 0.0 },
            if s.fills > 0 { s.miss_lat_sum as f64 / s.fills as f64 } else { 0.0 },
            if s.replies > 0 { s.reply_lat_sum as f64 / s.replies as f64 } else { 0.0 },
            s.bw_delays, s.mshr_stall_cycles, s.port_stall_cycles, s.max_inq, self.mshr.len(), self.inq.len(),
            self.core_in.bytes as f64 / cycle.max(1) as f64 * self.cfg.freq_ghz, self.core_in.held,
            self.core_out.bytes as f64 / cycle.max(1) as f64 * self.cfg.freq_ghz, self.core_out.held,
            self.local_q.len(), self.rep_local.len() + self.rep_far.len(), self.far_waiting()
        ) + &self.net_summary(cycle)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::{LongDramOp, LongDramRequest};

    fn rd(addr: usize, t: u64, reg: usize) -> MemReq {
        MemReq { arrival: t, addr, kind: MemKind::Read, reply: Some(Reply { origin_stack: 0, core_id: 0, register_index: reg, value: 0 }) }
    }

    fn run(m: &mut MemSystem, from: u64, to: u64) -> Vec<Done> {
        let mut v = Vec::new();
        for t in from..to {
            m.tick(t);
            v.extend(m.out.drain(..));
        }
        v
    }

    #[test]
    fn miss_then_hit_latency() {
        let c = MemConfig::base("hbm3");
        let y = c.cyc();
        let mut m = MemSystem::with_config(0, c.clone());
        m.submit_local(rd(0, 0, 1));
        let d = run(&mut m, 0, 400);
        assert_eq!(d.len(), 1);
        // tag lookup + half io, ACT, tRCD, tCL, burst, half io
        let issue = (y.hit + y.io_half.ceil() as u64) as f64;
        let exp = (issue + y.rcd_rd + y.cl + y.burst + y.io_half).ceil() as u64;
        assert_eq!(d[0].ready, exp, "miss latency");
        m.submit_local(rd(4, 400, 2));
        let d = run(&mut m, 400, 500);
        assert_eq!(d[0].ready, 400 + y.hit, "hit latency");
        println!("miss {} cyc, hit {} cyc", exp, y.hit);
    }

    #[test]
    fn merge_and_atomic() {
        let c = MemConfig::base("hbm3");
        let mut m = MemSystem::with_config(0, c.clone());
        m.submit_local(rd(64, 0, 1));
        m.submit_local(MemReq { arrival: 0, addr: 68, kind: MemKind::Atomic, reply: Some(Reply { origin_stack: 0, core_id: 0, register_index: 2, value: 0 }) });
        let d = run(&mut m, 0, 400);
        assert_eq!(d.len(), 2);
        assert_eq!(d[1].ready, d[0].ready + c.atomic_extra_cycles);
        assert_eq!(m.stats.misses, 1);
        assert_eq!(m.stats.merges, 1);
    }

    #[test]
    fn eviction_writeback() {
        let mut c = MemConfig::base("hbm3");
        c.sets = 1;
        c.ways = 2;
        let mut m = MemSystem::with_config(0, c);
        // dirty line 0, then two more lines in the same (only) set -> line 0 is evicted dirty
        m.submit_local(MemReq { arrival: 0, addr: 0, kind: MemKind::Write, reply: None });
        run(&mut m, 0, 300);
        m.submit_local(rd(64, 300, 1));
        run(&mut m, 300, 600);
        m.submit_local(rd(128, 600, 2));
        run(&mut m, 600, 900);
        assert_eq!(m.stats.writebacks, 1);
        assert_eq!(m.stats.misses, 3);
    }

    #[test]
    fn row_buffer_policy() {
        for (page, want_hits) in [(PagePolicy::Open, true), (PagePolicy::Closed, false)] {
            let mut c = MemConfig::base("ddr5");
            c.page = page;
            let mut m = MemSystem::with_config(0, c.clone());
            // lines 0, 2, 4, ... all map to channel 0, same row
            for i in 0..8 {
                m.submit_local(rd(i * 2 * 64, 0, i));
            }
            run(&mut m, 0, 2000);
            assert_eq!(m.stats.row_hits > 0, want_hits, "{:?}", page);
        }
    }

    #[test]
    fn bandwidth_cap_holds() {
        let mut c = MemConfig::base("hbm3");
        c.bw_gbs = 100.0; // well below the 819 GB/s channel sum so the cap binds
        c.bw_window = 50;
        c.mshrs = 4096;
        c.ports = 64;
        let y = c.cyc();
        let mut m = MemSystem::with_config(0, c.clone());
        let mut reg = 0;
        let n = c.bw_window;
        let (mut worst, mut total) = (0u64, 0u64);
        for t in 0..3000u64 {
            for k in 0..4 {
                m.submit_local(rd(((t * 4 + k) as usize) * 64 * 97, t, reg));
                reg += 1;
            }
            m.tick(t);
            m.out.clear();
            // nothing can be placed before `now` any more, so the window ending at t is final
            if t as usize >= n {
                let s: u64 = (t as usize + 1 - n..=t as usize).map(|x| m.bw_ring[x % BW_RING] as u64).sum();
                worst = worst.max(s);
                total += m.bw_ring[t as usize % BW_RING] as u64;
            }
        }
        assert!(worst <= y.bw_bytes, "window carried {} > cap {}", worst, y.bw_bytes);
        assert!(m.stats.bw_delays > 0);
        println!("cap {} B / {} cyc, worst window {}, avg {:.1} B/cyc (cap {:.1})", y.bw_bytes, n, worst, total as f64 / (3000 - n) as f64, y.bw_bytes as f64 / n as f64);
        assert!(total as f64 / (3000 - n) as f64 > 0.9 * y.bw_bytes as f64 / n as f64, "cap should be nearly saturated");
    }

    #[test]
    fn plru_tree() {
        let mut b = 0u64;
        for w in 0..8 {
            plru_touch(&mut b, 8, w);
            assert_ne!(plru_victim(b, 8), w);
        }
        // after touching 0..7 in order, the victim is 0 (least recently used)
        assert_eq!(plru_victim(b, 8), 0);
        plru_touch(&mut b, 8, 0);
        assert_ne!(plru_victim(b, 8), 0);
    }

    #[test]
    fn streaming_throughput() {
        for prof in ["hbm3", "gddr6", "gddr6x", "ddr5", "lpddr5x"] { // AI [296]: + lpddr5x
            for seq in [true, false] {
                let mut c = MemConfig::base(prof);
                c.mshrs = 4096;
                c.ports = 64;
                let y = c.cyc();
                let mut m = MemSystem::with_config(0, c.clone());
                let mut reg = 0usize;
                let mut x: u64 = 12345;
                for t in 0..20000u64 {
                    for _ in 0..16 {
                        let a = if seq { reg * 64 } else { x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407); ((x >> 20) as usize % (1 << 30)) & !63 };
                        m.submit_local(rd(a, t, reg));
                        reg += 1;
                    }
                    m.tick(t);
                    m.out.clear();
                }
                let peak = c.eff_bw() / c.freq_ghz;
                let got = m.stats.dram_bytes as f64 / 20000.0;
                println!("{} {}: bwheld {} {:.1} B/cyc of {:.1} peak ({:.0}%), row hit {:.0}%", prof, m.stats.bw_delays, if seq { "seq" } else { "rand" }, got, peak, 100.0 * got / peak,
                    100.0 * m.stats.row_hits as f64 / (m.stats.row_hits + m.stats.row_empty + m.stats.row_conflicts) as f64);
                let _ = y;
                if seq { assert!(got > 0.8 * peak, "sequential stream should reach most of peak"); }
            }
        }
    }

    #[test]
    fn strided_64k_sets_spread() {
        // AI [151]: 1024 queue headers 64 KB apart must not share a handful of cache sets
        let c = MemConfig::base("hbm3");
        let m = MemSystem::with_config(0, c.clone());
        let sets: std::collections::HashSet<usize> = (0..1024u64).map(|k| m.set_of(k * 65536 / 64)).collect();
        assert!(sets.len() >= 600, "64 KB stride uses only {} cache sets", sets.len());
        let mut c2 = c.clone();
        c2.set_hash = false;
        let m2 = MemSystem::with_config(0, c2);
        let sets2: std::collections::HashSet<usize> = (0..1024u64).map(|k| m2.set_of(k * 65536 / 64)).collect();
        assert!(sets2.len() == 4, "unhashed index should alias to 4 sets, got {}", sets2.len());
    }

    #[test]
    fn strided_64k_spreads() {
        // AI [130]: per-core structures 64 KB apart used to all map to channel 0
        let c = MemConfig::base("hbm3");
        let mut m = MemSystem::with_config(0, c.clone());
        let mut chans = std::collections::HashSet::new();
        for k in 0..1024u64 {
            chans.insert(m.map(k * 65536 / 64).0);
        }
        assert!(chans.len() >= 28, "64 KB stride hits only {} of 32 channels", chans.len());
        let mut reg = 0usize;
        for t in 0..5000u64 {
            for _ in 0..4 {
                m.submit_local(rd((reg % 8192) * 65536 + (reg / 8192) * 64, t, reg));
                reg += 1;
            }
            m.tick(t);
            m.out.clear();
        }
        println!("64KB stride: {} channels, {:.1} B/cyc", chans.len(), m.stats.dram_bytes as f64 / 5000.0);
        assert!(m.stats.dram_bytes as f64 / 5000.0 > 80.0); // ~256 MSHRs / ~150-cycle misses (Little), not one channel
    }

    #[test]
    fn link_windows_cap() {
        // AI [131]: try_now never exceeds k bytes per n cycles and nearly saturates under overload
        let mut w = BwWindow::new(64.0, 2.0, 50); // 32 B/cycle, k = 1600
        let mut placed = vec![0u64; 20000];
        let mut q = 0u64;
        for t in 0..9001u64 {
            q += 8;
            while q > 0 && w.try_now(t, 12) { q -= 1; placed[t as usize] += 12; }
        }
        let worst = (50..9000).map(|e| placed[e + 1 - 50..=e].iter().sum::<u64>()).max().unwrap();
        let avg = placed[100..9000].iter().sum::<u64>() as f64 / 8900.0;
        println!("worst window {} (k 1600) avg {:.1} B/cyc (cap 32)", worst, avg);
        assert!(worst <= 1600 && avg > 28.0);
    }

    #[test]
    fn far_round_trip() { // AI [308]: a far read through both routers
        let c = MemConfig::base("hbm3");
        let y = c.cyc();
        let mut a = MemSystem::with_config(0, c.clone());
        let mut b = MemSystem::with_config(1, c.clone());
        let r = LongDramRequest { register_index: 3, address: 0, op: Operation::ReadWordDram, value_to_write: 0, core_id: 0, origin_stack: 0, issue_cycle: 0, dbg_pc: 0, hop_from: 0, hop_vc: 0 };
        a.inject_far(0, r, 1);
        let mut got = None;
        for t in 0..1000u64 {
            a.net_tick(t);
            for (nb, m) in a.net.tx.drain(..) { assert_eq!(nb, 1); b.net_arrive(0, m.p, m.dst, t + y.far); }
            b.net_tick(t);
            for r in std::mem::take(&mut b.net.ejected) {
                b.submit_far(0, MemReq { arrival: t, addr: 0, kind: MemKind::Read, reply: Some(Reply { origin_stack: r.origin_stack, core_id: r.core_id, register_index: r.register_index, value: 7 }) });
            }
            b.tick(t);
            assert!(b.out.is_empty());
            for (nb, m) in b.net.tx.drain(..) { assert_eq!(nb, 0); a.net_arrive(1, m.p, m.dst, t + y.far); }
            a.tick(t);
            for d in a.out.drain(..) { got = Some(d); }
            if got.is_some() { break; }
        }
        let d = got.expect("no reply");
        assert_eq!(d.reply.value, 7);
        println!("far miss round trip {} cycles", d.ready);
        assert!(d.ready >= 109 + 2 * y.far && d.ready <= 110 + 2 * y.far);
    }

    #[test]
    fn arbiter_shares() { // AI [361]: home_share of the free slots to the home cores, the rest split between the far origins
        let mut c = MemConfig::base("hbm3");
        c.ports = 8;
        c.home_share = 0.5;
        let mut m = MemSystem::with_config(0, c);
        let req = |o: usize, a: usize| MemReq { arrival: 0, addr: a * 64, kind: MemKind::Read, reply: Some(Reply { origin_stack: o, core_id: 0, register_index: 0, value: 0 }) };
        for i in 0..100 {
            m.submit_local(req(0, i));
            m.submit_far(1, req(1, i));
            m.submit_far(2, req(2, i));
        }
        let count = |m: &MemSystem| { let mut n = [0usize; 3]; for r in m.inq.iter() { n[r.reply.unwrap().origin_stack] += 1; } n };
        m.arbitrate(0);
        assert_eq!(count(&m), [4, 2, 2]);
        assert_eq!(m.inq.front().unwrap().reply.unwrap().origin_stack, 1); // far grants first, in arrival order
        // a full inq gets nothing more
        m.arbitrate(1);
        assert_eq!(m.inq.len(), 8);
        // no local requests: the far origins share everything (work conserving)
        m.inq.clear();
        m.local_q.clear();
        m.arbitrate(2);
        assert_eq!(count(&m), [0, 4, 4]);
        // one requester left: it gets every slot
        m.inq.clear();
        m.far_q[2].clear();
        m.arbitrate(3);
        assert_eq!(count(&m), [0, 8, 0]);
        // fractional shares carry over: 3 far origins with 4 slots each get 4/3 per cycle, 4 every 3 cycles
        let mut c = MemConfig::base("hbm3");
        c.ports = 8;
        c.home_share = 0.5;
        let mut m = MemSystem::with_config(0, c);
        for i in 0..300 {
            m.submit_local(req(0, i));
            for o in 1..4 { m.submit_far(o, req(o, i)); }
        }
        let mut n = [0usize; 4];
        for t in 0..30 {
            m.arbitrate(t);
            for r in m.inq.drain(..) { n[r.reply.unwrap().origin_stack] += 1; }
        }
        assert_eq!(n, [120, 40, 40, 40]);
    }

    #[test]
    fn router_round_robin_fair() { // AI [308]: a -> b -> c: b's own traffic gets half of b -> c however much a offers
        let mut p = NetPort::new(16.0, 2.0, 50, 3); // 8 B/cycle
        let mk = |t: u64| NetMsg { ready: t, bytes: 8, dst: 2, p: NetPayload::Rep(LongDramOp { register_index: 0, calculated_val: 0, core_id: 0, ready_cycle: 0, sent_cycle: 0, src_stack: 0, hop_vc: 0 }) };
        let (mut from_a, mut from_b) = (0u64, 0u64);
        let mut out = Vec::new();
        for t in 0..10000u64 {
            for _ in 0..50 { p.push(0, mk(t)); } // a floods
            p.push(1, mk(t));                    // b offers one per cycle
            let before = (p.q[0].len(), p.q[1].len());
            p.serve(t, &mut out, &mut |_, _| true); // AI [310]
            from_a += (before.0 - p.q[0].len()) as u64;
            from_b += (before.1 - p.q[1].len()) as u64;
            out.clear();
        }
        println!("a {} b {}", from_a, from_b);
        assert!(from_b * 100 >= (from_a + from_b) * 45); // ~50%
    }

}
