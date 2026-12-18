# timer_pwm

CLINT-like timer (64-bit `mtime`, one `mtimecmp` and one software interrupt per hart) and multi-channel PWM with double-buffered period and duty cycles, behind an AXI4-Lite slave. Built on `reg_bank` 0.6.0, used unchanged. Version 0.8.0 (not released yet).

- Specification: [`spec/SPEC.md`](spec/SPEC.md)
- RTL: `rtl/timer_pwm_pkg.vhd`, `rtl/timer_pwm.vhd` (VHDL-2008), plus `ip/reg_bank/rtl/` (dependency)
- Testbench: `tb/timer_pwm_tb.vhd`
- Results: `results/`

## Register map

| Offset | Register | Access |
|---|---|---|
| `0x00` | `CTRL`: bit 0 `TIME_EN`, bit 1 `PWM_EN`, bit 2 `PWM_HOLD`, bits 8 + c `PWM_POL(c)` | RW |
| `0x04` | `TIME_PRESC`: `mtime` advances every `TIME_PRESC + 1` cycles | RW |
| `0x08`, `0x0C` | `MTIME_LO`, `MTIME_HI` | RW |
| `0x10` | `MTIP`: bit h = timer interrupt of hart h | R |
| `0x14` | `PWM_PRESC` | RW |
| `0x18` | `PWM_PERIOD`: last count of the period | RW |
| `0x20 + 4h` | `MSIP_h`: bit 0 = software interrupt of hart h | RW |
| `0x40 + 8h`, `0x44 + 8h` | `MTIMECMP_LO_h`, `MTIMECMP_HI_h` | RW |
| `0x80 + 4c` | `PWM_DUTY_c`: active counts per period | RW |

64-bit registers are read and written in two halves with the usual RISC-V sequences (SPEC section 4). Period and duty updates take effect at the end of a period; `PWM_HOLD` groups several updates.

## Reproduce the results

From the repository root:

```
python scripts/run_sim.py timer_pwm
python scripts/mutation_check.py timer_pwm
```

Synthesis and netlist simulation (Vivado 2023.1, cmd after `settings64.bat`):

```
python scripts/vivado_timer_pwm.py synth     # results/synth_summary.txt
python scripts/vivado_timer_pwm.py netlist   # results/netlist_summary.txt
```

## Status

Simulation: 8 configurations and 8 illegal values (`results/sim_summary.txt`). Mutation check: 26 of 26 caught (`results/mutation_summary.txt`). Post-synthesis netlist: the testbench passes on 5 configurations (`results/netlist_summary.txt`). Synthesis on `xc7z010clg400-1` (`results/synth_summary.txt`): `TIMING=MET` at 6.0 ns for 1 hart, 4 channels, 16 bits (315 LUT, 545 FF) and for 8 harts, 8 channels, 32 bits (909 LUT, 1472 FF). Formal: not yet (SPEC section 10, issue #12).
