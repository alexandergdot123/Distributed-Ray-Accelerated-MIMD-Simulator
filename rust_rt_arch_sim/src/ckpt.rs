// AI [ckpt] (Alex): whole-simulator checkpoints.
//
// SAVE
//   Checkpoints are taken only at the end-of-cycle barrier of a cycle that is a multiple of 10,000, when every stack thread is
//   idle at the same cycle. Triggers:
//     - checkpoint_now.flag in the working directory (checked by stack 0 every 10K cycles, deleted when seen), or
//     - DRAEM_CKPT_EVERY=N (cycles, rounded up to a multiple of 10K): one checkpoint every N cycles.
//   The cost while running is one atomic load per cycle per stack thread. While a checkpoint is written the run waits (each stack
//   thread writes its own part in parallel); bundling the parts into the final .zip happens on a background thread.
//   Output: <DRAEM_CKPT_DIR or sim_logs>/ckpt_c<cycle>.zip, containing
//     manifest.txt                 cycle, wall time, memory config, entry list
//     global.bin                   process-wide counters (statics in main.rs / memory.rs)
//     stack<N>.zip  (N = 0..7)     dram.bin    every non-zero 4 KB page of the stack's DRAM: (u32 page index, 4096 bytes)*, 0xFFFFFFFF
//                                  cores.bin   one record per core (ckpt_core.rs)
//                                  mem.bin     the stack's cache / DRAM model (ckpt_mem.rs)
//                                  thread.bin  the stack thread's loop state: pending far requests/replies, progress counters,
//                                              the stack's StackStats (PCEXEC / DRAMPC / BRTAKEN, hit counts), byte counters
//   Records are lists of named fields (ckpt_fmt.rs): fields that no longer exist are ignored on restore, and fields that are
//   missing keep the freshly built value, so a checkpoint still loads after the Rust code changes.
//
// RESTORE
//   DRAEM_RESTORE=<path to ckpt_c*.zip>. The simulator builds everything as usual (same placement / firmware build), then
//   overwrites the state from the checkpoint, applies an optional patch file, calls after_restore() below, and WAITS: create
//   ckpt_go.flag in the working directory to start (DRAEM_RESTORE_WAIT=0 starts at once). The run continues at cycle C + 1.
//   Patch file (DRAEM_RESTORE_PATCH, default restore_patch.txt if present), one change per line, numbers decimal or 0x hex:
//     dram <full address> <u32>          full address as the firmware sees it (membits << 32 | low; word aligned)
//     sram <core id> <byte address> <u32>
//     reg  <core id> <ctx> <reg> <u32>
//     pc   <core id> <ctx> <pc>
//     # comment
//   Not restored on purpose: the memory model's config/latencies (taken from the code you run), run-control state (stop/dump
//   cycles), debug watch PCs (recomputed from the firmware listing), the queue-invariant debug tracker (memory.rs QDbg).

use crate::ckpt_fmt::{C, Rec, RecR};
use crate::core::{LongDramOp, LongDramRequest, phys_off, phys_stack, ckpt_core};
use crate::memory;
use crate::Stack;
use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering as O};
use std::sync::{Mutex, OnceLock};

static CKPT_AT: AtomicU64 = AtomicU64::new(u64::MAX);
static EVERY: OnceLock<u64> = OnceLock::new();
static RESTORING: AtomicBool = AtomicBool::new(false);
static THREAD_STATE: Mutex<Vec<Option<Vec<u8>>>> = Mutex::new(Vec::new());
const PAGE_WORDS: usize = 1024; // 4 KB pages
const STACKS: usize = 8;

fn every() -> u64 {
    *EVERY.get_or_init(|| {
        let n = std::env::var("DRAEM_CKPT_EVERY").ok().and_then(|v| v.trim().parse::<u64>().ok()).unwrap_or(0);
        if n == 0 { 0 } else { ((n + 9_999) / 10_000) * 10_000 }
    })
}
fn out_dir() -> PathBuf { PathBuf::from(std::env::var("DRAEM_CKPT_DIR").unwrap_or_else(|_| "sim_logs".to_string())) }

// ================================================================ run-time hooks

/// Stack 0, every 10K cycles: a checkpoint_now.flag requests a checkpoint at the end of this cycle.
pub fn poll_flag(cycle: u64) {
    if cycle % 10_000 == 0 && Path::new("checkpoint_now.flag").exists() {
        let _ = std::fs::remove_file("checkpoint_now.flag");
        println!("CHECKPOINT FLAG at cycle {}; checkpoint at the end of this cycle", cycle);
        CKPT_AT.store(cycle, O::Relaxed);
    }
}

/// Every stack thread, right after the end-of-cycle barrier: is this cycle a checkpoint? (same answer in every thread)
#[inline]
pub fn due(cycle: u64) -> bool {
    CKPT_AT.load(O::Relaxed) == cycle || { let e = every(); e != 0 && cycle != 0 && cycle % e == 0 }
}

/// The stack thread's loop variables (main.rs) that a checkpoint carries.
#[derive(Clone, Copy, Default)]
pub struct ThreadVars {
    pub traversals_done_so_far: u32,
    pub last_progress_cycle: u64,
    pub frame_done_checks: u32,
    pub rays_done_reported: bool,
    pub last_done_r: u32,
    pub pixels_done_so_far: u32,
}
/// What a restored stack thread starts from.
pub struct ThreadState {
    pub next_cycle: u64,
    pub vars: ThreadVars,
    pub far_req_pending: Vec<LongDramRequest>,
    pub far_rep_pending: Vec<LongDramOp>,
}

fn ckpt_tmp_dir(cycle: u64) -> PathBuf { out_dir().join(format!("ckpt_c{}.parts", cycle)) }

/// Write this stack's part of the checkpoint (called by every stack thread between two barriers). The far-request / far-reply
/// channels are drained into the thread's pending lists first: the next cycle would do exactly that before using them, so the
/// live run is unchanged, and the checkpoint then only has to carry the pending lists.
pub fn save_stack(stack_num: usize, stack: &mut Stack, cycle: u64, far_req_pending: &mut Vec<LongDramRequest>, far_rep_pending: &mut Vec<LongDramOp>, v: ThreadVars) {
    let t0 = std::time::Instant::now();
    while let Ok(r) = stack.service_other_stack.try_recv() { far_req_pending.push(r); }
    while let Ok(r) = stack.receive_dram_result_from_stack.try_recv() { far_rep_pending.push(r); }
    let dir = ckpt_tmp_dir(cycle);
    let _ = std::fs::create_dir_all(&dir);
    let path = dir.join(format!("stack{}.zip", stack_num));
    if let Err(e) = write_stack_zip(&path, stack_num, stack, cycle, far_req_pending, far_rep_pending, &v) {
        println!("CHECKPOINT ERROR stack {}: {}", stack_num, e);
    }
    if stack_num == 0 {
        if let Err(e) = write_global(&dir.join("global.bin"), cycle) { println!("CHECKPOINT ERROR global: {}", e); }
    }
    println!("CHECKPOINT stack {} part written in {:.1} s", stack_num, t0.elapsed().as_secs_f64());
}

/// Stack 0, after the second barrier (all parts written): bundle the parts into one .zip on a background thread.
pub fn finish(cycle: u64) {
    if CKPT_AT.load(O::Relaxed) == cycle { CKPT_AT.store(u64::MAX, O::Relaxed); }
    let dir = ckpt_tmp_dir(cycle);
    let out = out_dir().join(format!("ckpt_c{}.zip", cycle));
    std::thread::spawn(move || {
        let t0 = std::time::Instant::now();
        match bundle(&dir, &out, cycle) {
            Ok(n) => {
                let _ = std::fs::remove_dir_all(&dir);
                println!("CHECKPOINT cycle {} written: {} ({:.2} GB, bundled in {:.1} s)", cycle, out.display(), n as f64 / 1e9, t0.elapsed().as_secs_f64());
            }
            Err(e) => println!("CHECKPOINT ERROR bundling cycle {}: {} (parts left in {})", cycle, e, dir.display()),
        }
    });
}

// ================================================================ writing

fn opts_deflate() -> zip::write::SimpleFileOptions {
    zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated).compression_level(Some(1)).large_file(true)
}
fn opts_stored() -> zip::write::SimpleFileOptions {
    zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored).large_file(true)
}

fn words_as_bytes(w: &[u32]) -> &[u8] { unsafe { std::slice::from_raw_parts(w.as_ptr() as *const u8, w.len() * 4) } }
fn words_as_bytes_mut(w: &mut [u32]) -> &mut [u8] { unsafe { std::slice::from_raw_parts_mut(w.as_mut_ptr() as *mut u8, w.len() * 4) } }

fn write_stack_zip(path: &Path, stack_num: usize, stack: &Stack, cycle: u64, far_req: &[LongDramRequest], far_rep: &[LongDramOp], v: &ThreadVars) -> std::io::Result<()> {
    let mut z = zip::ZipWriter::new(BufWriter::with_capacity(1 << 22, File::create(path)?));
    let io = |e: zip::result::ZipError| std::io::Error::new(std::io::ErrorKind::Other, e.to_string());
    // DRAM: non-zero pages only
    z.start_file("dram.bin", opts_deflate()).map_err(io)?;
    let mut pages = 0u64;
    for (i, page) in stack.dram_stack.chunks(PAGE_WORDS).enumerate() {
        if page.iter().any(|w| *w != 0) {
            z.write_all(&(i as u32).to_le_bytes())?;
            z.write_all(words_as_bytes(page))?;
            pages += 1;
        }
    }
    z.write_all(&u32::MAX.to_le_bytes())?;
    // cores
    z.start_file("cores.bin", opts_deflate()).map_err(io)?;
    z.write_all(&(stack.cores.len() as u32).to_le_bytes())?;
    for core in stack.cores.iter() {
        let mut r = Rec::new();
        core.ckpt_save(&mut r);
        let mut b = Vec::new();
        r.write_to(&mut b);
        z.write_all(&b)?;
    }
    // memory model
    z.start_file("mem.bin", opts_deflate()).map_err(io)?;
    { let mut r = Rec::new(); stack.mem.ckpt_save(&mut r); let mut b = Vec::new(); r.write_to(&mut b); z.write_all(&b)?; }
    // thread loop state
    z.start_file("thread.bin", opts_deflate()).map_err(io)?;
    {
        let mut r = Rec::new();
        r.f("stack_num", |p| { p.usize(stack_num); });
        r.f("cycle", |p| { p.u64(cycle); });
        r.f("vars", |p| {
            p.u32(0 /* was rays_completed_so_far */).u32(v.traversals_done_so_far).u64(v.last_progress_cycle).u32(v.frame_done_checks)
                .bool(v.rays_done_reported).u32(v.last_done_r).u32(v.pixels_done_so_far);
        });
        r.f("far_req_pending", |p| { p.u64(far_req.len() as u64); for q in far_req { ckpt_core::req_save(q, p); } });
        r.f("far_req_from", |p| { p.u64(far_req.len() as u64); for q in far_req { p.usize(q.hop_from); } }); // AI [308]
        r.f("far_req_vc", |p| { p.u64(far_req.len() as u64); for q in far_req { p.u8(q.hop_vc); } }); // AI [310]
        r.f("far_rep_pending", |p| { p.u64(far_rep.len() as u64); for q in far_rep { ckpt_core::op_save(q, p); } });
        r.f("far_rep_vc", |p| { p.u64(far_rep.len() as u64); for q in far_rep { p.u8(q.hop_vc); } }); // AI [310]
        r.f("stack_counters", |p| { p.usize(stack.local_read).usize(stack.local_write).usize(stack.foreign_read).usize(stack.foreign_write); });
        r.f("dram_pages", |p| { p.u64(pages); });
        ckpt_core::ckpt_stats_save(&stack.stats, &mut r);
        let mut b = Vec::new();
        r.write_to(&mut b);
        z.write_all(&b)?;
    }
    z.finish().map_err(io)?;
    Ok(())
}

fn a32(a: &[AtomicU32]) -> Vec<u32> { a.iter().map(|x| x.load(O::Relaxed)).collect() }
fn a64(a: &[AtomicU64]) -> Vec<u64> { a.iter().map(|x| x.load(O::Relaxed)).collect() }
fn set32(a: &[AtomicU32], v: &[u32]) { for (x, y) in a.iter().zip(v) { x.store(*y, O::Relaxed); } }
fn set64(a: &[AtomicU64], v: &[u64]) { for (x, y) in a.iter().zip(v) { x.store(*y, O::Relaxed); } }

fn write_global(path: &Path, cycle: u64) -> std::io::Result<()> {
    let mut r = Rec::new();
    r.f("cycle", |p| { p.u64(cycle); });
    r.f("FW_COUNTERS", |p| {
        let fc = &crate::FW_COUNTERS;
        p.vu32(&a32(&fc.rays_completed)).u32(fc.tiles_left.load(O::Relaxed)).vu32(&a32(&fc.pool)).u32(fc.in_flight.load(O::Relaxed))
            .vu32(&a32(&fc.active_tiles)).vu64(&a64(&fc.real_done)).vu64(&a64(&fc.leaf_hits)).vu64(&a64(&fc.branch_hits));
    });
    r.f("END_FLAGS", |p| { p.vu32(&crate::END_FLAGS.lock().unwrap()); });
    r.f("END_ORPHANS", |p| { p.vu32(&crate::END_ORPHANS.lock().unwrap()); });
    r.f("QNEG_QINV", |p| { p.u32(memory::QNEG_N.load(O::Relaxed)).u32(memory::QINV_N.load(O::Relaxed)); });
    let mut b = Vec::new();
    r.write_to(&mut b);
    std::fs::write(path, b)
}

fn bundle(dir: &Path, out: &Path, cycle: u64) -> std::io::Result<u64> {
    let io = |e: zip::result::ZipError| std::io::Error::new(std::io::ErrorKind::Other, e.to_string());
    let tmp = out.with_extension("zip.tmp");
    let mut z = zip::ZipWriter::new(BufWriter::with_capacity(1 << 22, File::create(&tmp)?));
    let mut manifest = String::new();
    manifest += &format!("DRAEM checkpoint\ncycle {}\nnext_cycle {}\nwritten {:?}\nstacks {}\n", cycle, cycle + 1, std::time::SystemTime::now(), STACKS);
    manifest += &format!("memory config (not restored; the restored run uses its own):\n{}\n", memory::cfg().describe());
    manifest += "entries: global.bin, stack0.zip .. stack7.zip (see ckpt.rs)\n";
    z.start_file("manifest.txt", opts_deflate()).map_err(io)?;
    z.write_all(manifest.as_bytes())?;
    let mut names: Vec<String> = vec!["global.bin".to_string()];
    for s in 0..STACKS { names.push(format!("stack{}.zip", s)); }
    for n in names {
        let p = dir.join(&n);
        if !p.exists() { return Err(std::io::Error::new(std::io::ErrorKind::NotFound, format!("missing part {}", n))); }
        z.start_file(n.as_str(), opts_stored()).map_err(io)?;
        let mut f = BufReader::with_capacity(1 << 22, File::open(&p)?);
        std::io::copy(&mut f, &mut z)?;
    }
    z.finish().map_err(io)?;
    std::fs::rename(&tmp, out)?;
    Ok(std::fs::metadata(out)?.len())
}

// ================================================================ restoring

/// A window [start, start + len) of a file, readable and seekable: lets the stored inner stack zips be opened in place.
struct Sub { f: File, start: u64, len: u64, pos: u64 }
impl Read for Sub {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.pos >= self.len { return Ok(0); }
        let n = (buf.len() as u64).min(self.len - self.pos) as usize;
        self.f.seek(SeekFrom::Start(self.start + self.pos))?;
        let k = self.f.read(&mut buf[..n])?;
        self.pos += k as u64;
        Ok(k)
    }
}
impl Seek for Sub {
    fn seek(&mut self, s: SeekFrom) -> std::io::Result<u64> {
        let p = match s { SeekFrom::Start(x) => x as i64, SeekFrom::End(x) => self.len as i64 + x, SeekFrom::Current(x) => self.pos as i64 + x };
        if p < 0 { return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "seek before start")); }
        self.pos = p as u64;
        Ok(self.pos)
    }
}

/// (offset, size) of a stored entry inside the outer checkpoint zip
fn stored_entry(path: &Path, name: &str) -> std::io::Result<(u64, u64)> {
    let mut a = zip::ZipArchive::new(File::open(path)?).map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e.to_string()))?;
    let f = a.by_name(name).map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, format!("{}: {}", name, e)))?;
    if f.compression() != zip::CompressionMethod::Stored { return Err(std::io::Error::new(std::io::ErrorKind::Other, format!("{} is not stored", name))); }
    Ok((f.data_start(), f.size()))
}
fn read_entry(a: &mut zip::ZipArchive<impl Read + Seek>, name: &str) -> std::io::Result<Vec<u8>> {
    let mut f = a.by_name(name).map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, format!("{}: {}", name, e)))?;
    let mut v = Vec::with_capacity(f.size() as usize);
    f.read_to_end(&mut v)?;
    Ok(v)
}

pub fn restoring() -> bool { RESTORING.load(O::Relaxed) }

/// main(): after the stacks are built and before the stack threads start. Returns the stacks, restored if DRAEM_RESTORE is set.
pub fn restore_if_requested(mut stacks: Vec<Stack>) -> Vec<Stack> {
    let path = match std::env::var("DRAEM_RESTORE") { Ok(p) if !p.trim().is_empty() => PathBuf::from(p.trim()), _ => return stacks };
    let t0 = std::time::Instant::now();
    println!("RESTORE from {}", path.display());
    let mut outer = zip::ZipArchive::new(File::open(&path).expect("DRAEM_RESTORE: cannot open checkpoint")).expect("DRAEM_RESTORE: not a zip");
    if let Ok(m) = read_entry(&mut outer, "manifest.txt") { println!("{}", String::from_utf8_lossy(&m)); }
    let g = read_entry(&mut outer, "global.bin").expect("checkpoint: global.bin missing");
    let (cycle, old) = load_global(&g);
    if let Some(s0) = stacks.first_mut() { s0.stats.leaf_hits = old.leaf_hits; s0.stats.branch_hits = old.branch_hits; } // the totals were global
    for (s, n) in stacks.iter_mut().zip(old.real_done.iter()) { s.stats.real_done = *n; }
    *THREAD_STATE.lock().unwrap() = vec![None; stacks.len()];
    let errs: Vec<String> = std::thread::scope(|s| {
        let hs: Vec<_> = stacks.iter_mut().enumerate().map(|(i, st)| {
            let path = path.clone();
            s.spawn(move || -> Result<(), String> {
                let name = format!("stack{}.zip", i);
                let (start, len) = stored_entry(&path, &name).map_err(|e| e.to_string())?;
                let sub = Sub { f: File::open(&path).map_err(|e| e.to_string())?, start, len, pos: 0 };
                let mut z = zip::ZipArchive::new(sub).map_err(|e| format!("{}: {}", name, e))?;
                load_stack(i, st, &mut z).map_err(|e| format!("{}: {}", name, e))
            })
        }).collect();
        hs.into_iter().filter_map(|h| h.join().unwrap().err()).collect()
    });
    if !errs.is_empty() { panic!("RESTORE failed: {:?}", errs); }
    RESTORING.store(true, O::Relaxed);
    println!("RESTORE loaded cycle {} in {:.1} s; the run continues at cycle {}", cycle, t0.elapsed().as_secs_f64(), cycle + 1);
    apply_patch(&mut stacks);
    after_restore(&mut stacks);
    if std::env::var("DRAEM_RESTORE_WAIT").map(|v| v.trim() != "0").unwrap_or(true) {
        let _ = std::fs::remove_file("ckpt_go.flag");
        println!("RESTORE waiting: create ckpt_go.flag in {} to start", std::env::current_dir().map(|d| d.display().to_string()).unwrap_or_default());
        let _ = std::io::stdout().flush();
        while !Path::new("ckpt_go.flag").exists() { std::thread::sleep(std::time::Duration::from_secs(2)); }
        let _ = std::fs::remove_file("ckpt_go.flag");
        println!("RESTORE go");
    }
    stacks
}

/// Hook for one-off changes to the restored state before the run starts (edit and rebuild). Runs after the patch file.
#[allow(unused_variables)]
pub fn after_restore(stacks: &mut Vec<Stack>) {
    // e.g. stacks[5].dram_stack[(1_500_000_008 / 4) as usize] = 0;
}

/// Counts that older checkpoints kept in global.bin and that now live in each stack's StackStats (applied before the stacks load,
/// which overwrite them when the checkpoint has them per stack).
#[derive(Default)]
struct LegacyStats { leaf_hits: u64, branch_hits: u64, real_done: Vec<u64> }

fn load_global(b: &[u8]) -> (u64, LegacyStats) {
    let mut c = C::new(b);
    let r = RecR::read(&mut c);
    let mut cycle = 0;
    let mut old = LegacyStats::default();
    let fc = &crate::FW_COUNTERS;
    r.g("cycle", |c| cycle = c.u64());
    // older checkpoints
    r.g("LEAF_HITS", |c| old.leaf_hits = c.u64());
    r.g("BRANCH_HITS", |c| old.branch_hits = c.u64());
    r.g("REAL_DONE", |c| old.real_done = c.vu64());
    r.g("REAL_DONE_SNAP", |c| set64(&fc.real_done, &c.vu64()));
    r.g("COMPLETED_SNAP", |c| set32(&fc.rays_completed, &c.vu32()));
    r.g("FRAME_SNAP", |c| { let v = c.vu32(); if v.len() == 3 { fc.tiles_left.store(v[0], O::Relaxed); fc.in_flight.store(v[2], O::Relaxed); } });
    r.g("FRAME_ACTIVE", |c| set32(&fc.active_tiles, &c.vu32()));
    r.g("debug_caps", |c| { let v = c.vu32(); if v.len() == 8 { memory::QNEG_N.store(v[6], O::Relaxed); memory::QINV_N.store(v[7], O::Relaxed); } });
    // current
    r.g("FW_COUNTERS", |c| {
        set32(&fc.rays_completed, &c.vu32()); fc.tiles_left.store(c.u32(), O::Relaxed); set32(&fc.pool, &c.vu32()); fc.in_flight.store(c.u32(), O::Relaxed);
        set32(&fc.active_tiles, &c.vu32()); set64(&fc.real_done, &c.vu64()); set64(&fc.leaf_hits, &c.vu64()); set64(&fc.branch_hits, &c.vu64());
    });
    r.g("END_FLAGS", |c| *crate::END_FLAGS.lock().unwrap() = c.vu32());
    r.g("END_ORPHANS", |c| *crate::END_ORPHANS.lock().unwrap() = c.vu32());
    r.g("QNEG_QINV", |c| { memory::QNEG_N.store(c.u32(), O::Relaxed); memory::QINV_N.store(c.u32(), O::Relaxed); });
    (cycle, old)
}

fn load_stack(i: usize, stack: &mut Stack, z: &mut zip::ZipArchive<Sub>) -> std::io::Result<()> {
    // DRAM: clear, then write the saved pages
    {
        let mut f = BufReader::with_capacity(1 << 22, z.by_name("dram.bin").map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e.to_string()))?);
        // pages are saved in increasing order; a page missing from the checkpoint is cleared only if it is non-zero now, so the
        // untouched (never allocated) part of the 2 GB is not written
        let mut idx = [0u8; 4];
        let pages = stack.dram_stack.len() / PAGE_WORDS;
        let mut next = 0usize; // first page not yet handled
        let clear = |d: &mut Vec<u32>, from: usize, to: usize| {
            for q in from..to { let w = &mut d[q * PAGE_WORDS..(q + 1) * PAGE_WORDS]; if w.iter().any(|x| *x != 0) { w.fill(0); } }
        };
        loop {
            f.read_exact(&mut idx)?;
            let p = u32::from_le_bytes(idx);
            if p == u32::MAX { break; }
            let p = p as usize;
            if p >= pages || p < next { return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, format!("DRAM page {} out of range / order", p))); }
            clear(&mut stack.dram_stack, next, p);
            f.read_exact(words_as_bytes_mut(&mut stack.dram_stack[p * PAGE_WORDS..(p + 1) * PAGE_WORDS]))?;
            next = p + 1;
        }
        clear(&mut stack.dram_stack, next, pages);
    }
    // cores, matched by core id
    {
        let b = read_entry(z, "cores.bin")?;
        let mut c = C::new(&b);
        let n = c.u32() as usize;
        let mut seen = 0;
        for _ in 0..n {
            let r = RecR::read(&mut c);
            let mut id = u32::MAX;
            r.g("core_id", |c| id = c.u32());
            match stack.core_hash.get(&id) {
                Some(&k) => { stack.cores[k].ckpt_load(&r); seen += 1; }
                None => println!("CKPT WARNING: stack {}: core {} from the checkpoint is not in this stack", i, id),
            }
        }
        if seen != stack.cores.len() { println!("CKPT WARNING: stack {}: {} of {} cores restored", i, seen, stack.cores.len()); }
    }
    {
        let b = read_entry(z, "mem.bin")?;
        let mut c = C::new(&b);
        let r = RecR::read(&mut c);
        stack.mem.ckpt_load(&r);
    }
    {
        let b = read_entry(z, "thread.bin")?;
        {
            let mut c = C::new(&b);
            let r = RecR::read(&mut c);
            r.g("stack_counters", |c| { stack.local_read = c.usize(); stack.local_write = c.usize(); stack.foreign_read = c.usize(); stack.foreign_write = c.usize(); });
            ckpt_core::ckpt_stats_load(&mut stack.stats, &r);
        }
        THREAD_STATE.lock().unwrap()[i] = Some(b);
    }
    Ok(())
}

/// Called by each stack thread before its seeding / loop: the restored loop state, or None on a fresh run.
pub fn take_thread_state(stack_num: usize) -> Option<ThreadState> {
    let b = THREAD_STATE.lock().unwrap().get_mut(stack_num).and_then(|x| x.take())?;
    let mut c = C::new(&b);
    let r = RecR::read(&mut c);
    let mut cycle = 0;
    r.g("cycle", |c| cycle = c.u64());
    let mut vars = ThreadVars { traversals_done_so_far: 0, last_progress_cycle: cycle, frame_done_checks: 0, rays_done_reported: false, last_done_r: 0, pixels_done_so_far: 0 };
    r.g("vars", |c| {
        let _ = c.u32(); // was rays_completed_so_far
        vars = ThreadVars { traversals_done_so_far: c.u32(), last_progress_cycle: c.u64(), frame_done_checks: c.u32(),
            rays_done_reported: c.bool(), last_done_r: c.u32(), pixels_done_so_far: c.u32() };
    });
    let mut far_req_pending = Vec::new();
    let mut far_rep_pending = Vec::new();
    r.g("far_req_pending", |c| { let n = c.u64() as usize; far_req_pending = (0..n).map(|_| ckpt_core::req_load(c)).collect(); });
    r.g("far_req_from", |c| { let n = c.u64() as usize; for i in 0..n { let f = c.usize(); if i < far_req_pending.len() { far_req_pending[i].hop_from = f; } } }); // AI [308]: absent in older checkpoints
    r.g("far_rep_pending", |c| { let n = c.u64() as usize; far_rep_pending = (0..n).map(|_| ckpt_core::op_load(c)).collect(); });
    r.g("far_req_vc", |c| { let n = c.u64() as usize; for i in 0..n { let v = c.u8(); if i < far_req_pending.len() { far_req_pending[i].hop_vc = v; } } }); // AI [310]: absent in older checkpoints
    r.g("far_rep_vc", |c| { let n = c.u64() as usize; for i in 0..n { let v = c.u8(); if i < far_rep_pending.len() { far_rep_pending[i].hop_vc = v; } } });
    Some(ThreadState { next_cycle: cycle + 1, vars, far_req_pending, far_rep_pending })
}

// ================================================================ patch file

fn num(s: &str) -> Option<u64> {
    let s = s.trim();
    if let Some(h) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) { u64::from_str_radix(&h.replace('_', ""), 16).ok() } else { s.replace('_', "").parse().ok() }
}

fn apply_patch(stacks: &mut Vec<Stack>) {
    let path = std::env::var("DRAEM_RESTORE_PATCH").unwrap_or_else(|_| "restore_patch.txt".to_string());
    let text = match std::fs::read_to_string(&path) { Ok(t) => t, Err(_) => return };
    println!("RESTORE applying patch file {}", path);
    let mut n = 0;
    for (ln, line) in text.lines().enumerate() {
        let line = line.split('#').next().unwrap_or("").trim();
        if line.is_empty() { continue; }
        let w: Vec<&str> = line.split_whitespace().collect();
        let a: Vec<Option<u64>> = w.iter().skip(1).map(|x| num(x)).collect();
        let bad = || println!("RESTORE PATCH line {} ignored: {}", ln + 1, line);
        let core = |stacks: &mut Vec<Stack>, id: u64| -> Option<(usize, usize)> {
            for (si, st) in stacks.iter().enumerate() { if let Some(&k) = st.core_hash.get(&(id as u32)) { return Some((si, k)); } }
            None
        };
        match (w[0], a.as_slice()) {
            ("dram", [Some(addr), Some(v)]) => {
                let (s, low) = (phys_stack(*addr as usize), phys_off(*addr as usize)); // AI [297]: logical address -> physical stack (was addr >> 31, addr & 0x7FFF_FFFF)
                if s < stacks.len() && low / 4 < stacks[s].dram_stack.len() { stacks[s].dram_stack[low / 4] = *v as u32; n += 1; } else { bad(); }
            }
            ("sram", [Some(id), Some(addr), Some(v)]) => match core(stacks, *id) { Some((s, k)) => { stacks[s].cores[k].ckpt_poke_sram(*addr as usize, *v as u32); n += 1; } None => bad() },
            ("reg", [Some(id), Some(ctx), Some(reg), Some(v)]) => match core(stacks, *id) { Some((s, k)) => { stacks[s].cores[k].ckpt_poke_reg(*ctx as usize, *reg as usize, *v as u32); n += 1; } None => bad() },
            ("pc", [Some(id), Some(ctx), Some(pc)]) => match core(stacks, *id) { Some((s, k)) => { stacks[s].cores[k].ckpt_poke_pc(*ctx as usize, *pc as u16); n += 1; } None => bad() },
            _ => bad(),
        }
    }
    println!("RESTORE patch: {} changes applied", n);
}

