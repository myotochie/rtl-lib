-- reg_bank: AXI4-Lite slave register bank, NUM_REGS 32-bit registers of type W, R or C.
-- Behavior is defined in ip/reg_bank/spec/SPEC.md. Conventions: docs/CONVENTIONS.md.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.reg_bank_pkg.all;

entity reg_bank is
  generic (
    ADDR_WIDTH : integer := 8;       -- 3 to 32, covers 4 * NUM_REGS bytes
    NUM_REGS   : integer := 4;       -- 1 to 64
    REG_ACCESS     : string  := "WWWW";  -- one of W, R, C per register, register 0 leftmost
    REG_RESET      : string  := ""       -- empty or 8 * NUM_REGS hex digits, register 0 rightmost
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

    reg_o           : out std_logic_vector(32 * NUM_REGS - 1 downto 0);
    reg_i           : in  std_logic_vector(32 * NUM_REGS - 1 downto 0);
    wr_o            : out std_logic_vector(NUM_REGS - 1 downto 0);
    wr_data_o       : out std_logic_vector(31 downto 0);
    wr_strb_o       : out std_logic_vector(3 downto 0);
    rd_o            : out std_logic_vector(NUM_REGS - 1 downto 0)
  );
end entity reg_bank;

architecture rtl of reg_bank is

  constant RESP_OKAY   : std_logic_vector(1 downto 0) := "00";
  constant RESP_SLVERR : std_logic_vector(1 downto 0) := "10";

  constant GENERICS_OK : boolean :=
    NUM_REGS >= 1 and NUM_REGS <= MAX_REGS and ADDR_WIDTH >= 3 and ADDR_WIDTH <= 32
    and addr_fits(ADDR_WIDTH, NUM_REGS) and access_length_ok(REG_ACCESS, NUM_REGS)
    and access_chars_ok(REG_ACCESS) and reset_ok(REG_RESET, NUM_REGS);

begin

  assert NUM_REGS >= 1 and NUM_REGS <= MAX_REGS
    report "reg_bank: NUM_REGS must be 1 to 64" severity failure;
  assert ADDR_WIDTH >= 3 and ADDR_WIDTH <= 32
    report "reg_bank: ADDR_WIDTH must be 3 to 32" severity failure;
  assert addr_fits(ADDR_WIDTH, NUM_REGS)
    report "reg_bank: ADDR_WIDTH too small for NUM_REGS" severity failure;
  assert access_length_ok(REG_ACCESS, NUM_REGS)
    report "reg_bank: REG_ACCESS must have NUM_REGS characters" severity failure;
  assert access_chars_ok(REG_ACCESS)
    report "reg_bank: REG_ACCESS characters must be W, R or C" severity failure;
  assert reset_ok(REG_RESET, NUM_REGS)
    report "reg_bank: REG_RESET must be empty or 8 * NUM_REGS hexadecimal digits" severity failure;

  gen_ok : if GENERICS_OK generate

    constant REG_RESET_V : std_logic_vector(32 * NUM_REGS - 1 downto 0) := reset_vector(REG_RESET, NUM_REGS);

    -- Stored registers (W and C); the bits of R registers are never written.
    signal regs     : std_logic_vector(32 * NUM_REGS - 1 downto 0) := REG_RESET_V;
    -- Value seen by software and by the host: regs for W and C, reg_i for R.
    signal sw_view     : std_logic_vector(32 * NUM_REGS - 1 downto 0);

    -- Write channel state.
    signal aw_full  : std_logic := '0';
    signal aw_hit   : std_logic_vector(NUM_REGS - 1 downto 0) := (others => '0');  -- decoded address, all 0 if unmapped
    signal w_full   : std_logic := '0';
    signal w_data   : std_logic_vector(31 downto 0) := (others => '0');
    signal w_strb   : std_logic_vector(3 downto 0) := (others => '0');
    signal bvalid   : std_logic := '0';
    signal bresp    : std_logic_vector(1 downto 0) := RESP_OKAY;

    -- Read channel state.
    signal rvalid   : std_logic := '0';
    signal rdata    : std_logic_vector(31 downto 0) := (others => '0');
    signal rresp    : std_logic_vector(1 downto 0) := RESP_OKAY;

    -- Host strobes.
    signal wr_q      : std_logic_vector(NUM_REGS - 1 downto 0) := (others => '0');
    signal rd_q      : std_logic_vector(NUM_REGS - 1 downto 0) := (others => '0');
    signal wr_data_q : std_logic_vector(31 downto 0) := (others => '0');
    signal wr_strb_q : std_logic_vector(3 downto 0) := (others => '0');

    signal awready  : std_logic;
    signal wready   : std_logic;
    signal arready  : std_logic;

    -- Register index of a byte address, or NUM_REGS if the address is unmapped.
    function index_of(addr : std_logic_vector) return integer is
      variable idx : integer;
    begin
      idx := to_integer(unsigned(addr(addr'high downto 2)));
      if idx < NUM_REGS then
        return idx;
      else
        return NUM_REGS;
      end if;
    end function;

  begin

    gen_view : for k in 0 to NUM_REGS - 1 generate
      gen_r : if access_of(REG_ACCESS, k) = 'R' generate
        sw_view(32 * k + 31 downto 32 * k) <= reg_i(32 * k + 31 downto 32 * k);
      else generate
        sw_view(32 * k + 31 downto 32 * k) <= regs(32 * k + 31 downto 32 * k);
      end generate gen_r;
    end generate gen_view;

    -- Ready signals depend on internal state only (SPEC section 4).
    awready <= not aw_full and not bvalid;
    wready  <= not w_full and not bvalid;
    arready <= not rvalid;

    process (clk_i)
      variable do_write : boolean;
      variable ridx     : integer;
      variable lanes    : std_logic_vector(31 downto 0);
      variable clr      : std_logic_vector(31 downto 0);
    begin
      if rising_edge(clk_i) then
        -- The write is performed from the holding registers only, at the edge after both
        -- the address and the data are held (SPEC section 7: short write-enable path).
        do_write := aw_full = '1' and w_full = '1';

        for b in 0 to 3 loop
          lanes(8 * b + 7 downto 8 * b) := (others => w_strb(b));
        end loop;

        wr_q <= (others => '0');
        rd_q <= (others => '0');

        -- Register array: W registers take the written byte lanes; C registers keep their
        -- bits, lose the written ones and gain reg_i (set wins over clear).
        for k in 0 to NUM_REGS - 1 loop
          if access_of(REG_ACCESS, k) = 'W' then
            if do_write and aw_hit(k) = '1' then
              regs(32 * k + 31 downto 32 * k) <=
                (regs(32 * k + 31 downto 32 * k) and not lanes) or (w_data and lanes);
            end if;
          elsif access_of(REG_ACCESS, k) = 'C' then
            if do_write and aw_hit(k) = '1' then
              clr := w_data and lanes;
            else
              clr := (others => '0');
            end if;
            regs(32 * k + 31 downto 32 * k) <=
              (regs(32 * k + 31 downto 32 * k) and not clr) or reg_i(32 * k + 31 downto 32 * k);
          end if;
        end loop;

        -- Write channel: capture address (decoded one-hot) and data, then write.
        if s_axi_awvalid_i = '1' and awready = '1' then
          aw_full <= '1';
          aw_hit  <= (others => '0');
          if index_of(s_axi_awaddr_i) < NUM_REGS then
            aw_hit(index_of(s_axi_awaddr_i)) <= '1';
          end if;
        end if;
        if s_axi_wvalid_i = '1' and wready = '1' then
          w_full <= '1';
          w_data <= s_axi_wdata_i;
          w_strb <= s_axi_wstrb_i;
        end if;
        if do_write then
          aw_full <= '0';
          w_full  <= '0';
          bvalid  <= '1';
          if aw_hit = (aw_hit'range => '0') then
            bresp <= RESP_SLVERR;
          else
            bresp <= RESP_OKAY;
          end if;
          wr_q      <= aw_hit;
          wr_data_q <= w_data;
          wr_strb_q <= w_strb;
        elsif bvalid = '1' and s_axi_bready_i = '1' then
          bvalid <= '0';
        end if;

        -- Read channel.
        if s_axi_arvalid_i = '1' and arready = '1' then
          ridx   := index_of(s_axi_araddr_i);
          rvalid <= '1';
          if ridx < NUM_REGS then
            rdata      <= sw_view(32 * ridx + 31 downto 32 * ridx);
            rresp      <= RESP_OKAY;
            rd_q(ridx) <= '1';
          else
            rdata <= (others => '0');
            rresp <= RESP_SLVERR;
          end if;
        elsif rvalid = '1' and s_axi_rready_i = '1' then
          rvalid <= '0';
        end if;

        if rst_n_i = '0' then
          regs    <= REG_RESET_V;
          aw_full <= '0';
          w_full  <= '0';
          bvalid  <= '0';
          rvalid  <= '0';
          wr_q    <= (others => '0');
          rd_q    <= (others => '0');
        end if;
      end if;
    end process;

    s_axi_awready_o <= awready;
    s_axi_wready_o  <= wready;
    s_axi_bvalid_o  <= bvalid;
    s_axi_bresp_o   <= bresp;
    s_axi_arready_o <= arready;
    s_axi_rvalid_o  <= rvalid;
    s_axi_rdata_o   <= rdata;
    s_axi_rresp_o   <= rresp;

    reg_o     <= sw_view;
    wr_o      <= wr_q;
    wr_data_o <= wr_data_q;
    wr_strb_o <= wr_strb_q;
    rd_o      <= rd_q;

  end generate gen_ok;

end architecture rtl;
