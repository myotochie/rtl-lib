-- irq_ctrl: PLIC-like interrupt controller, NUM_SRC sources, NUM_TGT targets, AXI4-Lite slave.
-- Behavior is defined in ip/irq_ctrl/spec/SPEC.md. Conventions: docs/CONVENTIONS.md.
-- The bus front end is reg_bank 0.6.0, used unchanged (CONVENTIONS section 11): every register
-- is read-only in reg_bank, irq_ctrl holds the values and implements the access side effects.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.reg_bank_pkg.all;
use work.irq_ctrl_pkg.all;

entity irq_ctrl is
  generic (
    NUM_SRC    : integer := 8;            -- 1 to 31, source IDs 1 to NUM_SRC
    NUM_TGT    : integer := 2;            -- 1 to 8
    PRIO_WIDTH : integer := 3;            -- 1 to 8
    SRC_MODE   : string  := "LLLLLLLL";   -- L (level) or E (rising edge) per source, source 1 leftmost
    ADDR_WIDTH : integer := 8             -- 3 to 32, covers 4 * (10 + 3 * NUM_TGT) bytes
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

    irq_src_i       : in  std_logic_vector(NUM_SRC - 1 downto 0);  -- bit i-1 is source i
    irq_o           : out std_logic_vector(NUM_TGT - 1 downto 0)   -- bit t is target t
  );
end entity irq_ctrl;

architecture rtl of irq_ctrl is

  constant NREG : integer := num_regs(NUM_TGT);

  constant GENERICS_OK : boolean :=
    NUM_SRC >= 1 and NUM_SRC <= MAX_SRC and NUM_TGT >= 1 and NUM_TGT <= MAX_TGT
    and PRIO_WIDTH >= 1 and PRIO_WIDTH <= MAX_PRIO
    and mode_length_ok(SRC_MODE, NUM_SRC) and mode_chars_ok(SRC_MODE)
    and ADDR_WIDTH >= 3 and ADDR_WIDTH <= 32 and addr_fits(ADDR_WIDTH, NREG);

begin

  assert NUM_SRC >= 1 and NUM_SRC <= MAX_SRC
    report "irq_ctrl: NUM_SRC must be 1 to 31" severity failure;
  assert NUM_TGT >= 1 and NUM_TGT <= MAX_TGT
    report "irq_ctrl: NUM_TGT must be 1 to 8" severity failure;
  assert PRIO_WIDTH >= 1 and PRIO_WIDTH <= MAX_PRIO
    report "irq_ctrl: PRIO_WIDTH must be 1 to 8" severity failure;
  assert mode_length_ok(SRC_MODE, NUM_SRC)
    report "irq_ctrl: SRC_MODE must have NUM_SRC characters" severity failure;
  assert mode_chars_ok(SRC_MODE)
    report "irq_ctrl: SRC_MODE characters must be L or E" severity failure;
  assert ADDR_WIDTH >= 3 and ADDR_WIDTH <= 32
    report "irq_ctrl: ADDR_WIDTH must be 3 to 32" severity failure;
  assert addr_fits(ADDR_WIDTH, NREG)
    report "irq_ctrl: ADDR_WIDTH too small for the register map" severity failure;

  gen_ok : if GENERICS_OK generate

    subtype word_t is std_logic_vector(31 downto 0);
    type word_array_t is array (0 to NUM_TGT - 1) of word_t;
    type thr_array_t is array (0 to NUM_TGT - 1) of unsigned(MAX_PRIO - 1 downto 0);
    type id_array_t is array (0 to NUM_TGT - 1) of unsigned(4 downto 0);

    -- Bit i set for each implemented source ID i (bit 0, ID 0, never set).
    function src_mask return word_t is
      variable m : word_t := (others => '0');
    begin
      for i in 1 to NUM_SRC loop
        m(i) := '1';
      end loop;
      return m;
    end function;

    -- Bit i set for each edge source.
    function edge_mask return word_t is
      variable m : word_t := (others => '0');
    begin
      for i in 1 to NUM_SRC loop
        if mode_of(SRC_MODE, i) = 'E' then
          m(i) := '1';
        end if;
      end loop;
      return m;
    end function;

    constant SRC_M     : word_t := src_mask;
    constant EDGE_M    : word_t := edge_mask;
    constant PRIO_MASK : unsigned(MAX_PRIO - 1 downto 0) :=
      shift_right(to_unsigned(2 ** MAX_PRIO - 1, MAX_PRIO), MAX_PRIO - PRIO_WIDTH);

    -- Gateway and configuration state, indexed by source ID (bit 0 unused).
    signal pending_q : word_t := (others => '0');
    signal active_q  : word_t := (others => '0');
    signal held_q    : word_t := (others => '0');
    signal prev_q    : word_t := (others => '0');
    signal prio_q    : prio_array_t := (others => (others => '0'));
    signal en_q      : word_array_t := (others => (others => '0'));
    signal thr_q     : thr_array_t := (others => (others => '0'));
    signal best_q    : id_array_t := (others => (others => '0'));
    signal irq_q     : std_logic_vector(NUM_TGT - 1 downto 0) := (others => '0');

    signal src       : word_t;   -- irq_src_i at its ID position

    -- reg_bank interface.
    signal view      : std_logic_vector(32 * NREG - 1 downto 0);
    signal rb_wr     : std_logic_vector(NREG - 1 downto 0);
    signal rb_rd     : std_logic_vector(NREG - 1 downto 0);
    signal rb_wdata  : word_t;
    signal rb_wstrb  : std_logic_vector(3 downto 0);
    signal rdata     : word_t;

  begin

    src <= std_logic_vector(resize(unsigned(irq_src_i & '0'), 32));

    ----------------------------------------------------------------------------------------
    -- Register values seen by software (all held here, reg_bank stores nothing).
    process (pending_q, active_q, prio_q, en_q, thr_q, best_q)
      variable v : std_logic_vector(32 * NREG - 1 downto 0);
    begin
      v := (others => '0');
      v(32 * REG_PENDING + 31 downto 32 * REG_PENDING) := pending_q and SRC_M;
      v(32 * REG_ACTIVE + 31 downto 32 * REG_ACTIVE)   := active_q and SRC_M;
      for i in 1 to NUM_SRC loop
        v(32 * REG_PRIO0 + 8 * i + 7 downto 32 * REG_PRIO0 + 8 * i) := std_logic_vector(prio_q(i));
      end loop;
      for t in 0 to NUM_TGT - 1 loop
        v(32 * reg_enable(t) + 31 downto 32 * reg_enable(t)) := en_q(t) and SRC_M;
        v(32 * reg_threshold(t) + 7 downto 32 * reg_threshold(t)) := std_logic_vector(thr_q(t));
        v(32 * reg_claim(t) + 4 downto 32 * reg_claim(t)) := std_logic_vector(best_q(t));
      end loop;
      view <= v;
    end process;

    ----------------------------------------------------------------------------------------
    -- Gateways, side effects of register accesses, arbitration (SPEC sections 5 and 7).
    process (clk_i)
      variable claim_v, comp_v       : word_t;
      variable rise_v, req_v, set_v  : word_t;
      variable pend_d, act_d, held_d : word_t;
      variable prio_d                : prio_array_t;
      variable en_d                  : word_array_t;
      variable thr_d                 : thr_array_t;
      variable ge                    : ge_matrix_t;
      variable elig                  : word_t;
      variable id                    : integer;
    begin
      if rising_edge(clk_i) then
        -- Claim: the ID returned by the read of a CLAIM register, in the cycle after it.
        claim_v := (others => '0');
        for t in 0 to NUM_TGT - 1 loop
          if rb_rd(reg_claim(t)) = '1' then
            claim_v(to_integer(unsigned(rdata(4 downto 0)))) := '1';
          end if;
        end loop;
        claim_v := claim_v and SRC_M;

        -- Completion: write of the ID to the CLAIM register, ignored unless the source exists
        -- and is enabled for that target.
        comp_v := (others => '0');
        for t in 0 to NUM_TGT - 1 loop
          if rb_wr(reg_claim(t)) = '1' and rb_wstrb(0) = '1' then
            id := to_integer(unsigned(rb_wdata(7 downto 0)));
            if id >= 1 and id <= NUM_SRC then
              if en_q(t)(id) = '1' then
                comp_v(id) := '1';
              end if;
            end if;
          end if;
        end loop;

        -- Gateways.
        rise_v := src and not prev_q and EDGE_M;
        req_v  := (src and SRC_M and not EDGE_M) or ((rise_v or held_q) and EDGE_M);
        set_v  := req_v and not pending_q and not active_q;
        pend_d := set_v or (pending_q and not claim_v);
        act_d  := claim_v or (active_q and not comp_v);
        held_d := ((held_q and not set_v) or (rise_v and active_q)) and EDGE_M;

        -- Configuration writes (WARL: bits above PRIO_WIDTH and missing sources not stored).
        prio_d := prio_q;
        for j in 0 to 7 loop
          if rb_wr(REG_PRIO0 + j) = '1' then
            for b in 0 to 3 loop
              if 4 * j + b >= 1 and 4 * j + b <= NUM_SRC and rb_wstrb(b) = '1' then
                prio_d(4 * j + b) := unsigned(rb_wdata(8 * b + 7 downto 8 * b)) and PRIO_MASK;
              end if;
            end loop;
          end if;
        end loop;
        en_d  := en_q;
        thr_d := thr_q;
        for t in 0 to NUM_TGT - 1 loop
          if rb_wr(reg_enable(t)) = '1' then
            for i in 1 to NUM_SRC loop
              if rb_wstrb(i / 8) = '1' then
                en_d(t)(i) := rb_wdata(i);
              end if;
            end loop;
          end if;
          if rb_wr(reg_threshold(t)) = '1' and rb_wstrb(0) = '1' then
            thr_d(t) := unsigned(rb_wdata(7 downto 0)) and PRIO_MASK;
          end if;
        end loop;

        -- Arbitration on the next state, so that best_q and irq_q match the state registers.
        -- The priority comparisons are shared by all targets (SPEC section 7).
        ge := prio_ge(prio_d, NUM_SRC);
        for t in 0 to NUM_TGT - 1 loop
          elig := (others => '0');
          for i in 1 to NUM_SRC loop
            if pend_d(i) = '1' and en_d(t)(i) = '1' and prio_d(i) > thr_d(t) then
              elig(i) := '1';
            end if;
          end loop;
          best_q(t) <= winner(elig, ge, NUM_SRC);
          if elig /= (elig'range => '0') then
            irq_q(t) <= '1';
          else
            irq_q(t) <= '0';
          end if;
        end loop;

        pending_q <= pend_d;
        active_q  <= act_d;
        held_q    <= held_d;
        prev_q    <= src and EDGE_M;
        prio_q    <= prio_d;
        en_q      <= en_d;
        thr_q     <= thr_d;

        if rst_n_i = '0' then
          pending_q <= (others => '0');
          active_q  <= (others => '0');
          held_q    <= (others => '0');
          prio_q    <= (others => (others => '0'));
          en_q      <= (others => (others => '0'));
          thr_q     <= (others => (others => '0'));
          best_q    <= (others => (others => '0'));
          irq_q     <= (others => '0');
          -- prev_q follows the sources: a source high during reset is not an edge.
        end if;
      end if;
    end process;

    irq_o <= irq_q;

    ----------------------------------------------------------------------------------------
    u_regs : entity work.reg_bank
      generic map (ADDR_WIDTH => ADDR_WIDTH, NUM_REGS => NREG,
                   REG_ACCESS => all_read_only(NREG), REG_RESET => "")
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
        s_axi_rdata_o => rdata, s_axi_rresp_o => s_axi_rresp_o,
        reg_o => open, reg_i => view,
        wr_o => rb_wr, wr_data_o => rb_wdata, wr_strb_o => rb_wstrb, rd_o => rb_rd);

    s_axi_rdata_o <= rdata;

  end generate gen_ok;

end architecture rtl;
