# timer_pwm: specification

**Status:** frozen for 0.8.0
**Version:** 0.8.0
**Language:** VHDL-2008
**Dependencies:** reg_bank 0.6.0

## 1. Summary

`timer_pwm` provides the time base of a small RISC-V SoC and a multi-channel PWM generator behind one AXI4-Lite slave. The timer part follows the RISC-V CLINT: a 64-bit `mtime` counter with a programmable prescaler, one 64-bit `mtimecmp` per hart that drives a level timer interrupt (MTIP), and one software interrupt bit per hart (MSIP). The PWM part has one counter with its own prescaler, shared by `NUM_PWM` edge-aligned channels, with double-buffered period and duty cycles so that an update never produces a truncated or mixed pulse. The AXI4-Lite slave is `reg_bank` 0.6.0, instantiated unchanged.

The two parts share only the clock, the reset and the bus. Differences with the CLINT are listed in section 10.

## 2. Parameters

| Name | Type | Default | Legal range | Meaning |
|---|---|---|---|---|
| `NUM_HART` | integer | 1 | 1 to 8 | Number of harts: `mtimecmp` registers, timer and software interrupt lines |
| `NUM_PWM` | integer | 4 | 1 to 8 | Number of PWM channels |
| `PWM_WIDTH` | integer | 16 | 2 to 32 | Width of the PWM counter, period and duty cycles |
| `ADDR_WIDTH` | integer | 8 | 8 to 32 | Width of the AXI byte addresses. The register map takes 160 bytes |

An illegal value stops the elaboration with a message starting with `timer_pwm: ` (section 6).

Dependency: `reg_bank` 0.6.0 (`ip/reg_bank/rtl/reg_bank_pkg.vhd`, `ip/reg_bank/rtl/reg_bank.vhd`), instantiated with `NUM_REGS = 40`, `REG_ACCESS` all `R`, `REG_RESET` empty and the `ADDR_WIDTH` of `timer_pwm`. Every register value is held in `timer_pwm` and driven on `reg_i`.

## 3. Ports

| Name | Direction | Width | Clock domain | Description |
|---|---|---|---|---|
| `clk_i` | in | 1 | | Clock, also the time base of `mtime` and of the PWM |
| `rst_n_i` | in | 1 | `clk_i` | Synchronous active-low reset |
| `s_axi_*` | | | `clk_i` | AXI4-Lite slave, the 19 ports of `reg_bank` with the same names, widths and rules (`reg_bank` SPEC sections 3 and 4) |
| `irq_timer_o` | out | `NUM_HART` | `clk_i` | Timer interrupt (MTIP) of each hart, level, registered |
| `irq_soft_o` | out | `NUM_HART` | `clk_i` | Software interrupt (MSIP) of each hart, level, registered |
| `pwm_o` | out | `NUM_PWM` | `clk_i` | PWM outputs, registered |
| `pwm_wrap_o` | out | 1 | `clk_i` | 1 for one cycle at each end of a PWM period, registered. Can drive an edge source of `irq_ctrl` |

## 4. Interfaces and protocol

AXI4-Lite exactly as `reg_bank` 0.6.0: 32-bit data, one outstanding transaction per direction, read latency 1 cycle, write response 2 cycles after the last of the address and data handshakes, SLVERR on an unmapped address (at or above `0xA0`).

Register map (byte offsets). Fields not listed, and registers of harts or channels that do not exist, read 0 and ignore writes with an OKAY response. The map does not depend on the generics.

| Offset | Name | Access | Reset | Fields |
|---|---|---|---|---|
| `0x00` | `CTRL` | read-write | `0x00000001` | bit 0 `TIME_EN`: `mtime` counts. Bit 1 `PWM_EN`: PWM runs. Bit 2 `PWM_HOLD`: period and duty updates are held back. Bit `8 + c` `PWM_POL(c)`: output of channel `c` inverted |
| `0x04` | `TIME_PRESC` | read-write | 0 | bits 15 to 0: `mtime` increments every `TIME_PRESC + 1` cycles |
| `0x08` | `MTIME_LO` | read-write | 0 | `mtime(31 downto 0)` |
| `0x0C` | `MTIME_HI` | read-write | 0 | `mtime(63 downto 32)` |
| `0x10` | `MTIP` | read-only | 0 | bit `h`: value of `irq_timer_o(h)` |
| `0x14` | `PWM_PRESC` | read-write | 0 | bits 15 to 0: the PWM counter advances every `PWM_PRESC + 1` cycles |
| `0x18` | `PWM_PERIOD` | read-write | 0 | bits `PWM_WIDTH - 1` to 0: last value of the PWM counter. The period is `PWM_PERIOD + 1` counts |
| `0x1C` | reserved | | 0 | |
| `0x20 + 4h`, `h` = 0 to 7 | `MSIP_h` | read-write | 0 | bit 0: software interrupt of hart `h` |
| `0x40 + 8h` | `MTIMECMP_LO_h` | read-write | `0xFFFFFFFF` | `mtimecmp(h)(31 downto 0)` |
| `0x44 + 8h` | `MTIMECMP_HI_h` | read-write | `0xFFFFFFFF` | `mtimecmp(h)(63 downto 32)` |
| `0x80 + 4c`, `c` = 0 to 7 | `PWM_DUTY_c` | read-write | 0 | bits `PWM_WIDTH - 1` to 0: number of active counts per period of channel `c` |

Every write uses the byte lanes of `wstrb`; a write with `wstrb = 0000` has no effect. Reading `PWM_PERIOD` or `PWM_DUTY_c` returns the last value written, which may not be in use yet (section 5).

Timing of a register access, from `reg_bank` (its SPEC section 4):

- A write takes effect at the edge that ends the cycle where `s_axi_bvalid_o` rises ("write edge" below).
- A read returns the register value before the edge where the read address is accepted.

64-bit accesses from a 32-bit bus are not atomic. Software uses the usual RISC-V sequences:

- Read of `mtime`: read HI, LO, HI again, and retry if the two HI values differ.
- Write of `mtimecmp`: write `0xFFFFFFFF` to LO, then the new HI, then the new LO. No intermediate value is below both the old and the new one, so no spurious interrupt is raised.
- Write of `mtime`: clear `TIME_EN`, write both halves, set `TIME_EN`.

## 5. Behavior

All updates happen at the rising edge of `clk_i`. Right-hand sides are values before the edge; `write(R)` means that the write edge of register `R` is this edge with `wstrb /= 0000`.

State: the registers of section 4, the prescaler counters `tcnt` and `pcnt` (16 bits), the PWM counter `cnt`, the active period `per` and the active duty cycles `duty(c)`.

Reset (`rst_n_i = 0`): registers take the reset values of section 4; `tcnt`, `pcnt`, `cnt`, `per` and `duty(c)` are 0; `irq_timer_o`, `irq_soft_o`, `pwm_o` and `pwm_wrap_o` are 0.

Time base:

- `time_tick = TIME_EN and tcnt = TIME_PRESC`.
- `mtime`: if `write(MTIME_LO)` or `write(MTIME_HI)`, the written bytes are replaced and the other bytes keep their value, with no increment at this edge. Otherwise `mtime := mtime + 1` (modulo `2**64`) if `time_tick`.
- `tcnt := 0` on a write of `MTIME_LO`, `MTIME_HI` or `TIME_PRESC`, or on `time_tick`; otherwise `tcnt + 1` if `TIME_EN`, and unchanged if not.

A write of `mtime` or of the prescaler therefore starts a full prescaler interval, and `tcnt` never exceeds `TIME_PRESC`.

Interrupts:

- `irq_timer_o(h) := mtime >= mtimecmp(h)`, unsigned comparison. The output follows `mtime` and `mtimecmp` with one cycle of latency, in both directions. It stays 1 until `mtimecmp(h)` is raised above `mtime` or `mtime` is written; there is no acknowledge bit.
- `irq_soft_o(h)` is the register bit `MSIP_h(0)`.

PWM, when `PWM_EN = 0`:

- `pcnt := 0`, `cnt := 0`, `per := PWM_PERIOD`, `duty(c) := PWM_DUTY_c`, whatever `PWM_HOLD` is. `pwm_wrap_o := 0` and `pwm_o(c) := PWM_POL(c)` (inactive level).

PWM, when `PWM_EN = 1`:

- `pwm_tick = (pcnt = PWM_PRESC)`. `pcnt := 0` on `write(PWM_PRESC)` or `pwm_tick`, otherwise `pcnt + 1`.
- `wrap = pwm_tick and cnt = per`. On `wrap`, `cnt := 0` and, if `PWM_HOLD = 0`, `per := PWM_PERIOD` and `duty(c) := PWM_DUTY_c` for every channel. On `pwm_tick` without `wrap`, `cnt := cnt + 1`.
- `pwm_wrap_o := wrap`.
- `pwm_o(c) := (cnt < duty(c)) xor PWM_POL(c)`.

Each period therefore has `per + 1` counts, the first `duty(c)` of them active, and all channels start their active phase together. `pwm_o` is one cycle behind `cnt`; the delay is the same for all channels.

Coherent update of several channels, or of the period and the duty cycles, while the PWM runs: set `PWM_HOLD`, write the registers, clear `PWM_HOLD`. All the new values are loaded at the same `wrap`.

## 6. Corner cases

| Case | Expected behavior |
|---|---|
| `NUM_HART` outside 1 to 8 | `timer_pwm: NUM_HART must be 1 to 8`, elaboration failure |
| `NUM_PWM` outside 1 to 8 | `timer_pwm: NUM_PWM must be 1 to 8` |
| `PWM_WIDTH` outside 2 to 32 | `timer_pwm: PWM_WIDTH must be 2 to 32` |
| `ADDR_WIDTH` outside 8 to 32 | `timer_pwm: ADDR_WIDTH must be 8 to 32` |
| After reset, before any configuration | `mtime` counts every cycle; `mtimecmp` is at its maximum, so no timer interrupt in practice |
| `mtimecmp(h) = 0` | `irq_timer_o(h)` is 1 for any `mtime` |
| `mtime` passes from `2**64 - 1` to 0 | Wraps; `irq_timer_o(h)` falls unless `mtimecmp(h) = 0` |
| `mtime` low half wraps between two bus reads | Values not coherent; detected by the HI, LO, HI sequence |
| Write of `mtime` at the same edge as `time_tick` | The write wins, the increment is lost |
| `TIME_PRESC` written at the same edge as `time_tick` | `mtime` increments, then the new interval starts |
| `MTIP` read just after a write of `mtimecmp` | `irq_timer_o` changes at the edge after the write edge. A read address accepted in the first cycle after the write response handshake can still return the old value |
| `PWM_DUTY_c = 0` | Output always inactive, no glitch |
| `PWM_DUTY_c > PWM_PERIOD` | Output always active, no glitch at the wrap |
| `PWM_PERIOD = 2**PWM_WIDTH - 1` | Legal; 100 % is then not reachable, since the largest duty is `2**PWM_WIDTH - 1` counts out of `2**PWM_WIDTH` |
| `PWM_PERIOD = 0` | Period of one count: output constant, `pwm_wrap_o` at each `pwm_tick` |
| Period or duty written while the PWM runs | Current period unchanged, new value from the next `wrap` |
| Duty written at the same edge as `wrap` | The old value is loaded; the new one is used one period later |
| `PWM_HOLD` set during several periods | The active values are reused at each `wrap` |
| `PWM_EN` cleared during a pulse | Pulse cut, outputs inactive one cycle after the write edge |
| `PWM_POL(c)` written while the PWM runs | Takes effect at once, not at the wrap |
| `PWM_PRESC` written while the PWM runs | Current count restarts its prescaler interval with the new value |
| Write to a missing hart or channel, to `MTIP` or to `0x1C` | Ignored, OKAY |
| Unmapped address | SLVERR, from `reg_bank` |

## 7. Architecture

- `reg_bank` (unchanged) as the AXI front end, all registers `R`: `timer_pwm` stores the implemented bits only and implements writes from `wr_o`, `wr_data_o` and `wr_strb_o`. Missing bits are constant 0.
- Time base: a 16-bit prescaler and a 64-bit counter with a single-cycle carry chain. This carry chain (15 `CARRY4`) is the critical path in every configuration: the first target of 5.0 ns was met for (1, 4, 16) with little margin and not for (8, 8, 32), so section 8 reports 6.0 ns.
- One 64-bit unsigned comparator per hart, with its result registered: the comparison starts from registers and ends in a register, and is not in series with the counter increment or with the bus.
- PWM: one prescaler, one counter, one equality comparator for the wrap, and per channel a duty register, an active duty register and a magnitude comparator with a registered output.

Alternatives discarded:

- `irq_timer_o` computed from the next state, as `irq_o` of `irq_ctrl`. It would put the write path or the 64-bit increment in series with the 64-bit comparison. In `irq_ctrl` a claim must be consistent with the previous one; here one cycle of latency has no functional effect, and the RISC-V privileged specification already lets MTIP change some time after a write of `mtimecmp`.
- The CLINT memory map (`msip` at `0x0000`, `mtimecmp` at `0x4000`, `mtime` at `0xBFF8`). It needs a sparse 16-bit address space, and `reg_bank` is dense. The compact map keeps the same registers and semantics; the offsets are driver constants.
- All MSIP bits in one register. Two harts that send an interrupt at the same time would each do a read-modify-write of the same word and could lose one. One word per hart, as in the CLINT, makes each write independent.
- A latch of `MTIME_HI` when `MTIME_LO` is read. The shadow value would be shared by all harts, so an access of one hart could corrupt the read of another. The HI, LO, HI sequence needs no hardware and is already used by RISC-V software.
- `W` registers of `reg_bank` for the configuration. They store 32 bits whatever `PWM_WIDTH` is and exist for missing harts and channels; `mtime` needs a hardware update anyway.
- One counter per PWM channel. Independent frequencies cost a counter and a prescaler per channel; several instances give the same result when it is needed.
- Unbuffered duty registers. Lowering the duty below the counter in the middle of a pulse gives a shortened pulse, and changing the period below the counter lets it run to its maximum.
- Center-aligned PWM and dead-time insertion. Useful for motor control, but not for the planned SoC; left for a later version.

## 8. Target metrics

Out-of-context synthesis and implementation, part `xc7z010clg400-1`, Vivado 2023.1, one clock, I/O delays 0 ns. `python scripts/vivado_timer_pwm.py synth` runs `scripts/synth_vivado_timer_pwm.tcl` for each reported case and writes `results/synth_summary.txt`. Results are reported as `TIMING=MET` at a chosen period.

| Metric | Target | Measured | Script |
|---|---|---|---|
| fmax | `TIMING=MET` at 6.0 ns for `NUM_HART = 1`, `NUM_PWM = 4`, `PWM_WIDTH = 16` and for the largest configuration (8, 8, 32) | MET at 6.0 ns for both (WNS 0.535 ns and 0.403 ns) | `scripts/vivado_timer_pwm.py synth` |
| Area | flip-flops about `132 + 66 * NUM_HART + 3 * PWM_WIDTH + NUM_PWM * (2 * PWM_WIDTH + 2)` plus `reg_bank` | 315 LUT, 545 FF (1, 4, 16); 909 LUT, 1472 FF (8, 8, 32); no BRAM, no DSP | `scripts/vivado_timer_pwm.py synth` |
| Latency `mtime` or `mtimecmp` to `irq_timer_o` | 1 cycle | checked by the testbench | `scripts/run_sim.py timer_pwm` |
| PWM resolution | 1 clock cycle (`PWM_PRESC = 0`) | checked by the testbench | `scripts/run_sim.py timer_pwm` |

## 9. Verification plan

Self-checking testbench `tb/timer_pwm_tb.vhd`: random AXI4-Lite write and read masters in parallel (as in the `irq_ctrl` testbench) and a cycle model of sections 4 and 5, including the `reg_bank` access timing. Every AXI response, every read value and every output is compared with the model after every edge. Random values are biased toward the interesting cases: `mtime` written close to a carry or to `2**64 - 1`, `mtimecmp` close to `mtime`, short periods, duties around 0 and the period.

| Feature | Check | Coverage item |
|---|---|---|
| `mtime` | `MTIME_LO`/`MTIME_HI` reads against the model | carry from the low to the high half, wrap of the 64 bits |
| Time prescaler | Model | prescaler 0 and above 0, prescaler written while counting, `TIME_EN` = 0 |
| `mtime` write | Model, with partial strobes | write at the same edge as a tick |
| Timer interrupt | `irq_timer_o` after every edge, `MTIP` reads | rise by counting, fall by a write of `mtimecmp`, on each hart |
| RISC-V sequences | Directed: HI, LO, HI read across a carry; `mtimecmp` update without a spurious interrupt | each sequence run |
| Software interrupt | `irq_soft_o` after every edge | set and cleared on each hart |
| PWM waveform | `pwm_o` and `pwm_wrap_o` after every edge | duty 0, duty above the period, intermediate duty, on each channel; period 0 |
| Double buffering | Model | duty or period written in the middle of a period, write at the same edge as a wrap |
| `PWM_HOLD` | Model | wrap while held with a pending update |
| Enable and polarity | Model | `PWM_EN` cleared during a pulse, both polarities |
| Independent PWM check | A monitor that does not use the model measures the active count and the length of complete periods in a directed phase | at least one measured period per channel |
| Register fields | Reads after random writes with random strobes; missing harts, channels and bits read 0 | partial strobes, write to a missing register |
| AXI | Responses against the model, SLVERR on unmapped addresses | unmapped read and write, B and R stalls |
| Reset | Reset with a response pending and the PWM running, then values checked | reset with pending response |
| Generics | `NUM_HART` 1, 2, 8; `NUM_PWM` 1, 4, 8; `PWM_WIDTH` 2, 16, 32; `ADDR_WIDTH` 8 and 32; smallest and largest configurations | |
| Illegal generics | Each elaboration failure of section 6, with its message | |
| Testbench quality | `scripts/mutation_check.py timer_pwm`, every mutant caught | |
| Synthesized netlist | `scripts/vivado_timer_pwm.py netlist`: this testbench on the post-synthesis netlist of 5 configurations in xsim | |
| Liveness | The directed phase fails if `pwm_wrap_o` does not come, and a global time limit fails a run that stops | |
| Formal | Documented exception, section 10 | |

The coverage items are counted, and the test fails if one is never reached.

## 10. Limits

- Compact register map, not the CLINT one (section 7); a CLINT driver needs its offsets changed. The semantics of `mtime`, `mtimecmp` and `msip` are kept.
- `mtime` counts `clk_i` cycles. If the clock is stopped or its frequency changes, so does the time base; there is no separate real-time clock input.
- 64-bit registers are accessed in two halves, without hardware atomicity (section 4).
- `CTRL` is shared by the timer and the PWM: if several harts write it, software must serialize the read-modify-write.
- No supervisor-level timer (`stimecmp`, Sstc extension) and no stop input for the debug mode.
- PWM: one frequency for all the channels of an instance, edge-aligned only, no dead time, no fault input.
- `pwm_o` is 0 during and after reset, until `PWM_POL` is written. A load that is active low needs an external pull or gate for that time.
- Clearing `PWM_EN` cuts the current pulse. For a clean stop, software sets the duty cycles to 0, waits for a wrap, then clears `PWM_EN`.
- The 64-bit increment of `mtime` in one cycle limits the clock to about 6 ns on `xc7z010clg400-1` (section 7), whatever the generics. A faster version would split the counter in two halves with a registered carry, which delays the high half by one cycle and needs a rule for reads and for the comparison during that cycle.
- Formal proof (`cnt <= per`, outputs constant for duty 0 and for duty above the period, `tcnt <= TIME_PRESC`) is not planned for 0.8.0; a GitHub issue is opened before the release.

## 11. References

- RISC-V Instruction Set Manual, Volume II: Privileged Architecture, machine timer registers (`mtime` and `mtimecmp`).
- RISC-V Advanced Core Local Interruptor (ACLINT) specification, MTIMER and MSWI devices.
- `ip/reg_bank/spec/SPEC.md` (bus interface and access timing).
- `docs/CONVENTIONS.md`, sections 3 to 6, 10 and 11.
