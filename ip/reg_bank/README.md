# reg_bank

AXI4-Lite slave register bank: 1 to 64 registers of 32 bits, each read-write (`W`), read-only (`R`) or write-1-to-clear (`C`), with per-register read and write strobes so that the host IP can add its own side effects. Version 0.6.0.

- Specification: [`spec/SPEC.md`](spec/SPEC.md)
- RTL: `rtl/reg_bank_pkg.vhd`, `rtl/reg_bank.vhd` (VHDL-2008)
- Testbench: `tb/reg_bank_tb.vhd`
- Results: `results/`

## Usage

```vhdl
u_regs : entity work.reg_bank
  generic map (ADDR_WIDTH => 8, NUM_REGS => 4,
               REG_ACCESS => "WWRC",                                -- register 0 leftmost
               REG_RESET  => "00000000_00000000_00000000_0000000F")  -- register 0 rightmost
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
            reg_o => regs, reg_i => status,       -- register k in bits 32k+31 downto 32k
            wr_o => wr, wr_data_o => wr_data, wr_strb_o => wr_strb, rd_o => rd);
```

- `W`: software writes (byte strobes), the hardware reads `reg_o`.
- `R`: the hardware drives `reg_i`, software reads it; writes are ignored (OKAY).
- `C`: the hardware sets bits with `reg_i`, software clears them by writing 1; a set wins over a clear at the same edge.
- `wr_o(k)` and `rd_o(k)` pulse for one cycle after each access to register k, for command registers, read-to-clear or claim registers in the host IP.
- Unmapped addresses answer SLVERR. One outstanding transaction per direction: a write every 3 cycles, a read every 2 cycles (latency 1 cycle).

## Reproduce the results

From the repository root:

```
python scripts/run_sim.py reg_bank
python scripts/mutation_check.py reg_bank
```

Synthesis and netlist simulation (Vivado 2023.1, cmd after `settings64.bat`):

```
python scripts/vivado_reg_bank.py synth     # results/synth_summary.txt
python scripts/vivado_reg_bank.py netlist   # results/netlist_summary.txt
```

| `NUM_REGS` | `REG_ACCESS` | LUT | FF | Timing |
|---|---|---|---|---|
| 4 | `WRCW` | 166 | 218 | MET at 4.0 ns (276.2 MHz) |
| 16 | `WWWWRRRRCCCCWRCW` | 503 | 510 | MET at 4.0 ns (278.9 MHz) |
| 64 | `WRCW` x 16 | 1827 | 1845 | MET at 4.0 ns (262.8 MHz) |

`xc7z010clg400-1`, out of context, `ADDR_WIDTH` 8, see `results/synth_summary.txt`.

## Status

Simulation: 10 configurations and 9 illegal values. Mutation check: 25 of 25 caught. Post-synthesis netlist: the testbench passes on 5 configurations. Formal: not yet (SPEC section 10, issue #10).
