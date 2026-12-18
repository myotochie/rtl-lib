# netlist_timer_pwm.tcl
# Synthesis of timer_pwm for one parameter set, then export of the functional VHDL netlist.
# Called by scripts/vivado_timer_pwm.py netlist; not meant to be run alone.
#
# Arguments: <FILELIST> <OUT_DIR> <NUM_HART> <NUM_PWM> <PWM_WIDTH> <ADDR_WIDTH>

lassign $argv filelist out nh np pw aw
file mkdir $out

set fh [open $filelist r]
foreach f [split [string trim [read $fh]] "\n"] {
    read_vhdl -vhdl2008 [string trim $f]
}
close $fh

synth_design -top timer_pwm -part xc7z010clg400-1 -mode out_of_context \
    -generic NUM_HART=$nh -generic NUM_PWM=$np -generic PWM_WIDTH=$pw -generic ADDR_WIDTH=$aw
opt_design

write_vhdl -force -mode funcsim "$out/timer_pwm_net.vhd"
puts "NETLIST_DONE $out"
