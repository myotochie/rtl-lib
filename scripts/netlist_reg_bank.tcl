# netlist_reg_bank.tcl
# Synthesis of reg_bank for one parameter set, then export of the functional VHDL netlist.
# Called by scripts/vivado_reg_bank.py netlist; not meant to be run alone.
#
# Arguments: <OUT_DIR> <ADDR_WIDTH> <NUM_REGS> <REG_ACCESS> <REG_RESET or ->

lassign $argv out aw n access reset
file mkdir $out

read_vhdl -vhdl2008 ip/reg_bank/rtl/reg_bank_pkg.vhd
read_vhdl -vhdl2008 ip/reg_bank/rtl/reg_bank.vhd

set generics [list -generic ADDR_WIDTH=$aw -generic NUM_REGS=$n -generic "REG_ACCESS=\"$access\""]
if {$reset ne "-"} {
    lappend generics -generic "REG_RESET=\"$reset\""
}
synth_design -top reg_bank -part xc7z010clg400-1 -mode out_of_context {*}$generics
opt_design

write_vhdl -force -mode funcsim "$out/reg_bank_net.vhd"
puts "NETLIST_DONE $out"
