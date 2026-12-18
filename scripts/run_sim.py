#!/usr/bin/env python3
"""Compile an IP with GHDL and run its testbench in several configurations.

Works on Windows, Linux and macOS (only needs Python 3 and GHDL in the PATH).

Usage:
    python scripts/run_sim.py [ip_name]

Writes ip/<ip_name>/results/sim_summary.txt with the command and the result
of each configuration.

Two kinds of runs per IP:
  - CONFIGS: the testbench must print TEST PASSED.
  - ILLEGAL: illegal parameter values. The run must fail with the expected
    message (elaboration assertion, CONVENTIONS section 6).
"""

import re
import shutil
import subprocess
import sys
from pathlib import Path

from ip_deps import rtl_files

ROOT = Path(__file__).resolve().parent.parent


def g(**kw):
    return kw


# Clock configurations (write period ps, read period ps, read phase ps) for async_fifo.
# The last two are 100:1 and 1:100: slow, so they are not used in every configuration.
RATIOS_BASE = [
    (10000, 10000, 0),       # equal clocks, same phase
    (10000, 10000, 5000),    # equal clocks, opposite phase
    (10000, 5000, 1234),     # read clock 2x faster
    (5000, 10000, 777),      # write clock 2x faster
    (30000, 70000, 1111),    # 3:7
    (70000, 30000, 2222),    # 7:3
]
RATIOS_EXTREME = [
    (1000, 100000, 500),     # write clock 100x faster
    (100000, 1000, 333),     # read clock 100x faster
]
RATIOS_EQUAL = RATIOS_BASE[:2]


def async_cfgs(width, depth, stages, ratios):
    return [
        g(WIDTH=width, DEPTH=depth, SYNC_STAGES=stages, WR_PS=w, RD_PS=r, RD_PHASE_PS=p)
        for (w, r, p) in ratios
    ]


def uart_cfg(baud, data_bits, parity, stop_bits, clk=100_000_000, words=40):
    return g(CLK_FREQ_HZ=clk, BAUD=baud, DATA_BITS=data_bits, PARITY=parity,
             STOP_BITS=stop_bits, WORDS=words)



def crc_cfgs():
    """CRC catalogue (ip/crc/model/crc_model.py): every algorithm at two data widths,
    plus a few extra widths and lower-case hexadecimal strings on CRC-32."""
    sys.path.insert(0, str(ROOT / "ip" / "crc" / "model"))
    from crc_model import CATALOGUE

    def cfg(name, dw, messages=30, lower=False):
        w, poly, init, refin, refout, xorout, check = CATALOGUE[name]
        h = (w + 3) // 4
        fmt = f"0{h}x" if lower else f"0{h}X"
        return g(CRC_WIDTH=w, DATA_WIDTH=dw, POLY=format(poly, fmt), INIT=format(init, fmt),
                 XOROUT=format(xorout, fmt), REFIN=str(refin).lower(),
                 REFOUT=str(refout).lower(), CHECK=format(check, fmt), MESSAGES=messages)

    extra = [1, 5, 12, 16, 24, 32, 64]
    out = []
    for i, name in enumerate(CATALOGUE):
        out.append(cfg(name, 8))
        out.append(cfg(name, extra[i % len(extra)]))
    for dw in (1, 5, 16, 32, 64):
        out.append(cfg("CRC-32/ISO-HDLC", dw))
    out.append(cfg("CRC-32/ISO-HDLC", 8, lower=True))
    out.append(cfg("CRC-16/IBM-3740", 12, messages=60))
    return out


def reg_bank_cfgs():
    """Register counts 1 to 64, minimum and maximum ADDR_WIDTH, every access pattern, and
    REG_RESET empty, upper case, lower case and with separators (SPEC section 9)."""
    import random
    rng = random.Random(2026)

    def reset(n, lower=False, sep=False):
        words = [format(rng.randrange(1 << 32), "08x" if lower else "08X") for _ in range(n)]
        return ("_" if sep else "").join(words)

    return [
        g(ADDR_WIDTH=8, NUM_REGS=4, REG_ACCESS="WWWW"),
        g(ADDR_WIDTH=8, NUM_REGS=4, REG_ACCESS="WRCW", REG_RESET=reset(4, lower=True, sep=True)),
        g(ADDR_WIDTH=3, NUM_REGS=1, REG_ACCESS="W", REG_RESET=reset(1)),
        g(ADDR_WIDTH=3, NUM_REGS=2, REG_ACCESS="RC"),
        g(ADDR_WIDTH=6, NUM_REGS=16, REG_ACCESS="WWWWRRRRCCCCWRCW", REG_RESET=reset(16)),
        g(ADDR_WIDTH=32, NUM_REGS=16, REG_ACCESS="CWRWCWRWCWRWCWRW", REG_RESET=reset(16, sep=True)),
        g(ADDR_WIDTH=8, NUM_REGS=8, REG_ACCESS="RRRRRRRR"),
        g(ADDR_WIDTH=8, NUM_REGS=8, REG_ACCESS="CCCCCCCC", REG_RESET=reset(8)),
        g(ADDR_WIDTH=8, NUM_REGS=64, REG_ACCESS="WRCW" * 16, REG_RESET=reset(64), TRANSACTIONS=2500),
        g(ADDR_WIDTH=12, NUM_REGS=64, REG_ACCESS="W" * 64, TRANSACTIONS=2500),
    ]


def irq_ctrl_cfgs():
    """Sources 1 to 31, targets 1 to 8, priority widths 1 to 8, level, edge and mixed
    gateways, minimum and maximum ADDR_WIDTH (SPEC section 9)."""
    return [
        g(NUM_SRC=8, NUM_TGT=2, PRIO_WIDTH=3, SRC_MODE="LLLLLLLL", ADDR_WIDTH=8),
        g(NUM_SRC=8, NUM_TGT=2, PRIO_WIDTH=3, SRC_MODE="LELELELE", ADDR_WIDTH=6),
        g(NUM_SRC=1, NUM_TGT=1, PRIO_WIDTH=1, SRC_MODE="L", ADDR_WIDTH=6),
        g(NUM_SRC=2, NUM_TGT=1, PRIO_WIDTH=1, SRC_MODE="EE", ADDR_WIDTH=32, TRANSACTIONS=4000),
        g(NUM_SRC=5, NUM_TGT=3, PRIO_WIDTH=2, SRC_MODE="EEEEE", ADDR_WIDTH=7),
        g(NUM_SRC=16, NUM_TGT=4, PRIO_WIDTH=8, SRC_MODE="LLLLEEEELLLLEEEE", ADDR_WIDTH=8),
        g(NUM_SRC=31, NUM_TGT=1, PRIO_WIDTH=3, SRC_MODE="L" * 31, ADDR_WIDTH=6, TRANSACTIONS=4000),
        g(NUM_SRC=31, NUM_TGT=4, PRIO_WIDTH=5, SRC_MODE="LE" * 15 + "L", ADDR_WIDTH=12, TRANSACTIONS=4000),
        g(NUM_SRC=12, NUM_TGT=8, PRIO_WIDTH=4, SRC_MODE="LLLEEELLLEEE", ADDR_WIDTH=8, TRANSACTIONS=4000),
        g(NUM_SRC=31, NUM_TGT=8, PRIO_WIDTH=8, SRC_MODE="LE" * 15 + "L", ADDR_WIDTH=8, TRANSACTIONS=4000),
    ]


def timer_pwm_cfgs():
    """Harts 1, 2, 8; PWM channels 1, 4, 8; PWM widths 2, 16, 32; ADDR_WIDTH 8 to 32;
    smallest and largest configurations (SPEC section 9)."""
    return [
        g(NUM_HART=1, NUM_PWM=4, PWM_WIDTH=16, ADDR_WIDTH=8),
        g(NUM_HART=1, NUM_PWM=1, PWM_WIDTH=2, ADDR_WIDTH=8),
        g(NUM_HART=2, NUM_PWM=4, PWM_WIDTH=16, ADDR_WIDTH=32),
        g(NUM_HART=2, NUM_PWM=8, PWM_WIDTH=2, ADDR_WIDTH=8),
        g(NUM_HART=8, NUM_PWM=1, PWM_WIDTH=32, ADDR_WIDTH=12),
        g(NUM_HART=1, NUM_PWM=4, PWM_WIDTH=32, ADDR_WIDTH=8),
        g(NUM_HART=2, NUM_PWM=2, PWM_WIDTH=8, ADDR_WIDTH=9),
        g(NUM_HART=8, NUM_PWM=8, PWM_WIDTH=32, ADDR_WIDTH=8, TRANSACTIONS=4000),
    ]


# Generics of each simulated configuration (SPEC section 9 of each IP).
CONFIGS = {
    "sync_fifo": [g(WIDTH=1, DEPTH=2), g(WIDTH=8, DEPTH=16), g(WIDTH=32, DEPTH=1024)],
    "async_fifo": (
        async_cfgs(1, 4, 2, RATIOS_BASE + RATIOS_EXTREME)
        + async_cfgs(8, 16, 2, RATIOS_BASE)
        + async_cfgs(32, 256, 3, RATIOS_BASE + RATIOS_EXTREME)
        + async_cfgs(16, 32, 4, RATIOS_EQUAL)
    ),
    "crc": crc_cfgs(),
    "reg_bank": reg_bank_cfgs(),
    "irq_ctrl": irq_ctrl_cfgs(),
    "timer_pwm": timer_pwm_cfgs(),
    # 100 MHz clock: BIT_CLKS 16, 20, 33, 100, then 48 MHz and 868 (115200 baud) for realistic values.
    "uart": [
        uart_cfg(6_250_000, 8, 0, 1),
        uart_cfg(6_250_000, 8, 1, 2),
        uart_cfg(6_250_000, 5, 0, 1),
        uart_cfg(5_000_000, 8, 1, 1),
        uart_cfg(3_030_303, 8, 2, 2),
        uart_cfg(1_000_000, 7, 1, 2),
        uart_cfg(1_000_000, 8, 2, 1),
        uart_cfg(1_000_000, 6, 0, 2),
        uart_cfg(115_200, 8, 0, 1, clk=48_000_000, words=4),
        uart_cfg(115_200, 8, 0, 1, words=4),
    ],
}

# Illegal parameter values: (generics, text expected in the failure message).
ILLEGAL = {
    "sync_fifo": [
        (g(DEPTH=6), "sync_fifo: DEPTH must be a power of two"),
        (g(DEPTH=8192), "sync_fifo: DEPTH must be a power of two"),
        (g(WIDTH=2000), "sync_fifo: WIDTH must be 1 to 1024"),
    ],
    "async_fifo": [
        (g(DEPTH=6), "async_fifo: DEPTH must be a power of two"),
        (g(DEPTH=2), "async_fifo: DEPTH must be a power of two"),
        (g(SYNC_STAGES=1), "async_fifo: SYNC_STAGES must be 2 to 4"),
        (g(SYNC_STAGES=5), "async_fifo: SYNC_STAGES must be 2 to 4"),
        (g(WIDTH=2000), "async_fifo: WIDTH must be 1 to 1024"),
    ],
    "crc": [
        (g(CRC_WIDTH=2), "crc: CRC_WIDTH must be 3 to 64"),
        (g(CRC_WIDTH=65), "crc: CRC_WIDTH must be 3 to 64"),
        (g(DATA_WIDTH=65), "crc: DATA_WIDTH must be 1 to 64"),
        (g(DATA_WIDTH=0), "crc: DATA_WIDTH must be 1 to 64"),
        (g(POLY="04C11DBG"), "crc: POLY, INIT and XOROUT must be non-empty hexadecimal strings"),
        (g(XOROUT="xyz"), "crc: POLY, INIT and XOROUT must be non-empty hexadecimal strings"),
        (g(POLY="104C11DB7"), "crc: POLY does not fit in CRC_WIDTH bits"),
        (g(INIT="1FFFFFFFF"), "crc: INIT does not fit in CRC_WIDTH bits"),
        (g(XOROUT="1FFFFFFFF"), "crc: XOROUT does not fit in CRC_WIDTH bits"),
        (g(POLY="04C11DB6"), "crc: POLY must be odd (the x^0 term must be present)"),
    ],
    "reg_bank": [
        (g(NUM_REGS=0), "reg_bank: NUM_REGS must be 1 to 64"),
        (g(ADDR_WIDTH=9, NUM_REGS=65, REG_ACCESS="W" * 65), "reg_bank: NUM_REGS must be 1 to 64"),
        (g(ADDR_WIDTH=2, NUM_REGS=1, REG_ACCESS="W"), "reg_bank: ADDR_WIDTH must be 3 to 32"),
        (g(ADDR_WIDTH=33), "reg_bank: ADDR_WIDTH must be 3 to 32"),
        (g(ADDR_WIDTH=4, NUM_REGS=5, REG_ACCESS="WWWWW"), "reg_bank: ADDR_WIDTH too small for NUM_REGS"),
        (g(REG_ACCESS="WWW"), "reg_bank: REG_ACCESS must have NUM_REGS characters"),
        (g(REG_ACCESS="WRCx"), "reg_bank: REG_ACCESS characters must be W, R or C"),
        (g(REG_RESET="1234"), "reg_bank: REG_RESET must be empty or 8 * NUM_REGS hexadecimal digits"),
        (g(NUM_REGS=1, REG_ACCESS="W", REG_RESET="0000000g"),
         "reg_bank: REG_RESET must be empty or 8 * NUM_REGS hexadecimal digits"),
    ],
    "irq_ctrl": [
        (g(NUM_SRC=0), "irq_ctrl: NUM_SRC must be 1 to 31"),
        (g(NUM_SRC=32, SRC_MODE="L" * 32), "irq_ctrl: NUM_SRC must be 1 to 31"),
        (g(NUM_TGT=0), "irq_ctrl: NUM_TGT must be 1 to 8"),
        (g(NUM_TGT=9, ADDR_WIDTH=9), "irq_ctrl: NUM_TGT must be 1 to 8"),
        (g(PRIO_WIDTH=0), "irq_ctrl: PRIO_WIDTH must be 1 to 8"),
        (g(PRIO_WIDTH=9), "irq_ctrl: PRIO_WIDTH must be 1 to 8"),
        (g(SRC_MODE="LLLLLLL"), "irq_ctrl: SRC_MODE must have NUM_SRC characters"),
        (g(SRC_MODE="LLLLLLLX"), "irq_ctrl: SRC_MODE characters must be L or E"),
        (g(ADDR_WIDTH=33), "irq_ctrl: ADDR_WIDTH must be 3 to 32"),
        (g(NUM_TGT=3, ADDR_WIDTH=6), "irq_ctrl: ADDR_WIDTH too small for the register map"),
    ],
    "timer_pwm": [
        (g(NUM_HART=0), "timer_pwm: NUM_HART must be 1 to 8"),
        (g(NUM_HART=9), "timer_pwm: NUM_HART must be 1 to 8"),
        (g(NUM_PWM=0), "timer_pwm: NUM_PWM must be 1 to 8"),
        (g(NUM_PWM=9), "timer_pwm: NUM_PWM must be 1 to 8"),
        (g(PWM_WIDTH=1), "timer_pwm: PWM_WIDTH must be 2 to 32"),
        (g(PWM_WIDTH=33), "timer_pwm: PWM_WIDTH must be 2 to 32"),
        (g(ADDR_WIDTH=7), "timer_pwm: ADDR_WIDTH must be 8 to 32"),
        (g(ADDR_WIDTH=33), "timer_pwm: ADDR_WIDTH must be 8 to 32"),
    ],
    "uart": [
        (g(BAUD=50_000_000), "uart: BIT_CLKS (CLK_FREQ_HZ / BAUD) must be 16 to 65535"),
        (g(BAUD=1), "uart: BIT_CLKS (CLK_FREQ_HZ / BAUD) must be 16 to 65535"),
        (g(BAUD=6_100_000), "uart: rounding error of BIT_CLKS exceeds 2 percent"),
        (g(CLK_FREQ_HZ=600_000_000), "uart: CLK_FREQ_HZ must be 1 to 500000000"),
        (g(DATA_BITS=4), "uart: DATA_BITS must be 5 to 8"),
        (g(DATA_BITS=9), "uart: DATA_BITS must be 5 to 8"),
        (g(PARITY=3), "uart: PARITY must be 0, 1 or 2"),
        (g(STOP_BITS=3), "uart: STOP_BITS must be 1 or 2"),
    ],
}


def run(cmd, cwd):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)


def label(gen):
    return " ".join(f"{k}={v}" for k, v in gen.items())


def sim_cmd(work, tb_unit, gen):
    return (
        ["ghdl", "--elab-run", "--std=08", f"--workdir={work}"]
        + [f"-g{k}={v}" for k, v in gen.items()]
        + [tb_unit]
    )


def main() -> int:
    ip = sys.argv[1] if len(sys.argv) > 1 else "sync_fifo"
    ip_dir = ROOT / "ip" / ip
    if not ip_dir.is_dir():
        print(f"unknown IP '{ip}'")
        return 2
    if ip not in CONFIGS:
        print(f"no simulation configuration for '{ip}' in scripts/run_sim.py")
        return 2
    if shutil.which("ghdl") is None:
        print("ghdl not found in PATH. Install GHDL and reopen the terminal.")
        return 2

    rtl = rtl_files(ip)   # dependencies first (scripts/ip_deps.py)
    tb = sorted(ip_dir.glob("tb/*.vhd"))
    work = ROOT / "build" / "ghdl" / ip
    work.mkdir(parents=True, exist_ok=True)

    analyze = ["ghdl", "-a", "--std=08", f"--workdir={work}"] + [str(p) for p in rtl + tb]
    res = run(analyze, ROOT)
    if res.returncode != 0:
        print("analysis FAILED")
        print(res.stdout + res.stderr)
        return 1

    tb_unit = f"{ip}_tb"
    lines = [f"{ip}: simulation summary", "", "Command: python scripts/run_sim.py " + ip, ""]
    ok_all = True

    for index, gen in enumerate(CONFIGS[ip]):
        gen = dict(gen, SEED=index + 1) if ip in ("async_fifo", "uart", "crc", "reg_bank", "irq_ctrl", "timer_pwm") else gen
        res = run(sim_cmd(work, tb_unit, gen), ROOT)
        out = res.stdout + res.stderr
        passed = res.returncode == 0 and "TEST PASSED" in out
        ok_all &= passed
        status = "PASS" if passed else "FAIL"
        print(f"{label(gen)}: {status}")
        lines.append(f"{label(gen)}: {status}")
        for m in re.finditer(r"@\S+:\(report note\): (coverage|transfers):.*", out):
            lines.append("    " + m.group(0).split("(report note): ", 1)[1])
        if not passed:
            print(out)
        lines.append("")

    lines.append("Illegal parameters (the run must fail with the expected message):")
    for gen, expected in ILLEGAL[ip]:
        res = run(sim_cmd(work, tb_unit, gen), ROOT)
        out = res.stdout + res.stderr
        rejected = res.returncode != 0 and expected in out
        ok_all &= rejected
        status = "REJECTED" if rejected else "NOT REJECTED"
        print(f"illegal {label(gen)}: {status}")
        lines.append(f"  {label(gen)}: {status}")
        if not rejected:
            print(out)
    lines.append("")

    results = ip_dir / "results"
    results.mkdir(exist_ok=True)
    (results / "sim_summary.txt").write_text("\n".join(lines), encoding="utf-8", newline="\n")
    print("ALL PASSED" if ok_all else "SOME FAILED")
    return 0 if ok_all else 1


if __name__ == "__main__":
    sys.exit(main())