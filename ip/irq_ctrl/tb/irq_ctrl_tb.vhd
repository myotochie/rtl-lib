-- irq_ctrl_tb: self-checking testbench of irq_ctrl (SPEC section 9).
--
-- A random AXI4-Lite write master that acts as an interrupt driver (priorities, enables,
-- thresholds, completions of in-service sources and wrong completions), a random read master
-- that mostly claims, random level and edge sources, two resets with a response pending, and a
-- cycle model of SPEC sections 4 and 5 (including the reg_bank access timing) that checks every
-- AXI response, every read value and irq_o after every clock edge. The model parses SRC_MODE
-- itself and arbitrates with a linear scan (no use of irq_ctrl_pkg). Coverage items fail the
-- test if never reached. Prints TEST PASSED when every check passed.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity irq_ctrl_tb is
  generic (
    NUM_SRC      : integer := 8;
    NUM_TGT      : integer := 2;
    PRIO_WIDTH   : integer := 3;
    SRC_MODE     : string  := "LLLLLLLL";
    ADDR_WIDTH   : integer := 8;
    SEED         : integer := 1;
    TRANSACTIONS : integer := 1500   -- writes and reads, each
  );
end entity irq_ctrl_tb;

architecture sim of irq_ctrl_tb is

  constant PERIOD : time := 10 ns;
  constant NS     : integer := NUM_SRC;
  constant NT     : integer := NUM_TGT;
  constant NREG   : integer := 10 + 3 * NUM_TGT;
  constant OKAY   : std_logic_vector(1 downto 0) := "00";
  constant SLVERR : std_logic_vector(1 downto 0) := "10";

  subtype word is std_logic_vector(31 downto 0);
  type int_arr  is array (0 to 31) of integer;
  type word_arr is array (0 to 15) of word;
  type tgt_int  is array (0 to 15) of integer;

  ------------------------------------------------------------------------------------------
  -- Generic parsing, written independently of irq_ctrl_pkg.

  function mode(i : integer) return character is
  begin
    if i < 1 or i > SRC_MODE'length then
      return '?';
    elsif SRC_MODE'ascending then
      return SRC_MODE(SRC_MODE'left + i - 1);
    else
      return SRC_MODE(SRC_MODE'left - i + 1);
    end if;
  end function;

  function has_mode(c : character) return boolean is
  begin
    for i in 1 to NS loop
      if mode(i) = c then
        return true;
      end if;
    end loop;
    return false;
  end function;

  function pmax return integer is
  begin
    if PRIO_WIDTH < 1 or PRIO_WIDTH > 16 then
      return 1;
    end if;
    return 2 ** PRIO_WIDTH - 1;
  end function;

  constant PMAX_V : integer := pmax;

  -- Number of register slots in the address space, saturated (ADDR_WIDTH may be 32).
  function slots return integer is
    variable s : integer := 1;
  begin
    for i in 3 to ADDR_WIDTH loop
      if s < 2 ** 20 then
        s := s * 2;
      end if;
    end loop;
    return s;
  end function;

  constant SLOTS_N  : integer := slots;
  constant UNMAPPED : boolean := SLOTS_N > NREG;

  function bool_to_sl(b : boolean) return std_logic is
  begin
    if b then return '1'; else return '0'; end if;
  end function;

  ------------------------------------------------------------------------------------------
  -- Random numbers.

  procedure rand_int(variable s1, s2 : inout positive; lo, hi : integer; variable x : out integer) is
    variable r : real;
  begin
    uniform(s1, s2, r);
    x := lo + integer(trunc(r * real(hi - lo + 1)));
    if x > hi then
      x := hi;
    end if;
  end procedure;

  procedure rand_word(variable s1, s2 : inout positive; variable w : out word) is
    variable a, b : integer;
  begin
    rand_int(s1, s2, 0, 65535, a);
    rand_int(s1, s2, 0, 65535, b);
    w := std_logic_vector(to_unsigned(a, 16)) & std_logic_vector(to_unsigned(b, 16));
  end procedure;

  -- Byte address of register slot idx, with random low bits.
  procedure make_addr(variable s1, s2 : inout positive; idx : integer;
                      variable a : out std_logic_vector(ADDR_WIDTH - 1 downto 0)) is
    variable lo : integer;
  begin
    rand_int(s1, s2, 0, 3, lo);
    a := std_logic_vector(to_unsigned(idx, ADDR_WIDTH - 2)) & std_logic_vector(to_unsigned(lo, 2));
  end procedure;

  -- An unmapped slot (the caller checks UNMAPPED).
  procedure unmapped_addr(variable s1, s2 : inout positive;
                          variable a : out std_logic_vector(ADDR_WIDTH - 1 downto 0)) is
    variable x, idx : integer;
  begin
    rand_int(s1, s2, 0, 3, x);
    if x = 0 then
      a := (others => '1');
    else
      rand_int(s1, s2, NREG, minimum(SLOTS_N - 1, NREG + 15), idx);
      make_addr(s1, s2, idx, a);
    end if;
  end procedure;

  -- Register index of an address, or NREG when unmapped.
  function index_of(a : std_logic_vector) return integer is
    variable u : unsigned(a'length - 3 downto 0) := unsigned(a(a'high downto a'low + 2));
  begin
    for k in 0 to NREG - 1 loop
      if u = to_unsigned(k, u'length) then
        return k;
      end if;
    end loop;
    return NREG;
  end function;

  -- Random byte whose low PRIO_WIDTH bits are v (upper bits random: WARL check).
  procedure prio_byte(variable s1, s2 : inout positive; v : integer;
                      variable b : out std_logic_vector(7 downto 0)) is
    variable r : integer;
  begin
    rand_int(s1, s2, 0, 255, r);
    b := std_logic_vector(to_unsigned((r / (PMAX_V + 1)) * (PMAX_V + 1) + v, 8));
  end procedure;

  ------------------------------------------------------------------------------------------

  signal clk     : std_logic := '0';
  signal rst_n   : std_logic := '0';
  signal running : boolean := true;

  signal awvalid, awready, wvalid, wready, bvalid, bready : std_logic := '0';
  signal arvalid, arready, rvalid, rready                 : std_logic := '0';
  signal awaddr, araddr : std_logic_vector(ADDR_WIDTH - 1 downto 0) := (others => '0');
  signal awprot, arprot : std_logic_vector(2 downto 0) := "000";
  signal wdata, rdata   : word := (others => '0');
  signal wstrb          : std_logic_vector(3 downto 0) := (others => '0');
  signal bresp, rresp   : std_logic_vector(1 downto 0);

  signal src            : std_logic_vector(NS - 1 downto 0) := (others => '0');
  signal irq            : std_logic_vector(NT - 1 downto 0);

  signal writes_done, reads_done : natural := 0;
  signal resets_done             : natural := 0;
  signal m_active                : word := (others => '0');   -- model ACTIVE bits, for the driver

begin

  clk <= not clk after PERIOD / 2 when running;

  dut : entity work.irq_ctrl
    generic map (NUM_SRC => NUM_SRC, NUM_TGT => NUM_TGT, PRIO_WIDTH => PRIO_WIDTH,
                 SRC_MODE => SRC_MODE, ADDR_WIDTH => ADDR_WIDTH)
    port map (
      clk_i => clk, rst_n_i => rst_n,
      s_axi_awvalid_i => awvalid, s_axi_awready_o => awready, s_axi_awaddr_i => awaddr,
      s_axi_awprot_i => awprot,
      s_axi_wvalid_i => wvalid, s_axi_wready_o => wready, s_axi_wdata_i => wdata,
      s_axi_wstrb_i => wstrb,
      s_axi_bvalid_o => bvalid, s_axi_bready_i => bready, s_axi_bresp_o => bresp,
      s_axi_arvalid_i => arvalid, s_axi_arready_o => arready, s_axi_araddr_i => araddr,
      s_axi_arprot_i => arprot,
      s_axi_rvalid_o => rvalid, s_axi_rready_i => rready, s_axi_rdata_o => rdata,
      s_axi_rresp_o => rresp,
      irq_src_i => src, irq_o => irq);

  ------------------------------------------------------------------------------------------
  -- Write master: an interrupt driver with random bus timing.
  write_master : process
    type state_t is (IDLE, ACTIVE, RESP);
    variable st       : state_t := IDLE;
    variable s1       : positive := 11 + SEED;
    variable s2       : positive := 7 + 3 * SEED;
    variable idle_n   : integer := 2;
    variable aw_delay : integer;
    variable w_delay  : integer;
    variable aw_done  : boolean;
    variable w_done   : boolean;
    variable b_stall  : integer;
    variable x, y, t, order, n : integer;
    variable a        : std_logic_vector(ADDR_WIDTH - 1 downto 0);
    variable d, d2    : word;
    variable pb       : std_logic_vector(7 downto 0);
    variable count    : natural := 0;
  begin
    loop
      wait until rising_edge(clk);
      if rst_n = '0' then
        st := IDLE;
        awvalid <= '0';
        wvalid  <= '0';
        bready  <= '0';
        idle_n  := 1;
      else
        if st = IDLE then
          if idle_n > 0 then
            idle_n := idle_n - 1;
          elsif count < TRANSACTIONS then
            rand_int(s1, s2, 0, NT - 1, t);
            rand_int(s1, s2, 0, 9, y);
            if y < 8 then wstrb <= "1111"; else rand_int(s1, s2, 0, 15, y); wstrb <= std_logic_vector(to_unsigned(y, 4)); end if;
            rand_int(s1, s2, 0, 99, x);
            if x < 32 then
              -- Completion: an in-service source most of the time, else any ID (0 to 63).
              n := 0;
              for i in 1 to NS loop
                if m_active(i) = '1' then n := n + 1; end if;
              end loop;
              rand_int(s1, s2, 0, 99, y);
              if n > 0 and y < 80 then
                rand_int(s1, s2, 1, n, y);
                for i in 1 to NS loop
                  if m_active(i) = '1' then
                    y := y - 1;
                    if y = 0 then n := i; end if;
                  end if;
                end loop;
              else
                rand_int(s1, s2, 0, 63, n);
              end if;
              rand_word(s1, s2, d);
              d(7 downto 0) := std_logic_vector(to_unsigned(n, 8));
              make_addr(s1, s2, 12 + 3 * t, a);
            elsif x < 52 then
              -- PRIORITY_j: small values most of the time (ties), full range otherwise.
              rand_int(s1, s2, 0, 7, y);
              make_addr(s1, s2, 2 + y, a);
              for b in 0 to 3 loop
                rand_int(s1, s2, 0, 99, y);
                if y < 60 then rand_int(s1, s2, 0, minimum(3, PMAX_V), n); else rand_int(s1, s2, 0, PMAX_V, n); end if;
                prio_byte(s1, s2, n, pb);
                d(8 * b + 7 downto 8 * b) := pb;
              end loop;
            elsif x < 68 then
              -- ENABLE_t: about 3 bits in 4 set.
              rand_word(s1, s2, d);
              rand_word(s1, s2, d2);
              d := d or d2;
              make_addr(s1, s2, 10 + 3 * t, a);
            elsif x < 76 then
              -- THRESHOLD_t: 0 most of the time.
              rand_word(s1, s2, d);
              rand_int(s1, s2, 0, 99, y);
              if y < 55 then n := 0; else rand_int(s1, s2, 0, PMAX_V, n); end if;
              prio_byte(s1, s2, n, pb);
              d(7 downto 0) := pb;
              make_addr(s1, s2, 11 + 3 * t, a);
            elsif x < 84 or not UNMAPPED then
              -- Any register, random data (writes to read-only registers included).
              rand_word(s1, s2, d);
              rand_int(s1, s2, 0, NREG - 1, y);
              make_addr(s1, s2, y, a);
            else
              rand_word(s1, s2, d);
              unmapped_addr(s1, s2, a);
            end if;
            awaddr <= a;
            wdata  <= d;
            rand_int(s1, s2, 0, 7, x);
            awprot <= std_logic_vector(to_unsigned(x, 3));
            rand_int(s1, s2, 0, 2, order);
            aw_delay := 0;
            w_delay  := 0;
            if order = 0 then
              rand_int(s1, s2, 1, 3, w_delay);
            elsif order = 1 then
              rand_int(s1, s2, 1, 3, aw_delay);
            end if;
            aw_done := false;
            w_done  := false;
            st := ACTIVE;
          end if;
        end if;

        if st = ACTIVE then
          if awvalid = '1' and awready = '1' then
            aw_done := true;
            awvalid <= '0';
            rand_word(s1, s2, d);
            awaddr <= d(ADDR_WIDTH - 1 downto 0);        -- junk after the handshake
          end if;
          if wvalid = '1' and wready = '1' then
            w_done := true;
            wvalid <= '0';
            rand_word(s1, s2, d);
            wdata <= d;
            rand_int(s1, s2, 0, 15, x);
            wstrb <= std_logic_vector(to_unsigned(x, 4));
          end if;
          if not aw_done and awvalid = '0' then
            if aw_delay = 0 then awvalid <= '1'; else aw_delay := aw_delay - 1; end if;
          end if;
          if not w_done and wvalid = '0' then
            if w_delay = 0 then wvalid <= '1'; else w_delay := w_delay - 1; end if;
          end if;
          if aw_done and w_done then
            rand_int(s1, s2, 0, 99, x);
            if x < 10 then rand_int(s1, s2, 6, 12, b_stall); else rand_int(s1, s2, 0, 2, b_stall); end if;
            st := RESP;
          end if;
        elsif st = RESP then
          if bvalid = '1' and bready = '1' then
            bready <= '0';
            count  := count + 1;
            writes_done <= count;
            rand_int(s1, s2, 0, 3, idle_n);
            st := IDLE;
          elsif b_stall > 0 then
            bready  <= '0';
            b_stall := b_stall - 1;
          else
            bready <= '1';
          end if;
        end if;
      end if;
    end loop;
  end process;

  ------------------------------------------------------------------------------------------
  -- Read master: mostly claims.
  read_master : process
    type state_t is (IDLE, ACTIVE, RESP);
    variable st      : state_t := IDLE;
    variable s1      : positive := 23 + SEED;
    variable s2      : positive := 5 + 7 * SEED;
    variable idle_n  : integer := 3;
    variable r_stall : integer;
    variable x, y    : integer;
    variable a       : std_logic_vector(ADDR_WIDTH - 1 downto 0);
    variable d       : word;
    variable count   : natural := 0;
  begin
    loop
      wait until rising_edge(clk);
      if rst_n = '0' then
        st := IDLE;
        arvalid <= '0';
        rready  <= '0';
        idle_n  := 1;
      else
        if st = IDLE then
          if idle_n > 0 then
            idle_n := idle_n - 1;
          elsif count < TRANSACTIONS then
            rand_int(s1, s2, 0, 99, x);
            rand_int(s1, s2, 0, NT - 1, y);
            if x < 55 then
              make_addr(s1, s2, 12 + 3 * y, a);             -- CLAIM_t
            elsif x < 95 or not UNMAPPED then
              rand_int(s1, s2, 0, NREG - 1, y);
              make_addr(s1, s2, y, a);
            else
              unmapped_addr(s1, s2, a);
            end if;
            araddr <= a;
            rand_int(s1, s2, 0, 7, x);
            arprot  <= std_logic_vector(to_unsigned(x, 3));
            arvalid <= '1';
            st := ACTIVE;
          end if;
        elsif st = ACTIVE then
          if arvalid = '1' and arready = '1' then
            arvalid <= '0';
            rand_word(s1, s2, d);
            araddr <= d(ADDR_WIDTH - 1 downto 0);         -- junk after the handshake
            rand_int(s1, s2, 0, 99, x);
            if x < 10 then rand_int(s1, s2, 6, 12, r_stall); else rand_int(s1, s2, 0, 2, r_stall); end if;
            st := RESP;
          end if;
        end if;
        if st = RESP then
          if rvalid = '1' and rready = '1' then
            rready <= '0';
            count  := count + 1;
            reads_done <= count;
            rand_int(s1, s2, 0, 3, idle_n);
            st := IDLE;
          elsif r_stall > 0 then
            rready  <= '0';
            r_stall := r_stall - 1;
          else
            rready <= '1';
          end if;
        end if;
      end if;
    end loop;
  end process;

  ------------------------------------------------------------------------------------------
  -- Interrupt sources: level sources stay high for a while, edge sources pulse.
  sources : process
    variable s1 : positive := 31 + SEED;
    variable s2 : positive := 17 + 5 * SEED;
    variable x  : integer;
  begin
    loop
      wait until rising_edge(clk);
      for i in 1 to NS loop
        rand_int(s1, s2, 0, 999, x);
        if mode(i) = 'E' then
          if src(i - 1) = '1' then
            if x < 500 then src(i - 1) <= '0'; end if;
          elsif x < 25 then
            src(i - 1) <= '1';
          end if;
        else
          if src(i - 1) = '1' then
            if x < 25 then src(i - 1) <= '0'; end if;
          elsif x < 20 then
            src(i - 1) <= '1';
          end if;
        end if;
      end loop;
    end loop;
  end process;

  ------------------------------------------------------------------------------------------
  -- Reset: at start, then twice in the run while a response is pending.
  reset_ctrl : process
  begin
    rst_n <= '0';
    for i in 1 to 3 loop
      wait until rising_edge(clk);
    end loop;
    rst_n <= '1';
    for r in 1 to 2 loop
      wait until rising_edge(clk) and writes_done >= r * TRANSACTIONS / 3;
      wait until rising_edge(clk) and ((bvalid = '1' and bready = '0') or (rvalid = '1' and rready = '0'));
      rst_n <= '0';
      wait until rising_edge(clk);
      wait until rising_edge(clk);
      rst_n <= '1';
      resets_done <= r;
    end loop;
    wait;
  end process;

  ------------------------------------------------------------------------------------------
  -- Cycle model (SPEC sections 4 and 5) and checks after every edge.
  model : process
    -- Controller state.
    variable pend, act, held, prev : word := (others => '0');
    variable prio : int_arr := (others => 0);
    variable en   : word_arr := (others => (others => '0'));
    variable thr  : tgt_int := (others => 0);
    -- reg_bank access state.
    variable aw_h     : boolean := false;
    variable aw_a     : std_logic_vector(ADDR_WIDTH - 1 downto 0);
    variable w_h      : boolean := false;
    variable w_d      : word;
    variable w_s      : std_logic_vector(3 downto 0);
    variable e_bvalid : std_logic := '0';
    variable e_bresp  : std_logic_vector(1 downto 0) := OKAY;
    variable e_rvalid : std_logic := '0';
    variable e_rdata  : word := (others => '0');
    variable e_rresp  : std_logic_vector(1 downto 0) := OKAY;
    -- Host-side events of reg_bank (wr_o, rd_o), taking effect at the next edge.
    variable hw_wr, hw_rd       : boolean := false;
    variable hw_wr_k, hw_rd_k   : integer := 0;
    variable hw_wr_d, hw_rd_d   : word;
    variable hw_wr_s            : std_logic_vector(3 downto 0);
    variable nx_wr, nx_rd       : boolean;
    variable nx_wr_k, nx_rd_k   : integer;

    variable s, claim, comp, rise, req, setv : word;
    variable aw_hs, w_hs, ar_hs, do_write : boolean;
    variable k, id, tt, cnt, maxp : integer;
    variable view_v   : word;
    variable e_irq    : std_logic_vector(NT - 1 downto 0);
    variable just_completed : word := (others => '0');
    variable b_stall, r_stall : natural := 0;

    -- Coverage.
    variable c_claim_nz   : tgt_int := (others => 0);
    variable c_claim_zero, c_tie, c_thr_mask : natural := 0;
    variable c_comp_ok, c_comp_ign, c_comp_badid : natural := 0;
    variable c_level_again, c_edge_held, c_edge_merged : natural := 0;
    variable c_collision, c_strb_partial, c_unm_rd, c_unm_wr : natural := 0;
    variable c_b_stall, c_r_stall, c_reset_pending : natural := 0;
    variable c_irq        : tgt_int := (others => 0);
    variable claimed      : word := (others => '0');

    procedure fail(msg : string) is
    begin
      report "irq_ctrl_tb: " & msg severity failure;
    end procedure;

    -- best(t) of the current model state: linear scan, lowest ID wins ties.
    impure function best(t : integer) return integer is
      variable bi, bpv : integer := 0;
    begin
      for i in 1 to NS loop
        if pend(i) = '1' and en(t)(i) = '1' and prio(i) > thr(t) and prio(i) > bpv then
          bi  := i;
          bpv := prio(i);
        end if;
      end loop;
      return bi;
    end function;

    -- Value read from register k (SPEC section 4 map).
    impure function reg_value(r : integer) return word is
      variable v : word := (others => '0');
      variable j, t : integer;
    begin
      if r = 0 then
        v := pend;
      elsif r = 1 then
        v := act;
      elsif r >= 2 and r <= 9 then
        j := r - 2;
        for b in 0 to 3 loop
          if 4 * j + b >= 1 and 4 * j + b <= NS then
            v(8 * b + 7 downto 8 * b) := std_logic_vector(to_unsigned(prio(4 * j + b), 8));
          end if;
        end loop;
      else
        t := (r - 10) / 3;
        case (r - 10) mod 3 is
          when 0      => v := en(t);
          when 1      => v(7 downto 0) := std_logic_vector(to_unsigned(thr(t), 8));
          when others => v(7 downto 0) := std_logic_vector(to_unsigned(best(t), 8));
        end case;
      end if;
      return v;
    end function;

  begin
    loop
      wait until rising_edge(clk);
      s := (others => '0');
      for i in 1 to NS loop
        s(i) := src(i - 1);
      end loop;

      if rst_n = '0' then
        if e_bvalid = '1' or e_rvalid = '1' then
          c_reset_pending := c_reset_pending + 1;
        end if;
        pend := (others => '0');
        act  := (others => '0');
        held := (others => '0');
        prio := (others => 0);
        en   := (others => (others => '0'));
        thr  := (others => 0);
        prev := s;
        aw_h := false;
        w_h  := false;
        e_bvalid := '0';
        e_rvalid := '0';
        hw_wr := false;
        hw_rd := false;
        just_completed := (others => '0');
        b_stall := 0;
        r_stall := 0;
      else
        ------------------------------------------------------------------------------------
        -- AXI handshakes at this edge (reg_bank SPEC section 4).
        aw_hs := awvalid = '1' and not aw_h and e_bvalid = '0';
        w_hs  := wvalid = '1' and not w_h and e_bvalid = '0';
        ar_hs := arvalid = '1' and e_rvalid = '0';
        do_write := aw_h and w_h;

        -- Read data: register value before this edge.
        nx_rd := false;
        if ar_hs then
          k := index_of(araddr);
          e_rvalid := '1';
          if k < NREG then
            e_rdata := reg_value(k);
            e_rresp := OKAY;
            nx_rd   := true;
            nx_rd_k := k;
            if k >= 12 and (k - 12) mod 3 = 0 then
              tt := (k - 12) / 3;
              if e_rdata = x"00000000" then
                c_claim_zero := c_claim_zero + 1;
              else
                c_claim_nz(tt) := c_claim_nz(tt) + 1;
              end if;
              -- Tie and threshold masking at the moment of the claim.
              maxp := prio(best(tt));
              cnt  := 0;
              for i in 1 to NS loop
                if pend(i) = '1' and en(tt)(i) = '1' then
                  if prio(i) > thr(tt) and prio(i) = maxp then cnt := cnt + 1; end if;
                  if prio(i) > 0 and prio(i) <= thr(tt) then c_thr_mask := c_thr_mask + 1; end if;
                end if;
              end loop;
              if cnt >= 2 and best(tt) /= 0 then c_tie := c_tie + 1; end if;
            end if;
          else
            e_rdata := (others => '0');
            e_rresp := SLVERR;
            c_unm_rd := c_unm_rd + 1;
          end if;
        elsif e_rvalid = '1' and rready = '1' then
          e_rvalid := '0';
        end if;

        -- Write performed at this edge: host event at the next edge.
        nx_wr := false;
        if do_write then
          k := index_of(aw_a);
          aw_h := false;
          w_h  := false;
          e_bvalid := '1';
          if k < NREG then
            e_bresp := OKAY;
            nx_wr   := true;
            nx_wr_k := k;
            if w_s /= "0000" and w_s /= "1111" and k >= 2 and not (k >= 12 and (k - 12) mod 3 = 0) then
              c_strb_partial := c_strb_partial + 1;
            end if;
          else
            e_bresp := SLVERR;
            c_unm_wr := c_unm_wr + 1;
          end if;
        elsif e_bvalid = '1' and bready = '1' then
          e_bvalid := '0';
        end if;

        ------------------------------------------------------------------------------------
        -- Controller state update (SPEC section 5), from the host events of the last cycle.
        claim := (others => '0');
        if hw_rd and hw_rd_k >= 12 and (hw_rd_k - 12) mod 3 = 0 then
          id := to_integer(unsigned(hw_rd_d(7 downto 0)));
          if id >= 1 and id <= NS then
            claim(id) := '1';
            claimed(id) := '1';
          end if;
        end if;
        comp := (others => '0');
        if hw_wr and hw_wr_k >= 12 and (hw_wr_k - 12) mod 3 = 0 and hw_wr_s(0) = '1' then
          tt := (hw_wr_k - 12) / 3;
          id := to_integer(unsigned(hw_wr_d(7 downto 0)));
          if id >= 1 and id <= NS and en(tt)(id) = '1' then
            comp(id) := '1';
            if act(id) = '1' then c_comp_ok := c_comp_ok + 1; end if;
          else
            c_comp_ign := c_comp_ign + 1;
            if id = 0 or id > NS then c_comp_badid := c_comp_badid + 1; end if;
          end if;
        end if;
        if claim /= x"00000000" and (comp and act) /= x"00000000" then
          c_collision := c_collision + 1;
        end if;

        rise := (others => '0');
        req  := (others => '0');
        for i in 1 to NS loop
          if mode(i) = 'E' then
            rise(i) := s(i) and not prev(i);
            req(i)  := rise(i) or held(i);
            if rise(i) = '1' and act(i) = '1' then c_edge_held := c_edge_held + 1; end if;
            if rise(i) = '1' and pend(i) = '1' then c_edge_merged := c_edge_merged + 1; end if;
          else
            req(i) := s(i);
          end if;
        end loop;
        setv := req and not pend and not act;
        for i in 1 to NS loop
          if setv(i) = '1' and just_completed(i) = '1' and mode(i) = 'L' then
            c_level_again := c_level_again + 1;
          end if;
        end loop;
        just_completed := comp and act;
        held := (held and not setv) or (rise and act);
        pend := setv or (pend and not claim);
        act  := claim or (act and not comp);
        prev := s;

        -- Configuration writes.
        if hw_wr then
          k := hw_wr_k;
          if k >= 2 and k <= 9 then
            for b in 0 to 3 loop
              id := 4 * (k - 2) + b;
              if id >= 1 and id <= NS and hw_wr_s(b) = '1' then
                prio(id) := to_integer(unsigned(hw_wr_d(8 * b + 7 downto 8 * b))) mod (PMAX_V + 1);
              end if;
            end loop;
          elsif k >= 10 and (k - 10) mod 3 = 0 then
            tt := (k - 10) / 3;
            for i in 1 to NS loop
              if hw_wr_s(i / 8) = '1' then
                en(tt)(i) := hw_wr_d(i);
              end if;
            end loop;
          elsif k >= 11 and (k - 11) mod 3 = 0 and hw_wr_s(0) = '1' then
            tt := (k - 11) / 3;
            thr(tt) := to_integer(unsigned(hw_wr_d(7 downto 0))) mod (PMAX_V + 1);
          end if;
        end if;

        -- Next host events.
        hw_wr   := nx_wr;
        hw_wr_k := nx_wr_k;
        hw_wr_d := w_d;
        hw_wr_s := w_s;
        hw_rd   := nx_rd;
        hw_rd_k := nx_rd_k;
        hw_rd_d := e_rdata;

        if aw_hs then aw_h := true; aw_a := awaddr; end if;
        if w_hs then w_h := true; w_d := wdata; w_s := wstrb; end if;

        -- Back-pressure lengths.
        if e_bvalid = '1' and bready = '0' and not do_write then
          b_stall := b_stall + 1;
          if b_stall = 6 then c_b_stall := c_b_stall + 1; end if;
        else
          b_stall := 0;
        end if;
        if e_rvalid = '1' and rready = '0' and not ar_hs then
          r_stall := r_stall + 1;
          if r_stall = 6 then c_r_stall := c_r_stall + 1; end if;
        else
          r_stall := 0;
        end if;
      end if;

      for t in 0 to NT - 1 loop
        e_irq(t) := bool_to_sl(best(t) /= 0);
        if e_irq(t) = '1' then c_irq(t) := c_irq(t) + 1; end if;
      end loop;
      m_active <= act;

      -- Checks, once every signal has settled after the edge.
      wait until falling_edge(clk);
      if awready /= (not bool_to_sl(aw_h) and not e_bvalid) then fail("s_axi_awready_o differs from the model"); end if;
      if wready /= (not bool_to_sl(w_h) and not e_bvalid) then fail("s_axi_wready_o differs from the model"); end if;
      if arready /= not e_rvalid then fail("s_axi_arready_o differs from the model"); end if;
      if bvalid /= e_bvalid then fail("s_axi_bvalid_o differs from the model"); end if;
      if e_bvalid = '1' and bresp /= e_bresp then fail("s_axi_bresp_o differs from the model"); end if;
      if rvalid /= e_rvalid then fail("s_axi_rvalid_o differs from the model"); end if;
      if e_rvalid = '1' and rdata /= e_rdata then
        fail("s_axi_rdata_o differs from the model at register " & integer'image(hw_rd_k));
      end if;
      if e_rvalid = '1' and rresp /= e_rresp then fail("s_axi_rresp_o differs from the model"); end if;
      if irq /= e_irq then fail("irq_o differs from the model"); end if;

      -- End of test.
      if writes_done >= TRANSACTIONS and reads_done >= TRANSACTIONS and resets_done = 2 then
        cnt := 0;
        for i in 1 to NS loop
          if claimed(i) = '1' then cnt := cnt + 1; end if;
        end loop;
        report "coverage: claims_nonzero_t0=" & integer'image(c_claim_nz(0))
          & " claims_zero=" & integer'image(c_claim_zero) & " sources_claimed=" & integer'image(cnt)
          & " tie=" & integer'image(c_tie) & " threshold_masked=" & integer'image(c_thr_mask)
          & " complete_ok=" & integer'image(c_comp_ok) & " complete_ignored=" & integer'image(c_comp_ign)
          & " complete_bad_id=" & integer'image(c_comp_badid)
          & " level_again=" & integer'image(c_level_again) & " edge_held=" & integer'image(c_edge_held)
          & " edge_merged=" & integer'image(c_edge_merged) & " claim_complete_same_edge=" & integer'image(c_collision)
          & " strb_partial=" & integer'image(c_strb_partial)
          & " unmapped_read=" & integer'image(c_unm_rd) & " unmapped_write=" & integer'image(c_unm_wr)
          & " B_stall=" & integer'image(c_b_stall) & " R_stall=" & integer'image(c_r_stall)
          & " reset_pending=" & integer'image(c_reset_pending) severity note;
        for t in 0 to NT - 1 loop
          if c_claim_nz(t) = 0 or c_irq(t) = 0 then
            fail("coverage: no interrupt or no non-zero claim on target " & integer'image(t));
          end if;
        end loop;
        if c_claim_zero = 0 then fail("coverage: no claim returning 0"); end if;
        if cnt /= NS then fail("coverage: a source was never claimed"); end if;
        if NS >= 2 and c_tie = 0 then fail("coverage: no priority tie at a claim"); end if;
        if c_thr_mask = 0 then fail("coverage: no source masked by the threshold at a claim"); end if;
        if c_comp_ok = 0 or c_comp_ign = 0 or c_comp_badid = 0 then fail("coverage: completions not all reached"); end if;
        if has_mode('L') and c_level_again = 0 then fail("coverage: no level source pending again after completion"); end if;
        if has_mode('E') and (c_edge_held = 0 or c_edge_merged = 0) then fail("coverage: edge held or merged not reached"); end if;
        if NS >= 2 and c_collision = 0 then fail("coverage: no claim and completion at the same edge"); end if;
        if c_strb_partial = 0 then fail("coverage: no partial byte strobes on a configuration write"); end if;
        if UNMAPPED and (c_unm_rd = 0 or c_unm_wr = 0) then fail("coverage: no unmapped access"); end if;
        if c_b_stall = 0 or c_r_stall = 0 then fail("coverage: no long B or R stall"); end if;
        if c_reset_pending = 0 then fail("coverage: no reset with a pending response"); end if;
        report "TEST PASSED" severity note;
        running <= false;
        wait;
      end if;
    end loop;
  end process;

end architecture sim;
