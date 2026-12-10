-- irq_ctrl_pkg: register map, generic checks and arbitration of irq_ctrl.
-- Behavior is defined in ip/irq_ctrl/spec/SPEC.md. Conventions: docs/CONVENTIONS.md.
-- Strings may have any index range (literal, GHDL -g, Vivado -generic): loops use 'low/'high only.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package irq_ctrl_pkg is

  constant MAX_SRC  : integer := 31;
  constant MAX_TGT  : integer := 8;
  constant MAX_PRIO : integer := 8;      -- largest PRIO_WIDTH; priorities are stored on 8 bits

  -- Register indexes of reg_bank (byte offset = 4 * index), SPEC section 4.
  constant REG_PENDING : integer := 0;
  constant REG_ACTIVE  : integer := 1;
  constant REG_PRIO0   : integer := 2;   -- PRIORITY_0 to PRIORITY_7: 2 to 9
  function reg_enable(t : integer) return integer;
  function reg_threshold(t : integer) return integer;
  function reg_claim(t : integer) return integer;
  function num_regs(num_tgt : integer) return integer;

  -- SRC_MODE: exactly num_src characters, each L or E; source i (1-based) is the i-th from the left.
  function mode_length_ok(mode : string; num_src : integer) return boolean;
  function mode_chars_ok(mode : string) return boolean;
  function mode_of(mode : string; i : integer) return character;

  -- REG_ACCESS string of reg_bank: n characters 'R'.
  function all_read_only(n : integer) return string;

  -- Priorities indexed by source ID (ID 0 unused).
  type prio_array_t is array (0 to 31) of unsigned(MAX_PRIO - 1 downto 0);

  -- Arbitration matrix (SPEC section 7): ge(i)(j) = '1' when source i wins against source j
  -- on priority alone, defined for 1 <= i < j <= n: prio(i) >= prio(j) (the lower ID wins ties).
  -- It does not depend on the target, so it is computed once for all targets.
  type ge_matrix_t is array (0 to 31) of std_logic_vector(0 to 31);
  function prio_ge(prio : prio_array_t; n : integer) return ge_matrix_t;

  -- Winner among the eligible sources (elig bit i for ID i, 1 <= i <= n): the source that no
  -- other eligible source beats, encoded as its ID; 0 when no source is eligible.
  function winner(elig : std_logic_vector(31 downto 0); ge : ge_matrix_t; n : integer) return unsigned;

end package irq_ctrl_pkg;

package body irq_ctrl_pkg is

  function reg_enable(t : integer) return integer is
  begin
    return 10 + 3 * t;
  end function;

  function reg_threshold(t : integer) return integer is
  begin
    return 11 + 3 * t;
  end function;

  function reg_claim(t : integer) return integer is
  begin
    return 12 + 3 * t;
  end function;

  function num_regs(num_tgt : integer) return integer is
  begin
    return 10 + 3 * num_tgt;
  end function;

  function mode_length_ok(mode : string; num_src : integer) return boolean is
  begin
    return mode'length = num_src;
  end function;

  function mode_chars_ok(mode : string) return boolean is
  begin
    for i in mode'low to mode'high loop
      if mode(i) /= 'L' and mode(i) /= 'E' then
        return false;
      end if;
    end loop;
    return true;
  end function;

  function mode_of(mode : string; i : integer) return character is
  begin
    if i < 1 or i > mode'length then
      return 'L';
    elsif mode'ascending then
      return mode(mode'low + i - 1);
    else
      return mode(mode'high - i + 1);
    end if;
  end function;

  function all_read_only(n : integer) return string is
    variable s : string(1 to n) := (others => 'R');
  begin
    return s;
  end function;

  function prio_ge(prio : prio_array_t; n : integer) return ge_matrix_t is
    variable ge : ge_matrix_t := (others => (others => '0'));
  begin
    for i in 1 to 31 loop
      for j in i + 1 to 31 loop
        if j <= n and prio(i) >= prio(j) then
          ge(i)(j) := '1';
        end if;
      end loop;
    end loop;
    return ge;
  end function;

  function winner(elig : std_logic_vector(31 downto 0); ge : ge_matrix_t; n : integer) return unsigned is
    variable win : std_logic_vector(31 downto 0) := (others => '0');
    variable id  : unsigned(4 downto 0) := (others => '0');
  begin
    -- Source i survives against every other eligible source j: j < i must not win on
    -- priority (ge(j)(i) = 0), j > i must lose (ge(i)(j) = 1). Exactly one survivor when
    -- some source is eligible, since the order is total.
    for i in 1 to 31 loop
      if i <= n then
        win(i) := elig(i);
        for j in 1 to 31 loop
          if j <= n and j < i then
            win(i) := win(i) and not (elig(j) and ge(j)(i));
          elsif j <= n and j > i then
            win(i) := win(i) and not (elig(j) and not ge(i)(j));
          end if;
        end loop;
      end if;
    end loop;
    -- One-hot to binary: bit b of the ID is the OR of the winners whose ID has bit b set.
    for b in 0 to 4 loop
      for i in 1 to 31 loop
        if (i / 2 ** b) mod 2 = 1 and win(i) = '1' then
          id(b) := '1';
        end if;
      end loop;
    end loop;
    return id;
  end function;

end package body irq_ctrl_pkg;
