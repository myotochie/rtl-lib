#!/usr/bin/env python3
"""Vivado runs of the irq_ctrl IP: synthesis summary and post-synthesis netlist simulation.

Run from the repository root, in cmd after
    call C:\\Xilinx\\Vivado\\2023.1\\settings64.bat

    python scripts/vivado_irq_ctrl.py synth     # writes ip/irq_ctrl/results/synth_summary.txt
    python scripts/vivado_irq_ctrl.py netlist   # writes ip/irq_ctrl/results/netlist_summary.txt
    python scripts/vivado_irq_ctrl.py explore [PERIOD_NS ...]   # writes nothing

explore runs every case of SYNTH_CASES at each given period (default: the period of the
        case) and prints the RESULT lines, met or not, without stopping and without writing
        a summary. It is only used to choose the periods of SYNTH_CASES.

The RTL file list (reg_bank first, then irq_ctrl) comes from scripts/ip_deps.py and is
written to build/vivado/irq_ctrl_files.txt for the Tcl scripts.

synth   runs scripts/synth_vivado_irq_ctrl.tcl for each case of SYNTH_CASES and copies the
        RESULT lines into the summary. It fails, and writes nothing, if a run has no RESULT
        line or does not meet timing.
netlist synthesizes irq_ctrl for some configurations of scripts/run_sim.py (same generics,
        same seed), exports the functional VHDL netlist (write_vhdl -mode funcsim) and runs
        the self-checking testbench ip/irq_ctrl/tb/irq_ctrl_tb.vhd on it in xsim. The
        testbench must print TEST PASSED, as in the RTL simulation.
"""
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
from ip_deps import rtl_files  # noqa: E402
from run_sim import CONFIGS  # noqa: E402

RESULTS = ROOT / "ip" / "irq_ctrl" / "results"
SYNTH_TCL = "scripts/synth_vivado_irq_ctrl.tcl"
NETLIST_TCL = "scripts/netlist_irq_ctrl.tcl"
TB = ROOT / "ip" / "irq_ctrl" / "tb" / "irq_ctrl_tb.vhd"
FILELIST = ROOT / "build" / "vivado" / "irq_ctrl_files.txt"

# (label, NUM_SRC, NUM_TGT, PRIO_WIDTH, SRC_MODE, ADDR_WIDTH, PERIOD_NS)
SYNTH_CASES = [
    ("s8t2", 8, 2, 3, "LLLLEEEE", 8, 5.0),
    ("s31t4", 31, 4, 3, "LE" * 15 + "L", 8, 8.0),
    ("s31t8p8", 31, 8, 8, "L" * 31, 8, 10.0),
]

# Indexes in CONFIGS["irq_ctrl"] simulated on the netlist (seed = index + 1, as run_sim.py).
NETLIST_CONFIGS = [0, 1, 5, 7, 8]


def write_filelist():
    FILELIST.parent.mkdir(parents=True, exist_ok=True)
    text = "\n".join(p.relative_to(ROOT).as_posix() for p in rtl_files("irq_ctrl")) + "\n"
    FILELIST.write_text(text, encoding="utf-8", newline="\n")
    return FILELIST.relative_to(ROOT).as_posix()


def run(cmd, cwd):
    """Run a command through cmd (Vivado tools are .bat files) and return its output."""
    p = subprocess.run(cmd, cwd=cwd, shell=True, capture_output=True, text=True,
                       encoding="utf-8", errors="replace")
    return p.returncode, p.stdout + p.stderr


def vivado(tcl, args, marker):
    """Run Vivado in batch mode; retry once after removing .Xil (the tool is flaky here)."""
    cmd = f"vivado -mode batch -nolog -nojournal -source {tcl} -tclargs {args}"
    for attempt in (1, 2):
        _, out = run(cmd, ROOT)
        if re.search(marker, out, re.M):
            return out
        shutil.rmtree(ROOT / ".Xil", ignore_errors=True)
        print(f"  Vivado run without {marker!r} (attempt {attempt})", flush=True)
    raise RuntimeError(f"Vivado failed twice: {cmd}\n{out[-2000:]}")


# ---------------------------------------------------------------- synth

def synth():
    filelist = write_filelist()
    lines = []
    for label, nsrc, ntgt, pw, mode, aw, period in SYNTH_CASES:
        print(f"synth {label} at {period} ns", flush=True)
        out = vivado(SYNTH_TCL, f"{filelist} {label} {nsrc} {ntgt} {pw} {mode} {aw} {period}", r"^RESULT ")
        line = re.search(r"^RESULT .*$", out, re.M).group(0).strip()
        print("  " + line, flush=True)
        if "TIMING=MET" not in line:
            print("FAILED: timing not met, choose a longer period; summary not written")
            return 1
        lines.append(line)

    text = "\n".join([
        "irq_ctrl: synthesis summary",
        "",
        "Part xc7z010clg400-1, Vivado 2023.1, out of context, one clock clk_i, I/O delays 0 ns,",
        "ADDR_WIDTH 8. The numbers include reg_bank (the AXI4-Lite front end).",
        "One run per line, raw reports in build/vivado/<tag>/.",
        "Command (from the repository root, in cmd after settings64.bat):",
        "  python scripts/vivado_irq_ctrl.py synth",
        "which writes build/vivado/irq_ctrl_files.txt and runs, for each line:",
        f"  vivado -mode batch -nolog -nojournal -source {SYNTH_TCL} -tclargs build/vivado/irq_ctrl_files.txt"
        " <LABEL> <NUM_SRC> <NUM_TGT> <PRIO_WIDTH> <SRC_MODE> <ADDR_WIDTH> <PERIOD_NS>",
        "",
        "SRC_MODE: s8t2 LLLLEEEE, s31t4 LE x 15 + L, s31t8p8 all L.",
        *lines,
        "",
        "Notes:",
        "- WHS_reg is the hold slack between registers. The hold slack of the ports is an artifact",
        "  of the out-of-context flow (I/O delays of 0 ns).",
        "- Results are valid for these tags only; placement is not monotonic with the period.",
        "- The synthesized netlist is simulated with the RTL testbench by",
        "  scripts/vivado_irq_ctrl.py netlist (results/netlist_summary.txt).",
        "",
    ])
    (RESULTS / "synth_summary.txt").write_text(text, encoding="utf-8", newline="\n")
    print("wrote ip/irq_ctrl/results/synth_summary.txt")
    return 0


def explore(periods):
    filelist = write_filelist()
    found = []
    for label, nsrc, ntgt, pw, mode, aw, case_period in SYNTH_CASES:
        for period in periods or [case_period]:
            print(f"explore {label} at {period} ns", flush=True)
            try:
                out = vivado(SYNTH_TCL, f"{filelist} {label} {nsrc} {ntgt} {pw} {mode} {aw} {period}", r"^RESULT ")
            except RuntimeError as e:
                print(f"  {e}".splitlines()[0], flush=True)
                continue
            line = re.search(r"^RESULT .*$", out, re.M).group(0).strip()
            print("  " + line, flush=True)
            found.append(line)
    print()
    print("explore (not a result, nothing written):")
    for line in found:
        print(line)
    return 0


# ---------------------------------------------------------------- netlist

def testbench_for_netlist(gen):
    """The RTL testbench with the generics as defaults and no generic map on the DUT
    (the netlist entity has no generics)."""
    src = TB.read_text(encoding="utf-8")
    src, n = re.subn(r"generic map \(NUM_SRC => NUM_SRC.*?ADDR_WIDTH => ADDR_WIDTH\)\s*",
                     "", src, count=1, flags=re.S)
    assert n == 1, "generic map of the DUT not found in the testbench"
    for name, value in gen.items():
        if name == "SRC_MODE":
            src, n = re.subn(rf"(\b{name}\s*:\s*string\s*:=\s*)\"[^\"]*\"", rf'\g<1>"{value}"', src, count=1)
        else:
            src, n = re.subn(rf"(\b{name}\s*:\s*integer\s*:=\s*)-?\d+", rf"\g<1>{value}", src, count=1)
        assert n == 1, f"generic {name} not found in the testbench"
    return src


def label(gen):
    shown = {k: (v if len(str(v)) <= 24 else str(v)[:21] + "...") for k, v in gen.items()}
    return " ".join(f"{k}={v}" for k, v in shown.items())


def netlist_case(index, filelist):
    gen = dict(CONFIGS["irq_ctrl"][index], SEED=index + 1)
    out = ROOT / "build" / "netlist" / f"irq_ctrl_cfg{index}"
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)

    vivado(NETLIST_TCL, f"{filelist} {out.as_posix()} {gen['NUM_SRC']} {gen['NUM_TGT']} "
                        f"{gen['PRIO_WIDTH']} {gen['SRC_MODE']} {gen['ADDR_WIDTH']}", r"^NETLIST_DONE ")

    (out / "irq_ctrl_tb.vhd").write_text(testbench_for_netlist(gen), encoding="utf-8", newline="\n")
    rc, log = run("xvhdl --2008 irq_ctrl_net.vhd irq_ctrl_tb.vhd", out)
    if rc == 0:
        rc, log2 = run("xelab -L unisim irq_ctrl_tb -s tb_snap", out)
        log += log2
    if rc == 0:
        rc, log3 = run("xsim tb_snap -R", out)
        log += log3
    (out / "xsim_run.txt").write_text(log, encoding="utf-8", newline="\n")

    passed = "TEST PASSED" in log and not re.search(r"^(Failure|FATAL_ERROR|ERROR)", log, re.M)
    lines = [f"{label(gen)}: {'PASS' if passed else 'FAIL'}"]
    m = re.search(r"coverage: .*", log)
    if m:
        lines.append("    " + m.group(0).strip())
    if not passed:
        lines.append(f"    see {out.relative_to(ROOT).as_posix()}/xsim_run.txt")
    return passed, lines


def netlist():
    if "XILINX_VIVADO" not in os.environ:
        print("XILINX_VIVADO is not set: run settings64.bat first")
        return 1
    filelist = write_filelist()
    all_ok = True
    blocks = []
    for index in NETLIST_CONFIGS:
        print(f"netlist configuration {index}", flush=True)
        ok, lines = netlist_case(index, filelist)
        print("\n".join(lines), flush=True)
        all_ok &= ok
        blocks += lines + [""]

    text = "\n".join([
        "irq_ctrl: post-synthesis netlist simulation",
        "",
        "For each configuration (taken from scripts/run_sim.py, same seed): synthesis of irq_ctrl",
        "with reg_bank (xc7z010clg400-1, out of context, Vivado 2023.1) and opt_design, functional",
        "VHDL netlist (write_vhdl -mode funcsim), then the self-checking testbench",
        "ip/irq_ctrl/tb/irq_ctrl_tb.vhd in xsim on that netlist. PASS means TEST PASSED.",
        "Command (from the repository root, in cmd after settings64.bat):",
        "  python scripts/vivado_irq_ctrl.py netlist",
        "",
        *blocks,
        f"{len(NETLIST_CONFIGS)} configurations: {'ALL PASSED' if all_ok else 'FAILED'}",
        "",
    ])
    (RESULTS / "netlist_summary.txt").write_text(text, encoding="utf-8", newline="\n")
    print("wrote ip/irq_ctrl/results/netlist_summary.txt")
    print("ALL PASSED" if all_ok else "FAILED")
    return 0 if all_ok else 1


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "explore":
        sys.exit(explore([float(x) for x in sys.argv[2:]]))
    if len(sys.argv) != 2 or cmd not in ("synth", "netlist"):
        print(__doc__)
        sys.exit(2)
    sys.exit(synth() if cmd == "synth" else netlist())
