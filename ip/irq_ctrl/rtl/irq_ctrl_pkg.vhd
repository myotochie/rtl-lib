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

  -- Arbitration: 32 keys indexed by source ID; key 0 means "not eligible".
  type key_array_t is array (0 to 31) of unsigned(MAX_PRIO - 1 downto 0);
  -- ID with the largest key, lowest ID among equal keys, 0 if every key is 0. Balanced tree.
  function best_id(keys : key_array_t) return unsigned;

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

  function best_id(keys : key_array_t) return unsigned is
    type id_array_t is array (0 to 31) of unsigned(4 downto 0);
    variable k  : key_array_t := keys;
    variable id : id_array_t;
    variable w  : integer;
  begin
    for i in 0 to 31 loop
      id(i) := to_unsigned(i, 5);
    end loop;
    -- Level l halves the candidates: node p takes the right child (2p+1) only if its key is
    -- strictly larger, so the left (lower) ID wins ties. In place: p <= 2p.
    w := 16;
    for l in 0 to 4 loop
      for p in 0 to 15 loop
        if p < w then
          if k(2 * p + 1) > k(2 * p) then
            k(p)  := k(2 * p + 1);
            id(p) := id(2 * p + 1);
          else
            k(p)  := k(2 * p);
            id(p) := id(2 * p);
          end if;
        end if;
      end loop;
      w := w / 2;
    end loop;
    return id(0);
  end function;

end package body irq_ctrl_pkg;
