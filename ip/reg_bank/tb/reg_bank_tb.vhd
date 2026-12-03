-- reg_bank_tb: self-checking testbench of reg_bank (SPEC section 9).
--
-- Random AXI4-Lite write and read masters (random address/data order and delays, random
-- B and R back-pressure, unmapped addresses, byte strobes), a random hardware driver on
-- reg_i, two resets with a response pending, and a cycle model of SPEC sections 4 and 5
-- that checks every output after every clock edge. The model parses REG_ACCESS and
-- REG_RESET itself (no use of reg_bank_pkg). Coverage items fail the test if never reached.
-- Prints TEST PASSED when every check passed.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity reg_bank_tb is
  generic (
    ADDR_WIDTH   : integer := 8;
    NUM_REGS     : integer := 4;
    REG_ACCESS   : string  := "WWWW";
    REG_RESET    : string  := "";
    SEED         : integer := 1;
    TRANSACTIONS : integer := 600    -- writes and reads, each
  );
end entity reg_bank_tb;

architecture sim of reg_bank_tb is

  constant PERIOD : time := 10 ns;
  constant NR     : integer := NUM_REGS;
  constant OKAY   : std_logic_vector(1 downto 0) := "00";
  constant SLVERR : std_logic_vector(1 downto 0) := "10";

  ------------------------------------------------------------------------------------------
  -- Generic parsing, written independently of reg_bank_pkg.

  function acc(k : integer) return character is
  begin
    if k < 0 or k >= REG_ACCESS'length then
      return '?';
    elsif REG_ACCESS'ascending then
      return REG_ACCESS(REG_ACCESS'left + k);
    else
      return REG_ACCESS(REG_ACCESS'left - k);
    end if;
  end function;

  function has_access(c : character) return boolean is
  begin
    for k in 0 to NR - 1 loop
      if acc(k) = c then
        return true;
      end if;
    end loop;
    return false;
  end function;

  -- Shift the digits in from the left: the last digit read ends in bits 3..0.
  function tb_reset_value return std_logic_vector is
    variable v      : std_logic_vector(32 * NR - 1 downto 0) := (others => '0');
    variable digits : integer := 0;
    variable d      : integer;
    variable c      : character;
  begin
    if NR < 1 then
      return v;
    end if;
    for i in REG_RESET'range loop
      c := REG_RESET(i);
      case c is
        when '0' to '9' => d := character'pos(c) - character'pos('0');
        when 'A' to 'F' => d := character'pos(c) - character'pos('A') + 10;
        when 'a' to 'f' => d := character'pos(c) - character'pos('a') + 10;
        when others     => d := -1;
      end case;
      if d >= 0 then
        v := v(v'high - 4 downto 0) & std_logic_vector(to_unsigned(d, 4));
        digits := digits + 1;
      end if;
    end loop;
    if digits /= 8 * NR then
      return (v'range => '0');
    end if;
    return v;
  end function;

  constant RESET_V : std_logic_vector(32 * NR - 1 downto 0) := tb_reset_value;

  function bool_to_sl(b : boolean) return std_logic is
  begin
    if b then return '1'; else return '0'; end if;
  end function;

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
  constant UNMAPPED : boolean := SLOTS_N > NR;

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

  procedure rand_word(variable s1, s2 : inout positive; variable w : out std_logic_vector(31 downto 0)) is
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

  -- Random address: mostly mapped, about 10 % unmapped when the address space allows it,
  -- including the highest address.
  procedure pick_addr(variable s1, s2 : inout positive;
                      variable a : out std_logic_vector(ADDR_WIDTH - 1 downto 0)) is
    variable x, idx : integer;
  begin
    rand_int(s1, s2, 0, 99, x);
    if UNMAPPED and x < 8 then
      rand_int(s1, s2, NR, minimum(SLOTS_N - 1, NR + 15), idx);
      make_addr(s1, s2, idx, a);
    elsif UNMAPPED and x < 10 then
      a := (others => '1');
    else
      rand_int(s1, s2, 0, NR - 1, idx);
      make_addr(s1, s2, idx, a);
    end if;
  end procedure;

  -- Register index of an address, or NR when unmapped.
  function index_of(a : std_logic_vector) return integer is
    variable u : unsigned(a'length - 3 downto 0) := unsigned(a(a'high downto a'low + 2));
  begin
    for k in 0 to NR - 1 loop
      if u = to_unsigned(k, u'length) then
        return k;
      end if;
    end loop;
    return NR;
  end function;

  ------------------------------------------------------------------------------------------

  signal clk     : std_logic := '0';
  signal rst_n   : std_logic := '0';
  signal running : boolean := true;

  signal awvalid, awready, wvalid, wready, bvalid, bready : std_logic := '0';
  signal arvalid, arready, rvalid, rready                 : std_logic := '0';
  signal awaddr, araddr : std_logic_vector(ADDR_WIDTH - 1 downto 0) := (others => '0');
  signal awprot, arprot : std_logic_vector(2 downto 0) := "000";
  signal wdata, rdata   : std_logic_vector(31 downto 0) := (others => '0');
  signal wstrb          : std_logic_vector(3 downto 0) := (others => '0');
  signal bresp, rresp   : std_logic_vector(1 downto 0);

  signal reg_o, reg_i   : std_logic_vector(32 * NR - 1 downto 0) := (others => '0');
  signal wr_o, rd_o     : std_logic_vector(NR - 1 downto 0);
  signal wr_data        : std_logic_vector(31 downto 0);
  signal wr_strb        : std_logic_vector(3 downto 0);

  signal writes_done, reads_done : natural := 0;
  signal resets_done             : natural := 0;
  -- Address the write master is presenting, used by the read master to provoke collisions.
  signal w_addr_cur : std_logic_vector(ADDR_WIDTH - 1 downto 0) := (others => '0');

begin

  clk <= not clk after PERIOD / 2 when running;

  dut : entity work.reg_bank
    generic map (ADDR_WIDTH => ADDR_WIDTH, NUM_REGS => NUM_REGS,
                 REG_ACCESS => REG_ACCESS, REG_RESET => REG_RESET)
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
      reg_o => reg_o, reg_i => reg_i, wr_o => wr_o, wr_data_o => wr_data, wr_strb_o => wr_strb,
      rd_o => rd_o);

  ------------------------------------------------------------------------------------------
  -- Write master.
  write_master : process
    type state_t is (IDLE, ACTIVE, RESP);
    variable st          : state_t := IDLE;
    variable s1          : positive := 11 + SEED;
    variable s2          : positive := 7 + 3 * SEED;
    variable idle_n      : integer := 2;
    variable aw_delay    : integer;
    variable w_delay     : integer;
    variable aw_done     : boolean;
    variable w_done      : boolean;
    variable b_stall     : integer;
    variable x, order    : integer;
    variable a           : std_logic_vector(ADDR_WIDTH - 1 downto 0);
    variable d           : std_logic_vector(31 downto 0);
    variable count       : natural := 0;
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
            pick_addr(s1, s2, a);
            awaddr     <= a;
            w_addr_cur <= a;
            rand_int(s1, s2, 0, 7, x);
            awprot <= std_logic_vector(to_unsigned(x, 3));
            rand_word(s1, s2, d);
            wdata <= d;
            rand_int(s1, s2, 0, 9, x);
            if x < 3 then
              wstrb <= "1111";
            elsif x = 3 then
              wstrb <= "0000";
            else
              rand_int(s1, s2, 0, 15, x);
              wstrb <= std_logic_vector(to_unsigned(x, 4));
            end if;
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
          -- After a handshake the master may change the bus: drive junk, the slave must
          -- use the values it captured.
          if awvalid = '1' and awready = '1' then
            aw_done := true;
            awvalid <= '0';
            pick_addr(s1, s2, a);
            awaddr <= a;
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
            if x < 15 then
              rand_int(s1, s2, 6, 12, b_stall);
            else
              rand_int(s1, s2, 0, 2, b_stall);
            end if;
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
  -- Read master.
  read_master : process
    type state_t is (IDLE, ACTIVE, RESP);
    variable st      : state_t := IDLE;
    variable s1      : positive := 23 + SEED;
    variable s2      : positive := 5 + 7 * SEED;
    variable idle_n  : integer := 3;
    variable r_stall : integer;
    variable x       : integer;
    variable a       : std_logic_vector(ADDR_WIDTH - 1 downto 0);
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
            if x < 25 then
              a := w_addr_cur;        -- same register as the write in progress
            else
              pick_addr(s1, s2, a);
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
            pick_addr(s1, s2, a);
            araddr <= a;              -- junk after the handshake
            rand_int(s1, s2, 0, 99, x);
            if x < 15 then
              rand_int(s1, s2, 6, 12, r_stall);
            else
              rand_int(s1, s2, 0, 2, r_stall);
            end if;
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
  -- Hardware side: random values on reg_i (R values, C sets, junk on W registers).
  hw_driver : process
    variable s1 : positive := 31 + SEED;
    variable s2 : positive := 17 + 5 * SEED;
    variable x  : integer;
    variable w1, w2 : std_logic_vector(31 downto 0);
  begin
    loop
      wait until rising_edge(clk);
      for k in 0 to NR - 1 loop
        rand_int(s1, s2, 0, 99, x);
        if acc(k) = 'C' then
          if x < 12 then
            rand_word(s1, s2, w1);
            rand_word(s1, s2, w2);
            reg_i(32 * k + 31 downto 32 * k) <= w1 and w2;
          else
            reg_i(32 * k + 31 downto 32 * k) <= (others => '0');
          end if;
        elsif x < 20 then
          rand_word(s1, s2, w1);
          reg_i(32 * k + 31 downto 32 * k) <= w1;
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
      -- A response not accepted at this edge is still pending at the next one, where the
      -- reset is applied.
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
    variable m        : std_logic_vector(32 * NR - 1 downto 0) := RESET_V;
    variable aw_h     : boolean := false;
    variable aw_a     : std_logic_vector(ADDR_WIDTH - 1 downto 0);
    variable w_h      : boolean := false;
    variable w_d      : std_logic_vector(31 downto 0);
    variable w_s      : std_logic_vector(3 downto 0);
    variable e_bvalid : std_logic := '0';
    variable e_bresp  : std_logic_vector(1 downto 0) := OKAY;
    variable e_rvalid : std_logic := '0';
    variable e_rdata  : std_logic_vector(31 downto 0) := (others => '0');
    variable e_rresp  : std_logic_vector(1 downto 0) := OKAY;
    variable e_wr     : std_logic_vector(NR - 1 downto 0) := (others => '0');
    variable e_rd     : std_logic_vector(NR - 1 downto 0) := (others => '0');
    variable e_wdata  : std_logic_vector(31 downto 0) := (others => '0');
    variable e_wstrb  : std_logic_vector(3 downto 0) := (others => '0');
    variable e_view   : std_logic_vector(32 * NR - 1 downto 0);

    variable aw_hs, w_hs, ar_hs, do_write : boolean;
    variable a        : std_logic_vector(ADDR_WIDTH - 1 downto 0);
    variable d        : std_logic_vector(31 downto 0);
    variable s        : std_logic_vector(3 downto 0);
    variable lanes    : std_logic_vector(31 downto 0);
    variable clr      : std_logic_vector(31 downto 0);
    variable view_pre : std_logic_vector(32 * NR - 1 downto 0);
    variable ri       : std_logic_vector(32 * NR - 1 downto 0);
    variable wi, ri_k : integer;
    variable b_stall, r_stall : natural := 0;

    -- Coverage.
    variable c_aw_first, c_w_first, c_same     : natural := 0;
    variable c_strb_partial, c_strb_zero       : natural := 0;
    variable c_rd_w, c_rd_r, c_rd_c            : natural := 0;
    variable c_wr_r, c_c_collision             : natural := 0;
    variable c_unm_rd, c_unm_wr                : natural := 0;
    variable c_b_stall, c_r_stall              : natural := 0;
    variable c_rw_collision, c_reset_pending   : natural := 0;
    variable wr_hit, rd_hit : std_logic_vector(NR - 1 downto 0) := (others => '0');
    variable aw_first_pending, w_first_pending : boolean := false;

    procedure fail(msg : string) is
    begin
      report "reg_bank_tb: " & msg severity failure;
    end procedure;

    function view_of(regs, inp : std_logic_vector) return std_logic_vector is
      variable v : std_logic_vector(regs'range) := regs;
    begin
      for k in 0 to NR - 1 loop
        if acc(k) = 'R' then
          v(32 * k + 31 downto 32 * k) := inp(32 * k + 31 downto 32 * k);
        end if;
      end loop;
      return v;
    end function;

  begin
    loop
      wait until rising_edge(clk);
      ri := reg_i;

      if rst_n = '0' then
        if e_bvalid = '1' or e_rvalid = '1' then
          c_reset_pending := c_reset_pending + 1;
        end if;
        m        := RESET_V;
        aw_h     := false;
        w_h      := false;
        e_bvalid := '0';
        e_rvalid := '0';
        e_wr     := (others => '0');
        e_rd     := (others => '0');
        b_stall  := 0;
        r_stall  := 0;
        aw_first_pending := false;
        w_first_pending  := false;
      else
        aw_hs := awvalid = '1' and not aw_h and e_bvalid = '0';
        w_hs  := wvalid = '1' and not w_h and e_bvalid = '0';
        ar_hs := arvalid = '1' and e_rvalid = '0';

        -- Order of address and data.
        if aw_hs and w_hs then
          c_same := c_same + 1;
        end if;
        if aw_hs and not w_hs and not w_h then
          aw_first_pending := true;
        end if;
        if w_hs and not aw_hs and not aw_h then
          w_first_pending := true;
        end if;

        if aw_hs then a := awaddr; else a := aw_a; end if;
        if w_hs then d := wdata; s := wstrb; else d := w_d; s := w_s; end if;
        do_write := (aw_h or aw_hs) and (w_h or w_hs);
        if do_write then
          wi := index_of(a);
          if aw_first_pending then c_aw_first := c_aw_first + 1; end if;
          if w_first_pending then c_w_first := c_w_first + 1; end if;
          aw_first_pending := false;
          w_first_pending  := false;
        else
          wi := NR;
        end if;
        for b in 0 to 3 loop
          lanes(8 * b + 7 downto 8 * b) := (others => s(b));
        end loop;

        view_pre := view_of(m, ri);
        e_wr := (others => '0');
        e_rd := (others => '0');

        -- Read channel.
        if ar_hs then
          ri_k := index_of(araddr);
          e_rvalid := '1';
          if ri_k < NR then
            e_rdata := view_pre(32 * ri_k + 31 downto 32 * ri_k);
            e_rresp := OKAY;
            e_rd(ri_k) := '1';
            rd_hit(ri_k) := '1';
            case acc(ri_k) is
              when 'W'    => c_rd_w := c_rd_w + 1;
              when 'R'    => c_rd_r := c_rd_r + 1;
              when others => c_rd_c := c_rd_c + 1;
            end case;
            if ri_k = wi then
              c_rw_collision := c_rw_collision + 1;
            end if;
          else
            e_rdata := (others => '0');
            e_rresp := SLVERR;
            c_unm_rd := c_unm_rd + 1;
          end if;
        elsif e_rvalid = '1' and rready = '1' then
          e_rvalid := '0';
        end if;

        -- Register array.
        for k in 0 to NR - 1 loop
          if acc(k) = 'C' then
            if wi = k then clr := d and lanes; else clr := (others => '0'); end if;
            if (clr and ri(32 * k + 31 downto 32 * k)) /= x"00000000" then
              c_c_collision := c_c_collision + 1;
            end if;
            m(32 * k + 31 downto 32 * k) :=
              (m(32 * k + 31 downto 32 * k) and not clr) or ri(32 * k + 31 downto 32 * k);
          elsif acc(k) = 'W' and wi = k then
            m(32 * k + 31 downto 32 * k) :=
              (m(32 * k + 31 downto 32 * k) and not lanes) or (d and lanes);
          end if;
        end loop;

        -- Write channel.
        if do_write then
          aw_h     := false;
          w_h      := false;
          e_bvalid := '1';
          if wi < NR then
            e_bresp     := OKAY;
            e_wr(wi)    := '1';
            e_wdata     := d;
            e_wstrb     := s;
            wr_hit(wi)  := '1';
            if acc(wi) = 'R' then c_wr_r := c_wr_r + 1; end if;
            if s = "0000" then
              c_strb_zero := c_strb_zero + 1;
            elsif s /= "1111" then
              c_strb_partial := c_strb_partial + 1;
            end if;
          else
            e_bresp  := SLVERR;
            c_unm_wr := c_unm_wr + 1;
          end if;
        else
          if aw_hs then aw_h := true; aw_a := awaddr; end if;
          if w_hs then w_h := true; w_d := wdata; w_s := wstrb; end if;
          if e_bvalid = '1' and bready = '1' then
            e_bvalid := '0';
          end if;
        end if;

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

      -- Checks, once every signal has settled after the edge.
      wait until falling_edge(clk);
      e_view := view_of(m, reg_i);
      if awready /= (not bool_to_sl(aw_h) and not e_bvalid) then fail("s_axi_awready_o differs from the model"); end if;
      if wready /= (not bool_to_sl(w_h) and not e_bvalid) then fail("s_axi_wready_o differs from the model"); end if;
      if arready /= not e_rvalid then fail("s_axi_arready_o differs from the model"); end if;
      if bvalid /= e_bvalid then fail("s_axi_bvalid_o differs from the model"); end if;
      if e_bvalid = '1' and bresp /= e_bresp then fail("s_axi_bresp_o differs from the model"); end if;
      if rvalid /= e_rvalid then fail("s_axi_rvalid_o differs from the model"); end if;
      if e_rvalid = '1' and rdata /= e_rdata then fail("s_axi_rdata_o differs from the model"); end if;
      if e_rvalid = '1' and rresp /= e_rresp then fail("s_axi_rresp_o differs from the model"); end if;
      if wr_o /= e_wr then fail("wr_o differs from the model"); end if;
      if rd_o /= e_rd then fail("rd_o differs from the model"); end if;
      if e_wr /= (e_wr'range => '0') and (wr_data /= e_wdata or wr_strb /= e_wstrb) then
        fail("wr_data_o or wr_strb_o differs from the model");
      end if;
      if reg_o /= e_view then fail("reg_o differs from the model"); end if;

      -- End of test.
      if writes_done >= TRANSACTIONS and reads_done >= TRANSACTIONS and resets_done = 2 then
        report "coverage: aw_first=" & integer'image(c_aw_first) & " w_first=" & integer'image(c_w_first)
          & " same_cycle=" & integer'image(c_same) & " strb_partial=" & integer'image(c_strb_partial)
          & " strb_zero=" & integer'image(c_strb_zero) & " read_W=" & integer'image(c_rd_w)
          & " read_R=" & integer'image(c_rd_r) & " read_C=" & integer'image(c_rd_c)
          & " write_R=" & integer'image(c_wr_r) & " C_set_clear=" & integer'image(c_c_collision)
          & " unmapped_read=" & integer'image(c_unm_rd) & " unmapped_write=" & integer'image(c_unm_wr)
          & " B_stall=" & integer'image(c_b_stall) & " R_stall=" & integer'image(c_r_stall)
          & " read_write_same_reg=" & integer'image(c_rw_collision)
          & " reset_pending=" & integer'image(c_reset_pending) severity note;
        if c_aw_first = 0 or c_w_first = 0 or c_same = 0 then fail("coverage: write orders not all reached"); end if;
        if c_strb_partial = 0 or c_strb_zero = 0 then fail("coverage: byte strobes not reached"); end if;
        if has_access('W') and c_rd_w = 0 then fail("coverage: no read of a W register"); end if;
        if has_access('R') and (c_rd_r = 0 or c_wr_r = 0) then fail("coverage: no read or write of an R register"); end if;
        if has_access('C') and (c_rd_c = 0 or c_c_collision = 0) then fail("coverage: no C read or set-clear collision"); end if;
        if UNMAPPED and (c_unm_rd = 0 or c_unm_wr = 0) then fail("coverage: no unmapped access"); end if;
        if c_b_stall = 0 or c_r_stall = 0 then fail("coverage: no long B or R stall"); end if;
        if c_rw_collision = 0 then fail("coverage: no read and write of the same register at one edge"); end if;
        if c_reset_pending = 0 then fail("coverage: no reset with a pending response"); end if;
        if wr_hit /= (wr_hit'range => '1') or rd_hit /= (rd_hit'range => '1') then
          fail("coverage: a register was never written or never read");
        end if;
        report "TEST PASSED" severity note;
        running <= false;
        wait;
      end if;
    end loop;
  end process;

end architecture sim;
