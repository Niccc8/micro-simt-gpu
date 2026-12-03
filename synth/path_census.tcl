# path_census.tcl - worst setup slack per source/destination module of the core clock, so the
# paths that limit a higher clock can be counted by block.
# Usage: quartus_sta -t path_census.tcl [revision] [npaths]
set rev [lindex $argv 0]
if {$rev eq ""} { set rev mgpu }
set n [lindex $argv 1]
if {$n eq ""} { set n 3000 }
project_open mgpu -revision $rev
create_timing_netlist -model slow
read_sdc
update_timing_netlist
set clk [lindex [get_object_info -name [get_clocks *pll1|clk\[0\]]] 0]
set out [open path_census_$rev.txt w]
foreach_in_collection p [get_timing_paths -setup -npaths $n -pairs_only -from_clock $clk -to_clock $clk] {
  puts $out "[get_path_info $p -slack] [get_path_info $p -data_delay] [get_node_info -name [get_path_info $p -from]] [get_node_info -name [get_path_info $p -to]]"
}
close $out
delete_timing_netlist
project_close
