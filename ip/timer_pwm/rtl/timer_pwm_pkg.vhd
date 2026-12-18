-- timer_pwm_pkg: register map and helpers of timer_pwm.
-- Behavior is defined in ip/timer_pwm/spec/SPEC.md. Conventions: docs/CONVENTIONS.md.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package timer_pwm_pkg is

  constant MAX_HART  : integer := 8;
  constant MAX_PWM   : integer := 8;
  constant MAX_WIDTH : integer := 32;   -- largest PWM_WIDTH

  -- Register indexes of reg_bank (byte offset = 4 * index), SPEC section 4.
  constant REG_CTRL       : integer := 0;
  constant REG_TIME_PRESC : integer := 1;
  constant REG_MTIME_LO   : integer := 2;
  constant REG_MTIME_HI   : integer := 3;
  constant REG_MTIP       : integer := 4;
  constant REG_PWM_PRESC  : integer := 5;
  constant REG_PWM_PERIOD : integer := 6;
  constant REG_MSIP0      : integer := 8;    -- MSIP_h at 8 + h
  constant REG_MTIMECMP0  : integer := 16;   -- MTIMECMP_LO_h at 16 + 2h, MTIMECMP_HI_h at 17 + 2h
  constant REG_DUTY0      : integer := 32;   -- PWM_DUTY_c at 32 + c
  constant NUM_REGS       : integer := 40;

  -- Fields of CTRL.
  constant CTRL_TIME_EN  : integer := 0;
  constant CTRL_PWM_EN   : integer := 1;
  constant CTRL_PWM_HOLD : integer := 2;
  constant CTRL_POL0     : integer := 8;     -- PWM_POL(c) at 8 + c

  -- REG_ACCESS string of reg_bank: n characters 'R'.
  function all_read_only(n : integer) return string;

  -- old with the byte lanes enabled by strb replaced by those of data.
  function merge(old, data : std_logic_vector(31 downto 0); strb : std_logic_vector(3 downto 0))
    return std_logic_vector;

end package timer_pwm_pkg;

package body timer_pwm_pkg is

  function all_read_only(n : integer) return string is
    variable s : string(1 to n) := (others => 'R');
  begin
    return s;
  end function;

  function merge(old, data : std_logic_vector(31 downto 0); strb : std_logic_vector(3 downto 0))
    return std_logic_vector is
    variable v : std_logic_vector(31 downto 0) := old;
  begin
    for b in 0 to 3 loop
      if strb(b) = '1' then
        v(8 * b + 7 downto 8 * b) := data(8 * b + 7 downto 8 * b);
      end if;
    end loop;
    return v;
  end function;

end package body timer_pwm_pkg;
