// SPDX-License-Identifier: MIT
// sdram_bist_driver.v
// Self-test sequencer for papilio_sdram_wb on the Papilio Retrocade.
//
// Acts as a tiny Wishbone master (27 MHz domain). Per cycle it runs:
//   runs 0-7 : verify engine, patterns 0..3, two halves each (2 x 8M words = 32 MB).
//              (the verify size register is 24 bits, so 16M words cannot be one run)
//   run  8   : corrupted-word run: inject_err flips one written word, must FAIL
//              with fail_addr = start + size/2.
//   run  9   : retention: write RET_WORDS+1 words through the direct port, wait
//              RET_SEC seconds, read them back and compare.
// and shows the results as 80x26 text on papilio_hdmi_wb after every step.
//
// WB bus slaves: SDRAM wrapper at 0x8000.., HDMI block at 0x2000.. (sel_* outputs).

`default_nettype none

module sdram_bist_driver #(
    parameter [23:0] HALF_WORDS   = 24'h800000,   // 8M words = 16 MB per verify run
    parameter [23:0] CORR_WORDS   = 24'h010000,   // size of the corrupted-word run
    parameter [15:0] RET_LAST     = 16'hFFFF,     // retention words minus 1 (65536 words)
    parameter        RET_SHIFT    = 8,            // retention address = i << RET_SHIFT
    parameter        RET_SEC      = 60,
    parameter [31:0] CLK_HZ       = 32'd27000000,
    parameter [31:0] TIMEOUT_CLKS = 32'd810000000, // 30 s per verify run
    parameter        PHASE_DEG    = 0,            // shown on screen only
    parameter        LINETEST     = 1             // 1: run the address/data line test before the verify runs
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        pll_lock,

    output reg  [15:0] wb_adr,
    output reg  [31:0] wb_dat_o,
    input  wire [31:0] wb_dat_i,
    output reg         wb_we,
    output reg         wb_cyc,
    output reg         wb_stb,
    output wire        sel_sdram,
    output wire        sel_hdmi,
    input  wire        wb_ack,

    output wire        all_pass,
    output wire        any_fail
);

localparam [15:0] A_CSR   = 16'h8000, A_DIRA = 16'h8008, A_DIRD = 16'h800C,
                  A_VCTRL = 16'h8010, A_VSTRT = 16'h8014, A_VSIZE = 16'h8018, A_VFAIL = 16'h801C, A_VFAIL2 = 16'h8020;
localparam [15:0] A_MODE  = 16'h2000, A_ATTR = 16'h2023, A_CX = 16'h2021, A_CY = 16'h2022,
                  A_CHR   = 16'h2024, A_CLR  = 16'h202A;

assign sel_sdram = wb_adr[15];
assign sel_hdmi  = ~wb_adr[15];

// ---------------------------------------------------------------------------
// Results.  State code: 0 idle, 1 running, 2 pass, 3 fail
// ---------------------------------------------------------------------------
reg [1:0]  st_p0, st_p1, st_p2, st_p3;
reg [23:0] fa_p0, fa_p1, fa_p2, fa_p3;
reg [3:0]  accf;
reg [1:0]  st_c;                 // corrupted run: 2 = FAIL seen at the injected address (good), 3 = bad
reg        c_nofail;             // with st_c==3: 1 = the run passed, 0 = failed at another address
reg [23:0] fa_c;
reg [31:0] gx_p0, gx_p1, gx_p2, gx_p3, gx_c;   // {expected, got} at the first failing word
reg [23:0] fa_tmp;
reg [23:0] at_ok;      // address line test: bit k = word at 1<<k read back correctly
reg [15:0] at_a0;      // value read back from address 0 after all writes
reg [15:0] dq_err;     // OR of (got ^ expected) in the data line test
reg [5:0]  ai;
reg [127:0] dbgw, dbg1, dbg2;
reg [95:0]  dbgt;
reg [1:0]   pbi;      // raw DQ samples after the last direct read
reg [2:0]  st_r;                 // retention: 0 idle 1 write 2 wait 3 read 4 pass 5 fail
reg [15:0] ret_err;
reg [23:0] ret_fa;
reg [5:0]  ret_sec;
reg [15:0] run_count;

assign all_pass = (st_p0==2'd2) && (st_p1==2'd2) && (st_p2==2'd2) && (st_p3==2'd2) &&
                  (st_c==2'd2) && (st_r==3'd4);
assign any_fail = (st_p0==2'd3) || (st_p1==2'd3) || (st_p2==2'd3) || (st_p3==2'd3) ||
                  (st_c==2'd3) || (st_r==3'd5);

function [1:0] get_st;
    input [3:0] p;
    begin
        case (p[1:0])
            2'd0: get_st = st_p0;
            2'd1: get_st = st_p1;
            2'd2: get_st = st_p2;
            default: get_st = st_p3;
        endcase
    end
endfunction

function [31:0] get_gx;
    input [3:0] p;
    begin
        case (p[1:0])
            2'd0: get_gx = gx_p0;
            2'd1: get_gx = gx_p1;
            2'd2: get_gx = gx_p2;
            default: get_gx = gx_p3;
        endcase
    end
endfunction

function [23:0] get_fa;
    input [3:0] p;
    begin
        case (p[1:0])
            2'd0: get_fa = fa_p0;
            2'd1: get_fa = fa_p1;
            2'd2: get_fa = fa_p2;
            default: get_fa = fa_p3;
        endcase
    end
endfunction

// ---------------------------------------------------------------------------
// Text rendering helpers
// ---------------------------------------------------------------------------
function [7:0] hx;
    input [3:0] n;
    begin
        hx = (n < 4'd10) ? (8'h30 + {4'b0,n}) : (8'h37 + {4'b0,n});
    end
endfunction

// character c of a left-justified string s of length len (pads with spaces)
function [7:0] at;
    input [511:0] s;
    input integer len;
    input integer c;
    begin
        if (c >= 0 && c < len) at = s[8*(len-1-c) +: 8];
        else                   at = 8'h20;
    end
endfunction

function [7:0] hex24;            // hex digit k (0 = most significant of 6)
    input [23:0] v;
    input integer k;
    begin
        hex24 = hx(v[4*(5-k) +: 4]);
    end
endfunction

wire [3:0] sec_t = (ret_sec >= 6'd50) ? 4'd5 : (ret_sec >= 6'd40) ? 4'd4 :
                   (ret_sec >= 6'd30) ? 4'd3 : (ret_sec >= 6'd20) ? 4'd2 :
                   (ret_sec >= 6'd10) ? 4'd1 : 4'd0;
wire [5:0] sec_u6 = ret_sec - ({2'b0,sec_t} * 6'd10);
wire [3:0] sec_u = sec_u6[3:0];

localparam [3:0] PH_H = (PHASE_DEG / 100) % 10, PH_T = (PHASE_DEG / 10) % 10, PH_U = PHASE_DEG % 10;
localparam [3:0] RS_T = (RET_SEC / 10) % 10, RS_U = RET_SEC % 10;

reg       lock_q;

function [7:0] chr;
    input [3:0] r;
    input [6:0] cc;
    integer c;
    reg [1:0] s;
    reg [23:0] fa;
    reg [31:0] gx;
    begin
        c = cc;
        chr = 8'h20;
        case (r)
        4'd0: chr = at("PAPILIO SDRAM BOARD TEST - W9825G6KH-6", 38, c);
        4'd1: begin
            chr = at("PLL LOCK:", 9, c);
            if (c == 10) chr = lock_q ? "Y" : "N";
            if (c >= 14 && c < 27) begin
                chr = at("PHASE 000 DEG", 13, c - 14);
                if (c == 20) chr = 8'h30 + PH_H;
                if (c == 21) chr = 8'h30 + PH_T;
                if (c == 22) chr = 8'h30 + PH_U;
            end
        end
        4'd2: begin
            chr = at("FULL CYCLES:", 12, c);
            if (c >= 13 && c < 17) chr = hx(run_count[4*(16-c) +: 4]);
        end
        4'd4: chr = at("PATTERN       RESULT  FIRST FAIL", 32, c);
        4'd5, 4'd6, 4'd7, 4'd8: begin
            s  = get_st(r - 4'd5);
            fa = get_fa(r - 4'd5);
            gx = get_gx(r - 4'd5);
            if (c == 0) chr = 8'h30 + (r - 4'd5);
            if (c >= 2 && c < 11) begin
                case (r)
                    4'd5: chr = at("WALKING 1", 9, c - 2);
                    4'd6: chr = at("ADDR=DATA", 9, c - 2);
                    4'd7: chr = at("RANDOM", 6, c - 2);
                    default: chr = at("FILL A5A5", 9, c - 2);
                endcase
            end
            if (c >= 14 && c < 18) begin
                case (s)
                    2'd0: chr = at("....", 4, c - 14);
                    2'd1: chr = at("RUN", 3, c - 14);
                    2'd2: chr = at("PASS", 4, c - 14);
                    default: chr = at("FAIL", 4, c - 14);
                endcase
            end
            if (s == 2'd3) begin
                if (c == 20) chr = "0";
                if (c == 21) chr = "X";
                if (c >= 22 && c < 28) chr = hex24(fa, c - 22);
                if (c >= 30 && c < 47) begin
                    chr = at("GOT      EXP    ", 17, c - 30);
                    if (c >= 34 && c < 38) chr = hx(gx[4*(37-c) +: 4]);
                    if (c >= 43 && c < 47) chr = hx(gx[16 + 4*(46-c) +: 4]);
                end
            end else if (s == 2'd2 && c >= 20 && c < 24) chr = at("NONE", 4, c - 20);
        end
        4'd9: begin
            chr = at("CORRUPT WORD", 12, c);
            if (c >= 14 && c < 34) begin
                case (st_c)
                    2'd0: chr = at("....", 4, c - 14);
                    2'd1: chr = at("RUN", 3, c - 14);
                    2'd2: chr = at("FAIL SEEN = GOOD", 16, c - 14);
                    default: chr = c_nofail ? at("NO FAIL = BAD", 13, c - 14) : at("WRONG ADDRESS = BAD", 19, c - 14);
                endcase
            end
            if (st_c == 2'd3 && c >= 46 && c < 63) begin
                chr = at("GOT      EXP    ", 17, c - 46);
                if (c >= 50 && c < 54) chr = hx(gx_c[4*(53-c) +: 4]);
                if (c >= 59 && c < 63) chr = hx(gx_c[16 + 4*(62-c) +: 4]);
            end
            if (st_c >= 2'd2) begin
                if (c == 36) chr = "0";
                if (c == 37) chr = "X";
                if (c >= 38 && c < 44) chr = hex24(fa_c, c - 38);
            end
        end
        4'd10: begin
            chr = at("RETENTION", 9, c);
            if (c == 10) chr = 8'h30 + RS_T;
            if (c == 11) chr = 8'h30 + RS_U;
            if (c == 12) chr = "S";
            if (c >= 16 && c < 24) begin
                case (st_r)
                    3'd0: chr = at("IDLE", 4, c - 16);
                    3'd1: chr = at("WRITE", 5, c - 16);
                    3'd2: begin
                        chr = at("WAIT", 4, c - 16);
                        if (c == 21) chr = 8'h30 + sec_t;
                        if (c == 22) chr = 8'h30 + sec_u;
                    end
                    3'd3: chr = at("READ", 4, c - 16);
                    3'd4: chr = at("PASS", 4, c - 16);
                    default: chr = at("FAIL", 4, c - 16);
                endcase
            end
            if (c >= 26 && c < 33) chr = at("ERRORS ", 7, c - 26);
            if (c >= 33 && c < 37) chr = hx(ret_err[4*(36-c) +: 4]);
            if (ret_err != 16'd0) begin
                if (c >= 39 && c < 47) chr = at("FIRST 0X", 8, c - 39);
                if (c >= 47 && c < 53) chr = hex24(ret_fa, c - 47);
            end
        end
        4'd11: begin
            chr = at("OVERALL:", 8, c);
            if (c >= 9 && c < 16) begin
                if (all_pass)      chr = at("PASS", 4, c - 9);
                else if (any_fail) chr = at("FAIL", 4, c - 9);
                else               chr = at("RUNNING", 7, c - 9);
            end
        end
        4'd13: if (LINETEST == 2) begin
            chr = at("P1 FRESH RD A0", 14, c);
            if (c >= 20 && c < 60 && ((c - 20) % 5) != 4) chr = hx(dbg1[16*((c - 20) / 5) + 4*(3 - ((c - 20) % 5)) +: 4]);
        end else begin
            chr = at("ADDR LINE TEST A0-A23", 21, c);
            if (c >= 24 && c < 48) chr = at_ok[c - 24] ? "." : "X";
        end
        4'd14: if (LINETEST == 2) begin
            chr = at("P2 WR A5A5 RD A0", 16, c);
            if (c >= 20 && c < 60 && ((c - 20) % 5) != 4) chr = hx(dbg2[16*((c - 20) / 5) + 4*(3 - ((c - 20) % 5)) +: 4]);
        end else begin
            chr = at("ADDR0 READBACK 0X", 17, c);
            if (c >= 17 && c < 21) chr = hx(at_a0[4*(20-c) +: 4]);
            if (c >= 22 && c < 38) chr = at("DQ ERR MASK 0X", 14, c - 22);
            if (c >= 36 && c < 40) chr = hx(dq_err[4*(39-c) +: 4]);
        end
        4'd15: begin
            if (LINETEST == 2) begin
                chr = at("P3 WR 5A5A RD A1", 16, c);
                if (c >= 20 && c < 60 && ((c - 20) % 5) != 4) chr = hx(dbgw[16*((c - 20) / 5) + 4*(3 - ((c - 20) % 5)) +: 4]);
            end else begin
            chr = at("RD DQ SAMPLES", 13, c);   // DQ on 8 edges after the last read (expect 7FFF)
            if (c >= 14 && c < 54 && ((c - 14) % 5) != 4)
                chr = hx(dbgw[16*((c - 14) / 5) + 4*(3 - ((c - 14) % 5)) +: 4]);
            end
        end
        default: ;
        endcase
    end
endfunction

function [7:0] row_attr;
    input [3:0] r;
    reg [1:0] s;
    begin
        row_attr = 8'h0F;
        case (r)
            4'd0: row_attr = 8'h0B;
            4'd5, 4'd6, 4'd7, 4'd8: begin
                s = get_st(r - 4'd5);
                row_attr = (s == 2'd2) ? 8'h0A : (s == 2'd3) ? 8'h0C : (s == 2'd1) ? 8'h0E : 8'h07;
            end
            4'd9:  row_attr = (st_c == 2'd2) ? 8'h0A : (st_c == 2'd3) ? 8'h0C : (st_c == 2'd1) ? 8'h0E : 8'h07;
            4'd10: row_attr = (st_r == 3'd4) ? 8'h0A : (st_r == 3'd5) ? 8'h0C :
                              (st_r == 3'd0) ? 8'h07 : 8'h0E;
            4'd11: row_attr = all_pass ? 8'h2F : any_fail ? 8'h4F : 8'h0E;
            default: ;
        endcase
    end
endfunction

// ---------------------------------------------------------------------------
// Sequencer
// ---------------------------------------------------------------------------
localparam [5:0]
    S_RST      = 6'd0,
    S_MODE     = 6'd1,
    S_ATTR     = 6'd2,
    S_CLR      = 6'd3,
    S_INIT_RD  = 6'd4,
    S_INIT_CHK = 6'd5,
    S_FIRST_R  = 6'd6,
    S_NEXT     = 6'd7,
    S_V_START  = 6'd8,
    S_V_SIZE   = 6'd9,
    S_V_GO     = 6'd10,
    S_V_DLY    = 6'd11,
    S_V_RD     = 6'd12,
    S_V_CHK    = 6'd13,
    S_V_FARD   = 6'd14,
    S_V_FACHK  = 6'd15,
    S_V_FA2    = 6'd29,
    S_V_FIN    = 6'd16,
    S_RW_A     = 6'd18,
    S_RW_D     = 6'd19,
    S_RW_NEXT  = 6'd20,
    S_RWAIT    = 6'd21,
    S_RR_A     = 6'd23,
    S_RR_D     = 6'd24,
    S_RR_CHK   = 6'd25,
    S_RET_FIN  = 6'd26,
    S_WAITLOCK = 6'd28,
    S_AT_WA    = 6'd30,
    S_AT_WD    = 6'd31,
    S_AT_WN    = 6'd32,
    S_AT_RA    = 6'd33,
    S_AT_RD    = 6'd34,
    S_AT_RC    = 6'd35,
    S_DQ_WA    = 6'd36,
    S_DQ_WD    = 6'd37,
    S_DQ_WN    = 6'd38,
    S_DQ_RA    = 6'd39,
    S_DQ_RD    = 6'd49,
    S_DQ_RC    = 6'd50,
    S_PB_A     = 6'd56,
    S_PB_W     = 6'd57,
    S_PB_R     = 6'd58,
    S_PB_X     = 6'd59,
    S_DB_0     = 6'd51,
    S_DB_1     = 6'd52,
    S_DB_2     = 6'd53,
    S_DB_3     = 6'd54,
    S_DB_4     = 6'd55,
    S_BUS_I    = 6'd40,
    S_BUS_W    = 6'd41,
    S_BUS_G    = 6'd42,
    S_REND     = 6'd43,
    S_REND_A   = 6'd44,
    S_REND_X   = 6'd45,
    S_REND_Y   = 6'd46,
    S_REND_C   = 6'd47,
    S_REND_N   = 6'd48;

reg [5:0]  state, bret, rret;
reg [3:0]  idx;
reg [23:0] cur_start, cur_size;
reg [1:0]  cur_pat;
reg        cur_inj;
reg [31:0] tmo, sec_cnt;
reg [7:0]  dly;
reg [15:0] ri;
reg [31:0] rd;
reg [3:0]  rrow;
reg [6:0]  rcol;
reg        pass_rd;

wire [3:0] pat_i = {1'b0, idx[3:1]};
wire       half1 = idx[0];

// address line test: ai 0 -> address 0; ai 1..24 -> address 1<<(ai-1)
function [23:0] at_addr;
    input [5:0] n;
    begin
        at_addr = (n == 6'd0) ? 24'h0 : (24'h1 << (n - 6'd1));
    end
endfunction
function [15:0] at_data;
    input [5:0] n;
    begin
        at_data = 16'h1357 ^ ({10'h0, n} * 16'h0421);
    end
endfunction
// data line test: ai 0..15 -> 1<<n, 16..31 -> ~(1<<(n-16)), address 0x0A0000+n
function [15:0] dq_data;
    input [5:0] n;
    begin
        dq_data = (n < 6'd16) ? (16'h1 << n) : ~(16'h1 << (n - 6'd16));
    end
endfunction

function [15:0] ret_data;
    input [15:0] i;
    begin
        ret_data = {i[7:0], i[15:8]} ^ (i << 1) ^ 16'h5AA5;
    end
endfunction

// bus op helper: issue a bus cycle then go to nxt
task bus;
    input [15:0] a;
    input [31:0] d;
    input        w;
    input [5:0]  nxt;
    begin
        wb_adr   <= a;
        wb_dat_o <= d;
        wb_we    <= w;
        bret     <= nxt;
        state    <= S_BUS_I;
    end
endtask

always @(posedge clk or posedge rst) begin
    if (rst) begin
        state <= S_RST; bret <= S_RST; rret <= S_RST;
        wb_adr <= 16'h0; wb_dat_o <= 32'h0; wb_we <= 1'b0; wb_cyc <= 1'b0; wb_stb <= 1'b0;
        st_p0 <= 0; st_p1 <= 0; st_p2 <= 0; st_p3 <= 0;
        fa_p0 <= 0; fa_p1 <= 0; fa_p2 <= 0; fa_p3 <= 0;
        dbgw <= 0; dbg1 <= 0; dbg2 <= 0; dbgt <= 0; pbi <= 0; at_ok <= 0; at_a0 <= 0; dq_err <= 0; ai <= 0;
        gx_p0 <= 0; gx_p1 <= 0; gx_p2 <= 0; gx_p3 <= 0; gx_c <= 0; fa_tmp <= 0;
        accf <= 0; c_nofail <= 0; st_c <= 0; fa_c <= 0; st_r <= 0; ret_err <= 0; ret_fa <= 0; ret_sec <= 0;
        run_count <= 0; idx <= 0; cur_start <= 0; cur_size <= 0; cur_pat <= 0; cur_inj <= 0;
        tmo <= 0; sec_cnt <= 0; dly <= 0; ri <= 0; rd <= 0; rrow <= 0; rcol <= 0;
        lock_q <= 1'b0; pass_rd <= 1'b0;
    end else begin
        lock_q <= pll_lock;
        case (state)
        // ---------------- bus engine ----------------
        S_BUS_I: begin wb_cyc <= 1'b1; wb_stb <= 1'b1; state <= S_BUS_W; end
        S_BUS_W: if (wb_ack) begin
                     rd <= wb_dat_i; wb_cyc <= 1'b0; wb_stb <= 1'b0; state <= S_BUS_G;
                 end
        S_BUS_G: state <= bret;

        // ---------------- render ----------------
        S_REND:   begin rrow <= 4'd0; state <= S_REND_A; end
        S_REND_A: bus(A_ATTR, {24'h0, row_attr(rrow)}, 1'b1, S_REND_X);
        S_REND_X: bus(A_CX,   32'h0,                   1'b1, S_REND_Y);
        S_REND_Y: begin rcol <= 7'd0; bus(A_CY, {28'h0, rrow}, 1'b1, S_REND_C); end
        S_REND_C: bus(A_CHR, {24'h0, chr(rrow, rcol)}, 1'b1, S_REND_N);
        S_REND_N: begin
            if (rcol == 7'd63) begin
                if (rrow == 4'd15) state <= rret;
                else begin rrow <= rrow + 4'd1; state <= S_REND_A; end
            end else begin
                rcol <= rcol + 7'd1; state <= S_REND_C;
            end
        end

        // ---------------- init ----------------
        S_RST: bus(A_MODE, 32'h1, 1'b1, S_ATTR);                     // text mode (does not wait for the SDRAM PLL)
        S_ATTR: bus(A_ATTR, 32'h0F, 1'b1, S_CLR);
        S_CLR:  bus(A_CLR, 32'h0, 1'b1, S_FIRST_R);
        S_FIRST_R: begin rret <= S_WAITLOCK; state <= S_REND; end   // show the screen even without PLL lock
        S_WAITLOCK: if (pll_lock) begin rret <= S_INIT_RD; state <= S_REND; end
        S_INIT_RD: bus(A_CSR, 32'h0, 1'b0, S_INIT_CHK);
        S_INIT_CHK: begin
            if (rd[0]) begin
                ai <= 6'd0;
                if (LINETEST == 2) begin pbi <= 2'd0; state <= S_PB_A; end
                else if (LINETEST) state <= S_AT_WA; else begin rret <= S_NEXT; state <= S_REND; end
            end
            else state <= S_INIT_RD;
        end

        // ---------------- address line / data line test (direct port) ----------------
        S_AT_WA: bus(A_DIRA, {8'h0, at_addr(ai)}, 1'b1, S_AT_WD);
        S_AT_WD: bus(A_DIRD, {16'h0, at_data(ai)}, 1'b1, S_AT_WN);
        S_AT_WN: begin
            if (ai == 6'd24) begin ai <= 6'd0; state <= S_AT_RA; end
            else begin ai <= ai + 6'd1; state <= S_AT_WA; end
        end
        S_AT_RA: bus(A_DIRA, {8'h0, at_addr(ai)}, 1'b1, S_AT_RD);
        S_AT_RD: bus(A_DIRD, 32'h0, 1'b0, S_AT_RC);
        S_AT_RC: begin
            if (ai == 6'd0) at_a0 <= rd[15:0];
            else at_ok[ai - 6'd1] <= (rd[15:0] == at_data(ai));
            if (ai == 6'd24) begin ai <= 6'd0; state <= S_DQ_WA; end
            else begin ai <= ai + 6'd1; state <= S_AT_RA; end
        end
        S_DQ_WA: bus(A_DIRA, 24'h0A0000 + {18'h0, ai}, 1'b1, S_DQ_WD);
        S_DQ_WD: bus(A_DIRD, {16'h0, dq_data(ai)}, 1'b1, S_DQ_WN);
        S_DQ_WN: begin
            if (ai == 6'd31) begin ai <= 6'd0; state <= S_DQ_RA; end
            else begin ai <= ai + 6'd1; state <= S_DQ_WA; end
        end
        S_DQ_RA: bus(A_DIRA, 24'h0A0000 + {18'h0, ai}, 1'b1, S_DQ_RD);
        S_DQ_RD: bus(A_DIRD, 32'h0, 1'b0, S_DQ_RC);
        S_DQ_RC: begin
            dq_err <= dq_err | (rd[15:0] ^ dq_data(ai));
            if (ai == 6'd31) state <= S_DB_0;
            else begin ai <= ai + 6'd1; state <= S_DQ_RA; end
        end
        S_DB_0: bus(16'h8024, 32'h0, 1'b0, S_DB_1);
        S_PB_A: bus(A_DIRA, (pbi == 2'd2) ? 32'h1 : 32'h0, 1'b1, (pbi == 2'd0) ? S_PB_R : S_PB_W);
        S_PB_W: bus(A_DIRD, (pbi == 2'd1) ? 32'hA5A5 : 32'h5A5A, 1'b1, S_PB_R);
        S_PB_R: bus(A_DIRD, 32'h0, 1'b0, S_DB_0);
        S_PB_X: state <= S_PB_X;
        S_DB_1: begin dbgw[31:0]   <= rd; bus(16'h8028, 32'h0, 1'b0, S_DB_2); end
        S_DB_2: begin dbgw[63:32]  <= rd; bus(16'h802C, 32'h0, 1'b0, S_DB_3); end
        S_DB_3: begin dbgw[95:64]  <= rd; bus(16'h8030, 32'h0, 1'b0, S_DB_4); end
        S_DB_4: begin
            dbgw[127:96] <= rd;
            if (LINETEST == 2) begin
                if (pbi == 2'd0) dbg1 <= {rd, dbgw[95:0]};
                if (pbi == 2'd1) dbg2 <= {rd, dbgw[95:0]};
                if (pbi == 2'd2) begin rret <= S_PB_X; state <= S_REND; end
                else begin pbi <= pbi + 2'd1; state <= S_PB_A; end
            end else begin rret <= S_NEXT; state <= S_REND; end
        end

        // ---------------- run selector ----------------
        S_NEXT: begin
            if (idx <= 4'd7) begin
                cur_pat   <= idx[2:1];
                cur_start <= half1 ? HALF_WORDS : 24'h0;
                cur_size  <= HALF_WORDS;
                cur_inj   <= 1'b0;
                if (!half1) begin
                    case (idx[2:1])
                        2'd0: begin st_p0 <= 2'd1; accf[0] <= 1'b0; fa_p0 <= 24'h0; end
                        2'd1: begin st_p1 <= 2'd1; accf[1] <= 1'b0; fa_p1 <= 24'h0; end
                        2'd2: begin st_p2 <= 2'd1; accf[2] <= 1'b0; fa_p2 <= 24'h0; end
                        default: begin st_p3 <= 2'd1; accf[3] <= 1'b0; fa_p3 <= 24'h0; end
                    endcase
                    rret <= S_V_START; state <= S_REND;
                end else state <= S_V_START;
            end else if (idx == 4'd8) begin
                cur_pat <= 2'd1; cur_start <= 24'h0; cur_size <= CORR_WORDS; cur_inj <= 1'b1;
                st_c <= 2'd1; fa_c <= 24'h0;
                rret <= S_V_START; state <= S_REND;
            end else begin
                st_r <= 3'd1; ret_err <= 16'h0; ret_fa <= 24'h0; ret_sec <= 6'd0; ri <= 16'h0;
                rret <= S_RW_A; state <= S_REND;
            end
        end

        // ---------------- verify run ----------------
        S_V_START: bus(A_VSTRT, {8'h0, cur_start}, 1'b1, S_V_SIZE);
        S_V_SIZE:  bus(A_VSIZE, {8'h0, cur_size},  1'b1, S_V_GO);
        S_V_GO:    begin dly <= 8'd64; tmo <= 32'd0;
                         bus(A_VCTRL, {24'h0, 1'b1, cur_inj, 4'h0, cur_pat}, 1'b1, S_V_DLY); end
        S_V_DLY:   begin if (dly == 8'd0) state <= S_V_RD; else dly <= dly - 8'd1; end
        S_V_RD:    begin tmo <= tmo + 32'd8; bus(A_VCTRL, 32'h0, 1'b0, S_V_CHK); end
        S_V_CHK: begin
            tmo <= tmo + 32'd8;
            if (rd[8]) begin
                pass_rd <= rd[9];
                if (rd[9]) state <= S_V_FIN;
                else state <= S_V_FARD;
            end else if (tmo > TIMEOUT_CLKS) begin
                pass_rd <= 1'b0; fa_tmp <= 24'hEEEEEE; rd <= 32'h0; state <= S_V_FACHK;   // timeout: fail address 0xEEEEEE
            end else state <= S_V_RD;
        end
        S_V_FARD:  bus(A_VFAIL, 32'h0, 1'b0, S_V_FA2);
        S_V_FA2:   begin fa_tmp <= rd[23:0]; bus(A_VFAIL2, 32'h0, 1'b0, S_V_FACHK); end
        S_V_FACHK: begin
            if (cur_inj) begin fa_c <= fa_tmp; gx_c <= rd; end
            else case (cur_pat)
                2'd0: if (!accf[0]) begin accf[0] <= 1'b1; fa_p0 <= fa_tmp; gx_p0 <= rd; end
                2'd1: if (!accf[1]) begin accf[1] <= 1'b1; fa_p1 <= fa_tmp; gx_p1 <= rd; end
                2'd2: if (!accf[2]) begin accf[2] <= 1'b1; fa_p2 <= fa_tmp; gx_p2 <= rd; end
                default: if (!accf[3]) begin accf[3] <= 1'b1; fa_p3 <= fa_tmp; gx_p3 <= rd; end
            endcase
            state <= S_V_FIN;
        end
        S_V_FIN: begin
            if (cur_inj) begin
                // corrupted run: FAIL expected, with the injected address
                st_c <= (!pass_rd && fa_c == (cur_start + (cur_size >> 1))) ? 2'd2 : 2'd3;
                c_nofail <= pass_rd;
                idx <= idx + 4'd1;
            end else begin
                if (half1) begin
                    case (cur_pat)
                        2'd0: st_p0 <= (accf[0] || !pass_rd) ? 2'd3 : 2'd2;
                        2'd1: st_p1 <= (accf[1] || !pass_rd) ? 2'd3 : 2'd2;
                        2'd2: st_p2 <= (accf[2] || !pass_rd) ? 2'd3 : 2'd2;
                        default: st_p3 <= (accf[3] || !pass_rd) ? 2'd3 : 2'd2;
                    endcase
                end
                idx <= idx + 4'd1;
            end
            rret <= S_NEXT; state <= S_REND;
        end

        // ---------------- retention ----------------
        S_RW_A: bus(A_DIRA, {8'h0, ri, 8'h0} >> (8 - RET_SHIFT), 1'b1, S_RW_D);
        S_RW_D: bus(A_DIRD, {16'h0, ret_data(ri)}, 1'b1, S_RW_NEXT);
        S_RW_NEXT: begin
            if (ri == RET_LAST) begin
                st_r <= 3'd2; ret_sec <= 6'd0; sec_cnt <= 32'd0;
                rret <= S_RWAIT; state <= S_REND;
            end else begin ri <= ri + 16'd1; state <= S_RW_A; end
        end
        S_RWAIT: begin
            if (sec_cnt >= CLK_HZ - 32'd1) begin
                sec_cnt <= 32'd0;
                ret_sec <= ret_sec + 6'd1;
                if (ret_sec + 6'd1 >= RET_SEC) begin
                    st_r <= 3'd3; ri <= 16'h0;
                    rret <= S_RR_A; state <= S_REND;
                end else begin rret <= S_RWAIT; state <= S_REND; end
            end else sec_cnt <= sec_cnt + 32'd1;
        end
        S_RR_A: bus(A_DIRA, {8'h0, ri, 8'h0} >> (8 - RET_SHIFT), 1'b1, S_RR_D);
        S_RR_D: bus(A_DIRD, 32'h0, 1'b0, S_RR_CHK);
        S_RR_CHK: begin
            if (rd[15:0] != ret_data(ri)) begin
                if (ret_err == 16'h0) ret_fa <= {8'h0, ri, 8'h0} >> (8 - RET_SHIFT);
                if (ret_err != 16'hFFFF) ret_err <= ret_err + 16'd1;
            end
            if (ri == RET_LAST) state <= S_RET_FIN;
            else begin ri <= ri + 16'd1; state <= S_RR_A; end
        end
        S_RET_FIN: begin
            st_r <= (ret_err == 16'h0) ? 3'd4 : 3'd5;
            run_count <= run_count + 16'd1;
            idx <= 4'd0;
            rret <= S_NEXT; state <= S_REND;
        end
        default: state <= S_RST;
        endcase
    end
end

endmodule

`default_nettype wire
