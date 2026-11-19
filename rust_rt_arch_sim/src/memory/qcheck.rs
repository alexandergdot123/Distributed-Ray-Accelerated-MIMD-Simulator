//! DRAEM_QUEUE_CHECK=1: a tripwire on the firmware's ray-queue headers in DRAM. Prints only (QNEG / QINV lines); it never changes
//! the simulation. main.rs registers each stack's queue addresses (QDbg::bases) and the DRAM store / atomic paths in core.rs and
//! main.rs call note() with the word's old value.

use std::collections::{HashSet, VecDeque};
use std::sync::atomic::{AtomicU32, Ordering::Relaxed};

use hashbrown::HashMap;

/// DRAEM_QUEUE_CHECK=1 (MemSystem::qdbg): ray-queue invariant tripwire (prints only; no effect on the simulation). Every atomic add or word store to a
///   queue's head (+0), tail (+4) or count (+8), main or branch receiver queue, is kept in a per-queue ring of the last 48 ops.
///   After each op the header is checked; on the first violation of a queue (tail - head outside +-256 slots; [174b] count no longer
///   checked, QNEG = first time head passes tail) the header and the ring are printed (QINV / QINV_OP lines). At most 300 queues are reported.
#[derive(Default)]
pub struct QDbg {
    pub bases: HashMap<usize, (u32, bool)>,
    rings: HashMap<usize, VecDeque<(u64, u32, u8, u16, u8, i32, i32, bool, bool)>>,
    tripped: HashSet<usize>,
    neg: HashSet<usize>,
}
pub static QNEG_N: AtomicU32 = AtomicU32::new(0);
pub static QINV_N: AtomicU32 = AtomicU32::new(0);
impl QDbg {
    /// `local` = address within this stack; `add` = value added (atomic) or stored (store); `old` = previous word value.
    pub fn note(&mut self, dram: &[u32], local: usize, cycle: u64, core: u32, ctx: u8, pc: u16, add: u32, old: u32, store: bool, far: bool) {
        if self.bases.is_empty() { return; }
        for (off, field) in [(0usize, 0u8), (4, 1), (8, 2)] {
            if local < off { continue; }
            let base = local - off;
            let Some(&(nid, isb)) = self.bases.get(&base) else { continue; };
            let r = self.rings.entry(base).or_insert_with(VecDeque::new);
            if r.len() == 64 { r.pop_front(); }
            r.push_back((cycle, core, ctx, pc, field, add as i32, old as i32, store, far));
            if self.tripped.contains(&base) { return; }
            let (h, t, cnt) = (dram[base / 4], dram[base / 4 + 1], dram[base / 4 + 2] as i32);
            let d = (t.wrapping_sub(h) as i32) / 64;
            if d < 0 && !self.neg.contains(&base) { // AI debug [174b]: first time head passes tail (consumer claimed a slot no producer has taken)
                self.neg.insert(base);
                if QNEG_N.fetch_add(1, Relaxed) < 100 {
                    println!("QNEG cycle {} queue_local {} node {} {} | head {} tail {} (tail-head {} slots) count {} | trigger: core {} ctx {} pc 0x{:04X} {} {}", cycle, base, nid, if isb { "branch" } else { "leaf" }, h, t, d, cnt, core, ctx, pc, ["head", "tail", "count"][field as usize], if store { "store" } else { "atomadd" });
                }
            }
            if d < -256 { // AI debug [178]: with the seq ring, producers waiting on a full ring legitimately take tickets past head + 256, so only
                          //   head more than 256 slots past tail is flagged (consumers claim only published rays: head <= tail always)
                self.tripped.insert(base);
                if QINV_N.fetch_add(1, Relaxed) < 300 {
                    println!("QINV cycle {} queue_local {} node {} {} | head {} tail {} (tail-head {} slots) count {} | trigger: core {} ctx {} pc 0x{:04X} {} {} {} {}",
                        cycle, base, nid, if isb { "branch" } else { "leaf" }, h, t, d, cnt, core, ctx, pc,
                        ["head", "tail", "count"][field as usize], if store { "store" } else { "atomadd" }, add as i32, if far { "far" } else { "local" });
                    for (k, op) in self.rings[&base].iter().enumerate() {
                        println!("QINV_OP queue_local {} #{} cycle {} core {} ctx {} pc 0x{:04X} {} {} {} old {} {}", base, k, op.0, op.1, op.2, op.3,
                            ["head", "tail", "count"][op.4 as usize], if op.7 { "store" } else { "atomadd" }, op.5, op.6, if op.8 { "far" } else { "local" });
                    }
                }
            }
            return;
        }
    }
}
