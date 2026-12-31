// SPDX-License-Identifier: MIT
// papilio_sdram_wb.v
// Wishbone slave wrapper for papilio_sdram_ctrl
// Provides paged access to 32 MB SDRAM through an 8 KB extended-tier slot.
//
// Address map (relative to BASE_ADDR, which defaults to 0x8000):
//   0x0000 : CSR          [0]=init_done
//   0x0004 : PAGE_REG     [12:0]=page number (13-bit → 8192 pages × 4 KB each = 32 MB)
//   0x0008 : DIR_ADDR     [23:0]=direct SDRAM word address
//   0x000C : DIR_DATA     [15:0]=direct data (write triggers SDRAM write; read triggers SDRAM read)
//   0x0010 : VFY_CTRL     write [7]=start, [1:0]=pattern; read [9]=pass, [8]=done, [7:0]=running
//   0x0014 : VFY_START    [23:0]=verify region start address (words)
//   0x0018 : VFY_SIZE     [23:0]=verify region size (words)
//   0x001C : VFY_FAIL     [23:0]=first fail address (RO)
//   0x0100-0x10FF : Paged window (2048 bytes = 1024 × 16-bit SDRAM words)
//     SDRAM word addr = {page_reg[12:0], (offset-0x100)[11:2]} (24-bit word address)
//     Each 32-bit WB access reads/writes the lower 16 bits as one SDRAM word.
//
// Clock domain crossing: WB runs at clk (27 MHz), SDRAM ctrl at clk_sdram (100 MHz).
// Uses a toggle-handshake CDC for each Wishbone transaction.

`default_nettype none

module papilio_sdram_wb #(
    parameter BASE_ADDR  = 16'h8000,
    parameter ROW_BITS   = 13,
    parameter COL_BITS   = 9,
    parameter BANK_BITS  = 2,
    parameter DATA_WIDTH = 16,

    // Paged window parameters
    parameter PAGE_BITS  = 13,     // 2^13 = 8192 pages
    parameter WIN_BITS   = 10,     // 2^10 = 1024 words per page (2 KB per page)
    // Total: 13+10 = 23 bits = 8M words... hmm

    // Timing (passed through to papilio_sdram_ctrl)
    parameter tRCD        = 2,
    parameter tRP         = 2,
    parameter tRC         = 4,     // 54 MHz defaults, see papilio_sdram_ctrl.v
    parameter tRFC        = 4,
    parameter tWR         = 2,
    parameter CAS_LATENCY = 2,
    parameter REFRESH_INTERVAL = 400,
    parameter INIT_WAIT   = 12000
) (
    // Wishbone interface (27 MHz domain)
    input  wire        clk,
    input  wire        rst,

    input  wire [15:0] wb_adr_i,
    input  wire [31:0] wb_dat_i,
    output reg  [31:0] wb_dat_o,
    input  wire        wb_we_i,
    input  wire        wb_cyc_i,
    input  wire        wb_stb_i,
    output reg         wb_ack_o,

    // SDRAM clock (100 MHz, from PLL in top-level)
    input  wire        clk_sdram,

    // SDRAM physical pins
    output wire [ROW_BITS-1:0]   sdram_addr,
    output wire [BANK_BITS-1:0]  sdram_ba,
    inout  wire [DATA_WIDTH-1:0] sdram_dq,
    output wire                  sdram_clk,
    output wire                  sdram_cke,
    output wire                  sdram_cs_n,
    output wire                  sdram_ras_n,
    output wire                  sdram_cas_n,
    output wire                  sdram_we_n,
    output wire [DATA_WIDTH/8-1:0] sdram_dqm
);

// ============================================================
// Address decode helpers
// ============================================================
localparam ADDR_WIDTH = ROW_BITS + COL_BITS + BANK_BITS;  // 24 bits

wire [15:0] local_addr = wb_adr_i - BASE_ADDR;
wire        in_regs    = (local_addr < 16'h0100);
wire        in_window  = (local_addr >= 16'h0100) && (local_addr <= 16'h04FF);

// ============================================================
// Registers (WB clock domain)
// ============================================================
reg [PAGE_BITS-1:0]  page_reg;
reg [ADDR_WIDTH-1:0] dir_addr_reg;

// Verify engine control
reg        vfy_start;
reg [1:0]  vfy_pattern;
reg        vfy_inject;   // VFY_CTRL[6]: test hook, corrupt one word written by the verify engine
reg [ADDR_WIDTH-1:0] vfy_start_addr;
reg [ADDR_WIDTH-1:0] vfy_size;

// ============================================================
// CDC: WB domain → SDRAM domain
// ============================================================
// Request side: WB latches op, toggles req_tog
reg                   req_tog_wb;        // WB domain
reg [ADDR_WIDTH-1:0]  cdc_addr_wb;
reg [DATA_WIDTH-1:0]  cdc_wdata_wb;
reg                   cdc_we_wb;
reg                   cdc_pending_wb;    // WB waiting for ack

// SDRAM domain synchronisers (2FF)
reg req_tog_s1, req_tog_s2, req_tog_s3;
wire req_edge_sdram = req_tog_s2 ^ req_tog_s3;

// Ack side: SDRAM toggles ack_tog when done
reg                   ack_tog_sdram;     // SDRAM domain
reg [DATA_WIDTH-1:0]  cdc_rdata_sdram;

// Back into WB domain (2FF)
reg ack_tog_s1, ack_tog_s2, ack_tog_s3;
wire ack_edge_wb = ack_tog_s2 ^ ack_tog_s3;

// Latched read data in WB domain
reg [DATA_WIDTH-1:0]  cdc_rdata_wb;

// ============================================================
// SDRAM side: capture request, issue to ctrl, return ack
// ============================================================
reg [ADDR_WIDTH-1:0]  sdram_req_addr;
reg [DATA_WIDTH-1:0]  sdram_req_wdata;
reg                   sdram_req_we;
reg                   ctrl_req;          // pulse to controller, repeated until it accepts
reg                   req_pend;          // request captured, waiting for ctrl ack

wire                  ctrl_ack;
wire [DATA_WIDTH-1:0] ctrl_rdata;
wire                  ctrl_init_done;
wire                  ctrl_busy;

// Verify engine wires
wire                  vfy_ctrl_req;
wire                  vfy_ctrl_we;
wire [ADDR_WIDTH-1:0] vfy_ctrl_addr;
wire [DATA_WIDTH-1:0] vfy_ctrl_wdata;
wire                  vfy_ctrl_ack;
wire [DATA_WIDTH-1:0] vfy_ctrl_rdata;
wire                  vfy_running;
wire                  vfy_done;
wire                  vfy_pass;
wire [ADDR_WIDTH-1:0] vfy_fail_addr;
wire [DATA_WIDTH-1:0] vfy_fail_got, vfy_fail_exp;

// ============================================================
// Controller and verify engine instantiation
// ============================================================
// Route SDRAM domain requests: WB CDC has priority; verify engine uses vfy_* ports on ctrl
wire [8*DATA_WIDTH-1:0] dbg_dq;
papilio_sdram_ctrl #(
    .ROW_BITS(ROW_BITS), .COL_BITS(COL_BITS), .BANK_BITS(BANK_BITS),
    .DATA_WIDTH(DATA_WIDTH),
    .tRCD(tRCD), .tRP(tRP), .tRC(tRC), .tRFC(tRFC), .tWR(tWR),
    .CAS_LATENCY(CAS_LATENCY),
    .REFRESH_INTERVAL(REFRESH_INTERVAL),
    .INIT_WAIT(INIT_WAIT)
) u_ctrl (
    .clk       (clk_sdram),
    .rst       (rst),
    .req       (ctrl_req),
    .we        (sdram_req_we),
    .addr      (sdram_req_addr),
    .wdata     (sdram_req_wdata),
    .ack       (ctrl_ack),
    .rdata     (ctrl_rdata),
    .init_done (ctrl_init_done),
    .busy      (ctrl_busy),
    // Verify engine port
    .vfy_req   (vfy_ctrl_req),
    .vfy_we    (vfy_ctrl_we),
    .vfy_addr  (vfy_ctrl_addr),
    .vfy_wdata (vfy_ctrl_wdata),
    .vfy_ack   (vfy_ctrl_ack),
    .vfy_rdata (vfy_ctrl_rdata),
    // SDRAM pins
    .sdram_addr (sdram_addr),
    .sdram_ba   (sdram_ba),
    .sdram_dq   (sdram_dq),
    .sdram_clk  (sdram_clk),
    .sdram_cke  (sdram_cke),
    .sdram_cs_n (sdram_cs_n),
    .sdram_ras_n(sdram_ras_n),
    .sdram_cas_n(sdram_cas_n),
    .sdram_we_n (sdram_we_n),
    .sdram_dqm  (sdram_dqm),
    .dbg_dq     (dbg_dq)
);

papilio_sdram_verify #(
    .ADDR_WIDTH(ADDR_WIDTH),
    .DATA_WIDTH(DATA_WIDTH)
) u_verify (
    .clk        (clk_sdram),
    .rst        (rst),
    // Control interface (WB clock domain — single-bit signals, synchronised inside)
    .start      (vfy_start),
    .pattern    (vfy_pattern),
    .start_addr (vfy_start_addr),
    .size       (vfy_size),
    .inject_err (vfy_inject),
    .running    (vfy_running),
    .done       (vfy_done),
    .pass       (vfy_pass),
    .fail_addr  (vfy_fail_addr),
    .fail_got   (vfy_fail_got),
    .fail_exp   (vfy_fail_exp),
    // Controller port
    .ctrl_req   (vfy_ctrl_req),
    .ctrl_we    (vfy_ctrl_we),
    .ctrl_addr  (vfy_ctrl_addr),
    .ctrl_wdata (vfy_ctrl_wdata),
    .ctrl_ack   (vfy_ctrl_ack),
    .ctrl_rdata (vfy_ctrl_rdata)
);

// ============================================================
// SDRAM domain: sync req_tog, issue ctrl_req, toggle ack
// ============================================================
always @(posedge clk_sdram or posedge rst) begin
    if (rst) begin
        req_tog_s1  <= 1'b0;
        req_tog_s2  <= 1'b0;
        req_tog_s3  <= 1'b0;
        ack_tog_sdram <= 1'b0;
        ctrl_req    <= 1'b0;
        req_pend    <= 1'b0;
        sdram_req_addr  <= {ADDR_WIDTH{1'b0}};
        sdram_req_wdata <= {DATA_WIDTH{1'b0}};
        sdram_req_we    <= 1'b0;
    end else begin
        // 2FF synchroniser + edge detect
        req_tog_s1 <= req_tog_wb;
        req_tog_s2 <= req_tog_s1;
        req_tog_s3 <= req_tog_s2;
        // The controller only samples req while idle (not during refresh or the tail of the
        // previous access), so a single-cycle pulse can be lost and the WB master would hang.
        // Re-pulse while the request is pending and the controller is idle, never in the
        // ack cycle (ctrl is idle then, a pulse would repeat the finished access).
        ctrl_req   <= req_pend && !ctrl_busy && !ctrl_ack;

        if (req_edge_sdram) begin
            // Capture the request (WB side holds stable until ack)
            sdram_req_addr  <= cdc_addr_wb;
            sdram_req_wdata <= cdc_wdata_wb;
            sdram_req_we    <= cdc_we_wb;
            req_pend        <= 1'b1;
        end

        if (ctrl_ack) begin
            req_pend        <= 1'b0;
            cdc_rdata_sdram <= ctrl_rdata;
            ack_tog_sdram   <= ~ack_tog_sdram;
        end
    end
end

// ============================================================
// WB domain: sync ack_tog, complete wb_ack_o
// ============================================================
always @(posedge clk or posedge rst) begin
    if (rst) begin
        ack_tog_s1     <= 1'b0;
        ack_tog_s2     <= 1'b0;
        ack_tog_s3     <= 1'b0;
        cdc_rdata_wb   <= {DATA_WIDTH{1'b0}};
        req_tog_wb     <= 1'b0;
        cdc_pending_wb <= 1'b0;
        wb_ack_o       <= 1'b0;
        wb_dat_o       <= 32'h0;
        page_reg       <= {PAGE_BITS{1'b0}};
        dir_addr_reg   <= {ADDR_WIDTH{1'b0}};
        vfy_start      <= 1'b0;
        vfy_pattern    <= 2'b0;
        vfy_inject     <= 1'b0;
        vfy_start_addr <= {ADDR_WIDTH{1'b0}};
        vfy_size       <= {ADDR_WIDTH{1'b0}};
    end else begin
        // 2FF synchroniser + edge detect
        ack_tog_s1 <= ack_tog_sdram;
        ack_tog_s2 <= ack_tog_s1;
        ack_tog_s3 <= ack_tog_s2;

        wb_ack_o  <= 1'b0;
        vfy_start <= 1'b0;

        // ----------------------------------------------------------------
        // SDRAM ack arrives: capture read data, clear pending, give WB ack
        // cdc_rdata_sdram has been stable for >2 WB cycles — safe to sample
        // ----------------------------------------------------------------
        if (ack_edge_wb && cdc_pending_wb) begin
            cdc_rdata_wb   <= cdc_rdata_sdram;
            cdc_pending_wb <= 1'b0;
            // If the WB master is still waiting for this transaction, ack now
            if (wb_cyc_i && wb_stb_i &&
                (in_window || (in_regs && local_addr[5:2] == 4'h3))) begin
                wb_dat_o <= {{(32-DATA_WIDTH){1'b0}}, cdc_rdata_sdram};
                wb_ack_o <= 1'b1;
            end
        end

        // ----------------------------------------------------------------
        // Wishbone transaction: only accept new requests when not pending
        // (cdc_pending_wb guards against re-issuing while SDRAM is busy)
        // ----------------------------------------------------------------
        if (wb_cyc_i && wb_stb_i && !wb_ack_o && !cdc_pending_wb) begin
            if (in_regs) begin
                if (local_addr[5:2] == 4'h3) begin
                    // DIR_DATA: triggers SDRAM read or write — ack deferred
                    cdc_addr_wb    <= dir_addr_reg;
                    cdc_wdata_wb   <= wb_dat_i[DATA_WIDTH-1:0];
                    cdc_we_wb      <= wb_we_i;
                    cdc_pending_wb <= 1'b1;
                    req_tog_wb     <= ~req_tog_wb;
                end else begin
                    // All other registers: immediate ack
                    wb_ack_o <= 1'b1;
                    if (!wb_we_i) begin
                        // Read
                        case (local_addr[5:2])
                            4'h0: wb_dat_o <= {31'b0, ctrl_init_done};
                            4'h1: wb_dat_o <= {{(32-PAGE_BITS){1'b0}}, page_reg};
                            4'h2: wb_dat_o <= {{(32-ADDR_WIDTH){1'b0}}, dir_addr_reg};
                            4'h4: wb_dat_o <= {22'b0, vfy_pass, vfy_done, 7'b0, vfy_running};
                            4'h5: wb_dat_o <= {{(32-ADDR_WIDTH){1'b0}}, vfy_start_addr};
                            4'h6: wb_dat_o <= {{(32-ADDR_WIDTH){1'b0}}, vfy_size};
                            4'h7: wb_dat_o <= {{(32-ADDR_WIDTH){1'b0}}, vfy_fail_addr};
                            4'h8: wb_dat_o <= {vfy_fail_exp, vfy_fail_got};   // VFY_FAIL_DATA @0x0020
                            4'h9: wb_dat_o <= dbg_dq[31:0];     // DBG_DQ0 @0x0024: samples 0,1
                            4'hA: wb_dat_o <= dbg_dq[63:32];    // DBG_DQ1 @0x0028: samples 2,3
                            4'hB: wb_dat_o <= dbg_dq[95:64];    // DBG_DQ2 @0x002C: samples 4,5
                            4'hC: wb_dat_o <= dbg_dq[127:96];   // DBG_DQ3 @0x0030: samples 6,7
                            default: wb_dat_o <= 32'hDEADBEEF;
                        endcase
                    end else begin
                        // Write
                        case (local_addr[5:2])
                            4'h1: page_reg <= wb_dat_i[PAGE_BITS-1:0];
                            4'h2: dir_addr_reg <= wb_dat_i[ADDR_WIDTH-1:0];
                            4'h4: begin
                                vfy_pattern <= wb_dat_i[1:0];
                                vfy_inject  <= wb_dat_i[6];
                                if (wb_dat_i[7]) vfy_start <= 1'b1;
                            end
                            4'h5: vfy_start_addr <= wb_dat_i[ADDR_WIDTH-1:0];
                            4'h6: vfy_size <= wb_dat_i[ADDR_WIDTH-1:0];
                            default: ;
                        endcase
                    end
                end

            end else if (in_window) begin
                // Paged window — SDRAM access required, ack deferred
                // SDRAM word addr = { page_reg[12:0], word_index[9:0] }
                // word_index = (local_addr - 0x100) >> 2  (WB is 32-bit aligned)
                cdc_addr_wb    <= {page_reg[PAGE_BITS-1:0],
                                   local_addr[11:2] - 10'd64};  // -64 = subtract 0x100>>2
                cdc_wdata_wb   <= wb_dat_i[DATA_WIDTH-1:0];
                cdc_we_wb      <= wb_we_i;
                cdc_pending_wb <= 1'b1;
                req_tog_wb     <= ~req_tog_wb;
            end
        end
    end
end

endmodule

`default_nettype wire

