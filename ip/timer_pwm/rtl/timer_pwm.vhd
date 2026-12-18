-- timer_pwm: CLINT-like timer (mtime, mtimecmp, msip) and multi-channel PWM, AXI4-Lite slave.
-- Behavior is defined in ip/timer_pwm/spec/SPEC.md. Conventions: docs/CONVENTIONS.md.
-- The bus front end is reg_bank 0.6.0, used unchanged (CONVENTIONS section 11): every register
-- is read-only in reg_bank, timer_pwm holds the values and implements the writes.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.reg_bank_pkg.all;
use work.timer_pwm_pkg.all;

entity timer_pwm is
  generic (
    NUM_HART   : integer := 1;    -- 1 to 8
    NUM_PWM    : integer := 4;    -- 1 to 8
    PWM_WIDTH  : integer := 16;   -- 2 to 32
    ADDR_WIDTH : integer := 8     -- 8 to 32 (the register map takes 160 bytes)
  );
  port (
    clk_i           : in  std_logic;
    rst_n_i         : in  std_logic;  -- synchronous, active low

    s_axi_awvalid_i : in  std_logic;
    s_axi_awready_o : out std_logic;
    s_axi_awaddr_i  : in  std_logic_vector(ADDR_WIDTH - 1 downto 0);
    s_axi_awprot_i  : in  std_logic_vector(2 downto 0);   -- ignored
    s_axi_wvalid_i  : in  std_logic;
    s_axi_wready_o  : out std_logic;
    s_axi_wdata_i   : in  std_logic_vector(31 downto 0);
    s_axi_wstrb_i   : in  std_logic_vector(3 downto 0);
    s_axi_bvalid_o  : out std_logic;
    s_axi_bready_i  : in  std_logic;
    s_axi_bresp_o   : out std_logic_vector(1 downto 0);
    s_axi_arvalid_i : in  std_logic;
    s_axi_arready_o : out std_logic;
    s_axi_araddr_i  : in  std_logic_vector(ADDR_WIDTH - 1 downto 0);
    s_axi_arprot_i  : in  std_logic_vector(2 downto 0);   -- ignored
    s_axi_rvalid_o  : out std_logic;
    s_axi_rready_i  : in  std_logic;
    s_axi_rdata_o   : out std_logic_vector(31 downto 0);
    s_axi_rresp_o   : out std_logic_vector(1 downto 0);

    irq_timer_o     : out std_logic_vector(NUM_HART - 1 downto 0);
    irq_soft_o      : out std_logic_vector(NUM_HART - 1 downto 0);
    pwm_o           : out std_logic_vector(NUM_PWM - 1 downto 0);
    pwm_wrap_o      : out std_logic
  );
end entity timer_pwm;

architecture rtl of timer_pwm is

  constant GENERICS_OK : boolean :=
    NUM_HART >= 1 and NUM_HART <= MAX_HART and NUM_PWM >= 1 and NUM_PWM <= MAX_PWM
    and PWM_WIDTH >= 2 and PWM_WIDTH <= MAX_WIDTH and ADDR_WIDTH >= 8 and ADDR_WIDTH <= 32;

begin

  assert NUM_HART >= 1 and NUM_HART <= MAX_HART
    report "timer_pwm: NUM_HART must be 1 to 8" severity failure;
  assert NUM_PWM >= 1 and NUM_PWM <= MAX_PWM
    report "timer_pwm: NUM_PWM must be 1 to 8" severity failure;
  assert PWM_WIDTH >= 2 and PWM_WIDTH <= MAX_WIDTH
    report "timer_pwm: PWM_WIDTH must be 2 to 32" severity failure;
  assert ADDR_WIDTH >= 8 and ADDR_WIDTH <= 32
    report "timer_pwm: ADDR_WIDTH must be 8 to 32" severity failure;

  gen_ok : if GENERICS_OK generate

    subtype word_t is std_logic_vector(31 downto 0);
    subtype pwm_t is unsigned(PWM_WIDTH - 1 downto 0);
    type cmp_array_t is array (0 to NUM_HART - 1) of unsigned(63 downto 0);
    type duty_array_t is array (0 to NUM_PWM - 1) of pwm_t;

    -- Configuration registers.
    signal time_en_q  : std_logic := '1';
    signal pwm_en_q   : std_logic := '0';
    signal hold_q     : std_logic := '0';
    signal pol_q      : std_logic_vector(NUM_PWM - 1 downto 0) := (others => '0');
    signal tpresc_q   : unsigned(15 downto 0) := (others => '0');
    signal ppresc_q   : unsigned(15 downto 0) := (others => '0');
    signal period_q   : pwm_t := (others => '0');
    signal msip_q     : std_logic_vector(NUM_HART - 1 downto 0) := (others => '0');
    signal cmp_q      : cmp_array_t := (others => (others => '1'));
    signal duty_q     : duty_array_t := (others => (others => '0'));

    -- Time base.
    signal tcnt_q     : unsigned(15 downto 0) := (others => '0');
    signal mtime_q    : unsigned(63 downto 0) := (others => '0');
    signal mtip_q     : std_logic_vector(NUM_HART - 1 downto 0) := (others => '0');

    -- PWM.
    signal pcnt_q     : unsigned(15 downto 0) := (others => '0');
    signal cnt_q      : pwm_t := (others => '0');
    signal per_q      : pwm_t := (others => '0');
    signal act_q      : duty_array_t := (others => (others => '0'));
    signal pwm_q      : std_logic_vector(NUM_PWM - 1 downto 0) := (others => '0');
    signal wrap_q     : std_logic := '0';

    -- reg_bank interface.
    signal view       : std_logic_vector(32 * NUM_REGS - 1 downto 0);
    signal rb_wr      : std_logic_vector(NUM_REGS - 1 downto 0);
    signal rb_wdata   : word_t;
    signal rb_wstrb   : std_logic_vector(3 downto 0);

    -- A field of n bits placed in a 32-bit word.
    function to_word(u : unsigned) return word_t is
    begin
      return std_logic_vector(resize(u, 32));
    end function;

  begin

    ----------------------------------------------------------------------------------------
    -- Register values seen by software (all held here, reg_bank stores nothing).
    process (time_en_q, pwm_en_q, hold_q, pol_q, tpresc_q, mtime_q, mtip_q, ppresc_q,
             period_q, msip_q, cmp_q, duty_q)
      variable v : std_logic_vector(32 * NUM_REGS - 1 downto 0);
      variable w : word_t;
    begin
      v := (others => '0');
      w := (others => '0');
      w(CTRL_TIME_EN)  := time_en_q;
      w(CTRL_PWM_EN)   := pwm_en_q;
      w(CTRL_PWM_HOLD) := hold_q;
      w(CTRL_POL0 + NUM_PWM - 1 downto CTRL_POL0) := pol_q;
      v(32 * REG_CTRL + 31 downto 32 * REG_CTRL) := w;
      v(32 * REG_TIME_PRESC + 31 downto 32 * REG_TIME_PRESC) := to_word(tpresc_q);
      v(32 * REG_MTIME_LO + 31 downto 32 * REG_MTIME_LO) := std_logic_vector(mtime_q(31 downto 0));
      v(32 * REG_MTIME_HI + 31 downto 32 * REG_MTIME_HI) := std_logic_vector(mtime_q(63 downto 32));
      v(32 * REG_MTIP + NUM_HART - 1 downto 32 * REG_MTIP) := mtip_q;
      v(32 * REG_PWM_PRESC + 31 downto 32 * REG_PWM_PRESC) := to_word(ppresc_q);
      v(32 * REG_PWM_PERIOD + 31 downto 32 * REG_PWM_PERIOD) := to_word(period_q);
      for h in 0 to NUM_HART - 1 loop
        v(32 * (REG_MSIP0 + h)) := msip_q(h);
        v(32 * (REG_MTIMECMP0 + 2 * h) + 31 downto 32 * (REG_MTIMECMP0 + 2 * h)) :=
          std_logic_vector(cmp_q(h)(31 downto 0));
        v(32 * (REG_MTIMECMP0 + 2 * h + 1) + 31 downto 32 * (REG_MTIMECMP0 + 2 * h + 1)) :=
          std_logic_vector(cmp_q(h)(63 downto 32));
      end loop;
      for c in 0 to NUM_PWM - 1 loop
        v(32 * (REG_DUTY0 + c) + 31 downto 32 * (REG_DUTY0 + c)) := to_word(duty_q(c));
      end loop;
      view <= v;
    end process;

    ----------------------------------------------------------------------------------------
    -- Register writes, time base, timer interrupts and PWM (SPEC section 5).
    process (clk_i)
      variable wr      : std_logic_vector(NUM_REGS - 1 downto 0);
      variable w       : word_t;
      variable mt_wr   : boolean;
      variable t_tick  : boolean;
      variable p_tick  : boolean;
      variable wrap    : boolean;
    begin
      if rising_edge(clk_i) then
        -- A write with wstrb = 0000 has no effect (SPEC section 4).
        if rb_wstrb = "0000" then
          wr := (others => '0');
        else
          wr := rb_wr;
        end if;

        -- Time base: a write of mtime wins over the increment and restarts the prescaler.
        t_tick := time_en_q = '1' and tcnt_q = tpresc_q;
        mt_wr  := wr(REG_MTIME_LO) = '1' or wr(REG_MTIME_HI) = '1';
        if wr(REG_MTIME_LO) = '1' then
          mtime_q(31 downto 0) <= unsigned(merge(std_logic_vector(mtime_q(31 downto 0)), rb_wdata, rb_wstrb));
        elsif wr(REG_MTIME_HI) = '1' then
          mtime_q(63 downto 32) <= unsigned(merge(std_logic_vector(mtime_q(63 downto 32)), rb_wdata, rb_wstrb));
        elsif t_tick then
          mtime_q <= mtime_q + 1;
        end if;
        if mt_wr or wr(REG_TIME_PRESC) = '1' or t_tick then
          tcnt_q <= (others => '0');
        elsif time_en_q = '1' then
          tcnt_q <= tcnt_q + 1;
        end if;

        -- Timer interrupts from the current state: one cycle of latency (SPEC section 7).
        for h in 0 to NUM_HART - 1 loop
          if mtime_q >= cmp_q(h) then
            mtip_q(h) <= '1';
          else
            mtip_q(h) <= '0';
          end if;
        end loop;

        -- PWM.
        if pwm_en_q = '0' then
          pcnt_q <= (others => '0');
          cnt_q  <= (others => '0');
          per_q  <= period_q;
          act_q  <= duty_q;
          wrap_q <= '0';
          pwm_q  <= pol_q;
        else
          p_tick := pcnt_q = ppresc_q;
          wrap   := p_tick and cnt_q = per_q;
          if wr(REG_PWM_PRESC) = '1' or p_tick then
            pcnt_q <= (others => '0');
          else
            pcnt_q <= pcnt_q + 1;
          end if;
          if wrap then
            cnt_q <= (others => '0');
            if hold_q = '0' then
              per_q <= period_q;
              act_q <= duty_q;
            end if;
          elsif p_tick then
            cnt_q <= cnt_q + 1;
          end if;
          if wrap then wrap_q <= '1'; else wrap_q <= '0'; end if;
          for c in 0 to NUM_PWM - 1 loop
            if cnt_q < act_q(c) then
              pwm_q(c) <= not pol_q(c);
            else
              pwm_q(c) <= pol_q(c);
            end if;
          end loop;
        end if;

        -- Configuration writes (WARL: only the implemented bits are stored).
        if wr(REG_CTRL) = '1' then
          w := merge(x"00000000", rb_wdata, rb_wstrb);
          if rb_wstrb(0) = '1' then
            time_en_q <= w(CTRL_TIME_EN);
            pwm_en_q  <= w(CTRL_PWM_EN);
            hold_q    <= w(CTRL_PWM_HOLD);
          end if;
          if rb_wstrb(1) = '1' then
            pol_q <= w(CTRL_POL0 + NUM_PWM - 1 downto CTRL_POL0);
          end if;
        end if;
        if wr(REG_TIME_PRESC) = '1' then
          tpresc_q <= unsigned(merge(to_word(tpresc_q), rb_wdata, rb_wstrb)(15 downto 0));
        end if;
        if wr(REG_PWM_PRESC) = '1' then
          ppresc_q <= unsigned(merge(to_word(ppresc_q), rb_wdata, rb_wstrb)(15 downto 0));
        end if;
        if wr(REG_PWM_PERIOD) = '1' then
          period_q <= unsigned(merge(to_word(period_q), rb_wdata, rb_wstrb)(PWM_WIDTH - 1 downto 0));
        end if;
        for h in 0 to NUM_HART - 1 loop
          if wr(REG_MSIP0 + h) = '1' and rb_wstrb(0) = '1' then
            msip_q(h) <= rb_wdata(0);
          end if;
          if wr(REG_MTIMECMP0 + 2 * h) = '1' then
            cmp_q(h)(31 downto 0) <= unsigned(merge(std_logic_vector(cmp_q(h)(31 downto 0)), rb_wdata, rb_wstrb));
          end if;
          if wr(REG_MTIMECMP0 + 2 * h + 1) = '1' then
            cmp_q(h)(63 downto 32) <= unsigned(merge(std_logic_vector(cmp_q(h)(63 downto 32)), rb_wdata, rb_wstrb));
          end if;
        end loop;
        for c in 0 to NUM_PWM - 1 loop
          if wr(REG_DUTY0 + c) = '1' then
            duty_q(c) <= unsigned(merge(to_word(duty_q(c)), rb_wdata, rb_wstrb)(PWM_WIDTH - 1 downto 0));
          end if;
        end loop;

        if rst_n_i = '0' then
          time_en_q <= '1';
          pwm_en_q  <= '0';
          hold_q    <= '0';
          pol_q     <= (others => '0');
          tpresc_q  <= (others => '0');
          ppresc_q  <= (others => '0');
          period_q  <= (others => '0');
          msip_q    <= (others => '0');
          cmp_q     <= (others => (others => '1'));
          duty_q    <= (others => (others => '0'));
          tcnt_q    <= (others => '0');
          mtime_q   <= (others => '0');
          mtip_q    <= (others => '0');
          pcnt_q    <= (others => '0');
          cnt_q     <= (others => '0');
          per_q     <= (others => '0');
          act_q     <= (others => (others => '0'));
          pwm_q     <= (others => '0');
          wrap_q    <= '0';
        end if;
      end if;
    end process;

    irq_timer_o <= mtip_q;
    irq_soft_o  <= msip_q;
    pwm_o       <= pwm_q;
    pwm_wrap_o  <= wrap_q;

    ----------------------------------------------------------------------------------------
    u_regs : entity work.reg_bank
      generic map (ADDR_WIDTH => ADDR_WIDTH, NUM_REGS => NUM_REGS,
                   REG_ACCESS => all_read_only(NUM_REGS), REG_RESET => "")
      port map (
        clk_i => clk_i, rst_n_i => rst_n_i,
        s_axi_awvalid_i => s_axi_awvalid_i, s_axi_awready_o => s_axi_awready_o,
        s_axi_awaddr_i => s_axi_awaddr_i, s_axi_awprot_i => s_axi_awprot_i,
        s_axi_wvalid_i => s_axi_wvalid_i, s_axi_wready_o => s_axi_wready_o,
        s_axi_wdata_i => s_axi_wdata_i, s_axi_wstrb_i => s_axi_wstrb_i,
        s_axi_bvalid_o => s_axi_bvalid_o, s_axi_bready_i => s_axi_bready_i,
        s_axi_bresp_o => s_axi_bresp_o,
        s_axi_arvalid_i => s_axi_arvalid_i, s_axi_arready_o => s_axi_arready_o,
        s_axi_araddr_i => s_axi_araddr_i, s_axi_arprot_i => s_axi_arprot_i,
        s_axi_rvalid_o => s_axi_rvalid_o, s_axi_rready_i => s_axi_rready_i,
        s_axi_rdata_o => s_axi_rdata_o, s_axi_rresp_o => s_axi_rresp_o,
        reg_o => open, reg_i => view,
        wr_o => rb_wr, wr_data_o => rb_wdata, wr_strb_o => rb_wstrb, rd_o => open);

  end generate gen_ok;

end architecture rtl;
