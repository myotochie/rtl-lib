# netlist_irq_ctrl.tcl
# Synthesis of irq_ctrl for one parameter set, then export of the functional VHDL netlist.
# Called by scripts/vivado_irq_ctrl.py netlist; not meant to be run alone.
#
# Arguments: <FILELIST> <OUT_DIR> <NUM_SRC> <NUM_TGT> <PRIO_WIDTH> <SRC_MODE> <ADDR_WIDTH>

lassign $argv filelist out nsrc ntgt pw mode aw
file mkdir $out

set fh [open $filelist r]
foreach f [split [string trim [read $fh]] "\n"] {
    read_vhdl -vhdl2008 [string trim $f]
}
close $fh

synth_design -top irq_ctrl -part xc7z010clg400-1 -mode out_of_context \
    -generic NUM_SRC=$nsrc -generic NUM_TGT=$ntgt -generic PRIO_WIDTH=$pw \
    -generic "SRC_MODE=\"$mode\"" -generic ADDR_WIDTH=$aw
opt_design

write_vhdl -force -mode funcsim "$out/irq_ctrl_net.vhd"
puts "NETLIST_DONE $out"
