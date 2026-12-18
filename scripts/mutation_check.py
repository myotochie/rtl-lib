#!/usr/bin/env python3
"""Mutation check: inject one known bug at a time into the RTL and run the testbench.

Every mutant must be caught (the testbench must fail). A mutant that still prints
TEST PASSED has escaped, and the script exits with an error.

Usage:
    python scripts/mutation_check.py [ip_name]

Writes ip/<ip_name>/results/mutation_summary.txt.
Needs Python 3 and GHDL in the PATH. Works on Windows, Linux and macOS.
"""

import shutil
import subprocess
import sys
from pathlib import Path

from ip_deps import rtl_files

ROOT = Path(__file__).resolve().parent.parent

# name: (RTL file, text to replace, replacement). The text must occur in the RTL file.
MUTANTS = {
    "async_fifo": {
        "M1 binary pointer crosses (no Gray)": (
            "async_fifo.vhd",
            "wr_gray_q <= bin_to_gray(wr_next);",
            "wr_gray_q <= std_logic_vector(wr_next);",
        ),
        "M2 read synchronizer bypassed": (
            "async_fifo.vhd",
            "gray_to_bin(wr_gray_sync_q(SYNC_STAGES - 1)) - rd_bin_q",
            "gray_to_bin(wr_gray_sync_q(0)) - rd_bin_q",
        ),
        "M3 full one word early": (
            "async_fifo.vhd",
            "full  <= wr_level(ADDR_W);",
            "full  <= '1' when wr_level >= DEPTH - 1 else '0';",
        ),
        "M4 empty from the unsynchronized pointer": (
            "async_fifo.vhd",
            "gray_to_bin(wr_gray_sync_q(SYNC_STAGES - 1)) - rd_bin_q",
            "gray_to_bin(wr_gray_q) - rd_bin_q",
        ),
        "M5 extra pointer bit ignored in full": (
            "async_fifo.vhd",
            "full  <= wr_level(ADDR_W);",
            "full  <= '1' when wr_level(ADDR_W - 1 downto 0) = 0 else '0';",
        ),
        "M6 read pointer not reset": (
            "async_fifo.vhd",
            "        rd_bin_q       <= (others => '0');\n",
            "",
        ),
        "M7 levels swapped": (
            "async_fifo.vhd",
            "wr_level_o <= std_logic_vector(wr_level);",
            "wr_level_o <= std_logic_vector(rd_level);",
        ),
        "M8 data written one slot late": (
            "async_fifo.vhd",
            "mem(to_integer(wr_bin_q(ADDR_W - 1 downto 0))) <= wr_data_i;",
            "mem(to_integer(wr_bin_q(ADDR_W - 1 downto 0) + 1)) <= wr_data_i;",
        ),
        "M9 write synchronizer bypassed": (
            "async_fifo.vhd",
            "wr_level <= wr_bin_q - gray_to_bin(rd_gray_sync_q(SYNC_STAGES - 1));",
            "wr_level <= wr_bin_q - gray_to_bin(rd_gray_q);",
        ),
        "M10 write pointer not reset": (
            "async_fifo.vhd",
            "        wr_bin_q       <= (others => '0');\n",
            "",
        ),
    },
    "timer_pwm": {
        'T1 time prescaler ignored': (
            "timer_pwm.vhd", "t_tick := time_en_q = '1' and tcnt_q = tpresc_q;",
            "t_tick := time_en_q = '1';"),
        'T2 TIME_EN ignored': (
            "timer_pwm.vhd", "t_tick := time_en_q = '1' and tcnt_q = tpresc_q;",
            't_tick := tcnt_q = tpresc_q;'),
        'T3 mtime write does not restart the prescaler': (
            "timer_pwm.vhd", "if mt_wr or wr(REG_TIME_PRESC) = '1' or t_tick then",
            "if wr(REG_TIME_PRESC) = '1' or t_tick then"),
        'T4 TIME_PRESC write does not restart the prescaler': (
            "timer_pwm.vhd", "if mt_wr or wr(REG_TIME_PRESC) = '1' or t_tick then",
            'if mt_wr or t_tick then'),
        'T5 prescaler counts while TIME_EN = 0': (
            "timer_pwm.vhd", "        elsif time_en_q = '1' then\n          tcnt_q <= tcnt_q + 1;",
            '        else\n          tcnt_q <= tcnt_q + 1;'),
        'T6 mtime write ignores the byte strobes': (
            "timer_pwm.vhd", 'mtime_q(31 downto 0) <= unsigned(merge(std_logic_vector(mtime_q(31 downto 0)), rb_wdata, rb_wstrb));',
            'mtime_q(31 downto 0) <= unsigned(rb_wdata);'),
        'T7 increment wins over the mtime write': (
            "timer_pwm.vhd", "        elsif wr(REG_MTIME_HI) = '1' then",
            "        elsif wr(REG_MTIME_HI) = '1' and not t_tick then"),
        'T8 timer comparison strict': (
            "timer_pwm.vhd", 'if mtime_q >= cmp_q(h) then',
            'if mtime_q > cmp_q(h) then'),
        'T9 timer comparison on the low halves only': (
            "timer_pwm.vhd", 'if mtime_q >= cmp_q(h) then',
            'if mtime_q(31 downto 0) >= cmp_q(h)(31 downto 0) then'),
        'T10 MTIMECMP_HI merged with the low half': (
            "timer_pwm.vhd", 'cmp_q(h)(63 downto 32) <= unsigned(merge(std_logic_vector(cmp_q(h)(63 downto 32))',
            'cmp_q(h)(63 downto 32) <= unsigned(merge(std_logic_vector(cmp_q(h)(31 downto 0))'),
        'T11 mtimecmp reset to 0': (
            "timer_pwm.vhd", "          cmp_q     <= (others => (others => '1'));",
            "          cmp_q     <= (others => (others => '0'));"),
        'T12 MSIP ignores wstrb(0)': (
            "timer_pwm.vhd", "if wr(REG_MSIP0 + h) = '1' and rb_wstrb(0) = '1' then",
            "if wr(REG_MSIP0 + h) = '1' then"),
        'T13 write with wstrb = 0000 not ignored': (
            "timer_pwm.vhd", 'if rb_wstrb = "0000" then',
            'if false then'),
        'T14 PWM prescaler ignored': (
            "timer_pwm.vhd", 'p_tick := pcnt_q = ppresc_q;',
            'p_tick := true;'),
        'T15 PWM_PRESC write does not restart the prescaler': (
            "timer_pwm.vhd", "if wr(REG_PWM_PRESC) = '1' or p_tick then",
            'if p_tick then'),
        'T16 duty not double-buffered': (
            "timer_pwm.vhd", 'if cnt_q < act_q(c) then',
            'if cnt_q < duty_q(c) then'),
        'T17 PWM_HOLD ignored': (
            "timer_pwm.vhd", "if hold_q = '0' then",
            'if true then'),
        'T18 duty compared with <=': (
            "timer_pwm.vhd", 'if cnt_q < act_q(c) then',
            'if cnt_q <= act_q(c) then'),
        'T19 period one count too long': (
            "timer_pwm.vhd", 'wrap   := p_tick and cnt_q = per_q;',
            'wrap   := p_tick and cnt_q = per_q + 1;'),
        'T20 polarity ignored while running': (
            "timer_pwm.vhd", 'pwm_q(c) <= not pol_q(c);',
            "pwm_q(c) <= '1';"),
        'T21 stopped output at 0 instead of the inactive level': (
            "timer_pwm.vhd", 'pwm_q  <= pol_q;',
            "pwm_q  <= (others => '0');"),
        'T22 no pwm_wrap_o': (
            "timer_pwm.vhd", "if wrap then wrap_q <= '1'; else wrap_q <= '0'; end if;",
            "wrap_q <= '0';"),
        'T23 period and duty not loaded while stopped': (
            "timer_pwm.vhd", '          per_q  <= period_q;\n          act_q  <= duty_q;\n',
            ''),
        'T24 polarities written from byte lane 0': (
            "timer_pwm.vhd", "if rb_wstrb(1) = '1' then",
            "if rb_wstrb(0) = '1' then"),
        'T25 MTIP reads MSIP': (
            "timer_pwm.vhd", 'v(32 * REG_MTIP + NUM_HART - 1 downto 32 * REG_MTIP) := mtip_q;',
            'v(32 * REG_MTIP + NUM_HART - 1 downto 32 * REG_MTIP) := msip_q;'),
        'T26 MTIME_HI reads the low half': (
            "timer_pwm.vhd", 'v(32 * REG_MTIME_HI + 31 downto 32 * REG_MTIME_HI) := std_logic_vector(mtime_q(63 downto 32));',
            'v(32 * REG_MTIME_HI + 31 downto 32 * REG_MTIME_HI) := std_logic_vector(mtime_q(31 downto 0));'),
    },
    "irq_ctrl": {
        "I1 claim does not clear pending": (
            "irq_ctrl.vhd", "pend_d := set_v or (pending_q and not claim_v);", "pend_d := set_v or pending_q;"),
        "I2 claim does not set in service": (
            "irq_ctrl.vhd", "act_d  := claim_v or (active_q and not comp_v);", "act_d  := active_q and not comp_v;"),
        "I3 completion accepted for a source not enabled for the target": (
            "irq_ctrl.vhd", "if en_q(t)(id) = '1' then", "if true then"),
        "I4 completion ignores wstrb(0)": (
            "irq_ctrl.vhd", "if rb_wr(reg_claim(t)) = '1' and rb_wstrb(0) = '1' then",
            "if rb_wr(reg_claim(t)) = '1' then"),
        "I5 completion ID taken from 5 bits": (
            "irq_ctrl.vhd", "id := to_integer(unsigned(rb_wdata(7 downto 0)));",
            "id := to_integer(unsigned(rb_wdata(4 downto 0)));"),
        "I6 gateway forwards while the source is in service": (
            "irq_ctrl.vhd", "set_v  := req_v and not pending_q and not active_q;", "set_v  := req_v and not pending_q;"),
        "I7 edge sources treated as level": (
            "irq_ctrl.vhd", "req_v  := (src and SRC_M and not EDGE_M) or ((rise_v or held_q) and EDGE_M);",
            "req_v  := src and SRC_M;"),
        "I8 edge during service not remembered": (
            "irq_ctrl.vhd", "held_d := ((held_q and not set_v) or (rise_v and active_q)) and EDGE_M;",
            "held_d := (held_q and not set_v) and EDGE_M;"),
        "I9 held edge not cleared when forwarded": (
            "irq_ctrl.vhd", "held_d := ((held_q and not set_v) or (rise_v and active_q)) and EDGE_M;",
            "held_d := (held_q or (rise_v and active_q)) and EDGE_M;"),
        "I10 higher ID wins a priority tie": (
            "irq_ctrl_pkg.vhd", "if j <= n and prio(i) >= prio(j) then", "if j <= n and prio(i) > prio(j) then"),
        "I11 priority equal to the threshold interrupts": (
            "irq_ctrl.vhd", "prio_d(i) > thr_d(t) then", "prio_d(i) >= thr_d(t) then"),
        "I12 arbitration ignores the enables": (
            "irq_ctrl.vhd", "if pend_d(i) = '1' and en_d(t)(i) = '1' and", "if pend_d(i) = '1' and"),
        "I13 arbitration on the current state (one cycle late)": (
            "irq_ctrl.vhd", "if pend_d(i) = '1' and en_d(t)(i) = '1' and", "if pending_q(i) = '1' and en_d(t)(i) = '1' and"),
        "I14 priority bits above PRIO_WIDTH stored": (
            "irq_ctrl.vhd", "prio_d(4 * j + b) := unsigned(rb_wdata(8 * b + 7 downto 8 * b)) and PRIO_MASK;",
            "prio_d(4 * j + b) := unsigned(rb_wdata(8 * b + 7 downto 8 * b));"),
        "I15 threshold written without wstrb(0)": (
            "irq_ctrl.vhd", "if rb_wr(reg_threshold(t)) = '1' and rb_wstrb(0) = '1' then",
            "if rb_wr(reg_threshold(t)) = '1' then"),
        "I16 enable byte strobes ignored": (
            "irq_ctrl.vhd", "if rb_wstrb(i / 8) = '1' then", "if true then"),
        "I17 every CLAIM register reads target 0": (
            "irq_ctrl.vhd", ":= std_logic_vector(best_q(t));", ":= std_logic_vector(best_q(0));"),
        "I18 PENDING register shows the in-service bits": (
            "irq_ctrl.vhd", "32 * REG_PENDING) := pending_q and SRC_M;", "32 * REG_PENDING) := active_q and SRC_M;"),
        "I19 irq_o raised by any pending source": (
            "irq_ctrl.vhd", "if elig /= (elig'range => '0') then", "if (pend_d and SRC_M) /= x\"00000000\" then"),
        "I20 reset does not clear the enables": (
            "irq_ctrl.vhd", "en_q      <= (others => (others => '0'));", "null;"),
        "I21 source high during reset seen as an edge": (
            "irq_ctrl.vhd", "-- prev_q follows the sources: a source high during reset is not an edge.",
            "prev_q    <= (others => '0');"),
        "I22 claimed ID taken from the wrong rdata bits": (
            "irq_ctrl.vhd", "claim_v(to_integer(unsigned(rdata(4 downto 0)))) := '1';",
            "claim_v(to_integer(unsigned(rdata(5 downto 1)))) := '1';"),
        "I23 SRC_MODE read right to left": (
            "irq_ctrl_pkg.vhd", "return mode(mode'low + i - 1);", "return mode(mode'high - i + 1);"),
        "I24 sources shifted by one ID": (
            "irq_ctrl.vhd", "resize(unsigned(irq_src_i & '0'), 32)", "resize(unsigned(irq_src_i), 32)"),
        "I25 a source that is not eligible still beats a lower ID": (
            "irq_ctrl_pkg.vhd", "win(i) := win(i) and not (elig(j) and ge(j)(i));",
            "win(i) := win(i) and not ge(j)(i);"),
    },
    "reg_bank": {
        "B1 awready ignores the pending response": (
            "reg_bank.vhd", "awready <= not aw_full and not bvalid;", "awready <= not aw_full;"),
        "B2 wready ignores the held data": (
            "reg_bank.vhd", "wready  <= not w_full and not bvalid;", "wready  <= not bvalid;"),
        "B3 arready ignores the pending response": (
            "reg_bank.vhd", "arready <= not rvalid;", "arready <= '1';"),
        "B4 decoded write address not cleared before a new address": (
            "reg_bank.vhd", "aw_hit  <= (others => '0');", "null;"),
        "B5 write data taken from the bus, not the holding register": (
            "reg_bank.vhd", "or (w_data and lanes);", "or (s_axi_wdata_i and lanes);"),
        "B6 write performed without waiting for the data": (
            "reg_bank.vhd", "do_write := aw_full = '1' and w_full = '1';", "do_write := aw_full = '1';"),
        "B7 byte strobes ignored on W registers": (
            "reg_bank.vhd",
            "(regs(32 * k + 31 downto 32 * k) and not lanes) or (w_data and lanes);",
            "w_data;"),
        "B8 C register: software clear wins over hardware set": (
            "reg_bank.vhd",
            "(regs(32 * k + 31 downto 32 * k) and not clr) or reg_i(32 * k + 31 downto 32 * k);",
            "(regs(32 * k + 31 downto 32 * k) or reg_i(32 * k + 31 downto 32 * k)) and not clr;"),
        "B9 C register: clear ignores byte strobes": (
            "reg_bank.vhd", "clr := w_data and lanes;", "clr := w_data;"),
        "B10 C register never set by hardware": (
            "reg_bank.vhd",
            "(regs(32 * k + 31 downto 32 * k) and not clr) or reg_i(32 * k + 31 downto 32 * k);",
            "regs(32 * k + 31 downto 32 * k) and not clr;"),
        "B11 unmapped write answers OKAY": (
            "reg_bank.vhd", "bresp <= RESP_SLVERR;", "bresp <= RESP_OKAY;"),
        "B12 unmapped read answers OKAY": (
            "reg_bank.vhd", "rresp <= RESP_SLVERR;", "rresp <= RESP_OKAY;"),
        "B13 unmapped read returns ones": (
            "reg_bank.vhd", "rdata <= (others => '0');", "rdata <= (others => '1');"),
        "B14 register index taken from byte address bit 1": (
            "reg_bank.vhd", "unsigned(addr(addr'high downto 2))", "unsigned(addr(addr'high - 1 downto 1))"),
        "B15 bvalid dropped without bready": (
            "reg_bank.vhd", "if bvalid = '1' and s_axi_bready_i = '1' then", "if bvalid = '1' then"),
        "B16 rvalid dropped without rready": (
            "reg_bank.vhd", "elsif rvalid = '1' and s_axi_rready_i = '1' then", "elsif rvalid = '1' then"),
        "B17 R register reads the stored value": (
            "reg_bank.vhd",
            "sw_view(32 * k + 31 downto 32 * k) <= reg_i(32 * k + 31 downto 32 * k);",
            "sw_view(32 * k + 31 downto 32 * k) <= regs(32 * k + 31 downto 32 * k);"),
        "B18 wr_o never raised": (
            "reg_bank.vhd", "wr_q      <= aw_hit;", "wr_q      <= (others => '0');"),
        "B19 rd_o never raised": (
            "reg_bank.vhd", "rd_q(ridx) <= '1';", "rd_q(ridx) <= '0';"),
        "B20 wr_data_o taken from the bus": (
            "reg_bank.vhd", "wr_data_q <= w_data;", "wr_data_q <= s_axi_wdata_i;"),
        "B21 strobes not cleared after one cycle": (
            "reg_bank.vhd", "wr_q <= (others => '0');", "null;"),
        "B22 reset loads zero instead of REG_RESET": (
            "reg_bank.vhd", "regs    <= REG_RESET_V;", "regs    <= (others => '0');"),
        "B23 reset does not drop a pending read response": (
            "reg_bank.vhd", "rvalid  <= '0';", "null;"),
        "B24 REG_ACCESS read right to left": (
            "reg_bank_pkg.vhd", "return acc(acc'low + k);", "return acc(acc'high - k);"),
        "B25 REG_RESET digits read left to right": (
            "reg_bank_pkg.vhd", "i := rst'high - n;", "i := rst'low + n;"),
    },
    "crc": {
        "C1 refin: bit order not swapped": (
            "crc_pkg.vhd",
            "        b := d(i);\n",
            "        b := d(d'high - i);\n",
        ),
        "C2 polynomial applied when feedback is 0": (
            "crc_pkg.vhd",
            "if fb = '1' then",
            "if fb = '0' then",
        ),
        "C3 data bit left out of the feedback": (
            "crc_pkg.vhd",
            "fb := c(c'high) xor b;",
            "fb := c(c'high);",
        ),
        "C4 output not reflected": (
            "crc_pkg.vhd",
            "      c := reverse(c);",
            "      null;",
        ),
        "C5 xorout ignored": (
            "crc_pkg.vhd",
            "return c xor x;",
            "return c;",
        ),
        "C6 last bit of the word skipped": (
            "crc_pkg.vhd",
            "for i in 0 to d'length - 1 loop",
            "for i in 0 to d'length - 2 loop",
        ),
        "C7 reverse is the identity": (
            "crc_pkg.vhd",
            "r(i) := n(n'high - i);",
            "r(i) := n(i);",
        ),
        "C8 hex digit A to F off by one": (
            "crc_pkg.vhd",
            "character'pos(c) - character'pos('A') + 10;",
            "character'pos(c) - character'pos('A') + 11;",
        ),
        "C9 hex digit a to f off by one": (
            "crc_pkg.vhd",
            "character'pos(c) - character'pos('a') + 10;",
            "character'pos(c) - character'pos('a') + 9;",
        ),
        "C10 start_i ignored": (
            "crc.vhd",
            "if start_i = '1' then",
            "if false then",
        ),
        "C11 start_i loads zero instead of INIT": (
            "crc.vhd",
            "base := INIT_V;",
            "base := (others => '0');",
        ),
        "C12 reset value is zero": (
            "crc.vhd",
            "          state <= INIT_V;\n        elsif",
            "          state <= (others => '0');\n        elsif",
        ),
        "C13 clear_i ignored": (
            "crc.vhd",
            "if rst_n_i = '0' or clear_i = '1' then",
            "if rst_n_i = '0' then",
        ),
        "C14 reset ignored": (
            "crc.vhd",
            "if rst_n_i = '0' or clear_i = '1' then",
            "if clear_i = '1' then",
        ),
        "C15 valid_i ignored": (
            "crc.vhd",
            "elsif valid_i = '1' then",
            "else",
        ),
        "C16 start_i alone updates the register": (
            "crc.vhd",
            "elsif valid_i = '1' then",
            "elsif valid_i = '1' or start_i = '1' then",
        ),
        "C17 valid_i wins over clear_i": (
            "crc.vhd",
            "if rst_n_i = '0' or clear_i = '1' then",
            "if rst_n_i = '0' or (clear_i = '1' and valid_i = '0') then",
        ),
        "C18 output reflection inverted": (
            "crc.vhd",
            "crc_final(state, XOROUT_V, REFOUT)",
            "crc_final(state, XOROUT_V, not REFOUT)",
        ),
    },
    "uart": {
        "T1 tx bit one cycle short": (
            "uart_tx.vhd",
            "if cnt_q = N - 1 then\n            cnt_q <= 0;",
            "if cnt_q = N - 2 then\n            cnt_q <= 0;",
        ),
        "T2 tx parity bit inverted": (
            "uart_tx.vhd",
            "word(DATA_BITS) := parity_bit(tx_data_i, PARITY);",
            "word(DATA_BITS) := not parity_bit(tx_data_i, PARITY);",
        ),
        "T3 tx not ready in the last cycle (gap between frames)": (
            "uart_tx.vhd",
            "ready      <= run_q and (not busy_q or last_clk);",
            "ready      <= run_q and not busy_q;",
        ),
        "T4 tx stop bit sent low": (
            "uart_tx.vhd",
            "word := (others => '1');",
            "word := (others => '0');",
        ),
        "T5 tx ready during reset": (
            "uart_tx.vhd",
            "ready      <= run_q and (not busy_q or last_clk);",
            "ready      <= (not busy_q or last_clk);",
        ),
        "T6 parity polarity swapped (package)": (
            "uart_pkg.vhd",
            "if mode = 2 then\n      p := not p;",
            "if mode = 1 then\n      p := not p;",
        ),
        "R1 single sample instead of majority vote": (
            "uart_rx.vhd",
            "if (a_q and b_q) = '1' or (a_q and line_s) = '1' or (b_q and line_s) = '1' then",
            "if b_q = '1' then",
        ),
        "R2 false start accepted": (
            "uart_rx.vhd",
            "if v = '1' then\n                busy_q <= '0';",
            "if v = '1' then\n                busy_q <= '1';",
        ),
        "R3 sampling window a quarter bit early": (
            "uart_rx.vhd",
            "cnt_q  <= 1;",
            "cnt_q  <= 1 + N / 4;",
        ),
        "R4 parity error polarity inverted": (
            "uart_rx.vhd",
            "perr := acc_q;",
            "perr := not acc_q;",
        ),
        "R5 last stop bit not checked": (
            "uart_rx.vhd",
            "ferr   := ferr_q or not v;",
            "ferr   := ferr_q;",
        ),
        "R6 first of two stop bits not checked": (
            "uart_rx.vhd",
            "ferr_q <= '1';",
            "ferr_q <= '0';",
        ),
        "R7 overrun overwrites the old word": (
            "uart_rx.vhd",
            "if out_valid_q = '0' or rx_ready_i = '1' then",
            "if true then",
        ),
        "R8 overrun pulse missing": (
            "uart_rx.vhd",
            "overrun_q <= '1';",
            "overrun_q <= '0';",
        ),
        "R9 data received MSB first": (
            "uart_rx.vhd",
            "shift_q <= v & shift_q(DATA_BITS - 1 downto 1);",
            "shift_q <= shift_q(DATA_BITS - 2 downto 0) & v;",
        ),
        "R10 synchronizer resets to 1": (
            "uart_rx.vhd",
            'sync_q      <= "00";',
            'sync_q      <= "11";',
        ),
        "R11 parity bit not accumulated": (
            "uart_rx.vhd",
            "elsif idx_q <= DATA_BITS + P_LEN then\n              acc_q   <= acc_q xor v;",
            "elsif idx_q <= DATA_BITS + P_LEN then\n              acc_q   <= acc_q;",
        ),
        "R12 valid never cleared": (
            "uart_rx.vhd",
            "if out_valid_q = '1' and rx_ready_i = '1' then\n          out_valid_q <= '0';",
            "if out_valid_q = '1' and rx_ready_i = '1' then\n          out_valid_q <= '1';",
        ),
        "R13 frame starts on a low level, not an edge": (
            "uart_rx.vhd",
            "if prev_q = '1' and line_s = '0' then",
            "if line_s = '0' then",
        ),
    },
}

# Testbench runs used to hunt a mutant: first one that fails catches it.
GENERICS = {
    "async_fifo": [
        ["WIDTH=8", "DEPTH=16", "SYNC_STAGES=2", "WR_PS=10000", "RD_PS=10000", "RD_PHASE_PS=3000"],
        ["WIDTH=8", "DEPTH=16", "SYNC_STAGES=2", "WR_PS=10000", "RD_PS=7000", "RD_PHASE_PS=1234"],
        ["WIDTH=8", "DEPTH=16", "SYNC_STAGES=2", "WR_PS=7000", "RD_PS=10000", "RD_PHASE_PS=555"],
    ],
    "irq_ctrl": [
        ["NUM_SRC=8", "NUM_TGT=2", "PRIO_WIDTH=3", "SRC_MODE=LELELELE", "ADDR_WIDTH=6", "SEED=2"],
        ["NUM_SRC=16", "NUM_TGT=4", "PRIO_WIDTH=8", "SRC_MODE=LLLLEEEELLLLEEEE", "ADDR_WIDTH=8", "SEED=6"],
        ["NUM_SRC=31", "NUM_TGT=2", "PRIO_WIDTH=2", "SRC_MODE=" + "LE" * 15 + "L", "ADDR_WIDTH=7", "SEED=3",
         "TRANSACTIONS=3000"],
    ],
    "timer_pwm": [
        ["NUM_HART=1", "NUM_PWM=4", "PWM_WIDTH=16", "ADDR_WIDTH=8", "SEED=1", "TRANSACTIONS=800"],
        ["NUM_HART=2", "NUM_PWM=8", "PWM_WIDTH=2", "ADDR_WIDTH=8", "SEED=4", "TRANSACTIONS=800"],
        ["NUM_HART=8", "NUM_PWM=8", "PWM_WIDTH=32", "ADDR_WIDTH=8", "SEED=8", "TRANSACTIONS=1500"],
    ],
    "reg_bank": [
        ["ADDR_WIDTH=8", "NUM_REGS=4", "REG_ACCESS=WRCW",
         "REG_RESET=1e7ea419_8e7aa6e9_c4a334bf_96263ae6", "TRANSACTIONS=400"],
        ["ADDR_WIDTH=32", "NUM_REGS=16", "REG_ACCESS=CWRWCWRWCWRWCWRW", "TRANSACTIONS=600",
         "REG_RESET=6C1672291DCF884C7DB4304D9F4FB02B78549014E2CBBB938BAE8E668F4ECB4F"
         "E26B524A6EDD77D844DF8A130879D9557D510557EBE80FA97C4E4248D3801B73"],
        ["ADDR_WIDTH=3", "NUM_REGS=2", "REG_ACCESS=RC", "TRANSACTIONS=400"],
    ],
    "crc": [
        ["CRC_WIDTH=32", "DATA_WIDTH=8", "POLY=04c11db7", "INIT=ffffffff", "XOROUT=ffffffff",
         "REFIN=true", "REFOUT=true", "CHECK=cbf43926", "MESSAGES=40"],
        ["CRC_WIDTH=16", "DATA_WIDTH=16", "POLY=1021", "INIT=FFFF", "XOROUT=0000",
         "REFIN=false", "REFOUT=false", "CHECK=29B1", "MESSAGES=40"],
        ["CRC_WIDTH=8", "DATA_WIDTH=5", "POLY=31", "INIT=00", "XOROUT=00",
         "REFIN=true", "REFOUT=true", "CHECK=A1", "MESSAGES=40"],
        ["CRC_WIDTH=32", "DATA_WIDTH=32", "POLY=04C11DB7", "INIT=FFFFFFFF", "XOROUT=FFFFFFFF",
         "REFIN=false", "REFOUT=true", "MESSAGES=40"],
        ["CRC_WIDTH=5", "DATA_WIDTH=1", "POLY=05", "INIT=1F", "XOROUT=1F",
         "REFIN=true", "REFOUT=false", "CHECK=19", "MESSAGES=40"],
        ["CRC_WIDTH=64", "DATA_WIDTH=64", "POLY=42F0E1EBA9EA3693", "INIT=FFFFFFFFFFFFFFFF",
         "XOROUT=FFFFFFFFFFFFFFFF", "REFIN=true", "REFOUT=true", "MESSAGES=40"],
    ],
    "uart": [
        ["BAUD=6250000", "DATA_BITS=8", "PARITY=1", "STOP_BITS=2", "SEED=2"],
        ["BAUD=3030303", "DATA_BITS=8", "PARITY=2", "STOP_BITS=2", "SEED=5"],
        ["BAUD=1000000", "DATA_BITS=8", "PARITY=0", "STOP_BITS=1", "SEED=7"],
        ["BAUD=5000000", "DATA_BITS=7", "PARITY=1", "STOP_BITS=1", "SEED=4"],
    ],
}




def run(cmd):
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)


def last_message(out: str) -> str:
    for line in out.splitlines():
        if "failure" in line or "error" in line or "coverage:" in line:
            return line.split("):", 1)[-1].strip()[:80]
    return "testbench failed"


def main() -> int:
    ip = sys.argv[1] if len(sys.argv) > 1 else "async_fifo"
    if ip not in MUTANTS:
        print(f"no mutants defined for '{ip}' in scripts/mutation_check.py")
        return 2
    if shutil.which("ghdl") is None:
        print("ghdl not found in PATH. Install GHDL and reopen the terminal.")
        return 2

    ip_dir = ROOT / "ip" / ip
    rtl = rtl_files(ip)   # dependencies first; mutants only touch the IP's own files
    tb = sorted(ip_dir.glob("tb/*.vhd"))
    tb_unit = f"{ip}_tb"

    lines = [f"{ip}: mutation check", "", f"Command: python scripts/mutation_check.py {ip}", ""]
    escaped = 0
    for name, (fname, old, new) in MUTANTS[ip].items():
        original = (ip_dir / "rtl" / fname).read_text(encoding="utf-8")
        if old not in original:
            print(f"{name}: pattern not found in {fname}, update the mutant")
            return 2
        work = ROOT / "build" / "mutation" / ip
        shutil.rmtree(work, ignore_errors=True)
        work.mkdir(parents=True)
        mutated = work / fname
        mutated.write_text(original.replace(old, new, 1), encoding="utf-8", newline="\n")

        target = ip_dir / "rtl" / fname
        files = [str(mutated if p == target else p) for p in rtl] + [str(p) for p in tb]
        res = run(["ghdl", "-a", "--std=08", f"--workdir={work}"] + files)
        if res.returncode != 0:
            print(f"{name}: ANALYSIS ERROR, fix the mutant\n{res.stderr[:400]}")
            return 2

        verdict = "ESCAPED"
        for gens in GENERICS[ip]:
            cmd = ["ghdl", "--elab-run", "--std=08", f"--workdir={work}"]
            cmd += [f"-g{g}" for g in gens] + [tb_unit]
            res = run(cmd)
            out = res.stdout + res.stderr
            if res.returncode != 0 or "TEST PASSED" not in out:
                verdict = "CAUGHT: " + last_message(out)
                break
        if verdict == "ESCAPED":
            escaped += 1
        print(f"{name}: {verdict}")
        lines.append(f"{name}: {verdict}")

    total = len(MUTANTS[ip])
    summary = f"{total - escaped} of {total} mutants caught"
    lines += ["", summary]
    print(summary)
    results = ip_dir / "results"
    results.mkdir(exist_ok=True)
    (results / "mutation_summary.txt").write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")
    return 1 if escaped else 0


if __name__ == "__main__":
    sys.exit(main())