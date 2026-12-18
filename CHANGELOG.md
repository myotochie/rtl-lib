# Changelog

All notable changes to this repository are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/) and the project uses SemVer.

## [0.8.0] - 2026-12-18

### Added
- `timer_pwm`: CLINT-like timer (64-bit `mtime` with prescaler, one `mtimecmp` and one
  software interrupt per hart, 1 to 8 harts) and 1 to 8 PWM channels of 2 to 32 bits on a
  shared counter, with double-buffered period and duty cycles and `PWM_HOLD` for grouped
  updates; compact register map behind `reg_bank` 0.6.0 used unchanged.
- Self-checking testbench: parallel random AXI4-Lite masters, cycle model including the
  `reg_bank` access timing, a directed phase (RISC-V HI, LO, HI read of `mtime` across a carry
  and the 64-bit wrap, RISC-V `mtimecmp` update with a spurious-interrupt monitor, PWM
  waveforms measured without the model), counted coverage items; 8 simulated configurations,
  8 illegal parameter tests, 26 mutants.
- `scripts/vivado_timer_pwm.py`: `synth` (`TIMING=MET` at 6.0 ns for 1 hart, 4 channels, 16 bits
  and for 8 harts, 8 channels, 32 bits) and `netlist` (the testbench on the post-synthesis
  netlist of 5 configurations, in xsim).

## [0.7.0] - 2026-12-14

### Added
- `irq_ctrl`: PLIC-like interrupt controller, 1 to 31 sources (level or edge gateways,
  priorities of 1 to 8 bits), 1 to 8 targets (enable masks, thresholds, interrupt lines,
  claim/complete), compact register map behind `reg_bank` 0.6.0 used unchanged.
- Self-checking testbench: parallel random AXI4-Lite masters acting as an interrupt driver,
  random level and edge sources, cycle model including the `reg_bank` access timing, counted
  coverage items; 10 simulated configurations, 10 illegal parameter tests, 25 mutants.
- `scripts/vivado_irq_ctrl.py`: `synth` (`TIMING=MET` at 7.5 ns for 8 sources and 2 targets, at
  12.0 ns for 31 sources and 4 targets) and `netlist` (the testbench on the post-synthesis
  netlist of 5 configurations, in xsim).
- Dependencies between IPs: `scripts/ip_deps.py` (`DEPS`, `rtl_files()`), used by
  `run_sim.py`, `mutation_check.py`, the new `scripts/lint.py` and the Vivado driver;
  `docs/CONVENTIONS.md` section 11; `check_structure.py` checks the declared dependencies,
  their versions, the absence of cycles and the design units used by each RTL file.

### Changed
- `make lint` runs `scripts/lint.py` (one GHDL work library per IP, dependencies included).

## [0.6.0] - 2026-12-03

### Added
- `reg_bank`: AXI4-Lite slave register bank, 1 to 64 registers of 32 bits,
  access type per register (`W` read-write, `R` read-only, `C` write-1-to-clear) and reset
  values from string generics, per-register read and write strobes for the host IP.
- Self-checking testbench: random AXI4-Lite masters with back-pressure, cycle model, 16 coverage
  items; 10 simulated configurations, 9 illegal parameter tests, 25 mutants.
- `scripts/vivado_reg_bank.py`: `synth` (all cases `TIMING=MET` at 4.0 ns) and `netlist` (the
  testbench on the post-synthesis netlist of 5 configurations, in xsim).

## [0.5.0] - 2026-12-01

### Added
- `crc`: Rocksoft-model CRC engine, `CRC_WIDTH` 3 to 64, `DATA_WIDTH` 1 to 64, polynomial,
  init and xorout as hexadecimal string generics, one word per cycle, no stall.
- Self-checking testbench against catalogue check values (16 algorithms) and a polynomial
  long-division reference; 39 simulated configurations, 10 illegal parameter tests.
- 18 mutants (`scripts/mutation_check.py crc`), reference model `ip/crc/model/crc_model.py`.
- `scripts/vivado_crc.py`: `synth` runs `scripts/synth_vivado_crc.tcl` and writes the synthesis
  summary (all cases `TIMING=MET`); `netlist` checks the synthesized netlist of 8 parameter
  sets (register power-up values and an xsim run against the model).

### Changed
- `.gitignore` covers every Vivado journal, log and strategy file.

## [0.4.0] - 2026-11-14

### Added
- `uart`: UART transmitter, receiver and top level (`uart_tx`, `uart_rx`, `uart`), VHDL,
  valid/ready streams, 5 to 8 data bits, parity none/even/odd, 1 or 2 stop bits.
- Receiver with two-flop synchronizer and majority vote of three samples; parity, framing
  and overrun flags.
- Self-checking testbench with loopback, line-timing monitor, fault injection (baud
  mismatch, parity and framing errors, break, glitches, false start, overrun, reset).
- 19 mutants (`scripts/mutation_check.py uart`), 10 simulated configurations, 8 negative
  parameter tests.
- Clock-level model of the receiver (`ip/uart/model/uart_rx_model.py`).
- Vivado script `scripts/synth_vivado_uart.tcl` and measured results.

### Changed
- `scripts/run_sim.py` and `scripts/mutation_check.py`: compile order puts the top entity last.
- `Makefile`: `lint` lets GHDL find the compile order, `sim` and `mutation` loop over the IPs.

## [0.3.0] - 2026-11-02

### Added
- `async_fifo`: dual-clock FIFO with Gray-coded pointers and `SYNC_STAGES` synchronizers (spec, VHDL RTL, two-clock testbench).
- `scripts/mutation_check.py` and `make mutation`: 10 injected bugs, all caught.
- `scripts/synth_vivado_async.tcl`: two-clock synthesis with a configurable clock period, crossing constraints, setup and hold check (TIMING=MET), ASYNC_REG check and CDC report.
- `docs/CONVENTIONS.md` section 10: definition of done.
- Mutation check step in the CI workflow.

### Changed
- The library is VHDL only: SystemVerilog references removed from the docs, Makefile and CI.
- `scripts/run_sim.py` takes any generics and checks that illegal parameters are rejected; `sync_fifo` results regenerated.

## [0.2.0] - 2026-10-25

### Added
- `sync_fifo` VHDL-2008 RTL (`sync_fifo.vhd`, `sync_fifo_pkg.vhd`).
- Self-checking testbench with reference queue, protocol assertions and coverage checks.
- `scripts/run_sim.py`: compiles and simulates an IP with GHDL on any OS.
- `make sim`, a simulation step in the CI workflow, and `scripts/synth_vivado.tcl` with the first area and fmax results for `sync_fifo`.

### Changed
- Lint now uses full GHDL analysis (`ghdl -a`) instead of a syntax-only check.
- README quick start no longer requires WSL2.

## [0.1.0] - 2026-10-20

### Added
- Repository skeleton: `ip/`, `templates/ip_template/`, `docs/`, `scripts/`.
- Conventions: lifecycle, naming, reset, valid/ready handshake, style, results, versioning.
- IP template with a specification model.
- `scripts/check_structure.py` and `make check` (structure check and lint).
- GitHub Actions workflow running `make check` on every push and pull request.
- IP folder `ip/sync_fifo/` with its full specification (no RTL yet).