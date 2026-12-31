// SPDX-License-Identifier: GPL-3.0-or-later
// Licence: GPL-3.0. This file derives from nand2mario's sdram.v, which is GPL-3, so it stays GPL-3
// even though the rest of this library is MIT. Original: https://github.com/nand2mario
// papilio_sdram_ctrl.v
// SDR SDRAM controller for the Papilio Retrocade (Winbond W9825G6KH-6)
//
// The command engine is the one that is proven on this board in the Mega Drive and SNES cores
// (single-word accesses with auto-precharge, CKE tied high, CS tied low, CAS latency 2, SDRAM pin clock
// shifted by the PLL).  It derives from nand2mario's sdram.v (GPL-3).  This wrapper adds the library's
// request / verify-port interface, the refresh timer and the power-up wait.
//
// Register Interface (internal, connected via papilio_sdram_wb):
//   Caller presents:  req, we, addr[23:0] (word address {bank, row, column}), wdata[15:0]
//   Controller returns: ack (one cycle, rdata valid), rdata[15:0], init_done, busy
//
// Defaults are for 54 MHz (27 MHz * 2), tRCD=2, tRP=2, tRC=4, tWR=2, CAS=2:
//   one access takes ACT, READ/WRITE after tRCD, data CAS clocks later, auto-precharge (A10=1).
//   Refresh every 400 clocks (7.4 us), 12000 clocks (222 us) power-up wait.
// For 100 MHz use tRC=6 and CAS_LATENCY=3 and re-time the SDRAM pin clock phase.

`default_nettype none

module papilio_sdram_ctrl #(
    parameter ROW_BITS    = 13,
    parameter COL_BITS    = 9,
    parameter BANK_BITS   = 2,
    parameter DATA_WIDTH  = 16,

    parameter tRCD        = 2,
    parameter tRP         = 2,
    parameter tRC         = 4,
    parameter tRFC        = 4,    // unused: refresh takes tRC clocks
    parameter tWR         = 2,
    parameter CAS_LATENCY = 2,

    parameter REFRESH_INTERVAL = 400,
    parameter INIT_WAIT   = 12000
) (
    input  wire                         clk,       // SDRAM controller clock (phase 0 of the PLL)
    input  wire                         rst,

    input  wire                         req,       // request valid (level or pulse, sampled while idle)
    input  wire                         we,
    input  wire [ROW_BITS+COL_BITS+BANK_BITS-1:0] addr,
    input  wire [DATA_WIDTH-1:0]        wdata,
    output reg                          ack,
    output reg  [DATA_WIDTH-1:0]        rdata,

    output reg                          init_done,
    output wire                         busy,

    input  wire                         vfy_req,
    input  wire                         vfy_we,
    input  wire [ROW_BITS+COL_BITS+BANK_BITS-1:0] vfy_addr,
    input  wire [DATA_WIDTH-1:0]        vfy_wdata,
    output reg                          vfy_ack,
    output reg  [DATA_WIDTH-1:0]        vfy_rdata,

    output reg  [ROW_BITS-1:0]          sdram_addr,
    output reg  [BANK_BITS-1:0]         sdram_ba,
    inout  wire [DATA_WIDTH-1:0]        sdram_dq,
    output wire                         sdram_clk,
    output wire                         sdram_cke,
    output wire                         sdram_cs_n,
    output reg                          sdram_ras_n,
    output reg                          sdram_cas_n,
    output reg                          sdram_we_n,
    output reg  [DATA_WIDTH/8-1:0]      sdram_dqm,

    // Debug: DQ sampled on each of the 8 clock edges after a direct-port READ
    output reg  [8*DATA_WIDTH-1:0]      dbg_dq
);

localparam [4:0] T_RCD = tRCD, T_RP = tRP, T_RC = tRC, T_WR = tWR, T_MRD = 5'd2;
localparam [4:0] CAS = CAS_LATENCY;

assign sdram_clk = ~clk;      // simulation model clock: the proven 180 degree pin clock; on hardware the pin clock comes from the PLL
assign sdram_cke = 1'b1;
assign sdram_cs_n = 1'b0;

// ---------------------------------------------------------------------------
// Command engine
// ---------------------------------------------------------------------------
reg                  dq_oen;
reg [DATA_WIDTH-1:0] dq_out;
assign sdram_dq = dq_oen ? {DATA_WIDTH{1'bz}} : dq_out;

localparam [2:0] INIT = 3'd0, CONFIG = 3'd1, IDLE = 3'd2, READ = 3'd3, WRITE = 3'd4, REFRESH = 3'd5;
localparam [2:0] CMD_SetModeReg   = 3'b000;
localparam [2:0] CMD_AutoRefresh  = 3'b001;
localparam [2:0] CMD_PreCharge    = 3'b010;
localparam [2:0] CMD_BankActivate = 3'b011;
localparam [2:0] CMD_Write        = 3'b100;
localparam [2:0] CMD_Read         = 3'b101;
localparam [2:0] CMD_NOP          = 3'b111;

localparam [ROW_BITS-1:0] MODE_REG = {{(ROW_BITS-10){1'b0}}, 3'b000, CAS[2:0], 1'b0, 3'b000};

reg [2:0] state;
reg [4:0] cycle;
reg       cfg_now;
reg       eng_busy;
reg       data_ready;
reg       e_rd, e_wr, e_ref;          // command pulses from the wrapper
reg [ROW_BITS+COL_BITS+BANK_BITS-1:0] e_addr;
reg [DATA_WIDTH-1:0]                  e_din;

wire [COL_BITS-1:0]  col_addr  = e_addr[COL_BITS-1:0];
wire [ROW_BITS-1:0]  row_addr  = e_addr[ROW_BITS+COL_BITS-1:COL_BITS];
wire [BANK_BITS-1:0] bank_addr = e_addr[BANK_BITS+ROW_BITS+COL_BITS-1:ROW_BITS+COL_BITS];

always @(posedge clk) begin
    cycle <= (cycle == 5'd31) ? 5'd31 : cycle + 5'd1;
    {sdram_ras_n, sdram_cas_n, sdram_we_n} <= CMD_NOP;
    casex ({state, cycle})
        {INIT, 5'bxxxxx}: if (cfg_now) begin
            state <= CONFIG;
            cycle <= 5'd0;
        end

        {CONFIG, 5'd0}: begin
            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= CMD_PreCharge;
            sdram_addr <= {{(ROW_BITS-11){1'b0}}, 1'b1, 10'b0};
        end
        {CONFIG, T_RP}: {sdram_ras_n, sdram_cas_n, sdram_we_n} <= CMD_AutoRefresh;
        {CONFIG, T_RP+T_RC}: {sdram_ras_n, sdram_cas_n, sdram_we_n} <= CMD_AutoRefresh;
        {CONFIG, T_RP+T_RC+T_RC}: begin
            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= CMD_SetModeReg;
            sdram_addr <= MODE_REG;
            sdram_ba   <= {BANK_BITS{1'b0}};
        end
        {CONFIG, T_RP+T_RC+T_RC+T_MRD}: begin
            state    <= IDLE;
            eng_busy <= 1'b0;
        end

        {IDLE, 5'bxxxxx}: if (e_rd | e_wr) begin
            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= CMD_BankActivate;
            sdram_ba   <= bank_addr;
            sdram_addr <= row_addr;
            state      <= e_rd ? READ : WRITE;
            cycle      <= 5'd1;
            eng_busy   <= 1'b1;
        end else if (e_ref) begin
            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= CMD_AutoRefresh;
            state    <= REFRESH;
            cycle    <= 5'd1;
            eng_busy <= 1'b1;
        end

        // read: ACT, READ after tRCD, data CAS clocks later
        {READ, T_RCD}: begin
            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= CMD_Read;
            sdram_addr <= {{(ROW_BITS-11){1'b0}}, 1'b1, 1'b0, col_addr};   // A10 = auto precharge
            sdram_dqm  <= {(DATA_WIDTH/8){1'b0}};
        end
        {READ, T_RCD+CAS}: data_ready <= 1'b1;
        {READ, T_RCD+CAS+5'd1}: begin
            data_ready <= 1'b0;
            eng_busy   <= 1'b0;
            state      <= IDLE;
        end

        // write: ACT, WRITE after tRCD with the data in the same clock
        {WRITE, T_RCD}: begin
            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= CMD_Write;
            sdram_addr <= {{(ROW_BITS-11){1'b0}}, 1'b1, 1'b0, col_addr};
            sdram_dqm  <= {(DATA_WIDTH/8){1'b0}};
            dq_out     <= e_din;
            dq_oen     <= 1'b0;
        end
        {WRITE, T_RCD+5'd1}: dq_oen <= 1'b1;
        {WRITE, T_RCD+T_WR+T_RP}: begin
            eng_busy <= 1'b0;
            state    <= IDLE;
        end

        {REFRESH, T_RC}: begin
            state    <= IDLE;
            eng_busy <= 1'b0;
        end
    endcase

    if (rst) begin
        eng_busy   <= 1'b1;
        dq_oen     <= 1'b1;
        sdram_dqm  <= {(DATA_WIDTH/8){1'b0}};
        state      <= INIT;
        data_ready <= 1'b0;
        cycle      <= 5'd0;
    end
end

// power-up wait, then one cfg_now pulse
reg [15:0] pu_cnt;
reg        pu_done, pu_done_p1;
always @(posedge clk) begin
    pu_done_p1 <= pu_done;
    cfg_now    <= pu_done & ~pu_done_p1;
    if (pu_cnt != INIT_WAIT) begin
        pu_cnt  <= pu_cnt + 16'd1;
        pu_done <= 1'b0;
    end else
        pu_done <= 1'b1;
    if (rst) begin
        pu_cnt  <= 16'd0;
        pu_done <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// Request wrapper
// ---------------------------------------------------------------------------
localparam [1:0] W_IDLE = 2'd0, W_WAIT = 2'd1;
reg [1:0] ws;
reg       w_is_rd, w_vfy, w_is_ref;
reg       vfy_gate;
reg [$clog2(REFRESH_INTERVAL+1)-1:0] refresh_cnt;
reg       refresh_due;
reg [3:0] dbg_cnt;
reg       dbg_run;

assign busy = (ws != W_IDLE);

always @(posedge clk or posedge rst) begin
    if (rst) begin
        ws <= W_IDLE; ack <= 1'b0; vfy_ack <= 1'b0; vfy_gate <= 1'b0; init_done <= 1'b0;
        e_rd <= 1'b0; e_wr <= 1'b0; e_ref <= 1'b0; e_addr <= 0; e_din <= 0;
        rdata <= 0; vfy_rdata <= 0; w_is_rd <= 1'b0; w_vfy <= 1'b0; w_is_ref <= 1'b0;
        refresh_cnt <= 0; refresh_due <= 1'b0;
        dbg_cnt <= 4'd0; dbg_run <= 1'b0; dbg_dq <= 0;
    end else begin
        ack      <= 1'b0;
        vfy_ack  <= 1'b0;
        vfy_gate <= 1'b0;
        e_rd     <= 1'b0;
        e_wr     <= 1'b0;
        e_ref    <= 1'b0;

        if (refresh_cnt == REFRESH_INTERVAL - 1) begin
            refresh_cnt <= 0;
            refresh_due <= 1'b1;
        end else
            refresh_cnt <= refresh_cnt + 1'b1;

        // debug capture: 8 samples on consecutive edges after a direct-port read command
        if (dbg_run) begin
            dbg_dq[dbg_cnt*DATA_WIDTH +: DATA_WIDTH] <= sdram_dq;
            dbg_cnt <= dbg_cnt + 4'd1;
            if (dbg_cnt == 4'd7) dbg_run <= 1'b0;
        end

        case (ws)
        W_IDLE: begin
            if (!eng_busy && state == IDLE) begin
                init_done <= 1'b1;
                if (refresh_due) begin
                    refresh_due <= 1'b0;
                    e_ref   <= 1'b1;
                    w_is_ref <= 1'b1; w_is_rd <= 1'b0; w_vfy <= 1'b0;
                    ws <= W_WAIT;
                end else if (vfy_req && !vfy_gate) begin
                    e_addr <= vfy_addr; e_din <= vfy_wdata;
                    e_rd <= !vfy_we; e_wr <= vfy_we;
                    w_is_ref <= 1'b0; w_is_rd <= !vfy_we; w_vfy <= 1'b1;
                    ws <= W_WAIT;
                end else if (req) begin
                    e_addr <= addr; e_din <= wdata;
                    e_rd <= !we; e_wr <= we;
                    w_is_ref <= 1'b0; w_is_rd <= !we; w_vfy <= 1'b0;
                    if (!we) begin dbg_cnt <= 4'd0; dbg_run <= 1'b1; end
                    ws <= W_WAIT;
                end
            end
        end
        W_WAIT: begin
            // the engine takes the command pulse on the next edge and raises eng_busy after that
            if (data_ready) begin
                if (w_vfy) vfy_rdata <= sdram_dq; else rdata <= sdram_dq;
            end
            if (!eng_busy && !e_rd && !e_wr && !e_ref && state == IDLE && !(e_rd|e_wr|e_ref)) begin
                // finished
                ws <= W_IDLE;
                if (!w_is_ref) begin
                    if (w_vfy) begin vfy_ack <= 1'b1; vfy_gate <= 1'b1; end
                    else ack <= 1'b1;
                end
            end
        end
        default: ws <= W_IDLE;
        endcase
    end
end

endmodule
