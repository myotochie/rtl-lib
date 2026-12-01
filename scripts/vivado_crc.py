#!/usr/bin/env python3
"""Vivado runs of the crc IP: synthesis summary and post-synthesis netlist check.

Run from the repository root, in cmd after
    call C:\\Xilinx\\Vivado\\2023.1\\settings64.bat

    python scripts/vivado_crc.py synth     # writes ip/crc/results/synth_summary.txt
    python scripts/vivado_crc.py netlist   # writes ip/crc/results/netlist_summary.txt

synth   runs scripts/synth_vivado_crc.tcl for each case of SYNTH_CASES and copies the RESULT
        lines into the summary. It fails, and writes nothing, if a run has no RESULT line or
        does not meet timing.
netlist checks that Vivado reads the POLY, INIT and XOROUT string generics as GHDL does.
        For each case of NETLIST_CASES it synthesizes crc (scripts/netlist_crc.tcl), then
          - compares the INIT property (power-up value) of every state_reg bit with INIT;
          - simulates the functional netlist in xsim against the Python reference model
            (ip/crc/model/crc_model.py): CRC after reset, after clear_i and after two
            messages, one of them "123456789" when DATA_WIDTH is 8.
        The FDRE/FDSE type of a bit is printed but not checked: Vivado may move the
        synchronous reset value into the D-input LUT and use an FDRE for a bit that resets to 1.
"""
import os
import random
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "ip" / "crc" / "model"))
from crc_model import CATALOGUE, bitwise, reflect, words_to_bytes  # noqa: E402

RESULTS = ROOT / "ip" / "crc" / "results"
SYNTH_TCL = "scripts/synth_vivado_crc.tcl"
NETLIST_TCL = "scripts/netlist_crc.tcl"

# (algorithm in synth_vivado_crc.tcl, DATA_WIDTH, PERIOD_NS)
SYNTH_CASES = [
    ("CRC-32/ISO-HDLC", 8, 4.0),
    ("CRC-16/IBM-3740", 16, 4.0),
    ("CRC-32/ISO-HDLC", 32, 6.0),
    ("CRC-64/XZ", 64, 5.5),
]

# (label, CRC_WIDTH, DATA_WIDTH, POLY, INIT, XOROUT, REFIN, REFOUT); DATA_WIDTH multiple of 8.
NETLIST_CASES = [
    ("CRC-32/ISO-HDLC", 32, 8, "04C11DB7", "FFFFFFFF", "FFFFFFFF", True, True),
    ("CRC-8 INIT=01", 8, 8, "07", "01", "00", False, False),
    ("CRC-8 INIT=A5", 8, 8, "07", "A5", "00", False, False),
    ("CRC-24/OPENPGP", 24, 8, "864CFB", "B704CE", "000000", False, False),
    ("CRC-32/BZIP2", 32, 8, "04C11DB7", "FFFFFFFF", "FFFFFFFF", False, False),
    ("CRC-16 XOROUT=5A3C", 16, 16, "8005", "0000", "5A3C", True, False),
    ("CRC-32/ISO-HDLC", 32, 32, "04C11DB7", "FFFFFFFF", "FFFFFFFF", True, True),
    ("CRC-64/XZ", 64, 64, "42F0E1EBA9EA3693", "FFFFFFFFFFFFFFFF", "FFFFFFFFFFFFFFFF", True, True),
]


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


def tag_of(label, dw):
    return re.sub(r"[^A-Za-z0-9]+", "_", label).strip("_") + f"_dw{dw}"


# ---------------------------------------------------------------- synth

def synth():
    lines = []
    for algo, dw, period in SYNTH_CASES:
        print(f"synth {algo} DATA_WIDTH={dw} at {period} ns", flush=True)
        out = vivado(SYNTH_TCL, f"{algo} {dw} {period}", r"^RESULT ")
        line = re.search(r"^RESULT .*$", out, re.M).group(0).strip()
        print("  " + line, flush=True)
        if "TIMING=MET" not in line:
            print("FAILED: timing not met, choose a longer period; summary not written")
            return 1
        lines.append(line)

    text = "\n".join([
        "crc: synthesis summary",
        "",
        "Part xc7z010clg400-1, Vivado 2023.1, out of context, one clock clk_i, I/O delays 0 ns.",
        "One run per line, raw reports in build/vivado/<tag>/.",
        "Command (from the repository root, in cmd after settings64.bat):",
        "  python scripts/vivado_crc.py synth",
        "which runs, for each line:",
        f"  vivado -mode batch -nolog -nojournal -source {SYNTH_TCL} -tclargs <ALGORITHM> <DATA_WIDTH> <PERIOD_NS>",
        "",
        *lines,
        "",
        "Notes:",
        "- DATA_WIDTH x CRC_WIDTH sets the XOR depth of the next-state logic (not pipelined).",
        "  DATA_WIDTH 32 is reported at 6.0 ns and DATA_WIDTH 64 at 5.5 ns, periods chosen to keep a WNS margin.",
        "- WHS_reg is the hold slack between registers. The hold slack of the ports is an artifact",
        "  of the out-of-context flow (I/O delays of 0 ns).",
        "- Results are valid for these tags only; placement is not monotonic with the period.",
        "- The generics are checked on the synthesized netlist by scripts/vivado_crc.py netlist",
        "  (results/netlist_summary.txt).",
        "",
    ])
    (RESULTS / "synth_summary.txt").write_text(text, encoding="utf-8", newline="\n")
    print("wrote ip/crc/results/synth_summary.txt")
    return 0


# ---------------------------------------------------------------- netlist

def testbench(w, dw, checks):
    """Verilog testbench for the netlist. checks: list of (step, words, expected)."""
    wh, dh = (w + 3) // 4, (dw + 3) // 4
    body = []
    for step, words, expected in checks:
        if step == "reset":
            body += ["    rst_n = 0; clr = 0; v = 0; st = 0;",
                     "    repeat (3) @(posedge clk); #1;"]
        elif step == "clear":
            body += ["    rst_n = 1; clr = 1; v = 0; st = 0;",
                     "    @(posedge clk); #1; clr = 0;"]
        else:
            body.append("    rst_n = 1; clr = 0;")
            for i, word in enumerate(words):
                body += [f"    v = 1; st = {1 if i == 0 else 0}; d = {dw}'h{word:0{dh}X};",
                         "    @(posedge clk); #1;"]
            body.append("    v = 0; st = 0;")
        body.append(f"    check(\"{step}\", {w}'h{expected:0{wh}X});")
    return "\n".join([
        "`timescale 1ns/1ps",
        "module tb;",
        f"  reg clk = 0, rst_n = 0, clr = 0, v = 0, st = 0;",
        f"  reg [{dw - 1}:0] d = 0;",
        f"  wire [{w - 1}:0] q;",
        "  integer errors = 0;",
        "  crc dut (.clk_i(clk), .rst_n_i(rst_n), .clear_i(clr), .valid_i(v), .start_i(st),",
        "           .data_i(d), .crc_o(q));",
        "  always #5 clk = ~clk;",
        f"  task check(input [8*16-1:0] name, input [{w - 1}:0] exp);",
        "    begin",
        "      if (q !== exp) begin",
        "        errors = errors + 1;",
        f"        $display(\"MISMATCH %0s: crc_o=%h expected %h\", name, q, exp);",
        "      end else",
        f"        $display(\"ok %0s: crc_o=%h\", name, q);",
        "    end",
        "  endtask",
        "  initial begin",
        "    #200;                 // global set/reset of the netlist",
        "    @(posedge clk); #1;",
        *body,
        "    if (errors == 0) $display(\"NETLIST PASSED\");",
        "    else $display(\"NETLIST FAILED (%0d errors)\", errors);",
        "    $finish;",
        "  end",
        "endmodule",
        "",
    ])


def netlist_case(case, seed):
    label, w, dw, poly, init, xorout, refin, refout = case
    params = (w, int(poly, 16), int(init, 16), refin, refout, int(xorout, 16), None)
    out = ROOT / "build" / "netlist" / tag_of(label, dw)
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)

    vivado(NETLIST_TCL, f"{out.as_posix()} {w} {dw} {poly} {init} {xorout} "
                        f"{str(refin).lower()} {str(refout).lower()}", r"^NETLIST_DONE ")

    report = []
    ok = True

    # Power-up value of each register bit.
    cells = {}
    for ln in (out / "state_init.txt").read_text().splitlines():
        bit, ref, prop = ln.split()
        cells[int(bit)] = (ref, prop.endswith("1"))
    init_v = int(init, 16)
    bad = [b for b in range(w) if b not in cells or cells[b][1] != bool((init_v >> b) & 1)]
    fdre = sorted(b for b, (ref, _) in cells.items() if ref == "FDRE")
    report.append(f"  INIT property of state_reg: {'matches INIT' if not bad else 'MISMATCH on bits ' + str(bad)}"
                  f" ({len(cells)} bits; FDRE on bits {fdre})")
    ok &= not bad

    # Messages: "123456789" (catalogue check value) when DATA_WIDTH is 8, then random words.
    rng = random.Random(seed)
    nbytes = dw // 8
    if dw == 8:
        msg1 = list(b"123456789")
    else:
        msg1 = [rng.randrange(1 << dw) for _ in range(5)]
    msg2 = [rng.randrange(1 << dw) for _ in range(7)]

    def expected(words):
        return bitwise(params, words if dw == 8 else words_to_bytes(words, dw, refin))

    empty = bitwise(params, [])
    checks = [("reset", None, empty), ("message 1", msg1, expected(msg1)),
              ("clear", None, empty), ("message 2", msg2, expected(msg2))]
    if dw == 8 and label in CATALOGUE:
        assert expected(msg1) == CATALOGUE[label][6], "model differs from the catalogue"
        report.append(f"  message 1 is \"123456789\", catalogue check value {CATALOGUE[label][6]:0{(w + 3) // 4}X}")

    (out / "tb.v").write_text(testbench(w, dw, checks), encoding="utf-8", newline="\n")
    glbl = Path(os.environ["XILINX_VIVADO"]) / "data" / "verilog" / "src" / "glbl.v"
    rc, log = run(f"xvlog crc_net.v tb.v \"{glbl}\"", out)
    if rc == 0:
        rc, log2 = run("xelab -L unisims_ver tb glbl -s tb_snap", out)
        log += log2
    if rc == 0:
        rc, log3 = run("xsim tb_snap -R", out)
        log += log3
    (out / "xsim_run.txt").write_text(log, encoding="utf-8", newline="\n")
    for ln in log.splitlines():
        if ln.startswith(("ok ", "MISMATCH ")):
            report.append("  " + ln)
    passed = "NETLIST PASSED" in log
    if not passed:
        report.append(f"  xsim: no NETLIST PASSED, see {out.relative_to(ROOT).as_posix()}/xsim_run.txt")
    ok &= passed

    head = (f"{label} CRC_WIDTH={w} DATA_WIDTH={dw} POLY={poly} INIT={init} XOROUT={xorout} "
            f"REFIN={str(refin).lower()} REFOUT={str(refout).lower()}: {'PASS' if ok else 'FAIL'}")
    return ok, [head] + report


def netlist():
    if "XILINX_VIVADO" not in os.environ:
        print("XILINX_VIVADO is not set: run settings64.bat first")
        return 1
    all_ok = True
    blocks = []
    for i, case in enumerate(NETLIST_CASES):
        print(f"netlist {case[0]} DATA_WIDTH={case[2]}", flush=True)
        ok, lines = netlist_case(case, seed=i + 1)
        print("\n".join(lines), flush=True)
        all_ok &= ok
        blocks.append("\n".join(lines))

    text = "\n".join([
        "crc: post-synthesis netlist check",
        "",
        "Checks that Vivado 2023.1 reads the POLY, INIT and XOROUT string generics as GHDL does.",
        "For each parameter set: synthesis (xc7z010clg400-1, out of context) and opt_design,",
        "INIT property of every state_reg bit compared with INIT, then xsim simulation of the",
        "functional netlist (write_verilog -mode funcsim) against ip/crc/model/crc_model.py:",
        "crc_o after reset, after a message, after clear_i, after a second message.",
        "The FDRE/FDSE type is listed for information: Vivado may put the synchronous reset",
        "value of a bit in the D-input LUT and use an FDRE for a bit that resets to 1.",
        "Command (from the repository root, in cmd after settings64.bat):",
        "  python scripts/vivado_crc.py netlist",
        "",
        "\n\n".join(blocks),
        "",
        f"{len(NETLIST_CASES)} parameter sets: {'ALL PASSED' if all_ok else 'FAILED'}",
        "",
    ])
    (RESULTS / "netlist_summary.txt").write_text(text, encoding="utf-8", newline="\n")
    print("wrote ip/crc/results/netlist_summary.txt")
    print("ALL PASSED" if all_ok else "FAILED")
    return 0 if all_ok else 1


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in ("synth", "netlist"):
        print(__doc__)
        sys.exit(2)
    sys.exit(synth() if sys.argv[1] == "synth" else netlist())
