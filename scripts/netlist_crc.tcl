# netlist_crc.tcl
# Synthesis of crc for one parameter set, then export of the functional netlist and of the
# power-up value (INIT property) of each bit of the CRC register. Called by
# scripts/vivado_crc.py netlist; not meant to be run alone.
#
# Arguments: <OUT_DIR> <CRC_WIDTH> <DATA_WIDTH> <POLY> <INIT> <XOROUT> <REFIN> <REFOUT>

lassign $argv out w dw poly init xorout refin refout
file mkdir $out

read_vhdl -vhdl2008 ip/crc/rtl/crc_pkg.vhd
read_vhdl -vhdl2008 ip/crc/rtl/crc.vhd

synth_design -top crc -part xc7z010clg400-1 -mode out_of_context \
    -generic CRC_WIDTH=$w -generic DATA_WIDTH=$dw \
    -generic "POLY=\"$poly\"" -generic "INIT=\"$init\"" -generic "XOROUT=\"$xorout\"" \
    -generic REFIN=$refin -generic REFOUT=$refout
opt_design

write_verilog -force -mode funcsim "$out/crc_net.v"

set fh [open "$out/state_init.txt" w]
foreach c [get_cells -hierarchical -filter {NAME =~ *state_reg*}] {
    if {[regexp {state_reg\[(\d+)\]} [get_property NAME $c] -> bit]} {
        puts $fh "$bit [get_property REF_NAME $c] [get_property INIT $c]"
    }
}
close $fh
puts "NETLIST_DONE $out"
