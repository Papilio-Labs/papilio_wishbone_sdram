// SPDX-License-Identifier: MIT
`timescale 1ns/100ps
// Simulation of sdram_bist_driver + papilio_sdram_wb + SDRAM model + text-RAM stub.
// Small geometry so it runs fast: ROW=4 COL=4 BANK=2 (1024 words).
module hdmi_stub (
    input clk, input rst, input [15:0] wb_adr_i, input [31:0] wb_dat_i, output reg [31:0] wb_dat_o,
    input wb_we_i, input wb_cyc_i, input wb_stb_i, output reg wb_ack_o);
    reg [7:0] screen [0:26*80-1];
    reg [6:0] cx; reg [4:0] cy; reg [7:0] attr; integer i;
    initial for (i=0;i<26*80;i=i+1) screen[i]=8'h20;
    wire [15:0] la = wb_adr_i - 16'h2000;
    always @(posedge clk) begin
        wb_ack_o <= wb_cyc_i && wb_stb_i && !wb_ack_o;
        if (wb_cyc_i && wb_stb_i && !wb_ack_o && wb_we_i) case (la[3:0])
            4'h1: cx <= wb_dat_i[6:0];
            4'h2: cy <= wb_dat_i[4:0];
            4'h3: attr <= wb_dat_i[7:0];
            4'h4: begin screen[cy*80+cx] <= wb_dat_i[7:0]; if (cx<79) cx<=cx+1; end
            4'hA: for (i=0;i<26*80;i=i+1) screen[i]<=8'h20;
        endcase
    end
    task dump; integer r,c; reg [8*80-1:0] line; begin
        for (r=0;r<16;r=r+1) begin line=0; for(c=0;c<80;c=c+1) line={line[8*79-1:0],screen[r*80+c]}; $display("|%0s|", line); end end endtask
endmodule

module tb;
    reg clk=0, clk_s=0; always #18.5 clk=~clk; always #5 clk_s=~clk_s;
    reg rst=1; initial #200 rst=0;
    wire [15:0] adr; wire [31:0] dat_o, dat_i; wire we,cyc,stb,sel_s,sel_h,ack_s,ack_h;
    wire [31:0] dat_s, dat_h;
    wire ack = sel_s ? ack_s : ack_h;
    assign dat_i = sel_s ? dat_s : dat_h;
    wire [12:0] sa; wire [1:0] sba; wire [15:0] sdq; wire sclk,scke,scs,sras,scas,swe; wire [1:0] sdqm;
    parameter FAULT = 0;
    sdram_bist_driver #(.HALF_WORDS(24'd400), .CORR_WORDS(24'd128), .RET_LAST(16'd63), .RET_SHIFT(2),
        .RET_SEC(3), .CLK_HZ(32'd2000), .TIMEOUT_CLKS(32'd2000000), .PHASE_DEG(225)) drv (
        .clk(clk), .rst(rst), .pll_lock(1'b1), .wb_adr(adr), .wb_dat_o(dat_o), .wb_dat_i(dat_i),
        .wb_we(we), .wb_cyc(cyc), .wb_stb(stb), .sel_sdram(sel_s), .sel_hdmi(sel_h), .wb_ack(ack),
        .all_pass(), .any_fail());
    papilio_sdram_wb #(.INIT_WAIT(200)) sd (
        .clk(clk), .rst(rst), .wb_adr_i(adr), .wb_dat_i(dat_o), .wb_dat_o(dat_s), .wb_we_i(we),
        .wb_cyc_i(cyc & sel_s), .wb_stb_i(stb & sel_s), .wb_ack_o(ack_s), .clk_sdram(clk_s),
        .sdram_addr(sa), .sdram_ba(sba), .sdram_dq(sdq), .sdram_clk(sclk), .sdram_cke(scke),
        .sdram_cs_n(scs), .sdram_ras_n(sras), .sdram_cas_n(scas), .sdram_we_n(swe), .sdram_dqm(sdqm));
    sdram_model #(.CAS_LAT(2)) mem (
        .clk(sclk), .cke(scke), .cs_n(scs), .ras_n(sras), .cas_n(scas), .we_n(swe),
        .addr(sa), .ba(sba), .dq(sdq), .dqm(sdqm));
    hdmi_stub hd (.clk(clk), .rst(rst), .wb_adr_i(adr), .wb_dat_i(dat_o), .wb_dat_o(dat_h),
        .wb_we_i(we), .wb_cyc_i(cyc & sel_h), .wb_stb_i(stb & sel_h), .wb_ack_o(ack_h));
    initial begin
        #80000000;   // 80 ms sim time
        hd.dump;
        $finish;
    end
    always @(drv.idx) $display("%t idx=%0d st %0d %0d %0d %0d c=%0d r=%0d", $time, drv.idx, drv.st_p0, drv.st_p1, drv.st_p2, drv.st_p3, drv.st_c, drv.st_r);
    always @(drv.run_count) if (drv.run_count==1) begin #1000000; $display("--- after cycle 1 ---"); hd.dump; $finish; end
endmodule
