# synth_vivado_irq_ctrl.tcl
# Out-of-context synthesis and implementation of irq_ctrl, to get area and fmax (SPEC section 8).
# Run through scripts/vivado_irq_ctrl.py synth, which writes the file list (scripts/ip_deps.py:
# reg_bank files first, then irq_ctrl) and passes it as the first argument.
#
# Arguments: <FILELIST> <LABEL> <NUM_SRC> <NUM_TGT> <PRIO_WIDTH> <SRC_MODE> <ADDR_WIDTH> <PERIOD_NS>
# Raw reports: build/vivado/irq_ctrl_<LABEL>_<PERIOD_NS>ns/
#
# Constraints: one clock clk_i, I/O delays 0 ns.

if {[llength $argv] != 8} {
    puts "usage: ... -tclargs <FILELIST> <LABEL> <NUM_SRC> <NUM_TGT> <PRIO_WIDTH> <SRC_MODE> <ADDR_WIDTH> <PERIOD_NS>"
    exit 1
}
lassign $argv filelist label nsrc ntgt pw mode aw period
if {![string is double -strict $period] || $period <= 0} {
    puts "PERIOD_NS must be a positive number, got '$period'"
    exit 1
}
set period [expr {double($period)}]

set part xc7z010clg400-1
set tag  "irq_ctrl_${label}_${period}ns"
set out  "build/vivado/$tag"
file mkdir $out

set fh [open $filelist r]
foreach f [split [string trim [read $fh]] "\n"] {
    read_vhdl -vhdl2008 [string trim $f]
}
close $fh

synth_design -top irq_ctrl -part $part -mode out_of_context \
    -generic NUM_SRC=$nsrc -generic NUM_TGT=$ntgt -generic PRIO_WIDTH=$pw \
    -generic "SRC_MODE=\"$mode\"" -generic ADDR_WIDTH=$aw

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
puts "RESULT $tag: NUM_SRC=$nsrc NUM_TGT=$ntgt PRIO_WIDTH=$pw LUT=$lut FF=$ff BRAM=$bram DSP=$dsp TIMING=$flag at $fmax MHz (WNS $wns ns at $period ns), WHS_reg=$whs ns (part $part, Vivado [version -short])"
