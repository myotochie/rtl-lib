#!/usr/bin/env python3
"""Vivado runs of the reg_bank IP: synthesis summary and post-synthesis netlist simulation.

Run from the repository root, in cmd after
    call C:\\Xilinx\\Vivado\\2023.1\\settings64.bat

    python scripts/vivado_reg_bank.py synth     # writes ip/reg_bank/results/synth_summary.txt
    python scripts/vivado_reg_bank.py netlist   # writes ip/reg_bank/results/netlist_summary.txt

synth   runs scripts/synth_vivado_reg_bank.tcl for each case of SYNTH_CASES and copies the
        RESULT lines into the summary. It fails, and writes nothing, if a run has no RESULT
        line or does not meet timing.
netlist synthesizes reg_bank for some configurations of scripts/run_sim.py (same generics,
        same seed), exports the functional VHDL netlist (write_vhdl -mode funcsim) and runs
        the self-checking testbench ip/reg_bank/tb/reg_bank_tb.vhd on it in xsim. The
        testbench must print TEST PASSED, as in the RTL simulation: the synthesized logic,
        including the REG_ACCESS and REG_RESET strings read by Vivado, behaves as the RTL.
"""
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
from run_sim import CONFIGS  # noqa: E402

RESULTS = ROOT / "ip" / "reg_bank" / "results"
SYNTH_TCL = "scripts/synth_vivado_reg_bank.tcl"
NETLIST_TCL = "scripts/netlist_reg_bank.tcl"
TB = ROOT / "ip" / "reg_bank" / "tb" / "reg_bank_tb.vhd"

# (label, ADDR_WIDTH, NUM_REGS, REG_ACCESS, PERIOD_NS)
SYNTH_CASES = [
    ("n4", 8, 4, "WRCW", 4.0),
    ("n16", 8, 16, "WWWWRRRRCCCCWRCW", 4.0),
    ("n64", 8, 64, "WRCW" * 16, 4.0),
]

# Indexes in CONFIGS["reg_bank"] simulated on the netlist (seed = index + 1, as run_sim.py).
NETLIST_CONFIGS = [1, 3, 5, 7, 8]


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
    lines = []
    for label, aw, n, access, period in SYNTH_CASES:
        print(f"synth {label} NUM_REGS={n} at {period} ns", flush=True)
        out = vivado(SYNTH_TCL, f"{label} {aw} {n} {access} - {period}", r"^RESULT ")
        line = re.search(r"^RESULT .*$", out, re.M).group(0).strip()
        print("  " + line, flush=True)
        if "TIMING=MET" not in line:
            print("FAILED: timing not met, choose a longer period; summary not written")
            return 1
        lines.append(line)

    text = "\n".join([
        "reg_bank: synthesis summary",
        "",
        "Part xc7z010clg400-1, Vivado 2023.1, out of context, one clock clk_i, I/O delays 0 ns,",
        "ADDR_WIDTH 8, REG_RESET empty. One run per line, raw reports in build/vivado/<tag>/.",
        "Command (from the repository root, in cmd after settings64.bat):",
        "  python scripts/vivado_reg_bank.py synth",
        "which runs, for each line:",
        f"  vivado -mode batch -nolog -nojournal -source {SYNTH_TCL} -tclargs <LABEL> <ADDR_WIDTH> <NUM_REGS> <REG_ACCESS> - <PERIOD_NS>",
        "",
        *lines,
        "",
        "Notes:",
        "- Flip-flops: 32 per W or C register, none for R registers, plus the AXI state",
        "  (holding registers, response flags, read data, host strobes).",
        "- WHS_reg is the hold slack between registers. The hold slack of the ports is an artifact",
        "  of the out-of-context flow (I/O delays of 0 ns).",
        "- Results are valid for these tags only; placement is not monotonic with the period.",
        "- The synthesized netlist is simulated with the RTL testbench by",
        "  scripts/vivado_reg_bank.py netlist (results/netlist_summary.txt).",
        "",
    ])
    (RESULTS / "synth_summary.txt").write_text(text, encoding="utf-8", newline="\n")
    print("wrote ip/reg_bank/results/synth_summary.txt")
    return 0


# ---------------------------------------------------------------- netlist

def testbench_for_netlist(gen):
    """The RTL testbench with the generics as defaults and no generic map on the DUT
    (the netlist entity has no generics)."""
    src = TB.read_text(encoding="utf-8")
    src, n = re.subn(r"generic map \(ADDR_WIDTH => ADDR_WIDTH.*?REG_RESET => REG_RESET\)\s*",
                     "", src, count=1, flags=re.S)
    assert n == 1, "generic map of the DUT not found in the testbench"
    for name, value in gen.items():
        if name in ("REG_ACCESS", "REG_RESET"):
            src, n = re.subn(rf"(\b{name}\s*:\s*string\s*:=\s*)\"[^\"]*\"", rf'\g<1>"{value}"', src, count=1)
        else:
            src, n = re.subn(rf"(\b{name}\s*:\s*integer\s*:=\s*)-?\d+", rf"\g<1>{value}", src, count=1)
        assert n == 1, f"generic {name} not found in the testbench"
    return src


def label(gen):
    shown = {k: (v if len(str(v)) <= 24 else str(v)[:21] + "...") for k, v in gen.items()}
    return " ".join(f"{k}={v}" for k, v in shown.items())


def netlist_case(index):
    gen = dict(CONFIGS["reg_bank"][index], SEED=index + 1)
    gen.setdefault("REG_RESET", "")
    out = ROOT / "build" / "netlist" / f"reg_bank_cfg{index}"
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)

    reset = gen["REG_RESET"] or "-"
    vivado(NETLIST_TCL, f"{out.as_posix()} {gen['ADDR_WIDTH']} {gen['NUM_REGS']} "
                        f"{gen['REG_ACCESS']} {reset}", r"^NETLIST_DONE ")

    (out / "reg_bank_tb.vhd").write_text(testbench_for_netlist(gen), encoding="utf-8", newline="\n")
    rc, log = run("xvhdl --2008 reg_bank_net.vhd reg_bank_tb.vhd", out)
    if rc == 0:
        rc, log2 = run("xelab -L unisim reg_bank_tb -s tb_snap", out)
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
    all_ok = True
    blocks = []
    for index in NETLIST_CONFIGS:
        print(f"netlist configuration {index}", flush=True)
        ok, lines = netlist_case(index)
        print("\n".join(lines), flush=True)
        all_ok &= ok
        blocks += lines + [""]

    text = "\n".join([
        "reg_bank: post-synthesis netlist simulation",
        "",
        "For each configuration (taken from scripts/run_sim.py, same seed): synthesis",
        "(xc7z010clg400-1, out of context, Vivado 2023.1) and opt_design, functional VHDL",
        "netlist (write_vhdl -mode funcsim), then the self-checking testbench",
        "ip/reg_bank/tb/reg_bank_tb.vhd in xsim on that netlist. PASS means TEST PASSED.",
        "Command (from the repository root, in cmd after settings64.bat):",
        "  python scripts/vivado_reg_bank.py netlist",
        "",
        *blocks,
        f"{len(NETLIST_CONFIGS)} configurations: {'ALL PASSED' if all_ok else 'FAILED'}",
        "",
    ])
    (RESULTS / "netlist_summary.txt").write_text(text, encoding="utf-8", newline="\n")
    print("wrote ip/reg_bank/results/netlist_summary.txt")
    print("ALL PASSED" if all_ok else "FAILED")
    return 0 if all_ok else 1


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in ("synth", "netlist"):
        print(__doc__)
        sys.exit(2)
    sys.exit(synth() if sys.argv[1] == "synth" else netlist())
