// SPDX-License-Identifier: MIT
// top.v - SDRAM library board self-test for the Papilio Retrocade (W9825G6KH-6, GW2A-18C)
//
// rPLL 27 MHz -> ~100.3 MHz, papilio_sdram_wb, sdram_bist_driver, papilio_hdmi_wb (text).
// Build-time options (pass as -D to yosys / Gowin "verilog_define"):
//   PSDA_VAL  4-bit rPLL phase code for the sdram_clk pin (22.5 deg per step), default 0
//   PHASE_DEG phase shown on screen, default 0
// The controller runs on CLKOUT (phase 0); only the pin clock is shifted (CLKOUTP).

`ifndef PSDA_VAL
`define PSDA_VAL 4'b0000
`endif
`ifndef PHASE_DEG
`define PHASE_DEG 0
`endif
// SDRAM clock: 27 * (FBDIV+1) / (IDIV+1).  54 MHz default (27*2/1, VCO 864 MHz); the build script patches these for 100.29 MHz.
`define PLL_IDIV 0
`define PLL_FBDIV 1
`define PLL_ODIV 16
`define SD_REFRESH 400
`define SD_INIT 12000
`define SD_CAS 2
`define SD_TRC 4
`ifndef LINETEST
`define LINETEST 1
`endif

module top (
    input  wire clk_27mhz,
    output wire       O_tmds_clk_p,
    output wire       O_tmds_clk_n,
    output wire [2:0] O_tmds_data_p,
    output wire [2:0] O_tmds_data_n,
    output wire [12:0] sdram_addr,
    output wire [1:0]  sdram_ba,
    inout  wire [15:0] sdram_dq,
    output wire        sdram_clk,
    output wire        sdram_cke,
    output wire        sdram_cs_n,
    output wire        sdram_ras_n,
    output wire        sdram_cas_n,
    output wire        sdram_we_n,
    output wire [1:0]  sdram_dqm
);
    wire clk = clk_27mhz;

    // ---- PLL: 27 * 26 / 7 = 100.29 MHz (IP-generator parameters from dev_wishbone_bus) ----
    wire clk_sdram, clk_sdram_pin, pll_lock;
`ifdef PROVEN_PLL
    // Exact clocking of the working Mega Drive core: video PLL 27 -> 155.25 MHz, main PLL 155.25 * 9/26 = 53.74 MHz,
    // pin clock CLKOUTP at 180 degrees.
    wire vid_lock, unused_p, unused_d, unused_d3, unused_d3b, unused_ser;
    wire clk_serial;
    rPLL #(.FCLKIN("27"), .IDIV_SEL(3), .FBDIV_SEL(22), .ODIV_SEL(4), .CLKFB_SEL("internal"), .DEVICE("GW2A-18C")) u_pll_vid (
        .CLKIN(clk), .CLKOUT(clk_serial), .CLKOUTP(unused_p), .CLKOUTD(unused_d), .CLKOUTD3(unused_d3), .LOCK(vid_lock),
        .RESET(1'b0), .RESET_P(1'b0), .CLKFB(1'b0), .FBDSEL(6'b0), .IDSEL(6'b0), .ODSEL(6'b0), .PSDA(4'b0), .DUTYDA(4'b0), .FDLY(4'b0));
    wire unused_z80;
    rPLL #(.FCLKIN("155.25"), .IDIV_SEL(25), .FBDIV_SEL(8), .ODIV_SEL(16), .PSDA_SEL("1000"), .DUTYDA_SEL("1000"),
           .DYN_SDIV_SEL(2), .CLKFB_SEL("internal"), .CLKOUTD_SRC("CLKOUT"), .DEVICE("GW2A-18C")) u_pll_sdram (
        .CLKIN(clk_serial), .CLKOUT(clk_sdram), .CLKOUTP(clk_sdram_pin), .CLKOUTD(unused_z80), .CLKOUTD3(unused_d3b), .LOCK(pll_lock),
        .RESET(!vid_lock), .RESET_P(1'b0), .CLKFB(1'b0), .FBDSEL(6'b0), .IDSEL(6'b0), .ODSEL(6'b0), .PSDA(4'b0), .DUTYDA(4'b0), .FDLY(4'b0));
`else
    rPLL #(
        .FCLKIN("27"), .DYN_IDIV_SEL("false"), .IDIV_SEL(`PLL_IDIV),
        .DYN_FBDIV_SEL("false"), .FBDIV_SEL(`PLL_FBDIV),
        .DYN_ODIV_SEL("false"), .ODIV_SEL(`PLL_ODIV),
        .PSDA_SEL({`PSDA_VAL}), .DYN_DA_EN("false"), .DUTYDA_SEL("1000"),
        .CLKOUT_FT_DIR(1'b1), .CLKOUTP_FT_DIR(1'b1),
        .CLKOUT_DLY_STEP(0), .CLKOUTP_DLY_STEP(0),
        .CLKFB_SEL("internal"),
        .CLKOUT_BYPASS("false"), .CLKOUTP_BYPASS("false"), .CLKOUTD_BYPASS("false"),
        .DYN_SDIV_SEL(2), .CLKOUTD_SRC("CLKOUT"), .CLKOUTD3_SRC("CLKOUT"),
        .DEVICE("GW2A-18C")
    ) u_pll_sdram (
        .CLKIN(clk), .CLKOUT(clk_sdram), .LOCK(pll_lock), .RESET(1'b0), .RESET_P(1'b0),
        .CLKFB(1'b0), .FBDSEL(6'd0), .IDSEL(6'd0), .ODSEL(6'd0), .PSDA(4'd0), .DUTYDA(4'd0),
        .FDLY(4'd0), .CLKOUTP(clk_sdram_pin), .CLKOUTD(), .CLKOUTD3()
    );
`endif
`ifdef PIN_CLK_INV
    assign sdram_clk = ~clk_sdram;     // 180 degrees from the fabric instead of CLKOUTP
`else
    assign sdram_clk = clk_sdram_pin;
`endif

    // ---- reset: 2^20 clocks after configuration. Not gated by pll_lock, so HDMI and the
    //      status screen still come up (showing PLL LOCK: N) if the SDRAM PLL does not lock.
    // 2^20 clocks = 39 ms: long enough for the HDMI PLL to lock before the video block leaves reset.
    reg [19:0] por = 20'd0;
    reg        rst = 1'b1;
    always @(posedge clk) begin
        if (por != 20'hFFFFF) por <= por + 20'd1;
        else rst <= 1'b0;
    end

    // ---- bus ----
    wire [15:0] adr; wire [31:0] dat_m2s, dat_s_sd, dat_s_hd;
    wire we, cyc, stb, sel_sd, sel_hd, ack_sd, ack_hd;
    wire ack = sel_sd ? ack_sd : ack_hd;
    wire [31:0] dat_s2m = sel_sd ? dat_s_sd : dat_s_hd;

    sdram_bist_driver #(.PHASE_DEG(`PHASE_DEG), .LINETEST(`LINETEST)) u_bist (
        .clk(clk), .rst(rst), .pll_lock(pll_lock),
        .wb_adr(adr), .wb_dat_o(dat_m2s), .wb_dat_i(dat_s2m), .wb_we(we),
        .wb_cyc(cyc), .wb_stb(stb), .sel_sdram(sel_sd), .sel_hdmi(sel_hd), .wb_ack(ack),
        .all_pass(), .any_fail());

    papilio_sdram_wb #(.REFRESH_INTERVAL(`SD_REFRESH), .INIT_WAIT(`SD_INIT), .CAS_LATENCY(`SD_CAS), .tRC(`SD_TRC), .tRFC(`SD_TRC)) u_sdram (
        .clk(clk), .rst(rst),
        .wb_adr_i(adr), .wb_dat_i(dat_m2s), .wb_dat_o(dat_s_sd), .wb_we_i(we),
        .wb_cyc_i(cyc & sel_sd), .wb_stb_i(stb & sel_sd), .wb_ack_o(ack_sd),
        .clk_sdram(clk_sdram),
        .sdram_addr(sdram_addr), .sdram_ba(sdram_ba), .sdram_dq(sdram_dq),
        .sdram_clk(), .sdram_cke(sdram_cke), .sdram_cs_n(sdram_cs_n),
        .sdram_ras_n(sdram_ras_n), .sdram_cas_n(sdram_cas_n), .sdram_we_n(sdram_we_n),
        .sdram_dqm(sdram_dqm));

    papilio_hdmi_wb #(.BASE_ADDR(16'h2000)) u_hdmi (
        .clk(clk), .rst(rst),
        .wb_adr_i(adr), .wb_dat_i(dat_m2s), .wb_dat_o(dat_s_hd), .wb_sel_i(4'hF), .wb_we_i(we),
        .wb_cyc_i(cyc & sel_hd), .wb_stb_i(stb & sel_hd), .wb_ack_o(ack_hd),
        .O_tmds_clk_p(O_tmds_clk_p), .O_tmds_clk_n(O_tmds_clk_n),
        .O_tmds_data_p(O_tmds_data_p), .O_tmds_data_n(O_tmds_data_n));
endmodule
