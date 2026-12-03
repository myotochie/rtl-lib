-- reg_bank_pkg: parsing and checking of the string generics of reg_bank.
-- Behavior is defined in ip/reg_bank/spec/SPEC.md. Conventions: docs/CONVENTIONS.md.
-- Strings may have any index range (literal, GHDL -g, Vivado -generic): loops use 'low/'high only.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package reg_bank_pkg is

  constant MAX_REGS : integer := 64;

  -- ADDR_WIDTH covers 4 * num_regs bytes (computed without 2**ADDR_WIDTH, which overflows at 32).
  function addr_fits(addr_width, num_regs : integer) return boolean;

  -- ACCESS: exactly num_regs characters, each W, R or C.
  function access_length_ok(acc : string; num_regs : integer) return boolean;
  function access_chars_ok(acc : string) return boolean;
  -- Access character of register k (k = 0 is the leftmost character).
  function access_of(acc : string; k : integer) return character;

  -- RESET: empty, or 8 * num_regs hexadecimal digits with optional '_' separators.
  function reset_ok(rst : string; num_regs : integer) return boolean;
  -- Reset vector, register k in bits 32k+31 downto 32k (rightmost digit is bit 0).
  function reset_vector(rst : string; num_regs : integer) return std_logic_vector;

end package reg_bank_pkg;

package body reg_bank_pkg is

  function is_hex(c : character) return boolean is
  begin
    return (c >= '0' and c <= '9') or (c >= 'A' and c <= 'F') or (c >= 'a' and c <= 'f');
  end function;

  function hex_value(c : character) return natural is
  begin
    if c >= '0' and c <= '9' then
      return character'pos(c) - character'pos('0');
    elsif c >= 'A' and c <= 'F' then
      return character'pos(c) - character'pos('A') + 10;
    elsif c >= 'a' and c <= 'f' then
      return character'pos(c) - character'pos('a') + 10;
    else
      return 0;
    end if;
  end function;

  function addr_fits(addr_width, num_regs : integer) return boolean is
    variable span : integer := 1;   -- 2**addr_width, saturated
  begin
    for i in 1 to addr_width loop
      if span < 4 * MAX_REGS then
        span := span * 2;
      end if;
    end loop;
    return 4 * num_regs <= span;
  end function;

  function access_length_ok(acc : string; num_regs : integer) return boolean is
  begin
    return acc'length = num_regs;
  end function;

  function access_chars_ok(acc : string) return boolean is
  begin
    for i in acc'low to acc'high loop
      if acc(i) /= 'W' and acc(i) /= 'R' and acc(i) /= 'C' then
        return false;
      end if;
    end loop;
    return true;
  end function;

  function access_of(acc : string; k : integer) return character is
  begin
    if acc'ascending then
      return acc(acc'low + k);
    else
      return acc(acc'high - k);
    end if;
  end function;

  function reset_ok(rst : string; num_regs : integer) return boolean is
    variable digits : natural := 0;
  begin
    if rst'length = 0 then
      return true;
    end if;
    for i in rst'low to rst'high loop
      if is_hex(rst(i)) then
        digits := digits + 1;
      elsif rst(i) /= '_' then
        return false;
      end if;
    end loop;
    return digits = 8 * num_regs;
  end function;

  function reset_vector(rst : string; num_regs : integer) return std_logic_vector is
    variable v   : std_logic_vector(32 * num_regs - 1 downto 0) := (others => '0');
    variable pos : natural := 0;       -- index of the next 4-bit digit, from the right
    variable i   : integer;
    variable d   : unsigned(3 downto 0);
  begin
    if rst'length = 0 or not reset_ok(rst, num_regs) then
      return v;
    end if;
    -- Walk from the rightmost character to the leftmost one, whatever the string direction.
    for n in 0 to rst'length - 1 loop
      if rst'ascending then
        i := rst'high - n;
      else
        i := rst'low + n;
      end if;
      if is_hex(rst(i)) then
        d := to_unsigned(hex_value(rst(i)), 4);
        v(4 * pos + 3 downto 4 * pos) := std_logic_vector(d);
        pos := pos + 1;
      end if;
    end loop;
    return v;
  end function;

end package body reg_bank_pkg;
