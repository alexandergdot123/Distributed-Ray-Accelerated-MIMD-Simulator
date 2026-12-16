use half::f16;
use std::cell::UnsafeCell;
use std::collections::HashMap;
use std::marker::PhantomData;
use std::mem::MaybeUninit;
use std::ptr::{self, NonNull};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, OnceLock};

use crate::memory::{MemKind, MemReq, MemSystem, Reply};
use crate::{CORES_IN_X_STACK, CORES_IN_Y_STACK, CoreLog};

// Checkpoint save / restore of Core. The file sits next to core.rs (src/ckpt_core.rs), not in src/core/, hence the explicit path.
#[path = "ckpt_core.rs"]
pub mod ckpt_core;

// ============================================================================================================================
// Core model parameters
// ============================================================================================================================

pub const CTX_CNT: usize = 16; // hardware contexts per core
pub const REGS_PER_CONTEXT: usize = 16;
pub const FP_PIPE_STAGES: usize = 4; // cycles from an FP instruction's issue to its result
pub const DIV_LATENCY: usize = 32; // cycles for a sequential integer divider
pub const SRAM_SIZE: usize = 56 * 1024; // Per-core SRAM. The interrupt vectors are the top 256 bytes (SRAM_SIZE - 256). Largest images: branch ~53.7 KB, leaf ~49.9 KB.
pub const SRAM_COLLISIONS: bool = true; // AI Y75: on
pub const SRAM_BANKS: usize = 8;
pub const LANES: usize = 1; // issue lanes per core; lane i runs only the contexts with ctx % LANES == i (its bank of the register file)
pub const FP_ISSUE_PER_CYCLE: usize = 1; // FP-unit instructions (Mul and the FP ops) a core can issue per cycle, over all lanes
pub const MEM_ISSUE_PER_CYCLE: usize = 1; // DRAM loads / stores / atomics a core can issue per cycle, over all lanes
pub const NOC_SEND_PER_CYCLE: usize = 1; // SendFlit instructions a core can issue per cycle, over all lanes
const _: () = assert!(LANES >= 1 && LANES <= CTX_CNT, "LANES must be 1 ..= CTX_CNT");
// ============================================================================================================================
// On-chip NoC (core-to-core mesh inside a stack)
// ============================================================================================================================

pub const CORES_IN_X: u16 = 32; // cores per stack in x
pub const CORES_IN_Y: u16 = 32; // cores per stack in y
pub const NUM_NOC_PIPES: usize = 64; // mailboxes (input pipes) per core
pub const HIGH_CAPACITY_NOC_PIPE_CNT: usize = 16; // pipes 0-15 are deep data pipes ...
pub const HIGH_CAPACITY_PIPE_SLOTS: usize = 16; //   ... of 16 flits each; the others hold 1 flit
pub const OUTPUT_NOC_FIFO_CAPACITY: usize = 1; // flits a core can have waiting to enter the NoC
pub const REJECT_SEND_FIFO_CAPACITY: usize = 4; // router-generated rejects waiting to be sent
pub const PRIORITIZE_X: bool = false; // routing order: true = X first; false = Y first (X only once in the destination row)
// Slots per NoC link FIFO. A pop frees its slot for the producer only on the next cycle (keeps the stack threads deterministic),
// so a 1-cycle link needs 2 slots to carry one flit per cycle.
pub const NOC_FIFO_SIZE: usize = 2;
pub const NOC_FIFO_LATENCY: usize = 1; // cycles per NoC hop
pub const NOC_UTIL_EPOCH_LEN: usize = 10000; // cycles per NoC-utilisation epoch (per-core link stats are kept per epoch)

// Mailboxes and router-generated reply codes.
pub const RAY_REQUEST_MAILBOX_EVEN: u16 = 32; // ray requests arrive on mailbox 32 or 33;
pub const RAY_REQUEST_MAILBOX_ODD: u16 = 33; //   a request that finds its mailbox full is rejected by the router
pub const REJECT_RAY_CODE: u32 = 7; // the router's reject reply for such a ray request
pub const NOC_CLONE_NACK: u32 = 0xE000_0004; // router's bounce for a full pipe 34 (NoC clone request); the firmware treats it as BUSY

// ============================================================================================================================
// Memory stacks and the address map
// ============================================================================================================================
//
// A full DRAM address is membits << 32 | the 32-bit low address. Two parameters define where it lives:
//   NPS          number of stacks (CORES_IN_X_STACK x CORES_IN_Y_STACK in main.rs)
//   stack_bytes  DRAM per stack (DRAEM_STACK_GIB)
// Stack s holds addresses [s * stack_bytes, (s + 1) * stack_bytes): stack = address / stack_bytes, offset = address % stack_bytes.
//
// The firmware lays its data out in 2 GiB windows (window W = addresses [W * 2 GiB, (W + 1) * 2 GiB), 8 windows = 16 GiB), so
// stack_bytes must be a multiple of 2 GiB (a window never straddles two stacks) and the chip must hold all 8 windows.

pub const FW_WINDOW_BYTES: usize = 1 << 31; // one firmware address window (2 GiB)
pub const FW_WINDOWS: usize = 8; // windows the firmware uses (16 GiB)
pub const NPS: usize = (CORES_IN_X_STACK as usize) * (CORES_IN_Y_STACK as usize); // number of stacks
pub const NUM_CORES: usize = NPS * (CORES_IN_X as usize) * (CORES_IN_Y as usize);
pub const MAX_STACKS: usize = 16;
const _: () = assert!(NPS <= MAX_STACKS, "at most 16 stacks (CORES_IN_X_STACK x CORES_IN_Y_STACK)");

/// DRAM per stack in bytes: DRAEM_STACK_GIB, default the smallest multiple of 2 GiB with which NPS stacks hold all 8 windows
/// (2 GiB at 8+ stacks, 4 GiB at 4 or 6, 8 GiB at 2).
pub fn stack_bytes() -> usize {
    static BYTES: OnceLock<usize> = OnceLock::new();
    *BYTES.get_or_init(|| {
        let default_bytes = (FW_WINDOWS + NPS - 1) / NPS * FW_WINDOW_BYTES;
        let bytes = std::env::var("DRAEM_STACK_GIB").ok().and_then(|v| v.trim().parse::<usize>().ok()).map(|g| g << 30).unwrap_or(default_bytes);
        assert!(bytes % FW_WINDOW_BYTES == 0, "DRAEM_STACK_GIB {} must be a multiple of 2 (the firmware's 2 GiB windows may not straddle stacks)", bytes >> 30);
        assert!(NPS * bytes >= FW_WINDOWS * FW_WINDOW_BYTES, "DRAEM_STACK_GIB {}: {} stacks hold {} GiB, the firmware needs 16 GiB", bytes >> 30, NPS, (NPS * bytes) >> 30);
        bytes
    })
}

pub fn get_bank(addr: u16) -> usize {
    assert!((addr as usize) < SRAM_SIZE);
    //AI[373] (addr / (7 * 1024)) as usize
    ((addr as usize) >> 2) % SRAM_BANKS // AI [373] (Alex): word-interleaved banks: word i of SRAM is in bank i % SRAM_BANKS (parentheses needed: in Rust % binds tighter than >>)
}
/// Firmware windows in the whole address space (NPS x stack_bytes / 2 GiB).
pub fn num_windows() -> usize {
    NPS * stack_bytes() / FW_WINDOW_BYTES
}

/// Stack that holds full address `a`.
#[inline]
pub fn phys_stack(a: usize) -> usize {
    let s = a / stack_bytes();
    assert!(s < NPS, "DRAM address {:#x} is outside the {} stacks x {} GiB", a, NPS, stack_bytes() >> 30);
    s
}

/// Offset of full address `a` inside its stack's DRAM.
#[inline]
pub fn phys_off(a: usize) -> usize {
    a % stack_bytes()
}

// ============================================================================================================================
// Per-stack statistics
// ============================================================================================================================

// The firmware's RAYS_COMPLETED word. Every finished ray atomically adds to it (a miss adds 16 - 4 * bounce, covering the rays
// it will never spawn), so the number of adds, not its value, is the number of real finished rays (StackStats::real_done).
pub const RAYS_COMPLETED_FULL_ADDR: usize = 7 * FW_WINDOW_BYTES + 1_500_000_000;

/// DRAEM_READY_HIST=1: every core samples how many worker contexts could issue (Core::ready_hist; READYCTX / READYCORE lines).
/// Off by default: each sample decodes the next instruction of all 15 worker contexts.
fn ready_hist_enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DRAEM_READY_HIST").map(|v| v.trim() == "1").unwrap_or(false))
}

/// DRAEM_MONITOR=1: collect the monitoring statistics (per-PC execution, taken-branch and DRAM-request counts, per-core NoC link,
/// mailbox and no-issue counts per epoch) and print the monitoring reports (main.rs). Off by default: only the counts the progress
/// lines need (finished rays, triangle hits) are kept.
pub fn monitor_enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DRAEM_MONITOR").map(|v| v.trim() == "1").unwrap_or(false))
}

/// DRAEM_DEBUG_HIST=1: every core keeps a DebugHist (32 KB), printed when a core panics and by the end-of-run LEAF_BUSY dump.
/// Off by default.
fn debug_hist_enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DRAEM_DEBUG_HIST").map(|v| v.trim() == "1").unwrap_or(false))
}

/// One core's recent history, for debugging (Core::debug).
pub struct DebugHist {
    pc: Vec<(u16, u32)>,                   // per context c, a ring of its last 256 executed (pc, cycle) at [c * 256, c * 256 + 256)
    pc_idx: [usize; 16],                   // next slot of each context's ring
    mbox_last: [(u16, u16, u32, u64); 16], // last delivery to each data mailbox 0-15: origin x, origin y, value, cycle
}

impl DebugHist {
    fn new() -> Self {
        DebugHist { pc: vec![(0, 0); 16 * 256], pc_idx: [0; 16], mbox_last: [(0, 0, 0, 0); 16] }
    }
    fn record_pc(&mut self, c: usize, pc: u16, cycle: u32) {
        let k = self.pc_idx[c];
        self.pc[c * 256 + k] = (pc, cycle);
        self.pc_idx[c] = (k + 1) & 255;
    }
    /// Context c's last n executed (pc, cycle), oldest first.
    fn recent_pcs(&self, c: usize, n: usize) -> Vec<(u16, u32)> {
        (256 - n..256).map(|i| self.pc[c * 256 + ((self.pc_idx[c] + i) & 255)]).collect()
    }
}

pub const READY_SAMPLE: u64 = 16; // cycles between samples of how many worker contexts could issue (Core::ready_hist)

/// Statistics of one stack's cores. Each stack owns one (Stack::stats) and passes it to its cores' tick(); only that stack's
/// thread touches it. main.rs prints them (PCEXEC / DRAMPC / BRTAKEN lines) and sums them over the stacks (INFLIGHT line).
pub struct StackStats {
    pub pc_exec: Vec<u64>,           // instructions executed, index image * 4096 + pc / 4 (image: 0 leaf, 1 branch)
    pub dram_pc: Vec<u64>,           // DRAM requests issued, index (image * 4096 + pc / 4) * MAX_STACKS + target stack
    pub br_taken: HashMap<u32, u64>, // taken conditional branches, key image << 16 | pc
    pub leaf_hit_pc: u32,            // leaf instruction that records a triangle hit (looked up in the listing by main.rs) ...
    pub leaf_hits: u64,              //   ... and how often it ran
    pub branch_hit_pc: u32,          // same for the branch image
    pub branch_hits: u64,
    pub real_done: u64, // real finished rays: atomic adds to RAYS_COMPLETED issued by this stack's cores
    pub busy: BusyRingStats, // AI [365]: DRAEM_MONITOR=1 busy-ring counters
}

// AI [365] (Alex): DRAEM_MONITOR=1 busy-ring counters. [364] firmware: one busy ring per stack, ring t at BUSY_RING_LOW + t * 32 KB
// on its stack: head ticket (+0), tail ticket (+4), count (+8), 4096 slots of 4 B from +20 (slot = core | seq << 16, bit 15 =
// spawner-growth entry). Counted where this stack's cores issue the DRAM requests; main.rs prints them (BUSYRING lines).
pub const BUSY_RING_LOW: usize = 1_600_000_000;
pub const BUSY_RING_COUNT: usize = 8;
pub const BUSY_RING_BYTES: usize = 32768;

#[derive(Clone, Default)]
pub struct BusyRingStats {
    pub post: [[u64; 2]; BUSY_RING_COUNT],        // entries published on ring t (word store into a slot): [busy, spawner growth]
    pub post_remote: [[u64; 2]; BUSY_RING_COUNT], // ... of those, by a core on another stack than ring t's
    pub take: [u64; BUSY_RING_COUNT],             // entries claimed from ring t (head ticket atomadd +4)
    pub take_remote: [u64; BUSY_RING_COUNT],      // ... of those, by a core on another stack than ring t's
    pub gate_check: [u64; BUSY_RING_COUNT],       // spawner-growth gate reads of ring t's count (branch NL_GROW_POST)
    pub gate_pc: u32,                             // branch PC of that read (looked up in the listing by main.rs)
}

/// Ring index and byte offset inside the ring for a DRAM address on a busy ring, else None.
fn busy_ring_of(addr: usize) -> Option<(usize, usize)> {
    let off = phys_off(addr).checked_sub(BUSY_RING_LOW)?;
    if off >= BUSY_RING_COUNT * BUSY_RING_BYTES {
        return None;
    }
    Some((off / BUSY_RING_BYTES, off % BUSY_RING_BYTES))
}

impl StackStats {
    pub fn new(leaf_hit_pc: u32, branch_hit_pc: u32) -> Self {
        StackStats {
            pc_exec: vec![0; 2 * 4096],
            dram_pc: vec![0; 2 * 4096 * MAX_STACKS],
            br_taken: HashMap::new(),
            leaf_hit_pc,
            leaf_hits: 0,
            branch_hit_pc,
            branch_hits: 0,
            real_done: 0,
            busy: BusyRingStats::default(),
        }
    }
}

struct Inner<T> {
    buffer: Box<[UnsafeCell<MaybeUninit<T>>]>,
    capacity: usize,
    head: AtomicUsize, // producer writes
    tail: AtomicUsize, // consumer writes
    pop_mark: AtomicU64, // AI [160]: (cycle << 16) | pops the consumer made in that cycle (NoC links only)
}

unsafe impl<T: Send> Send for Inner<T> {}
unsafe impl<T: Send> Sync for Inner<T> {}

impl<T> Inner<T> {
    fn with_capacity(capacity: usize) -> Self {
        assert!(capacity > 0, "capacity must be non-zero");
        let mut v = Vec::with_capacity(capacity);
        for _ in 0..capacity {
            v.push(UnsafeCell::new(MaybeUninit::uninit()));
        }
        Self {
            buffer: v.into_boxed_slice(),
            capacity,
            head: AtomicUsize::new(0),
            tail: AtomicUsize::new(0),
            pop_mark: AtomicU64::new(0),
        }
    }

    #[inline]
    fn capacity(&self) -> usize {
        self.capacity
    }

    #[inline]
    fn len(&self) -> usize {
        let h = self.head.load(Ordering::Acquire);
        let t = self.tail.load(Ordering::Acquire);
        h.wrapping_sub(t)
    }

    #[inline]
    fn is_empty(&self) -> bool {
        self.len() == 0
    }

    #[inline]
    fn is_full(&self) -> bool {
        self.len() == self.capacity
    }

    // Canonical SPSC ops used by both modes:

    #[inline]
    fn push(&self, value: T) -> Result<(), T> {
        let head = self.head.load(Ordering::Relaxed);
        let tail = self.tail.load(Ordering::Acquire);

        if head.wrapping_sub(tail) == self.capacity {
            return Err(value);
        }

        let idx = head % self.capacity;
        unsafe {
            (*self.buffer[idx].get()).write(value);
        }

        self.head.store(head.wrapping_add(1), Ordering::Release);
        Ok(())
    }

    #[inline]
    fn pop(&self) -> Option<T> {
        let tail = self.tail.load(Ordering::Relaxed);
        let head = self.head.load(Ordering::Acquire);

        if tail == head {
            return None;
        }

        let idx = tail % self.capacity;
        let value = unsafe { (*self.buffer[idx].get()).assume_init_read() };

        self.tail.store(tail.wrapping_add(1), Ordering::Release);
        Some(value)
    }

    /// AI [160]: record a consumer pop made in `cyc`.
    #[inline]
    fn note_pop(&self, cyc: u64) {
        let m = self.pop_mark.load(Ordering::Relaxed);
        let v = if m >> 16 == cyc { m + 1 } else { (cyc << 16) | 1 };
        self.pop_mark.store(v, Ordering::Release);
    }

    /// AI [160]: occupancy as of the start of cycle `cyc`: slots the consumer freed during `cyc` count as still taken, so a producer
    ///   in another thread sees the same answer whether or not the consumer has run yet this cycle.
    #[inline]
    fn len_at_start(&self, cyc: u64) -> usize {
        let m = self.pop_mark.load(Ordering::Acquire);
        let popped = if m >> 16 == cyc { (m & 0xFFFF) as usize } else { 0 };
        self.len() + popped
    }

    #[inline]
    fn peek_ptr(&self) -> Option<NonNull<T>> {
        let tail = self.tail.load(Ordering::Relaxed);
        let head = self.head.load(Ordering::Acquire);

        if tail == head {
            return None;
        }

        let idx = tail % self.capacity;
        let p = unsafe { (*self.buffer[idx].get()).as_ptr() as *mut T };
        Some(NonNull::new(p).unwrap())
    }
}

impl<T> Drop for Inner<T> {
    fn drop(&mut self) {
        // drain remaining elements
        let mut t = self.tail.load(Ordering::Relaxed);
        let h = self.head.load(Ordering::Relaxed);

        while t != h {
            let idx = t % self.capacity;
            unsafe {
                ptr::drop_in_place((*self.buffer[idx].get()).as_mut_ptr());
            }
            t = t.wrapping_add(1);
        }
    }
}

// ===================== Peek guards =====================

pub struct PeekGuard<'a, T> {
    ptr: NonNull<T>,
    _borrow: PhantomData<&'a mut ()>, // ties to a mutable borrow of the owner handle
}

impl<'a, T> std::ops::Deref for PeekGuard<'a, T> {
    type Target = T;
    fn deref(&self) -> &T {
        unsafe { self.ptr.as_ref() }
    }
}

// ===================== Normal (single-thread) queue =====================

pub struct SpscQueue<T> {
    inner: Inner<T>,
}
impl<T: Clone> Clone for SpscQueue<T> {
    fn clone(&self) -> Self {
        let cap = self.inner.capacity();

        let mut new = SpscQueue::new(cap);

        // Snapshot current contents
        let len = self.inner.len();
        let tail = self.inner.tail.load(Ordering::Relaxed);

        for i in 0..len {
            let idx = (tail + i) % cap;
            let val = unsafe { (*self.inner.buffer[idx].get()).assume_init_ref().clone() };
            let _ = new.push(val);
        }

        new
    }
}
impl<T> SpscQueue<T> {
    pub fn new(capacity: usize) -> Self {
        Self {
            inner: Inner::with_capacity(capacity),
        }
    }

    #[inline]
    pub fn push(&mut self, value: T) -> Result<(), T> {
        // &mut self guarantees “normal use” (no concurrent producer/consumer)
        self.inner.push(value)
    }

    #[inline]
    pub fn pop(&mut self) -> Option<T> {
        self.inner.pop()
    }

    #[inline]
    pub fn peek<'a>(&'a mut self) -> Option<PeekGuard<'a, T>> {
        let ptr = self.inner.peek_ptr()?;
        Some(PeekGuard {
            ptr,
            _borrow: PhantomData,
        })
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.inner.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.inner.is_empty()
    }

    #[inline]
    pub fn is_full(&self) -> bool {
        self.inner.is_full()
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.inner.capacity()
    }

    /// Consume the queue and split into producer/consumer handles for two threads.
    pub fn split(self) -> (Feeder<T>, Eater<T>) {
        let arc = Arc::new(self.inner);
        (Feeder { q: arc.clone() }, Eater { q: arc })
    }
}

// ===================== Split endpoints =====================

pub struct Feeder<T> {
    q: Arc<Inner<T>>,
}

pub struct Eater<T> {
    q: Arc<Inner<T>>,
}

impl<T> Feeder<T> {
    #[inline]
    pub fn push(&mut self, value: T) -> Result<(), T> {
        self.q.push(value)
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.q.len()
    }

    #[inline]
    pub fn is_full(&self) -> bool {
        self.q.is_full()
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.q.capacity()
    }
}

impl<T> Eater<T> {
    #[inline]
    pub fn pop(&mut self) -> Option<T> {
        self.q.pop()
    }

    #[inline]
    pub fn peek<'a>(&'a mut self) -> Option<PeekGuard<'a, T>> {
        let ptr = self.q.peek_ptr()?;
        Some(PeekGuard {
            ptr,
            _borrow: PhantomData,
        })
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.q.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.q.is_empty()
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.q.capacity()
    }
}






pub const NOC_PRIORITY_THRESHOLD: u16 = 32;

#[inline]
fn flit_lane(mailbox_id: u16) -> usize {
    if mailbox_id < NOC_PRIORITY_THRESHOLD { 0 } else { 1 }
}

// Two independent SPSC lanes. Lane 0 = high priority (mailbox < 32),
// lane 1 = low priority (mailbox >= 32). Each lane has its own capacity;
// flits never switch lanes between hops.
struct PrioritizedInner {
    lanes: [Inner<Flit>; 2],
}

// Each lane is itself an SPSC; the wrapper preserves SPSC discipline
// because all pushes go through one Feeder and all pops through one Eater.
unsafe impl Send for PrioritizedInner {}
unsafe impl Sync for PrioritizedInner {}

impl PrioritizedInner {
    fn with_capacity_per_lane(capacity: usize) -> Self {
        Self {
            lanes: [
                Inner::with_capacity(capacity),
                Inner::with_capacity(capacity),
            ],
        }
    }

    #[inline]
    fn push(&self, flit: Flit) -> Result<(), Flit> {
        let lane = flit_lane(flit.mailbox_id);
        self.lanes[lane].push(flit)
    }

    /// Strict priority: high lane wins.
    #[inline]
    fn pop(&self) -> Option<Flit> {
        if let Some(f) = self.lanes[0].pop() {
            return Some(f);
        }
        self.lanes[1].pop()
    }

    /// Strict priority: high lane wins.
    #[inline]
    fn peek_ptr(&self) -> Option<NonNull<Flit>> {
        if let Some(p) = self.lanes[0].peek_ptr() {
            return Some(p);
        }
        self.lanes[1].peek_ptr()
    }

    #[inline]
    fn len(&self) -> usize {
        self.lanes[0].len() + self.lanes[1].len()
    }

    #[inline]
    fn is_empty(&self) -> bool {
        self.lanes[0].is_empty() && self.lanes[1].is_empty()
    }


    #[inline]
    fn is_full_for(&self, mailbox_id: u16) -> bool {
        self.lanes[flit_lane(mailbox_id)].is_full()
    }

    /// AI [160]: deterministic admission across threads (start-of-cycle occupancy).
    #[inline]
    fn is_full_for_at(&self, mailbox_id: u16, cyc: u64) -> bool {
        let l = &self.lanes[flit_lane(mailbox_id)];
        l.len_at_start(cyc) >= l.capacity()
    }

    /// AI [160]: lane whose head the consumer should take in `cyc`: lane 0 if its head is ready, else lane 1 if its head is ready,
    ///   else none. A flit pushed during `cyc` by another thread is never ready in `cyc` (latency >= 1), so a race on its visibility
    ///   can no longer change which lane is served.
    #[inline]
    fn ready_lane(&self, cyc: u64) -> Option<usize> {
        for lane in 0..2 {
            if let Some(p) = self.lanes[lane].peek_ptr() {
                if unsafe { p.as_ref() }.cycle_to_read <= cyc { return Some(lane); }
            }
        }
        None
    }

    #[inline]
    fn capacity_per_lane(&self) -> usize {
        self.lanes[0].capacity()
    }
}

pub struct PrioritizedFlitQueue {
    inner: PrioritizedInner,
}

impl PrioritizedFlitQueue {
    pub fn new(capacity_per_lane: usize) -> Self {
        Self {
            inner: PrioritizedInner::with_capacity_per_lane(capacity_per_lane),
        }
    }

    #[inline]
    pub fn push(&mut self, flit: Flit) -> Result<(), Flit> {
        self.inner.push(flit)
    }

    #[inline]
    pub fn pop(&mut self) -> Option<Flit> {
        self.inner.pop()
    }

    #[inline]
    pub fn peek<'a>(&'a mut self) -> Option<PeekGuard<'a, Flit>> {
        let ptr = self.inner.peek_ptr()?;
        Some(PeekGuard {
            ptr,
            _borrow: PhantomData,
        })
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.inner.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.inner.is_empty()
    }


    #[inline]
    pub fn is_full_for(&self, mailbox_id: u16) -> bool {
        self.inner.is_full_for(mailbox_id)
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.inner.capacity_per_lane()
    }

    pub fn split(self) -> (PrioritizedFlitFeeder, PrioritizedFlitEater) {
        let arc = Arc::new(self.inner);
        (
            PrioritizedFlitFeeder { q: arc.clone() },
            PrioritizedFlitEater { q: arc },
        )
    }
}

pub struct PrioritizedFlitFeeder {
    q: Arc<PrioritizedInner>,
}

pub struct PrioritizedFlitEater {
    q: Arc<PrioritizedInner>,
}

impl PrioritizedFlitFeeder {
    #[inline]
    pub fn push(&mut self, flit: Flit) -> Result<(), Flit> {
        self.q.push(flit)
    }


    #[inline]
    pub fn is_full_for(&self, mailbox_id: u16) -> bool {
        self.q.is_full_for(mailbox_id)
    }

    #[inline]
    pub fn is_full_for_at(&self, mailbox_id: u16, cyc: u64) -> bool {
        self.q.is_full_for_at(mailbox_id, cyc)
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.q.len()
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.q.capacity_per_lane()
    }
}

impl PrioritizedFlitEater {
    /// AI [160]: peek the flit this consumer may take in `cyc` (see ready_lane); None if no head is ready.
    #[inline]
    pub fn peek_ready<'a>(&'a mut self, cyc: u64) -> Option<PeekGuard<'a, Flit>> {
        let lane = self.q.ready_lane(cyc)?;
        let ptr = self.q.lanes[lane].peek_ptr()?;
        Some(PeekGuard { ptr, _borrow: PhantomData })
    }

    /// AI [160]: pop the same flit peek_ready returned, and record the pop for the producer's start-of-cycle view.
    #[inline]
    pub fn pop_ready(&mut self, cyc: u64) -> Option<Flit> {
        let lane = self.q.ready_lane(cyc)?;
        let f = self.q.lanes[lane].pop();
        if f.is_some() { self.q.lanes[lane].note_pop(cyc); }
        f
    }

    #[inline]
    pub fn pop(&mut self) -> Option<Flit> {
        self.q.pop()
    }

    #[inline]
    pub fn peek<'a>(&'a mut self) -> Option<PeekGuard<'a, Flit>> {
        let ptr = self.q.peek_ptr()?;
        Some(PeekGuard {
            ptr,
            _borrow: PhantomData,
        })
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.q.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.q.is_empty()
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.q.capacity_per_lane()
    }
}




pub struct BidirectionalNoc {
    eater: PrioritizedFlitEater,
    feeder: PrioritizedFlitFeeder,
    latency: usize,
}
impl BidirectionalNoc {
    pub fn new(
        eater: PrioritizedFlitEater,
        feeder: PrioritizedFlitFeeder,
        latency: usize,
    ) -> Self {
        Self {
            eater,
            feeder,
            latency,
        }
    }
}





struct PipelineStage {
    cycle_to_read: u64,
    calculated_val: u32,
    register_index: usize,
}
#[derive(Clone)]
pub struct Flit {
    cycle_to_read: u64,
    value_to_send: u32,
    mailbox_id: u16,
    destination_x: u16,
    destination_y: u16,
    origin_x: u16,
    origin_y: u16,
}



#[derive(PartialEq, Eq, Copy, Clone, Debug)]
pub enum Operation {
    // Integer ALU
    Add,
    Sub,
    And,
    Or,
    Xor,
    Sll,
    Srl,
    Sra,
    Mul,
    Div,
    Mod,

    FPAdd,
    FPMul,
    FPSub,
    FPMac,
    FPEQ,
    FPLT,
    FPSetAccumulator,
    FPStoreAccumulator,
    FPMinMax,

    // Memory
    StoreByte,
    StoreHalf,
    StoreWord,
    LoadByteSigned,
    LoadByteUnsigned,
    LoadHalfSigned,
    LoadHalfUnsigned,
    LoadWord,
    AtomicAdd,

    // Control
    BranchEq,
    BranchNe,
    BranchLTE,
    BranchGT,
    BranchLTEU,
    BranchGTU,
    Jump,

    BlockVal,
    NonBlockVal,
    Yield,
    GetThreadOwnership,
    SetCtx,
    RelinquishOwnership,
    EnableInterrupts,
    DisableInterrupts,
    SetMemoryBits,
    SwitchCtx,

    ReadSignedByteDram,
    ReadUnsignedByteDram,
    ReadSignedHalfDram,
    ReadUnsignedHalfDram,
    ReadWordDram,
    StoreWordDram,
    StoreHalfDram,
    StoreByteDram,
    AtomicAddDram,
    SendFlit,
    GetLowClock,
}
#[derive(Copy, Clone, Debug)]
enum FpType {
    Fp32,
    Fp16,
    Fp8,
}
#[derive(Copy, Clone)]
struct DecodedInstruction {
    raw_instruction: u32,
    operation: Operation,
    fp_type: FpType,
    sr1: usize,
    sr2: usize,
    dr: usize,
    branch_hint: bool,
    imm_0: u32,
    imm_1: u32,
    is_imm: bool,
    pc: u16,
}
impl DecodedInstruction {
    pub fn dump(&self, context_in_progress: usize, reg_file: &Vec<u32>) {
        println!("DecodedInstruction {{");
        println!("  raw_instruction: 0x{:08X}", self.raw_instruction);
        println!("  operation: {:?}", self.operation);
        println!("  fp_type: {:?}", self.fp_type);
        println!("  sr1: {}", self.sr1);
        println!(
            "  sr1_val: 0x{:08X} ({})",
            reg_file[context_in_progress * REGS_PER_CONTEXT + self.sr1],
            reg_file[context_in_progress * REGS_PER_CONTEXT + self.sr1]
        );
        println!("  sr2: {}", self.sr2);
        println!(
            "  sr2_val: 0x{:08X} ({})",
            reg_file[context_in_progress * REGS_PER_CONTEXT + self.sr2],
            reg_file[context_in_progress * REGS_PER_CONTEXT + self.sr2]
        );
        println!("  dr: {}", self.dr);
        println!("  branch_hint: {}", self.branch_hint);
        println!("  imm_0: 0x{:08X} ({})", self.imm_0, self.imm_0);
        println!("  imm_1: 0x{:08X} ({})", self.imm_1, self.imm_1);
        println!("  is_imm: {}", self.is_imm);
        println!("  pc: 0x{:04X} ({})", self.pc, self.pc);
        println!("  context: {}", context_in_progress);
        println!("}}");
    }
}
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct Fp8E4M3 {
    bits: u8,
}
impl Fp8E4M3 {
    pub fn from_bits(bits: u8) -> Self {
        Self { bits }
    }

    pub fn to_bits(self) -> u8 {
        self.bits
    }

    pub fn to_f32(self) -> f32 {
        let sign = if self.bits & 0x80 != 0 { -1.0 } else { 1.0 };
        let exp = (self.bits >> 3) & 0x0F;
        let mant = self.bits & 0x07;

        if exp == 0 {
            // subnormal
            sign * (mant as f32) * 2f32.powi(-6)
        } else if exp == 0x0F {
            // inf / NaN
            if mant == 0 {
                sign * f32::INFINITY
            } else {
                f32::NAN
            }
        } else {
            let e = (exp as i32) - 7;
            let m = 1.0 + (mant as f32) / 8.0;
            sign * m * 2f32.powi(e)
        }
    }
}
impl Fp8E4M3 {
    pub fn from_f32(x: f32) -> Self {
        if x.is_nan() {
            return Self { bits: 0x7F };
        }
        if x.is_infinite() {
            return Self {
                bits: if x.is_sign_negative() { 0xF8 } else { 0x78 },
            };
        }
        if x == 0.0 {
            return Self { bits: 0 };
        }

        let sign = if x.is_sign_negative() { 0x80 } else { 0 };
        let abs = x.abs();

        let exp = abs.log2().floor() as i32;
        let mant = abs / 2f32.powi(exp) - 1.0;

        let biased_exp = exp + 7;

        if biased_exp <= 0 {
            // subnormal
            let m = (abs * 2f32.powi(6)).round() as u8;
            return Self {
                bits: sign | (m & 0x07),
            };
        }

        if biased_exp >= 0x0F {
            // overflow → inf
            return Self { bits: sign | 0x78 };
        }

        let mant_bits = (mant * 8.0).round() as u8 & 0x07;

        Self {
            bits: sign | ((biased_exp as u8) << 3) | mant_bits,
        }
    }
}
#[inline]
pub fn fp8_add(a: u8, b: u8) -> u8 {
    let fa = Fp8E4M3::from_bits(a).to_f32();
    let fb = Fp8E4M3::from_bits(b).to_f32();
    Fp8E4M3::from_f32(fa + fb).to_bits()
}
#[inline]
pub fn fp8_sub(a: u8, b: u8) -> u8 {
    let fa = Fp8E4M3::from_bits(a).to_f32();
    let fb = Fp8E4M3::from_bits(b).to_f32();
    Fp8E4M3::from_f32(fa - fb).to_bits()
}
#[inline]
pub fn fp8_mul(a: u8, b: u8) -> u8 {
    let fa = Fp8E4M3::from_bits(a).to_f32();
    let fb = Fp8E4M3::from_bits(b).to_f32();
    Fp8E4M3::from_f32(fa * fb).to_bits()
}

fn decode_instruction(instruction_word: u32, pc: u16) -> DecodedInstruction {
    let op_type = match instruction_word & 0x7F {
        0 => Operation::Add,
        1 => Operation::Sub,
        2 => Operation::And,
        3 => Operation::Or,
        4 => Operation::Xor,
        5 => Operation::Sll,
        6 => Operation::Srl,
        7 => Operation::Sra,
        8 => Operation::Mul,
        9 => Operation::Div,
        10 => Operation::FPAdd,
        11 => Operation::FPMul,
        12 => Operation::FPSub,
        13 => Operation::FPMac,
        14 => Operation::FPEQ,
        15 => Operation::FPLT,
        16 => Operation::FPSetAccumulator,
        17 => Operation::FPStoreAccumulator,
        18 => Operation::FPMinMax,
        19 => Operation::BranchEq,
        20 => Operation::BranchNe,
        21 => Operation::BranchLTE,
        22 => Operation::BranchGT,
        23 => Operation::Jump,
        24 => Operation::StoreByte,
        25 => Operation::StoreHalf,
        26 => Operation::StoreWord,
        27 => Operation::LoadByteSigned,
        28 => Operation::LoadByteUnsigned,
        29 => Operation::LoadHalfSigned,
        30 => Operation::LoadHalfUnsigned,
        31 => Operation::LoadWord,
        32 => Operation::BlockVal,
        33 => Operation::NonBlockVal,
        34 => Operation::Yield,
        35 => Operation::GetThreadOwnership,
        36 => Operation::SetCtx,
        37 => Operation::RelinquishOwnership,
        38 => Operation::EnableInterrupts,
        39 => Operation::SetMemoryBits,
        40 => Operation::ReadSignedByteDram,
        41 => Operation::ReadUnsignedByteDram,
        42 => Operation::ReadSignedHalfDram,
        43 => Operation::ReadUnsignedHalfDram,
        44 => Operation::ReadWordDram,
        45 => Operation::StoreWordDram,
        46 => Operation::StoreHalfDram,
        47 => Operation::StoreByteDram,
        48 => Operation::AtomicAddDram,
        49 => Operation::SendFlit,
        50 => Operation::Mod,
        51 => Operation::AtomicAdd,
        52 => Operation::GetLowClock,
        53 => Operation::BranchLTEU,
        54 => Operation::BranchGTU,
        55 => Operation::DisableInterrupts,
        56 => Operation::SwitchCtx,
        _ => panic!(
            "UNKNOWN OPERATION: opcode = {} (0x{:02X}), full word = 0x{:08X}",
            instruction_word & 0x7F,
            instruction_word & 0x7F,
            instruction_word
        ),
    };
    let fp_type = match (instruction_word >> 20) & 0x3 {
        0 => FpType::Fp32,
        1 => FpType::Fp16,
        2 => FpType::Fp8,
        _ => FpType::Fp32,
    };

    let dr_index = (instruction_word >> 7) as usize & 0xF;
    let sr1_index = (instruction_word >> 11) as usize & 0xF;
    // Conditional branches compare dr against sr1 (sr2 slot holds the target). Includes unsigned 53/54.
    let opcode = instruction_word & 0x7F;
    let sr2_index = if (opcode >= 19 && opcode < 23) || opcode == 53 || opcode == 54 {
        dr_index
    } else {
        ((instruction_word >> 16) & 0xF) as usize
    };
    let imm_0 = (instruction_word >> 16) & 0xFFFF;
    let imm_1 = (instruction_word >> 15) & 0x1;
    DecodedInstruction {
        raw_instruction: instruction_word,
        operation: op_type,
        fp_type: fp_type,
        sr1: sr1_index,
        sr2: sr2_index,
        dr: dr_index,
        branch_hint: imm_1 == 1,
        imm_0: imm_0 as u16 as i16 as u32,
        imm_1: imm_1,
        is_imm: imm_1 == 1,
        pc,
    }
}

fn num_source_registers(instr: &DecodedInstruction) -> u8 {
    use Operation::*;

    match instr.operation {
        Yield | GetThreadOwnership | RelinquishOwnership | NonBlockVal | SetCtx => 0,
        Jump | FPSetAccumulator | SetMemoryBits => 1,
        StoreByte | StoreHalf | StoreWord | AtomicAdd | Add | Sub | And | Or | Xor | Sll | Srl
        | Sra => {
            if instr.is_imm {
                1
            } else {
                2
            }
        }
        LoadByteSigned | LoadByteUnsigned | LoadHalfSigned | LoadHalfUnsigned | LoadWord
        | EnableInterrupts | DisableInterrupts => {
            if instr.is_imm {
                0
            } else {
                1
            }
        }

        Mul | Div | Mod => 2,
        FPAdd | FPMul | FPSub | FPEQ | FPLT | FPMinMax => 2,
        FPMac => 2,
        FPStoreAccumulator | GetLowClock => 0,
        BranchEq | BranchNe | BranchLTE | BranchGT | BranchGTU | BranchLTEU => 2,
        BlockVal | SwitchCtx => 0,

        ReadSignedByteDram | ReadUnsignedByteDram | ReadSignedHalfDram | ReadUnsignedHalfDram
        | ReadWordDram => 1,
        StoreWordDram | StoreHalfDram | StoreByteDram | AtomicAddDram | SendFlit => 2,
    }
}

#[derive(Clone)]
pub struct LongDramOp {
    pub(crate) register_index: usize,
    pub(crate) calculated_val: u32,
    pub(crate) core_id: u32,
    pub(crate) ready_cycle: u64, // AI [128]: cycle the core may consume it (memory model completion + return link)
    pub(crate) sent_cycle: u64,  // AI [160]: cycle the servicing stack sent it (cross-stack replies are applied only in a later cycle)
    pub(crate) src_stack: usize, // AI [160]: servicing stack (deterministic tie order)
    pub(crate) hop_vc: u8,       // AI [310]: virtual channel it occupies on its current ring link
}

#[derive(Clone)]
pub struct LongDramRequest {
    pub(crate) register_index: usize,
    pub(crate) address: usize,
    pub(crate) op: Operation,
    pub(crate) value_to_write: u32,
    pub(crate) core_id: u32,
    pub(crate) origin_stack: usize,
    pub(crate) issue_cycle: u64, // AI [128]: for the far-link arrival time at the target stack's cache
    pub(crate) dbg_pc: u16,      // AI debug [174]: issuing PC (debug prints only)
    pub(crate) hop_from: usize,  // AI [308]: stack that sent it on its last hop (router input; deterministic tie order)
    pub(crate) hop_vc: u8,       // AI [310]: virtual channel it occupies on its current ring link
}

#[derive(Clone, Copy)]
enum Direction {
    Right,
    Left,
    Up,
    Down,
}

pub struct Core {
    core_id: u32,
    top_bits_dram_stack: usize,

    x_dim: u16,
    y_dim: u16,
    fetch_pc: [Option<u16>; LANES],
    fp_pipe: SpscQueue<PipelineStage>,
    dram_long_response: Option<Eater<LongDramOp>>, //input from other dram stack
    fp_accumulation: Vec<u32>,
    div_seq: SpscQueue<PipelineStage>,
    context_cnt: usize,
    dram_pending: Vec<LongDramOp>, // AI [128]: DRAM replies received but not yet due
    context_in_progress: usize, // context of the lane tick() is working on (between ticks: lane 0's, = lane_ctx[0])
    lane_ctx: [usize; LANES],   // context each lane is running (lane_ctx[l] % LANES == l)
    sleep_until: [u64; CTX_CNT], // AI [376]: `switchctx N` (N > 0): context c is not run before cycle sleep_until[c]
    owner_exclusive: bool,      // a getowner owner got past its wait: until relinquish, only the owner may run (LANES > 1)
    sram_fetch_blocked: u64,    // AI [383] (DRAEM_MONITOR): lane-cycles whose fetch lost its SRAM bank (fetch bubble)
    sram_exec_stalls: u64,      // AI [383]: lane-cycles a load / store / atomic add waited in execute for a busy bank
    sram_atomic_stalls: u64,    // AI [383]: lane-cycles an atomic add's write-back (the cycle after) found its bank busy
    struct_stalls: u64,         // AI [383]: lane-cycles stalled in execute on the per-cycle FP / DRAM / NoC-send limits
    decode_squashes: u64,       // decoded instructions squashed for going over a per-cycle FP / DRAM / NoC-send limit
    register_file: Vec<u32>,
    register_ready: Vec<bool>,
    up_noc: Option<BidirectionalNoc>,    //upwards core
    down_noc: Option<BidirectionalNoc>,  //downwards core
    left_noc: Option<BidirectionalNoc>,  //leftwards core
    right_noc: Option<BidirectionalNoc>, //rightwards core
    up_noc_util: Vec<usize>,
    up_noc_congestion: Vec<usize>,
    down_noc_util: Vec<usize>,
    down_noc_congestion: Vec<usize>,
    left_noc_util: Vec<usize>,
    left_noc_congestion: Vec<usize>,
    right_noc_util: Vec<usize>,
    right_noc_congestion: Vec<usize>,
    mailbox_congestion: Vec<usize>,
    core_busy: Vec<usize>,
    monitor: bool, // DRAEM_MONITOR=1: keep the NoC / no-issue epoch counts and the StackStats per-PC counts
    reg_ready_hist: Option<[u64; 16]>, // AI [374] DRAEM_MONITOR=1: samples (every READY_SAMPLE cycles) by how many schedulable worker contexts (0-14) have every register ready (r0-r14: no DRAM / div / FP result in flight); None = off
    ready_hist: Option<[u64; 16]>, // DRAEM_READY_HIST=1: samples (every READY_SAMPLE cycles) by how many worker contexts (0-14) could issue; None = off
    dram_bytes_read_close: usize,
    dram_bytes_read_far: usize,
    dram_bytes_wrote_close: usize,
    dram_bytes_wrote_far: usize,
    flits_sent: usize,
    flits_received: usize,
    flit_sent_manhattan_distance_traversed: usize,
    flit_received_manhattan_distance_traversed: usize,
    ctx_ownership: i8,
    runnable: Vec<bool>,
    sram: [u8; SRAM_SIZE],
    memory_bits: [u32; REGS_PER_CONTEXT],
    bank_used: [bool; SRAM_BANKS],
    atomic_buffer: [Option<u16>; LANES],
    pc: [u16; REGS_PER_CONTEXT],

    output_noc_send: PrioritizedFlitQueue,
    reject_send: PrioritizedFlitQueue, // router-generated ray rejects, separate from thread sends
    auto_rejects: usize,
    debug: Option<Box<DebugHist>>, // DRAEM_DEBUG_HIST=1: recent-history buffers for the crash / end-of-run dumps (None = off)
    mailbox_full_reported: [bool; NUM_NOC_PIPES], // debug: print first full-mailbox stall per mailbox
    trace_on: bool,   // DRAEM_TRACE=1 (default off): print per-instruction traces ...
    trace_from: u64,  //   ... from cycle DRAEM_TRACE_FROM (default 0)
    quiet_irq: bool,  // DRAEM_QUIET_IRQ (default 1): 0 prints an "is clearing interrupt" line per mailbox read
    noc_recv_fifo: Vec<SpscQueue<u32>>,
    interrupt_enable: Vec<Vec<bool>>,

    fetched_value: [Option<u32>; LANES],

    decoded_instruction: [Option<DecodedInstruction>; LANES],
    cycle: u64,
}
impl Core {
    /// Count a taken conditional branch at `pc` (StackStats::br_taken).
    fn note_branch_taken(&self, stats: &mut StackStats, pc: u16) {
        if !self.monitor {
            return;
        }
        let key = (((self.read_sram_word(&0x38u16) != 0) as u32) << 16) | pc as u32;
        *stats.br_taken.entry(key).or_insert(0) += 1;
    }
    /// True when per-instruction tracing is on at this cycle.
    #[inline]
    fn trace_now(&self) -> bool {
        self.trace_on && self.cycle >= self.trace_from
    }
    /// True when this cycle's instruction should be traced: tracing is on, and this core and the running context are monitored
    /// (an empty core list / a negative context = all).
    #[inline]
    fn tracing(&self, cores_to_monitor: &[u32], context_to_monitor: i32) -> bool {
        self.trace_now()
            && (cores_to_monitor.is_empty() || cores_to_monitor.contains(&self.core_id))
            && (context_to_monitor < 0 || context_to_monitor == self.context_in_progress as i32)
    }
    /// Register-file index of register `r` of the running context.
    #[inline]
    fn reg_idx(&self, r: usize) -> usize {
        self.context_in_progress * REGS_PER_CONTEXT + r
    }
    /// Register `r` of the running context.
    #[inline]
    fn reg(&self, r: usize) -> u32 {
        self.register_file[self.reg_idx(r)]
    }
    /// Write register `r` of the running context.
    #[inline]
    fn set_reg(&mut self, r: usize, value: u32) {
        let i = self.reg_idx(r);
        self.register_file[i] = value;
    }
    /// Full DRAM address of a DRAM load / store: the 16-bit immediate (imm form) or sr1 + imm, with the context's membits on top.
    #[inline]
    fn dram_address(&self, ins: &DecodedInstruction) -> usize {
        let low = if ins.imm_1 != 0 { ins.imm_0 as u16 as usize } else { self.reg(ins.sr1).wrapping_add(ins.imm_0) as usize };
        low | (self.memory_bits[self.context_in_progress] as usize) << 32
    }
    /// A request to another stack's DRAM, entering this stack's router this cycle.
    #[inline]
    fn far_request(&self, ins: &DecodedInstruction, address: usize, register_index: usize, value_to_write: u32) -> LongDramRequest {
        LongDramRequest {
            register_index,
            address,
            op: ins.operation,
            value_to_write,
            core_id: self.core_id,
            origin_stack: self.top_bits_dram_stack,
            issue_cycle: self.cycle,
            hop_from: self.top_bits_dram_stack,
            hop_vc: 0,
            dbg_pc: self.pc[self.context_in_progress] as u16,
        }
    }
    pub fn new(id: u32, x_dim: u16, y_dim: u16, dram_top_bits: usize) -> Self {
        let init_time_mem: [u32; 12] = [
            0x00008002, //PC = 0x00000000,     line: and r0, r0, 0 #00
            0x000007A7, //PC = 0x00000004,     line: setmembits r0 #04
            0x000000AC, //PC = 0x00000008,     line: lw_d  r1, r0, 0      #08
            0x00048100, //PC = 0x0000000C,     line: add r2, r0, 4     #0C
            0x002C8180, //PC = 0x00000010,     line: add r3, r0, done #10
            0x0000122C, //PC = 0x00000014,     line:     lw_d  r4, r2, 0 #14
            0x00001A1A, //PC = 0x00000018,     line:     sw  r4, r3, 0 #18
            0x00049100, //PC = 0x0000001C,     line:     add r2, r2, 4 #1C
            0x00049980, //PC = 0x00000020,     line:     add r3, r3, 4 #20
            0x00018000, //PC = 0x00000024,     line:     add r0, r0, 1 #24
            0x00148096, //PC = 0x00000028,     line:     bgt r1, r0, loop, true #28
            0xDEADBEEF, //PC = 0x0000002C,     line:     .data 0xDEADBEEF # i should try to support blt and bgte as well
        ];
        let mut sram_array = [0u8; SRAM_SIZE];
        for i in 0..init_time_mem.len() {
            let word = init_time_mem[i];
            let base_address = (i * 4) as u16;
            sram_array[base_address as usize] = (word & 0xFF) as u8;
            sram_array[base_address as usize + 1] = ((word & 0xFF00) >> 8) as u8;
            sram_array[base_address as usize + 2] = ((word & 0xFF0000) >> 16) as u8;
            sram_array[base_address as usize + 3] = ((word & 0xFF000000) >> 24) as u8;
        }
        let mut regfile = vec![0u32; CTX_CNT * REGS_PER_CONTEXT];
        for i in 0..CTX_CNT {
            regfile[i * REGS_PER_CONTEXT + REGS_PER_CONTEXT - 1] =
                (id * REGS_PER_CONTEXT as u32 + i as u32) as u32;
        }
        Self {
            core_id: id,
            x_dim,
            y_dim,
            fetch_pc: [None; LANES],
            fp_pipe: SpscQueue::<PipelineStage>::new(FP_PIPE_STAGES * FP_ISSUE_PER_CYCLE),
            dram_pending: Vec::new(),
            context_cnt: 1,
            ctx_ownership: 0,
            context_in_progress: 0,
            lane_ctx: std::array::from_fn(|l| l),
            owner_exclusive: false,
            sleep_until: [0; CTX_CNT],
            decode_squashes: 0,
            sram_fetch_blocked: 0,
            sram_exec_stalls: 0,
            sram_atomic_stalls: 0,
            struct_stalls: 0,
            fp_accumulation: vec![(0.0f32).to_bits(); CTX_CNT],
            register_file: regfile,
            register_ready: vec![true; CTX_CNT * REGS_PER_CONTEXT],
            memory_bits: [0u32; CTX_CNT],
            up_noc: None,
            down_noc: None,
            left_noc: None,
            right_noc: None,
            runnable: vec![false; CTX_CNT],
            sram: sram_array,
            pc: [0u16; CTX_CNT],

            noc_recv_fifo: {
                let mut noc_input_pipes = vec![];
                for _ in 0..HIGH_CAPACITY_NOC_PIPE_CNT {
                    noc_input_pipes.push(SpscQueue::<u32>::new(HIGH_CAPACITY_PIPE_SLOTS));
                }
                for pipe in HIGH_CAPACITY_NOC_PIPE_CNT..NUM_NOC_PIPES {
                    // Pipes 32-63 (ray requests 32/33, NoC-clone handshake, spares) hold 4 flits, so a word waiting to be read does not
                    // immediately block lane 1 at the router (a full 32/33 still bounces a reject). 16-31 (one response per context) hold 1.
                    noc_input_pipes.push(SpscQueue::<u32>::new(if pipe >= 32 { 4 } else { 1 }));
                }

                noc_input_pipes
            },
            interrupt_enable: vec![vec![false; NUM_NOC_PIPES]; CTX_CNT],
            div_seq: SpscQueue::<PipelineStage>::new(1),
            fetched_value: [None; LANES],
            decoded_instruction: [None; LANES],
            cycle: 0,
            output_noc_send: PrioritizedFlitQueue::new(OUTPUT_NOC_FIFO_CAPACITY),
            reject_send: PrioritizedFlitQueue::new(REJECT_SEND_FIFO_CAPACITY),
            auto_rejects: 0,
            debug: if debug_hist_enabled() { Some(Box::new(DebugHist::new())) } else { None },
            mailbox_full_reported: [false; NUM_NOC_PIPES],
            trace_on: std::env::var("DRAEM_TRACE").map(|v| v.trim() != "0").unwrap_or(false),
            trace_from: std::env::var("DRAEM_TRACE_FROM").ok().and_then(|v| v.trim().parse().ok()).unwrap_or(0),
            quiet_irq: std::env::var("DRAEM_QUIET_IRQ").map(|v| v.trim() != "0").unwrap_or(true),
            top_bits_dram_stack: dram_top_bits,
            dram_long_response: None,
            dram_bytes_read_close: 0,
            dram_bytes_read_far: 0,
            dram_bytes_wrote_close: 0,
            dram_bytes_wrote_far: 0,
            flits_sent: 0,
            flit_sent_manhattan_distance_traversed: 0,
            flits_received: 0,
            flit_received_manhattan_distance_traversed: 0,
            up_noc_util: vec![],
            up_noc_congestion: vec![],
            down_noc_util: vec![],
            down_noc_congestion: vec![],
            left_noc_util: vec![],
            left_noc_congestion: vec![],
            right_noc_util: vec![],
            right_noc_congestion: vec![],
            mailbox_congestion: vec![],
            core_busy: vec![],
            monitor: monitor_enabled(),
            ready_hist: if ready_hist_enabled() { Some([0; 16]) } else { None },
            reg_ready_hist: if monitor_enabled() { Some([0; 16]) } else { None },
            bank_used: [false; SRAM_BANKS],
            atomic_buffer: [None; LANES],
        }
    }
    fn dump_instruction(&self, inst: &DecodedInstruction) {
        inst.dump(self.context_in_progress, &self.register_file);
    }
    pub fn get_log(&self) -> CoreLog {
        CoreLog {
            up_noc_util: self.up_noc_util.clone(),
            up_noc_congestion: self.up_noc_congestion.clone(),
            down_noc_util: self.down_noc_util.clone(),
            down_noc_congestion: self.down_noc_congestion.clone(),
            left_noc_util: self.left_noc_util.clone(),
            left_noc_congestion: self.left_noc_congestion.clone(),
            right_noc_util: self.right_noc_util.clone(),
            right_noc_congestion: self.right_noc_congestion.clone(),
            mailbox_congestion: self.mailbox_congestion.clone(),
            core_busy: self.core_busy.clone(),

            dram_bytes_read_close: self.dram_bytes_read_close,
            dram_bytes_read_far: self.dram_bytes_read_far,
            dram_bytes_wrote_close: self.dram_bytes_wrote_close,
            dram_bytes_wrote_far: self.dram_bytes_wrote_far,

            flits_sent: self.flits_sent,
            flits_received: self.flits_received,
            flit_sent_manhattan_distance_traversed: self.flit_sent_manhattan_distance_traversed,
            flit_received_manhattan_distance_traversed: self
                .flit_received_manhattan_distance_traversed,
            auto_rejects: self.auto_rejects,
        }
    }

#[inline]
    fn route_direction(&self, dest_x: u16, dest_y: u16) -> Option<Direction> {
        if dest_x == self.x_dim && dest_y == self.y_dim {
            return None;
        }
        let go_x = if PRIORITIZE_X {
            dest_x != self.x_dim
        } else {
            dest_y == self.y_dim
        };
        Some(if go_x {
            if dest_x > self.x_dim { Direction::Right } else { Direction::Left }
        } else {
            if dest_y > self.y_dim { Direction::Down } else { Direction::Up }
        })
    }

    #[inline]
    fn has_noc(&self, dir: Direction) -> bool {
        match dir {
            Direction::Right => self.right_noc.is_some(),
            Direction::Left  => self.left_noc.is_some(),
            Direction::Up    => self.up_noc.is_some(),
            Direction::Down  => self.down_noc.is_some(),
        }
    }

    /// True if the outbound lane for this mailbox in `dir` is full.
    /// Only call when has_noc(dir) is true.
    #[inline]
    fn lane_full(&self, dir: Direction, mailbox: u16) -> bool {
        match dir {
            Direction::Right => self.right_noc.as_ref().unwrap().feeder.is_full_for_at(mailbox, self.cycle), // start-of-cycle occupancy (deterministic across stack threads)
            Direction::Left  => self.left_noc.as_ref().unwrap().feeder.is_full_for_at(mailbox, self.cycle),
            Direction::Up    => self.up_noc.as_ref().unwrap().feeder.is_full_for_at(mailbox, self.cycle),
            Direction::Down  => self.down_noc.as_ref().unwrap().feeder.is_full_for_at(mailbox, self.cycle),
        }
    }

    #[inline]
    fn bump_util(&mut self, dir: Direction) {
        if !self.monitor {
            return;
        }
        let epoch = self.cycle as usize / NOC_UTIL_EPOCH_LEN;
        let v = match dir {
            Direction::Right => &mut self.right_noc_util,
            Direction::Left  => &mut self.left_noc_util,
            Direction::Up    => &mut self.up_noc_util,
            Direction::Down  => &mut self.down_noc_util,
        };
        while v.len() <= epoch { v.push(0); }
        v[epoch] += 1;
    }

    #[inline]
    fn bump_congestion(&mut self, dir: Direction) {
        if !self.monitor {
            return;
        }
        let epoch = self.cycle as usize / NOC_UTIL_EPOCH_LEN;
        let v = match dir {
            Direction::Right => &mut self.right_noc_congestion,
            Direction::Left  => &mut self.left_noc_congestion,
            Direction::Up    => &mut self.up_noc_congestion,
            Direction::Down  => &mut self.down_noc_congestion,
        };
        while v.len() <= epoch { v.push(0); }
        v[epoch] += 1;
    }

    #[inline]
    fn bump_mailbox_congestion(&mut self) {
        if !self.monitor {
            return;
        }
        let epoch = self.cycle as usize / NOC_UTIL_EPOCH_LEN;
        while self.mailbox_congestion.len() <= epoch {
            self.mailbox_congestion.push(0);
        }
        self.mailbox_congestion[epoch] += 1;
    }

    /// Push `flit` into the outbound NOC in direction `dir`. Caller must have
    /// verified has_noc(dir) and !lane_full(dir, flit.mailbox_id).
    #[inline]
    fn forward_to(&mut self, dir: Direction, mut flit: Flit) {
        let noc = match dir {
            Direction::Right => self.right_noc.as_mut().unwrap(),
            Direction::Left  => self.left_noc.as_mut().unwrap(),
            Direction::Up    => self.up_noc.as_mut().unwrap(),
            Direction::Down  => self.down_noc.as_mut().unwrap(),
        };
        flit.cycle_to_read = self.cycle + noc.latency as u64;
        let _ = noc.feeder.push(flit);
    }

    #[inline]
    fn pop_inbound(&mut self, from: Direction) -> Flit {
        match from {
            Direction::Right => { let c = self.cycle; self.right_noc.as_mut().unwrap().eater.pop_ready(c).unwrap() }
            Direction::Left  => { let c = self.cycle; self.left_noc.as_mut().unwrap().eater.pop_ready(c).unwrap() }
            Direction::Up    => { let c = self.cycle; self.up_noc.as_mut().unwrap().eater.pop_ready(c).unwrap() }
            Direction::Down  => { let c = self.cycle; self.down_noc.as_mut().unwrap().eater.pop_ready(c).unwrap() }
        }
    }

    // ========================================================================
    // Per-cycle NOC tick
    // ========================================================================

    fn cycle_noc(&mut self) {
        self.cycle_output_send();
        self.cycle_inbound(Direction::Left);
        self.cycle_inbound(Direction::Right);
        self.cycle_inbound(Direction::Up);
        self.cycle_inbound(Direction::Down);
    }

    /// Drain one flit (if any) from output_noc_send onto the appropriate outbound NOC.
    fn cycle_output_send(&mut self) {
        if self.cycle_reject_send() {
            return;
        }
        // Peek to learn destination + mailbox without committing to pop.
        let (dest_x, dest_y, mailbox, val, orig_x, orig_y) = match self.output_noc_send.peek() {
            Some(f) => (f.destination_x, f.destination_y, f.mailbox_id, f.value_to_send, f.origin_x, f.origin_y),
            None => return,
        };

        let dir = match self.route_direction(dest_x, dest_y) {
            Some(d) => d,
            // A flit addressed to this core sitting in our own send queue is a bug.
            None => panic!(
                "core ({},{}) has flit in output_noc_send addressed to self (mailbox {})",
                self.x_dim, self.y_dim, mailbox
            ),
        };

        assert!(self.has_noc(dir), "core ({},{}): no link toward ({},{}) (mailbox {})", self.x_dim, self.y_dim, dest_x, dest_y, mailbox);

        // Lane full → tried but couldn't.
        if self.lane_full(dir, mailbox) {
            self.bump_congestion(dir);
            return;
        }

        // Commit: util goes up, flit moves.
        self.bump_util(dir);
        let flit = self.output_noc_send.pop().unwrap();
        self.forward_to(dir, flit);
    }

    /// Drain one router-generated reject onto the NoC. Returns true if a flit was injected.
    fn cycle_reject_send(&mut self) -> bool {
        let (dest_x, dest_y, mailbox) = match self.reject_send.peek() {
            Some(f) => (f.destination_x, f.destination_y, f.mailbox_id),
            None => return false,
        };
        let dir = match self.route_direction(dest_x, dest_y) {
            Some(d) => d,
            None => {
                // Reject addressed to ourselves: deliver straight into the response mailbox.
                if self.noc_recv_fifo[mailbox as usize].is_full() {
                    return false;
                }
                let flit = self.reject_send.pop().unwrap();
                let _ = self.noc_recv_fifo[mailbox as usize].push(flit.value_to_send);
                self.flits_received += 1;
                return true;
            }
        };
        assert!(self.has_noc(dir), "core ({},{}): no link toward ({},{}) for a reject (mailbox {})", self.x_dim, self.y_dim, dest_x, dest_y, mailbox);
        if self.lane_full(dir, mailbox) {
            self.bump_congestion(dir);
            return false;
        }
        self.bump_util(dir);
        let flit = self.reject_send.pop().unwrap();
        self.flits_sent += 1;
        self.forward_to(dir, flit);
        true
    }

    /// Drain one flit (if any has arrived) from the eater on direction `from`,
    /// either delivering it locally or forwarding it onward.
    fn cycle_inbound(&mut self, from: Direction) {
        // Peek: capture fields and check arrival cycle, then release the borrow.
        let (dest_x, dest_y, mailbox, ready, val, orig_x, orig_y) = {
            let noc_opt = match from {
                Direction::Right => self.right_noc.as_mut(),
                Direction::Left  => self.left_noc.as_mut(),
                Direction::Up    => self.up_noc.as_mut(),
                Direction::Down  => self.down_noc.as_mut(),
            };
            let Some(noc) = noc_opt else { return; };
            if noc.eater.is_empty() { return; }
            let Some(f) = noc.eater.peek_ready(self.cycle) else { return; }; // AI [160]: only a head that is ready this cycle
            (f.destination_x, f.destination_y, f.mailbox_id, f.cycle_to_read <= self.cycle, f.value_to_send, f.origin_x, f.origin_y)
        };
        if !ready {
            return;
        }

        // Local delivery.
        if dest_x == self.x_dim && dest_y == self.y_dim {
            if self.noc_recv_fifo[mailbox as usize].is_full() {
                // Ray requests never stall the mesh: bounce a well-formed reject back to the requester.
                if mailbox == RAY_REQUEST_MAILBOX_EVEN || mailbox == RAY_REQUEST_MAILBOX_ODD {
                    // Reject lives on the high-priority (response) lane; if that queue is full, stall
                    // this request (request waiting on response is the allowed dependency direction).
                    if self.reject_send.is_full_for(16) {
                        self.bump_mailbox_congestion();
                        return;
                    }
                    let flit = self.pop_inbound(from);
                    // request word = node_id << 17 | r15, r15 = core_id * 16 + ctx
                    let req = flit.value_to_send;
                    let requester = (req >> 4) & 0x1FFF;
                    let reject = Flit {
                        destination_x: (requester % (CORES_IN_X * CORES_IN_X_STACK) as u32) as u16,
                        destination_y: (requester / (CORES_IN_X * CORES_IN_X_STACK) as u32) as u16,
                        mailbox_id: 16 + (req & 0xF) as u16,
                        value_to_send: REJECT_RAY_CODE << 24,
                        cycle_to_read: self.cycle + 1,
                        origin_x: self.x_dim,
                        origin_y: self.y_dim,
                    };
                    let _ = self.reject_send.push(reject);
                    self.auto_rejects += 1;
                    self.flits_received += 1;
                    return;
                }
                // AI [113]: a full NoC-clone request pipe 34 never stalls the mesh either: NACK the requester on its
                // response mailbox 16 (clones ask from context 0 during boot), like the 32/33 reject. Only REQUESTs use 34.
                if mailbox == 34 {
                    if self.reject_send.is_full_for(16) {
                        self.bump_mailbox_congestion();
                        return;
                    }
                    let _ = self.pop_inbound(from);
                    let nack = Flit {
                        destination_x: orig_x,
                        destination_y: orig_y,
                        mailbox_id: 16,
                        value_to_send: NOC_CLONE_NACK,
                        cycle_to_read: self.cycle + 1,
                        origin_x: self.x_dim,
                        origin_y: self.y_dim,
                    };
                    let _ = self.reject_send.push(nack);
                    self.auto_rejects += 1;
                    self.flits_received += 1;
                    return;
                }
                if !self.mailbox_full_reported[mailbox as usize] {
                    self.mailbox_full_reported[mailbox as usize] = true;
                    println!("MAILBOX FULL: core {} mailbox {} cycle {} value 0x{:08X} from ({}, {})", self.core_id, mailbox, self.cycle, val, orig_x, orig_y);
                }
                self.bump_mailbox_congestion();
                return;
            }
            let flit = self.pop_inbound(from);
            if let Some(d) = self.debug.as_mut() { // DRAEM_DEBUG_HIST: last delivery per data mailbox
                if (flit.mailbox_id as usize) < 16 { d.mbox_last[flit.mailbox_id as usize] = (flit.origin_x, flit.origin_y, flit.value_to_send, self.cycle as u64); }
            }
            let _ = self.noc_recv_fifo[flit.mailbox_id as usize].push(flit.value_to_send);
            self.flits_received += 1;
            self.flit_received_manhattan_distance_traversed +=
                (flit.origin_x as i64 - flit.destination_x as i64).unsigned_abs() as usize
                + (flit.origin_y as i64 - flit.destination_y as i64).unsigned_abs() as usize;
            return;
        }

        // Forward.
        let dir = self.route_direction(dest_x, dest_y).unwrap();
        assert!(self.has_noc(dir), "core ({},{}): no link toward ({},{}) (mailbox {})", self.x_dim, self.y_dim, dest_x, dest_y, mailbox);
        if self.lane_full(dir, mailbox) {
            self.bump_congestion(dir);
            return;
        }
        self.bump_util(dir);
        let flit = self.pop_inbound(from);
        self.forward_to(dir, flit);
    }




    pub fn give_far_dram_response(&mut self, dram_vec: Eater<LongDramOp>) {
        self.dram_long_response = Some(dram_vec);
    }
    pub fn give_up_noc(&mut self, up_noc: BidirectionalNoc) {
        self.up_noc = Some(up_noc);
    }
    pub fn give_down_noc(&mut self, down_noc: BidirectionalNoc) {
        self.down_noc = Some(down_noc);
    }
    pub fn give_left_noc(&mut self, left_noc: BidirectionalNoc) {
        self.left_noc = Some(left_noc);
    }
    pub fn give_right_noc(&mut self, right_noc: BidirectionalNoc) {
        self.right_noc = Some(right_noc);
    }
    pub fn get_stack(&self) -> usize {
        self.top_bits_dram_stack
    }
    /// Context c's last n executed PCs as "pc@cycle" (needs DRAEM_DEBUG_HIST).
    pub fn debug_hist(&self, c: usize, n: usize) -> String {
        match &self.debug {
            Some(d) => d.recent_pcs(c, n).iter().map(|(p, cy)| format!("{:04X}@{}", p, cy)).collect::<Vec<_>>().join(" "),
            None => "(off: DRAEM_DEBUG_HIST=1)".to_string(),
        }
    }
    pub fn debug_membits(&self, ctx: usize) -> u32 { self.memory_bits[ctx] }
    pub fn decode_squashes(&self) -> u64 { self.decode_squashes }
    /// AI [383] (DRAEM_MONITOR): (fetch bubbles, execute bank stalls, atomic write-back stalls, FP / DRAM / NoC limit stalls), cumulative.
    pub fn sram_stats(&self) -> (u64, u64, u64, u64) { (self.sram_fetch_blocked, self.sram_exec_stalls, self.sram_atomic_stalls, self.struct_stalls) }
    pub fn debug_reg(&self, ctx: usize, r: usize) -> u32 { self.register_file[ctx * REGS_PER_CONTEXT + r] }
    /// (ctx_ownership, per-context pcs, runnable flags, branch-image flag from the SRAM header word at 0x38), for end-of-run dumps.
    pub fn debug_state(&self) -> (i8, Vec<u16>, Vec<bool>, u32) {
        (self.ctx_ownership, self.pc.to_vec(), self.runnable.clone(), self.read_sram_word(&0x38u16))
    }
    /// Called by main.rs when a core panics: per-context pcs and membits, plus (with DRAEM_DEBUG_HIST) the running context's last
    /// 32 PCs and its data mailbox's last delivery.
    pub fn debug_dump(&self) {
        let c = self.context_in_progress;
        println!("CORE_DUMP core {} ctx {} pcs {:?} membits {:?}", self.core_id, c, self.pc, self.memory_bits);
        let d = match &self.debug { Some(d) => d, None => return };
        let hist: Vec<String> = d.recent_pcs(c, 32).iter().map(|(p, cy)| format!("{:04X}@{}", p, cy)).collect();
        println!("CORE_DUMP_HIST core {} ctx {} {}", self.core_id, c, hist.join(" "));
        let m = d.mbox_last[c & 15]; println!("CORE_DUMP_MBOX core {} ctx {} last data-mailbox flit: origin ({}, {}) = core {} value 0x{:08X} cycle {} fill {}", self.core_id, c, m.0, m.1, m.1 as u32 * (CORES_IN_X * CORES_IN_X_STACK) as u32 + m.0 as u32, m.2, m.3, self.noc_recv_fifo[c & 15].len()); // AI debug [123]
    }
    pub fn get_core_id(&self) -> u32 {
        self.core_id
    }
    pub fn get_x_index(&self) -> usize {
        self.x_dim as usize
    }
    pub fn get_y_index(&self) -> usize {
        self.y_dim as usize
    }
    pub fn get_local_read(&self) -> usize {
        self.dram_bytes_read_close
    }
    pub fn get_local_write(&self) -> usize {
        self.dram_bytes_wrote_close
    }
    pub fn get_foreign_read(&self) -> usize {
        self.dram_bytes_read_far
    }
    pub fn get_foreign_write(&self) -> usize {
        self.dram_bytes_wrote_far
    }
    pub fn write_to_sram(&mut self, mut base_address: u16, data: &Vec<u32>, words: usize) {
        assert!(
            base_address as usize + words * 4 <= SRAM_SIZE,
            "SRAM WRITE OUT OF BOUNDS!"
        );
        assert!(data.len() >= words, "SRAM WRITE SIZE MISMATCH");
        for word_index in 0..words {
            self.write_sram_word(data[word_index], &base_address);
            base_address += 4;
        }
    }
    fn write_sram_byte(&mut self, byte: u8, address: &u16) {
        assert!(
            (*address as usize) < SRAM_SIZE,
            "SRAM WRITE OUT OF BOUNDS, core: {}",
            self.core_id
        );
        self.sram[*address as usize] = byte;
    }
    fn write_sram_half(&mut self, half: u16, address: &u16) {
        assert!(
            *address as usize + 2 <= SRAM_SIZE,
            "SRAM WRITE OUT OF BOUNDS, core: {}",
            self.core_id
        );
        assert!(*address & 0x1 == 0, "HALF NOT ALIGNED!");
        self.sram[*address as usize] = (half & 0xFF) as u8;
        self.sram[*address as usize + 1] = ((half & 0xFF00) >> 8) as u8;
    }
    fn write_sram_word(&mut self, word: u32, address: &u16) {
        assert!(
            *address as usize + 4 <= SRAM_SIZE,
            "SRAM WRITE OUT OF BOUNDS, core: {}",
            self.core_id
        );
        if *address & 0x3 != 0 {
            assert!(
                *address & 0x3 == 0,
                "WORD NOT ALIGNED!, core: {}",
                self.core_id
            );
        }
        self.sram[*address as usize] = (word & 0xFF) as u8;
        self.sram[*address as usize + 1] = ((word & 0xFF00) >> 8) as u8;
        self.sram[*address as usize + 2] = ((word & 0xFF0000) >> 16) as u8;
        self.sram[*address as usize + 3] = ((word & 0xFF000000) >> 24) as u8;
    }
    /// `N` SRAM bytes starting at `address`; panics (naming the PC) if they run past the end of SRAM. The message is built only
    /// on failure.
    #[inline]
    fn sram_bytes<const N: usize>(&self, address: u16, what: &str) -> [u8; N] {
        let i = address as usize;
        match self.sram.get(i..i + N) {
            Some(b) => b.try_into().unwrap(),
            None => panic!("Failed to read SRAM {} at PC 0x{:08X}: bytes {}..{} are past the end of SRAM ({} bytes)", what, self.pc[self.context_in_progress], i, i + N, SRAM_SIZE),
        }
    }
    pub fn read_sram_byte_unsigned(&self, address: &u16) -> u32 {
        self.sram_bytes::<1>(*address, "byte")[0] as u32
    }
    pub fn read_sram_byte_signed(&self, address: &u16) -> u32 {
        self.sram_bytes::<1>(*address, "byte")[0] as i8 as i32 as u32
    }
    pub fn read_sram_half_unsigned(&self, address: &u16) -> u32 {
        assert!(
            *address & 0x1 == 0,
            "UNSIGNED HALF NOT ALIGNED! at PC 0x{:08X} on core {} and context {}",
            self.pc[self.context_in_progress],
            self.core_id,
            self.context_in_progress
        );
        u16::from_le_bytes(self.sram_bytes::<2>(*address, "half")) as u32
    }
    pub fn read_sram_half_signed(&self, address: &u16) -> u32 {
        assert!(
            *address & 0x1 == 0,
            "SIGNED HALF NOT ALIGNED! at PC 0x{:08X} on core {}",
            self.pc[self.context_in_progress],
            self.core_id
        );
        u16::from_le_bytes(self.sram_bytes::<2>(*address, "half")) as i16 as i32 as u32
    }
    /// Could context c issue its next instruction this cycle (for ready_hist)? Schedulable (runnable, or the running / owning context), and the
    /// operands (and, as the issue logic requires, the destination for WAW) are ready. A context spinning in a poll loop counts.
    fn ctx_can_issue(&self, c: usize) -> bool {
        if self.asleep(c) {
            return false; // AI [376]: asleep after `switchctx N`
        }
        // runnable is cleared for a getowner owner and is still false for context 0 during boot, yet both run: count them too
        if !(self.runnable[c] || self.lane_ctx.contains(&c) || self.ctx_ownership == c as i8) {
            return false;
        }
        let pc = self.pc[c];
        let word = self.read_sram_word(&pc);
        if word & 0x7F > 56 {
            return false; // not an instruction word (cannot be decoded)
        }
        let ins = decode_instruction(word, pc);
        let b = c * REGS_PER_CONTEXT;
        let srcs_ready = match num_source_registers(&ins) {
            0 => true,
            1 => self.register_ready[b + ins.sr1],
            _ => self.register_ready[b + ins.sr1] && self.register_ready[b + ins.sr2],
        };
        srcs_ready && (ins.dr == REGS_PER_CONTEXT - 1 || self.register_ready[b + ins.dr])
    }

    /// AI debug [155]: NoC window stats over epochs [e0, e1) (NOC_UTIL_EPOCH_LEN cycles each). Returns per direction (R, L, U, D):
    ///   flits forwarded and congestion stalls, plus mailbox-congestion stalls, context-switch (no-issue) cycles, a mask of the
    ///   links this core has, and its cumulative router auto-rejects.
    pub fn noc_window(&self, e0: usize, e1: usize) -> ([u64; 4], [u64; 4], u64, u64, u8, u64) {
        let s = |v: &Vec<usize>| -> u64 { (e0..e1.min(v.len())).map(|i| v[i] as u64).sum() };
        let util = [s(&self.right_noc_util), s(&self.left_noc_util), s(&self.up_noc_util), s(&self.down_noc_util)];
        let cong = [s(&self.right_noc_congestion), s(&self.left_noc_congestion), s(&self.up_noc_congestion), s(&self.down_noc_congestion)];
        let mask = (self.right_noc.is_some() as u8) | ((self.left_noc.is_some() as u8) << 1) | ((self.up_noc.is_some() as u8) << 2) | ((self.down_noc.is_some() as u8) << 3);
        (util, cong, s(&self.mailbox_congestion), s(&self.core_busy), mask, self.auto_rejects as u64)
    }
    /// AI [160]: hash of this core's architectural state (pcs, registers, ready bits, membits, SRAM, mailbox fill) for determinism checks.
    pub fn state_hash(&self) -> u64 {
        let mut h: u64 = 0xcbf29ce484222325;
        let mut mix = |x: u64| { h ^= x; h = h.wrapping_mul(0x100000001b3); };
        for p in self.pc.iter() { mix(*p as u64); }
        for r in self.register_file.iter() { mix(*r as u64); }
        for (i, b) in self.register_ready.iter().enumerate() { if !*b { mix(i as u64 | 0x8000_0000); } }
        for m in self.memory_bits.iter() { mix(*m as u64); }
        for w in self.sram.chunks(8) { let mut x = 0u64; for (i, b) in w.iter().enumerate() { x |= (*b as u64) << (8 * i); } mix(x); }
        for f in self.noc_recv_fifo.iter() { mix(f.len() as u64); }
        mix(self.context_in_progress as u64);
        h
    }
    /// AI [374]: context c is schedulable (as in ctx_can_issue) and none of r0-r14 waits on a DRAM / div / FP result (r15 is the read-only id).
    fn ctx_regs_all_ready(&self, c: usize) -> bool {
        if self.asleep(c) {
            return false; // AI [376]: asleep after `switchctx N`
        }
        if !(self.runnable[c] || self.lane_ctx.contains(&c) || self.ctx_ownership == c as i8) {
            return false;
        }
        let b = c * REGS_PER_CONTEXT;
        (0..REGS_PER_CONTEXT - 1).all(|r| self.register_ready[b + r])
    }
    pub fn reg_ready_hist(&self) -> Option<&[u64; 16]> {
        self.reg_ready_hist.as_ref()
    }
    pub fn ready_hist(&self) -> Option<&[u64; 16]> {
        self.ready_hist.as_ref()
    }

    #[inline]
    /// Count a DRAM request from the current PC to the stack holding `addr` (StackStats::dram_pc).
    fn note_dram_pc(&self, stats: &mut StackStats, addr: usize) {
        if !self.monitor {
            return;
        }
        let isb = (self.read_sram_word(&0x38u16) != 0) as usize;
        let pcw = (self.pc[self.context_in_progress] as usize / 4) & 4095;
        stats.dram_pc[(isb * 4096 + pcw) * MAX_STACKS + phys_stack(addr)] += 1;
    }

    /// AI [365]: busy-ring counters (StackStats::busy, DRAEM_MONITOR=1 only). kind 0: word store, 1: atomadd of `value`, 2: word load.
    fn note_busy_ring(&self, stats: &mut StackStats, kind: u8, addr: usize, value: u32) {
        if !self.monitor {
            return;
        }
        let Some((t, sub)) = busy_ring_of(addr) else { return };
        let remote = self.top_bits_dram_stack != phys_stack(addr);
        let b = &mut stats.busy;
        match kind {
            0 if sub >= 20 => {
                let g = ((value >> 15) & 1) as usize;
                b.post[t][g] += 1;
                if remote {
                    b.post_remote[t][g] += 1;
                }
            }
            1 if sub == 0 && value == 4 => {
                b.take[t] += 1;
                if remote {
                    b.take_remote[t] += 1;
                }
            }
            2 if sub == 8 && self.read_sram_word(&0x38u16) != 0 && self.pc[self.context_in_progress] as u32 == b.gate_pc => {
                b.gate_check[t] += 1;
            }
            _ => {}
        }
    }

    pub fn read_sram_word(&self, address: &u16) -> u32 {
        assert!(
            address & 0x3 == 0,
            "WORD NOT ALIGNED! address = 0x{:04X} ({}), core_id: {}, ctx {}, pc 0x{:04X}, fetch_pc {:?}",
            address,
            address,
            self.core_id,
            self.context_in_progress,
            self.pc[self.context_in_progress],
            self.fetch_pc
        );
        u32::from_le_bytes(self.sram_bytes::<4>(*address, "word"))
    }

    /// FP-unit instruction (counts against FP_ISSUE_PER_CYCLE): the FP ops and Mul, which runs in the FP pipe.
    fn uses_fp_unit(op: Operation) -> bool {
        match op {
            Operation::Mul
            | Operation::FPAdd
            | Operation::FPMul
            | Operation::FPSub
            | Operation::FPMac
            | Operation::FPEQ
            | Operation::FPLT
            | Operation::FPStoreAccumulator
            | Operation::FPMinMax => true,
            _ => false,
        }
    }
    /// DRAM request (counts against MEM_ISSUE_PER_CYCLE).
    fn uses_mem_port(op: Operation) -> bool {
        match op {
            Operation::ReadSignedByteDram
            | Operation::ReadUnsignedByteDram
            | Operation::ReadSignedHalfDram
            | Operation::ReadUnsignedHalfDram
            | Operation::ReadWordDram
            | Operation::StoreWordDram
            | Operation::StoreHalfDram
            | Operation::StoreByteDram
            | Operation::AtomicAddDram => true,
            _ => false,
        }
    }
    /// NoC send (counts against NOC_SEND_PER_CYCLE).
    fn uses_noc_send(op: Operation) -> bool {
        match op {
            Operation::SendFlit => true,
            _ => false,
        }
    }
    /// The running context of the current lane (context_in_progress) may not run now: another context owns the core and this one
    /// is not runnable, or the owner got past getowner (owner_exclusive). Never true with LANES == 1 (one lane: the old schedule).
    // AI [389] (Alex): [382]'s wake-on-interrupt restored ([387] had removed it). The end-of-frame freeze it caused is fixed in the
    //   firmware by the [388] mailbox gates; without the wake, Y74's sleeping leaf owners let their queues fill and ~22K branch
    //   contexts waited on full DRAM queues (51-55M dip).
    /// AI [382]: context c has an enabled interrupt waiting (a non-empty mailbox it has interrupts on), as Yield tests it.
    fn irq_pending(&self, c: usize) -> bool {
        self.noc_recv_fifo.iter().enumerate().any(|(i, f)| !f.is_empty() && self.interrupt_enable[c][i])
    }
    /// AI [376] / [382]: context c sleeps after `switchctx N` until sleep_until[c], or until one of its enabled interrupts is waiting
    /// (then it resumes after its switchctx; the next yield serves the interrupt).
    fn asleep(&self, c: usize) -> bool {
        self.sleep_until[c] > self.cycle && !self.irq_pending(c)
    }
    fn lane_blocked(&self) -> bool {
        let c = self.context_in_progress;
        (LANES > 1 && self.ctx_ownership >= 0 && self.ctx_ownership as usize != c && (self.owner_exclusive || !self.runnable[c]))
            || self.asleep(c) // AI [376]: asleep after `switchctx N` (AI [382] / [389]: an enabled interrupt wakes it)
    }
    /// Context switch on `lane` (context_in_progress = its running context): the next runnable context this lane owns
    /// (ctx % LANES == lane), round robin after the current one. None: stay (no owner), the owner (if this lane owns it), or stay
    /// blocked (the owner is on another lane). With LANES == 1 this is the old search over all CTX_CNT contexts.
    fn switch_lane_ctx(&mut self, lane: usize) {
        let cur = self.context_in_progress;
        let n = (CTX_CNT - lane + LANES - 1) / LANES; // contexts this lane owns
        let pos = cur / LANES;
        let mut next_ctx = None;
        for k in 1..n {
            let c = lane + ((pos + k) % n) * LANES;
            if self.runnable[c] && !(LANES > 1 && self.owner_exclusive && self.ctx_ownership != c as i8) && !self.asleep(c) {
                next_ctx = Some(c);
                break;
            }
        }
        self.context_in_progress = match next_ctx {
            Some(idx) => idx,
            None => {
                if self.ctx_ownership == -1 {
                    cur
                } else if self.ctx_ownership as usize % LANES == lane {
                    self.ctx_ownership as usize
                } else {
                    cur
                }
            }
        };
    }

    /// SRAM address the execute stage of a local load / store / atomic add will use (same address math as those arms in tick), None
    /// for every other operation. Used for the bank-collision check before an instruction executes.
    fn sram_access_addr(&self, instr: &DecodedInstruction) -> Option<u16> {
        match instr.operation {
            Operation::StoreByte | Operation::StoreHalf | Operation::StoreWord => Some(if instr.is_imm {
                instr.imm_0 as u16
            } else {
                (self.reg(instr.sr1) as u32 + instr.imm_0) as u16
            }),
            Operation::LoadByteSigned
            | Operation::LoadByteUnsigned
            | Operation::LoadHalfSigned
            | Operation::LoadHalfUnsigned
            | Operation::LoadWord => Some(if instr.imm_1 != 0 {
                instr.imm_0 as u16
            } else {
                (self.reg(instr.sr1) as u16).wrapping_add(instr.imm_0 as u16)
            }),
            Operation::AtomicAdd => Some(self.reg(instr.sr1) as u32 as u16),
            _ => None,
        }
    }

    pub fn tick(
        &mut self,
        dram: &mut Vec<u32>,
        mem: &mut MemSystem, // this stack's cache / DRAM timing model
        stats: &mut StackStats,              // this stack's statistics
        cores_to_monitor: &Vec<u32>,
        context_to_monitor: &i32,
    ) {
        let mut stall = [false; LANES]; // structural hazard (SRAM bank / FP unit / memory port): the lane holds and replays next cycle
        let mut flush = [false; LANES];
        let mut fp_instruction_executed = 0;
        let mut mem_instructions_executed = 0;
        let mut noc_sends_executed = 0;
        let mut relinquish_lane: Option<usize> = None; // relinquish true moved every context's pc: the other lanes refetch
        for lane in 0..LANES {
            let atomic_op = self.atomic_buffer[lane];
            match atomic_op {
                None => {}
                Some(addr) => {
                    if SRAM_COLLISIONS && self.bank_used[get_bank(addr)] {
                        stall[lane] = true;
                        if self.monitor { self.sram_atomic_stalls += 1; } // AI [383]
                    }
                    else {
                        self.bank_used[get_bank(addr)] = true;
                        self.atomic_buffer[lane] = None;
                    }
                }
            }
        }
        while self.fp_pipe.peek().is_some()
            && self.fp_pipe.peek().unwrap().cycle_to_read <= self.cycle
        {
            let fp_stage = self.fp_pipe.pop().unwrap();
            if fp_stage.register_index % REGS_PER_CONTEXT != REGS_PER_CONTEXT - 1 { self.register_file[fp_stage.register_index] = fp_stage.calculated_val; } // r15 is the read-only hardware id
            self.register_ready[fp_stage.register_index] = true;
        }

        while self.div_seq.peek().is_some()
            && self.div_seq.peek().unwrap().cycle_to_read <= self.cycle
        {
            let div_stage = self.div_seq.pop().unwrap();
            if div_stage.register_index % REGS_PER_CONTEXT != REGS_PER_CONTEXT - 1 { self.register_file[div_stage.register_index] = div_stage.calculated_val; } // r15 is read-only
            self.register_ready[div_stage.register_index] = true;
        }

        // DRAM replies (close and far) arrive tagged with their register and the cycle they are due. They can complete out of
        // order (cache hits vs misses); the write-after-write interlock below keeps one reply in flight per register.
        if let Some(resp) = self.dram_long_response.as_mut() {
            while let Some(op) = resp.pop() {
                self.dram_pending.push(op);
            }
        }
        let mut i = 0;
        while i < self.dram_pending.len() {
            if self.dram_pending[i].ready_cycle <= self.cycle {
                let op = self.dram_pending.swap_remove(i);
                let idx = op.register_index;
                if idx % REGS_PER_CONTEXT != REGS_PER_CONTEXT - 1 {
                    assert!(!self.register_ready[idx], "DRAM REPLY FOR A REGISTER NOT WAITING ON ONE: core {} reg {} cycle {}", self.core_id, idx, self.cycle);
                    self.register_file[idx] = op.calculated_val; // r15 is the read-only hardware id
                }
                self.register_ready[idx] = true;
            } else {
                i += 1;
            }
        }

        self.cycle_noc();
        if self.ready_hist.is_some() && self.cycle % READY_SAMPLE == 0 { // how many worker contexts could issue (context 15, the interrupt loop, left out)
            let n = (0..15).filter(|&c| self.ctx_can_issue(c)).count();
            if let Some(h) = self.ready_hist.as_mut() { h[n] += 1; }
        }
        if self.reg_ready_hist.is_some() && self.cycle % READY_SAMPLE == 0 { // AI [374] (DRAEM_MONITOR): worker contexts (0-14) with every register ready
            let n = (0..15).filter(|&c| self.ctx_regs_all_ready(c)).count();
            if let Some(h) = self.reg_ready_hist.as_mut() { h[n] += 1; }
        }

        let mut long_latency_op = [false; LANES];
        let mut switch_ctx = [false; LANES];
        for lane_k in 0..LANES {
        let lane = (self.cycle as usize + lane_k) % LANES; // lane priority rotates each cycle (who wins a bank / FP / memory-port conflict)
        self.context_in_progress = self.lane_ctx[lane];
        if self.lane_blocked() {
            // this lane's context may not run now: drop its pipeline and look for one of its contexts that may
            switch_ctx[lane] = true;
            self.switch_lane_ctx(lane);
            flush[lane] = true;
            self.lane_ctx[lane] = self.context_in_progress;
            continue;
        }

        if let Some(instruction_to_execute) = self.decoded_instruction[lane] {
            let number_of_instructions = num_source_registers(&instruction_to_execute);
            match number_of_instructions {
                0 => {}
                1 => {
                    switch_ctx[lane] = !self.register_ready
                        [self.reg_idx(instruction_to_execute.sr1)];
                }
                2 => {
                    let sr1_ready = self.register_ready
                        [self.reg_idx(instruction_to_execute.sr1)];
                    let sr2_ready = self.register_ready
                        [self.reg_idx(instruction_to_execute.sr2)];
                    switch_ctx[lane] = !(sr1_ready && sr2_ready);
                }
                _ => panic!("INVALID NUMBER OF SOURCE REGISTERS"),
            }
            if let Operation::StoreByte
            | Operation::StoreByteDram
            | Operation::StoreHalf
            | Operation::StoreHalfDram
            | Operation::StoreWord
            | Operation::StoreWordDram
            | Operation::BranchEq
            | Operation::BranchGT
            | Operation::BranchGTU
            | Operation::BranchLTE
            | Operation::BranchLTEU
            | Operation::BranchNe = instruction_to_execute.operation
            {
                let dr_ready = self.register_ready
                    [self.reg_idx(instruction_to_execute.dr)];
                if !dr_ready {
                    switch_ctx[lane] = true;
                }
            } else if instruction_to_execute.dr != REGS_PER_CONTEXT - 1
                && !self.register_ready[self.reg_idx(instruction_to_execute.dr)]
            {
                // Write-after-write interlock: an instruction that writes a register whose long-latency (DRAM / div / fp) result is
                // still in flight must wait, or that late result would overwrite the newer value.
                switch_ctx[lane] = true;
            }
            if let Operation::Div | Operation::Mod = instruction_to_execute.operation {
                if !self.div_seq.is_empty() {
                    switch_ctx[lane] = true;
                }
            }
            assert!(
                instruction_to_execute.pc == self.pc[self.context_in_progress],
                "PC MISMATCH DURING EXECUTION"
            );
            if SRAM_COLLISIONS && !switch_ctx[lane] && !stall[lane] {
                // Bank check before the per-PC stats / trace below, so an instruction that stalls on a busy bank is counted once (when it executes).
                if let Some(addr) = self.sram_access_addr(&instruction_to_execute) {
                    if self.bank_used[get_bank(addr)] {
                        stall[lane] = true;
                        if self.monitor { self.sram_exec_stalls += 1; } // AI [383]
                    }
                }
            }
            if !switch_ctx[lane] && !stall[lane] {
                // FP unit and memory port are shared by the lanes: a lane that finds this cycle's slots used holds and replays
                let op = instruction_to_execute.operation;
                // (decode squashes the excess, so this only trips if that bookkeeping is ever wrong)
                if (Self::uses_fp_unit(op) && fp_instruction_executed >= FP_ISSUE_PER_CYCLE)
                    || (Self::uses_mem_port(op) && mem_instructions_executed >= MEM_ISSUE_PER_CYCLE)
                    || (Self::uses_noc_send(op) && noc_sends_executed >= NOC_SEND_PER_CYCLE)
                {
                    stall[lane] = true;
                    if self.monitor { self.struct_stalls += 1; } // AI [383]
                }
            }
            if !switch_ctx[lane] && !stall[lane] {
                { // triangle-hit counts and the per-PC execution count (StackStats)
                    let pcv = self.pc[self.context_in_progress] as u32;
                    let isb = self.read_sram_word(&0x38u16) != 0;
                    if !isb && pcv == stats.leaf_hit_pc { stats.leaf_hits += 1; }
                    if isb && pcv == stats.branch_hit_pc { stats.branch_hits += 1; }
                    if self.monitor {
                        stats.pc_exec[(isb as usize) * 4096 + ((pcv as usize / 4) & 4095)] += 1;
                    }
                }
                if let Some(d) = self.debug.as_mut() { // recent-PC history (DRAEM_DEBUG_HIST)
                    let c = self.context_in_progress;
                    d.record_pc(c, self.pc[c], self.cycle as u32);
                }
                let tracing = self.tracing(cores_to_monitor, *context_to_monitor); // per-instruction trace lines for this core / context
                if tracing {
                    println!(
                        "Core {} executing instruction x{:08X} ({:?}) at PC 0x{:08X} in context {} at cycle: {}, dr: {}, pre-dr_val: {}, sr1: {}, sr1_val: {}, is_imm: {}, sr2: {}, sr2_val: {},imm_val: {}",
                        self.core_id,
                        instruction_to_execute.raw_instruction,
                        instruction_to_execute.operation,
                        instruction_to_execute.pc,
                        self.context_in_progress,
                        self.cycle,
                        instruction_to_execute.dr,
                        self.reg(instruction_to_execute.dr),
                        instruction_to_execute.sr1,
                        self.reg(instruction_to_execute.sr1),
                        instruction_to_execute.imm_1,
                        instruction_to_execute.sr2,
                        self.reg(instruction_to_execute.sr2),
                        instruction_to_execute.imm_0
                    );
                }
                match instruction_to_execute.operation {
                    Operation::Add => {
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0 as i16 as i32 as u32
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        self.set_reg(instruction_to_execute.dr, ((self.reg(instruction_to_execute.sr1) as i32).wrapping_add(sr2_val as i32)) as u32);
                        self.pc[self.context_in_progress] += 4;

                    }
                    Operation::Sub => {
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0 as i16 as i32 as u32
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        let result = if instruction_to_execute.is_imm {
                            (sr2_val as i32).wrapping_sub(
                                self.reg(instruction_to_execute.sr1) as i32,
                            ) as u32
                        } else {
                            ((self.reg(instruction_to_execute.sr1) as i32).wrapping_sub(sr2_val as i32)) as u32
                        };
                        self.set_reg(instruction_to_execute.dr, result);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::And => {
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0 as i16 as i32 as u32
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        self.set_reg(instruction_to_execute.dr, self.reg(instruction_to_execute.sr1) & sr2_val);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::Or => {
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0 as i16 as i32 as u32
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        self.set_reg(instruction_to_execute.dr, self.reg(instruction_to_execute.sr1) | sr2_val);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::Xor => {
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0 as i16 as i32 as u32
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        self.set_reg(instruction_to_execute.dr, self.reg(instruction_to_execute.sr1) ^ sr2_val);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::Sll => {
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        self.set_reg(instruction_to_execute.dr, self.reg(instruction_to_execute.sr1) << sr2_val);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::Srl => {
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        self.set_reg(instruction_to_execute.dr, self.reg(instruction_to_execute.sr1) >> sr2_val);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::Sra => {
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        self.set_reg(instruction_to_execute.dr, ((self.reg(instruction_to_execute.sr1) as i32) >> sr2_val) as u32);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::Mul => {
                        long_latency_op[lane] = true;
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0 as i16 as i32 as u32
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        let mul_result = self.reg(instruction_to_execute.sr1).wrapping_mul(sr2_val);
                        assert!(!self.fp_pipe.is_full(), "FP PIPE IS FULL");
                        let mul_pipe_stage: PipelineStage = PipelineStage {
                            cycle_to_read: self.cycle + FP_PIPE_STAGES as u64,
                            calculated_val: mul_result,
                            register_index: self.reg_idx(instruction_to_execute.dr),
                        };
                        let _ = self.fp_pipe.push(mul_pipe_stage);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::Div => {
                        long_latency_op[lane] = true;
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0 as i16 as i32 as u32
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        let div_result = self.reg(instruction_to_execute.sr1) / sr2_val;
                        let div_pipe_stage: PipelineStage = PipelineStage {
                            cycle_to_read: self.cycle + DIV_LATENCY as u64,
                            calculated_val: div_result,
                            register_index: self.reg_idx(instruction_to_execute.dr),
                        };
                        // the issue check above switched context if the divider was busy
                        assert!(self.div_seq.push(div_pipe_stage).is_ok(), "DIVIDER BUSY");
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::Mod => {
                        long_latency_op[lane] = true;
                        let sr2_val = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0 as i16 as i32 as u32
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        let div_result = self.reg(instruction_to_execute.sr1) % sr2_val;
                        let div_pipe_stage: PipelineStage = PipelineStage {
                            cycle_to_read: self.cycle + DIV_LATENCY as u64,
                            calculated_val: div_result,
                            register_index: self.reg_idx(instruction_to_execute.dr),
                        };
                        // the issue check above switched context if the divider was busy
                        assert!(self.div_seq.push(div_pipe_stage).is_ok(), "DIVIDER BUSY");
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::FPAdd => {
                        long_latency_op[lane] = true;

                        let (r1, r2) = (self.reg(instruction_to_execute.sr1), self.reg(instruction_to_execute.sr2));

                        let fpadd_result = match instruction_to_execute.fp_type {
                            FpType::Fp32 => {
                                let a = f32::from_bits(r1);
                                let b = f32::from_bits(r2);
                                (a + b).to_bits()
                            }
                            FpType::Fp16 => {
                                let a = f16::from_bits(r1 as u16);
                                let b = f16::from_bits(r2 as u16);
                                (a + b).to_bits() as u32
                            }
                            FpType::Fp8 => {
                                let a = r1 as u8;
                                let b = r2 as u8;
                                fp8_add(a, b) as u32
                            }
                        };

                        assert!(!self.fp_pipe.is_full(), "FP PIPE IS FULL");

                        let fpadd_pipe_stage: PipelineStage = PipelineStage {
                            cycle_to_read: self.cycle + FP_PIPE_STAGES as u64,
                            calculated_val: fpadd_result,
                            register_index: self.reg_idx(instruction_to_execute.dr),
                        };

                        let _ = self.fp_pipe.push(fpadd_pipe_stage);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::FPMul => {
                        long_latency_op[lane] = true;

                        let (r1, r2) = (self.reg(instruction_to_execute.sr1), self.reg(instruction_to_execute.sr2));

                        let fpmul_result = match instruction_to_execute.fp_type {
                            FpType::Fp32 => {
                                let a = f32::from_bits(r1);
                                let b = f32::from_bits(r2);
                                (a * b).to_bits()
                            }
                            FpType::Fp16 => {
                                let a = f16::from_bits(r1 as u16);
                                let b = f16::from_bits(r2 as u16);
                                (a * b).to_bits() as u32
                            }
                            FpType::Fp8 => {
                                let a = r1 as u8;
                                let b = r2 as u8;
                                fp8_mul(a, b) as u32
                            }
                        };

                        assert!(!self.fp_pipe.is_full(), "FP PIPE IS FULL");

                        let fpmul_pipe_stage: PipelineStage = PipelineStage {
                            cycle_to_read: self.cycle + FP_PIPE_STAGES as u64,
                            calculated_val: fpmul_result,
                            register_index: self.reg_idx(instruction_to_execute.dr),
                        };

                        let _ = self.fp_pipe.push(fpmul_pipe_stage);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::FPSub => {
                        long_latency_op[lane] = true;

                        let (r1, r2) = (self.reg(instruction_to_execute.sr1), self.reg(instruction_to_execute.sr2));

                        let fpsub_result = match instruction_to_execute.fp_type {
                            FpType::Fp32 => {
                                let a = f32::from_bits(r1);
                                let b = f32::from_bits(r2);
                                (a - b).to_bits()
                            }
                            FpType::Fp16 => {
                                let a = f16::from_bits(r1 as u16);
                                let b = f16::from_bits(r2 as u16);
                                (a - b).to_bits() as u32
                            }
                            FpType::Fp8 => {
                                let a = r1 as u8;
                                let b = r2 as u8;
                                fp8_sub(a, b) as u32
                            }
                        };

                        assert!(!self.fp_pipe.is_full(), "FP PIPE IS FULL");

                        let fpsub_pipe_stage: PipelineStage = PipelineStage {
                            cycle_to_read: self.cycle + FP_PIPE_STAGES as u64,
                            calculated_val: fpsub_result,
                            register_index: self.reg_idx(instruction_to_execute.dr),
                        };

                        let _ = self.fp_pipe.push(fpsub_pipe_stage);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::FPMac => {
                        let (r1, r2) = (self.reg(instruction_to_execute.sr1), self.reg(instruction_to_execute.sr2));

                        let fpmac_result = match instruction_to_execute.fp_type {
                            FpType::Fp32 => {
                                let a = f32::from_bits(r1);
                                let b = f32::from_bits(r2);
                                (a * b
                                    + f32::from_bits(
                                        self.fp_accumulation[self.context_in_progress],
                                    ))
                                .to_bits()
                            }
                            FpType::Fp16 => {
                                let a = f32::from(f16::from_bits(r1 as u16));
                                let b = f32::from(f16::from_bits(r2 as u16));
                                let acc =
                                    f32::from_bits(self.fp_accumulation[self.context_in_progress]);
                                (a * b + acc).to_bits()
                            }
                            FpType::Fp8 => {
                                let a = Fp8E4M3::from_bits(r1 as u8).to_f32();
                                let b = Fp8E4M3::from_bits(r2 as u8).to_f32();
                                let acc =
                                    f32::from_bits(self.fp_accumulation[self.context_in_progress]);

                                (a * b + acc).to_bits()
                            }
                        };

                        self.fp_accumulation[self.context_in_progress] = fpmac_result;
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::FPEQ => {
                        long_latency_op[lane] = true;

                        let (r1, r2) = (self.reg(instruction_to_execute.sr1), self.reg(instruction_to_execute.sr2));

                        let fpeq_result = match instruction_to_execute.fp_type {
                            FpType::Fp32 => {
                                let a = f32::from_bits(r1);
                                let b = f32::from_bits(r2);

                                if a.is_nan() || b.is_nan() {
                                    0
                                } else if a == b {
                                    1
                                } else {
                                    0
                                }
                            }

                            FpType::Fp16 => {
                                let a = f32::from(f16::from_bits(r1 as u16));
                                let b = f32::from(f16::from_bits(r2 as u16));

                                if a.is_nan() || b.is_nan() {
                                    0
                                } else if a == b {
                                    1
                                } else {
                                    0
                                }
                            }

                            FpType::Fp8 => {
                                let a = Fp8E4M3::from_bits(r1 as u8).to_f32();
                                let b = Fp8E4M3::from_bits(r2 as u8).to_f32();

                                if a.is_nan() || b.is_nan() {
                                    0
                                } else if a == b {
                                    1
                                } else {
                                    0
                                }
                            }
                        };

                        assert!(!self.fp_pipe.is_full(), "FP PIPE IS FULL");

                        let _ = self.fp_pipe.push(PipelineStage {
                            cycle_to_read: self.cycle + FP_PIPE_STAGES as u64,
                            calculated_val: fpeq_result,
                            register_index: self.reg_idx(instruction_to_execute.dr),
                        });
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::FPLT => {
                        long_latency_op[lane] = true;

                        let (r1, r2) = (self.reg(instruction_to_execute.sr1), self.reg(instruction_to_execute.sr2));

                        let fplt_result = match instruction_to_execute.fp_type {
                            FpType::Fp32 => {
                                let a = f32::from_bits(r1);
                                let b = f32::from_bits(r2);

                                if a.is_nan() || b.is_nan() {
                                    0
                                } else if a < b {
                                    1
                                } else {
                                    0
                                }
                            }

                            FpType::Fp16 => {
                                let a = f32::from(f16::from_bits(r1 as u16));
                                let b = f32::from(f16::from_bits(r2 as u16));

                                if a.is_nan() || b.is_nan() {
                                    0
                                } else if a < b {
                                    1
                                } else {
                                    0
                                }
                            }

                            FpType::Fp8 => {
                                let a = Fp8E4M3::from_bits(r1 as u8).to_f32();
                                let b = Fp8E4M3::from_bits(r2 as u8).to_f32();

                                if a.is_nan() || b.is_nan() {
                                    0
                                } else if a < b {
                                    1
                                } else {
                                    0
                                }
                            }
                        };

                        assert!(!self.fp_pipe.is_full(), "FP PIPE IS FULL");

                        let _ = self.fp_pipe.push(PipelineStage {
                            cycle_to_read: self.cycle + FP_PIPE_STAGES as u64,
                            calculated_val: fplt_result,
                            register_index: self.reg_idx(instruction_to_execute.dr),
                        });
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::FPSetAccumulator => {
                        let register = self.reg(instruction_to_execute.sr1);
                        let value_to_set = match instruction_to_execute.fp_type {
                            FpType::Fp32 => register,
                            FpType::Fp16 => f32::from(f16::from_bits(register as u16)).to_bits(),
                            FpType::Fp8 => Fp8E4M3::from_bits(register as u8).to_f32().to_bits(),
                        };
                        self.fp_accumulation[self.context_in_progress] = value_to_set;
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::FPStoreAccumulator => {
                        let accumulated_value = match instruction_to_execute.fp_type {
                            FpType::Fp32 => self.fp_accumulation[self.context_in_progress],
                            FpType::Fp16 => f16::from_f32(f32::from_bits(
                                self.fp_accumulation[self.context_in_progress],
                            ))
                            .to_bits() as u32,
                            FpType::Fp8 => Fp8E4M3::from_f32(f32::from_bits(
                                self.fp_accumulation[self.context_in_progress],
                            ))
                            .to_bits() as u32,
                        };
                        long_latency_op[lane] = true;
                        let _ = self.fp_pipe.push(PipelineStage {
                            cycle_to_read: self.cycle + FP_PIPE_STAGES as u64,
                            calculated_val: accumulated_value,
                            register_index: self.reg_idx(instruction_to_execute.dr),
                        });
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::FPMinMax => {
                        let (r1, r2) = (self.reg(instruction_to_execute.sr1), self.reg(instruction_to_execute.sr2));

                        let fpminmax_result = match instruction_to_execute.fp_type {
                            FpType::Fp32 => {
                                let a = f32::from_bits(r1);
                                let b = f32::from_bits(r2);

                                (match (a < b) == (instruction_to_execute.imm_1 == 0) {
                                    true => a,
                                    false => b,
                                })
                                .to_bits()
                            }
                            FpType::Fp16 => {
                                let a = f32::from(f16::from_bits(r1 as u16));
                                let b = f32::from(f16::from_bits(r2 as u16));
                                (match (a < b) == (instruction_to_execute.imm_1 == 0) {
                                    true => a,
                                    false => b,
                                })
                                .to_bits()
                            }
                            FpType::Fp8 => {
                                let a = Fp8E4M3::from_bits(r1 as u8).to_f32();
                                let b = Fp8E4M3::from_bits(r2 as u8).to_f32();
                                (match (a < b) == (instruction_to_execute.imm_1 == 0) {
                                    true => a,
                                    false => b,
                                })
                                .to_bits()
                            }
                        };
                        assert!(!self.fp_pipe.is_full(), "FP PIPE IS FULL");
                        long_latency_op[lane] = true;

                        let fpminmax_pipe_stage: PipelineStage = PipelineStage {
                            cycle_to_read: self.cycle + FP_PIPE_STAGES as u64,
                            calculated_val: fpminmax_result,
                            register_index: self.reg_idx(instruction_to_execute.dr),
                        };

                        let _ = self.fp_pipe.push(fpminmax_pipe_stage);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::StoreByte
                    | Operation::StoreHalf
                    | Operation::StoreWord => {
                        let value = self.reg(instruction_to_execute.dr) as u32;
                        let address = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0 as u16
                        } else {
                            (self.reg(instruction_to_execute.sr1) as u32 + instruction_to_execute.imm_0) as u16
                        };

                        if SRAM_COLLISIONS && self.bank_used[get_bank(address)] {
                            stall[lane] = true;
                        }
                        else {
                            self.bank_used[get_bank(address)] = true;
                            match instruction_to_execute.operation {
                                Operation::StoreByte => self.write_sram_byte(value as u8, &address),
                                Operation::StoreHalf => self.write_sram_half(value as u16, &address),
                                Operation::StoreWord => self.write_sram_word(value, &address),
                                _ => unreachable!(),
                            }
                            if tracing {
                                println!("Local Write to {:0x} - Value: {}", address, value);
                            }
                            self.pc[self.context_in_progress] += 4;
                        }
                    }
                    Operation::LoadByteSigned
                    | Operation::LoadByteUnsigned
                    | Operation::LoadHalfSigned
                    | Operation::LoadHalfUnsigned
                    | Operation::LoadWord => {
                        let address = if instruction_to_execute.imm_1 != 0 {
                            instruction_to_execute.imm_0 as u16
                        } else {
                            self.reg(instruction_to_execute.sr1) as u16
                                + instruction_to_execute.imm_0 as u16
                        };

                        let value = match instruction_to_execute.operation {
                            Operation::LoadByteSigned => self.read_sram_byte_signed(&address),

                            Operation::LoadByteUnsigned => self.read_sram_byte_unsigned(&address),

                            Operation::LoadHalfSigned => self.read_sram_half_signed(&address),

                            Operation::LoadHalfUnsigned => self.read_sram_half_unsigned(&address),

                            Operation::LoadWord => self.read_sram_word(&address),

                            _ => unreachable!(),
                        };

                        if SRAM_COLLISIONS && self.bank_used[get_bank(address)] {
                            stall[lane] = true;
                        }
                        else {
                            self.bank_used[get_bank(address)] = true;
                            self.set_reg(instruction_to_execute.dr, value);
                            if tracing {
                                println!("Local Read from {:0x} - Value: {}", address, value);
                            }
                            self.pc[self.context_in_progress] += 4;
                        }
                    }

                    Operation::AtomicAdd => {
                        let address = self.reg(instruction_to_execute.sr1) as u32 as u16;
                        let old_val = self.read_sram_word(&address);
                        let increment = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        if SRAM_COLLISIONS && self.bank_used[get_bank(address)] {
                            stall[lane] = true;
                        }
                        else {
                            self.bank_used[get_bank(address)] = true;
                            if tracing {
                                println!("Local Atomadd from {:0x} - Old Value: {}", address, old_val);
                            }
                            self.write_sram_word(old_val + increment, &address);
                            self.pc[self.context_in_progress] += 4;
                            self.set_reg(instruction_to_execute.dr, old_val);
                            self.atomic_buffer[lane] = Some(address);
                        }
                    }
                    Operation::BranchEq => {
                        if self.reg(instruction_to_execute.dr) == self.reg(instruction_to_execute.sr1)
                        {
                            self.pc[self.context_in_progress] = instruction_to_execute.imm_0 as u16;
                            self.note_branch_taken(stats, instruction_to_execute.pc);
                            flush[lane] = !instruction_to_execute.branch_hint;
                        } else {
                            self.pc[self.context_in_progress] += 4;
                            flush[lane] = instruction_to_execute.branch_hint;
                        }
                    }
                    Operation::BranchNe => {
                        if self.reg(instruction_to_execute.dr) != self.reg(instruction_to_execute.sr1)
                        {
                            self.pc[self.context_in_progress] = instruction_to_execute.imm_0 as u16;
                            self.note_branch_taken(stats, instruction_to_execute.pc);
                            flush[lane] = !instruction_to_execute.branch_hint;
                        } else {
                            self.pc[self.context_in_progress] += 4;
                            flush[lane] = instruction_to_execute.branch_hint;
                        }
                    }
                    Operation::BranchLTE => {
                        let is_lt = self.reg(instruction_to_execute.dr) as i32 <= self.reg(instruction_to_execute.sr1) as i32;
                        if is_lt {
                            self.pc[self.context_in_progress] = instruction_to_execute.imm_0 as u16;
                            self.note_branch_taken(stats, instruction_to_execute.pc);
                            flush[lane] = !instruction_to_execute.branch_hint;
                        } else {
                            self.pc[self.context_in_progress] += 4;
                            flush[lane] = instruction_to_execute.branch_hint;
                        }
                    }
                    Operation::BranchGT => {
                        let is_gt = self.reg(instruction_to_execute.dr) as i32 > self.reg(instruction_to_execute.sr1) as i32;
                        if is_gt {
                            self.pc[self.context_in_progress] = instruction_to_execute.imm_0 as u16;
                            self.note_branch_taken(stats, instruction_to_execute.pc);
                            flush[lane] = !instruction_to_execute.branch_hint;
                        } else {
                            self.pc[self.context_in_progress] += 4;
                            flush[lane] = instruction_to_execute.branch_hint;
                        }
                    }
                    Operation::BranchGTU => {
                        let is_gt = self.reg(instruction_to_execute.dr) > self.reg(instruction_to_execute.sr1);
                        if is_gt {
                            self.pc[self.context_in_progress] = instruction_to_execute.imm_0 as u16;
                            self.note_branch_taken(stats, instruction_to_execute.pc);
                            flush[lane] = !instruction_to_execute.branch_hint;
                        } else {
                            self.pc[self.context_in_progress] += 4;
                            flush[lane] = instruction_to_execute.branch_hint;
                        }
                    }
                    Operation::BranchLTEU => {
                        let is_lt = self.reg(instruction_to_execute.dr) <= self.reg(instruction_to_execute.sr1);
                        if is_lt {
                            self.pc[self.context_in_progress] = instruction_to_execute.imm_0 as u16;
                            self.note_branch_taken(stats, instruction_to_execute.pc);
                            flush[lane] = !instruction_to_execute.branch_hint;
                        } else {
                            self.pc[self.context_in_progress] += 4;
                            flush[lane] = instruction_to_execute.branch_hint;
                        }
                    }
                    Operation::Jump => {
                        let temp = self.pc[self.context_in_progress] as u32 + 4;
                        self.pc[self.context_in_progress] = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0 as u16
                        } else {
                            flush[lane] = true;
                            self.reg(instruction_to_execute.sr2) as u16
                        };
                        self.set_reg(instruction_to_execute.dr, temp);
                    }
                    Operation::BlockVal => {
                        let fifo_idx = if instruction_to_execute.imm_1 != 0 {
                            instruction_to_execute.imm_0 as usize
                        } else {
                            self.reg(instruction_to_execute.sr1) as usize
                                & 0x3F
                        };
                        if fifo_idx >= NUM_NOC_PIPES {
                            self.dump_instruction(&self.decoded_instruction[lane].unwrap());
                            panic!("BAD PIPE INDEX");
                        }
                        if let Some(val) = self.noc_recv_fifo[fifo_idx].pop() {
                            self.set_reg(instruction_to_execute.dr, val);
                            self.pc[self.context_in_progress] += 4;
                            if !self.quiet_irq { println!("Core {} at context {} is clearing interrupt from mailbox pipe {}", self.core_id, self.context_in_progress ,fifo_idx); }
                        } else {
                            switch_ctx[lane] = true;
                        }
                    }
                    Operation::NonBlockVal => {
                        let fifo_idx = if instruction_to_execute.imm_1 != 0 {
                            instruction_to_execute.imm_0 as usize
                        } else {
                            self.reg(instruction_to_execute.sr1) as usize
                                & 0x3F
                        };

                        let fill = self.noc_recv_fifo[fifo_idx].len();

                        self.set_reg(instruction_to_execute.dr, fill as u32);

                        self.pc[self.context_in_progress] += 4;

                        // Info about mailbox being checked
                        if tracing {
                            println!(
                                "Core {} at context {} is checking mailbox pipe {} - fill level is {}",
                                self.core_id, self.context_in_progress, fifo_idx, fill
                            );
                        }
                    }
                    Operation::Yield => {
                        switch_ctx[lane] = true;
                        if self.ctx_ownership >= 0 {
                            self.runnable[self.context_in_progress] = false;
                            assert!(
                                self.ctx_ownership as usize != self.context_in_progress,
                                "Dumb programmer"
                            );
                        } else {
                            let mut interrupt_pending = false;
                            let mut index = 0;
                            for fifo in &self.noc_recv_fifo {
                                if !fifo.is_empty()
                                    && self.interrupt_enable[self.context_in_progress][index]
                                {
                                    interrupt_pending = true;
                                    break;
                                }
                                index += 1;
                            }
                            if interrupt_pending {
                                self.set_reg(instruction_to_execute.dr, self.pc[self.context_in_progress] as u32);
                                self.pc[self.context_in_progress] =
                                    (SRAM_SIZE - NUM_NOC_PIPES * 4 + index * 4) as u16;
                            } else {
                                self.pc[self.context_in_progress] += 4;
                            }
                        }
                    }
                    Operation::GetThreadOwnership => {
                        self.runnable[self.context_in_progress] = false;
                        let mut any_runnable = false;
                        if self.ctx_ownership < 0 {
                            self.ctx_ownership = self.context_in_progress as i8;
                        }
                        assert!(
                            self.ctx_ownership == self.context_in_progress as i8,
                            "ANOTHER Dumb programmer!"
                        );
                        for context in &self.runnable {
                            if *context {
                                any_runnable = true;
                            }
                        }
                        if !any_runnable {
                            self.pc[self.context_in_progress] += 4;
                            self.owner_exclusive = true;
                        } else {
                            switch_ctx[lane] = true;
                        }
                    }
                    Operation::SetCtx => {
                        let mut cur_index = self.context_in_progress;
                        assert!(
                            instruction_to_execute.imm_0 <= CTX_CNT as u32,
                            "STUPID PROGRAMMER"
                        );
                        assert!(instruction_to_execute.imm_0 > 0, "STUPID PROGRAMMER");
                        for _ in 0..instruction_to_execute.imm_0 {
                            self.runnable[cur_index] = true;
                            cur_index = (cur_index + 1) % CTX_CNT;
                        }
                        while cur_index != self.context_in_progress {
                            self.runnable[cur_index] = false;
                            cur_index = (cur_index + 1) % CTX_CNT;
                        }
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::RelinquishOwnership => {
                        if self.ctx_ownership != self.context_in_progress as i8 {
                            println!("BAD CORE: {}", self.core_id);
                            self.dump_instruction(&self.decoded_instruction[lane].unwrap());
                            println!(
                                "self.context_in_progress: {}, self.ctx_ownership: {}",
                                self.context_in_progress, self.ctx_ownership
                            );
                        }
                        assert!(
                            self.ctx_ownership == self.context_in_progress as i8,
                            "STUPID PROGRAMMER"
                        );
                        self.ctx_ownership = -1;
                        self.owner_exclusive = false;
                        self.pc[self.context_in_progress] += 4;
                        if instruction_to_execute.imm_1 != 0 {
                            for context in 0..CTX_CNT {
                                self.pc[context] = self.pc[self.context_in_progress];
                            }
                            relinquish_lane = Some(lane);
                        }
                    }
                    Operation::EnableInterrupts => {
                        let pipe = if instruction_to_execute.imm_1 != 0 {
                            instruction_to_execute.imm_0 as usize
                        } else {
                            self.reg(instruction_to_execute.sr2) as usize
                        };
                        assert!(
                            pipe < NUM_NOC_PIPES,
                            "IMM IS LESS THAN NUMBER OF NOC PIPES DUMMY"
                        );
                        self.interrupt_enable[self.context_in_progress][pipe] = true;
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::DisableInterrupts => {
                        let pipe = if instruction_to_execute.imm_1 != 0 {
                            instruction_to_execute.imm_0 as usize
                        } else {
                            self.reg(instruction_to_execute.sr2) as usize
                        };
                        assert!(
                            pipe < NUM_NOC_PIPES,
                            "IMM IS LESS THAN NUMBER OF NOC PIPES DUMMY"
                        );
                        self.interrupt_enable[self.context_in_progress][pipe] = false;
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::SetMemoryBits => {
                        let temp = self.memory_bits[self.context_in_progress];

                        self.memory_bits[self.context_in_progress] =
                            self.reg(instruction_to_execute.sr1);
                        self.set_reg(instruction_to_execute.dr, temp);

                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::ReadSignedByteDram
                    | Operation::ReadUnsignedByteDram
                    | Operation::ReadSignedHalfDram
                    | Operation::ReadUnsignedHalfDram
                    | Operation::ReadWordDram => {
                        long_latency_op[lane] = true;
                        let op = instruction_to_execute.operation;
                        let (bytes, name) = match op {
                            Operation::ReadSignedByteDram | Operation::ReadUnsignedByteDram => (1usize, "Byte"),
                            Operation::ReadSignedHalfDram | Operation::ReadUnsignedHalfDram => (2, "Half"),
                            _ => (4, "Word"),
                        };
                        let dram_address = self.dram_address(&instruction_to_execute);
                        assert!(
                            dram_address % bytes == 0,
                            "DRAM {} LOADS CAN'T BE UNALIGNED; PC: {:08X}, DRAM ADDRESS: {:08X}",
                            name,
                            self.pc[self.context_in_progress],
                            dram_address
                        );
                        if tracing && op == Operation::ReadWordDram {
                            println!("address: {}", dram_address);
                        }
                        self.note_dram_pc(stats, dram_address);
                        if bytes == 4 {
                            self.note_busy_ring(stats, 2, dram_address, 0); // AI [365]
                        }
                        let register_index = self.reg_idx(instruction_to_execute.dr);
                        if self.top_bits_dram_stack != phys_stack(dram_address) {
                            self.dram_bytes_read_far += bytes;
                            let req = self.far_request(&instruction_to_execute, dram_address, register_index, 0);
                            mem.inject_far(self.cycle, req, phys_stack(dram_address)); // into this stack's request injection port
                        } else {
                            self.dram_bytes_read_close += bytes;
                            let value = dram[phys_off(dram_address) / 4];
                            let shifted = value >> ((dram_address & 0x3) * 8);
                            let loaded_value = match op {
                                Operation::ReadSignedByteDram => shifted as u8 as i8 as i32 as u32,
                                Operation::ReadUnsignedByteDram => shifted as u8 as u32,
                                Operation::ReadSignedHalfDram => shifted as u16 as i16 as i32 as u32,
                                Operation::ReadUnsignedHalfDram => shifted as u16 as u32,
                                _ => value,
                            };
                            mem.submit_local(MemReq { arrival: self.cycle, addr: phys_off(dram_address), kind: MemKind::Read, reply: Some(Reply { origin_stack: self.top_bits_dram_stack, core_id: self.core_id, register_index, value: loaded_value }) });
                            if tracing && op == Operation::ReadWordDram {
                                println!("Read to {:0x} - Value: {}", dram_address, value);
                            }
                        }
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::StoreWordDram | Operation::StoreHalfDram | Operation::StoreByteDram => {
                        let (bytes, mask, name) = match instruction_to_execute.operation {
                            Operation::StoreByteDram => (1usize, 0xFFu32, "Byte"),
                            Operation::StoreHalfDram => (2, 0xFFFF, "Half"),
                            _ => (4, 0xFFFF_FFFF, "Word"),
                        };
                        let dram_address = self.dram_address(&instruction_to_execute);
                        assert!(
                            dram_address % bytes == 0,
                            "DRAM {} STORES CAN'T BE UNALIGNED; PC: {:08X}, DRAM ADDRESS: {:08X}, CORE {}",
                            name,
                            self.pc[self.context_in_progress],
                            dram_address,
                            self.core_id
                        );
                        let value_to_store = self.reg(instruction_to_execute.dr) & mask;
                        self.note_dram_pc(stats, dram_address);
                        if bytes == 4 {
                            self.note_busy_ring(stats, 0, dram_address, value_to_store); // AI [365]
                        }
                        if self.top_bits_dram_stack != phys_stack(dram_address) {
                            self.dram_bytes_wrote_far += bytes;
                            let req = self.far_request(&instruction_to_execute, dram_address, 0, value_to_store);
                            mem.inject_far(self.cycle, req, phys_stack(dram_address)); // into this stack's request injection port
                        } else {
                            self.dram_bytes_wrote_close += bytes;
                            let w = phys_off(dram_address) / 4;
                            let shift = (dram_address & 0x3) * 8;
                            let old_w = dram[w];
                            let new_w = (old_w & !(mask << shift)) | (value_to_store << shift); // merge a byte / half into its word
                            dram[w] = new_w;
                            if let Some(q) = mem.qdbg.as_mut() { q.note(&dram[..], phys_off(dram_address), self.cycle, self.core_id, self.context_in_progress as u8, self.pc[self.context_in_progress] as u16, new_w, old_w, true, false); } // DRAEM_QUEUE_CHECK
                            mem.submit_local(MemReq { arrival: self.cycle, addr: phys_off(dram_address), kind: MemKind::Write, reply: None });
                        }
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::AtomicAddDram => {
                        long_latency_op[lane] = true;
                        let dram_address =
                            self.reg(instruction_to_execute.sr1) as usize
                                | (self.memory_bits[self.context_in_progress] as usize) << 32;
                        if tracing {
                            println!("Global Atomadd from {:0x}", dram_address);
                        }
                        if dram_address == RAYS_COMPLETED_FULL_ADDR { // every finished ray adds to RAYS_COMPLETED once (StackStats::real_done)
                            stats.real_done += 1;
                        }
                        let value_to_store = if instruction_to_execute.is_imm {
                            instruction_to_execute.imm_0
                        } else {
                            self.reg(instruction_to_execute.sr2)
                        };
                        assert!(
                            dram_address & 0x3 == 0,
                            "DRAM Word LOADS CAN'T BE UNALIGNED; PC: {:08X}, DRAM ADDRESS: {:08X}, CORE {}",
                            self.pc[self.context_in_progress],
                            dram_address,
                            self.core_id
                        );
                        self.note_dram_pc(stats, dram_address);
                        self.note_busy_ring(stats, 1, dram_address, value_to_store as u32); // AI [365]
                        if self.top_bits_dram_stack != phys_stack(dram_address) {
                            self.dram_bytes_wrote_far += 4;
                            self.dram_bytes_read_far += 4;
                            let req = self.far_request(&instruction_to_execute, dram_address, self.reg_idx(instruction_to_execute.dr), value_to_store);
                            mem.inject_far(self.cycle, req, phys_stack(dram_address)); // into this stack's request injection port
                        } else {
                            self.dram_bytes_wrote_close += 4;
                            self.dram_bytes_read_close += 4;
                            let old_value = dram[(phys_off(dram_address)) / 4];
                            dram[(phys_off(dram_address)) / 4] = old_value + value_to_store;
                            if let Some(q) = mem.qdbg.as_mut() { q.note(&dram[..], phys_off(dram_address), self.cycle, self.core_id, self.context_in_progress as u8, self.pc[self.context_in_progress] as u16, value_to_store, old_value, false, false); } // DRAEM_QUEUE_CHECK
                            let register_index = self.reg_idx(instruction_to_execute.dr);
                            let loaded_value = old_value;
                            mem.submit_local(MemReq { arrival: self.cycle, addr: phys_off(dram_address), kind: MemKind::Atomic, reply: Some(Reply { origin_stack: self.top_bits_dram_stack, core_id: self.core_id, register_index, value: loaded_value }) });
                        }
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::SendFlit => {
                        let full_address = self.reg(instruction_to_execute.sr1);
                        let value_to_send = self.reg(instruction_to_execute.dr);

                        let mailbox_mask = (NUM_NOC_PIPES as u32) - 1;

                        let (core_address, mailbox_index) = if instruction_to_execute.imm_1 != 0 {
                            (full_address, instruction_to_execute.imm_0 as u32)
                        } else {
                            (full_address >> 6, full_address & mailbox_mask)
                        };

                        let outgoing_flit = Flit {
                            destination_x: (core_address % (CORES_IN_X * CORES_IN_X_STACK) as u32)
                                as u16,
                            destination_y: (core_address / (CORES_IN_X * CORES_IN_X_STACK) as u32)
                                as u16,
                            mailbox_id: mailbox_index as u16,
                            value_to_send,
                            cycle_to_read: self.cycle + 1,
                            origin_x: self.x_dim,
                            origin_y: self.y_dim,
                        };

                        // AI [380] (debug, from Y66c): catch a send to a core that does not exist at the sender, with the sender's state
                        if (outgoing_flit.destination_y as u32) >= (CORES_IN_Y * CORES_IN_Y_STACK) as u32 {
                            let c = self.context_in_progress;
                            let regs: Vec<String> = (0..REGS_PER_CONTEXT).map(|r| format!("r{}=0x{:08X}{}", r, self.register_file[c * REGS_PER_CONTEXT + r], if self.register_ready[c * REGS_PER_CONTEXT + r] { "" } else { "(pending)" })).collect();
                            println!("BADSEND cycle {} core {} ({},{}) lane {} ctx {} pc 0x{:04X} raw 0x{:08X} full_address 0x{:08X} mailbox {} value 0x{:08X}",
                                self.cycle, self.core_id, self.x_dim, self.y_dim, lane, c, self.pc[c], instruction_to_execute.raw_instruction, full_address, mailbox_index, value_to_send);
                            println!("BADSEND regs {}", regs.join(" "));
                            println!("BADSEND lanes ctx {:?} pcs {:?} decoded {:?} fetch_pc {:?} owner {} excl {} runnable {:?} isb {}",
                                self.lane_ctx, self.lane_ctx.iter().map(|&x| format!("0x{:04X}", self.pc[x])).collect::<Vec<_>>(),
                                self.decoded_instruction.iter().map(|d| d.map(|d| format!("{:?}@0x{:04X}", d.operation, d.pc))).collect::<Vec<_>>(),
                                self.fetch_pc, self.ctx_ownership, self.owner_exclusive, self.runnable, self.read_sram_word(&0x38u16) != 0);
                            println!("BADSEND all pcs {:?}", self.pc.iter().map(|p| format!("0x{:04X}", p)).collect::<Vec<_>>());
                            panic!("AI [380] BADSEND: core {} ctx {} sent to nonexistent core 0x{:X} (mailbox {}) at pc 0x{:04X}", self.core_id, c, core_address, mailbox_index, self.pc[c]);
                        }
                        if self.output_noc_send.is_full_for(outgoing_flit.mailbox_id) {
                            switch_ctx[lane] = true;
                        } else {
                            self.flits_sent += 1;
                            self.flit_sent_manhattan_distance_traversed +=
                                (outgoing_flit.origin_x as i64 - outgoing_flit.destination_x as i64).unsigned_abs() as usize
                                + (outgoing_flit.origin_y as i64 - outgoing_flit.destination_y as i64).unsigned_abs() as usize;
                            let _ = self.output_noc_send.push(outgoing_flit);
                            self.pc[self.context_in_progress] += 4;
                        }
                    }
                    Operation::GetLowClock => {
                        self.set_reg(instruction_to_execute.dr, self.cycle as u32);
                        self.pc[self.context_in_progress] += 4;
                    }
                    Operation::SwitchCtx => {
                        switch_ctx[lane] = true;
                        self.pc[self.context_in_progress] += 4;
                        let sleep = (instruction_to_execute.imm_0 & 0xFFFF) as u64; // AI [376]: `switchctx N`: do not run this context for N cycles (0 = plain switchctx)
                        if sleep > 0 {
                            self.sleep_until[self.context_in_progress] = self.cycle + sleep;
                        }
                    }
                }
                if !switch_ctx[lane] && !stall[lane] {
                    if Self::uses_fp_unit(instruction_to_execute.operation) { fp_instruction_executed += 1; }
                    if Self::uses_mem_port(instruction_to_execute.operation) { mem_instructions_executed += 1; }
                    if Self::uses_noc_send(instruction_to_execute.operation) { noc_sends_executed += 1; }
                }
            } else if self.monitor {
                while self.core_busy.len() <= self.cycle as usize / NOC_UTIL_EPOCH_LEN {
                    self.core_busy.push(0);
                }
                self.core_busy[self.cycle as usize / NOC_UTIL_EPOCH_LEN] += 1
            } 
            self.set_reg(REGS_PER_CONTEXT - 1, (CTX_CNT * self.core_id as usize + self.context_in_progress) as u32);
            if long_latency_op[lane] && instruction_to_execute.dr != REGS_PER_CONTEXT - 1 {
                let i = self.reg_idx(instruction_to_execute.dr);
                self.register_ready[i] = false;
            }
            if switch_ctx[lane] {
                self.switch_lane_ctx(lane);
                flush[lane] = true;
            }
        }
        self.lane_ctx[lane] = self.context_in_progress;
        }
        if let Some(rl) = relinquish_lane {
            for l in 0..LANES {
                if l != rl {
                    flush[l] = true; // their fetched / decoded words are from the old pcs
                }
            }
        }

        // Decode-stage squash: next cycle's execute may issue at most FP_ISSUE_PER_CYCLE FP-unit, MEM_ISSUE_PER_CYCLE DRAM and
        // NOC_SEND_PER_CYCLE send instructions over all lanes. Lanes holding a stalled instruction keep their slot (counted first),
        // then the lanes are taken in next cycle's priority order; a newly decoded instruction over a limit is squashed: it is
        // dropped and refetched from its own pc this cycle (decoded next cycle, executes the cycle after).
        let mut next_fp = 0;
        let mut next_mem = 0;
        let mut next_noc = 0;
        for l in 0..LANES {
            if stall[l] && !flush[l] {
                if let Some(d) = &self.decoded_instruction[l] {
                    if Self::uses_fp_unit(d.operation) { next_fp += 1; }
                    if Self::uses_mem_port(d.operation) { next_mem += 1; }
                    if Self::uses_noc_send(d.operation) { next_noc += 1; }
                }
            }
        }
        for lane_k in 0..LANES {
        let lane = (self.cycle as usize + 1 + lane_k) % LANES; // next cycle's lane priority
        self.context_in_progress = self.lane_ctx[lane];
        if stall[lane] && !flush[lane] {
            // Structural stall: nothing on this lane executed and its pc did not move. Keep its decoded instruction, fetched word and
            // fetch_pc so the same instruction replays next cycle, and skip its fetch (it would use a bank). The other lanes go on.
            // A context switch (flush) in the same cycle wins: the flush path below refetches pc[new context] as usual.
            continue;
        }
        if self.lane_blocked() {
            // nothing of this lane may run: empty pipeline, no fetch
            self.fetched_value[lane] = None;
            self.fetch_pc[lane] = None;
            self.decoded_instruction[lane] = None;
            continue;
        }

        let next_fetched_value: Option<u32>;
        let next_fetch_pc: Option<u16>;
        let mut next_decoded: Option<DecodedInstruction>;

        if !flush[lane] {
            match (self.fetched_value[lane], self.fetch_pc[lane]) {
                (Some(word), Some(pc)) => {
                    next_decoded = Some(decode_instruction(word, pc));
                }
                (None, None) => {
                    next_decoded = None;
                }
                _ => {
                    panic!(
                        "FETCH/PC PAIRING BROKEN: fetched_value and fetch_pc must be both Some or both None"
                    );
                }
            }
        } else {
            next_decoded = None;
        }

        let mut squash_pc: Option<u16> = None;
        if let Some(d) = &next_decoded {
            let op = d.operation;
            if (Self::uses_fp_unit(op) && next_fp >= FP_ISSUE_PER_CYCLE)
                || (Self::uses_mem_port(op) && next_mem >= MEM_ISSUE_PER_CYCLE)
                || (Self::uses_noc_send(op) && next_noc >= NOC_SEND_PER_CYCLE)
            {
                squash_pc = Some(d.pc as u16);
            } else {
                if Self::uses_fp_unit(op) { next_fp += 1; }
                if Self::uses_mem_port(op) { next_mem += 1; }
                if Self::uses_noc_send(op) { next_noc += 1; }
            }
        }
        if squash_pc.is_some() {
            next_decoded = None;
            self.decode_squashes += 1;
        }

        let next_req_pc: u16 = if let Some(sp) = squash_pc {
            sp
        } else if flush[lane] {
            self.pc[self.context_in_progress]
        } else if let Some(instr) = &next_decoded {
            let is_control = matches!(
                instr.operation,
                Operation::BranchNe
                    | Operation::BranchEq
                    | Operation::BranchGT
                    | Operation::BranchLTE
                    | Operation::BranchLTEU
                    | Operation::BranchGTU
            );

            if (is_control && instr.branch_hint)
                || (instr.operation == Operation::Jump && instr.is_imm)
            {
                instr.imm_0 as u16
            } else {
                (instr.pc as u16).wrapping_add(4)
            }
        } else {
            self.pc[self.context_in_progress]
        };

        let fetch_bank = get_bank(next_req_pc);
        if !SRAM_COLLISIONS || !self.bank_used[fetch_bank] {
            next_fetched_value = Some(self.read_sram_word(&next_req_pc));
            next_fetch_pc = Some(next_req_pc);
            self.bank_used[fetch_bank] = true;
        }
        else {
            next_fetched_value = None;
            next_fetch_pc = None;
            if self.monitor { self.sram_fetch_blocked += 1; } // AI [383]: fetch bubble
        }

        self.fetched_value[lane] = next_fetched_value;
        self.fetch_pc[lane] = next_fetch_pc;

        self.decoded_instruction[lane] = next_decoded;
        }
        self.context_in_progress = self.lane_ctx[0];
        self.bank_used = [false; SRAM_BANKS];
        self.cycle += 1;
    }
}
