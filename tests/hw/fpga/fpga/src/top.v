// Bus + SDRAM test design: slot 0 register block, extended tier papilio_sdram_wb at 0x8000 (54 MHz SDRAM clock).
module top (
    input  wire clk_27mhz,
    input  wire spi_sclk,
    input  wire spi_mosi,
    output wire spi_miso,
    input  wire spi_cs_n,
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
    localparam NUM_SLOTS = 8;
    wire rst;
    `include "pwb_bus_wires.vh"

    pwb_wb_system #(.NUM_SLOTS(NUM_SLOTS)) bus (
        .clk(clk), .rst_o(rst),
        .spi_sclk(spi_sclk), .spi_mosi(spi_mosi), .spi_miso(spi_miso), .spi_cs_n(spi_cs_n),
        `PWB_SLOT_PORTS
        ,`PWB_EXT_PORTS
    );

    `SLOT_CONNECT(0, wb_register_block, slot0_regs));

    wire clk_sdram, pll_lock;
    rPLL #(.FCLKIN("27"), .IDIV_SEL(0), .FBDIV_SEL(1), .ODIV_SEL(16), .DEVICE("GW2A-18C"))
        pll_sdram (.CLKIN(clk), .CLKOUT(clk_sdram), .LOCK(pll_lock), .RESET(1'b0), .RESET_P(1'b0),
                   .CLKFB(1'b0), .FBDSEL(6'b0), .IDSEL(6'b0), .ODSEL(6'b0), .PSDA(4'b0), .DUTYDA(4'b0), .FDLY(4'b0),
                   .CLKOUTP(), .CLKOUTD(), .CLKOUTD3());

    papilio_sdram_wb #(.BASE_ADDR(16'h8000)) u_sdram (
        .clk(clk), .rst(rst),
        .wb_adr_i(ext_adr), .wb_dat_i(ext_dat_m2s), .wb_dat_o(ext_dat_s2m),
        .wb_we_i(ext_we), .wb_cyc_i(ext_cyc), .wb_stb_i(ext_stb), .wb_ack_o(ext_ack),
        .clk_sdram(clk_sdram),
        .sdram_addr(sdram_addr), .sdram_ba(sdram_ba), .sdram_dq(sdram_dq),
        .sdram_clk(sdram_clk), .sdram_cke(sdram_cke), .sdram_cs_n(sdram_cs_n),
        .sdram_ras_n(sdram_ras_n), .sdram_cas_n(sdram_cas_n), .sdram_we_n(sdram_we_n),
        .sdram_dqm(sdram_dqm));
endmodule
