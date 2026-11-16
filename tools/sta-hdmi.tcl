# SPDX-License-Identifier: GPL-2.0-or-later
#
# MiSTerStation menu core: timing of the HDMI clock domain at the pixel
# clocks of Main's standard modes, on the compiled core.
#
#   quartus_sta -t tools/sta-hdmi.tcl [MHz ...]    (default 148.5 185.203 209.318)
#
# The build constrains pll_hdmi at its default output (148.5 MHz, 1080p60);
# Main reprograms it at run time for the other modes, up to 185.203 MHz
# (mode 12, 1920x1440@60) and 209.318 MHz (mode 13, 2048x1536@60). This
# script re-analyses the fitted netlist (slow 1100 mV 100 C model, as the
# build's report) with the HDMI clock redefined at each frequency (the
# project's SDC files, the HDMI clock generated from pll_hdmi's VCO at the
# frequency instead of VCO / 3), and writes, per frequency, the worst
# setup and hold slacks of the HDMI clock, of the paths ending in the
# compositor, and the worst paths, into output_files/hdmi-<MHz>.sta.txt.
# tools/build.sh runs it after the build; run alone, Quartus Lite may
# rewrite menu.qsf's LAST_QUARTUS_VERSION (git checkout menu.qsf).
#
# Copyright (C) 2026 MiSTerStation contributors

set freqs $quartus(args)
if {![llength $freqs]} { set freqs {148.5 185.203 209.318} }

set hdmi {pll_hdmi|pll_hdmi_inst|altera_pll_i|cyclonev_pll|counter[0].output_counter|divclk}
set vco  {pll_hdmi|pll_hdmi_inst|altera_pll_i|cyclonev_pll|counter[0].output_counter|vco0ph[0]}
# the VCO at 50 MHz * 4563 / 512 (pll_hdmi's default configuration)
set vco_mhz [expr {50.0 * 4563 / 512}]

project_open menu -revision menu

# the project's SDC files, the HDMI clock redefined after derive_pll_clocks
proc sdc_for {mhz} {
	global hdmi vco vco_mhz
	set m [expr {round($mhz / $vco_mhz * 100000)}]
	set f [open sys/sys_top.sdc r]
	set top [read $f]
	close $f
	set over "derive_pll_clocks\ncreate_generated_clock -name {$hdmi} -source \[get_pins {$vco}\] -multiply_by $m -divide_by 100000 \[get_pins {$hdmi}\]\n"
	set n [string first "derive_pll_clocks" $top]
	set top "[string range $top 0 [expr {$n - 1}]]$over[string range $top [expr {$n + 17}] end]"
	set out "output_files/hdmi-$mhz.sdc"
	set f [open $out w]
	puts $f $top
	set g [open rtl/mst/mst.sdc r]
	puts $f [read $g]
	close $g
	close $f
	return $out
}

proc slack {kind args} {
	set r [eval report_timing -$kind -npaths 1 $args]
	return [lindex $r 1]
}

foreach mhz $freqs {
	set sdc [sdc_for $mhz]
	create_timing_netlist -model slow
	read_sdc $sdc
	update_timing_netlist
	set clk [get_clocks $hdmi]
	set period [get_clock_info -period $clk]
	set rpt "output_files/hdmi-$mhz.sta.txt"
	file delete $rpt
	set s_all [slack setup -from_clock $clk -to_clock $clk]
	set h_all [slack hold  -from_clock $clk -to_clock $clk]
	set s_mst [slack setup -from_clock $clk -to_clock $clk -to [get_registers {*mst_compositor:compositor*}]]
	set h_mst [slack hold  -from_clock $clk -to_clock $clk -to [get_registers {*mst_compositor:compositor*}]]
	set line [format "HDMI clock %s MHz (period %.3f ns): setup %+.3f ns, hold %+.3f ns; paths ending in the compositor: setup %+.3f ns, hold %+.3f ns" \
		$mhz $period $s_all $h_all $s_mst $h_mst]
	puts $line
	set f [open $rpt w]
	puts $f $line
	close $f
	report_timing -setup -from_clock $clk -to_clock $clk -npaths 10 -detail summary -file $rpt -append
	report_timing -setup -from_clock $clk -to_clock $clk -to [get_registers {*mst_compositor:compositor*}] -npaths 10 -detail summary -file $rpt -append
	report_timing -setup -from_clock $clk -to_clock $clk -npaths 1 -detail full_path -file $rpt -append
	delete_timing_netlist
}
project_close
