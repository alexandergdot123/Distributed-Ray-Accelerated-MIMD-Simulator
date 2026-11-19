#!/usr/bin/env python3
"""DRAEM: reassemble the firmware into the simulator, build it, and run it with the settings below.

Usage (from anywhere; paths are relative to this file, which lives in the repository root):
    python run_draem.py                 assemble the firmware, build the simulator (release), run it
    python run_draem.py --no-asm        skip reassembling (use the auto_gen_code.rs that is there)
    python run_draem.py --no-build      skip the cargo build (run the existing release binary)
    python run_draem.py --force         run even if another simulation seems to be running in this folder

  While a run is going (from a second terminal):
    python run_draem.py checkpoint      write a checkpoint at the next 10K-cycle boundary
    python run_draem.py pause           pause at the next 10K-cycle boundary
    python run_draem.py resume          continue a paused run
    python run_draem.py dump            end-of-run dumps 1000 cycles from now; the run continues (needs MONITOR for most of them)
    python run_draem.py stop            dump and stop 1000 cycles from now (also ends a pause)
    python run_draem.py go              start a restored run that is waiting (RESTORE_WAIT = True)

  The control commands create the simulator's flag files in rust_rt_arch_sim/src, so they act on whatever simulation runs in
  this folder, including one started by run_queue.bat.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import time
from pathlib import Path

# ============================================================================================================================
# Settings. None = leave the simulator's default. Every value becomes a DRAEM_* environment variable for the run; DRAEM_*
# variables already set in your shell are ignored, so this file is the whole configuration.
# ============================================================================================================================

SETTINGS = {
    # ---- run --------------------------------------------------------------------------------------------------------------
    "CYCLES": 0,                 # cycles to simulate; 0 = until the frame is complete (default 200000)
    "NO_STALL": True,            # True: never stop on a stall (no progress for 200K cycles); False: stop and dump
    "DUMP_RESULTS": True,        # write the result buffer and frame image (sim_logs/) at the end of the run
    "STATE_HASH": 50000,         # STATEHASH lines every N cycles (determinism check); None = off

    # ---- checkpoints ------------------------------------------------------------------------------------------------------
    "CKPT_EVERY": 2000000,       # write a checkpoint every N cycles (rounded up to 10K); None or 0 = only on request
    "CKPT_DIR": r"H:\Claude_garbage\run_py_ckpt",  # where checkpoints go (default rust_rt_arch_sim/src/sim_logs)
    "RESTORE": None,             # path to a ckpt_c*.zip to continue from; None = fresh run from cycle 0
    "RESTORE_WAIT": False,       # True: after loading, wait for "python run_draem.py go"
    "RESTORE_PATCH": None,       # optional patch file applied after a restore (see ckpt.rs)

    # ---- memory (memory/config.rs) ----------------------------------------------------------------------------------------
    "MEM_PROFILE": "hbm3",       # hbm3, gddr6, gddr6x, gddr7, ddr5, lpddr5x, optionally with _stacked
    "STACK_GIB": None,           # DRAM per stack in GiB (multiple of 2); None = smallest that fits the firmware
    "FREQ_GHZ": None,            # core clock (default 2.0)
    "CACHE": None,               # "sets,ways,line" (default "4096,16,64")
    "CACHE_HIT_NS": None,
    "CACHE_PORTS": None,
    "CACHE_MSHRS": None,
    "CACHE_HASH": None,          # 0 = plain set index
    "CHANNELS": None,
    "BANKS": None,
    "ROW_BYTES": None,
    "CHANNEL_GBS": None,
    "IO_NS": None,
    "PAGE": None,                # "open" or "closed"
    "BW_GBS": None,              # DRAM bandwidth cap; 0 / None = sum of the channel peaks
    "BW_WINDOW": None,           # cycles in every bandwidth window (default 50)
    "CORE_LINK_GBS": None,       # stack <-> its cores, each direction (default 2048)

    # ---- stack network (memory/topo.rs, memory/net.rs) --------------------------------------------------------------------
    "STACK_TOPO": "mesh_bi",     # all, mesh_bi, mesh_uni, xmesh_bi, xmesh_uni, ring_bi, ring_uni
    "MESH_YX": False,            # mesh_bi routing: False = X then Y, True = Y then X
    "XMESH_DIAG_LAST": None,     # xmesh_bi routing: True = straight hops first, then diagonals
    "NET_CLASSES": "dual",       # "vnet" (requests / replies share each link) or "dual" (two networks)
    "VNET_REQ_SHARE": None,      # vnet only: requests' share of each link (default 0.5)
    "STACK_LINK_GBS": 1024,      # each router port, each direction
    "FAR_NS": 4,                 # one stack-to-stack hop
    "RING_SLOTS": None,          # ring topologies: slots per VC per link (default: the bandwidth-delay product)

    # ---- monitoring and debug ---------------------------------------------------------------------------------------------
    "MONITOR": False,            # True: NoC / PC / DRAM / queue statistics and the end-of-run per-core dumps (slower)
    "READY_HIST": False,         # READYCTX lines: how many contexts could issue
    "DEBUG_HIST": False,         # per-context recent-PC history in panic dumps and LEAF_BUSY lines
    "QUEUE_CHECK": False,        # ray-queue header tripwire (QNEG / QINV lines)
    "QUIET_IRQ": True,           # False: print a line for every mailbox interrupt clear
    "TRACE": False,              # per-instruction trace of the watched cores (very large logs)
    "TRACE_FROM": None,          # cycle the trace starts at
}

TRACE_CORES = "0,6170"           # cores to watch with TRACE (comma separated, 0-8191)
TRACE_CONTEXT = ""               # context to inspect (0-15), "" = none

LOG_FILE = "run_py.log"          # in rust_rt_arch_sim/src; the previous one is kept as run_py_prev.log
ECHO = True                      # also print the simulator's output here (False: log file only)

# ============================================================================================================================

ROOT = Path(__file__).resolve().parent
ASM_DIR = ROOT / "assembler" / "rust_assembler_mimd"
ASM_SRC = ASM_DIR / "src"
SIM_DIR = ROOT / "rust_rt_arch_sim"
SIM_SRC = SIM_DIR / "src"
EXE = SIM_DIR / "target" / "release" / ("rust_rt_arch_sim.exe" if os.name == "nt" else "rust_rt_arch_sim")
RUNNING = SIM_SRC / "run_py.running"

FLAGS = {  # command -> flag file the simulator polls in its working directory (rust_rt_arch_sim/src)
    "checkpoint": "checkpoint_now.flag",
    "pause": "pause_run.flag",
    "resume": "resume_run.flag",
    "dump": "dump_now.flag",
    "stop": "stop_run.flag",
    "go": "ckpt_go.flag",
}

# ---------------------------------------------------------------------------------------------------------------------------
# Firmware: assemble each .s with the Rust assembler (its stdout is the listing .txt), then turn the listings' HEX sections into
# auto_gen_code.rs (the same format gen_matricies.py writes).
# ---------------------------------------------------------------------------------------------------------------------------

FIRMWARE = [  # (source, listing, Rust function, array name)
    ("initialize_core.s", "initialize_core.txt", "get_init_vector", "init_vector"),
    ("branch_core_code.s", "branch_core_code.txt", "get_branch_core_code", "branch_vector"),
    ("leaf_core_code.s", "leaf_core_code.txt", "get_leaf_core_code", "leaf_vector"),
]
HEX_SECTION = "============ HEX ============"
STOP_MARKER = "DO NOT INCLUDE LINES BELOW THIS AS PULLED FROM DRAM"


def hex_lines(listing: Path) -> list[str]:
    """The listing's HEX section, up to and including the STOP_MARKER line."""
    lines, in_hex = [], False
    with open(listing, "r", encoding="utf-8", errors="replace") as f:
        for raw in f:
            line = raw.rstrip()
            if HEX_SECTION in line:
                in_hex = True
                continue
            if not in_hex or not line.strip():
                continue
            lines.append(line)
            if STOP_MARKER in line:
                break
    return lines


def rust_fn(fn_name: str, array_name: str, lines: list[str]) -> str:
    entries = []
    for line in lines:
        m = re.match(r"\s*(0x[0-9A-Fa-f]+),?\s*(//.*)?", line)
        entries.append(f"        {m.group(1)}, {m.group(2) or ''}".rstrip() if m else f"        // (unparsed) {line.strip()}")
    body = "\n".join(entries)
    fix_len = f"\n        {array_name}[0] = {array_name}.len() as u32 - 1;" if fn_name == "get_init_vector" else ""
    return (f"    pub fn {fn_name}() -> Vec<u32> {{\n        let mut {array_name}: [u32; {len(lines)}] = [\n    {body}\n        ];"
            f"{fix_len}\n        {array_name}.to_vec()\n    }}")


def assemble_firmware() -> None:
    parts = []
    for src, listing, fn_name, array_name in FIRMWARE:
        print(f"[asm] {src} -> {listing}", flush=True)
        with open(ASM_SRC / listing, "w") as out:
            subprocess.run(["cargo", "run", "--quiet", src], cwd=ASM_SRC, stdout=out, check=True)
        lines = hex_lines(ASM_SRC / listing)
        if not lines:
            sys.exit(f"[asm] {listing} has no HEX section: the assembler failed (see its output above)")
        print(f"[asm]   {len(lines)} words", flush=True)
        parts.append(rust_fn(fn_name, array_name, lines))
    code = "// Auto-generated by gen_matricies.py\n\n" + "\n\n".join(parts) + "\n"
    with open(SIM_SRC / "auto_gen_code.rs", "w", newline="\n") as f:
        f.write(code)
    print(f"[asm] wrote {SIM_SRC / 'auto_gen_code.rs'}", flush=True)


# ---------------------------------------------------------------------------------------------------------------------------
# Simulator
# ---------------------------------------------------------------------------------------------------------------------------

def build_simulator() -> None:
    print("[build] cargo build --release", flush=True)
    subprocess.run(["cargo", "build", "--release"], cwd=SIM_DIR, check=True)


def sim_env() -> dict:
    env = {k: v for k, v in os.environ.items() if not k.startswith("DRAEM_")}
    for k, v in SETTINGS.items():
        if v is None:
            continue
        env["DRAEM_" + k] = ("1" if v else "0") if isinstance(v, bool) else str(v)
    return env


def other_run_active() -> str | None:
    """A reason to think another simulation is using this folder (its flag files would be shared), or None."""
    if RUNNING.exists():
        return f"{RUNNING.name} exists (a run_draem.py run; delete it if that run is gone)"
    log, done = SIM_SRC / "run_ai.log", SIM_SRC / "run_ai.done"
    if log.exists() and not done.exists() and time.time() - log.stat().st_mtime < 300:
        return "run_ai.log was written in the last 5 minutes and run_ai.done is missing (a run_queue.bat run)"
    return None


def run_simulator() -> int:
    env = sim_env()
    if SETTINGS.get("CKPT_DIR"):
        Path(SETTINGS["CKPT_DIR"]).mkdir(parents=True, exist_ok=True)
    for flag in FLAGS.values():  # stale flags from an earlier run would act at once
        (SIM_SRC / flag).unlink(missing_ok=True)
    log = SIM_SRC / LOG_FILE
    if log.exists():
        log.replace(log.with_name(Path(LOG_FILE).stem + "_prev.log"))
    settings_line = " ".join(f"{k}={v}" for k, v in sorted(env.items()) if k.startswith("DRAEM_"))
    print(f"[run] {EXE.name} in {SIM_SRC}\n[run] {settings_line}\n[run] log: {log}", flush=True)
    RUNNING.write_text(f"{os.getpid()} {time.ctime()}\n")
    try:
        with open(log, "w", encoding="utf-8", errors="replace") as lf:
            lf.write(f"RUN_DRAEM {time.ctime()} {settings_line}\n")
            proc = subprocess.Popen([str(EXE)], cwd=SIM_SRC, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True, encoding="utf-8", errors="replace", bufsize=1)
            proc.stdin.write(f"{TRACE_CORES}\n{TRACE_CONTEXT}\n")  # the simulator's two startup prompts
            proc.stdin.close()
            for line in proc.stdout:
                lf.write(line)
                lf.flush()  # so the log can be followed live (tail / an editor) and read by other tools mid-run
                if ECHO:
                    sys.stdout.write(line)
            rc = proc.wait()
            lf.write(f"EXIT CODE {rc}\nEND {time.ctime()}\n")
    finally:
        RUNNING.unlink(missing_ok=True)
    print(f"[run] exit code {rc}", flush=True)
    return rc


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", nargs="?", choices=["run"] + list(FLAGS), default="run")
    ap.add_argument("--no-asm", action="store_true", help="do not reassemble the firmware")
    ap.add_argument("--no-build", action="store_true", help="do not rebuild the simulator")
    ap.add_argument("--force", action="store_true", help="run even if another simulation seems active in this folder")
    a = ap.parse_args()

    if a.command != "run":
        (SIM_SRC / FLAGS[a.command]).touch()
        print(f"created {FLAGS[a.command]} in {SIM_SRC}")
        return

    busy = other_run_active()
    if busy and not a.force:
        sys.exit(f"Another simulation seems to be running here: {busy}.\nIts flag files would be shared. Use --force to run anyway.")
    if not a.no_asm:
        assemble_firmware()
    if not a.no_build:
        build_simulator()
    sys.exit(run_simulator())


if __name__ == "__main__":
    main()
