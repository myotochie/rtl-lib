# irq_ctrl

PLIC-like interrupt controller: 1 to 31 sources with level or edge gateways and programmable priorities, 1 to 8 targets with enable masks, thresholds, interrupt lines and claim/complete registers, behind an AXI4-Lite slave. Built on `reg_bank` 0.6.0, used unchanged. Version 0.7.0 (not released yet).

- Specification: [`spec/SPEC.md`](spec/SPEC.md)
- RTL: `rtl/irq_ctrl_pkg.vhd`, `rtl/irq_ctrl.vhd` (VHDL-2008), plus `ip/reg_bank/rtl/` (dependency)
- Testbench: `tb/irq_ctrl_tb.vhd`
- Results: `results/`

## Register map

| Offset | Register | Access |
|---|---|---|
| `0x00` | `PENDING`: bit `i` = source `i` pending | R |
| `0x04` | `ACTIVE`: bit `i` = source `i` claimed, not completed | R |
| `0x08` to `0x24` | `PRIORITY_0..7`: one byte per source ID, low `PRIO_WIDTH` bits | RW |
| `0x28 + 12t` | `ENABLE_t`: bit `i` = source `i` enabled for target `t` | RW |
| `0x2C + 12t` | `THRESHOLD_t` | RW |
| `0x30 + 12t` | `CLAIM_t`: read = claim (highest-priority eligible ID, 0 if none), write ID = complete | RW |

The offsets do not depend on `NUM_SRC`. Unimplemented bits read 0 (WARL).

## Usage

```vhdl
u_plic : entity work.irq_ctrl
  generic map (NUM_SRC => 8, NUM_TGT => 2, PRIO_WIDTH => 3,
               SRC_MODE => "LLLLEEEE",      -- source 1 leftmost: L level, E rising edge
               ADDR_WIDTH => 8)
  port map (clk_i => clk, rst_n_i => rst_n,
            s_axi_awvalid_i => awvalid, s_axi_awready_o => awready, s_axi_awaddr_i => awaddr,
            s_axi_awprot_i => awprot,
            s_axi_wvalid_i => wvalid, s_axi_wready_o => wready, s_axi_wdata_i => wdata,
            s_axi_wstrb_i => wstrb,
            s_axi_bvalid_o => bvalid, s_axi_bready_i => bready, s_axi_bresp_o => bresp,
            s_axi_arvalid_i => arvalid, s_axi_arready_o => arready, s_axi_araddr_i => araddr,
            s_axi_arprot_i => arprot,
            s_axi_rvalid_o => rvalid, s_axi_rready_i => rready, s_axi_rdata_o => rdata,
            s_axi_rresp_o => rresp,
            irq_src_i => irq_src,                -- bit i-1 is source i, synchronous to clk_i
            irq_o => meip);                      -- one line per target (hart context)
```

Compile `ip/reg_bank/rtl/reg_bank_pkg.vhd` and `ip/reg_bank/rtl/reg_bank.vhd` first, into the same library.

Interrupt handler of target `t`: `id = CLAIM_t` (read), service the device, `CLAIM_t = id` (write). A source with priority 0 or at or below the threshold does not interrupt; equal priorities go to the lower ID. A level source still high after its completion is pending again; an edge during service is remembered once.

## Reproduce the results

From the repository root:

```
python scripts/run_sim.py irq_ctrl
python scripts/mutation_check.py irq_ctrl
```

Synthesis and netlist simulation (Vivado 2023.1, cmd after `settings64.bat`):

```
python scripts/vivado_irq_ctrl.py synth     # results/synth_summary.txt
python scripts/vivado_irq_ctrl.py netlist   # results/netlist_summary.txt
```

## Status

Simulation: 10 configurations and 10 illegal values (`results/sim_summary.txt`). Mutation check: 25 of 25 caught (`results/mutation_summary.txt`). Post-synthesis netlist: the testbench passes on 5 configurations (`results/netlist_summary.txt`). Synthesis on `xc7z010clg400-1` (`results/synth_summary.txt`): `TIMING=MET` at 7.5 ns for 8 sources and 2 targets (341 LUT, 172 FF) and at 12.0 ns for 31 sources and 4 targets (4453 LUT, 522 FF); the largest configuration is not measured (SPEC section 10). Formal: not yet (SPEC section 10, issue #11).
