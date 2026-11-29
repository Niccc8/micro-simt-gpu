# critical_paths.tcl - print the worst setup paths of the core clock.
# Usage: quartus_sta -t critical_paths.tcl [revision]   (default revision: mgpu)
set rev [lindex $argv 0]
if {$rev eq ""} { set rev mgpu }
project_open mgpu -revision $rev
create_timing_netlist -model slow
read_sdc
update_timing_netlist
set clk [lindex [get_object_info -name [get_clocks *pll1|clk\[0\]]] 0]
report_timing -setup -npaths 12 -detail summary -from_clock $clk -to_clock $clk -file critical_paths_$rev.txt
report_timing -setup -npaths 1 -detail path_only -from_clock $clk -to_clock $clk -file critical_path_detail_$rev.txt
delete_timing_netlist
project_close
