# irq_ctrl: specification

**Status:** frozen for 0.7.0
**Version:** 0.7.0
**Language:** VHDL-2008
**Dependencies:** reg_bank 0.6.0

## 1. Summary

`irq_ctrl` is a platform-level interrupt controller modeled on the RISC-V PLIC: `NUM_SRC` interrupt sources, each with a level or edge gateway and a programmable priority, are routed to `NUM_TGT` targets (hart contexts), each with an enable mask, a priority threshold, an interrupt line and a claim/complete register. A target's line is high when an enabled pending source has a priority above the target's threshold; reading the claim register returns the highest-priority such source and moves it from pending to in service; writing its ID back completes it and lets the gateway forward the next request. The AXI4-Lite slave is `reg_bank` 0.6.0, instantiated unchanged: `irq_ctrl` implements only the gateways, the arbitration and the side effects of register accesses. It is the first IP of the library built on another one (`docs/CONVENTIONS.md` section 11).

Differences with the RISC-V PLIC are listed in section 10: compact register map, 1 to 31 sources, 1 to 8 targets, one-deep edge memory.

## 2. Parameters

| Name | Type | Default | Legal range | Meaning |
|---|---|---|---|---|
| `NUM_SRC` | integer | 8 | 1 to 31 | Number of sources, IDs 1 to `NUM_SRC`. ID 0 means "no interrupt" |
| `NUM_TGT` | integer | 2 | 1 to 8 | Number of targets |
| `PRIO_WIDTH` | integer | 3 | 1 to 8 | Width of a priority and of a threshold |
| `SRC_MODE` | string | `"LLLLLLLL"` | exactly `NUM_SRC` characters, each `L` or `E` | Gateway of each source, `L` level, `E` rising edge. Character 1 (leftmost) is source 1 |
| `ADDR_WIDTH` | integer | 8 | 3 to 32, and `4 * NUM_REGS <= 2**ADDR_WIDTH` | Width of the AXI byte addresses |

`NUM_REGS = 10 + 3 * NUM_TGT` (section 4): `ADDR_WIDTH` is at least 6 for 1 or 2 targets, 7 for 3 to 7 targets, 8 for 8 targets. An illegal value stops the elaboration with a message starting with `irq_ctrl: ` (section 6).

Dependency: `reg_bank` 0.6.0 (`ip/reg_bank/rtl/reg_bank_pkg.vhd`, `ip/reg_bank/rtl/reg_bank.vhd`), instantiated with `NUM_REGS = 10 + 3 * NUM_TGT`, `REG_ACCESS` all `R`, `REG_RESET` empty and the `ADDR_WIDTH` of `irq_ctrl`. Every register value is held in `irq_ctrl` and driven on `reg_i`; `reg_bank` stores nothing.

## 3. Ports

| Name | Direction | Width | Clock domain | Description |
|---|---|---|---|---|
| `clk_i` | in | 1 | | Clock |
| `rst_n_i` | in | 1 | `clk_i` | Synchronous active-low reset |
| `s_axi_*` | | | `clk_i` | AXI4-Lite slave, the 19 ports of `reg_bank` with the same names, widths and rules (`reg_bank` SPEC sections 3 and 4) |
| `irq_src_i` | in | `NUM_SRC` | `clk_i` | Interrupt requests, bit `i - 1` is source `i`. Synchronous to `clk_i` (section 10) |
| `irq_o` | out | `NUM_TGT` | `clk_i` | Interrupt line of each target, bit `t` is target `t`. Registered |

## 4. Interfaces and protocol

AXI4-Lite exactly as `reg_bank` 0.6.0: 32-bit data, one outstanding transaction per direction, read latency 1 cycle, write response 2 cycles after the last of the address and data handshakes, SLVERR on an unmapped address. Writes to a read-only register or field are ignored and answer OKAY.

Register map (byte offsets; fields not listed read 0 and ignore writes):

| Offset | Name | Access | Fields |
|---|---|---|---|
| `0x00` | `PENDING` | read-only | bit `i`: source `i` pending, `i` in 1 to `NUM_SRC` |
| `0x04` | `ACTIVE` | read-only | bit `i`: source `i` claimed and not yet completed (in service) |
| `0x08 + 4j`, `j` = 0 to 7 | `PRIORITY_j` | read-write | byte `b`, bits `8b + PRIO_WIDTH - 1` to `8b`: priority of source `4j + b`, for `4j + b` in 1 to `NUM_SRC`. Byte lanes per `wstrb` |
| `0x28 + 12t` | `ENABLE_t` | read-write | bit `i`: source `i` enabled for target `t`. Byte lanes per `wstrb` |
| `0x2C + 12t` | `THRESHOLD_t` | read-write | bits `PRIO_WIDTH - 1` to 0: threshold of target `t`. Written if `wstrb(0) = 1` |
| `0x30 + 12t` | `CLAIM_t` | read: claim, write: complete | bits 7 to 0: source ID |

The map does not depend on `NUM_SRC`: the 8 priority registers cover IDs 0 to 31, so a driver uses the same offsets for every configuration. `PRIORITY_0` byte 0 (ID 0) reads 0. Register `k` of `reg_bank` is at offset `4k`: `PENDING` is 0, `ACTIVE` 1, `PRIORITY_j` `2 + j`, and target `t` has `ENABLE` at `10 + 3t`, `THRESHOLD` at `11 + 3t`, `CLAIM` at `12 + 3t`.

Timing of a register access, from `reg_bank` (its SPEC section 4):

- A read returns the register value before the edge where the read address is accepted (that value is state after the previous edge, section 5). For `CLAIM_t` the claim takes effect at the edge that ends the next cycle (the cycle where `s_axi_rvalid_o` rises and `rd_o` of `reg_bank` is 1).
- A write takes effect at the edge that ends the cycle where `s_axi_bvalid_o` rises. A read whose address is accepted after the write response handshake sees the new value.
- `irq_o` and the value of `CLAIM_t` are functions of the state after each edge: a source request, a configuration write, a claim or a completion is visible on `irq_o` after the edge where it takes effect.

## 5. Behavior

State: for each source `i`: `pending(i)`, `active(i)`, `prio(i)` (`PRIO_WIDTH` bits) and, for `E` sources, `prev(i)` (last value of `irq_src_i(i)`) and `held(i)`. For each target `t`: `en(t)(i)` for each source and `thr(t)`. Read-only views: `best(t)` and `irq(t)` below.

Arbitration, a function of the state: source `i` is eligible for target `t` when `pending(i) = 1`, `en(t)(i) = 1` and `prio(i) > thr(t)`. `best(t)` is the eligible source with the largest priority, the lowest ID among equal priorities, and 0 if none is eligible. `irq_o(t) = 1` when `best(t) /= 0`, and `CLAIM_t` reads `best(t)`. A source with priority 0 never interrupts; threshold 0 lets every priority above 0 through.

At each rising edge of `clk_i`, with `claim(i)` and `complete(i)` defined below:

- Reset (`rst_n_i = 0`): every `pending`, `active`, `held`, `prio`, `en` and `thr` is 0; `prev(i) := irq_src_i(i)`, so a source high during reset is not an edge. `reg_bank` is reset too.
- Gateway of a level source: `req(i) = irq_src_i(i)`.
- Gateway of an edge source: `rise(i) = irq_src_i(i) and not prev(i)`, `req(i) = rise(i) or held(i)`.
- `set(i) = req(i) and not pending(i) and not active(i)`: a gateway forwards a request only when the source is neither pending nor in service.
- `pending(i) := set(i) or (pending(i) and not claim(i))`.
- `active(i) := claim(i) or (active(i) and not complete(i))`.
- Edge sources: `held(i) := (held(i) and not set(i)) or (rise(i) and active(i))`: an edge while the source is in service is remembered (one deep) and forwarded after the completion; an edge while it is pending is merged with the pending request. `prev(i) := irq_src_i(i)`.
- Claim: in a cycle where `reg_bank` reports a read of `CLAIM_t` (`rd_o`), the ID returned is the one on `s_axi_rdata_o(7 downto 0)`. If it is not 0, `claim(id) = 1` at the edge that ends that cycle. At most one claim per edge (one read channel).
- Completion: in a cycle where `reg_bank` reports a write of `CLAIM_t` (`wr_o`) with `wr_strb_o(0) = 1`, let `id = wr_data_o(7 downto 0)`. If `id` is 1 to `NUM_SRC` and `en(t)(id) = 1`, `complete(id) = 1` at the edge that ends that cycle; otherwise the completion is ignored, as in the PLIC.
- Configuration writes (same cycle and edge as the completion): `PRIORITY_j` sets, for each byte lane `b` with `wr_strb_o(b) = 1` and source `i = 4j + b` in 1 to `NUM_SRC`, `prio(i) := wr_data_o(8b + PRIO_WIDTH - 1 downto 8b)`. `ENABLE_t` sets `en(t)(i) := wr_data_o(i)` for each source `i` whose byte lane is enabled. `THRESHOLD_t` sets `thr(t) := wr_data_o(PRIO_WIDTH - 1 downto 0)` if `wr_strb_o(0) = 1`.

Consequences:

- A level source that stays high after its completion is pending again one edge later, as in the PLIC (the device has not been serviced).
- A claim and a completion at the same edge concern different sources: a claimed source was pending, hence not in service, and a completion of a source not in service changes nothing.
- The same source may be enabled for several targets; the first claim takes it, a later claim of another target returns the next best source.

## 6. Corner cases

| Case | Expected behavior |
|---|---|
| `NUM_SRC` outside 1 to 31 | `irq_ctrl: NUM_SRC must be 1 to 31`, elaboration failure |
| `NUM_TGT` outside 1 to 8 | `irq_ctrl: NUM_TGT must be 1 to 8` |
| `PRIO_WIDTH` outside 1 to 8 | `irq_ctrl: PRIO_WIDTH must be 1 to 8` |
| `SRC_MODE` length not `NUM_SRC` | `irq_ctrl: SRC_MODE must have NUM_SRC characters` |
| `SRC_MODE` character other than `L`, `E` | `irq_ctrl: SRC_MODE characters must be L or E` |
| `ADDR_WIDTH` outside 3 to 32 | `irq_ctrl: ADDR_WIDTH must be 3 to 32` |
| `4 * (10 + 3 * NUM_TGT) > 2**ADDR_WIDTH` | `irq_ctrl: ADDR_WIDTH too small for the register map` |
| Claim with no eligible source | Returns 0, no state change |
| Two eligible sources with the same priority | The lower ID is returned |
| Pending source below or at the threshold | Not eligible: no `irq_o`, claim returns another source or 0 |
| Pending source not enabled for any target | Stays pending, visible in `PENDING` |
| Completion of an ID not enabled for the target, of 0, or above `NUM_SRC` | Ignored |
| Completion of a source that is not in service | No effect |
| Completion written with `wstrb(0) = 0` | Ignored |
| Level source high after its completion | Pending again at the next edge |
| Edge while the source is in service | Held, pending at the edge after the completion |
| Several edges while in service | One request forwarded (one-deep memory) |
| Edge while pending | Merged: one claim |
| Source high during reset | Level: pending at the first edge after reset. Edge: no request |
| Priority, enable or threshold written while a source is pending | Arbitration uses the new value after the write edge; `irq_o` may fall without a claim |
| Claim read stalled by `rready = 0` | The claim takes effect at the edge after the read address handshake, whatever `rready` does |
| Write of `PENDING` or `ACTIVE` | Ignored, OKAY |
| Unmapped address | SLVERR, from `reg_bank` |

## 7. Architecture

- `reg_bank` (unchanged) as the AXI front end, all registers `R`: `irq_ctrl` drives every value on `reg_i` from its own registers and implements writes from `wr_o`, `wr_data_o` and `wr_strb_o`, claims from `rd_o` and `s_axi_rdata_o`. Unimplemented bits (priority bits above `PRIO_WIDTH`, enable bits of missing sources) are not stored and read 0.
- Gateways: one `pending` and one `active` flip-flop per source, plus `prev` and `held` for edge sources.
- Arbitration: a comparison matrix. For each pair of sources `i < j`, `ge(i, j) = prio(i) >= prio(j)` (source `i` wins on priority, ties to the lower ID); the matrix does not depend on the target and is computed once. For each target, source `i` wins when it is eligible and no other eligible source beats it; the one-hot winner is encoded into `best(t)`, and `irq_o(t)` is the OR of the eligible bits. Depth: one comparator of `PRIO_WIDTH` bits, an AND of `NUM_SRC - 1` terms and a one-hot encoder, whatever the number of sources. Cost: `NUM_SRC * (NUM_SRC - 1) / 2` comparators, shared by the targets.
- `best(t)` and `irq_o(t)` are registers loaded from the next state (`pending`, `en`, `prio`, `thr` after the edge), so they are always consistent with the state: a claim returns 0 or a source that is pending at that time, and a second claim cannot return the source taken by the first one.
- The claimed ID is taken from `s_axi_rdata_o`, the value the master receives, not recomputed: no extra register, and the claim matches the read exactly.

Alternatives discarded:

- A balanced comparison tree per target (each node keeps the child with the larger key, the left one on a tie). This was the first implementation: with the arbitration computed from the next state, the path from a configuration write through the threshold comparison and five tree levels of comparator and multiplexer had 19 logic levels, and `NUM_SRC = 8`, `NUM_TGT = 2` did not meet timing at 5.0 ns (Vivado 2023.1, `xc7z010clg400-1`). The matrix has the same function with fewer logic levels, but it does not reach 5.0 ns either: the periods reported in section 8 are longer.
- The PLIC memory map (priorities at `0x000000`, pending at `0x001000`, enables at `0x002000 + 0x80 t`, threshold and claim at `0x200000 + 0x1000 t`). It needs a 26-bit sparse address space, and `reg_bank` is dense (64 registers at most). The compact map keeps the same registers and semantics.
- `best(t)` computed combinationally from the state for the claim read. It puts the arbitration tree in series with the read multiplexer of `reg_bank`; registering it from the next state gives the same values with the tree alone in the cycle.
- `best(t)` registered from the current state (one cycle late). After a claim, the next claim (2 cycles later) would read a value computed before the first claim took effect and could return the same source twice.
- `W` registers of `reg_bank` for priorities and enables. They store the 32 bits as written; the PLIC fields are WARL (unimplemented bits read 0), and the controller needs the values anyway.
- A per-source edge counter (some PLIC implementations). One-deep memory is enough for a device that has a status register to read; a counter adds `NUM_SRC` counters and a saturation rule.
- Synchronizers on `irq_src_i`. Sources come from other blocks of the same clock domain in the planned SoC; an asynchronous source is synchronized at its origin (section 10).

## 8. Target metrics

Out-of-context synthesis and implementation, part `xc7z010clg400-1`, Vivado 2023.1, one clock, I/O delays 0 ns. `python scripts/vivado_irq_ctrl.py synth` runs `scripts/synth_vivado_irq_ctrl.tcl` for each reported case and writes `results/synth_summary.txt`. Results are reported as `TIMING=MET` at a chosen period.

| Metric | Target | Measured | Script |
|---|---|---|---|
| fmax | `TIMING=MET` at 7.5 ns for `NUM_SRC = 8`, `NUM_TGT = 2`; at 12.0 ns for `NUM_SRC = 31`, `NUM_TGT = 4` (`PRIO_WIDTH = 3`) | MET at both periods (WNS 0.368 ns and 0.182 ns) | `scripts/vivado_irq_ctrl.py synth` |
| Area | flip-flops about `NUM_SRC * (3 + PRIO_WIDTH + NUM_TGT) + NUM_TGT * (PRIO_WIDTH + 6)` plus `reg_bank` | 341 LUT, 172 FF (8 sources, 2 targets); 4453 LUT, 522 FF (31 sources, 4 targets); no BRAM, no DSP | `scripts/vivado_irq_ctrl.py synth` |
| Latency source to `irq_o` | 1 edge | testbench | `scripts/run_sim.py irq_ctrl` |
| Claim throughput | one claim every 2 cycles (`reg_bank` read rate) | testbench | `scripts/run_sim.py irq_ctrl` |

## 9. Verification plan

Self-checking testbench `tb/irq_ctrl_tb.vhd`: a random AXI4-Lite write master and read master running in parallel (as in the `reg_bank` testbench: random address/data order, delays, `bready`/`rready` back-pressure), random level and edge sources, and a cycle model of sections 4 and 5 (including the `reg_bank` timing of accesses) that checks every AXI response, every read value and `irq_o` after every edge. The write master acts as a driver: it configures priorities, enables and thresholds, and completes sources taken from the model's `ACTIVE` bits (sometimes a wrong ID); the read master reads the claim registers most of the time.

| Feature | Check | Coverage item |
|---|---|---|
| Arbitration | Every `CLAIM_t` read and `irq_o(t)` after every edge compared with the model | non-zero claim on each target, claim returning 0, tie on priority, eligible source masked by threshold |
| Claim | `PENDING`/`ACTIVE` reads and later arbitration compared with the model | each source claimed at least once |
| Completion | Model | valid completion, completion ignored (not enabled, ID 0 or above `NUM_SRC`) |
| Level gateway | Model | level source pending again after completion |
| Edge gateway | Model | edge held while in service, edge merged while pending |
| Configuration | Reads of `PRIORITY_j`, `ENABLE_t`, `THRESHOLD_t` with random byte strobes (WARL) | partial strobes |
| Claim and completion at the same edge | Model | collision |
| AXI | `bvalid`, `bresp`, `rvalid`, `rdata`, `rresp` against the model, SLVERR on unmapped addresses | unmapped access |
| Reset | Reset with a response pending and sources high, then values checked | reset with pending response |
| Generics | `NUM_SRC` 1, 8, 31; `NUM_TGT` 1, 2, 4, 8; `PRIO_WIDTH` 1, 3, 8; all level, all edge, mixed; minimum `ADDR_WIDTH` and 32 | |
| Illegal generics | Each elaboration failure of section 6, with its message | |
| Testbench quality | `scripts/mutation_check.py irq_ctrl`, every mutant caught | |
| Synthesized netlist | `scripts/vivado_irq_ctrl.py netlist`: the testbench of this section on the post-synthesis netlist of 5 configurations in xsim | `NUM_SRC` 8 to 31, `NUM_TGT` 2 to 8, `PRIO_WIDTH` 3 to 8, level and mixed sources |
| Formal | Documented exception, section 10 | |

The coverage items are counted, and the test fails if one is never reached.

## 10. Limits

- Compact register map, not the PLIC one (section 7); a PLIC driver needs its base offsets changed. Semantics (gateways, priorities, threshold, claim/complete, ignored completions) follow the PLIC.
- 31 sources and 8 targets at most (`reg_bank` holds 64 registers). A larger controller needs a wider register bank.
- Edge gateways remember one edge while the source is in service; further edges are merged.
- `irq_src_i` must be synchronous to `clk_i`. An asynchronous source needs a two-flop synchronizer outside the IP; an edge source also needs its pulse to last at least one clock cycle.
- One claim every 2 cycles across all targets (single AXI4-Lite read channel).
- No privilege levels (`arprot`/`awprot` ignored), no preemption logic (left to the hart).
- The arbitration is a single-cycle path from a configuration write to `best(t)` and `irq_o(t)`, and the comparison matrix grows with the square of `NUM_SRC`: 31 sources cost 4453 LUT and need a longer period than 8 sources (section 8). A faster version would need a pipelined arbitration, hence a longer latency and a different claim timing.
- Timing and area are measured only for the two cases of section 8. The largest configuration (`NUM_SRC = 31`, `NUM_TGT = 8`, `PRIO_WIDTH = 8`) has no synthesis result: a trial run was stopped after about one hour without completing. 31 sources and 8 targets are each simulated, but not together.
- Formal proof of the gateway and claim properties (a claimed source is never claimed again before its completion; `irq_o(t)` implies a non-zero claim) is not done; tracked in GitHub issue #11.

## 11. References

- RISC-V Platform-Level Interrupt Controller Specification, version 1.0.0.
- `ip/reg_bank/spec/SPEC.md` (bus interface and access timing).
- `docs/CONVENTIONS.md`, sections 3 to 6, 10 and 11.
