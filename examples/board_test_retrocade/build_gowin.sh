#!/bin/bash
# Gowin EDA build of the board self-test.  usage: build_gowin.sh <phase_deg> <lvcmos33|noiotype>
set -e
DEG=${1:-0}; IOV=${2:-lvcmos33}; MHZ=${3:-54}; LT=${4:-1}
HERE=$(cd "$(dirname "$0")" && pwd -W)
LIB=$HERE/../../gateware
HDMI=${HDMI:-C:/development/dev_wishbone_bus/libs/papilio_wishbone_hdmi/gateware}
SFX=""; [ "$MHZ" != 54 ] && SFX="_${MHZ}mhz"; [ "$LT" != 1 ] && SFX="${SFX}_lt$LT"; [ -n "$PROVEN" ] && SFX="${SFX}_proven"; [ -n "$INV" ] && SFX="${SFX}_inv"
OUT=${OUT:-C:/development/sdram-bringup-build/gowin_${DEG}_${IOV}${SFX}}
case $DEG in 0) P=0000;; 90) P=0100;; 180) P=1000;; 225) P=1010;; 270) P=1100;; *) echo bad phase; exit 2;; esac
mkdir -p "$OUT"; cd "$OUT"
sed -e "s/\`define PSDA_VAL 4'b0000/\`define PSDA_VAL 4'b$P/" -e "s/\`define PHASE_DEG 0/\`define PHASE_DEG $DEG/" "$HERE/top.v" > top.v
[ -n "$INV" ] && sed -i "1i \`define PIN_CLK_INV 1" top.v
[ -n "$PROVEN" ] && sed -i "1i \`define PROVEN_PLL 1" top.v
[ "$LT" != 1 ] && sed -i "s/\`define LINETEST 1/\`define LINETEST $LT/" top.v
if [ "$MHZ" = 100 ]; then
  sed -i -e 's/`define PLL_IDIV 0/`define PLL_IDIV 6/' -e 's/`define PLL_FBDIV 1/`define PLL_FBDIV 25/' -e 's/`define PLL_ODIV 16/`define PLL_ODIV 8/' \
         -e 's/`define SD_CAS 2/`define SD_CAS 3/' -e 's/`define SD_TRC 4/`define SD_TRC 6/' -e 's/`define SD_REFRESH 400/`define SD_REFRESH 780/' -e 's/`define SD_INIT 12000/`define SD_INIT 20000/' top.v
fi
cat > sdc.sdc <<SDC
create_clock -name clk27 -period 37.037 [get_ports {clk_27mhz}]
SDC
{
echo 'set_device GW2A-LV18PG256C8/I7 -device_version C'
echo 'add_file -type verilog "top.v"'
for f in "$HERE/sdram_bist_driver.v" $LIB/papilio_sdram_wb.v $LIB/papilio_sdram_ctrl.v $LIB/papilio_sdram_verify.v \
         $HDMI/papilio_hdmi_wb.v $HDMI/video_top_modular.v $HDMI/hdmi_phy_720p.v $HDMI/hdmi_timing.v \
         $HDMI/wb_video_testpattern.v $HDMI/wb_video_text.v $HDMI/wb_video_framebuffer.v $HDMI/testpattern.v \
         $HDMI/TMDS_rPLL.v $HDMI/simple_hdmi_tx.v $HDMI/tmds_encoder.v $HDMI/framebuffer_ram.v $HDMI/char_ram_8x8.v; do
  [ -f "$f" ] && echo "add_file -type verilog \"$f\""
done
echo "add_file -type cst \"$HERE/board_test_${IOV}_gowin.cst\""
echo 'add_file -type sdc "sdc.sdc"'
echo 'set_option -output_base_name top'
echo 'set_option -synthesis_tool gowinsynthesis'
echo 'set_option -top_module top'
echo 'set_option -verilog_std sysv2017'
echo 'set_option -bit_format bin'
for o in mspi sspi ready done i2c cpu; do echo "set_option -use_${o}_as_gpio 1"; done
echo 'run all'
} > build.tcl
"/c/Gowin/Gowin_V1.9.11.03_Education_x64/IDE/bin/gw_sh.exe" build.tcl > gowin.log 2>&1
ls impl/pnr/*.bin impl/pnr/*.rpt.txt 2>/dev/null
