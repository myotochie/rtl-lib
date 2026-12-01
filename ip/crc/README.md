# crc

Parameterizable CRC engine (Rocksoft model): any width from 3 to 64 bits, any polynomial, 1 to 64 data bits per clock cycle, no stall. Version 0.5.0.

- Specification: [`spec/SPEC.md`](spec/SPEC.md)
- RTL: `rtl/crc_pkg.vhd`, `rtl/crc.vhd` (VHDL-2008)
- Testbench: `tb/crc_tb.vhd`, reference model `model/crc_model.py`
- Results: `results/`

## Usage

```vhdl
u_crc32 : entity work.crc
  generic map (CRC_WIDTH => 32, DATA_WIDTH => 8,
               POLY => "04C11DB7", INIT => "FFFFFFFF", XOROUT => "FFFFFFFF",
               REFIN => true, REFOUT => true)          -- CRC-32/ISO-HDLC (Ethernet, zip)
  port map (clk_i => clk, rst_n_i => rst_n,
            clear_i => clear, valid_i => valid, start_i => start,
            data_i => data, crc_o => crc);
```

Send the first word with `start_i = 1` (or pulse `clear_i` before the message), then one word per cycle with `valid_i = 1`. `crc_o` is the CRC of the words accepted so far, one cycle after each word.

Generics of common algorithms:

| Algorithm | `CRC_WIDTH` | `POLY` | `INIT` | `XOROUT` | `REFIN` | `REFOUT` |
|---|---|---|---|---|---|---|
| CRC-32/ISO-HDLC | 32 | 04C11DB7 | FFFFFFFF | FFFFFFFF | true | true |
| CRC-32/ISCSI | 32 | 1EDC6F41 | FFFFFFFF | FFFFFFFF | true | true |
| CRC-16/IBM-3740 | 16 | 1021 | FFFF | 0000 | false | false |
| CRC-16/MODBUS | 16 | 8005 | FFFF | 0000 | true | true |
| CRC-8/SMBUS | 8 | 07 | 00 | 00 | false | false |

## Reproduce the results

From the repository root:

```
python ip/crc/model/crc_model.py
python scripts/run_sim.py crc
python scripts/mutation_check.py crc
```

Synthesis and netlist check (Vivado 2023.1, cmd after `settings64.bat`):

```
python scripts/vivado_crc.py synth     # results/synth_summary.txt
python scripts/vivado_crc.py netlist   # results/netlist_summary.txt
```

| Algorithm | `DATA_WIDTH` | LUT | FF | Timing |
|---|---|---|---|---|
| CRC-32/ISO-HDLC | 8 | 67 | 32 | MET at 4.0 ns (295.8 MHz) |
| CRC-16/IBM-3740 | 16 | 31 | 16 | MET at 4.0 ns (285.6 MHz) |
| CRC-32/ISO-HDLC | 32 | 146 | 32 | MET at 6.0 ns (169.5 MHz) |
| CRC-64/XZ | 64 | 405 | 64 | MET at 5.5 ns (186.9 MHz) |

`xc7z010clg400-1`, out of context, see `results/synth_summary.txt`.

## Status

Simulation: 39 configurations and 10 illegal values. Mutation check: 18 of 18 caught. Post-synthesis netlist: 8 parameter sets match the model. Formal: not yet (see SPEC section 10).