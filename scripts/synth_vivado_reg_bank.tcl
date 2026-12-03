# synth_vivado_reg_bank.tcl
# Out-of-context synthesis and implementation of reg_bank, to get area and fmax (SPEC section 8).
# Usually run through scripts/vivado_reg_bank.py synth.
#
# Run from the repository root, in cmd after settings64.bat:
#   vivado -mode batch -nolog -nojournal -source scripts/synth_vivado_reg_bank.tcl -tclargs n4 8 4 WRCW - 4.0
#
# Arguments: <LABEL> <ADDR_WIDTH> <NUM_REGS> <REG_ACCESS> <REG_RESET or -> <PERIOD_NS>
# Raw reports: build/vivado/reg_bank_<LABEL>_<PERIOD_NS>ns/
#
# Constraints: one clock clk_i, I/O delays 0 ns.

if {[llength $argv] != 6} {
    puts "usage: ... -tclargs <LABEL> <ADDR_WIDTH> <NUM_REGS> <REG_ACCESS> <REG_RESET or -> <PERIOD_NS>"
    exit 1
}
lassign $argv label aw n access reset period
if {![string is double -strict $period] || $period <= 0} {
    puts "PERIOD_NS must be a positive number, got '$period'"
    exit 1
}
set period [expr {double($period)}]

set part xc7z010clg400-1
set tag  "reg_bank_${label}_${period}ns"
set out  "build/vivado/$tag"
file mkdir $out

read_vhdl -vhdl2008 ip/reg_bank/rtl/reg_bank_pkg.vhd
read_vhdl -vhdl2008 ip/reg_bank/rtl/reg_bank.vhd

set generics [list -generic ADDR_WIDTH=$aw -generic NUM_REGS=$n -generic "REG_ACCESS=\"$access\""]
if {$reset ne "-"} {
    lappend generics -generic "REG_RESET=\"$reset\""
}
synth_design -top reg_bank -part $part -mode out_of_context {*}$generics

create_clock -name clk -period $period [get_ports clk_i]
set_input_delay  0 -clock clk [get_ports -filter {DIRECTION == IN && NAME != clk_i}]
set_output_delay 0 -clock clk [get_ports -filter {DIRECTION == OUT}]

opt_design
place_design
route_design

report_utilization    -file "$out/utilization.rpt"
report_timing_summary -file "$out/timing_summary.rpt"

proc grab {text pattern} {
    if {[regexp $pattern $text -> value]} { return $value }
    return "n/a"
}

proc setup_slack {} {
    set paths [get_timing_paths -setup -max_paths 1]
    if {[llength $paths] == 0} { return "n/a" }
    return [get_property SLACK $paths]
}

# Hold slack between registers only (port hold slack is an out-of-context artifact).
proc hold_reg {} {
    set paths [get_timing_paths -hold -max_paths 1 -from [all_registers] -to [all_registers]]
    if {[llength $paths] == 0} { return "n/a" }
    return [get_property SLACK $paths]
}

set util [report_utilization -return_string]
set lut  [grab $util {\|\s*(?:Slice|CLB) LUTs\*?\s*\|\s*(\d+)\s*\|}]
set ff   [grab $util {\|\s*(?:Slice|CLB) Registers\s*\|\s*(\d+)\s*\|}]
set bram [grab $util {\|\s*Block RAM Tile\s*\|\s*([0-9.]+)\s*\|}]
set dsp  [grab $util {\|\s*DSPs\s*\|\s*(\d+)\s*\|}]

set wns [setup_slack]
set whs [hold_reg]
if {$wns eq "n/a"} {
    set fmax "n/a"
    set flag "NO_PATH"
} else {
    set fmax [format %.1f [expr {1000.0 / ($period - $wns)}]]
    set flag [expr {$wns >= 0 ? "MET" : "VIOLATED"}]
}

puts ""
puts "RESULT $tag: NUM_REGS=$n REG_ACCESS=$access LUT=$lut FF=$ff BRAM=$bram DSP=$dsp TIMING=$flag at $fmax MHz (WNS $wns ns at $period ns), WHS_reg=$whs ns (part $part, Vivado [version -short])"
