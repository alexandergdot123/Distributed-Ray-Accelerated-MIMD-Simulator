# Running the DRÆM simulator

This folder holds the firmware (`assembler/`) and the cycle-level simulator (`rust_rt_arch_sim/`). A run assembles the firmware
into the simulator, builds it, and simulates the 8,192-core chip rendering one frame. A full frame takes on the order of 100M+
cycles, which is many hours of wall time.

There are two ways to run it:

1. `run_draem.py`: one command reassembles, builds and runs, with every setting in one file
2. The run queue (`run_queue.bat` + `trace_config.bat`): a window that waits for run requests

---

## Requirements

- Rust (`cargo`) and Python 3.8 or newer on the PATH
- The scene inputs in `rust_rt_arch_sim/src`: `placement.csv`, `scene.txt`, `bvh_nodes.txt`, `bvh_triangles.txt`, `bvh_leaves.txt`
- Free disk space: a checkpoint is 0.3 to 0.6 GB, plus the same again while it is being bundled; the end-of-run result dump is
  about 1 GB

---

## 1. `run_draem.py`

```
cd <repository root>
python run_draem.py
```

It does three things:

1. **Assembles the firmware.** `initialize_core.s`, `branch_core_code.s` and `leaf_core_code.s` (in
   `assembler/rust_assembler_mimd/src`) become the listings `*.txt` and `rust_rt_arch_sim/src/auto_gen_code.rs`.
2. **Builds the simulator** with `cargo build --release`.
3. **Runs it** in `rust_rt_arch_sim/src`, writing everything it prints to `rust_rt_arch_sim/src/run_py.log` (the previous log is
   kept as `run_py_prev.log`) and to the terminal.

Options: `--no-asm` (keep the current firmware build), `--no-build` (run the existing binary), `--force` (see "One run per
folder" below).

### Settings

Edit the `SETTINGS` dictionary at the top of `run_draem.py`. Each entry becomes a `DRAEM_*` environment variable for the run;
`None` keeps the simulator's default. `DRAEM_*` variables already set in your shell are ignored, so the file is the whole
configuration, and the first line of the log records exactly what was used.

| Group | Settings |
|---|---|
| Run | `CYCLES` (0 = until the frame is complete), `NO_STALL`, `DUMP_RESULTS`, `STATE_HASH` |
| Checkpoints | `CKPT_EVERY`, `CKPT_DIR`, `RESTORE`, `RESTORE_WAIT`, `RESTORE_PATCH` |
| Memory | `MEM_PROFILE` (hbm3, gddr6, gddr6x, gddr7, ddr5, lpddr5x, optionally `_stacked`), `STACK_GIB`, cache and DRAM overrides |
| Stack network | `STACK_TOPO`, `MESH_YX`, `NET_CLASSES`, `STACK_LINK_GBS`, `FAR_NS`, ... |
| Monitoring / debug | `MONITOR`, `READY_HIST`, `DEBUG_HIST`, `QUEUE_CHECK`, `QUIET_IRQ`, `TRACE`, `TRACE_FROM` |

Below the dictionary: `TRACE_CORES` / `TRACE_CONTEXT` (what `TRACE` follows), `LOG_FILE`, `ECHO` (print to the terminal too).

`MONITOR = True` turns on the detailed statistics (NoC, per-PC, DRAM, queue fills) and the per-core dumps at the end of the
run. It costs time and log space; leave it off for long runs.

### Controlling a run that is going

From a second terminal in the same folder:

| Command | Effect |
|---|---|
| `python run_draem.py checkpoint` | write a checkpoint at the next 10K-cycle boundary |
| `python run_draem.py pause` | pause at the next 10K-cycle boundary (the run state is untouched) |
| `python run_draem.py resume` | continue a paused run |
| `python run_draem.py dump` | the end-of-run dumps 1000 cycles from now; the run continues |
| `python run_draem.py stop` | dump and stop 1000 cycles from now (also ends a pause) |
| `python run_draem.py go` | start a restored run that is waiting (`RESTORE_WAIT = True`) |

Each command creates a flag file in `rust_rt_arch_sim/src` that the simulator checks every 10K cycles (and deletes when it acts
on it). You can also create the files by hand: `checkpoint_now.flag`, `pause_run.flag`, `resume_run.flag`, `dump_now.flag`,
`stop_run.flag`, `ckpt_go.flag`.

### One run per folder

The flag files live in the run's working folder, so two runs in the same folder would both react to them. `run_draem.py`
refuses to start if another run seems active here (its own `run_py.running` marker, or a recent `run_ai.log` from the run
queue without `run_ai.done`). To run several simulations at once, use one copy of this folder per run.

---

## 2. The run queue

`run_queue.bat` (double-click it once; it keeps a window open) waits for `rust_rt_arch_sim/src/run_request.flag`. When the flag
appears it calls `run_sim.bat`, which:

- loads the settings from `trace_config.bat` (a list of `set DRAEM_...=` lines),
- runs `cargo run --release` in `rust_rt_arch_sim/src`, piping the trace core list in,
- writes the log to `rust_rt_arch_sim/src/run_ai.log` and creates `run_ai.done` when the run ends,
- retries once after 60 s if the run fails before its first cycle.

Note that this path does **not** reassemble the firmware: after editing a `.s` file, run `python run_draem.py --no-build` once
and stop it (or reassemble another way) so `auto_gen_code.rs` is current. The same flag files control a queued run.

---

## Checkpoints and restoring

- Written every `CKPT_EVERY` cycles and on request, to `CKPT_DIR` as `ckpt_c<cycle>.zip`.
- To continue from one, set `RESTORE` to its path. The simulator builds everything as usual, loads the checkpoint, and continues
  at the next cycle; a restored run is bit-identical to the original (same STATEHASH lines).
- The firmware and the memory configuration come from the build you run, not from the checkpoint. Restoring with different
  firmware continues with the new code but the old DRAM and SRAM contents, which is only safe for compatible changes.
- `RESTORE_PATCH` points to a text file of edits applied after loading (`dram`, `sram`, `reg`, `pc` lines; see `ckpt.rs`).

How the format works is described at the top of `rust_rt_arch_sim/src/ckpt.rs`.

---

## What the log tells you

Always printed:

| Line | Meaning |
|---|---|
| `INFLIGHT` (every 50K) | `real_done` = finished rays, `retired` = RAYS_COMPLETED budget units, `inflight` = rays in flight |
| `CLONESTAT` (every 250K, per stack) | ownerless node queues, those holding 128+ rays, `branch_cores`, `idle_cnt` |
| `FRAMESTAT` (every 1M) | tiles left, active tiles, pool, in flight, completed / 58,982,400, pixels / 3,686,400 |
| `ALL RAYS DONE`, `PIXELS DONE`, `IMAGE COMPLETE` | the end of the frame |
| `RAYS LOST`, `STALL DETECTED` | something is wrong |
| `CHECKPOINT ...`, `PAUSED`, `STOP FLAG` | run control |
| `STATEHASH` (with `STATE_HASH`) | per-stack state hash, for checking that two builds or a restore behave identically |

With `MONITOR`: `NOCSTAT`, `MEMSTAT`, `PCEXEC`, `DRAMPC`, `NODEOWN`, `LQAUDIT`, and at the end the per-core / per-queue dumps.

With `DUMP_RESULTS`: `sim_logs/result_buffer_c<cycle>.bin` and the image `sim_logs/frame_c<cycle>.ppm` at the end of the run.
