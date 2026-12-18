# rtl-lib

![ci](https://github.com/myotochie/rtl-lib/actions/workflows/ci.yml/badge.svg)

A library of verified, parameterizable, versioned RTL IP blocks written in VHDL-2008.

Every IP follows the same lifecycle: **spec → architecture → RTL → verification → measured PPA → limits**.
Nothing is merged without a written spec, a passing testbench and a results folder.

## Status

| IP | Spec | RTL | Verification | Results | Version |
|---|---|---|---|---|---|
| `sync_fifo` | v0.1 | VHDL | simulated, 3 configurations | `sim_summary.txt`, `synth_summary.txt` | 0.2.0 |
| `async_fifo` | v0.3 | VHDL | simulated, 24 clock/phase configurations, 10 mutants | `sim_summary.txt`, `mutation_summary.txt`, `synth_summary.txt` | 0.3.0 |
| `uart` | v0.4 | VHDL | simulated, 10 configurations with fault injection, 19 mutants | `sim_summary.txt`, `mutation_summary.txt`, `model_summary.txt`, `synth_summary.txt` | 0.4.0 |
| `crc` | v0.5 | VHDL | simulated, 39 configurations (16 catalogue algorithms), 18 mutants, post-synthesis netlist check | `sim_summary.txt`, `mutation_summary.txt`, `model_summary.txt`, `netlist_summary.txt`, `synth_summary.txt` | 0.5.0 |
| `reg_bank` | v0.6 | VHDL | simulated, 10 configurations, 25 mutants, testbench on the post-synthesis netlist | `sim_summary.txt`, `mutation_summary.txt`, `netlist_summary.txt`, `synth_summary.txt` | 0.6.0 |
| `irq_ctrl` | v0.7 | VHDL, on `reg_bank` | simulated, 10 configurations, 25 mutants, testbench on the post-synthesis netlist | `sim_summary.txt`, `mutation_summary.txt`, `netlist_summary.txt`, `synth_summary.txt` | 0.7.0 |
| `timer_pwm` | v0.8 | VHDL, on `reg_bank` | simulated, 8 configurations, 26 mutants, testbench on the post-synthesis netlist | `sim_summary.txt`, `mutation_summary.txt`, `netlist_summary.txt`, `synth_summary.txt` | 0.8.0, not released yet |

Current release: `v0.7.0` (adds `irq_ctrl`: PLIC-like interrupt controller on top of `reg_bank`, 1 to 31 level or edge sources and 1 to 8 targets, with specification, testbench, mutation check, netlist simulation and synthesis results; first IP of the library built on another one).
In progress: `timer_pwm` (CLINT-like timer and PWM on top of `reg_bank`, verified and synthesized, release pending). Next: `dma_lite`; formal proofs of the FIFOs, `uart`, `crc`, `reg_bank` and `irq_ctrl`.

## Repository layout

```
rtl-lib/
├── ip/<ip_name>/
│   ├── spec/      # written before any RTL
│   ├── rtl/       # synthesizable VHDL-2008 code
│   ├── tb/        # testbenches
│   ├── formal/    # assertions and formal proofs
│   ├── model/     # reference models used to validate design choices (some IPs)
│   └── results/   # simulation, mutation, fmax and area, with the command that produced them
├── templates/ip_template/   # copy this folder to start a new IP
├── docs/CONVENTIONS.md      # naming, reset, handshake, style, definition of done
├── scripts/                 # check_structure.py, lint.py, ip_deps.py, run_sim.py, mutation_check.py, synth_vivado_*.tcl
└── .github/workflows/ci.yml
```

## Quick start (Windows, Linux, macOS)

Requirements: Python 3 and [GHDL](https://github.com/ghdl/ghdl/releases) in the `PATH`.

```
python scripts/check_structure.py       # folder layout check
python scripts/run_sim.py sync_fifo     # compile and simulate (3 configurations)
python scripts/run_sim.py async_fifo    # 24 clock/phase configurations, about 100 s
python scripts/mutation_check.py async_fifo   # 10 injected bugs, all must be caught
python scripts/run_sim.py uart          # 10 configurations and 8 illegal parameter tests
python scripts/mutation_check.py uart   # 19 injected bugs, all must be caught
python scripts/run_sim.py crc           # 39 configurations and 10 illegal parameter tests
python scripts/mutation_check.py crc    # 18 injected bugs, all must be caught
python scripts/run_sim.py reg_bank      # 10 configurations and 9 illegal parameter tests
python scripts/mutation_check.py reg_bank   # 25 injected bugs, all must be caught
python scripts/run_sim.py irq_ctrl      # 10 configurations and 10 illegal parameter tests
python scripts/mutation_check.py irq_ctrl   # 25 injected bugs, all must be caught
python scripts/run_sim.py timer_pwm     # 8 configurations and 8 illegal parameter tests
python scripts/mutation_check.py timer_pwm  # 26 injected bugs, all must be caught
python scripts/lint.py                  # GHDL analysis and elaboration of every IP
```

On Linux or macOS (or WSL2), `make check`, `make sim` and `make mutation` do the same for all IPs.

Synthesis results come from Vivado 2023.1 (out of context, `xc7z010clg400-1`):

```
vivado -mode batch -nolog -nojournal -source scripts/synth_vivado_async.tcl -tclargs 32 1024 2
vivado -mode batch -nolog -nojournal -source scripts/synth_vivado_uart.tcl -tclargs uart 100000000 115200 8 0 1
python scripts/vivado_crc.py synth
python scripts/vivado_reg_bank.py synth
python scripts/vivado_irq_ctrl.py synth
```

## Starting a new IP

```bash
cp -r templates/ip_template ip/<ip_name>
# then fill in ip/<ip_name>/spec/SPEC.md before writing any RTL
make check
```

## Conventions

See [docs/CONVENTIONS.md](docs/CONVENTIONS.md).

## License

Apache License 2.0. See [LICENSE](LICENSE).

## Contributing

Pull requests and issues are used even on solo work, so the history reads like a team's.
A pull request must keep `make check` green.