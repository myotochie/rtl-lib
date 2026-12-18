-- timer_pwm_tb: self-checking testbench of timer_pwm (SPEC section 9).
--
-- Random phase: a random AXI4-Lite write master that acts as a driver (control, prescalers,
-- mtime close to a carry, mtimecmp close to mtime, MSIP, periods and duties around the
-- interesting values, writes to missing registers, unmapped addresses), a random read master,
-- and two resets with a response pending.
-- Directed phase: the RISC-V HI, LO, HI read of mtime across a carry and across the 64-bit
-- wrap, the RISC-V mtimecmp update sequence on each hart with a monitor of spurious
-- interrupts, a timer interrupt raised by counting and cleared by a write, and a PWM
-- measurement that counts the period and the active time of every channel without the model.
-- A cycle model of SPEC sections 4 and 5 (including the reg_bank access timing), written
-- without timer_pwm_pkg, checks every AXI response, every read value and every output after
-- every clock edge, in both phases. Coverage items fail the test if never reached.
-- Prints TEST PASSED when every check passed.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity timer_pwm_tb is
  generic (
    NUM_HART     : integer := 1;
    NUM_PWM      : integer := 4;
    PWM_WIDTH    : integer := 16;
    ADDR_WIDTH   : integer := 8;
    SEED         : integer := 1;
    TRANSACTIONS : integer := 2000   -- random writes and reads, each
  );
end entity timer_pwm_tb;

architecture sim of timer_pwm_tb is

  constant PERIOD : time := 10 ns;
  constant NH     : integer := NUM_HART;
  constant NP     : integer := NUM_PWM;
  constant NREG   : integer := 40;
  constant OKAY   : std_logic_vector(1 downto 0) := "00";
  constant SLVERR : std_logic_vector(1 downto 0) := "10";

  -- Register indexes (SPEC section 4), written independently of timer_pwm_pkg.
  constant R_CTRL   : integer := 0;
  constant R_TPRESC : integer := 1;
  constant R_MT_LO  : integer := 2;
  constant R_MT_HI  : integer := 3;
  constant R_MTIP   : integer := 4;
  constant R_PPRESC : integer := 5;
  constant R_PERIOD : integer := 6;
  constant R_RSVD   : integer := 7;

  function r_msip(h : integer) return integer is begin return 8 + h; end function;
  function r_cmp_lo(h : integer) return integer is begin return 16 + 2 * h; end function;
  function r_cmp_hi(h : integer) return integer is begin return 17 + 2 * h; end function;
  function r_duty(c : integer) return integer is begin return 32 + c; end function;

  subtype word is std_logic_vector(31 downto 0);
  subtype u64  is unsigned(63 downto 0);
  subtype u32  is unsigned(31 downto 0);
  type u64_arr is array (0 to 7) of u64;
  type u32_arr is array (0 to 7) of u32;
  type nat_arr is array (0 to 7) of natural;

  function pwm_mask return u32 is
    variable m : u32 := (others => '0');
  begin
    for i in 0 to minimum(PWM_WIDTH, 32) - 1 loop
      m(i) := '1';
    end loop;
    return m;
  end function;

  constant PMASK : u32 := pwm_mask;
  constant PMAX_I : integer := 2 ** minimum(maximum(PWM_WIDTH, 1), 30) - 1;   -- largest value used by the directed phase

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

  constant SLOTS_N : integer := slots;

  function merge(old, data : word; strb : std_logic_vector(3 downto 0)) return word is
    variable v : word := old;
  begin
    for b in 0 to 3 loop
      if strb(b) = '1' then
        v(8 * b + 7 downto 8 * b) := data(8 * b + 7 downto 8 * b);
      end if;
    end loop;
    return v;
  end function;

  function to_sl(b : boolean) return std_logic is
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

  -- A value of the PWM field with random bits above PWM_WIDTH (WARL check).
  procedure pwm_value(variable s1, s2 : inout positive; v : u32; variable w : out word) is
    variable r : word;
  begin
    rand_word(s1, s2, r);
    w := std_logic_vector(v and PMASK) or (r and not std_logic_vector(PMASK));
  end procedure;

  ------------------------------------------------------------------------------------------

  signal clk     : std_logic := '0';
  signal rst_n   : std_logic := '0';
  signal running : boolean := true;

  -- Bus seen by the DUT and the model: the random masters in phase 0, the directed process after.
  signal phase : integer := 0;
  signal awvalid, awready, wvalid, wready, bvalid, bready : std_logic;
  signal arvalid, arready, rvalid, rready                 : std_logic;
  signal awaddr, araddr : std_logic_vector(ADDR_WIDTH - 1 downto 0);
  signal awprot, arprot : std_logic_vector(2 downto 0);
  signal wdata, rdata   : word;
  signal wstrb          : std_logic_vector(3 downto 0);
  signal bresp, rresp   : std_logic_vector(1 downto 0);

  signal rm_awvalid, rm_wvalid, rm_bready, rm_arvalid, rm_rready : std_logic := '0';
  signal rm_awaddr, rm_araddr : std_logic_vector(ADDR_WIDTH - 1 downto 0) := (others => '0');
  signal rm_awprot, rm_arprot : std_logic_vector(2 downto 0) := "000";
  signal rm_wdata             : word := (others => '0');
  signal rm_wstrb             : std_logic_vector(3 downto 0) := "1111";
  signal dm_awvalid, dm_wvalid, dm_bready, dm_arvalid, dm_rready : std_logic := '0';
  signal dm_awaddr, dm_araddr : std_logic_vector(ADDR_WIDTH - 1 downto 0) := (others => '0');
  signal dm_wdata             : word := (others => '0');
  signal dm_wstrb             : std_logic_vector(3 downto 0) := "1111";

  signal irq_timer, irq_soft : std_logic_vector(NH - 1 downto 0);
  signal pwm                 : std_logic_vector(NP - 1 downto 0);
  signal pwm_wrap            : std_logic;

  signal writes_done, reads_done : natural := 0;
  signal resets_done             : natural := 0;
  signal m_mtime  : u64 := (others => '0');    -- model values, for the random driver
  signal m_period : u32 := (others => '0');

  -- Directed phase.
  signal dir_done   : boolean := false;
  signal mon_en     : boolean := false;
  signal mon_h      : integer := 0;
  signal d_retry    : natural := 0;
  signal d_attempts : natural := 0;
  signal d_cmp_seq  : nat_arr := (others => 0);
  signal d_measured : nat_arr := (others => 0);

begin

  clk <= not clk after PERIOD / 2 when running;

  awvalid <= rm_awvalid when phase = 0 else dm_awvalid;
  awaddr  <= rm_awaddr  when phase = 0 else dm_awaddr;
  awprot  <= rm_awprot  when phase = 0 else "000";
  wvalid  <= rm_wvalid  when phase = 0 else dm_wvalid;
  wdata   <= rm_wdata   when phase = 0 else dm_wdata;
  wstrb   <= rm_wstrb   when phase = 0 else dm_wstrb;
  bready  <= rm_bready  when phase = 0 else dm_bready;
  arvalid <= rm_arvalid when phase = 0 else dm_arvalid;
  araddr  <= rm_araddr  when phase = 0 else dm_araddr;
  arprot  <= rm_arprot  when phase = 0 else "000";
  rready  <= rm_rready  when phase = 0 else dm_rready;

  dut : entity work.timer_pwm
    generic map (NUM_HART => NUM_HART, NUM_PWM => NUM_PWM, PWM_WIDTH => PWM_WIDTH,
                 ADDR_WIDTH => ADDR_WIDTH)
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
      irq_timer_o => irq_timer, irq_soft_o => irq_soft, pwm_o => pwm, pwm_wrap_o => pwm_wrap);

  ------------------------------------------------------------------------------------------
  -- Random write master: a driver with random bus timing.
  write_master : process
    type state_t is (IDLE, ACTIVE, RESP);
    variable st       : state_t := IDLE;
    variable s1       : positive := 11 + SEED;
    variable s2       : positive := 7 + 3 * SEED;
    variable idle_n   : integer := 2;
    variable aw_delay, w_delay, b_stall : integer;
    variable aw_done, w_done : boolean;
    variable x, y, z, order, h : integer;
    variable a        : std_logic_vector(ADDR_WIDTH - 1 downto 0);
    variable d, r     : word;
    variable t64      : u64;
    variable v        : u32;
    variable count    : natural := 0;
  begin
    loop
      wait until rising_edge(clk);
      if rst_n = '0' then
        st := IDLE;
        rm_awvalid <= '0';
        rm_wvalid  <= '0';
        rm_bready  <= '0';
        idle_n     := 1;
      else
        if st = IDLE then
          if idle_n > 0 then
            idle_n := idle_n - 1;
          elsif count < TRANSACTIONS then
            rand_int(s1, s2, 0, 9, y);
            if y < 8 then rm_wstrb <= "1111"; else rand_int(s1, s2, 0, 15, y); rm_wstrb <= std_logic_vector(to_unsigned(y, 4)); end if;
            rand_word(s1, s2, d);
            rand_int(s1, s2, 0, 99, x);
            if x < 8 then
              -- CTRL: time and PWM mostly enabled, hold sometimes, random polarities.
              rand_int(s1, s2, 0, 99, y); d(0) := to_sl(y < 90);
              rand_int(s1, s2, 0, 99, y); d(1) := to_sl(y < 85);
              rand_int(s1, s2, 0, 99, y); d(2) := to_sl(y < 20);
              make_addr(s1, s2, R_CTRL, a);
            elsif x < 13 then
              -- TIME_PRESC: 0 or small most of the time.
              rand_int(s1, s2, 0, 99, y);
              if y < 50 then d(15 downto 0) := (others => '0');
              elsif y < 85 then rand_int(s1, s2, 1, 6, z); d(15 downto 0) := std_logic_vector(to_unsigned(z, 16));
              end if;
              make_addr(s1, s2, R_TPRESC, a);
            elsif x < 23 then
              -- mtime: low half close to a carry, high half at its maximum or unchanged.
              rand_int(s1, s2, 0, 1, y);
              rand_int(s1, s2, 0, 99, z);
              if y = 0 then
                if z < 60 then rand_int(s1, s2, 0, 300, z); d := std_logic_vector(x"FFFFFFFF" - to_unsigned(z, 32)); end if;
                make_addr(s1, s2, R_MT_LO, a);
              else
                if z < 30 then d := (others => '1');
                elsif z < 60 then d := std_logic_vector(m_mtime(63 downto 32));
                end if;
                make_addr(s1, s2, R_MT_HI, a);
              end if;
            elsif x < 26 then
              -- MTIP and the reserved register (read-only).
              rand_int(s1, s2, 0, 1, y);
              if y = 0 then make_addr(s1, s2, R_MTIP, a); else make_addr(s1, s2, R_RSVD, a); end if;
            elsif x < 30 then
              -- PWM_PRESC: 0 or small most of the time.
              rand_int(s1, s2, 0, 99, y);
              if y < 60 then d(15 downto 0) := (others => '0');
              elsif y < 90 then rand_int(s1, s2, 1, 3, z); d(15 downto 0) := std_logic_vector(to_unsigned(z, 16));
              end if;
              make_addr(s1, s2, R_PPRESC, a);
            elsif x < 38 then
              -- PWM_PERIOD: short most of the time.
              rand_int(s1, s2, 0, 99, y);
              if y < 70 then
                rand_int(s1, s2, 0, 12, z);
                v := to_unsigned(z, 32) and PMASK;
              else
                v := unsigned(d);
              end if;
              pwm_value(s1, s2, v, d);
              make_addr(s1, s2, R_PERIOD, a);
            elsif x < 45 then
              -- MSIP_h, including missing harts.
              rand_int(s1, s2, 0, 7, h);
              make_addr(s1, s2, r_msip(h), a);
            elsif x < 70 then
              -- mtimecmp: close to mtime, at its maximum, or random.
              rand_int(s1, s2, 0, 99, y);
              if y < 90 then rand_int(s1, s2, 0, NH - 1, h); else rand_int(s1, s2, 0, 7, h); end if;
              rand_int(s1, s2, 0, 99, y);
              if y < 50 then
                rand_int(s1, s2, 0, 180, z);
                t64 := m_mtime + to_unsigned(z, 64) - 30;
              elsif y < 75 then
                t64 := (others => '1');
              else
                rand_word(s1, s2, r);
                t64 := unsigned(r) & unsigned(d);
              end if;
              rand_int(s1, s2, 0, 1, y);
              if y = 0 then
                d := std_logic_vector(t64(31 downto 0));
                make_addr(s1, s2, r_cmp_lo(h), a);
              else
                d := std_logic_vector(t64(63 downto 32));
                make_addr(s1, s2, r_cmp_hi(h), a);
              end if;
            elsif x < 88 then
              -- PWM_DUTY_c: 0, above the period, or within the period.
              rand_int(s1, s2, 0, 99, y);
              if y < 90 then rand_int(s1, s2, 0, NP - 1, h); else rand_int(s1, s2, 0, 7, h); end if;
              rand_int(s1, s2, 0, 99, y);
              if y < 25 then
                v := (others => '0');
              elsif y < 50 then
                rand_int(s1, s2, 1, 3, z);
                if m_period >= PMASK - to_unsigned(z, 32) then v := PMASK; else v := m_period + to_unsigned(z, 32); end if;
              else
                rand_int(s1, s2, 0, minimum(to_integer(m_period(19 downto 0)), 100000), z);
                v := to_unsigned(z, 32);
              end if;
              pwm_value(s1, s2, v, d);
              make_addr(s1, s2, r_duty(h), a);
            elsif x < 94 then
              rand_int(s1, s2, 0, NREG - 1, y);
              make_addr(s1, s2, y, a);
            else
              unmapped_addr(s1, s2, a);
            end if;
            rm_awaddr <= a;
            rm_wdata  <= d;
            rand_int(s1, s2, 0, 7, x);
            rm_awprot <= std_logic_vector(to_unsigned(x, 3));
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
          if rm_awvalid = '1' and awready = '1' then
            aw_done := true;
            rm_awvalid <= '0';
            rand_word(s1, s2, d);
            rm_awaddr <= d(ADDR_WIDTH - 1 downto 0);      -- junk after the handshake
          end if;
          if rm_wvalid = '1' and wready = '1' then
            w_done := true;
            rm_wvalid <= '0';
            rand_word(s1, s2, d);
            rm_wdata <= d;
            rand_int(s1, s2, 0, 15, x);
            rm_wstrb <= std_logic_vector(to_unsigned(x, 4));
          end if;
          if not aw_done and rm_awvalid = '0' then
            if aw_delay = 0 then rm_awvalid <= '1'; else aw_delay := aw_delay - 1; end if;
          end if;
          if not w_done and rm_wvalid = '0' then
            if w_delay = 0 then rm_wvalid <= '1'; else w_delay := w_delay - 1; end if;
          end if;
          if aw_done and w_done then
            rand_int(s1, s2, 0, 99, x);
            if x < 10 then rand_int(s1, s2, 6, 12, b_stall); else rand_int(s1, s2, 0, 2, b_stall); end if;
            st := RESP;
          end if;
        elsif st = RESP then
          if bvalid = '1' and rm_bready = '1' then
            rm_bready <= '0';
            count := count + 1;
            writes_done <= count;
            rand_int(s1, s2, 0, 3, idle_n);
            st := IDLE;
          elsif b_stall > 0 then
            rm_bready <= '0';
            b_stall := b_stall - 1;
          else
            rm_bready <= '1';
          end if;
        end if;
      end if;
    end loop;
  end process;

  ------------------------------------------------------------------------------------------
  -- Random read master: mostly mtime and MTIP.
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
        rm_arvalid <= '0';
        rm_rready  <= '0';
        idle_n     := 1;
      else
        if st = IDLE then
          if idle_n > 0 then
            idle_n := idle_n - 1;
          elsif count < TRANSACTIONS then
            rand_int(s1, s2, 0, 99, x);
            if x < 30 then
              rand_int(s1, s2, R_MT_LO, R_MT_HI, y);
              make_addr(s1, s2, y, a);
            elsif x < 40 then
              make_addr(s1, s2, R_MTIP, a);
            elsif x < 95 then
              rand_int(s1, s2, 0, NREG - 1, y);
              make_addr(s1, s2, y, a);
            else
              unmapped_addr(s1, s2, a);
            end if;
            rm_araddr <= a;
            rand_int(s1, s2, 0, 7, x);
            rm_arprot  <= std_logic_vector(to_unsigned(x, 3));
            rm_arvalid <= '1';
            st := ACTIVE;
          end if;
        elsif st = ACTIVE then
          if rm_arvalid = '1' and arready = '1' then
            rm_arvalid <= '0';
            rand_word(s1, s2, d);
            rm_araddr <= d(ADDR_WIDTH - 1 downto 0);      -- junk after the handshake
            rand_int(s1, s2, 0, 99, x);
            if x < 10 then rand_int(s1, s2, 6, 12, r_stall); else rand_int(s1, s2, 0, 2, r_stall); end if;
            st := RESP;
          end if;
        end if;
        if st = RESP then
          if rvalid = '1' and rm_rready = '1' then
            rm_rready <= '0';
            count := count + 1;
            reads_done <= count;
            rand_int(s1, s2, 0, 3, idle_n);
            st := IDLE;
          elsif r_stall > 0 then
            rm_rready <= '0';
            r_stall := r_stall - 1;
          else
            rm_rready <= '1';
          end if;
        end if;
      end if;
    end loop;
  end process;

  ------------------------------------------------------------------------------------------
  -- Reset: at start, then twice in the random phase while a response is pending.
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
  -- Directed phase (SPEC section 9): RISC-V sequences and an independent PWM measurement.
  -- These checks use the DUT outputs and the read data only, not the model.
  directed : process
    variable d, hi1, hi2, lo : word;
    variable start, v        : u64;
    variable x               : u32;
    variable retries, attempts : natural := 0;
    variable cmp_seq, measured : nat_arr := (others => 0);
    variable n, p, per       : integer;
    variable act             : nat_arr;
    variable duty            : u32_arr;
    variable pol             : std_logic_vector(7 downto 0);
    variable ctrl            : word;

    procedure fail(msg : string) is
    begin
      report "timer_pwm_tb: " & msg severity failure;
    end procedure;

    function addr(idx : integer) return std_logic_vector is
    begin
      return std_logic_vector(to_unsigned(4 * idx, ADDR_WIDTH));
    end function;

    procedure axi_write(idx : integer; data : word) is
      variable aw_ok, w_ok : boolean := false;
    begin
      dm_awaddr  <= addr(idx);
      dm_wdata   <= data;
      dm_wstrb   <= "1111";
      dm_awvalid <= '1';
      dm_wvalid  <= '1';
      dm_bready  <= '1';
      loop
        wait until rising_edge(clk);
        if dm_awvalid = '1' and awready = '1' then dm_awvalid <= '0'; aw_ok := true; end if;
        if dm_wvalid = '1' and wready = '1' then dm_wvalid <= '0'; w_ok := true; end if;
        exit when aw_ok and w_ok;
      end loop;
      loop
        wait until rising_edge(clk);
        exit when bvalid = '1';
      end loop;
      dm_bready <= '0';
      if bresp /= OKAY then fail("directed write answered with an error"); end if;
    end procedure;

    procedure axi_read(idx : integer; variable data : out word) is
    begin
      dm_araddr  <= addr(idx);
      dm_arvalid <= '1';
      dm_rready  <= '1';
      loop
        wait until rising_edge(clk);
        if dm_arvalid = '1' and arready = '1' then
          dm_arvalid <= '0';
        elsif rvalid = '1' then
          data := rdata;
          exit;
        end if;
      end loop;
      dm_rready <= '0';
    end procedure;

    procedure wait_cycles(count : integer) is
    begin
      for i in 1 to count loop
        wait until rising_edge(clk);
      end loop;
    end procedure;

    -- mtime := value, with the counter stopped during the two writes (SPEC section 4).
    -- The low half is written first.
    procedure set_mtime(value : u64; run : boolean) is
    begin
      axi_write(R_CTRL, x"00000000");
      axi_write(R_MT_LO, std_logic_vector(value(31 downto 0)));
      axi_write(R_MT_HI, std_logic_vector(value(63 downto 32)));
      if run then
        axi_write(R_CTRL, x"00000001");
      end if;
    end procedure;

    -- Duty of channel c in PWM measurement number m: 0, above the period, 1, the period, half.
    function duty_of(c, m, pp : integer) return u32 is
    begin
      case (c + m) mod 5 is
        when 0 => return to_unsigned(0, 32);
        when 1 => return to_unsigned(minimum(pp + 1 + m, PMAX_I), 32);
        when 2 => return to_unsigned(1, 32);
        when 3 => return to_unsigned(pp, 32);
        when others => return to_unsigned((pp + 1) / 2, 32);
      end case;
    end function;

  begin
    wait until rising_edge(clk) and writes_done >= TRANSACTIONS and reads_done >= TRANSACTIONS
                                and resets_done = 2;
    wait_cycles(3);
    phase <= 1;
    wait_cycles(2);

    -- 1. HI, LO, HI read of mtime across a carry of the low half, and across the 64-bit wrap.
    axi_write(R_TPRESC, x"00000000");
    for i in 0 to 23 loop
      -- The low half starts 0 to 19 counts below its carry; the last 4 runs also wrap 64 bits.
      if i >= 20 then
        start := x"FFFFFFFF" & (x"FFFFFFFF" - to_unsigned(5 * (23 - i), 32));
      else
        start := to_unsigned(16#1234# + i, 32) & (x"FFFFFFFF" - to_unsigned(19 - i, 32));
      end if;
      set_mtime(start, true);
      loop
        axi_read(R_MT_HI, hi1);
        axi_read(R_MT_LO, lo);
        axi_read(R_MT_HI, hi2);
        exit when hi1 = hi2;
        retries := retries + 1;
      end loop;
      v := unsigned(hi1) & unsigned(lo);
      -- mtime counts once per cycle from start: the value read is at most a few tens of
      -- cycles later, also across the 64-bit wrap (modulo 2**64).
      if v - start > 200 then
        fail("HI, LO, HI read of mtime returned an incoherent value");
      end if;
      attempts := attempts + 1;
    end loop;
    d_retry    <= retries;
    d_attempts <= attempts;

    -- 2. RISC-V update of mtimecmp on each hart, from X:FFFFFF00 to (X+1):00000100, while mtime
    -- is X:FFFF0000. Writing the low half first would give X:00000100, below mtime; the
    -- sequence of SPEC section 4 has no such intermediate value. Then an interrupt raised by
    -- counting and cleared by a write.
    for h in 0 to NH - 1 loop
      x := to_unsigned(16#100# + h, 32);
      set_mtime(x & x"FFFF0000", true);
      axi_write(r_cmp_lo(h), x"FFFFFF00");
      axi_write(r_cmp_hi(h), std_logic_vector(x));
      wait_cycles(3);
      if irq_timer(h) /= '0' then fail("timer interrupt before the mtimecmp sequence"); end if;
      mon_h  <= h;
      mon_en <= true;
      axi_write(r_cmp_lo(h), x"FFFFFFFF");
      axi_write(r_cmp_hi(h), std_logic_vector(x + 1));
      axi_write(r_cmp_lo(h), x"00000100");
      wait_cycles(3);
      mon_en <= false;
      axi_read(R_MTIP, d);
      if d(h) /= '0' then fail("MTIP set after the mtimecmp sequence"); end if;
      -- mtime := (X+1):000000F0, below the new mtimecmp, then counting reaches it.
      set_mtime((x + 1) & x"000000F0", true);
      wait_cycles(3);
      if irq_timer(h) /= '0' then fail("timer interrupt before mtime reaches mtimecmp"); end if;
      wait_cycles(40);
      if irq_timer(h) /= '1' then fail("no timer interrupt after mtime reached mtimecmp"); end if;
      axi_read(R_MTIP, d);
      if d(h) /= '1' then fail("MTIP not set after mtime reached mtimecmp"); end if;
      axi_write(r_cmp_hi(h), x"FFFFFFFF");
      wait_cycles(2);
      if irq_timer(h) /= '0' then fail("timer interrupt not cleared by a write of mtimecmp"); end if;
      cmp_seq(h) := cmp_seq(h) + 1;
    end loop;
    d_cmp_seq <= cmp_seq;

    -- 3. PWM measurement: period and active time of every channel over one full period,
    -- compared with SPEC section 5 ((PERIOD + 1) * (PRESC + 1) cycles, min(duty, PERIOD + 1)
    -- active counts), odd channels inverted.
    pol := "10101010";
    for m in 0 to 3 loop
      case m is
        when 0 => per := 5; p := 0;
        when 1 => per := 3; p := 2;
        when 2 => per := 0; p := 1;
        when others => per := 9; p := 0;
      end case;
      per := minimum(per, PMAX_I);                   -- PWM_PERIOD has PWM_WIDTH bits
      ctrl := (others => '0');
      ctrl(0) := '1';
      ctrl(15 downto 8) := pol;
      axi_write(R_CTRL, ctrl);                       -- PWM stopped
      axi_write(R_PPRESC, std_logic_vector(to_unsigned(p, 32)));
      axi_write(R_PERIOD, std_logic_vector(to_unsigned(per, 32)));
      for c in 0 to NP - 1 loop
        duty(c) := duty_of(c, m, per);
        axi_write(r_duty(c), std_logic_vector(duty(c)));
      end loop;
      ctrl(1) := '1';
      axi_write(R_CTRL, ctrl);                       -- PWM started
      for k in 1 to 2 loop                           -- skip the first period, measure the second
        n := 0;
        loop
          wait until falling_edge(clk);
          exit when pwm_wrap = '1';
          n := n + 1;
          if n > 4 * (per + 1) * (p + 1) + 20 then fail("no pwm_wrap_o while the PWM runs"); end if;
        end loop;
      end loop;
      n   := 0;
      act := (others => 0);
      loop
        wait until falling_edge(clk);
        n := n + 1;
        for c in 0 to NP - 1 loop
          if (pwm(c) xor pol(c)) = '1' then act(c) := act(c) + 1; end if;
        end loop;
        exit when pwm_wrap = '1';
        if n > 4 * (per + 1) * (p + 1) + 20 then fail("no pwm_wrap_o while the PWM runs"); end if;
      end loop;
      if n /= (per + 1) * (p + 1) then
        fail("PWM period of " & integer'image(n) & " cycles, expected " & integer'image((per + 1) * (p + 1)));
      end if;
      for c in 0 to NP - 1 loop
        if act(c) /= minimum(to_integer(duty(c)), per + 1) * (p + 1) then
          fail("PWM channel " & integer'image(c) & " active for " & integer'image(act(c)) & " cycles, expected "
               & integer'image(minimum(to_integer(duty(c)), per + 1) * (p + 1)));
        end if;
        measured(c) := measured(c) + 1;
      end loop;
    end loop;
    axi_write(R_CTRL, x"00000001");
    d_measured <= measured;
    wait_cycles(4);
    dir_done <= true;
    wait;
  end process;

  -- Global time limit: a bug that stops the bus or a wait loop must fail, not hang.
  watchdog : process
  begin
    wait until not running for (100 * TRANSACTIONS + 100000) * PERIOD;
    if running then
      report "timer_pwm_tb: time limit reached, the test is stuck" severity failure;
    end if;
    wait;
  end process;

  -- No timer interrupt on the monitored hart while the mtimecmp sequence runs.
  spurious_monitor : process
  begin
    wait until falling_edge(clk);
    if mon_en and irq_timer(mon_h) = '1' then
      report "timer_pwm_tb: spurious timer interrupt during the mtimecmp sequence" severity failure;
    end if;
  end process;

  ------------------------------------------------------------------------------------------
  -- Cycle model (SPEC sections 4 and 5) and checks after every edge.
  model : process
    -- Registers.
    variable ten, pen, hold : std_logic := '0';
    variable pol            : std_logic_vector(7 downto 0) := (others => '0');
    variable tpresc, ppresc : unsigned(15 downto 0) := (others => '0');
    variable period_r       : u32 := (others => '0');
    variable msip           : std_logic_vector(7 downto 0) := (others => '0');
    variable cmp            : u64_arr := (others => (others => '1'));
    variable duty           : u32_arr := (others => (others => '0'));
    -- Internal state.
    variable tcnt, pcnt     : unsigned(15 downto 0) := (others => '0');
    variable mtime          : u64 := (others => '0');
    variable mtip           : std_logic_vector(7 downto 0) := (others => '0');
    variable cnt, per       : u32 := (others => '0');
    variable act            : u32_arr := (others => (others => '0'));
    variable pwmv           : std_logic_vector(7 downto 0) := (others => '0');
    variable wrap           : std_logic := '0';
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
    variable rd_k     : integer := 0;
    -- Write performed at the previous edge (wr_o of reg_bank), taking effect at this edge.
    variable hw_wr    : boolean := false;
    variable hw_k     : integer := 0;
    variable hw_d     : word;
    variable hw_s     : std_logic_vector(3 downto 0);
    variable nx_wr    : boolean;
    variable nx_k     : integer;

    variable aw_hs, w_hs, ar_hs, do_write, wr, mt_wr, t_tick, p_tick, wrapv : boolean;
    variable k, h, c  : integer;
    variable n_mtip   : std_logic_vector(7 downto 0);
    variable n_pwm    : std_logic_vector(7 downto 0);
    variable n_cnt    : u32;
    variable wd       : word;
    variable b_stall, r_stall : natural := 0;
    variable last_tick : boolean := false;              -- mtime incremented at the last edge
    variable last_cmp_wr : std_logic_vector(7 downto 0) := (others => '0');
    variable cmp_wr   : std_logic_vector(7 downto 0);
    variable pending  : boolean;

    -- Coverage.
    variable c_carry, c_wrap64, c_tick_p0, c_tick_pn, c_presc_wr, c_time_dis, c_mt_wr_tick : natural := 0;
    variable c_rise, c_fall, c_msip_set, c_msip_clr : nat_arr := (others => 0);
    variable c_duty0, c_dutyfull, c_dutymid, c_pol0, c_pol1 : nat_arr := (others => 0);
    variable c_per0, c_dbuf_mid, c_dbuf_wrap, c_hold, c_en_cut : natural := 0;
    variable c_strb_partial, c_wr_missing, c_unm_rd, c_unm_wr : natural := 0;
    variable c_b_stall, c_r_stall, c_reset_pending : natural := 0;

    procedure fail(msg : string) is
    begin
      report "timer_pwm_tb: " & msg severity failure;
    end procedure;

    -- Value read from register r (SPEC section 4).
    impure function reg_value(r : integer) return word is
      variable v : word := (others => '0');
    begin
      if r = R_CTRL then
        v(0) := ten;
        v(1) := pen;
        v(2) := hold;
        for i in 0 to NP - 1 loop
          v(8 + i) := pol(i);
        end loop;
      elsif r = R_TPRESC then
        v(15 downto 0) := std_logic_vector(tpresc);
      elsif r = R_MT_LO then
        v := std_logic_vector(mtime(31 downto 0));
      elsif r = R_MT_HI then
        v := std_logic_vector(mtime(63 downto 32));
      elsif r = R_MTIP then
        for i in 0 to NH - 1 loop
          v(i) := mtip(i);
        end loop;
      elsif r = R_PPRESC then
        v(15 downto 0) := std_logic_vector(ppresc);
      elsif r = R_PERIOD then
        v := std_logic_vector(period_r);
      elsif r >= 8 and r <= 15 then
        if r - 8 < NH then v(0) := msip(r - 8); end if;
      elsif r >= 16 and r <= 31 then
        if (r - 16) / 2 < NH then
          if r mod 2 = 0 then
            v := std_logic_vector(cmp((r - 16) / 2)(31 downto 0));
          else
            v := std_logic_vector(cmp((r - 16) / 2)(63 downto 32));
          end if;
        end if;
      elsif r >= 32 and r <= 39 then
        if r - 32 < NP then v := std_logic_vector(duty(r - 32)); end if;
      end if;
      return v;
    end function;

    -- True when register r does not exist in this configuration (reads 0, writes ignored).
    function missing(r : integer) return boolean is
    begin
      return r = R_MTIP or r = R_RSVD or (r >= 8 and r <= 15 and r - 8 >= NH)
        or (r >= 16 and r <= 31 and (r - 16) / 2 >= NH) or (r >= 32 and r <= 39 and r - 32 >= NP);
    end function;

  begin
    loop
      wait until rising_edge(clk);

      if rst_n = '0' then
        if e_bvalid = '1' or e_rvalid = '1' then
          c_reset_pending := c_reset_pending + 1;
        end if;
        ten := '1'; pen := '0'; hold := '0';
        pol := (others => '0');
        tpresc := (others => '0');
        ppresc := (others => '0');
        period_r := (others => '0');
        msip := (others => '0');
        cmp  := (others => (others => '1'));
        duty := (others => (others => '0'));
        tcnt := (others => '0');
        pcnt := (others => '0');
        mtime := (others => '0');
        mtip := (others => '0');
        cnt  := (others => '0');
        per  := (others => '0');
        act  := (others => (others => '0'));
        pwmv := (others => '0');
        wrap := '0';
        aw_h := false;
        w_h  := false;
        e_bvalid := '0';
        e_rvalid := '0';
        hw_wr := false;
        b_stall := 0;
        r_stall := 0;
        last_tick := false;
        last_cmp_wr := (others => '0');
      else
        ------------------------------------------------------------------------------------
        -- AXI handshakes at this edge (reg_bank SPEC section 4).
        aw_hs := awvalid = '1' and not aw_h and e_bvalid = '0';
        w_hs  := wvalid = '1' and not w_h and e_bvalid = '0';
        ar_hs := arvalid = '1' and e_rvalid = '0';
        do_write := aw_h and w_h;

        if ar_hs then
          k := index_of(araddr);
          rd_k := k;
          e_rvalid := '1';
          if k < NREG then
            e_rdata := reg_value(k);
            e_rresp := OKAY;
          else
            e_rdata := (others => '0');
            e_rresp := SLVERR;
            c_unm_rd := c_unm_rd + 1;
          end if;
        elsif e_rvalid = '1' and rready = '1' then
          e_rvalid := '0';
        end if;

        nx_wr := false;
        if do_write then
          k := index_of(aw_a);
          aw_h := false;
          w_h  := false;
          e_bvalid := '1';
          if k < NREG then
            e_bresp := OKAY;
            nx_wr := true;
            nx_k  := k;
          else
            e_bresp := SLVERR;
            c_unm_wr := c_unm_wr + 1;
          end if;
        elsif e_bvalid = '1' and bready = '1' then
          e_bvalid := '0';
        end if;

        ------------------------------------------------------------------------------------
        -- State update (SPEC section 5), from the values before the edge.
        wr := hw_wr and hw_s /= "0000";
        k  := hw_k;
        if wr then
          if hw_s /= "1111" then c_strb_partial := c_strb_partial + 1; end if;
          if missing(k) then c_wr_missing := c_wr_missing + 1; end if;
        end if;

        -- Time base.
        t_tick := ten = '1' and tcnt = tpresc;
        mt_wr  := wr and (k = R_MT_LO or k = R_MT_HI);
        if t_tick then
          if tpresc = 0 then c_tick_p0 := c_tick_p0 + 1; else c_tick_pn := c_tick_pn + 1; end if;
        end if;
        if ten = '0' then c_time_dis := c_time_dis + 1; end if;
        if wr and k = R_TPRESC and ten = '1' and tcnt /= 0 then c_presc_wr := c_presc_wr + 1; end if;
        if mt_wr and t_tick then c_mt_wr_tick := c_mt_wr_tick + 1; end if;

        for i in 0 to NH - 1 loop
          n_mtip(i) := to_sl(mtime >= cmp(i));
          -- Rise by counting: mtime incremented and mtimecmp unchanged at the last edge.
          if n_mtip(i) = '1' and mtip(i) = '0' and last_tick and last_cmp_wr(i) = '0' then
            c_rise(i) := c_rise(i) + 1;
          end if;
          if n_mtip(i) = '0' and mtip(i) = '1' and last_cmp_wr(i) = '1' then
            c_fall(i) := c_fall(i) + 1;
          end if;
        end loop;

        last_tick := false;
        if mt_wr then
          if k = R_MT_LO then
            mtime(31 downto 0) := unsigned(merge(std_logic_vector(mtime(31 downto 0)), hw_d, hw_s));
          else
            mtime(63 downto 32) := unsigned(merge(std_logic_vector(mtime(63 downto 32)), hw_d, hw_s));
          end if;
        elsif t_tick then
          if mtime(31 downto 0) = x"FFFFFFFF" then c_carry := c_carry + 1; end if;
          if mtime = x"FFFFFFFFFFFFFFFF" then c_wrap64 := c_wrap64 + 1; end if;
          mtime := mtime + 1;
          last_tick := true;
        end if;
        if mt_wr or (wr and k = R_TPRESC) or t_tick then
          tcnt := (others => '0');
        elsif ten = '1' then
          tcnt := tcnt + 1;
        end if;
        mtip(NH - 1 downto 0) := n_mtip(NH - 1 downto 0);

        -- PWM.
        if pen = '0' then
          pcnt := (others => '0');
          cnt  := (others => '0');
          per  := period_r;
          act  := duty;
          wrap := '0';
          pwmv := pol;
        else
          p_tick := pcnt = ppresc;
          wrapv  := p_tick and cnt = per;
          for i in 0 to NP - 1 loop
            n_pwm(i) := to_sl(cnt < act(i)) xor pol(i);
          end loop;
          if wr and (k = R_PERIOD or (k >= 32 and k - 32 < NP)) then
            if cnt /= 0 then c_dbuf_mid := c_dbuf_mid + 1; end if;
            if wrapv then c_dbuf_wrap := c_dbuf_wrap + 1; end if;
          end if;
          if wr and k = R_CTRL and hw_s(0) = '1' and hw_d(1) = '0' then
            for i in 0 to NP - 1 loop
              if cnt < act(i) then c_en_cut := c_en_cut + 1; end if;
            end loop;
          end if;
          if wrapv then
            if per = 0 then c_per0 := c_per0 + 1; end if;
            pending := period_r /= per;
            for i in 0 to NP - 1 loop
              if act(i) = 0 then c_duty0(i) := c_duty0(i) + 1;
              elsif act(i) > per then c_dutyfull(i) := c_dutyfull(i) + 1;
              else c_dutymid(i) := c_dutymid(i) + 1;
              end if;
              if pol(i) = '0' then c_pol0(i) := c_pol0(i) + 1; else c_pol1(i) := c_pol1(i) + 1; end if;
              pending := pending or duty(i) /= act(i);
            end loop;
            if hold = '1' and pending then c_hold := c_hold + 1; end if;
          end if;
          if (wr and k = R_PPRESC) or p_tick then
            pcnt := (others => '0');
          else
            pcnt := pcnt + 1;
          end if;
          if wrapv then
            cnt := (others => '0');
            if hold = '0' then
              per := period_r;
              act := duty;
            end if;
          elsif p_tick then
            cnt := cnt + 1;
          end if;
          wrap := to_sl(wrapv);
          pwmv(NP - 1 downto 0) := n_pwm(NP - 1 downto 0);
        end if;

        -- Register writes.
        cmp_wr := (others => '0');
        if wr then
          if k = R_CTRL then
            if hw_s(0) = '1' then
              ten := hw_d(0); pen := hw_d(1); hold := hw_d(2);
            end if;
            if hw_s(1) = '1' then
              for i in 0 to NP - 1 loop
                pol(i) := hw_d(8 + i);
              end loop;
            end if;
          elsif k = R_TPRESC then
            tpresc := unsigned(merge(x"0000" & std_logic_vector(tpresc), hw_d, hw_s)(15 downto 0));
          elsif k = R_PPRESC then
            ppresc := unsigned(merge(x"0000" & std_logic_vector(ppresc), hw_d, hw_s)(15 downto 0));
          elsif k = R_PERIOD then
            period_r := unsigned(merge(std_logic_vector(period_r), hw_d, hw_s)) and PMASK;
          elsif k >= 8 and k <= 15 then
            h := k - 8;
            if h < NH and hw_s(0) = '1' then
              if msip(h) = '0' and hw_d(0) = '1' then c_msip_set(h) := c_msip_set(h) + 1; end if;
              if msip(h) = '1' and hw_d(0) = '0' then c_msip_clr(h) := c_msip_clr(h) + 1; end if;
              msip(h) := hw_d(0);
            end if;
          elsif k >= 16 and k <= 31 then
            h := (k - 16) / 2;
            if h < NH then
              cmp_wr(h) := '1';
              if k mod 2 = 0 then
                cmp(h)(31 downto 0) := unsigned(merge(std_logic_vector(cmp(h)(31 downto 0)), hw_d, hw_s));
              else
                cmp(h)(63 downto 32) := unsigned(merge(std_logic_vector(cmp(h)(63 downto 32)), hw_d, hw_s));
              end if;
            end if;
          elsif k >= 32 and k <= 39 then
            c := k - 32;
            if c < NP then
              duty(c) := unsigned(merge(std_logic_vector(duty(c)), hw_d, hw_s)) and PMASK;
            end if;
          end if;
        end if;
        last_cmp_wr := cmp_wr;

        -- Next write event.
        hw_wr := nx_wr;
        hw_k  := nx_k;
        hw_d  := w_d;
        hw_s  := w_s;

        if aw_hs then aw_h := true; aw_a := awaddr; end if;
        if w_hs then w_h := true; w_d := wdata; w_s := wstrb; end if;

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

      m_mtime  <= mtime;
      m_period <= period_r;

      -- Checks, once every signal has settled after the edge.
      wait until falling_edge(clk);
      if awready /= (not to_sl(aw_h) and not e_bvalid) then fail("s_axi_awready_o differs from the model"); end if;
      if wready /= (not to_sl(w_h) and not e_bvalid) then fail("s_axi_wready_o differs from the model"); end if;
      if arready /= not e_rvalid then fail("s_axi_arready_o differs from the model"); end if;
      if bvalid /= e_bvalid then fail("s_axi_bvalid_o differs from the model"); end if;
      if e_bvalid = '1' and bresp /= e_bresp then fail("s_axi_bresp_o differs from the model"); end if;
      if rvalid /= e_rvalid then fail("s_axi_rvalid_o differs from the model"); end if;
      if e_rvalid = '1' and rdata /= e_rdata then
        fail("s_axi_rdata_o differs from the model at register " & integer'image(rd_k));
      end if;
      if e_rvalid = '1' and rresp /= e_rresp then fail("s_axi_rresp_o differs from the model"); end if;
      if irq_timer /= mtip(NH - 1 downto 0) then fail("irq_timer_o differs from the model"); end if;
      if irq_soft /= msip(NH - 1 downto 0) then fail("irq_soft_o differs from the model"); end if;
      if pwm /= pwmv(NP - 1 downto 0) then fail("pwm_o differs from the model"); end if;
      if pwm_wrap /= wrap then fail("pwm_wrap_o differs from the model"); end if;

      -- End of test.
      if dir_done then
        report "coverage: carry=" & integer'image(c_carry) & " wrap64=" & integer'image(c_wrap64)
          & " tick_presc0=" & integer'image(c_tick_p0) & " tick_presc_n=" & integer'image(c_tick_pn)
          & " presc_write=" & integer'image(c_presc_wr) & " time_disabled=" & integer'image(c_time_dis)
          & " mtime_write_tick=" & integer'image(c_mt_wr_tick)
          & " rise_h0=" & integer'image(c_rise(0)) & " fall_h0=" & integer'image(c_fall(0))
          & " hilohi=" & integer'image(d_attempts) & " hilohi_retry=" & integer'image(d_retry)
          & " msip_set_h0=" & integer'image(c_msip_set(0))
          & " duty0_c0=" & integer'image(c_duty0(0)) & " dutyfull_c0=" & integer'image(c_dutyfull(0))
          & " dutymid_c0=" & integer'image(c_dutymid(0)) & " period0=" & integer'image(c_per0)
          & " update_mid=" & integer'image(c_dbuf_mid) & " update_at_wrap=" & integer'image(c_dbuf_wrap)
          & " hold=" & integer'image(c_hold) & " enable_cut=" & integer'image(c_en_cut)
          & " pol1_c0=" & integer'image(c_pol1(0)) & " measured_c0=" & integer'image(d_measured(0))
          & " strb_partial=" & integer'image(c_strb_partial) & " write_missing=" & integer'image(c_wr_missing)
          & " unmapped_read=" & integer'image(c_unm_rd) & " unmapped_write=" & integer'image(c_unm_wr)
          & " B_stall=" & integer'image(c_b_stall) & " R_stall=" & integer'image(c_r_stall)
          & " reset_pending=" & integer'image(c_reset_pending) severity note;
        if c_carry = 0 or c_wrap64 = 0 then fail("coverage: no carry or no 64-bit wrap of mtime"); end if;
        if c_tick_p0 = 0 or c_tick_pn = 0 then fail("coverage: time prescaler 0 or above 0 not reached"); end if;
        if c_presc_wr = 0 or c_time_dis = 0 then fail("coverage: prescaler written while counting, or TIME_EN = 0, not reached"); end if;
        if c_mt_wr_tick = 0 then fail("coverage: no write of mtime at the same edge as a tick"); end if;
        if d_attempts = 0 or d_retry = 0 then fail("coverage: HI, LO, HI sequence never retried"); end if;
        for i in 0 to NH - 1 loop
          if c_rise(i) = 0 or c_fall(i) = 0 then fail("coverage: timer interrupt rise or fall missing on hart " & integer'image(i)); end if;
          if d_cmp_seq(i) = 0 then fail("coverage: no mtimecmp sequence on hart " & integer'image(i)); end if;
          if c_msip_set(i) = 0 or c_msip_clr(i) = 0 then fail("coverage: MSIP not set and cleared on hart " & integer'image(i)); end if;
        end loop;
        for i in 0 to NP - 1 loop
          if c_duty0(i) = 0 or c_dutyfull(i) = 0 or c_dutymid(i) = 0 then
            fail("coverage: duty 0, above the period or within the period missing on channel " & integer'image(i));
          end if;
          if c_pol0(i) = 0 or c_pol1(i) = 0 then fail("coverage: both polarities not seen on channel " & integer'image(i)); end if;
          if d_measured(i) = 0 then fail("coverage: no measured period on channel " & integer'image(i)); end if;
        end loop;
        if c_per0 = 0 then fail("coverage: no period of one count"); end if;
        if c_dbuf_mid = 0 or c_dbuf_wrap = 0 then fail("coverage: no update in the middle of a period or at a wrap"); end if;
        if c_hold = 0 then fail("coverage: no wrap while held with a pending update"); end if;
        if c_en_cut = 0 then fail("coverage: PWM_EN never cleared during a pulse"); end if;
        if c_strb_partial = 0 or c_wr_missing = 0 then fail("coverage: no partial strobes or no write to a missing register"); end if;
        if SLOTS_N > NREG and (c_unm_rd = 0 or c_unm_wr = 0) then fail("coverage: no unmapped access"); end if;
        if c_b_stall = 0 or c_r_stall = 0 then fail("coverage: no long B or R stall"); end if;
        if c_reset_pending = 0 then fail("coverage: no reset with a pending response"); end if;
        report "TEST PASSED" severity note;
        running <= false;
        wait;
      end if;
    end loop;
  end process;

end architecture sim;
