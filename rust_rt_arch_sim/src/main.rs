//! DRÆM simulator: a cycle-level model of the 8,192-core MIMD ray-tracing chip running its firmware (branch and leaf images).
//!
//! THE CHIP
//!   NPS stacks (CORES_IN_X_STACK x CORES_IN_Y_STACK, 4 x 2) of CORES_IN_X x CORES_IN_Y (32 x 32) cores. Each stack has its own DRAM
//!   (stack_bytes, a slice of the firmware's 16 GiB address space: core.rs "Memory stacks and the address map"). Cores talk to each
//!   other over a 2D mesh NoC spanning the whole chip, and to DRAM through their stack's memory system; a DRAM address on another
//!   stack travels over the stack-to-stack network.
//!
//! FILES
//!   main.rs        setup (stacks, initial DRAM image, firmware), the per-stack threads and their cycle loop, reports, run control
//!   core.rs        one core: 16 hardware contexts, SRAM, the ISA (fetch / decode / execute), its NoC router and mailboxes, its
//!                  DRAM requests (local ones apply their data at issue; far ones are sent to the target stack); StackStats
//!   memory/        per-stack DRAM timing (cache, DRAM channels, links) and the stack-to-stack network (memory/mod.rs explains the
//!                  whole request path)
//!   ckpt*.rs       checkpoints: ckpt.rs (save / restore orchestration, file format overview), ckpt_core.rs (a core),
//!                  ckpt_mem.rs (a stack's memory system), ckpt_fmt.rs (the record format)
//!   parse_bvh.rs   reading the BVH (bvh_nodes / bvh_triangles / bvh_leaves.txt) and partitioning helpers used at setup
//!   auto_gen_code.rs  the assembled firmware images (generated from assembler/rust_assembler_mimd/src/*.s)
//!
//! A RUN
//!   1. main() builds the stacks (assemble_stacks: cores, NoC links, channels between stacks), writes the initial DRAM image
//!      (setup_dram: boot image, BVH nodes, ray queues, geometry, boot table, tables, tile queue, firmware images), optionally
//!      restores a checkpoint, and starts one thread per stack (run_stack).
//!   2. Every cycle each stack thread, independently:
//!        tick_cores            every core of the stack runs one cycle (NoC flits move one hop, contexts issue, DRAM requests leave)
//!        receive_far_*         far requests / replies other stacks sent in earlier cycles enter this stack's router
//!        advance_memory        router + cache / DRAM model; far requests that arrived are serviced (data read / written here),
//!                              finished replies go to their cores, outgoing far messages are sent to the neighbour stacks
//!        stack_reports         progress lines (INFLIGHT, CLONESTAT, ...) and, with DRAEM_MONITOR=1, the monitoring reports
//!        stack0_control        stack 0 only: frame completion, stall detection, stop / pause / dump / checkpoint flags
//!      then all threads meet at a barrier. Cores on different stacks share the NoC links between them and the far channels, but
//!      anything one stack sends is only consumed by another after the barrier, in a fixed order, so the run is deterministic
//!      (STATEHASH checks this) whatever the thread timing.
//!   3. The run ends at DRAEM_CYCLES, when the frame is complete, or on stop_run.flag; checkpoints are written every
//!      DRAEM_CKPT_EVERY cycles or on checkpoint_now.flag (ckpt.rs).
//!
//! The firmware's DRAM layout (where each structure lives) is the block of constants before main() below.

use crate::auto_gen_code::get_init_vector;
use crate::core::{
    BidirectionalNoc, Core, CORES_IN_X, CORES_IN_Y, Feeder, FW_WINDOW_BYTES, LongDramOp, LongDramRequest, MAX_STACKS, monitor_enabled, NOC_FIFO_LATENCY, NOC_FIFO_SIZE, NOC_UTIL_EPOCH_LEN, NUM_CORES, num_windows, Operation, phys_off, phys_stack, PrioritizedFlitQueue, REGS_PER_CONTEXT, SpscQueue, SRAM_SIZE, stack_bytes, StackStats
};
use crate::matrices::{MAT_A, MAT_B, MAT_C};
use crate::parse_bvh::{QPoint, assemble_tree, read_indices, read_nodes, read_triangles, subtree_leaf_size};
pub mod auto_gen_code;
pub mod core;
pub mod matrices;
pub mod memory; // AI [128]: per-stack cache + DRAM timing model and the stack network (memory/)
pub mod parse_bvh;
mod ckpt; // AI [ckpt]: checkpoints (ckpt.rs)
mod ckpt_fmt; // AI [ckpt]
use half::f16;
use hashbrown::{HashMap, HashSet};
use rand::rngs::StdRng;
use rand::{Rng, SeedableRng};
use std::collections::{BTreeMap, VecDeque};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering, Ordering::Relaxed};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Barrier, Mutex};
use std::{io, thread};

use ndarray::{Array2, Array3};
use ndarray_npy::write_npy;
use std::fs::create_dir_all;

const CORES_IN_X_STACK: u16 = 4;
const CORES_IN_Y_STACK: u16 = 2;
const PRINT_STATS: bool = true;

struct Stack {
    cores: Vec<Core>,
    dram_stack: Vec<u32>,
    service_other_stack: Receiver<LongDramRequest>,
    request_to_stack: Vec<Sender<LongDramRequest>>, // AI [302]: forwards far requests to the next stack on their route
    return_result_to_stack: Vec<Sender<LongDramOp>>,
    receive_dram_result_from_stack: Receiver<LongDramOp>,
    forward_dram_result_to_core: Vec<Feeder<LongDramOp>>,
    core_hash: HashMap<u32, usize>,
    mem: memory::MemSystem, // AI [128]
    stats: StackStats, // this stack's execution statistics (PCEXEC / DRAMPC / BRTAKEN, hit and finished-ray counts)
    local_read: usize,
    local_write: usize,
    foreign_read: usize,
    foreign_write: usize,
}

fn assemble_stacks() -> Vec<Stack> {
    let mut mesh: Vec<Vec<Core>> = Vec::new();
    let mut dram_inputs_to_stack: Vec<Vec<Feeder<LongDramOp>>> = vec![];
    for _ in 0..CORES_IN_Y * CORES_IN_Y_STACK {
        mesh.push(vec![]);
    }
    println!("Assembling mesh of cores...");
    for y_stack in 0..CORES_IN_Y_STACK {
        for x_stack in 0..CORES_IN_X_STACK {
            dram_inputs_to_stack.push(vec![]);
            for y in 0..CORES_IN_Y {
                for x in 0..CORES_IN_X {
                    let y_index = y_stack * CORES_IN_Y + y;
                    let x_index = x_stack * CORES_IN_X + x;
                    let core_index = y_index * CORES_IN_X * CORES_IN_X_STACK + x_index;
                    let dram_top_bits = (y_stack * CORES_IN_X_STACK + x_stack) as usize;
                    mesh[y_index as usize].push(Core::new(
                        core_index as u32,
                        x_index,
                        y_index,
                        dram_top_bits,
                    ));
                }
            }
        }
    }
    println!("Cores assembled.");
    let mut far_dram_receivers: Vec<Receiver<LongDramRequest>> = Vec::new();
    let mut far_dram_senders: Vec<Sender<LongDramRequest>> = Vec::new();

    for _i in 0..CORES_IN_Y_STACK * CORES_IN_X_STACK {
        for _j in 0..CORES_IN_Y_STACK * CORES_IN_X_STACK {
            let (sender, receiver) = channel();
            far_dram_receivers.push(receiver);
            far_dram_senders.push(sender);
        }
    }

    println!("Organized far DRAM channels.");
    for y in 0..CORES_IN_Y * CORES_IN_Y_STACK {
        for x in 0..CORES_IN_X * CORES_IN_X_STACK - 1 {
            if monitor_enabled() {
                println!("INIT HORIZONTAL NOC BETWEEN ({}, {}) AND ({}, {})", x, y, x + 1, y);
            }
            let rightwards = PrioritizedFlitQueue::new(NOC_FIFO_SIZE);
            let leftwards = PrioritizedFlitQueue::new(NOC_FIFO_SIZE);
            let (rightwards_feeder, rightwards_eater) = rightwards.split();
            let (leftwards_feeder, leftwards_eater) = leftwards.split();
            let right_side =
                BidirectionalNoc::new(rightwards_eater, leftwards_feeder, NOC_FIFO_LATENCY);
            let left_side =
                BidirectionalNoc::new(leftwards_eater, rightwards_feeder, NOC_FIFO_LATENCY);
            mesh[y as usize][x as usize].give_right_noc(right_side);
            mesh[y as usize][(x + 1) as usize].give_left_noc(left_side);
        }
    }
    println!("Horizontal NOCs connected.");
    for x in 0..CORES_IN_X * CORES_IN_X_STACK {
        for y in 0..CORES_IN_Y * CORES_IN_Y_STACK - 1 {
            if monitor_enabled() {
                println!("INIT VERTICAL NOC BETWEEN ({}, {}) AND ({}, {})", x, y, x, y + 1);
            }
            let upwards = PrioritizedFlitQueue::new(NOC_FIFO_SIZE);
            let downwards = PrioritizedFlitQueue::new(NOC_FIFO_SIZE);
            let (upwards_feeder, upwards_eater) = upwards.split();
            let (downwards_feeder, downwards_eater) = downwards.split();
            let up_side = BidirectionalNoc::new(upwards_eater, downwards_feeder, NOC_FIFO_LATENCY);
            let down_side =
                BidirectionalNoc::new(downwards_eater, upwards_feeder, NOC_FIFO_LATENCY);
            mesh[(y + 1) as usize][x as usize].give_up_noc(up_side);
            mesh[y as usize][x as usize].give_down_noc(down_side);
        }
    }
    println!("Vertical NOCs connected.");

    let num_stacks = (CORES_IN_X_STACK as usize) * (CORES_IN_Y_STACK as usize);

    let mut stacks: Vec<Stack> = Vec::with_capacity(num_stacks);
    let mut service_other_stack_senders: Vec<Sender<LongDramOp>> = Vec::with_capacity(num_stacks);

    println!("{}", memory::cfg().describe()); // AI [128]
    println!("{}", memory::describe_topo()); // AI [302]
    println!("STACK_DRAM {} GiB per stack x {} stacks (DRAEM_STACK_GIB): stack s holds addresses [s, s + 1) x {} GiB", stack_bytes() >> 30, num_stacks, stack_bytes() >> 30);
    for (_i, service_rx) in far_dram_receivers.into_iter().take(num_stacks).enumerate() {
        let (tx, rx) = channel::<LongDramOp>();
        service_other_stack_senders.push(tx);

        stacks.push(Stack {
            cores: Vec::new(),
            dram_stack: vec![0; stack_bytes() / 4], // AI [303] (Alex): every stack gets the same per-stack capacity (DRAEM_STACK_GIB)
            service_other_stack: service_rx,
            request_to_stack: Vec::new(), // AI [302]
            return_result_to_stack: Vec::new(),
            receive_dram_result_from_stack: rx,
            forward_dram_result_to_core: Vec::new(),
            core_hash: HashMap::new(),
            mem: memory::MemSystem::new(_i), // AI [128]
            stats: StackStats::new(u32::MAX, u32::MAX), // hit PCs set by main() from the listings
            local_read: 0,
            local_write: 0,
            foreign_read: 0,
            foreign_write: 0,
        });
    }
    println!("Initialized stacks.");
    for stack in stacks.iter_mut() {
        stack.return_result_to_stack = service_other_stack_senders.clone();
        stack.request_to_stack = far_dram_senders[..num_stacks].to_vec(); // AI [302]
    }

    for row in mesh {
        for core in row {
            let stack_index = core.get_stack() as usize;
            stacks[stack_index].cores.push(core);
        }
    }
    println!("Cores assigned to stacks.");
    for stack in stacks.iter_mut() {
        for (core_index, core) in stack.cores.iter_mut().enumerate() {
            stack.core_hash.insert(core.get_core_id(), core_index);
        }
    }
    println!("Core hash maps created.");
    for stack in stacks.iter_mut() {
        for core in stack.cores.iter_mut() {
            let (feeder, eater) = SpscQueue::new(1024).split(); // AI [128]: replies can now be dated in the future and arrive out of order; 16 ctx x 14 regs max in flight
            stack.forward_dram_result_to_core.push(feeder);
            core.give_far_dram_response(eater);
        }
    }
    println!("DRAM response channels given to cores.");
    stacks
}

/// AI [302]: physical stack that holds a core (where its far replies go)
fn core_stack(core_id: u32) -> usize {
    let w = (CORES_IN_X * CORES_IN_X_STACK) as u32;
    ((core_id / w / CORES_IN_Y as u32) * CORES_IN_X_STACK as u32 + (core_id % w) / CORES_IN_X as u32) as usize
}

#[inline]
fn dram_word_index(addr: usize) -> usize {
    addr >> 2
}

#[inline]
fn dram_byte_offset(addr: usize) -> usize {
    addr & 0x3
}

fn dram_read_signed_byte(dram: &[u32], addr: usize) -> u32 {
    let word = dram[dram_word_index(addr)];
    let off = dram_byte_offset(addr);
    let byte = ((word >> (off * 8)) & 0xFF) as u8;
    (byte as i8 as i32) as u32
}
fn dram_read_unsigned_byte(dram: &[u32], addr: usize) -> u32 {
    let word = dram[dram_word_index(addr)];
    let off = dram_byte_offset(addr);
    (word >> (off * 8)) & 0xFF
}
fn dram_read_signed_half(dram: &[u32], addr: usize) -> u32 {
    assert!(
        addr & 0x1 == 0,
        "DRAM Half LOADS CAN'T BE UNALIGNED (addr = 0x{:X} / {})",
        addr,
        addr
    );
    let word = dram[dram_word_index(addr)];
    let off = addr & 0x2;
    let half = ((word >> (off * 8)) & 0xFFFF) as u16;
    (half as i16 as i32) as u32
}
fn dram_read_unsigned_half(dram: &[u32], addr: usize) -> u32 {
    assert!(
        addr & 0x1 == 0,
        "DRAM Half LOADS CAN'T BE UNALIGNED (addr = 0x{:X} / {})",
        addr,
        addr
    );
    let word = dram[dram_word_index(addr)];
    let off = addr & 0x2;
    (word >> (off * 8)) & 0xFFFF
}
// AI [287] (Alex): per-stack branch-image core counts for CLONESTAT branch_cores (the firmware BR_CNT counter is gone)
static BRCORE_N: [AtomicU64; MAX_STACKS] = [const { AtomicU64::new(0) }; MAX_STACKS]; // AI [305]: was 8
static DUMP_AT: AtomicU64 = AtomicU64::new(u64::MAX); // AI [162b]: snapshot dump cycle (dump_now.flag)
/// Firmware counters that live in one stack's DRAM but are needed by stack 0's thread, which prints the progress lines and runs
/// the frame-completion and stall checks. The stack holding each counter copies it in (one cycle before stack 0 reads it, so the
/// end-of-cycle barrier orders the write before the read); nothing else writes here. Values are as of the copy:
pub(crate) struct FwCounters {
    pub rays_completed: [AtomicU32; 2], // RAYS_COMPLETED (window 7), copied every cycle into [cycle & 1]; stack 0 reads the other slot
    pub tiles_left: AtomicU32,          // tile queue count (window 6), every 10K cycles (at cycle % 10000 == 9999)
    pub pool: [AtomicU32; 4],           // spawned-ray pool counts (pool p in window 2p + 1), every 10K cycles
    pub in_flight: AtomicU32,           // RAYS_IN_FLIGHT (window 2), every 10K cycles
    pub active_tiles: [AtomicU32; MAX_STACKS], // per stack: branch cores holding a tile, every 10K cycles
    pub real_done: [AtomicU64; MAX_STACKS],   // per stack: StackStats::real_done, every 50K cycles (cycle % 50000 == 49999)
    pub leaf_hits: [AtomicU64; MAX_STACKS],   // per stack: StackStats::leaf_hits, every 50K cycles
    pub branch_hits: [AtomicU64; MAX_STACKS], // per stack: StackStats::branch_hits, every 50K cycles
}
pub(crate) static FW_COUNTERS: FwCounters = FwCounters {
    rays_completed: [const { AtomicU32::new(0) }; 2],
    tiles_left: AtomicU32::new(0),
    pool: [const { AtomicU32::new(0) }; 4],
    in_flight: AtomicU32::new(0),
    active_tiles: [const { AtomicU32::new(0) }; MAX_STACKS],
    real_done: [const { AtomicU64::new(0) }; MAX_STACKS],
    leaf_hits: [const { AtomicU64::new(0) }; MAX_STACKS],
    branch_hits: [const { AtomicU64::new(0) }; MAX_STACKS],
};
static END_FLAGS: Mutex<Vec<u32>> = Mutex::new(Vec::new()); // AI [162]
static END_ORPHANS: Mutex<Vec<u32>> = Mutex::new(Vec::new()); // AI [162]
fn dram_read_word(dram: &[u32], addr: usize) -> u32 {
    assert!(
        addr & 0x3 == 0,
        "DRAM Word LOADS CAN'T BE UNALIGNED (addr = 0x{:X} / {})",
        addr,
        addr
    );
    dram[dram_word_index(addr)]
}
fn dram_store_byte(dram: &mut [u32], addr: usize, value: u32) {
    let idx = dram_word_index(addr);
    let off = dram_byte_offset(addr);
    let mask = !(0xFF << (off * 8));
    dram[idx] = (dram[idx] & mask) | ((value & 0xFF) << (off * 8));
}
fn dram_store_half(dram: &mut [u32], addr: usize, value: u32) {
    assert!(
        addr & 0x1 == 0,
        "DRAM Half STORES CAN'T BE UNALIGNED (addr = 0x{:X} / {})",
        addr,
        addr
    );
    let idx = dram_word_index(addr);
    let off = addr & 0x2;
    let mask = !(0xFFFF << (off * 8));
    dram[idx] = (dram[idx] & mask) | ((value & 0xFFFF) << (off * 8));
}
// Firmware windows. The firmware addresses its data as 8 windows of 2 GiB: window l = full addresses [l * 2 GiB, (l + 1) * 2 GiB).

/// Start address of firmware window `l`.
fn window_base(l: usize) -> usize {
    l * FW_WINDOW_BYTES
}

/// True if stack `stack_num` holds firmware window `l`.
fn hosts(stack_num: usize, l: usize) -> bool {
    phys_stack(window_base(l)) == stack_num
}

/// Byte offset of window `l` inside the DRAM of the stack that holds it.
fn woff(l: usize) -> usize {
    phys_off(window_base(l))
}

/// Window `l` as a slice of its stack's DRAM words.
fn lwin(stacks: &[Stack], l: usize) -> &[u32] {
    let first_word = woff(l) / 4;
    &stacks[phys_stack(window_base(l))].dram_stack[first_word..first_word + FW_WINDOW_BYTES / 4]
}

/// Window `l` as a mutable slice of its stack's DRAM words.
fn lwin_mut(stacks: &mut [Stack], l: usize) -> &mut [u32] {
    let first_word = woff(l) / 4;
    &mut stacks[phys_stack(window_base(l))].dram_stack[first_word..first_word + FW_WINDOW_BYTES / 4]
}
fn dram_store_word(dram: &mut [u32], addr: usize, value: u32) {
    assert!(
        addr & 0x3 == 0,
        "DRAM Word STORES CAN'T BE UNALIGNED (addr = 0x{:X} / {})",
        addr,
        addr
    );
    dram[dram_word_index(addr)] = value;
}
fn dram_atomic_add(dram: &mut [u32], addr: usize, value: u32) -> u32 {
    assert!(
        addr & 0x3 == 0,
        "DRAM Word ATOMIC ADD CAN'T BE UNALIGNED (addr = 0x{:X} / {})",
        addr,
        addr
    );
    let idx = dram_word_index(addr);
    let old = dram[idx];
    dram[idx] = old.wrapping_add(value);
    old
}
#[derive(Clone)]
pub struct CoreLog {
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
    dram_bytes_read_close: usize,
    dram_bytes_read_far: usize,
    dram_bytes_wrote_close: usize,
    dram_bytes_wrote_far: usize,
    flits_sent: usize,
    flits_received: usize,
    flit_sent_manhattan_distance_traversed: usize,
    flit_received_manhattan_distance_traversed: usize,
    pub auto_rejects: usize,
}
#[derive(Clone)]
struct StackLog {
    core_logs: Vec<Vec<Option<CoreLog>>>,
    local_read: usize,
    local_write: usize,
    foreign_read: usize,
    foreign_write: usize,
    stack_id: usize,
}
fn service_far_dram_request(
    dram_stack: &mut Vec<u32>,
    mem: &mut memory::MemSystem, // AI [128]: the value is still computed here; the timing comes from the memory model
    request: LongDramRequest,
    now: u64,
) -> (usize, usize) {
    let modified_address = phys_off(request.address);
    let (read, written, response_load) = match request.op {
        Operation::StoreByteDram => {
            dram_store_byte(dram_stack, modified_address, request.value_to_write);
            (0, 1, None)
        }
        Operation::StoreHalfDram => {
            dram_store_half(dram_stack, modified_address, request.value_to_write);
            (0, 2, None)
        }
        Operation::StoreWordDram => {
            let old_w = dram_stack[modified_address / 4]; // AI debug [174]
            dram_store_word(dram_stack, modified_address, request.value_to_write);
            if let Some(q) = mem.qdbg.as_mut() { q.note(&dram_stack[..], modified_address, now, request.core_id, (request.register_index / REGS_PER_CONTEXT) as u8, request.dbg_pc, request.value_to_write, old_w, true, true); } // AI debug [174]
            (0, 4, None)
        }
        Operation::AtomicAddDram => {
            let old_value = dram_atomic_add(dram_stack, modified_address, request.value_to_write);
            if let Some(q) = mem.qdbg.as_mut() { q.note(&dram_stack[..], modified_address, now, request.core_id, (request.register_index / REGS_PER_CONTEXT) as u8, request.dbg_pc, request.value_to_write, old_value, false, true); } // AI debug [174]
            (4, 4, Some(old_value))
        }
        Operation::ReadSignedByteDram => (
            1,
            0,
            Some(dram_read_signed_byte(dram_stack, modified_address)),
        ),
        Operation::ReadUnsignedByteDram => (
            1,
            0,
            Some(dram_read_unsigned_byte(dram_stack, modified_address)),
        ),
        Operation::ReadSignedHalfDram => (
            2,
            0,
            Some(dram_read_signed_half(dram_stack, modified_address)),
        ),
        Operation::ReadUnsignedHalfDram => (
            2,
            0,
            Some(dram_read_unsigned_half(dram_stack, modified_address)),
        ),
        Operation::ReadWordDram => (4, 0, Some(dram_read_word(dram_stack, modified_address))),
        _ => {
            panic!("Unsupported DRAM Operation!")
        }
    };
    // AI [128]: the reply (if any) is sent back by the stack loop once the memory model completes the request
    let kind = match request.op {
        Operation::StoreByteDram | Operation::StoreHalfDram | Operation::StoreWordDram => memory::MemKind::Write,
        Operation::AtomicAddDram => memory::MemKind::Atomic,
        _ => memory::MemKind::Read,
    };
    let reply = response_load.map(|v| memory::Reply { origin_stack: request.origin_stack, core_id: request.core_id, register_index: request.register_index, value: v });
    mem.submit_far(request.origin_stack, memory::MemReq { arrival: now, addr: modified_address, kind, reply }); // ejected from this stack's router this cycle (AI [361]: + origin, for the cache arbiter)
    (read as usize, written as usize)
}

#[derive(Copy, Clone, Eq, Hash, PartialEq)]
enum Metric {
    UpUtil,
    UpCong,
    DownUtil,
    DownCong,
    LeftUtil,
    LeftCong,
    RightUtil,
    RightCong,
    MailboxCong,
    CoreBusy,
}

fn metric_name(m: Metric) -> &'static str {
    match m {
        Metric::UpUtil => "up_noc_util",
        Metric::UpCong => "up_noc_congestion",
        Metric::DownUtil => "down_noc_util",
        Metric::DownCong => "down_noc_congestion",
        Metric::LeftUtil => "left_noc_util",
        Metric::LeftCong => "left_noc_congestion",
        Metric::RightUtil => "right_noc_util",
        Metric::RightCong => "right_noc_congestion",
        Metric::MailboxCong => "mailbox_congestion",
        Metric::CoreBusy => "core_busy",
    }
}

fn series_for_metric<'a>(cl: &'a CoreLog, m: Metric) -> &'a [usize] {
    match m {
        Metric::UpUtil => &cl.up_noc_util,
        Metric::UpCong => &cl.up_noc_congestion,
        Metric::DownUtil => &cl.down_noc_util,
        Metric::DownCong => &cl.down_noc_congestion,
        Metric::LeftUtil => &cl.left_noc_util,
        Metric::LeftCong => &cl.left_noc_congestion,
        Metric::RightUtil => &cl.right_noc_util,
        Metric::RightCong => &cl.right_noc_congestion,
        Metric::MailboxCong => &cl.mailbox_congestion,
        Metric::CoreBusy => &cl.core_busy,
    }
}

fn dump_logs_for_viz(
    log_vec: &[StackLog],
    out_dir: &str,
    cores_in_x: usize,
    cores_in_y: usize,
    cores_in_x_stack: usize,
    cores_in_y_stack: usize,
) -> Result<(), Box<dyn std::error::Error>> {
    create_dir_all(out_dir)?;

    let stacks_per_row = cores_in_x_stack;
    let stack_x_dim = cores_in_x;
    let stack_y_dim = cores_in_y;

    let total_x = stacks_per_row * stack_x_dim;
    let total_y = cores_in_y_stack * stack_y_dim;

    // Metrics you want as videos
    let metrics = [
        Metric::UpUtil,
        Metric::UpCong,
        Metric::DownUtil,
        Metric::DownCong,
        Metric::LeftUtil,
        Metric::LeftCong,
        Metric::RightUtil,
        Metric::RightCong,
        Metric::MailboxCong,
        Metric::CoreBusy,
    ];

    // Find max T per metric across all cores (normalize lengths)
    let mut max_t = std::collections::HashMap::<Metric, usize>::new();
    for &m in &metrics {
        let mut t = 0usize;
        for s in log_vec {
            for row in &s.core_logs {
                for cell in row {
                    if let Some(cl) = cell.as_ref() {
                        t = t.max(series_for_metric(cl, m).len());
                    }
                }
            }
        }
        max_t.insert(m, t);
    }

    // Write scalar heatmaps (bytes read/write close/far, flits sent/recv)
    let mut bytes_read_close = Array2::<u64>::zeros((total_y, total_x));
    let mut bytes_read_far = Array2::<u64>::zeros((total_y, total_x));
    let mut bytes_wrote_close = Array2::<u64>::zeros((total_y, total_x));
    let mut bytes_wrote_far = Array2::<u64>::zeros((total_y, total_x));
    let mut flits_sent = Array2::<u64>::zeros((total_y, total_x));
    let mut flits_recv = Array2::<u64>::zeros((total_y, total_x));
    let mut flits_sent_manhattan = Array2::<u64>::zeros((total_y, total_x));
    let mut flits_recv_manhattan = Array2::<u64>::zeros((total_y, total_x));
    let mut auto_rejects = Array2::<u64>::zeros((total_y, total_x));
    // Also per-stack totals CSV
    {
        let mut w = csv::Writer::from_path(format!("{}/stack_totals.csv", out_dir))?;
        w.write_record([
            "stack_id",
            "local_read",
            "local_write",
            "foreign_read",
            "foreign_write",
        ])?;
        for s in log_vec {
            w.write_record([
                s.stack_id.to_string(),
                s.local_read.to_string(),
                s.local_write.to_string(),
                s.foreign_read.to_string(),
                s.foreign_write.to_string(),
            ])?;
        }
        w.flush()?;
    }

    // Fill scalar maps + build & write time-series tensors
    for &m in &metrics {
        let t = *max_t.get(&m).unwrap();
        let mut tensor = Array3::<u32>::zeros((t.max(1), total_y, total_x)); // [T,Y,X]
        // note: t could be 0 if nothing logged; keep shape non-empty

        for s in log_vec {
            let stack_x = s.stack_id % cores_in_x_stack;
            let stack_y = s.stack_id / cores_in_x_stack;

            for (i, row) in s.core_logs.iter().enumerate() {
                for (j, cell) in row.iter().enumerate() {
                    let Some(cl) = cell.as_ref() else {
                        continue;
                    };

                    let gx = stack_x * stack_x_dim + j;
                    let gy = stack_y * stack_y_dim + i;

                    // Scalar maps
                    bytes_read_close[(gy, gx)] = cl.dram_bytes_read_close as u64;
                    bytes_read_far[(gy, gx)] = cl.dram_bytes_read_far as u64;
                    bytes_wrote_close[(gy, gx)] = cl.dram_bytes_wrote_close as u64;
                    bytes_wrote_far[(gy, gx)] = cl.dram_bytes_wrote_far as u64;
                    flits_sent[(gy, gx)] = cl.flits_sent as u64;
                    flits_recv[(gy, gx)] = cl.flits_received as u64;
                    flits_sent_manhattan[(gy, gx)] =
                        cl.flit_sent_manhattan_distance_traversed as u64;
                    flits_recv_manhattan[(gy, gx)] =
                        cl.flit_received_manhattan_distance_traversed as u64;
                    auto_rejects[(gy, gx)] = cl.auto_rejects as u64;
                    // Time series tensor, padded with last value
                    let series = series_for_metric(cl, m);
                    if series.is_empty() {
                        continue;
                    }
                    let last = *series.last().unwrap() as u32;
                    for ti in 0..t {
                        let v = if ti < series.len() {
                            series[ti] as u32
                        } else {
                            last
                        };
                        tensor[(ti, gy, gx)] = v;
                    }
                }
            }
        }

        write_npy(format!("{}/{}.npy", out_dir, metric_name(m)), &tensor)?;
    }

    // Write scalar maps
    write_npy(
        format!("{}/bytes_read_close.npy", out_dir),
        &bytes_read_close,
    )?;
    write_npy(format!("{}/bytes_read_far.npy", out_dir), &bytes_read_far)?;
    write_npy(
        format!("{}/bytes_wrote_close.npy", out_dir),
        &bytes_wrote_close,
    )?;
    write_npy(format!("{}/bytes_wrote_far.npy", out_dir), &bytes_wrote_far)?;
    write_npy(format!("{}/flits_sent.npy", out_dir), &flits_sent)?;
    write_npy(format!("{}/flits_received.npy", out_dir), &flits_recv)?;
    write_npy(
        format!("{}/flits_sent_manhattan.npy", out_dir),
        &flits_sent_manhattan,
    )?;
    write_npy(
        format!("{}/flits_received_manhattan.npy", out_dir),
        &flits_recv_manhattan,
    )?;
    write_npy(format!("{}/auto_rejects.npy", out_dir), &auto_rejects)?;
    println!("TOTAL ROUTER AUTO-REJECTS: {}", auto_rejects.sum());
    println!("WROTE ALL LOGS");
    Ok(())
}
use std::fs::File;
use std::io::{BufRead, BufReader, Write};

fn read_placements(path: String) -> io::Result<Vec<(u32, u32, u32)>> {
    let file = File::open(path)?;
    let reader = BufReader::new(file);

    let mut result = Vec::new();

    for (i, line) in reader.lines().enumerate() {
        let line = line?;

        // Skip header
        if i == 0 {
            continue;
        }

        let parts: Vec<&str> = line.split(',').collect();
        if parts.len() < 3 {
            continue; // skip malformed lines
        }

        let x = parts[0].parse::<u32>().unwrap();
        let y = parts[1].parse::<u32>().unwrap();
        let node_id = parts[2].parse::<u32>().unwrap();

        result.push((x, y, node_id));
    }

    Ok(result)
}

// AI [67]: stall detector. Stack 0 sets STOP_AT when traversals stop moving; every stack thread ends (and dumps) at that cycle.
static STOP_AT: AtomicU64 = AtomicU64::new(u64::MAX);

// Firmware listings (branch_core_code.txt / leaf_core_code.txt), embedded at compile time so they always match the images in
// auto_gen_code.rs. Each instruction line reads "0xWORD, //PC = 0xADDR, line: <source>".
const BRANCH_LISTING: &str = include_str!("../../assembler/rust_assembler_mimd/src/branch_core_code.txt");
const LEAF_LISTING: &str = include_str!("../../assembler/rust_assembler_mimd/src/leaf_core_code.txt");

/// PC of the first instruction in `listing` whose source text contains `pat` (0 if none).
fn listing_pc_of(listing: &str, pat: &str) -> u16 {
    for line in listing.lines() {
        if let (Some(p), Some(q)) = (line.find("PC = 0x"), line.find("line:")) {
            if line[q..].contains(pat) {
                return u32::from_str_radix(&line[p + 7..p + 15], 16).unwrap_or(0) as u16;
            }
        }
    }
    0
}

/// SRAM address of data label `name`, from the first instruction in `listing` that names it as its immediate (lw / sw / add with a
/// label keep the address in the top 16 bits of the instruction word). 0 if not found.
fn listing_label_addr(listing: &str, name: &str) -> u16 {
    let key = format!(", {}", name);
    for line in listing.lines() {
        let Some(pos) = line.find("line:") else { continue };
        let src = &line[pos..];
        if !src.contains(&key) || src.contains("#AI[64]") {
            continue;
        }
        let word = line.trim_start().trim_start_matches("0x").split(',').next().unwrap_or("");
        if let Ok(w) = u32::from_str_radix(word, 16) {
            return (w >> 16) as u16;
        }
    }
    0
}

/// AI [365]: source text of the instruction at `pc` in `listing` ("" if none).
fn listing_src_at(listing: &str, pc: u16) -> &str {
    let key = format!("PC = 0x{:08X}", pc);
    for line in listing.lines() {
        if line.contains(&key) {
            if let Some(q) = line.find("line:") {
                return &line[q + 5..];
            }
        }
    }
    ""
}

fn branch_pc_of(pat: &str) -> u16 { listing_pc_of(BRANCH_LISTING, pat) }
fn leaf_pc_of(pat: &str) -> u16 { listing_pc_of(LEAF_LISTING, pat) }
fn branch_label_addr(name: &str) -> u16 { listing_label_addr(BRANCH_LISTING, name) }
fn leaf_label_addr(name: &str) -> u16 { listing_label_addr(LEAF_LISTING, name) }

/// Firmware SRAM labels and instruction PCs the stack threads read in their periodic and end-of-run dumps. Looked up once
/// before the threads start (a lookup scans the listing text), then copied into each thread.
#[derive(Clone, Copy)]
struct FwLabels {
    // branch image data
    br_ray_array: u16,
    br_local_ray_queue: u16,
    br_tile_is_active: u16,
    br_grab_from_tile: u16, // GRAB_FROM_TILE_ATOMADDER (the tile gate)
    br_tile_data_count: u16,
    br_rays_spawned_from_tile: u16,
    br_rays_forwarded_from_tile: u16,
    br_geo_end: u16,
    // leaf image data
    lf_ray_array: u16,
    lf_ray_queue_cnt: u16,
    // instruction PCs used by the end-of-run PC histograms
    br_pool_slot_pc: u16,  // first instruction of ENSURE_RAY_POOL_SLOT_READY
    br_peek_pc: u16,       // count peek of the test-and-test-and-set
    lf_peek_pc: u16,
    br_peek66_pc: u16,     // [66] peek-first
    lf_peek66_pc: u16,
    br_send_pcs: (u16, u16), // ray send loop: sendflit, loop branch
    lf_send_pcs: (u16, u16), // the two ray sendflits
    // triangle-hit instructions counted in StackStats (leaf_hits / branch_hits on the INFLIGHT line)
    leaf_hit_pc: u16,   // AI [85]
    branch_hit_pc: u16,
    // AI [365]: busy-ring counters (BUSYRING, DRAEM_MONITOR=1); 0 = not found in this firmware (BUSYRING off)
    br_grow_gate_pc: u16,    // branch NL_GROW_POST: lw_d r11, r10, 8 (count of the ring the growth post would go to)
    br_grow_gate_br_pc: u16, //   bne r11, r14, NL_UNREG right after it (taken = growth blocked: entries waiting there)
    pk_roll_pcs: [u16; 2],   // [leaf, branch] NL_PK_NEXT 1/3 roll: bgt r10, r12, NL_PK_LOOP (taken = look at the other 7 rings)
}

impl FwLabels {
    fn resolve() -> Self {
        FwLabels {
            br_ray_array: branch_label_addr("RAY_ARRAY"),
            br_local_ray_queue: branch_label_addr("LOCAL_RAY_QUEUE"),
            br_tile_is_active: branch_label_addr("TILE_IS_ACTIVE"),
            br_grab_from_tile: branch_label_addr("GRAB_FROM_TILE_ATOMADDER"),
            br_tile_data_count: branch_label_addr("TILE_DATA_COUNT"),
            br_rays_spawned_from_tile: branch_label_addr("RAYS_SPAWNED_FROM_TILE"),
            br_rays_forwarded_from_tile: branch_label_addr("RAYS_FORWARDED_OUT_FROM_TILE"),
            br_geo_end: branch_label_addr("BR_GEO_END"),
            lf_ray_array: leaf_label_addr("RAY_ARRAY"),
            lf_ray_queue_cnt: leaf_label_addr("RAY_QUEUE_CNT"),
            br_pool_slot_pc: branch_pc_of("lbu_d r3, r2, 43"),
            br_peek_pc: branch_pc_of("peek the count first (test-and-test-and-set)"),
            lf_peek_pc: leaf_pc_of("peek the count first (test-and-test-and-set)"),
            br_peek66_pc: branch_pc_of("AI fix [66]: peek first"),
            lf_peek66_pc: leaf_pc_of("AI fix [66]: peek first"),
            br_send_pcs: (branch_pc_of("sendflit r12, r6, 32"), branch_pc_of("bgt r11, r14, RAY_SEND_LOOP")),
            lf_send_pcs: (leaf_pc_of("sendflit r6, r11"), leaf_pc_of("sendflit r7, r9")),
            leaf_hit_pc: leaf_pc_of("sw r6, r0, 56"),
            branch_hit_pc: branch_pc_of("lw r3, TRIANGLE_ARRAY_HIGH"),
            br_grow_gate_pc: 0,
            br_grow_gate_br_pc: 0,
            pk_roll_pcs: [0, 0],
        }
        .with_busy_ring_pcs()
    }

    /// AI [365]: the busy-ring PCs. Each is checked against its listing line; if the firmware does not have them (before [364]),
    /// they stay 0 and the BUSYRING report is off.
    fn with_busy_ring_pcs(mut self) -> Self {
        let j = branch_pc_of("spawners grow at the rate idle cores actually move");
        let rl = leaf_pc_of("bgt r10, r12, NL_PK_LOOP");
        let rb = branch_pc_of("bgt r10, r12, NL_PK_LOOP");
        let ok = j != 0
            && rl != 0
            && rb != 0
            && listing_src_at(BRANCH_LISTING, j + 4).contains("lw_d r11, r10, 8")
            && listing_src_at(BRANCH_LISTING, j + 8).contains("bne r11, r14, NL_UNREG");
        if ok {
            self.br_grow_gate_pc = j + 4;
            self.br_grow_gate_br_pc = j + 8;
            self.pk_roll_pcs = [rl, rb];
        }
        println!("BUSYRING_PCS gate {:04X} gate_bne {:04X} roll leaf {:04X} branch {:04X}{}", self.br_grow_gate_pc, self.br_grow_gate_br_pc, self.pk_roll_pcs[0], self.pk_roll_pcs[1], if ok { "" } else { " (not found: BUSYRING off)" });
        self
    }
}

fn node_id_lists(path: String) -> io::Result<Vec<(u32, u32, u32, u32)>> {
    let file = File::open(path)?;
    let reader = BufReader::new(file);

    let mut result = Vec::new();

    for (i, line) in reader.lines().enumerate() {
        let line = line?;
        if i == 0 {
            continue;
        }

        let parts: Vec<&str> = line.split(',').collect();
        if parts.len() < 5 {
            continue;
        }

        let kind = parts[3];
        if kind == "empty" || kind.ends_with("_dup") {
            continue;
        }

        let Ok(node_id) = parts[2].parse::<u32>() else {
            continue;
        };
        let x = parts[0].parse::<u32>().unwrap();
        let y = parts[1].parse::<u32>().unwrap();
        let is_branch = if kind.contains("branch") { 1u32 } else { 0u32 };

        result.push((x, y, node_id, is_branch));
    }

    Ok(result)
}

use std::fs::read_to_string;
/// AI [169b]: read an input file, retrying on failure and printing the real error each time (D1's first start failed reading
///   scene.txt and the old or_else reported only the src/ fallback's "path not found"). Up to 6 tries, 10 s apart.
fn read_retry<P: AsRef<Path>>(path: P) -> String {
    let p = path.as_ref();
    let mut last = None;
    for attempt in 1..=6 {
        match read_to_string(p) {
            Ok(t) => return t,
            Err(e) => { println!("READ RETRY {} attempt {}: {} ({:?})", p.display(), attempt, e, e.kind()); last = Some(e); }
        }
        std::thread::sleep(std::time::Duration::from_secs(10));
    }
    panic!("could not read {}: {:?}", p.display(), last);
}
/// AI [169b]: `name` in the working directory, else src/`name` (as before), with read_retry on the one that exists.
fn read_input(name: &str) -> String {
    let p = Path::new(name);
    if p.exists() { read_retry(p) } else { read_retry(Path::new("src").join(name)) }
}

pub struct Triangle {
    pub red: f32,
    pub green: f32,
    pub blue: f32,
    pub roughness: f32,
    pub metallic: f32,
    pub x_norm: f32,
    pub y_norm: f32,
    pub z_norm: f32,
}

/// AI [213] (Alex): unit geometric normal of a BVH triangle (falls back to +z for a degenerate one, which no ray can hit).
fn bvh_tri_normal(t: &parse_bvh::Triangle) -> [f32; 3] {
    let (e1x, e1y, e1z) = (t.v1.x - t.v0.x, t.v1.y - t.v0.y, t.v1.z - t.v0.z);
    let (e2x, e2y, e2z) = (t.v2.x - t.v0.x, t.v2.y - t.v0.y, t.v2.z - t.v0.z);
    let nx = e1y * e2z - e1z * e2y;
    let ny = e1z * e2x - e1x * e2z;
    let nz = e1x * e2y - e1y * e2x;
    let len = (nx * nx + ny * ny + nz * nz).sqrt();
    if !(len > 0.0) || !len.is_finite() { return [0.0, 0.0, 1.0]; }
    [nx / len, ny / len, nz / len]
}

/// Material and unit normal of every triangle in scene.txt. After a header line, each line holds 14 numbers:
/// v0 x y z, v1 x y z, v2 x y z, red, green, blue, roughness, metallic.
pub fn load_triangles() -> Vec<Triangle> {
    let text = read_input("scene.txt");

    let mut lines = text.lines();
    lines.next(); // skip header

    lines
        .map(|line| {
            let n: Vec<f32> = line
                .split_ascii_whitespace()
                .map(|s| s.parse().unwrap())
                .collect();

            // normal = (v1 - v0) x (v2 - v0), normalized (a degenerate triangle gives NaN; not guarded here)
            let (e1x, e1y, e1z) = (n[3] - n[0], n[4] - n[1], n[5] - n[2]);
            let (e2x, e2y, e2z) = (n[6] - n[0], n[7] - n[1], n[8] - n[2]);
            let nx = e1y * e2z - e1z * e2y;
            let ny = e1z * e2x - e1x * e2z;
            let nz = e1x * e2y - e1y * e2x;
            let len = (nx * nx + ny * ny + nz * nz).sqrt();

            Triangle {
                red: n[9],
                green: n[10],
                blue: n[11],
                roughness: n[12],
                metallic: n[13],
                x_norm: nx / len,
                y_norm: ny / len,
                z_norm: nz / len,
            }
        })
        .collect()
}

pub struct BvhNode {
    pub min_x: f32,
    pub min_y: f32,
    pub min_z: f32,
    pub max_x: f32,
    pub max_y: f32,
    pub max_z: f32,
    pub left_first: u32,
    pub tri_count: u32,
    pub parent: u32,
}

pub fn load_bvh_nodes() -> Vec<BvhNode> {
    let text = read_input("bvh_nodes.txt");

    let mut lines = text.lines();
    lines.next(); // skip header

    let mut nodes: Vec<BvhNode> = lines
        .map(|line| {
            let p: Vec<&str> = line.split_ascii_whitespace().collect();
            BvhNode {
                min_x: p[1].parse().unwrap(),
                min_y: p[2].parse().unwrap(),
                min_z: p[3].parse().unwrap(),
                max_x: p[4].parse().unwrap(),
                max_y: p[5].parse().unwrap(),
                max_z: p[6].parse().unwrap(),
                left_first: p[7].parse().unwrap(),
                tri_count: p[8].parse().unwrap(),
                parent: u32::MAX,
            }
        })
        .collect();

    // BFS from root, filling in parent pointers.
    let mut queue: VecDeque<u32> = VecDeque::new();
    queue.push_back(0);
    nodes[0].parent = 0; // root is its own parent (sentinel)

    while let Some(idx) = queue.pop_front() {
        let n = &nodes[idx as usize];
        if n.tri_count == 0 {
            // branch: children are at left_first and left_first + 1
            let left = n.left_first;
            let right = n.left_first + 1;
            nodes[left as usize].parent = idx;
            nodes[right as usize].parent = idx;
            queue.push_back(left);
            queue.push_back(right);
        }
        // leaf: tri_count > 0, no children to enqueue
    }
    nodes
}

const WELD_EPSILON: f32 = 1e-4;

#[derive(Debug, Clone)]
struct BvhLeaf {
    first_tri: usize,
    tri_count: usize,
}
// A triangle is three vertices, each with x/y/z -> 9 floats.
type TriangleVertices = [f32; 9];

fn walk(
    node_id: usize,
    nodes: &Vec<BvhNode>,
    leaves: &Vec<BvhLeaf>,
    triangles: &[TriangleVertices],
    out: &mut Vec<TriangleVertices>,
) {
    let node = &nodes[node_id];

    if node.tri_count > 0 {
        let leaf_id = node.left_first as usize;
        let leaf = &leaves[leaf_id];
        let tri_id = leaf.first_tri;
        let tri_count = leaf.tri_count;
        out.extend_from_slice(&triangles[tri_id..tri_id + tri_count]);
        return;
    }

    let left = node.left_first;
    let right = node.left_first + 1;
    walk(left as usize, nodes, leaves, triangles, out);
    walk(right as usize, nodes, leaves, triangles, out);
}

/// Build an indexed mesh for the subtree rooted at `node_id`.
///
/// - Walks all descendant leaves left-to-right (same order as `walk`).
/// - Dedupes vertices by quantizing to WELD_EPSILON.
/// - Emits 3 indices per triangle in traversal order.
fn indexed_mesh_for_node_partitioner(
    node_id: usize,
    nodes: &[parse_bvh::Node],
    triangles: &[parse_bvh::Triangle],
) -> (Vec<(u32, u16, u16, u16)>, Vec<[f32; 3]>, Vec<(usize, u32)>) {
    // AI: also returns (bvh_leaf_node_index, byte offset of its first record in the index list) for each BVH leaf,
    // and index records now carry the global (bvh_triangles.txt order) triangle id instead of the local position.
    // Walk the subtree, gathering triangles in DFS order and deduping
    // vertices the SAME way the partitioner does.
    let mut vertex_map: HashMap<parse_bvh::QPoint, u16> = HashMap::new();
    let mut vertices: Vec<[f32; 3]> = Vec::new();
    let mut indices: Vec<(u32, u16, u16, u16)> = Vec::new();
    let mut leaf_offsets: Vec<(usize, u32)> = Vec::new();

    // Index of vertex p in `verts`, adding it if this (snapped) position is new.
    fn intern(
        p: parse_bvh::Point,
        map: &mut HashMap<parse_bvh::QPoint, u16>,
        verts: &mut Vec<[f32; 3]>,
    ) -> u16 {
        let key = parse_bvh::snap(p);
        if let Some(&i) = map.get(&key) {
            return i;
        }
        let i: u16 = verts.len().try_into().expect("vertex index exceeds u16");
        verts.push([p.x, p.y, p.z]);
        map.insert(key, i);
        i
    }

    // Depth-first, left child first, over the subtree at `idx`. At each leaf: note where its records start in the index list
    // (12 bytes per record), then append one record per triangle (global triangle id, 3 vertex indices).
    fn walk(
        idx: usize,
        nodes: &[parse_bvh::Node],
        triangles: &[parse_bvh::Triangle],
        vertex_map: &mut HashMap<parse_bvh::QPoint, u16>,
        vertices: &mut Vec<[f32; 3]>,
        indices: &mut Vec<(u32, u16, u16, u16)>,
        leaf_offsets: &mut Vec<(usize, u32)>,
    ) {
        let n = &nodes[idx];
        if n.is_leaf {
            leaf_offsets.push((n.index, (indices.len() * 12) as u32));
            for i in n.first_tri..n.first_tri + n.tri_count {
                let t = &triangles[i];
                let v0 = intern(t.v0, vertex_map, vertices);
                let v1 = intern(t.v1, vertex_map, vertices);
                let v2 = intern(t.v2, vertex_map, vertices);
                indices.push((i as u32, v0, v1, v2));
            }
            return;
        }
        walk(n.left_child, nodes, triangles, vertex_map, vertices, indices, leaf_offsets);
        walk(n.right_child, nodes, triangles, vertex_map, vertices, indices, leaf_offsets);
    }

    walk(node_id, nodes, triangles, &mut vertex_map, &mut vertices, &mut indices, &mut leaf_offsets);

    if monitor_enabled() { // one line per partitioned node at startup
        println!("node {}: tris={} unique_vertices={}", node_id, indices.len(), vertices.len());
    }

    (indices, vertices, leaf_offsets)
}

fn walk_direct(
    node_id: usize,
    nodes: &Vec<BvhNode>,
    triangles: &[TriangleVertices],
    out: &mut Vec<TriangleVertices>,
) {
    let node = &nodes[node_id];

    if node.tri_count > 0 {
        // Leaf: left_first is the direct triangle offset.
        let tri_id = node.left_first as usize;
        let tri_count = node.tri_count as usize;
        out.extend_from_slice(&triangles[tri_id..tri_id + tri_count]);
        return;
    }

    let left = node.left_first as usize;
    walk_direct(left, nodes, triangles, out);
    walk_direct(left + 1, nodes, triangles, out);
}
use std::fs;

fn parse_bvh_nodes(path: &str) -> Vec<BvhNode> {
    let content = read_retry(path);
    let mut nodes = Vec::new();

    for (line_no, line) in content.lines().enumerate() {
        if line.starts_with('#') || line.trim().is_empty() {
            continue;
        }
        // Format (8 fields, position-indexed; node_id is the line index):
        //   min.x min.y min.z  max.x max.y max.z  left_first  tri_count
        //   [0]   [1]   [2]    [3]   [4]   [5]    [6]         [7]
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() < 8 {
            panic!(
                "bvh_nodes.txt line {}: expected 8 fields, got {}",
                line_no,
                parts.len()
            );
        }

        nodes.push(BvhNode {
            min_x: parts[1].parse().unwrap(),
            min_y: parts[2].parse().unwrap(),
            min_z: parts[3].parse().unwrap(),
            max_x: parts[4].parse().unwrap(),
            max_y: parts[5].parse().unwrap(),
            max_z: parts[6].parse().unwrap(),
            left_first: parts[7].parse().unwrap(),
            tri_count: parts[8].parse().unwrap(),
            parent: 0, // filled in below
        });
    }

    // ---- Backfill parent pointers ----
    // For every internal node (tri_count == 0), its two children are at
    // left_first and left_first+1. Mark each child's parent as that node.
    // Root's parent stays 0 (or you can use u32::MAX as a sentinel — see note).
    let n = nodes.len();
    for i in 0..n {
        if nodes[i].tri_count == 0 {
            let l = nodes[i].left_first as usize;
            let r = l + 1;
            if l < n {
                nodes[l].parent = i as u32;
            }
            if r < n {
                nodes[r].parent = i as u32;
            }
        }
    }

    nodes
}

fn parse_bvh_leaves(path: &str) -> Vec<BvhLeaf> {
    let content = read_retry(path);

    // The leaf file is sparse: it has lines like "13 27 5", "15 24 1", etc.
    // The first column is the leaf_id, which can have gaps. We need a Vec
    // indexed by leaf_id, so we size it to (max_id + 1) and fill the rest
    // with zero entries that will never be looked up.
    let mut entries: Vec<(usize, BvhLeaf)> = Vec::new();
    let mut max_id: usize = 0;

    for (line_no, line) in content.lines().enumerate() {
        if line.starts_with('#') || line.trim().is_empty() {
            continue;
        }
        // Format: leaf_id  first_tri  tri_count
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() < 3 {
            panic!(
                "bvh_leaves.txt line {}: expected 3 fields, got {}",
                line_no,
                parts.len()
            );
        }
        let leaf_id: usize = parts[0].parse().unwrap();
        let first_tri: usize = parts[1].parse().unwrap();
        let tri_count: usize = parts[2].parse().unwrap();

        if leaf_id > max_id {
            max_id = leaf_id;
        }
        entries.push((
            leaf_id,
            BvhLeaf {
                first_tri,
                tri_count,
            },
        ));
    }

    let mut leaves: Vec<BvhLeaf> = vec![
        BvhLeaf {
            first_tri: 0,
            tri_count: 0
        };
        max_id + 1
    ];
    for (id, leaf) in entries {
        leaves[id] = leaf;
    }
    leaves
}

fn parse_triangles(path: &str) -> Vec<TriangleVertices> {
    let content = read_retry(path);
    let mut tris = Vec::new();

    for (line_no, line) in content.lines().enumerate() {
        if line.starts_with('#') || line.trim().is_empty() {
            continue;
        }
        // Format: 9 floats (v0.xyz, v1.xyz, v2.xyz). No leading id column —
        // the triangle's index is just its position in the file.
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() < 9 {
            panic!(
                "bvh_triangles.txt line {}: expected 9 fields, got {}",
                line_no,
                parts.len()
            );
        }
        let mut vals = [0f32; 9];
        for i in 0..9 {
            vals[i] = parts[i].parse().unwrap();
        }
        tris.push(vals);
    }
    tris
}


fn count_branch_subtree(
    nodes: &[BvhNode],
    start: usize,
    node_id_map: &HashMap<u32, (usize, u32)>
) -> usize {  
    let mut count = 0;
    let mut stack = vec![0];
    while let Some(idx) = stack.pop() {
        count += 1;
        let l = nodes[idx].left_first as usize;
        let r = l + 1;
        let a = node_id_map.get(&(idx as u32));
        if let Some(b) = a{
            if idx == start {
                stack.push(l);
                stack.push(r);
            }
            continue;
        }
        if nodes[idx].tri_count != 0{
            if monitor_enabled() {
                println!("Happened with origin {}", start); // a BVH leaf inside branch node `start`'s own subtree
            }
            continue;
        }
        stack.push(l);
        stack.push(r);

    }
    count
}



fn max_depth(nodes: &[BvhNode], index: usize) -> usize {
    if nodes[index].tri_count != 0 {
        return 1;
    }
    let l = nodes[index].left_first as usize;
    let r = l + 1;
    1 + max_depth(nodes, l).max(max_depth(nodes, r))
}


fn find_depth(nodes: &[BvhNode], index: usize) -> usize {
    let mut id = index;
    let mut height = 0;
    while id != 0{
        id = nodes[id].parent as usize;
        height += 1;
    }
    height
}

// ============================================================================================================================
// Firmware data layout: byte offsets of the firmware's DRAM data inside its 2 GiB windows (window_base / woff). Each must match
// the firmware .data word of the same name.
// ============================================================================================================================

// window 0 (stack 0)
const BRANCH_IMAGE_LOW: usize = 400; // branch image, downloaded by initialize_core at boot
const BOOT_TABLE_LOW: usize = 20_000; // per core: (queue index, is_branch << 31 | node id); bit 30 = rebooted as a clone
const INV_SQRT_TABLE_LOW: usize = 100_000;
const INT_TO_FLOAT_TABLE_LOW: usize = 150_000;
const FRAME_BUF_LOW: usize = 200_000; // one 0x00BBGGRR word per pixel, row-major
const RANDOM_TABLE_LOW: usize = 60_000_004; // 64K random words
const DIV_TABLE_LOW: usize = 61_000_000;
const LEAF_IMAGE_LOW: usize = 61_010_000;
const EMERGENCY_QUEUE_LOW: usize = 62_000_000; // head +0, tail +4, count +8, 8192 x 4 B entries from +12
const SWEEP_HEADER_LOW: usize = 62_040_000; // node-table sweep: cursor, node count
const QUEUE_ADDR_TABLE_LOW: usize = 63_070_000; // per node queue: (queue address >> 32, queue address)
const EMERGENCY_FLAGS_LOW: usize = 63_500_000; // u32 per node queue
const QUEUE_BOOT_TEMPLATE_LOW: usize = 63_600_000; // per node queue: a boot-table entry for emergency occupation
const SPINE_GEO_LOW: usize = 66_000_000; // spine triangles tested by every branch core
const TRIANGLE_ARRAY_LOW: usize = 100_000_000; // per BVH triangle: r, g, b, roughness, metallic, normal x y z (32 B)
const PIXEL_DONE_ADDR: usize = 168_000_004; // pixels written by the final pass
const RESULT_BUF_LOW: usize = 170_000_000; // 256 B per pixel: 4 bounce records of 64 B
// window 1: the BVH node array, 12 words (48 B) per node
const NODE_ARRAY_LOW_WORD: usize = 0;
// window 2
const RAYS_IN_FLIGHT_LOW: usize = 50_000_016;
// window 4
const SLOT_IDX_LOW: usize = 1_540_000_000; // u32 per core: its slot in its node's owner list
// window 6
const TILE_QUEUE_LOW: usize = 1_500_000_000; // head +0, tail +4, count +8, one 4 B slot per tile from +12
// window 7
const RAYS_COMPLETED_LOW: usize = 1_500_000_000;
// windows 1, 3, 5, 7: spawned-ray pool p = window / 2 (head +0, tail +4, count +8, 262144 x 64 B slots from +12)
const POOL_LOW: usize = 1_520_000_000;
// busy rings (the old idle-tree leaf queues): AI [364] 8 x 32 KB, one per stack (see busy_ring_window); were 32 x 8192 B
const IDLE_TREE_LEAF_LOW: usize = 1_600_000_000;
// read raw from every stack's DRAM at this offset (firmware BR_CNT_LOW + 4 on stack 0 = chip-wide idle cores)
const IDLE_CNT_OFF: usize = 1_700_000_004;
// AI [366]: firmware BR_CNT (BR_CNT_LOW on stack 0 = chip-wide branch cores, kept by the firmware's NL_TICK); raw like IDLE_CNT_OFF
const BR_CNT_OFF: usize = 1_700_000_000;
// copies in every stack (cores read their own stack's copy)
const MATH_TABLE_COPY_LOW: usize = 2_000_000_000; // inv sqrt, int to float (+100_000), div (+200_000)
const BRANCH_IMAGE_COPY_LOW: usize = 2_001_000_000;
const LEAF_IMAGE_COPY_LOW: usize = 2_001_100_000;

// Ray queues: 64 KB each, allocated upward from QUEUE_REGION_LOW of the window under the node. Header: head +0, tail +4,
// count +8, ticket +12, serving +16, writer lock +20, owners +24, owner list (u16 core ids) +28. Slot sequence ring at +16228
// (256 x 64 B, seq word at slot +44); branch queues have a receiver queue at +32612 with its own header and ring.
const QUEUE_BYTES: usize = 64 * 1024;
const RECV_QUEUE_OFF: usize = 32612;
const SEQ_RING_OFF: usize = 16228;
fn queue_region_low(window: usize) -> usize {
    match window {
        0 => 1_115_000_000,
        1 => 252_516_352,
        _ => 100_000_000,
    }
}
// queues whose node is too busy for its own stack, moved to quiet ones (node id, window); see assign_ray_queues
const HOT_QUEUE_STACK: [(u32, usize); 3] = [(1798626, 6), (1798627, 2), (1749803, 5)];

/// Window holding idle-tree leaf queue `q` (0-31).
//AI[364] fn idle_leaf_window(q: usize) -> usize {
//AI[364]     ((q >> 3) & 1) * 4 + ((q >> 4) & 1) * 2 + ((q >> 2) & 1)
//AI[364] }

// AI [364] (Alex): firmware busy rings, one per stack. Ring t (bits rx1, ry1, rx2, the old tree order) is on stack
// 4*ry1 + 2*rx2 + rx1, at IDLE_TREE_LEAF_LOW + t * 32 KB: head(0) tail(4) count(8), then 4096 slots of 4 B from +20.
const BUSY_RINGS: usize = 8;
const BUSY_RING_SLOTS: usize = 4096;
const BUSY_RING_BYTES: usize = 32768;
fn busy_ring_window(t: usize) -> usize {
    ((t >> 1) & 1) * 4 + ((t >> 2) & 1) * 2 + (t & 1)
}

// Frame
const FRAME_W: usize = 2560;
const FRAME_H: usize = 1440;
const FRAME_PIXELS: u32 = 3_686_400;
const TILE_SIZE: usize = 16;
const MAX_RAYS: u64 = 58_982_400; // RAYS_COMPLETED budget of the frame (a miss adds 16 - 4 * bounce)

// Report intervals (cycles)
const INFLIGHT_EVERY: i32 = 50_000;
const MEMSTAT_EVERY: i32 = 200_000;
const NODEOWN_EVERY: i32 = 200_000;
const AUDIT_EVERY: i32 = 250_000; // LQAUDIT, CLONESTAT, EMERGSTAT
const NOCSTAT_EVERY: i32 = 500_000;
const PCSTAT_EVERY: i32 = 1_000_000; // READYCTX, PCEXEC, BRTAKEN
const CONTROL_EVERY: i32 = 10_000; // frame checks and run-control flags (stop / pause / dump)

// Stall detector: stop the run when RAYS_COMPLETED and PIXEL_DONE have not moved for STALL_WINDOW cycles, armed after
// STALL_WARMUP cycles once a ray has finished (or after STALL_ARM_LATE cycles regardless). DRAEM_NO_STALL=1 turns it off.
const STALL_WARMUP: u64 = 300_000;
const STALL_WINDOW: u64 = 200_000;
const STALL_ARM_LATE: u64 = 10_000_000;

/// Run settings read from the environment once at startup.
#[derive(Clone, Copy)]
struct RunSettings {
    max_cycles: u64,               // DRAEM_CYCLES (default 200000; 0 = until the frame is complete)
    state_hash_every: Option<u64>, // DRAEM_STATE_HASH=N: STATEHASH lines every N cycles (determinism check)
    dump_results: bool,            // DRAEM_DUMP_RESULTS=1: write the result buffer and the frame at the end
    stall_stop: bool,              // off with DRAEM_NO_STALL=1
    monitor: bool,                 // DRAEM_MONITOR=1: the monitoring reports (core::monitor_enabled)
}

impl RunSettings {
    fn from_env() -> Self {
        let max_cycles: u64 = std::env::var("DRAEM_CYCLES").ok().and_then(|v| v.trim().parse().ok()).unwrap_or(200000);
        RunSettings {
            max_cycles: if max_cycles == 0 { u64::MAX } else { max_cycles },
            state_hash_every: std::env::var("DRAEM_STATE_HASH").ok().and_then(|v| v.trim().parse::<u64>().ok()).filter(|n| *n > 0),
            dump_results: std::env::var("DRAEM_DUMP_RESULTS").map(|v| v.trim() == "1").unwrap_or(false),
            stall_stop: std::env::var("DRAEM_NO_STALL").map(|v| v.trim() != "1").unwrap_or(true),
            monitor: monitor_enabled(),
        }
    }
}

/// What every stack thread gets (its own copy).
#[derive(Clone)]
struct ThreadShared {
    barrier: Arc<Barrier>,
    done: Arc<AtomicBool>,
    cores_to_monitor: Vec<u32>,
    context_to_watch: i32,
    queue_dump_list: Vec<(u32, u32, u64)>, // per node queue: (node id, is_branch, queue address)
    fw: FwLabels,
    settings: RunSettings,
}

fn main() {
    let fw = FwLabels::resolve();
    println!("HIT_PCS leaf {:04X} branch {:04X}", fw.leaf_hit_pc, fw.branch_hit_pc);
    check_boot_download(&fw);

    let mut stacks: Vec<Stack> = assemble_stacks();
    for stack in stacks.iter_mut() {
        stack.stats.leaf_hit_pc = fw.leaf_hit_pc as u32;
        stack.stats.branch_hit_pc = fw.branch_hit_pc as u32;
        stack.stats.busy.gate_pc = fw.br_grow_gate_pc as u32; // AI [365]
    }
    let queue_dump_list = setup_dram(&mut stacks);

    let (cores_to_watch, context_to_watch) = read_watch_list();
    let shared = ThreadShared {
        barrier: Arc::new(Barrier::new((CORES_IN_X_STACK * CORES_IN_Y_STACK) as usize)),
        done: Arc::new(AtomicBool::new(false)),
        cores_to_monitor: cores_to_watch,
        context_to_watch,
        queue_dump_list,
        fw,
        settings: RunSettings::from_env(),
    };
    let stacks = ckpt::restore_if_requested(stacks); // DRAEM_RESTORE=<checkpoint zip> loads a checkpoint here (and waits for ckpt_go.flag)
    let handles: Vec<_> = stacks
        .into_iter()
        .enumerate()
        .map(|(stack_num, stack)| {
            let shared = shared.clone();
            thread::spawn(move || run_stack(stack_num, stack, shared))
        })
        .collect();
    let log_vec: Vec<StackLog> = handles
        .into_iter()
        .map(|h| h.join().expect("Thread panicked!").expect("Thread Took the long way out???"))
        .collect();

    { // AI [162]: invariant check: every ownerless node queue holding >= 128 rays must have its emergency flag set
        let f = END_FLAGS.lock().unwrap();
        let o = END_ORPHANS.lock().unwrap();
        let unflagged: Vec<u32> = o.iter().cloned().filter(|q| f.get(*q as usize).copied().unwrap_or(0) == 0).collect();
        println!("CLONE_INVARIANT orphans_ge128 {} unflagged {} {:?}", o.len(), unflagged.len(), unflagged.iter().take(20).collect::<Vec<_>>());
    }
    if !PRINT_STATS || !shared.settings.monitor { // the per-core NoC epoch counts are only kept with DRAEM_MONITOR=1
        return;
    }
    println!("DUMPING LOGS");
    dump_logs_for_viz(
        &log_vec,
        "sim_logs",
        CORES_IN_X as usize,
        CORES_IN_Y as usize,
        CORES_IN_X_STACK as usize,
        CORES_IN_Y_STACK as usize,
    )
    .expect("failed to dump logs");
}

// ============================================================================================================================
// Startup: the initial DRAM contents
// ============================================================================================================================

/// The boot download (initialize_core.s num_instructions_*) must reach each image's RAY_ARRAY. AI [250]: a count left stale
/// stopped the branch download short, so SPINE_GEO_LOW and the camera words were never loaded (Y15 crash).
fn check_boot_download(fw: &FwLabels) {
    let s = include_str!("../../assembler/rust_assembler_mimd/src/initialize_core.s");
    let cnt = |lab: &str| -> u32 {
        s.lines()
            .skip_while(|l| !l.trim_start().starts_with(lab))
            .skip(1)
            .find(|l| l.trim_start().starts_with(".data"))
            .and_then(|l| l.trim_start()[5..].split_whitespace().next())
            .and_then(|v| v.parse().ok())
            .unwrap_or(0)
    };
    let (nb, nl) = (cnt("num_instructions_branch:"), cnt("num_instructions_leaf:"));
    let (rb, rl) = (fw.br_ray_array as u32, fw.lf_ray_array as u32);
    println!("BOOT_DOWNLOAD branch {} words (to 0x{:04X}) RAY_ARRAY 0x{:04X} | leaf {} words (to 0x{:04X}) RAY_ARRAY 0x{:04X}", nb, 0x44 + 4 * nb, rb, nl, 0x44 + 4 * nl, rl);
    assert!(rb != 0 && rl != 0 && 0x44 + 4 * nb >= rb && 0x44 + 4 * nl >= rl, "AI [254]: initialize_core.s download counts stop before RAY_ARRAY; set num_instructions_branch = (RAY_ARRAY - 0x44) / 4 and num_instructions_leaf = (leaf RAY_ARRAY - 0x44) / 4 + 106");
}

/// `read(name)`, or `read("src/" + name)` if that fails (the simulator runs from the crate root or from src).
fn with_src_fallback<T>(read: fn(String) -> io::Result<T>, name: &str) -> io::Result<T> {
    read(name.to_owned()).or_else(|_| read(format!("src/{}", name)))
}

/// Builds every stack's initial DRAM: boot image, BVH nodes, ray queues, triangles and geometry, boot table and owner lists,
/// math tables, tile queue and firmware images. Returns (node id, is_branch, queue address) per node queue.
fn setup_dram(stacks: &mut [Stack]) -> Vec<(u32, u32, u64)> {
    write_init_image(stacks);
    let placement_vec = with_src_fallback(read_placements, "placement.csv").unwrap(); // per core: (x, y, node id)
    let triangles = load_triangles(); // scene.txt materials and normals
    write_bvh_node_array(stacks, &load_bvh_nodes());

    let node_id_vec = with_src_fallback(node_id_lists, "placement.csv").unwrap(); // per node queue: (x, y, node id, is_branch)
    let (node_id_hash_map, address_ray_queue_hash_map) = assign_ray_queues(stacks, &node_id_vec);

    println!("Allocating values next to the dram queues");
    let node_vec = parse_bvh_nodes("bvh_nodes.txt");
    println!("MAX DEPTH: {}", max_depth(&node_vec, 0));
    if monitor_enabled() {
        print_branch_subtree_sizes(&node_id_vec, &node_vec, &node_id_hash_map);
    }
    let (nodes_p, tris_p) = load_partitioner_bvh();
    let bvh_to_scene = map_bvh_to_scene(&tris_p, &triangles);
    write_triangle_array(stacks, &tris_p, &triangles, &bvh_to_scene);
    write_leaf_geometry(stacks, &node_id_vec, &node_id_hash_map, &address_ray_queue_hash_map, &nodes_p, &tris_p, &node_vec);
    write_spine_geometry(stacks, &node_id_hash_map, &nodes_p, &tris_p);
    println!("Finished allocating values next to the dram queues");

    write_boot_table(stacks, &placement_vec, &node_id_hash_map);
    register_startup_owners(stacks, &placement_vec, &node_id_hash_map, &address_ray_queue_hash_map);
    write_node_queue_fields(stacks, &node_id_vec, &node_id_hash_map, &address_ray_queue_hash_map);
    write_math_tables(stacks);
    write_tile_queue(stacks);
    // AI [162]: node-table sweep header: branch cores sweep the node table when the tile queue is empty
    lwin_mut(stacks, 0)[SWEEP_HEADER_LOW / 4] = 0;
    lwin_mut(stacks, 0)[SWEEP_HEADER_LOW / 4 + 1] = node_id_vec.len() as u32;
    write_firmware_images(stacks);
    println!("Finished copying code");

    (0..node_id_vec.len())
        .map(|i| (node_id_vec[i].2, node_id_vec[i].3, *address_ray_queue_hash_map.get(&i).unwrap()))
        .collect()
}

/// The init image (initialize_core) at the start of window 0.
fn write_init_image(stacks: &mut [Stack]) {
    let init_vector = get_init_vector();
    println!("Num program init bytes per core: {}", (init_vector[0] + 1) * 4);
    for (i, &value) in init_vector.iter().enumerate() {
        lwin_mut(stacks, 0)[i] = value;
    }
}

/// The BVH node array in window 1: bounds, tri_count | left_first << 8, parent; words 8-11 are filled in per node queue
/// (write_node_queue_fields), 9 and 11 = 0xFFFFFFFF for nodes no core owns (the firmware's "own child" check).
fn write_bvh_node_array(stacks: &mut [Stack], node_vec: &[BvhNode]) {
    let win = lwin_mut(stacks, 1);
    for (i, n) in node_vec.iter().enumerate() {
        let w = &mut win[NODE_ARRAY_LOW_WORD + 12 * i..NODE_ARRAY_LOW_WORD + 12 * i + 12];
        w[0] = n.min_x.to_bits();
        w[1] = n.max_x.to_bits();
        w[2] = n.min_y.to_bits();
        w[3] = n.max_y.to_bits();
        w[4] = n.min_z.to_bits();
        w[5] = n.max_z.to_bits();
        w[6] = (n.tri_count as u32) | (n.left_first << 8); // bytes 24-27
        w[7] = n.parent;
        w[9] = 0xFFFF_FFFF;
        w[11] = 0xFFFF_FFFF;
    }
}

/// One 64 KB ray queue per node, normally on the stack under the node's placement (x / 32, y / 32). Writes each queue's
/// address into the queue address table; returns node id -> (queue index, is_branch) and queue index -> queue address
/// (window << 31 | offset).
fn assign_ray_queues(stacks: &mut [Stack], node_id_vec: &[(u32, u32, u32, u32)]) -> (HashMap<u32, (usize, u32)>, HashMap<usize, u64>) {
    let mut node_id_hash_map: HashMap<u32, (usize, u32)> = HashMap::new();
    let mut address_ray_queue_hash_map: HashMap<usize, u64> = HashMap::new();
    let mut ray_queue_allocations: Vec<u32> = (0..num_windows()).map(|l| queue_region_low(l) as u32).collect(); // next free queue per window
    for (i, &(x, y, node_id, is_branch)) in node_id_vec.iter().enumerate() {
        node_id_hash_map.insert(node_id, (i, is_branch));
        // AI [217] (Alex): the hot cluster's queues all landed on stack 4 (X15 at 10.6M: 7,480 cores owned 5 stack-4 nodes, avg reply
        //   125 cycles vs ~22 elsewhere). The three busiest move to quiet stacks with free queue slots. Any stack works: owners read
        //   the queue address from the node, and the node's geometry is stored next to its queue.
        let home = (x / 32) as usize + (y / 32) as usize * CORES_IN_X_STACK as usize;
        let qstack = HOT_QUEUE_STACK.iter().find(|(n, _)| *n == node_id).map(|&(_, s)| s).unwrap_or(home);
        let big_address: u64 = ((qstack as u64) << 31) + ray_queue_allocations[qstack] as u64;
        lwin_mut(stacks, 0)[QUEUE_ADDR_TABLE_LOW / 4 + 2 * i] = (big_address >> 32) as u32;
        lwin_mut(stacks, 0)[QUEUE_ADDR_TABLE_LOW / 4 + 2 * i + 1] = big_address as u32;
        address_ray_queue_hash_map.insert(i, big_address);
        ray_queue_allocations[qstack] += QUEUE_BYTES as u32;
        if qstack != home {
            println!("AI [217]: node {} queue moved to stack {} at {}", node_id, qstack, big_address);
        }
    }
    (node_id_hash_map, address_ray_queue_hash_map)
}

/// Startup log: the number of BVH nodes in each branch node's subtree.
fn print_branch_subtree_sizes(node_id_vec: &[(u32, u32, u32, u32)], node_vec: &[BvhNode], node_id_hash_map: &HashMap<u32, (usize, u32)>) {
    for &(_, _, node_id, is_branch) in node_id_vec {
        if is_branch != 0 {
            let num_in_node = count_branch_subtree(node_vec, node_id as usize, node_id_hash_map);
            println!("BRANCH_NODE_ID: {}, NUM NODES: {}", node_id, num_in_node);
        }
    }
}

/// The partitioner's view of the BVH (parse_bvh): nodes with first_tri patched from the leaves table, and triangles.
fn load_partitioner_bvh() -> (Vec<parse_bvh::Node>, Vec<parse_bvh::Triangle>) {
    let mut nodes_p = parse_bvh::read_nodes("bvh_nodes.txt");
    let tris_p = parse_bvh::read_triangles("bvh_triangles.txt");
    let indices_p = parse_bvh::read_indices("bvh_leaves.txt");
    let mut expanded: Vec<parse_bvh::Indices> = vec![
        parse_bvh::Indices { node_index: 0, first_triangle_index: 0, num_triangles: 0 };
        nodes_p.len().max(2_000_000)
    ];
    for idx in indices_p {
        expanded[idx.node_index] = idx;
    }
    for n in nodes_p.iter_mut() {
        n.first_tri = expanded[n.index].first_triangle_index;
    }
    (nodes_p, tris_p)
}

/// bvh_triangles.txt and scene.txt list triangles in different orders (and split some quads along the other diagonal), so a
/// BVH triangle id can't index the scene's materials directly. Maps each BVH triangle to the scene triangle sharing the most
/// vertices; AI [213] (Alex): coplanar candidates win first (a neighbour sharing 1-2 vertices on another face was picked before).
fn map_bvh_to_scene(tris_p: &[parse_bvh::Triangle], triangles: &[Triangle]) -> Vec<u32> {
    let key = |x: f32, y: f32, z: f32| ((x * 100.0).round() as i64, (y * 100.0).round() as i64, (z * 100.0).round() as i64);
    let text = read_input("scene.txt");
    let mut scene_keys: Vec<[(i64, i64, i64); 3]> = Vec::new();
    for line in text.lines().skip(1) {
        let n: Vec<f32> = line.split_ascii_whitespace().take(9).map(|v| v.parse().unwrap()).collect();
        if n.len() < 9 {
            continue;
        }
        scene_keys.push([key(n[0], n[1], n[2]), key(n[3], n[4], n[5]), key(n[6], n[7], n[8])]);
    }
    let mut by_vertex: HashMap<(i64, i64, i64), Vec<u32>> = HashMap::new();
    for (i, k) in scene_keys.iter().enumerate() {
        for v in k {
            by_vertex.entry(*v).or_default().push(i as u32);
        }
    }
    let mut unmatched = 0usize;
    let map: Vec<u32> = tris_p
        .iter()
        .map(|t| {
            let ks = [key(t.v0.x, t.v0.y, t.v0.z), key(t.v1.x, t.v1.y, t.v1.z), key(t.v2.x, t.v2.y, t.v2.z)];
            let tn = bvh_tri_normal(t);
            let mut best = (0usize, u32::MAX);
            for k in &ks {
                if let Some(c) = by_vertex.get(k) {
                    for &si in c.iter().take(512) {
                        let shared = scene_keys[si as usize].iter().filter(|v| ks.contains(v)).count();
                        let st = &triangles[si as usize];
                        let cosv = (st.x_norm * tn[0] + st.y_norm * tn[1] + st.z_norm * tn[2]).abs();
                        let score = shared + if cosv > 0.999 { 10 } else { 0 };
                        if score > best.0 {
                            best = (score, si);
                        }
                    }
                }
            }
            if best.1 == u32::MAX {
                unmatched += 1;
                0
            } else {
                best.1
            }
        })
        .collect();
    println!("BVH->scene triangle map: {} triangles, {} unmatched", map.len(), unmatched);
    map
}

/// AI [213] (Alex): the triangle array, indexed by BVH triangle id (what the leaf and spine records carry): colour, roughness,
/// metallic from the mapped scene triangle; normal from the BVH triangle itself, so Poff = P + 0.1 N and N.L use the plane that
/// was actually hit.
fn write_triangle_array(stacks: &mut [Stack], tris_p: &[parse_bvh::Triangle], triangles: &[Triangle], bvh_to_scene: &[u32]) {
    let win = lwin_mut(stacks, 0);
    for i in 0..tris_p.len() {
        let m = &triangles[bvh_to_scene[i] as usize];
        let n = bvh_tri_normal(&tris_p[i]);
        let base = TRIANGLE_ARRAY_LOW / 4 + 8 * i;
        win[base..base + 8].copy_from_slice(&[
            m.red.to_bits(),
            m.green.to_bits(),
            m.blue.to_bits(),
            m.roughness.to_bits(),
            m.metallic.to_bits(),
            n[0].to_bits(),
            n[1].to_bits(),
            n[2].to_bits(),
        ]);
    }
}

/// Every leaf node's geometry, next to its queue (from queue + 32604): {index bytes << 8 | depth, vertex bytes}, then one
/// 12-byte record per triangle (BVH triangle id, 3 x u16 vertex byte offsets, pad) and the vertices (3 x f32). Each BVH leaf's
/// node +32 = byte offset of its first record in the list.
fn write_leaf_geometry(
    stacks: &mut [Stack],
    node_id_vec: &[(u32, u32, u32, u32)],
    node_id_hash_map: &HashMap<u32, (usize, u32)>,
    address_ray_queue_hash_map: &HashMap<usize, u64>,
    nodes_p: &[parse_bvh::Node],
    tris_p: &[parse_bvh::Triangle],
    node_vec: &[BvhNode],
) {
    for &(_, _, node_id, is_branch) in node_id_vec {
        if is_branch != 0 {
            continue;
        }
        let i = node_id_hash_map.get(&node_id).unwrap().0;
        let address = *address_ray_queue_hash_map.get(&i).unwrap();
        let (indices, vertices, leaf_offsets) = indexed_mesh_for_node_partitioner(node_id as usize, nodes_p, tris_p);
        for (leaf_node, off) in &leaf_offsets {
            assert!(*off < 65536, "index list offset exceeds u16");
            dram_store_half(lwin_mut(stacks, 1), 4 * (12 * *leaf_node + NODE_ARRAY_LOW_WORD) + 32, *off);
        }
        let win = lwin_mut(stacks, (address >> 31) as usize);
        let mut a = (address & 0x7FFF_FFFF) as usize + RECV_QUEUE_OFF; // the header sits at +32604
        dram_store_word(win, a, ((indices.len() as u32 * 12) << 8) | find_depth(node_vec, node_id as usize) as u32);
        dram_store_word(win, a + 4, vertices.len() as u32 * 12);
        a += 8;
        for (tri, v0, v1, v2) in indices {
            dram_store_word(win, a, tri);
            dram_store_half(win, a + 4, v0 as u32 * 12); // vertex byte offsets (the firmware adds them to VERTEX_ARRAY_BASE)
            dram_store_half(win, a + 6, v1 as u32 * 12);
            dram_store_half(win, a + 8, v2 as u32 * 12);
            a += 12;
        }
        for vertex in vertices {
            for float in vertex {
                dram_store_word(win, a, float.to_bits());
                a += 4;
            }
        }
    }
}

/// AI [B1]: spine triangles. BVH leaves reachable from the root through unowned nodes (subtrees absorbed into the shared spine)
/// are tested by every branch core. One indexed mesh for all of them at SPINE_GEO_LOW: {index bytes, vertex bytes, records (as a
/// leaf core's), vertices}, padded to 16 bytes (the branch copies 4 words per pass). Each spine leaf's node +32 = byte offset of
/// its first record.
fn write_spine_geometry(stacks: &mut [Stack], node_id_hash_map: &HashMap<u32, (usize, u32)>, nodes_p: &[parse_bvh::Node], tris_p: &[parse_bvh::Triangle]) {
    let mut vmap: HashMap<parse_bvh::QPoint, u16> = HashMap::new();
    let mut verts: Vec<[f32; 3]> = Vec::new();
    let mut recs: Vec<(u32, u16, u16, u16)> = Vec::new();
    let mut spine_leaves = 0usize;
    let mut stack = vec![0usize];
    while let Some(idx) = stack.pop() {
        if node_id_hash_map.contains_key(&(idx as u32)) {
            continue; // owned: a stub, someone else's geometry
        }
        let n = &nodes_p[idx];
        if n.is_leaf {
            let off = (recs.len() * 12) as u32;
            assert!(off < 65536, "spine index list offset exceeds u16");
            dram_store_half(lwin_mut(stacks, 1), 4 * (12 * n.index + NODE_ARRAY_LOW_WORD) + 32, off);
            for i in n.first_tri..n.first_tri + n.tri_count {
                let t = &tris_p[i];
                let mut vid = |p: parse_bvh::Point| -> u16 {
                    let key = parse_bvh::snap(p);
                    if let Some(&k) = vmap.get(&key) {
                        return k;
                    }
                    let k: u16 = verts.len().try_into().expect("spine vertex index exceeds u16");
                    verts.push([p.x, p.y, p.z]);
                    vmap.insert(key, k);
                    k
                };
                let (a, b, c) = (vid(t.v0), vid(t.v1), vid(t.v2));
                recs.push((i as u32, a, b, c));
            }
            spine_leaves += 1;
            continue;
        }
        stack.push(n.right_child);
        stack.push(n.left_child);
    }
    let win = lwin_mut(stacks, 0);
    let (ib, vb) = (recs.len() * 12, verts.len() * 12);
    dram_store_word(win, SPINE_GEO_LOW, ib as u32);
    dram_store_word(win, SPINE_GEO_LOW + 4, vb as u32);
    let mut a = SPINE_GEO_LOW + 8;
    for r in &recs {
        dram_store_word(win, a, r.0);
        dram_store_half(win, a + 4, r.1 as u32 * 12);
        dram_store_half(win, a + 6, r.2 as u32 * 12);
        dram_store_half(win, a + 8, r.3 as u32 * 12);
        a += 12;
    }
    for v in &verts {
        for f in v {
            dram_store_word(win, a, f.to_bits());
            a += 4;
        }
    }
    println!("SPINE_GEO leaves {} tris {} vertices {} bytes {} (padded {}) at stack 0 {}", spine_leaves, recs.len(), verts.len(), ib + vb, (ib + vb + 15) & !15, SPINE_GEO_LOW);
}

/// Mesh index of a core at mesh position (x, y).
fn mesh_core_index(x: u32, y: u32) -> u32 {
    y * (CORES_IN_X * CORES_IN_X_STACK) as u32 + x
}

/// The boot table: per core, the queue index and (is_branch << 31 | node id) of the node it boots into.
fn write_boot_table(stacks: &mut [Stack], placement_vec: &[(u32, u32, u32)], node_id_hash_map: &HashMap<u32, (usize, u32)>) {
    let win = lwin_mut(stacks, 0);
    for &(x, y, node_id) in placement_vec.iter().take(NUM_CORES) {
        let index = mesh_core_index(x, y) as usize;
        let (queue_index, is_branch) = *node_id_hash_map.get(&node_id).unwrap();
        win[BOOT_TABLE_LOW / 4 + 2 * index] = queue_index as u32;
        win[BOOT_TABLE_LOW / 4 + 2 * index + 1] = (is_branch << 31) | node_id;
    }
}

/// AI [267] (Alex): the startup owner lists (initialize_core does not register at boot), with SLOT_IDX[core] = the core's index in
/// its node's owner list. The firmware keeps SLOT_IDX exact on every join and leave swap, so a leaving core finds its slot in O(1).
fn register_startup_owners(stacks: &mut [Stack], placement_vec: &[(u32, u32, u32)], node_id_hash_map: &HashMap<u32, (usize, u32)>, address_ray_queue_hash_map: &HashMap<usize, u64>) {
    let mut n_reg = 0usize;
    for &(x, y, node_id) in placement_vec.iter().take(NUM_CORES) {
        let core = mesh_core_index(x, y) as usize;
        let q = node_id_hash_map.get(&node_id).unwrap().0;
        let big = *address_ray_queue_hash_map.get(&q).unwrap();
        let (s, off) = ((big >> 31) as usize, (big & 0x7FFF_FFFF) as usize);
        let cnt = dram_read_word(lwin(stacks, s), off + 24) as usize;
        dram_store_half(lwin_mut(stacks, s), off + 28 + 2 * cnt, core as u32);
        dram_store_word(lwin_mut(stacks, s), off + 24, (cnt + 1) as u32);
        dram_store_word(lwin_mut(stacks, 4), SLOT_IDX_LOW + 4 * core, cnt as u32);
        n_reg += 1;
    }
    println!("SLOT_IDX startup owners registered: {}", n_reg);
}

/// Per node queue: its emergency boot template (AI [95]: same format as the boot table), and in the node array: is_branch,
/// the queue address (low word +36, high half +40), is_branch half +42 and the node_id word = the queue index (matches
/// ROOT_NODE_ID from the boot table).
fn write_node_queue_fields(stacks: &mut [Stack], node_id_vec: &[(u32, u32, u32, u32)], node_id_hash_map: &HashMap<u32, (usize, u32)>, address_ray_queue_hash_map: &HashMap<usize, u64>) {
    for &(x, y, node_id, is_branch) in node_id_vec {
        let (queue_index, branch_bit) = *node_id_hash_map.get(&node_id).unwrap();
        let address = *address_ray_queue_hash_map.get(&queue_index).unwrap();
        lwin_mut(stacks, 0)[QUEUE_BOOT_TEMPLATE_LOW / 4 + 2 * queue_index] = queue_index as u32;
        lwin_mut(stacks, 0)[QUEUE_BOOT_TEMPLATE_LOW / 4 + 2 * queue_index + 1] = (branch_bit << 31) | node_id;
        let node = NODE_ARRAY_LOW_WORD + 12 * node_id as usize;
        let nodes = lwin_mut(stacks, 1);
        nodes[node + 8] = is_branch;
        nodes[node + 9] = address as u32;
        dram_store_half(nodes, 4 * node + 40, (address >> 32) as u32);
        dram_store_half(nodes, 4 * node + 42, is_branch);
        nodes[node + 11] = queue_index as u32;
        if monitor_enabled() {
            println!("NODE ADDRESS: {}, NODE ARRAY INDEX: {}, NODE_ID: {}, IS_BRANCH: {}, CORE_X: {}, CORE_Y: {}", address, node_id, queue_index, is_branch != 0, x, y);
        }
    }
}

/// Read-only tables in window 0: random words, inverse-sqrt seeds, int -> float, reciprocal seeds. AI [152] (Alex): each stack
/// also gets its own copy of the math tables (at MATH_TABLE_COPY_LOW), so the lookups stay on the core's own stack.
fn write_math_tables(stacks: &mut [Stack]) {
    let win = lwin_mut(stacks, 0);
    let mut rng = StdRng::seed_from_u64(67);
    for i in 0..(1 << 16) {
        let x: u32 = rng.random();
        win[RANDOM_TABLE_LOW / 4 + i] = x;
    }
    println!("Finished getting random numbers");

    let inv_sqrt = INV_SQRT_TABLE_LOW / 4;
    for i in 0..(32768 / 4) {
        let i_u32 = i as u32;
        let exp_lsb = (i_u32 >> 12) & 1;
        let mant_idx = i_u32 & 0xFFF;
        // Midpoint of the mantissa bin, in [1.0, 2.0)
        let m_mid = 1.0_f64 + (mant_idx as f64 + 0.5) / 4096.0;
        // Even input exp: seed = 1/sqrt(1+m)        ∈ [~0.707, 1.0)
        // Odd input exp:  seed = sqrt(2)/sqrt(1+m)  ∈ [1.0, ~1.414)
        let seed = if exp_lsb != 0 { 1.0 / m_mid.sqrt() } else { 2.0_f64.sqrt() / m_mid.sqrt() };
        // Store mantissa bits only; the asm ORs in the result exponent at runtime
        win[inv_sqrt + i] = (seed as f32).to_bits() & 0x007F_FFFF;
    }

    let int_to_float = INT_TO_FLOAT_TABLE_LOW / 4;
    for i in 0..10240 / 4 {
        win[int_to_float + i] = (i as f32).to_bits();
    }

    let div = DIV_TABLE_LOW / 4;
    for i in 0..8192 / 4 {
        // i = the 11-bit mantissa index (0..2047). AI [207] (Alex): bin midpoint 1 + (i + 0.5) / 2048 (entry 0 was 1/1.0 = 1.0,
        // mantissa 0, which gave a 0.5 seed and 0.75 after Newton: 25% low for every input with mantissa < 1/2048).
        let x = 1.0_f32 + ((i as f32) + 0.5_f32) / 2048.0_f32;
        // only the mantissa bits of 1/x are stored; the exponent is reconstructed at runtime via 254 - exp
        win[div + i] = (1.0_f32 / x).to_bits() & 0x007F_FFFF;
    }

    let copies: [(usize, usize, usize); 3] = [
        (inv_sqrt, MATH_TABLE_COPY_LOW / 4, 32768 / 4),
        (int_to_float, (MATH_TABLE_COPY_LOW + 100_000) / 4, 10240 / 4),
        (div, (MATH_TABLE_COPY_LOW + 200_000) / 4, 8192 / 4),
    ];
    for (src, dst, n) in copies {
        let tbl: Vec<u32> = lwin(stacks, 0)[src..src + n].to_vec();
        for st in stacks.iter_mut() {
            st.dram_stack[dst..dst + n].copy_from_slice(&tbl);
        }
    }
    println!("AI [152]: math tables replicated into all {} stacks", stacks.len());
}

/// AI [161] (Alex): the tile queue (window 6): head 0, tail = tiles * 4, count = tiles, then one slot per 16 x 16 tile in raster
/// order: tile index (bits 0-15), rays spawned = 0 (16-23), valid = 1 (24-31).
fn write_tile_queue(stacks: &mut [Stack]) {
    let (num_tiles_x, num_tiles_y) = (FRAME_W / TILE_SIZE, FRAME_H / TILE_SIZE);
    let num_tiles = num_tiles_x * num_tiles_y;
    let win = lwin_mut(stacks, 6);
    let q = TILE_QUEUE_LOW / 4;
    win[q] = 0;
    win[q + 1] = (num_tiles * 4) as u32;
    win[q + 2] = num_tiles as u32;
    for tile in 0..num_tiles {
        win[q + 3 + tile] = (tile as u32) | (1u32 << 24);
    }
    println!("Finished tile queues");
}

/// Both firmware images in window 0 (the boot download source), and AI [290] (Alex): a copy in every stack, so a clone reboot
/// downloads its image from its own stack (Y38: ~740 cycles per word from stack 0 at the end of the frame).
fn write_firmware_images(stacks: &mut [Stack]) {
    let (bimg, limg) = (auto_gen_code::get_branch_core_code(), auto_gen_code::get_leaf_core_code());
    let win = lwin_mut(stacks, 0);
    win[LEAF_IMAGE_LOW / 4..LEAF_IMAGE_LOW / 4 + limg.len()].copy_from_slice(&limg);
    win[BRANCH_IMAGE_LOW / 4..BRANCH_IMAGE_LOW / 4 + bimg.len()].copy_from_slice(&bimg);
    for st in stacks.iter_mut() {
        st.dram_stack[BRANCH_IMAGE_COPY_LOW / 4..BRANCH_IMAGE_COPY_LOW / 4 + bimg.len()].copy_from_slice(&bimg);
        st.dram_stack[LEAF_IMAGE_COPY_LOW / 4..LEAF_IMAGE_COPY_LOW / 4 + limg.len()].copy_from_slice(&limg);
    }
    println!("AI [290]: branch ({} words) and leaf ({} words) images replicated into all {} stacks", bimg.len(), limg.len(), stacks.len());
}

/// The cores and context to trace (stdin, as before: run_sim.bat pipes DRAEM_CORES). Only used with DRAEM_TRACE=1.
fn read_watch_list() -> (Vec<u32>, i32) {
    print!("Enter cores to watch (0-8191, comma/space separated): ");
    io::stdout().flush().unwrap();
    let mut input = String::new();
    io::stdin().read_line(&mut input).unwrap();
    let cores_to_watch: Vec<u32> = input
        .split(|c: char| c == ',' || c.is_whitespace())
        .filter(|s| !s.is_empty())
        .filter_map(|s| s.parse::<u32>().ok())
        .filter(|&n| n <= 8191)
        .collect();
    print!("Enter context to inspect (0-15, or Enter to skip): ");
    io::stdout().flush().unwrap();
    input.clear();
    io::stdin().read_line(&mut input).unwrap();
    let context_to_watch = match input.trim() {
        "" => -1,
        s => s.parse::<i32>().ok().filter(|&n| (0..=15).contains(&n)).unwrap_or(-1),
    };
    println!("Context to watch: {}, cores to watch: {:?}", context_to_watch, cores_to_watch);
    (cores_to_watch, context_to_watch)
}

// ============================================================================================================================
// The stack threads
// ============================================================================================================================

/// One stack's thread: seeds its share of the queues, then runs cycles until stack 0 says the run is done (every thread
/// meets at the end-of-cycle barrier). Returns the stack's log for dump_logs_for_viz.
fn run_stack(stack_num: usize, mut stack: Stack, sh: ThreadShared) -> Option<StackLog> {
    let restored = ckpt::take_thread_state(stack_num); // Some = continue a restored checkpoint
    if restored.is_none() {
        seed_sequence_rings(&mut stack, stack_num, &sh.queue_dump_list); // a restored DRAM already holds them
    }
    if let Some(q) = stack.mem.qdbg.as_mut() { // DRAEM_QUEUE_CHECK: the queue-invariant tripwire watches this stack's queues
        for (nid, isb, addr) in sh.queue_dump_list.iter() {
            if phys_stack(*addr as usize) != stack_num {
                continue;
            }
            let b = phys_off(*addr as usize);
            q.bases.insert(b, (*nid, *isb != 0));
            if *isb != 0 {
                q.bases.insert(b + RECV_QUEUE_OFF, (*nid, true));
            }
        }
    }
    let mut progress = ckpt::ThreadVars::default(); // stack 0's progress tracking (saved in checkpoints)
    let mut far_req_pending: Vec<LongDramRequest> = Vec::new();
    let mut far_rep_pending: Vec<LongDramOp> = Vec::new();
    let mut start_cycle: i32 = 0;
    if let Some(t) = restored {
        start_cycle = t.next_cycle as i32;
        progress = t.vars;
        far_req_pending = t.far_req_pending;
        far_rep_pending = t.far_rep_pending;
    }
    for cycle in start_cycle..2_000_000_000 { // DRAEM_CYCLES / frame completion end the run
        let end_cycle = sh.settings.max_cycles.min(STOP_AT.load(Relaxed));
        let snap = cycle as u64 == end_cycle || cycle as u64 == DUMP_AT.load(Relaxed); // end of run, or a dump_now.flag snapshot
        tick_cores(&mut stack, cycle, &sh);
        receive_far_requests(&mut stack, &mut far_req_pending, cycle);
        receive_far_replies(&mut stack, &mut far_rep_pending, cycle);
        if let Some(n) = sh.settings.state_hash_every {
            if cycle as u64 % n == 0 {
                print_state_hash(&stack, stack_num, cycle);
            }
        }
        advance_memory(&mut stack, stack_num, cycle);
        stack_reports(&stack, stack_num, cycle, snap, end_cycle, &sh);
        if stack_num == 0 {
            stack0_control(&stack, cycle, end_cycle, snap, &mut progress, &sh);
        }
        sh.barrier.wait();
        if ckpt::due(cycle as u64) { // every stack writes its part of the checkpoint, then stack 0 bundles it in the background
            ckpt::save_stack(stack_num, &mut stack, cycle as u64, &mut far_req_pending, &mut far_rep_pending, progress);
            sh.barrier.wait();
            if stack_num == 0 {
                ckpt::finish(cycle as u64);
            }
        }
        if sh.done.load(Ordering::Acquire) {
            return Some(stack_log(stack, stack_num));
        }
    }
    println!("FINISHED!");
    None
}

/// Seeds this stack's sequence rings (seq counts entries, starting at the entry index):
///   AI [178] (Alex): every ray queue's slot ring: slot i (64 B at queue + 16228 + 64 i) starts with seq = 64 i at byte 44 (the
///     ray's check_left word, which the firmware never reads); branch queues also the receiver ring at queue + 32612.
///   AI [179] (Alex): the emergency queue (8192 x 4 B entries from +12, seq u16 at +2), the 32 idle-tree leaf queues (1024 x 4 B
///     entries from +20, same format) and AI [263] the 4 spawned-ray pools (262144 x 64 B slots from +12, seq u32 at +32).
fn seed_sequence_rings(stack: &mut Stack, stack_num: usize, queue_dump_list: &[(u32, u32, u64)]) {
    let dram = &mut stack.dram_stack;
    for (_nid, isb, addr) in queue_dump_list.iter() {
        if phys_stack(*addr as usize) != stack_num {
            continue;
        }
        let b = phys_off(*addr as usize);
        let rings: &[usize] = if *isb != 0 { &[0, RECV_QUEUE_OFF] } else { &[0] };
        for r in rings {
            for i in 0..256usize {
                dram_store_word(dram, b + r + SEQ_RING_OFF + 64 * i + 44, (64 * i) as u32);
            }
        }
    }
    if stack_num == 0 {
        for i in 0..8192usize {
            dram_store_word(dram, EMERGENCY_QUEUE_LOW + 12 + 4 * i, (i as u32) << 16);
        }
    }
    // AI [364] (Alex): one busy ring per stack (was 32, one per 16x16 region), 4096 slots each (was 1024), 32 KB apart
    for q in 0..BUSY_RINGS {
        let st = busy_ring_window(q);
        if !hosts(stack_num, st) {
            continue;
        }
        for i in 0..BUSY_RING_SLOTS {
            dram_store_word(dram, woff(st) + IDLE_TREE_LEAF_LOW + q * BUSY_RING_BYTES + 20 + 4 * i, (i as u32) << 16);
        }
    }
    for pl in [1usize, 3, 5, 7] {
        if !hosts(stack_num, pl) {
            continue;
        }
        for i in 0..262144usize {
            dram_store_word(dram, woff(pl) + POOL_LOW + 12 + 64 * i + 32, (64 * i) as u32);
        }
    }
}

/// One cycle of every core of the stack. A core panic ends the whole process (the other stack threads would otherwise wait
/// at the barrier forever).
fn tick_cores(stack: &mut Stack, cycle: i32, sh: &ThreadShared) {
    let mut local_read = 0;
    let mut local_write = 0;
    for core in stack.cores.iter_mut() {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            core.tick(&mut stack.dram_stack, &mut stack.mem, &mut stack.stats, &sh.cores_to_monitor, &sh.context_to_watch);
        }));
        if let Err(e) = result {
            println!("Core {} panicked at cycle {}: {:?}", core.get_core_id(), cycle, e);
            core.debug_dump();
            let _ = io::stdout().flush();
            std::process::exit(101);
        }
        local_read += core.get_local_read();
        local_write += core.get_local_write();
    }
    stack.local_read = local_read;
    stack.local_write = local_write;
}

/// AI [160] (Alex: deterministic simulator): requests from other stacks are collected, and only those sent in an earlier cycle
/// go into this stack's router, in a fixed order (send cycle, then the neighbour that sent it, then that neighbour's send order).
/// Everything sent before this cycle is in the channel (end-of-cycle barrier), so thread timing cannot change what is seen when.
fn receive_far_requests(stack: &mut Stack, pending: &mut Vec<LongDramRequest>, cycle: i32) {
    while let Ok(request) = stack.service_other_stack.try_recv() {
        pending.push(request);
    }
    if !pending.iter().any(|r| r.issue_cycle < cycle as u64) {
        return;
    }
    let (mut now_list, keep): (Vec<LongDramRequest>, Vec<LongDramRequest>) = pending.drain(..).partition(|r| r.issue_cycle < cycle as u64);
    *pending = keep;
    now_list.sort_by_key(|r| (r.issue_cycle, r.hop_from)); // stable: keeps each neighbour's send order
    for request in now_list { // forwarded on, or ejected to this stack's cache
        let dst = phys_stack(request.address);
        let arrive = (request.issue_cycle + stack.mem.far_cycles()).max(cycle as u64);
        let from = request.hop_from;
        stack.mem.net_arrive(from, memory::NetPayload::Req(request), dst, arrive);
    }
}

/// Replies from other stacks, the same way (send cycle, then source stack).
fn receive_far_replies(stack: &mut Stack, pending: &mut Vec<LongDramOp>, cycle: i32) {
    while let Ok(response) = stack.receive_dram_result_from_stack.try_recv() {
        pending.push(response);
    }
    if !pending.iter().any(|r| r.sent_cycle < cycle as u64) {
        return;
    }
    let (mut now_list, keep): (Vec<LongDramOp>, Vec<LongDramOp>) = pending.drain(..).partition(|r| r.sent_cycle < cycle as u64);
    *pending = keep;
    now_list.sort_by_key(|r| (r.sent_cycle, r.src_stack));
    for response in now_list { // forwarded on, or ejected to the core
        let dst = core_stack(response.core_id);
        let arrive = (response.sent_cycle + stack.mem.far_cycles()).max(cycle as u64);
        let from = response.src_stack;
        stack.mem.net_arrive(from, memory::NetPayload::Rep(response), dst, arrive);
    }
}

/// STATEHASH line: a hash of every core's architectural state and the cache's access / miss counts (determinism check).
fn print_state_hash(stack: &Stack, stack_num: usize, cycle: i32) {
    let mut h: u64 = 0xcbf29ce484222325;
    for core in stack.cores.iter() {
        h ^= core.state_hash();
        h = h.wrapping_mul(0x100000001b3);
    }
    h ^= stack.mem.stats.accesses;
    h = h.wrapping_mul(0x100000001b3);
    h ^= stack.mem.stats.misses;
    h = h.wrapping_mul(0x100000001b3);
    println!("STATEHASH cycle {} stack {} {:016X}", cycle, stack_num, h);
}

/// AI [128] / [308]: this stack's router (far requests ejected here are serviced now) and cache / DRAM model (memory/mod.rs has the
/// whole request path); then finished replies go to their cores, and messages that left the router's links this cycle are sent to
/// the neighbour stacks.
fn advance_memory(stack: &mut Stack, stack_num: usize, cycle: i32) {
    stack.mem.net_tick(cycle as u64);
    for request in std::mem::take(&mut stack.mem.net.ejected) {
        let (read, written) = service_far_dram_request(&mut stack.dram_stack, &mut stack.mem, request, cycle as u64);
        stack.foreign_read += read;
        stack.foreign_write += written;
    }
    stack.mem.tick(cycle as u64);
    let far_cyc = stack.mem.far_cycles();
    for d in std::mem::take(&mut stack.mem.out) { // replies for this stack's cores (replies for other stacks leave through the router)
        assert_eq!(d.reply.origin_stack, stack_num, "memory reply for another stack's core in stack {}'s out list", stack_num);
        let op = LongDramOp { register_index: d.reply.register_index, calculated_val: d.reply.value, core_id: d.reply.core_id, ready_cycle: d.ready, sent_cycle: cycle as u64, src_stack: stack_num, hop_vc: 0 };
        let core_index = stack.core_hash[&op.core_id];
        assert!(stack.forward_dram_result_to_core[core_index].push(op).is_ok(), "DRAM reply queue full (core {})", d.reply.core_id);
    }
    for (nb, m) in std::mem::take(&mut stack.mem.net.tx) {
        match m.p {
            memory::NetPayload::Req(mut r) => {
                r.issue_cycle = cycle as u64;
                r.hop_from = stack_num;
                assert!(stack.request_to_stack[nb].send(r).is_ok(), "Failed to send a far request");
            }
            memory::NetPayload::Rep(mut o) => {
                o.sent_cycle = cycle as u64;
                o.src_stack = stack_num;
                o.ready_cycle = cycle as u64 + far_cyc;
                assert!(stack.return_result_to_stack[nb].send(o).is_ok(), "Failed to send a far reply");
            }
        }
    }
}

/// The stack's log for dump_logs_for_viz at the end of the run.
fn stack_log(stack: Stack, stack_num: usize) -> StackLog {
    let mut stack_log = StackLog {
        local_read: stack.local_read,
        local_write: stack.local_write,
        foreign_read: stack.foreign_read,
        foreign_write: stack.foreign_write,
        core_logs: vec![vec![None; CORES_IN_X as usize]; CORES_IN_Y as usize],
        stack_id: stack_num,
    };
    for core in stack.cores {
        let new_core_log = core.get_log();
        stack_log.core_logs[core.get_y_index() % CORES_IN_Y as usize][core.get_x_index() % CORES_IN_X as usize] = Some(new_core_log);
    }
    stack_log
}

// ============================================================================================================================
// Per-stack reports (every stack, its own cores and DRAM) and the counters stack 0 needs
// ============================================================================================================================

/// SRAM header words of a core: 0x30 RAY_QUEUE_HIGH, 0x34 RAY_QUEUE_LOW, 0x38 branch-image flag, 0x3C, 0x40 NODE_INDEX_OF_ROOT.
fn is_branch_core(core: &Core) -> bool {
    core.read_sram_word(&0x38u16) != 0
}
fn own_queue(core: &Core) -> u64 {
    ((core.read_sram_word(&0x30u16) as u64) << 32) | core.read_sram_word(&0x34u16) as u64
}

fn stack_reports(stack: &Stack, stack_num: usize, cycle: i32, snap: bool, end_cycle: u64, sh: &ThreadShared) {
    let fw = &sh.fw;
    if (cycle % PCSTAT_EVERY == 0 && cycle > 0) || snap {
        report_ready_ctx(stack, stack_num, cycle, snap); // DRAEM_READY_HIST
        report_reg_ready(stack, stack_num, cycle); // AI [374] DRAEM_MONITOR
    }
    if sh.settings.monitor {
        monitor_reports(stack, stack_num, cycle, snap, end_cycle, sh);
    }
    publish_fw_counters(stack, stack_num, cycle, fw);
    if cycle % AUDIT_EVERY == 0 || snap {
        report_clone_state(stack, stack_num, cycle, snap, &sh.queue_dump_list);
    }
    if stack.cores[0].get_core_id() == 0 && cycle % 10000 == 0 {
        println!("Finished Cycle {}", cycle);
    }
}

/// DRAEM_MONITOR=1: NoC, PC, DRAM and queue statistics every interval, and the per-core / per-queue dumps at the end of the run
/// and at a dump_now.flag snapshot.
fn monitor_reports(stack: &Stack, stack_num: usize, cycle: i32, snap: bool, end_cycle: u64, sh: &ThreadShared) {
    let fw = &sh.fw;
    if cycle % NOCSTAT_EVERY == 0 && cycle > 0 {
        report_noc(stack, stack_num, cycle);
    }
    if (cycle % PCSTAT_EVERY == 0 && cycle > 0) || snap {
        report_pc_counts(stack, stack_num, cycle);
        report_busy_rings(stack, stack_num, cycle, fw); // AI [365]
        report_sram(stack, stack_num, cycle); // AI [383]
    }
    if (cycle % MEMSTAT_EVERY == 0 && cycle > 0) || snap {
        println!("{}", stack.mem.summary(cycle as u64));
        report_dram_pcs(stack, stack_num, cycle);
    }
    if snap {
        report_context_pcs(stack, stack_num);
        report_tiles(stack, stack_num, fw);
    }
    if cycle % AUDIT_EVERY == 0 || snap {
        report_local_queues(stack, stack_num, cycle, end_cycle, fw);
    }
    if snap {
        report_rays_in_cores(stack, stack_num, fw);
        report_pool_waits(stack, stack_num, fw);
        report_busy_leaves(stack, stack_num);
        report_push_waits(stack, stack_num, fw);
    }
    if cycle % NODEOWN_EVERY == 0 && stack_num < 8 {
        report_node_owners(stack, stack_num, cycle);
    }
    if snap {
        report_lock_waits(stack, stack_num, fw);
        report_send_waits(stack, fw);
        if stack_num == 0 {
            report_clone_entries(stack);
        }
        report_queue_pointers(stack, stack_num);
        report_queues(stack, stack_num, &sh.queue_dump_list);
    }
}

/// AI debug [155] (Alex): NoC contention over the last 500K cycles. util = flits forwarded per link-cycle; cong = cycles a flit at
/// the head of a router input could not advance (next link lane full); mbox = local deliveries stalled on a full mailbox;
/// noissue = core-cycles that switched context instead of issuing.
fn report_noc(stack: &Stack, stack_num: usize, cycle: i32) {
    let e = NOC_UTIL_EPOCH_LEN;
    let (e0, e1) = (((cycle as usize) - NOCSTAT_EVERY as usize) / e, (cycle as usize) / e);
    let win = ((e1 - e0) * e) as f64;
    let (mut links, mut util, mut cong, mut mbox, mut stall, mut rej) = (0u64, 0u64, 0u64, 0u64, 0u64, 0u64);
    let mut dir_util = [0u64; 4];
    let mut best = (0u64, 0u32, 0usize);
    for core in stack.cores.iter() {
        let (u, c, m, st, mask, r) = core.noc_window(e0, e1);
        for d in 0..4 {
            if mask & (1 << d) != 0 {
                links += 1;
                util += u[d];
                cong += c[d];
                dir_util[d] += u[d];
                if u[d] > best.0 {
                    best = (u[d], core.get_core_id(), d);
                }
            }
        }
        mbox += m;
        stall += st;
        rej += r;
    }
    let n = stack.cores.len() as f64;
    println!("NOCSTAT cycle {} stack {} links {} util avg {:.1}% max {:.1}% (core {} {}) | dir util R {:.1}% L {:.1}% U {:.1}% D {:.1}% | cong {:.2}% of link-cycles | mbox stalls {} | noissue {:.1}% of core-cycles | auto_rejects total {}",
        cycle, stack_num, links, 100.0 * util as f64 / (win * links.max(1) as f64), 100.0 * best.0 as f64 / win, best.1, ["R", "L", "U", "D"][best.2],
        100.0 * dir_util[0] as f64 / (win * n), 100.0 * dir_util[1] as f64 / (win * n), 100.0 * dir_util[2] as f64 / (win * n), 100.0 * dir_util[3] as f64 / (win * n),
        100.0 * cong as f64 / (win * links.max(1) as f64), mbox, 100.0 * stall as f64 / (win * n), rej);
}

/// DRAEM_READY_HIST: cumulative histogram of ready worker contexts (0-14 of 15) over this stack's cores; per core at the end.
fn report_ready_ctx(stack: &Stack, stack_num: usize, cycle: i32, snap: bool) {
    if !stack.cores.iter().any(|c| c.ready_hist().is_some()) {
        return;
    }
    let mut h = [0u64; 16];
    for core in stack.cores.iter() {
        if let Some(c) = core.ready_hist() {
            for (i, v) in c.iter().enumerate() {
                h[i] += v;
            }
        }
    }
    let tot: u64 = h.iter().sum::<u64>().max(1);
    let avg = h.iter().enumerate().map(|(i, v)| i as u64 * v).sum::<u64>() as f64 / tot as f64;
    println!("READYCTX cycle {} stack {} avg {:.2} none {:.1}% hist {}", cycle, stack_num, avg, 100.0 * h[0] as f64 / tot as f64, h.iter().map(|v| format!("{:.1}", 100.0 * *v as f64 / tot as f64)).collect::<Vec<_>>().join(" "));
    if snap { // core:avg ready:% samples with none ready
        let parts: Vec<String> = stack.cores.iter().filter_map(|core| core.ready_hist().map(|h| (core, h))).map(|(core, h)| {
            let t = h.iter().sum::<u64>().max(1);
            format!("{}:{:.2}:{:.0}", core.get_core_id(), h.iter().enumerate().map(|(i, v)| i as u64 * v).sum::<u64>() as f64 / t as f64, 100.0 * h[0] as f64 / t as f64)
        }).collect();
        println!("READYCORE stack {} : {}", stack_num, parts.join(" "));
    }
}

/// AI [374] (DRAEM_MONITOR): cumulative histogram over this stack's cores of how many schedulable worker contexts (0-14) have every register
/// ready (nothing in flight), same format as READYCTX.
fn report_reg_ready(stack: &Stack, stack_num: usize, cycle: i32) {
    if !stack.cores.iter().any(|c| c.reg_ready_hist().is_some()) {
        return;
    }
    let mut h = [0u64; 16];
    for core in stack.cores.iter() {
        if let Some(c) = core.reg_ready_hist() {
            for (i, v) in c.iter().enumerate() {
                h[i] += v;
            }
        }
    }
    let tot: u64 = h.iter().sum::<u64>().max(1);
    let avg = h.iter().enumerate().map(|(i, v)| i as u64 * v).sum::<u64>() as f64 / tot as f64;
    println!("REGREADY cycle {} stack {} avg {:.2} none {:.1}% hist {}", cycle, stack_num, avg, 100.0 * h[0] as f64 / tot as f64, h.iter().map(|v| format!("{:.1}", 100.0 * *v as f64 / tot as f64)).collect::<Vec<_>>().join(" "));
}

/// AI [383] (DRAEM_MONITOR): SRAM bank collisions and structural stalls over this stack's cores, cumulative, as counts and per core-cycle:
/// fetch bubbles (a fetch that lost its bank), execute bank stalls (a load / store / atomic add held for a busy bank), atomic write-back
/// stalls, FP / DRAM / NoC-send per-cycle-limit stalls, and decode squashes.
fn report_sram(stack: &Stack, stack_num: usize, cycle: i32) {
    let (mut fb, mut es, mut at, mut st, mut sq) = (0u64, 0u64, 0u64, 0u64, 0u64);
    for core in stack.cores.iter() {
        let (a, b, c, d) = core.sram_stats();
        fb += a; es += b; at += c; st += d; sq += core.decode_squashes();
    }
    let cc = (stack.cores.len() as f64 * cycle as f64).max(1.0);
    println!("SRAMSTAT cycle {} stack {} fetch_bubbles {} ({:.4}/core-cyc) exec_bank_stalls {} ({:.4}) atomic_wb_stalls {} ({:.5}) limit_stalls {} ({:.5}) decode_squashes {} ({:.5})",
        cycle, stack_num, fb, fb as f64 / cc, es, es as f64 / cc, at, at as f64 / cc, st, st as f64 / cc, sq, sq as f64 / cc);
}

/// PCEXEC (instructions executed per PC) and BRTAKEN (taken conditional branches per PC), cumulative, this stack's cores.
fn report_pc_counts(stack: &Stack, stack_num: usize, cycle: i32) {
    let h = &stack.stats.pc_exec;
    let parts: Vec<String> = h.iter().enumerate().filter(|(_, n)| **n > 0).map(|(i, n)| format!("{}{:X}={}", if i >= 4096 { "b" } else { "l" }, (i % 4096) * 4, n)).collect();
    println!("PCEXEC cycle {} stack {} : {}", cycle, stack_num, parts.join(" "));
    let h = &stack.stats.br_taken;
    let mut keys: Vec<&u32> = h.keys().collect();
    keys.sort();
    let parts: Vec<String> = keys.iter().map(|k| format!("{}{:X}={}", if **k >> 16 != 0 { "b" } else { "l" }, **k & 0xFFFF, h[*k])).collect();
    println!("BRTAKEN cycle {} stack {} : {}", cycle, stack_num, parts.join(" "));
}

/// AI [365] (Alex): BUSYRING, cumulative counts from this stack's cores (DRAEM_MONITOR=1, every PCSTAT_EVERY). Each list has one
/// number per ring, in the order of the stack the ring lives on (stack 0..7). posts busy / grow = entries published (slot stores;
/// grow = spawner-growth entries), remote = of those, by cores on another stack; takes = entries claimed (head tickets), remote
/// likewise; gate = spawner-growth gate reads of that ring's count, blocked = of all gate reads, how many found entries waiting;
/// look-past = idle cores whose own ring had nothing: how many passed the 1/3 roll and looked at the other 7 rings.
fn report_busy_rings(stack: &Stack, stack_num: usize, cycle: i32, fw: &FwLabels) {
    if fw.br_grow_gate_pc == 0 {
        return;
    }
    let b = &stack.stats.busy;
    let mut by_stack = [0usize; BUSY_RINGS]; // ring t of the ring on stack st
    for t in 0..BUSY_RINGS {
        by_stack[busy_ring_window(t)] = t;
    }
    let list = |f: &dyn Fn(usize) -> u64| -> String { by_stack.iter().map(|&t| f(t).to_string()).collect::<Vec<_>>().join(",") };
    let exec = |isb: usize, pc: u16| stack.stats.pc_exec[isb * 4096 + ((pc as usize / 4) & 4095)];
    let taken = |isb: usize, pc: u16| *stack.stats.br_taken.get(&(((isb as u32) << 16) | pc as u32)).unwrap_or(&0);
    println!(
        "BUSYRING cycle {} stack {} | posts busy {} grow {} | remote busy {} grow {} | takes {} remote {} | gate {} blocked {} of {} | look-past leaf {} of {} branch {} of {}",
        cycle,
        stack_num,
        list(&|t| b.post[t][0]),
        list(&|t| b.post[t][1]),
        list(&|t| b.post_remote[t][0]),
        list(&|t| b.post_remote[t][1]),
        list(&|t| b.take[t]),
        list(&|t| b.take_remote[t]),
        list(&|t| b.gate_check[t]),
        taken(1, fw.br_grow_gate_br_pc),
        exec(1, fw.br_grow_gate_br_pc),
        taken(0, fw.pk_roll_pcs[0]),
        exec(0, fw.pk_roll_pcs[0]),
        taken(1, fw.pk_roll_pcs[1]),
        exec(1, fw.pk_roll_pcs[1]),
    );
}

/// DRAMPC: the 25 PCs (and target stacks) issuing the most DRAM requests on this stack, cumulative.
fn report_dram_pcs(stack: &Stack, stack_num: usize, cycle: i32) {
    let h = &stack.stats.dram_pc;
    let mut v: Vec<(u64, usize)> = h.iter().enumerate().filter(|(_, n)| **n > 0).map(|(i, n)| (*n, i)).collect();
    v.sort_unstable_by(|a, b| b.0.cmp(&a.0));
    for (n, i) in v.iter().take(25) {
        let (isb, pcw, tgt) = (i / (4096 * MAX_STACKS), (i / MAX_STACKS) % 4096, i % MAX_STACKS);
        println!("DRAMPC cycle {} stack {} {} pc {:04X} -> stack {} n {} ({:.2}/cyc)", cycle, stack_num, if isb == 1 { "branch" } else { "leaf" }, pcw * 4, tgt, n, *n as f64 / cycle.max(1) as f64);
    }
}

/// AI debug [65] / [88]: cores still holding getowner (with the owner context's registers and the SRAM header words), and the 25
/// most common context PCs (PCHIST).
fn report_context_pcs(stack: &Stack, stack_num: usize) {
    let mut hist: std::collections::HashMap<(u32, u16), u32> = std::collections::HashMap::new();
    for core in stack.cores.iter() {
        let (own, pcs, run, isb) = core.debug_state();
        if own >= 0 {
            println!("OWNER_HELD core {} owner_ctx {} pcs {:?} runnable {:?} branch {}", core.get_core_id(), own, pcs, run, isb);
            let regs: Vec<String> = (0..16).map(|r| format!("{:X}", core.debug_reg(own as usize, r))).collect();
            println!("OWNER_REGS core {} r[{}] hdr {:X} {:X} {:X} {:X} {:X} clone {}", core.get_core_id(), regs.join(" "), core.read_sram_word(&0x30u16), core.read_sram_word(&0x34u16), core.read_sram_word(&0x38u16), core.read_sram_word(&0x3Cu16), core.read_sram_word(&0x40u16), core.read_sram_word(&((SRAM_SIZE - 16) as u16)));
        }
        for p in pcs.iter() {
            *hist.entry((isb, *p)).or_insert(0) += 1;
        }
    }
    let mut v: Vec<_> = hist.into_iter().collect();
    v.sort_by(|a, b| b.1.cmp(&a.1));
    for ((isb, p), n) in v.iter().take(25) {
        println!("PCHIST stack {} {} pc {:04X} contexts {}", stack_num, if *isb == 1 { "branch" } else { "leaf" }, p, n);
    }
}

/// AI debug [68]: primary-ray supply. Branch tile state per core (tile gate, TILE_DATA_COUNT, TILE_IS_ACTIVE, rays spawned /
/// forwarded), the tile queue header and the spawned-ray pool headers.
fn report_tiles(stack: &Stack, stack_num: usize, fw: &FwLabels) {
    let (ga, ca, aa, sa, fa) = (fw.br_grab_from_tile, fw.br_tile_data_count, fw.br_tile_is_active, fw.br_rays_spawned_from_tile, fw.br_rays_forwarded_from_tile);
    println!("TILE_ADDRS {:04X} {:04X} {:04X} {:04X} {:04X}", ga, ca, aa, sa, fa);
    let (mut gated, mut active, mut tiles_open, mut nb) = (0u32, 0u32, 0u32, 0u32);
    for core in stack.cores.iter() {
        if !is_branch_core(core) {
            continue;
        }
        nb += 1;
        let g = core.read_sram_word(&ga);
        let cnt = core.read_sram_word(&ca);
        let act = core.read_sram_word(&aa);
        if g != 0 {
            gated += 1;
        }
        if act != 0 {
            active += 1;
        }
        if act != 0 && cnt <= 255 {
            tiles_open += 1;
            println!("TILE_CORE core {} gate {} count {} active {} spawned {} forwarded {}", core.get_core_id(), g, cnt, act, core.read_sram_word(&sa), core.read_sram_word(&fa));
        }
    }
    println!("TILE_SUMMARY stack {} branch_cores {} gate_taken {} tile_active {} tile_unfinished {}", stack_num, nb, gated, active, tiles_open);
    let dram = &stack.dram_stack;
    if hosts(stack_num, 6) {
        let tq = woff(6) + TILE_QUEUE_LOW;
        println!("TILE_QUEUE head {} tail {} count {}", dram_read_word(dram, tq), dram_read_word(dram, tq + 4), dram_read_word(dram, tq + 8) as i32);
    }
    for pl in [1usize, 3, 5, 7] {
        if !hosts(stack_num, pl) {
            continue;
        }
        let sp = woff(pl) + POOL_LOW;
        println!("SPAWNED_POOL pool {} head {} tail {} count {}", pl / 2, dram_read_word(dram, sp), dram_read_word(dram, sp + 4), dram_read_word(dram, sp + 8) as i32);
    }
}

/// Firmware counters for stack 0 (FW_COUNTERS), copied by the stack that holds them.
fn publish_fw_counters(stack: &Stack, stack_num: usize, cycle: i32, fw: &FwLabels) {
    let fc = &FW_COUNTERS;
    let dram = &stack.dram_stack;
    if hosts(stack_num, 7) {
        fc.rays_completed[cycle as usize & 1].store(dram_read_word(dram, woff(7) + RAYS_COMPLETED_LOW), Relaxed);
    }
    if cycle % CONTROL_EVERY == CONTROL_EVERY - 1 { // frame-completion inputs, read by stack 0 next cycle
        if hosts(stack_num, 6) {
            fc.tiles_left.store(dram_read_word(dram, woff(6) + TILE_QUEUE_LOW + 8), Relaxed);
        }
        for pl in [1usize, 3, 5, 7] {
            if hosts(stack_num, pl) {
                fc.pool[pl / 2].store(dram_read_word(dram, woff(pl) + POOL_LOW + 8), Relaxed);
            }
        }
        if hosts(stack_num, 2) {
            fc.in_flight.store(dram_read_word(dram, woff(2) + RAYS_IN_FLIGHT_LOW), Relaxed);
        }
        let ta = fw.br_tile_is_active;
        let act = stack.cores.iter().filter(|c| is_branch_core(c) && c.read_sram_word(&ta) & 0xFFFF != 0).count() as u32;
        fc.active_tiles[stack_num].store(act, Relaxed); // branch cores holding a tile
    }
    if cycle % INFLIGHT_EVERY == INFLIGHT_EVERY - 1 { // this stack's counts for the INFLIGHT line
        fc.real_done[stack_num].store(stack.stats.real_done, Relaxed);
        fc.leaf_hits[stack_num].store(stack.stats.leaf_hits, Relaxed);
        fc.branch_hits[stack_num].store(stack.stats.branch_hits, Relaxed);
    }
}

/// AI debug [147]: branch local-queue audit. Per branch core and queue (even at LOCAL_RAY_QUEUE, receiver at +1036): head +0,
/// tail +4, count +8, used +2072 and filled slots (byte 63 of the 16 slots from +12). Invariants: 0 <= count <= used <= 16,
/// filled <= used, (tail - head) / 64 = count. Prints the sums, how many queues break each one, up to 6 offending cores, the
/// branch SRAM high-water (BRSRAM) and the spawned-pool headers.
fn report_local_queues(stack: &Stack, stack_num: usize, cycle: i32, end_cycle: u64, fw: &FwLabels) {
    let (bra, blq) = (fw.br_ray_array, fw.br_local_ray_queue);
    let (mut nb, mut held) = (0i64, 0i64);
    let mut sc = [0i64; 2];
    let mut su = [0i64; 2];
    let mut sf = [0i64; 2];
    let mut sd = [0i64; 2];
    let (mut c_big, mut c_neg, mut u_bad, mut c_gt_u, mut d_ne_c, mut f_gt_u) = (0, 0, 0, 0, 0, 0);
    let mut shown = 0;
    for core in stack.cores.iter() {
        if !is_branch_core(core) {
            continue;
        }
        nb += 1;
        for k in 0..16u16 {
            if core.read_sram_byte_unsigned(&(bra + 64 * k + 63)) != 0 {
                held += 1;
            }
        }
        let mut v = [(0i64, 0i64, 0i64, 0i64, 0i64); 2];
        for qi in 0..2usize {
            let q = blq + 1036 * qi as u16;
            let h = core.read_sram_word(&q) as i32 as i64;
            let t = core.read_sram_word(&(q + 4)) as i32 as i64;
            let c = core.read_sram_word(&(q + 8)) as i32 as i64;
            let u = core.read_sram_word(&(q + 2072)) as i32 as i64;
            let mut f = 0i64;
            for k in 0..16u16 {
                if core.read_sram_byte_unsigned(&(q + 12 + 64 * k + 63)) != 0 {
                    f += 1;
                }
            }
            sc[qi] += c;
            su[qi] += u;
            sf[qi] += f;
            sd[qi] += (t - h) / 64;
            v[qi] = (h, t, c, u, f);
        }
        let bad = v.iter().any(|&(h, t, c, u, f)| c > 16 || c < 0 || u > 16 || u < 0 || c > u || (t - h) / 64 != c || f > u);
        for &(h, t, c, u, f) in v.iter() {
            if c > 16 { c_big += 1; }
            if c < 0 { c_neg += 1; }
            if u > 16 || u < 0 { u_bad += 1; }
            if c > u { c_gt_u += 1; }
            if (t - h) / 64 != c { d_ne_c += 1; }
            if f > u { f_gt_u += 1; }
        }
        if bad && shown < 6 {
            shown += 1;
            let (_, pcs, _, _) = core.debug_state();
            println!("LQBAD cycle {} core {} even h {} t {} c {} u {} f {} | recv h {} t {} c {} u {} f {} | pcs {}", cycle, core.get_core_id(), v[0].0, v[0].1, v[0].2, v[0].3, v[0].4, v[1].0, v[1].1, v[1].2, v[1].3, v[1].4, pcs.iter().map(|p| format!("{:04X}", p)).collect::<Vec<_>>().join(","));
        }
    }
    { // AI [B1]: branch SRAM high-water: nodes + spine geometry end (BR_GEO_END); the interrupt vectors start at SRAM_SIZE - 256
        let ge = fw.br_geo_end;
        let mut mx = 0u32;
        let mut mxc = 0u32;
        for core in stack.cores.iter() {
            if !is_branch_core(core) {
                continue;
            }
            let e = core.read_sram_word(&ge);
            if e > mx {
                mx = e;
                mxc = core.get_core_id();
            }
        }
        println!("BRSRAM cycle {} stack {} max_geo_end {} (core {}) limit {}{}", cycle, stack_num, mx, mxc, SRAM_SIZE - 256, if mx as usize > SRAM_SIZE - 256 { " OVERFLOW" } else { "" });
    }
    println!("LQAUDIT cycle {} stack {} branch_cores {} held {} even c {} u {} filled {} tail-head {} | recv c {} u {} filled {} tail-head {} | queues: c>16 {} c<0 {} u_bad {} c>u {} (t-h)!=c {} f>u {}", cycle, stack_num, nb, held, sc[0], su[0], sf[0], sd[0], sc[1], su[1], sf[1], sd[1], c_big, c_neg, u_bad, c_gt_u, d_ne_c, f_gt_u);
    if cycle as u64 != end_cycle {
        let dram = &stack.dram_stack;
        for pl in [1usize, 3, 5, 7] {
            if !hosts(stack_num, pl) {
                continue;
            }
            let sp = woff(pl) + POOL_LOW;
            println!("SPAWNED_POOL cycle {} pool {} head {} tail {} count {}", cycle, pl / 2, dram_read_word(dram, sp), dram_read_word(dram, sp + 4), dram_read_word(dram, sp + 8) as i32);
        }
    }
}

/// AI debug [75]: where in-flight rays sit inside cores: contexts holding an active ray (RAY_ARRAY byte 63 x 16), branch local
/// SRAM queues (even +8, receiver +1044), leaf local queue (RAY_QUEUE_CNT). Sums per stack.
fn report_rays_in_cores(stack: &Stack, stack_num: usize, fw: &FwLabels) {
    let (bra, blq, lra, lrq) = (fw.br_ray_array, fw.br_local_ray_queue, fw.lf_ray_array, fw.lf_ray_queue_cnt);
    let (mut held_b, mut held_l, mut even, mut odd, mut leafq) = (0i64, 0i64, 0i64, 0i64, 0i64);
    for core in stack.cores.iter() {
        let isb = is_branch_core(core);
        let ra = if isb { bra } else { lra };
        let mut h = 0;
        for k in 0..16u16 {
            if core.read_sram_byte_unsigned(&(ra + 64 * k + 63)) != 0 {
                h += 1;
            }
        }
        if isb {
            held_b += h;
            even += core.read_sram_word(&(blq + 8)) as i32 as i64;
            odd += core.read_sram_word(&(blq + 1044)) as i32 as i64;
        } else {
            held_l += h;
            leafq += core.read_sram_word(&lrq) as i32 as i64;
        }
    }
    println!("RAYS_IN_CORES stack {} held_branch {} held_leaf {} branch_local_even {} branch_local_recv {} leaf_local {} (addrs {:04X} {:04X} {:04X} {:04X})", stack_num, held_b, held_l, even, odd, leafq, bra, blq, lra, lrq);
}

/// AI debug [79]: branch contexts waiting in ENSURE_RAY_POOL_SLOT_READY (r2 = slot address), and per pool the slots that are
/// published but not taken yet (seq % 64 == 1).
fn report_pool_waits(stack: &Stack, stack_num: usize, fw: &FwLabels) {
    let p0 = fw.br_pool_slot_pc;
    let mut shown = 0;
    for core in stack.cores.iter() {
        if !is_branch_core(core) {
            continue;
        }
        let (_, pcs, _, _) = core.debug_state();
        for (c, pc) in pcs.iter().enumerate() {
            if p0 != 0 && *pc >= p0.wrapping_sub(4) && *pc <= p0 + 8 && shown < 40 {
                shown += 1;
                println!("POOL_WAIT core {} ctx {} pc {:04X} r2 {} r3 {} r14 {}", core.get_core_id(), c, pc, core.debug_reg(c, 2), core.debug_reg(c, 3), core.debug_reg(c, 14));
            }
        }
    }
    let dram = &stack.dram_stack;
    for pl in [1usize, 3, 5, 7] {
        if !hosts(stack_num, pl) {
            continue;
        }
        let base = woff(pl) + POOL_LOW;
        let tail = dram_read_word(dram, base + 4) as usize & 0x00FF_FFFF;
        let ready: Vec<String> = (0..(tail / 64).min(20000)).filter(|k| dram_read_word(dram, base + 12 + 64 * k + 32) % 64 == 1).map(|k| format!("{}", 64 * k)).collect();
        println!("POOL_READY_SLOTS {} [{}]", ready.len(), ready.iter().take(60).cloned().collect::<Vec<_>>().join(" "));
    }
}

/// AI debug [82]: leaf contexts holding a ray (byte 63 of the ray at r0): the count, plus up to 8 with their ray words and last
/// 48 PCs (DRAEM_DEBUG_HIST).
fn report_busy_leaves(stack: &Stack, stack_num: usize) {
    let (mut busy, mut shown) = (0, 0);
    for core in stack.cores.iter() {
        if is_branch_core(core) {
            continue;
        }
        for c in 0..16usize {
            let r0 = core.debug_reg(c, 0) as u16;
            if r0 as usize + 64 > 16384 || r0 & 3 != 0 {
                continue;
            }
            if core.read_sram_byte_unsigned(&(r0 + 63)) == 0 {
                continue;
            }
            busy += 1;
            if shown < 8 {
                shown += 1;
                let w: Vec<String> = (0..16u16).map(|k| format!("{:08X}", core.read_sram_word(&(r0 + 4 * k)))).collect();
                println!("LEAF_BUSY core {} ctx {} r0 {:04X} r1 {:04X} ray [{}]", core.get_core_id(), c, r0, core.debug_reg(c, 1), w.join(" "));
                println!("LEAF_BUSY_HIST core {} ctx {} {}", core.get_core_id(), c, core.debug_hist(c, 48));
            }
        }
    }
    println!("LEAF_BUSY_COUNT stack {} {}", stack_num, busy);
}

/// AI debug [91]: contexts spinning in ENSURE_SPACE_IN_QUEUE (blocked DRAM pushes): one PUSHCTX line each, BACKRAY lines for
/// pushes back up into the root (AI [92]), and the 30 largest (own queue, target queue = r9 - 8) groups (PUSHWAIT).
fn report_push_waits(stack: &Stack, stack_num: usize, fw: &FwLabels) {
    const ROOT_QUEUE: u64 = 1_115_000_000; // the root node's queue (and its receiver at +32612)
    let (bp, lp) = (fw.br_peek_pc, fw.lf_peek_pc);
    let mut h: BTreeMap<(u32, u32, u32), u32> = BTreeMap::new();
    for core in stack.cores.iter() {
        let isb = core.read_sram_word(&0x38u16);
        let p0 = if isb != 0 { bp } else { lp };
        let (_, pcs, _, _) = core.debug_state();
        for (c, pc) in pcs.iter().enumerate() {
            if *pc != p0 && *pc != p0 + 4 {
                continue;
            }
            *h.entry((isb, core.read_sram_word(&0x34u16), core.debug_reg(c, 9).wrapping_sub(8))).or_insert(0) += 1;
            let own64 = own_queue(core);
            let tg64 = ((core.debug_membits(c) as u64) << 32) | core.debug_reg(c, 9).wrapping_sub(8) as u64;
            println!("PUSHCTX core {} ctx {} own {} target {}", core.get_core_id(), c, own64, tg64);
            let back_to_root = (tg64 == ROOT_QUEUE || tg64 == ROOT_QUEUE + RECV_QUEUE_OFF as u64) && own64 != ROOT_QUEUE;
            let root_to_node = own64 == ROOT_QUEUE && tg64 == 8723751168 && core.get_core_id() % 16 == 0;
            if isb != 0 && (back_to_root || root_to_node) {
                let r0 = core.debug_reg(c, 0) as u16;
                let r1 = core.debug_reg(c, 1) as u16;
                let ray: Vec<String> = (0..16u16).map(|k| format!("{:08X}", core.read_sram_word(&(r0.wrapping_add(4 * k) & 0xFFFC)))).collect();
                let node: Vec<String> = (0..12u16).map(|k| format!("{:08X}", core.read_sram_word(&(r1.wrapping_add(4 * k) & 0xFFFC)))).collect();
                println!("BACKRAY core {} ctx {} own {} target {} r0 {:04X} r1 {:04X} ray [{}] node [{}] hist {}", core.get_core_id(), c, own64, tg64, r0, r1, ray.join(" "), node.join(" "), core.debug_hist(c, 64));
            }
        }
    }
    let mut v: Vec<_> = h.into_iter().collect();
    v.sort_by(|a, b| b.1.cmp(&a.1));
    for ((isb, from, to), n) in v.iter().take(30) {
        println!("PUSHWAIT stack {} {} from_q {} to_q {} contexts {}", stack_num, if *isb != 0 { "branch" } else { "leaf" }, from, to, n);
    }
}

/// Offsets of the ray queues allocated in this stack's DRAM (queue_region_low upward, 64 KB apart, up to 4000).
fn stack_queue_offsets(stack: &Stack, stack_num: usize) -> impl Iterator<Item = usize> {
    let bytes = stack.dram_stack.len() * 4;
    let base = queue_region_low(stack_num);
    (0..4000usize).map(move |k| base + k * QUEUE_BYTES).take_while(move |q| q + QUEUE_BYTES <= bytes)
}

/// AI [127] (Alex): the owner count (header +24) of every node queue in this stack, as full-address=owners (queues with no owners
/// left out; n = queues printed). Queue address -> node: the NODE ADDRESS lines at startup.
fn report_node_owners(stack: &Stack, stack_num: usize, cycle: i32) {
    let (mut n, mut total) = (0u32, 0i64);
    let mut parts: Vec<String> = Vec::new();
    for q in stack_queue_offsets(stack, stack_num) {
        let own = dram_read_word(&stack.dram_stack, q + 24) as i32;
        if own > 0 && own < 9000 {
            n += 1;
            total += own as i64;
            parts.push(format!("{}={}", (stack_num * stack_bytes()) as u64 + q as u64, own));
        }
    }
    println!("NODEOWN cycle {} stack {} n {} total {} : {}", cycle, stack_num, n, total, parts.join(" "));
}

/// AI debug [119]: contexts waiting for a queue's writer lock (ENSURE_NO_WRITERS peek, lock address = r9 - 20) when 3 or more
/// wait on one queue, and the header of every busy queue in this stack (count +8, lock +20, owners +24, receiver count).
fn report_lock_waits(stack: &Stack, stack_num: usize, fw: &FwLabels) {
    let (bl, ll) = (fw.br_peek66_pc as u32, fw.lf_peek66_pc as u32);
    let mut lw: BTreeMap<(u32, u64), u32> = BTreeMap::new();
    for core in stack.cores.iter() {
        let isb = core.read_sram_word(&0x38u16);
        let p0 = if isb != 0 { bl } else { ll };
        let (_, pcs, _, _) = core.debug_state();
        for (c, pc) in pcs.iter().enumerate() {
            let pc = *pc as u32;
            if p0 != 0 && pc + 4 >= p0 && pc <= p0 + 4 {
                let a = ((core.debug_membits(c) as u64) << 32) | core.debug_reg(c, 9).wrapping_sub(20) as u64;
                *lw.entry((isb, a)).or_insert(0) += 1;
            }
        }
    }
    for ((isb, a), n) in lw.iter() {
        if *n >= 3 {
            println!("LOCKWAIT stack {} {} queue {} contexts {}", stack_num, if *isb != 0 { "branch" } else { "leaf" }, a, n);
        }
    }
    if stack_num >= 8 {
        return;
    }
    let dram = &stack.dram_stack;
    let bytes = dram.len() * 4;
    for q in stack_queue_offsets(stack, stack_num) {
        let (cnt, lock, own) = (dram_read_word(dram, q + 8) as i32, dram_read_word(dram, q + 20) as i32, dram_read_word(dram, q + 24) as i32);
        let rc = if q + RECV_QUEUE_OFF + 12 <= bytes && (q + RECV_QUEUE_OFF) % 4 == 0 { dram_read_word(dram, q + RECV_QUEUE_OFF + 8) as i32 } else { 0 };
        if cnt >= 128 || lock != 0 || rc >= 128 {
            println!("QHDR stack {} queue {} count {} lock {} owners {} recv_count {}", stack_num, (stack_num * stack_bytes()) as u64 + q as u64, cnt, lock, own, rc);
        }
    }
}

/// AI [111]: contexts in the direct-send handshake (SEND_RAY_LOOP / send_ray_loop) and who they wait on; then AI debug [92]: every
/// core's own queue and context PCs (CORESTATE).
fn report_send_waits(stack: &Stack, fw: &FwLabels) {
    let (b0, b1) = (fw.br_send_pcs.0 as u32, fw.br_send_pcs.1 as u32);
    let (l0, l1) = (fw.lf_send_pcs.0 as u32, fw.lf_send_pcs.1 as u32);
    for core in stack.cores.iter() {
        let (_, pcs, _, _) = core.debug_state();
        let isb = is_branch_core(core);
        for (c, p) in pcs.iter().enumerate() {
            let p = *p as u32;
            let waiting = if isb { p >= b0 && p < b1 } else { p >= l0 && p < l1 };
            if waiting {
                let tgt = if isb { core.debug_reg(c, 6) } else { core.debug_reg(c, 9) } & 0xFFFF;
                let n = core.debug_reg(c, 1) as u16;
                println!("SENDWAIT core {} ctx {} pc {:04X} branch {} target {} node_id {} node_queue {:X}", core.get_core_id(), c, p, isb as u8, tgt, core.read_sram_word(&n.wrapping_add(44)), core.read_sram_word(&n.wrapping_add(36)));
            }
        }
    }
    for core in stack.cores.iter() {
        let (_, pcs, _, _) = core.debug_state();
        println!("CORESTATE {} {} {} {}", core.get_core_id(), core.read_sram_word(&0x38u16), own_queue(core), pcs.iter().map(|p| format!("{:X}", p)).collect::<Vec<_>>().join(","));
    }
}

/// AI debug [72]: boot-table entries of cores that rebooted as clones (bit 30 of word 1).
fn report_clone_entries(stack: &Stack) {
    let dram = &stack.dram_stack;
    let mut v = Vec::new();
    for c in 0..8192usize {
        let w1 = dram_read_word(dram, BOOT_TABLE_LOW + 8 * c + 4);
        if (w1 >> 30) & 1 == 1 {
            v.push(format!("{}:{}/{}{}", c, dram_read_word(dram, BOOT_TABLE_LOW + 8 * c), w1 & 0x3FFF_FFFF, if w1 >> 31 == 1 { "B" } else { "L" }));
        }
    }
    println!("CLONE_ENTRIES {} {}", v.len(), v.join(" "));
}

/// AI debug [70]: how many of this stack's cores point at each queue (SRAM RAY_QUEUE_LOW 0x34).
fn report_queue_pointers(stack: &Stack, stack_num: usize) {
    let mut qm: BTreeMap<u32, u32> = BTreeMap::new();
    for core in stack.cores.iter() {
        *qm.entry(core.read_sram_word(&0x34u16)).or_insert(0) += 1;
    }
    println!("QOWN stack {} {}", stack_num, qm.iter().map(|(a, n)| format!("{}:{}", a, n)).collect::<Vec<_>>().join(" "));
}

/// AI [162]: cloning state. Per stack: ownerless node queues holding rays (and their rays), those at >= 128 (must be flagged),
/// rays in this stack's idle-tree leaf queues, branch cores (all stacks) and IDLE_CNT. Stack 0 also: EMERGSTAT (emergency queue
/// length, entries pushed / popped, flags set, sweep cursor). At a snapshot the >= 128 queues and the flags go to the
/// CLONE_INVARIANT check.
fn report_clone_state(stack: &Stack, stack_num: usize, cycle: i32, snap: bool, queue_dump_list: &[(u32, u32, u64)]) {
    let dram = &stack.dram_stack;
    let (mut on, mut orays, mut o128) = (0u64, 0u64, 0u64);
    let mut ge128: Vec<u32> = Vec::new();
    for (q, (_nid, _isb, addr)) in queue_dump_list.iter().enumerate() {
        if phys_stack(*addr as usize) != stack_num {
            continue;
        }
        let base = phys_off(*addr as usize);
        let c = dram_read_word(dram, base + 8) as i32;
        let own = dram_read_word(dram, base + 24) as i32;
        if own == 0 && c > 0 {
            on += 1;
            orays += c as u64;
            if c >= 128 {
                o128 += 1;
                ge128.push(q as u32);
            }
        }
    }
    let mut tree = 0i64;
    for q in 0..BUSY_RINGS {
        let st = busy_ring_window(q);
        if !hosts(stack_num, st) {
            continue;
        }
        tree += dram_read_word(dram, woff(st) + IDLE_TREE_LEAF_LOW + q * BUSY_RING_BYTES + 8) as i32 as i64;
    }
    BRCORE_N[stack_num].store(stack.cores.iter().filter(|c| is_branch_core(c)).count() as u64, Relaxed);
    println!("CLONESTAT cycle {} stack {} orphans {} orphan_rays {} orphans_ge128 {} idle_tree {} branch_cores {} idle_cnt {} br_cnt {}", cycle, stack_num, on, orays, o128, tree, BRCORE_N.iter().map(|a| a.load(Relaxed)).sum::<u64>(), dram_read_word(dram, IDLE_CNT_OFF) as i32, dram_read_word(dram, BR_CNT_OFF) as i32);
    if stack_num == 0 {
        let e = EMERGENCY_QUEUE_LOW;
        let flags = (0..queue_dump_list.len()).filter(|q| dram_read_word(dram, EMERGENCY_FLAGS_LOW + 4 * q) != 0).count();
        println!("EMERGSTAT cycle {} len {} pushed {} popped {} flags {} sweep_cursor {}", cycle, dram_read_word(dram, e + 8) as i32, dram_read_word(dram, e + 4) / 4, dram_read_word(dram, e) / 4, flags, dram_read_word(dram, SWEEP_HEADER_LOW));
        if snap {
            *END_FLAGS.lock().unwrap() = (0..queue_dump_list.len()).map(|q| dram_read_word(dram, EMERGENCY_FLAGS_LOW + 4 * q)).collect();
        }
    }
    if snap {
        END_ORPHANS.lock().unwrap().extend(ge128);
    }
}

/// Every non-empty node queue in this stack (count / head / tail, the branch receiver count, AI [70] the owner list state).
fn report_queues(stack: &Stack, stack_num: usize, queue_dump_list: &[(u32, u32, u64)]) {
    let dram = &stack.dram_stack;
    for (nid, is_branch, addr) in queue_dump_list {
        if phys_stack(*addr as usize) != stack_num {
            continue;
        }
        let base = phys_off(*addr as usize);
        let (h, t, c) = (dram_read_word(dram, base), dram_read_word(dram, base + 4), dram_read_word(dram, base + 8) as i32);
        let rc = if *is_branch != 0 { dram_read_word(dram, base + RECV_QUEUE_OFF + 8) as i32 } else { 0 };
        if c != 0 || h != t || rc != 0 {
            println!("QDUMP node {} addr {} branch {} count {} head {} tail {} recv_count {} owners {} lock {} ticket {} serving {}", nid, addr, is_branch, c, h, t, rc, dram_read_word(dram, base + 24) as i32, dram_read_word(dram, base + 20) as i32, dram_read_word(dram, base + 12), dram_read_word(dram, base + 16));
        }
    }
}

// ============================================================================================================================
// Stack 0: progress lines, frame completion, stall detection and run control
// ============================================================================================================================

/// RAYS_COMPLETED as of the previous cycle (FW_COUNTERS slot the holder wrote last cycle).
fn rays_completed_seen(cycle: i32) -> u32 {
    FW_COUNTERS.rays_completed[(cycle as usize + 1) & 1].load(Relaxed)
}

fn stack0_control(stack: &Stack, cycle: i32, end_cycle: u64, snap: bool, p: &mut ckpt::ThreadVars, sh: &ThreadShared) {
    let dram = &stack.dram_stack;
    if snap && sh.settings.dump_results {
        dump_result_buffer(dram, cycle);
    }
    if cycle as u64 == end_cycle {
        println!("FINAL RAYS_COMPLETED: {} of MAX_RAYS {}", rays_completed_seen(cycle), MAX_RAYS);
        sh.done.store(true, Ordering::Release);
    }
    if rays_completed_seen(cycle) != p.traversals_done_so_far {
        p.traversals_done_so_far = rays_completed_seen(cycle);
        p.last_progress_cycle = cycle as u64;
        if p.traversals_done_so_far % 10 == 0 || p.traversals_done_so_far < 10 {
            println!("TRAVERSALS DONE: {} (cycle {})", p.traversals_done_so_far, cycle);
        }
    }
    let c = cycle as u64;
    if c > STALL_WARMUP && (p.traversals_done_so_far > 0 || c > STALL_ARM_LATE) && c - p.last_progress_cycle > STALL_WINDOW && STOP_AT.load(Relaxed) == u64::MAX && sh.settings.stall_stop {
        println!("STALL DETECTED at cycle {}: no traversal since cycle {}; dumping and stopping", cycle, p.last_progress_cycle);
        STOP_AT.store(c + 1000, Relaxed);
    }
    if cycle % INFLIGHT_EVERY == 0 { // rays in flight, real finished rays, triangle hits (summed over the stacks)
        let fc = &FW_COUNTERS;
        let sum = |a: &[AtomicU64]| a.iter().map(|x| x.load(Relaxed)).sum::<u64>();
        println!("INFLIGHT cycle {} real_done {} retired {} inflight {} leaf_hits {} branch_hits {} emerg_q {} emerg_flags {}",
            cycle, sum(&fc.real_done), rays_completed_seen(cycle), fc.in_flight.load(Relaxed) as i32,
            sum(&fc.leaf_hits), sum(&fc.branch_hits), dram_read_word(dram, EMERGENCY_QUEUE_LOW + 8) as i32,
            (0..16384usize).filter(|q| dram_read_word(dram, EMERGENCY_FLAGS_LOW + 4 * q) != 0).count());
    }
    snapshot_control(cycle, end_cycle);
    if cycle % CONTROL_EVERY == 0 && cycle > STALL_WARMUP as i32 && STOP_AT.load(Relaxed) == u64::MAX {
        check_frame(dram, cycle, p);
    }
    ckpt::poll_flag(c); // checkpoint_now.flag (every 10K cycles)
    if cycle % CONTROL_EVERY == 0 && STOP_AT.load(Relaxed) == u64::MAX && Path::new("stop_run.flag").exists() {
        println!("STOP FLAG at cycle {}; dumping and stopping", cycle);
        STOP_AT.store(c + 1000, Relaxed);
    }
    if cycle % CONTROL_EVERY == 0 && Path::new("pause_run.flag").exists() {
        pause_run(cycle);
    }
}

/// DRAEM_DUMP_RESULTS=1: the result buffer as raw little-endian words, and the frame buffer as a PPM image (sim_logs).
fn dump_result_buffer(dram: &[u32], cycle: i32) {
    let _ = create_dir_all("sim_logs");
    let path = format!("sim_logs/result_buffer_c{}.bin", cycle);
    let (s, n) = (RESULT_BUF_LOW / 4, FRAME_W * FRAME_H * 256 / 4);
    let mut bytes: Vec<u8> = Vec::with_capacity(n * 4);
    for w in &dram[s..s + n] {
        bytes.extend_from_slice(&w.to_le_bytes());
    }
    match fs::write(&path, &bytes) {
        Ok(_) => println!("RESULT DUMP {} ({} bytes)", path, bytes.len()),
        Err(e) => println!("RESULT DUMP FAILED {}: {}", path, e),
    }
    let fpath = format!("sim_logs/frame_c{}.ppm", cycle);
    let mut img: Vec<u8> = format!("P6\n{} {}\n255\n", FRAME_W, FRAME_H).into_bytes();
    for w in &dram[FRAME_BUF_LOW / 4..FRAME_BUF_LOW / 4 + FRAME_W * FRAME_H] {
        img.push(*w as u8);
        img.push((*w >> 8) as u8);
        img.push((*w >> 16) as u8);
    }
    match fs::write(&fpath, &img) {
        Ok(_) => println!("FRAME DUMP {}", fpath),
        Err(e) => println!("FRAME DUMP FAILED {}: {}", fpath, e),
    }
}

/// AI [162b]: dump_now.flag = the end-of-run dumps 1000 cycles from now while the run continues (the flag is deleted, so it
/// fires once); one cycle after the snapshot, the CLONE_INVARIANT check of what every stack pushed.
fn snapshot_control(cycle: i32, end_cycle: u64) {
    let c = cycle as u64;
    if cycle % CONTROL_EVERY == 0 && Path::new("dump_now.flag").exists() && { let d = DUMP_AT.load(Relaxed); d == u64::MAX || d < c } && STOP_AT.load(Relaxed) == u64::MAX {
        let _ = fs::remove_file("dump_now.flag");
        println!("DUMP FLAG at cycle {}; snapshot dump at cycle {}, run continues", cycle, cycle + 1000);
        DUMP_AT.store(c + 1000, Relaxed);
    }
    if c == DUMP_AT.load(Relaxed) && c != end_cycle {
        println!("SNAPSHOT cycle {} RAYS_COMPLETED {}", cycle, rays_completed_seen(cycle));
    }
    if cycle > 0 && c - 1 == DUMP_AT.load(Relaxed) && c - 1 != end_cycle {
        let mut f = END_FLAGS.lock().unwrap();
        let mut o = END_ORPHANS.lock().unwrap();
        let unflagged: Vec<u32> = o.iter().cloned().filter(|q| f.get(*q as usize).copied().unwrap_or(0) == 0).collect();
        println!("CLONE_INVARIANT snapshot cycle {} orphans_ge128 {} unflagged {} {:?}", cycle - 1, o.len(), unflagged.len(), unflagged.iter().take(20).collect::<Vec<_>>());
        f.clear();
        o.clear();
    }
}

/// AI [163] (Alex): the run ends when the final pass has written every pixel (PIXEL_DONE), not when the rays are done. All rays
/// done = RAYS_COMPLETED >= MAX_RAYS (the final-pass trigger) is only reported. If the tile queue, pools and active tiles are
/// empty and RAYS_COMPLETED has not moved for 3 checks but is short, rays were lost (reported; the stall detector stops the
/// run later). RAYS_COMPLETED is in budget units; real finished rays are on the INFLIGHT line.
fn check_frame(dram: &[u32], cycle: i32, p: &mut ckpt::ThreadVars) {
    let fc = &FW_COUNTERS;
    let tiles = fc.tiles_left.load(Relaxed) as i32;
    let pool = fc.pool.iter().map(|a| a.load(Relaxed) as i32).sum::<i32>();
    let in_flight = fc.in_flight.load(Relaxed) as i32;
    let done_r = rays_completed_seen(cycle);
    let active: u32 = fc.active_tiles.iter().map(|a| a.load(Relaxed)).sum();
    let pix = dram_read_word(dram, PIXEL_DONE_ADDR);
    let sum = done_r as u64;
    if cycle % PCSTAT_EVERY == 0 {
        println!("FRAMESTAT cycle {} tiles_left {} active_tiles {} pool {} in_flight {} completed {} of {} pixels {} of {}", cycle, tiles, active, pool, in_flight, done_r, MAX_RAYS, pix, FRAME_PIXELS);
    }
    if !p.rays_done_reported && sum >= MAX_RAYS {
        p.rays_done_reported = true;
        println!("ALL RAYS DONE at cycle {}: RAYS_COMPLETED {}; final pass starting", cycle, done_r);
    }
    if tiles <= 0 && pool <= 0 && active == 0 && done_r > 0 && done_r == p.last_done_r {
        p.frame_done_checks += 1;
    } else {
        p.frame_done_checks = 0;
    }
    p.last_done_r = done_r;
    if p.frame_done_checks == 3 && sum < MAX_RAYS {
        println!("RAYS LOST at cycle {}: no work left but RAYS_COMPLETED {} < {} (short {}); the final pass cannot start", cycle, done_r, MAX_RAYS, MAX_RAYS - sum);
    }
    if pix != p.pixels_done_so_far {
        p.pixels_done_so_far = pix;
        p.last_progress_cycle = cycle as u64; // the final pass counts as progress for the stall detector
        if cycle % 100_000 == 0 {
            println!("PIXELS DONE {} of {} (cycle {})", pix, FRAME_PIXELS, cycle);
        }
    }
    if pix >= FRAME_PIXELS {
        println!("IMAGE COMPLETE at cycle {}: {} pixels written; dumping and stopping", cycle, pix);
        STOP_AT.store(cycle as u64 + 1000, Relaxed);
    }
}

/// AI [172] (Alex): pause_run.flag = pause between cycles (the flag is deleted). Stack 0 waits here, before the end-of-cycle
/// barrier, so every other stack thread blocks in barrier.wait() and the run continues exactly as if it had never paused.
/// resume_run.flag (deleted) continues; stop_run.flag while paused resumes and stops 1000 cycles later with the usual dump.
fn pause_run(cycle: i32) {
    let _ = fs::remove_file("pause_run.flag");
    let _ = fs::remove_file("resume_run.flag"); // a stale resume flag must not end the pause at once
    println!("PAUSED at cycle {} ({:?}); create resume_run.flag to continue", cycle, std::time::SystemTime::now());
    let _ = io::stdout().flush();
    loop {
        std::thread::sleep(std::time::Duration::from_secs(2));
        if Path::new("resume_run.flag").exists() {
            let _ = fs::remove_file("resume_run.flag");
            break;
        }
        if Path::new("stop_run.flag").exists() {
            if STOP_AT.load(Relaxed) == u64::MAX {
                println!("STOP FLAG while paused at cycle {}; dumping and stopping", cycle);
                STOP_AT.store(cycle as u64 + 1000, Relaxed);
            }
            break;
        }
    }
    println!("RESUMED at cycle {} ({:?})", cycle, std::time::SystemTime::now());
}
