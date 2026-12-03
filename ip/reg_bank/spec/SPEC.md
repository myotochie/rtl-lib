# reg_bank: specification

**Status:** frozen for 0.6.0
**Version:** 0.6.0
**Language:** VHDL-2008

## 1. Summary

`reg_bank` is an AXI4-Lite slave that holds `NUM_REGS` 32-bit registers and exposes them to the hardware of the IP that instantiates it. Each register has an access type set by a generic string: read-write (control), read-only (status driven by the hardware), or write-1-to-clear (event flags set by the hardware). One-cycle read and write strobes per register let the host IP add side effects (command registers, read-to-claim, FIFO pop) without changing `reg_bank`. It is the memory-mapped front end of the later IPs (`gpio`, `irq_ctrl`, `timer_pwm`, `dma_lite`): they instantiate it and implement only their own behavior.

## 2. Parameters

| Name | Type | Default | Legal range | Meaning |
|---|---|---|---|---|
| `ADDR_WIDTH` | integer | 8 | 3 to 32, and `4 * NUM_REGS <= 2**ADDR_WIDTH` | Width of `s_axi_awaddr_i` and `s_axi_araddr_i` (byte address) |
| `NUM_REGS` | integer | 4 | 1 to 64 | Number of 32-bit registers, at byte offsets `4 * k` |
| `REG_ACCESS` | string | `"WWWW"` | exactly `NUM_REGS` characters, each `W`, `R` or `C` | Access type of each register, character 1 (leftmost) is register 0 |
| `REG_RESET` | string | `""` | empty, or `8 * NUM_REGS` hexadecimal digits, `_` allowed as separator | Reset value of the registers; register 0 is the rightmost 8 digits. Empty means all zero |

Access types:

| Character | Name | Software read | Software write | Hardware |
|---|---|---|---|---|
| `W` | read-write | stored value | stored, byte lanes per `s_axi_wstrb_i` | reads the value on `reg_o` |
| `R` | read-only | `reg_i` of this register | ignored (response OKAY) | drives the value on `reg_i` |
| `C` | write-1-to-clear | stored value | each written 1 clears the bit, per byte lane | sets bits with `reg_i` (a 1 sets the bit), reads them on `reg_o` |

`REG_ACCESS` is written left to right in register order because that is how a register map is read (`"WWRC"`: registers 0 and 1 read-write, 2 read-only, 3 write-1-to-clear). `REG_RESET` is written like a vector, highest register first, so that it matches `reg_o`. The reset value of an `R` register is ignored. Hexadecimal digits are upper or lower case. An illegal value stops the elaboration with a message starting with `reg_bank: ` (section 6).

## 3. Ports

| Name | Direction | Width | Clock domain | Description |
|---|---|---|---|---|
| `clk_i` | in | 1 | | Clock |
| `rst_n_i` | in | 1 | `clk_i` | Synchronous active-low reset |
| `s_axi_awvalid_i` | in | 1 | `clk_i` | Write address valid |
| `s_axi_awready_o` | out | 1 | `clk_i` | Write address ready |
| `s_axi_awaddr_i` | in | `ADDR_WIDTH` | `clk_i` | Write byte address |
| `s_axi_awprot_i` | in | 3 | `clk_i` | Protection type, ignored |
| `s_axi_wvalid_i` | in | 1 | `clk_i` | Write data valid |
| `s_axi_wready_o` | out | 1 | `clk_i` | Write data ready |
| `s_axi_wdata_i` | in | 32 | `clk_i` | Write data |
| `s_axi_wstrb_i` | in | 4 | `clk_i` | Write byte strobes, bit `b` for `wdata(8b+7 downto 8b)` |
| `s_axi_bvalid_o` | out | 1 | `clk_i` | Write response valid |
| `s_axi_bready_i` | in | 1 | `clk_i` | Write response ready |
| `s_axi_bresp_o` | out | 2 | `clk_i` | Write response: `00` OKAY, `10` SLVERR |
| `s_axi_arvalid_i` | in | 1 | `clk_i` | Read address valid |
| `s_axi_arready_o` | out | 1 | `clk_i` | Read address ready |
| `s_axi_araddr_i` | in | `ADDR_WIDTH` | `clk_i` | Read byte address |
| `s_axi_arprot_i` | in | 3 | `clk_i` | Protection type, ignored |
| `s_axi_rvalid_o` | out | 1 | `clk_i` | Read data valid |
| `s_axi_rready_i` | in | 1 | `clk_i` | Read data ready |
| `s_axi_rdata_o` | out | 32 | `clk_i` | Read data |
| `s_axi_rresp_o` | out | 2 | `clk_i` | Read response: `00` OKAY, `10` SLVERR |
| `reg_o` | out | `32 * NUM_REGS` | `clk_i` | Value of every register, register k in bits `32k+31 downto 32k` |
| `reg_i` | in | `32 * NUM_REGS` | `clk_i` | `R` registers: value read by software. `C` registers: set bits. Ignored for `W` registers |
| `wr_o` | out | `NUM_REGS` | `clk_i` | Bit k is 1 for one cycle after a write to register k (any access type) |
| `wr_data_o` | out | 32 | `clk_i` | Data of the last write, valid while a bit of `wr_o` is 1 |
| `wr_strb_o` | out | 4 | `clk_i` | Byte strobes of the last write, valid while a bit of `wr_o` is 1 |
| `rd_o` | out | `NUM_REGS` | `clk_i` | Bit k is 1 for one cycle after a read of register k |

The AXI signal names are those of the AMBA specification with the `s_axi_` prefix and the `_i`/`_o` suffix of `docs/CONVENTIONS.md`, so that they map one to one on Vivado interface inference and on any AXI4-Lite master. Flat vectors are used for `reg_o` and `reg_i` so that the ports need no package type and can be driven from the command line in tests and out-of-context synthesis. For an `R` register, `reg_o` repeats `reg_i`.

## 4. Interfaces and protocol

AXI4-Lite (AMBA AXI and ACE Protocol Specification, AXI4-Lite part), 32-bit data, one outstanding transaction per direction. The write and read channels are independent.

Rules kept by the slave:

- `s_axi_awready_o`, `s_axi_wready_o` and `s_axi_arready_o` are functions of internal registers only. They never depend combinationally on any valid input. A master may wait for ready before asserting valid, and the slave does not deadlock.
- Once `s_axi_bvalid_o` or `s_axi_rvalid_o` is 1, it stays 1, with `bresp`, `rresp` and `rdata` stable, until the matching ready is 1 at a clock edge.
- A write response is given only after both the address and the data of that write have been accepted, in either order or in the same cycle.

Write channel:

- `s_axi_awready_o = 1` when no write address is held and no write response is pending. `s_axi_wready_o = 1` when no write data is held and no write response is pending.
- The address (decoded to a register index at capture) and the data are captured in holding registers, in either order or in the same cycle. At the first edge where both are held, the write is performed and `s_axi_bvalid_o` rises after that edge: one cycle after the last of the address and data handshakes.
- `s_axi_bvalid_o` falls after the edge where `s_axi_bready_i = 1`. The next address and data can be accepted from the cycle after.

Read channel:

- `s_axi_arready_o = 1` when no read response is pending.
- At the edge where the read address is accepted, the read data is captured, and `s_axi_rvalid_o` rises after that edge (latency 1 cycle).
- `s_axi_rvalid_o` falls after the edge where `s_axi_rready_i = 1`.

Throughput: one write every 3 cycles and one read every 2 cycles at most, reads and writes in parallel. A register bank is configured, not streamed, so the simpler and faster logic is kept (section 7).

Address decoding: the 2 low bits of the address are ignored (AXI4-Lite accesses are aligned to the data width). Register k is at byte offsets `4k` to `4k+3`. An address at or above `4 * NUM_REGS` is unmapped: a read returns `rdata = 0` and SLVERR, a write changes nothing, raises no strobe and returns SLVERR. `awprot` and `arprot` are ignored.

Host-side interface:

- `wr_o(k)`, `wr_data_o` and `wr_strb_o` are registered: they are valid in the cycle after the edge where the write to register k is performed, that is the cycle where `s_axi_bvalid_o` rises. They are set for every mapped write, including a write to an `R` register and a write with `s_axi_wstrb_i = 0000`. This is how a host IP builds command registers.
- `rd_o(k)` is registered: it is 1 in the cycle after the edge where the read address of register k is accepted, that is the cycle where `s_axi_rvalid_o` rises. The value returned is the value before that edge. A host IP that clears a value on read (claim, FIFO pop) does it at the edge that ends this cycle, so the next read sees the new value.
- `reg_o` is the register value after the last edge.

## 5. Behavior

Model: an array `regs` of `NUM_REGS` 32-bit values, stored for `W` and `C` registers.

At each rising edge of `clk_i`:

- Reset (`rst_n_i = 0`): `regs(k) := REG_RESET value of k` for `W` and `C` registers. The AXI state is emptied: no address or data held, `bvalid = 0`, `rvalid = 0`. `wr_o = 0`, `rd_o = 0`.
- Otherwise, a write is performed at this edge if a write address and write data were both held before it (accepted at earlier edges); it uses the held address, data and strobes.
- For each `C` register: `regs(k) := (regs(k) and not clear) or reg_i(k)`, where `clear` has the written 1 bits of the byte lanes enabled by `wstrb` if a write to register k is performed at this edge, and is 0 otherwise. A bit set by hardware and cleared by software at the same edge stays 1: no event is lost.
- For a `W` register written at this edge: each byte lane with `wstrb(b) = 1` takes `wdata(8b+7 downto 8b)`.
- Read data captured at this edge: `regs(k)` for `W` and `C`, `reg_i(k)` for `R`, as they were before the edge.

When a read and a write to the same register happen at the same edge, the read returns the value before the write.

## 6. Corner cases

| Case | Expected behavior |
|---|---|
| `NUM_REGS` outside 1 to 64 | `reg_bank: NUM_REGS must be 1 to 64`, elaboration failure |
| `ADDR_WIDTH` outside 3 to 32 | `reg_bank: ADDR_WIDTH must be 3 to 32` |
| `4 * NUM_REGS > 2**ADDR_WIDTH` | `reg_bank: ADDR_WIDTH too small for NUM_REGS` |
| `REG_ACCESS` length not `NUM_REGS` | `reg_bank: REG_ACCESS must have NUM_REGS characters` |
| `REG_ACCESS` character other than `W`, `R`, `C` | `reg_bank: REG_ACCESS characters must be W, R or C` |
| `REG_RESET` not empty and not `8 * NUM_REGS` hexadecimal digits (separators `_` not counted) | `reg_bank: REG_RESET must be empty or 8 * NUM_REGS hexadecimal digits` |
| Address and data in the same cycle | Both accepted and held, write performed at the next edge, `bvalid` after it |
| Data before address, or address before data | The first one is held, its ready falls; the write is performed at the edge after the second is accepted |
| `bready = 0` for many cycles | `bvalid` and `bresp` held; no new address or data accepted |
| `rready = 0` for many cycles | `rvalid`, `rdata` and `rresp` held; no new read address accepted |
| Unmapped address | Read: `rdata = 0`, SLVERR, no `rd_o`. Write: no change, no `wr_o`, SLVERR |
| Write to an `R` register | Value unchanged, OKAY, `wr_o` set |
| `wstrb = 0000` | No byte changed, OKAY, `wr_o` set |
| `C` bit set by `reg_i` and cleared by software at the same edge | Bit stays 1 |
| Read and write of the same register at the same edge | Read returns the old value |
| Reset during a pending response | Response dropped, `bvalid = 0` and `rvalid = 0` after the edge. The master must be reset too |

## 7. Architecture

One registered write path and one registered read path:

- Write: two holding registers with their full flags, a `bvalid` flag and a `bresp` register. The address is decoded when it is captured and held as a one-hot register index (all zero when unmapped); the data and strobes are held as received. The write is performed at the edge where both full flags are true, from these registers only: the enable of a register bit is `aw_full and w_full and hit(k)` and its data comes from a register, about one LUT.
- Read: a decoder on the read address, a `NUM_REGS`-to-1 multiplexer of 32-bit values into the `rdata` register, an `rvalid` flag and an `rresp` register.
- Strobes: `wr_o`, `rd_o`, `wr_data_o` and `wr_strb_o` are registers set from the same decoders.

Alternatives discarded:

- Write performed at the edge of the last handshake, from the bus or the holding registers (write latency 1 cycle, one write every 2 cycles). This was the first implementation: the multiplexer between bus and holding registers, the address decode and the fanout of the write enable to every register bit were in one cycle, and `NUM_REGS = 16` did not meet timing at 4.0 ns nor at 4.5 ns (Vivado 2023.1, `xc7z010clg400-1`). One more cycle of write latency is free for a register bank.
- Ready high while a response is pending (`awready = not bvalid or bready`) for one transfer per cycle. It puts `bready` and `rready` combinationally on the ready outputs, adds a timing path through the interconnect, and a register bank does not need streaming throughput.
- Skid buffers on every channel. Same reason; they double the flip-flops of the AXI state for no use in a register bank.
- Per-register access types as a generic of an array or record type. Generics of composite types cannot be set from the GHDL or Vivado command line, so tests and out-of-context synthesis would need a wrapper per configuration; strings are set directly and their parsing in Vivado is already checked for `crc` (post-synthesis netlist).
- A read-to-clear access type inside `reg_bank`. Its exact rule (clear on read, on read response, which bits) differs between IPs; `rd_o` lets the host implement the rule it needs.
- `DECERR` for unmapped addresses. DECERR is for an interconnect with no slave at that address; the slave answers SLVERR.

## 8. Target metrics

Out-of-context synthesis and implementation, part `xc7z010clg400-1`, Vivado 2023.1, one clock, I/O delays 0 ns. `python scripts/vivado_reg_bank.py synth` runs `scripts/synth_vivado_reg_bank.tcl` for each reported case and writes `results/synth_summary.txt`. Results are reported as `TIMING=MET` at a chosen period.

| Metric | Target | Measured | Script |
|---|---|---|---|
| fmax | `TIMING=MET` at 4.0 ns for `NUM_REGS` up to 16 | MET at 4.0 ns for `NUM_REGS` 4, 16 and 64 (`results/synth_summary.txt`) | `scripts/vivado_reg_bank.py synth` |
| Area | flip-flops about `32 * (number of W and C registers)` plus the AXI state | see `results/synth_summary.txt` | `scripts/vivado_reg_bank.py synth` |
| Read latency | 1 cycle from read address accepted to `rvalid` | testbench | `scripts/run_sim.py reg_bank` |
| Write latency | 1 cycle from the edge where both address and data are held to `bvalid` (2 cycles from the last handshake) | testbench | `scripts/run_sim.py reg_bank` |
| Throughput | one write every 3 cycles, one read every 2 cycles | testbench | `scripts/run_sim.py reg_bank` |

## 9. Verification plan

Self-checking testbench `tb/reg_bank_tb.vhd`: an AXI4-Lite master with random valid delays and random ready back-pressure, a reference model of the register array (section 5), a random hardware driver on `reg_i`, and a cycle monitor on the host-side outputs.

| Feature | Check (assertion, scoreboard, proof) | Coverage item |
|---|---|---|
| Write ordering | Address first, data first and both in the same cycle, all compared with the model | each of the 3 orders |
| Read data | Every `rdata` and `rresp` compared with the model value captured at the address edge | reads of each access type |
| Byte strobes | Random `wstrb` on `W` and `C` writes, including `0000` and `1111` | partial strobes, `0000` |
| `C` registers | Random `reg_i` sets, software clears, set and clear on the same bit at the same edge | set-and-clear collision |
| `R` registers | Random `reg_i`, writes ignored | write to `R` |
| Unmapped addresses | SLVERR on read and write, `rdata = 0`, no strobe, no change | unmapped read, unmapped write |
| Back-pressure | `bready` and `rready` held low for random lengths; `bvalid`, `bresp`, `rvalid`, `rdata`, `rresp` stable (assertions) | long B stall, long R stall |
| Ready rules | Assertion: no address or data accepted while a response is pending; `bvalid` only after address and data | |
| Read-write collision | Read and write of the same register at the same edge, read returns the old value | collision |
| Host strobes | `wr_o`, `wr_data_o`, `wr_strb_o` and `rd_o` checked every cycle against the model: right register, one cycle, right data | each register written and read at least once |
| `reg_o` | Compared with the model after every edge | |
| Reset | Reset in the middle of pending transactions, then reset values checked | reset with pending response |
| Generics | Configurations: `NUM_REGS` 1, 4, 16, 64; `ADDR_WIDTH` minimum and 32; access patterns all `W`, all `R`, all `C`, mixed; `REG_RESET` empty, with separators, lower case | |
| Illegal generics | Each line of section 6 that is an elaboration failure, with its message | |
| Testbench quality | Mutation check (`scripts/mutation_check.py reg_bank`), every mutant caught | |
| Synthesized netlist | `scripts/vivado_reg_bank.py netlist`: the testbench of this section, unchanged, on the post-synthesis netlist of 5 configurations in xsim | `NUM_REGS` 2 to 64, every access type, `REG_RESET` forms |
| Formal | Documented exception, see section 10 | |

The coverage items are counted, and the test fails if one is never reached.

## 10. Limits

- One outstanding transaction per direction, one write every 3 cycles and one read every 2 cycles. Enough for configuration and status traffic, not for data streaming.
- 32-bit data only. AXI4-Lite also allows 64-bit data; not needed by the planned IPs.
- `awprot` and `arprot` are ignored: no secure or privileged registers.
- Access types are `W`, `R` and `C` only. Read-to-clear, write-1-to-set, write-only pulse and per-bit access types are built by the host IP with `rd_o`, `wr_o` and `wr_data_o`.
- Formal proof of the AXI4-Lite rules (with a standard AXI4-Lite property set) is not done yet; tracked in GitHub issue #10.

## 11. References

- Arm, "AMBA AXI and ACE Protocol Specification", IHI 0022, AXI4-Lite interface section.
- `docs/CONVENTIONS.md`, sections 3 to 6 and 10.
