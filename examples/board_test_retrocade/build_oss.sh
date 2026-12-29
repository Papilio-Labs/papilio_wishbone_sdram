#!/bin/bash
# OSS flow build (yosys synth_gowin -> nextpnr-himbaechel -> gowin_pack).
# usage: build_oss.sh <phase_deg> <lvcmos33|noiotype> [hdmi_gateware_dir]
#   phase_deg: 0 90 180 225 270  (22.5 deg per rPLL PSDA step)
# The HDMI library's text RAMs do not infer BSRAM in Yosys; use a copy patched with
# oss-flow-test/hdmi-textram/text-ram-inference.patch (default dir below).
set -e
DEG=${1:-0}; IOV=${2:-lvcmos33}
HDMI=${3:-C:/development/sdram-bringup-build/hdmi/gateware}
HERE=$(cd "$(dirname "$0")" && pwd -W)
OUT=${OUT:-C:/development/sdram-bringup-build/oss54inv_${DEG}_${IOV}}
export PATH=/c/oss-cad-suite/lib:/c/oss-cad-suite/bin:$PATH
case $DEG in 0) P=0000;; 90) P=0100;; 180) P=1000;; 225) P=1010;; 270) P=1100;; *) echo bad phase; exit 2;; esac
mkdir -p "$OUT"; cd "$OUT"
LIB=$HERE/../../gateware
HDMI_SRC=$(ls $HDMI/*.v | grep -v -E "wb_text_mode|wb_hdmi_colorbar|color_bar|wb_video_ctrl|TMDS_rPLL_2|gowin_rpll" | tr "\n" " ")
cat > sdc.sdc <<SDC
create_clock -name clk_sdram -period ${SDRAM_PERIOD:-18.6} [get_nets clk_sdram]
SDC
cat > synth.ys <<YS
read_verilog -sv -DPSDA_VAL=4'b$P -DPHASE_DEG=$DEG -DPIN_CLK_INV $HERE/top.v $HERE/sdram_bist_driver.v $LIB/papilio_sdram_wb.v $LIB/papilio_sdram_ctrl.v $LIB/papilio_sdram_verify.v $HDMI_SRC
hierarchy -top top
synth_gowin -top top -family gw2a -json top.json
tee -o stat.txt stat
YS
{ time yosys -q -l synth.log synth.ys; } 2> synth.time
{ time nextpnr-himbaechel --json top.json --write top_pnr.json --device GW2A-LV18PG256C8/I7 \
    --vopt family=GW2A-18 --vopt cst=$HERE/board_test_${IOV}_oss.cst --sdc sdc.sdc --freq 27 \
    --seed 1 --timing-allow-fail > pnr.log 2>&1 ; } 2> pnr.time
gowin_pack -d GW2A-18 -o top.fs top_pnr.json
grep -E "LUT4|DFF|Max frequency|ALU|RAM" pnr.log | tail -20
