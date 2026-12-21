// S3 Vision864 / Trio64 8514/A 2D Graphics Accelerator Engine
// Implements classic 8514/A I/O ports (0x42E8..0xFEE8) + S3 MMIO (0xA0000..0xAFFFF,
// packed 0x8100..0x814E, PIX_TRANS 0x0000..0x7FFF / 0xE2E8) directly against the
// HPS DDR3 SVGA framebuffer (base 0x3F80_0000).
//
// 64-bit Wide / Burst Fast Paths (matching real Vision864/Trio64 64-bit DRAM):
//   - OP_RECT:        streaming 64-bit QWORD fills (1 QWORD/clock)
//   - OP_PAT:         cached 8x8 pattern QWORD streaming (1 QWORD/clock, 8 reads/rect)
//   - OP_BLIT:        Avalon-MM 64-beat burst read into M10K row buffer + barrel-shifted
//                     64-bit QWORD streaming writes (supports overlapping R->L & B->T)
//   - OP_PT Mono:     8-pixel/beat 64-bit color expansion (opaque & transparent)
//   - OP_PT Color:    64-bit QWORD write-combining across consecutive PIX_TRANS writes
//   - Cooperative yield_req pauses streaming immediately when svga_linebuf needs DDR3.

(* altera_attribute = "-name OPTIMIZATION_TECHNIQUE BALANCED; -name QII_AUTO_PACKED_REGISTERS AUTO" *)
module s3_accel #(
    parameter [28:0] FB_BASE_WORDS = 29'h07F0_0000 // byte address 0x3F80_0000 >> 3
) (
    input  wire        clk,
    input  wire        reset,
    input  wire        enable,

    input  wire  [2:0] screen_width_sel, // {CR50[7:6], CR50[0]}
    input  wire  [1:0] color_depth,      // 0=8bpp, 1=15bpp, 2=16bpp, 3=32bpp

    // Unified 32-bit CPU access (I/O ports & MMIO)
    input  wire        cpu_req,
    input  wire        cpu_wr,
    input  wire        cpu_is_mmio,
    input  wire [15:0] cpu_addr,
    input  wire  [3:0] cpu_be,
    input  wire [31:0] cpu_wdata,
    output wire        cpu_wait,
    output reg  [31:0] cpu_rdata,
    output reg         cpu_rvalid,

    output wire        busy,

    // DDR3 master interface (shared arbiter slot)
    input  wire        start_ok,
    input  wire        yield_req,        // svga_linebuf wants DDR3: yield on next beat
    output wire        ddr_active,
    output wire [28:0] ddr_addr,
    output reg  [63:0] ddr_din,
    output reg   [7:0] ddr_be,
    output reg   [7:0] ddr_burstcnt,
    output reg         ddr_we,
    output reg         ddr_rd,
    input  wire [63:0] ddr_dout,
    input  wire        ddr_dout_ready,
    input  wire        ddr_busy
);

// ----------------------------------------------------------------------------
// 512-entry x 53-bit Write Command/Data FIFO (M10K BRAM)
// Entry = {is_mmio, addr[15:0], be[3:0], wdata[31:0]}
// ----------------------------------------------------------------------------
localparam FIFO_BITS  = 9;
localparam FIFO_DEPTH = 1 << FIFO_BITS;

(* ramstyle = "M10K, no_rw_check" *) reg [52:0] fifo_mem [0:FIFO_DEPTH-1];
reg [FIFO_BITS-1:0] fifo_wr_ptr;
reg [FIFO_BITS-1:0] fifo_rd_ptr;
reg [FIFO_BITS:0]   fifo_cnt;

wire fifo_empty = (fifo_cnt == 0);
wire fifo_high  = (fifo_cnt >= 10'd496);

reg [52:0] fifo_rd_q;
wire       fifo_pop;
wire       fifo_push = enable && cpu_req && cpu_wr && !fifo_high;

always @(posedge clk) begin
    if (fifo_push)
        fifo_mem[fifo_wr_ptr] <= {cpu_is_mmio, cpu_addr, cpu_be, cpu_wdata};
    if (fifo_pop)
        fifo_rd_q <= fifo_mem[fifo_rd_ptr];
end

always @(posedge clk) begin
    if (reset || !enable) begin
        fifo_wr_ptr   <= 0;
        fifo_rd_ptr   <= 0;
        fifo_cnt      <= 0;
    end else begin
        if (fifo_push) fifo_wr_ptr <= fifo_wr_ptr + 1'd1;
        if (fifo_pop)  fifo_rd_ptr <= fifo_rd_ptr + 1'd1;
        case ({fifo_push, fifo_pop})
            2'b10: fifo_cnt <= fifo_cnt + 1'd1;
            2'b01: fifo_cnt <= fifo_cnt - 1'd1;
            default: ;
        endcase
    end
end

// ----------------------------------------------------------------------------
// 512 x 64-bit Scanline / Pattern Row Buffer (4 M10K BRAMs, 0 ALMs)
// Holds up to 4096 bytes (full S3 scanline at 8/16/32bpp) for burst OP_BLIT
// and cached 8x8 pattern rows (slots 0..31) for OP_PAT.
// ----------------------------------------------------------------------------
(* ramstyle = "M10K, no_rw_check" *) reg [63:0] blit_buf [0:511];
wire       bbuf_we_w = (eng_state == E_BLIT_RD_W) && ddr_dout_ready;
reg  [8:0] bbuf_raddr;
reg [63:0] bbuf_rq;

always @(posedge clk) begin
    if (bbuf_we_w) blit_buf[b_ridx] <= ddr_dout;
    bbuf_rq <= blit_buf[bbuf_raddr];
end

// ----------------------------------------------------------------------------
// 8514/A & S3 Accelerator Register File
// ----------------------------------------------------------------------------
reg [11:0] curx, cury;
reg [13:0] destx, desty;
reg [13:0] err_term;
reg [11:0] map_cnt;      // MAJ_AXIS_PCNT
reg [11:0] mip_cnt;      // MIN_AXIS_PCNT
reg [15:0] cur_cmd;
reg [15:0] advfunc_cntl;

reg [31:0] forecolor;
reg [31:0] backcolor;
reg [31:0] writemask;
reg [31:0] readmask;
reg [31:0] color_compare;
reg [15:0] foremix;
reg [15:0] backmix;

reg [11:0] clip_x1, clip_y1, clip_x2, clip_y2;
reg [11:0] pix_cntl;
reg [11:0] control1;     // MULT_MISC (bit 8=cmp_en, bit 7=cmp_ne, bit 9=32b_dual, bit 4=hi_sel)
reg [11:0] control2;     // MULT_MISC2
reg  [3:0] read_sel;

// Active PIX_TRANS transfer state
reg        wait_active;
reg [15:0] wait_cmd;
reg [11:0] wait_x1;
reg [11:0] wait_x, wait_y;
reg [11:0] wait_xrem, wait_yrem;
reg        wait_half_valid;
reg [15:0] wait_half_data;

// Active drawing engine state
localparam [4:0]
    E_IDLE          = 5'd0,
    E_DECODE        = 5'd1,
    E_STEP          = 5'd2,
    E_RD_SRC        = 5'd3,
    E_RD_SRC_W      = 5'd4,
    E_RD_DST        = 5'd5,
    E_RD_DST_W      = 5'd6,
    E_WR_DST        = 5'd7,
    E_NEXT          = 5'd8,
    E_PT_UNPACK     = 5'd9,
    E_SSV_NEXT      = 5'd10,
    E_PT_RD         = 5'd11,
    E_PT_RD_W       = 5'd12,
    E_POLY_EDGE     = 5'd13,
    // 64-bit QWORD / Burst Fast Paths (compact shared states)
    E_FAST_ROW      = 5'd14, // OP_RECT / OP_PAT row clip & address setup
    E_FAST_FILL     = 5'd15, // OP_RECT / OP_PAT / OP_BLIT streaming 1 QWORD/clock write
    E_BLIT_ROW0     = 5'd16, // OP_BLIT clip + source burst range
    E_BLIT_ROW1     = 5'd17, // OP_BLIT dest write range + barrel-shift offset
    E_BLIT_RD       = 5'd18, // OP_BLIT & OP_PAT burst read issue (1..64 beats)
    E_BLIT_RD_W     = 5'd19, // OP_BLIT & OP_PAT burst read capture into blit_buf
    E_BLIT_PRIME    = 5'd20, // Prime b_lo/rc_data/bbuf_rq from blit_buf
    E_PT_FAST       = 5'd21; // Unified OP_PT fast engine (64-bit mono expand + color write-combine)

reg [4:0] eng_state;
reg       wb_valid;      // 1 when color PIX_TRANS write-combining buffer holds unflushed data
reg       wb_ret_decode; // after E_WB_FLUSH, return to E_DECODE instead of E_IDLE
wire eng_busy = (eng_state != E_IDLE) || wb_valid;
assign busy = !fifo_empty || eng_busy;

wire [15:0] cpu_dw = {cpu_addr[15:2], 2'b00};
wire is_pt_rd = cpu_req && !cpu_wr && ((cpu_is_mmio && !cpu_addr[15]) || (cpu_dw == 16'hE2E8)) && ((wait_active && !wait_cmd[0]) || wait_half_valid);
reg        pt_rd_done;
reg [31:0] pt_rd_acc;
reg  [2:0] pt_rd_bytes, pt_rd_idx;
reg  [1:0] pt_rd_shift;
reg        pt_rd_rowend;

wire is_stat_rd = (cpu_addr[15:1] == 15'h4D74) || (cpu_addr[15:1] == 15'h408C) ||
                  (cpu_addr[15:1] == 15'h2174) || (cpu_addr[15:1] == 15'h40F6);
wire rd_needs_drain = cpu_req && !cpu_wr && !is_stat_rd &&
                      ((!fifo_empty || eng_busy) || (is_pt_rd && !pt_rd_done));
assign cpu_wait = enable && fifo_high;

// Pop next FIFO entry immediately when E_IDLE -> E_DECODE (0-bubble BRAM read),
// unless flushing wb_valid on idle/yield.
wire wb_idle_flush = wb_valid && (fifo_empty || yield_req);
assign fifo_pop = enable && (eng_state == E_IDLE) && !fifo_empty && !wb_idle_flush;

// ----------------------------------------------------------------------------
// CPU Read Path
// ----------------------------------------------------------------------------
wire  [7:0] gp_fifo_stat = (fifo_cnt >= 10'd480) ? 8'hFF : 8'h00;
wire [15:0] gp_stat_val  = {5'd0, ~busy, busy, (wait_active && !wait_cmd[0]) || wait_half_valid, gp_fifo_stat};
reg   [7:0] vse_46e8;

reg [15:0] mf_rd_val;
always @(*) begin
    case (read_sel)
        4'd0:  mf_rd_val = {4'd0, mip_cnt};
        4'd1:  mf_rd_val = {4'd0, clip_y1};
        4'd2:  mf_rd_val = {4'd0, clip_x1};
        4'd3:  mf_rd_val = {4'd0, clip_y2};
        4'd4:  mf_rd_val = {4'd0, clip_x2};
        4'd5:  mf_rd_val = {4'd0, pix_cntl};
        4'd6:  mf_rd_val = {4'd0, control1};
        4'd7:  mf_rd_val = {4'd0, curx};
        4'd8:  mf_rd_val = {4'd0, cury};
        4'd10: mf_rd_val = {4'd0, control2};
        default: mf_rd_val = 16'd0;
    endcase
end

reg rd_fired;
always @(posedge clk) begin
    cpu_rvalid <= 1'b0;
    rd_fired   <= 1'b0;
    if (reset || !enable) begin
        cpu_rdata <= 32'd0;
    end else if (cpu_req && !cpu_wr && !rd_needs_drain && !rd_fired) begin
        cpu_rvalid <= 1'b1;
        rd_fired   <= 1'b1;
        if (pt_rd_done) begin
            case (pt_rd_shift)
                2'd1:    cpu_rdata <= {pt_rd_acc[23:0], 8'd0};
                2'd2:    cpu_rdata <= {pt_rd_acc[15:0], 16'd0};
                2'd3:    cpu_rdata <= {pt_rd_acc[7:0],  24'd0};
                default: cpu_rdata <= pt_rd_acc;
            endcase
        end else case ({cpu_addr[15:2], 2'b00})
            16'h42E8: cpu_rdata <= {24'd0, 1'b1, 5'd0, ~busy, 1'b0};
            16'h46E8: cpu_rdata <= {24'd0, vse_46e8};
            16'h4AE8: cpu_rdata <= {16'd0, advfunc_cntl};
            16'h8118,
            16'h9AE8: cpu_rdata <= {16'd0, gp_stat_val};
            16'h81EC: cpu_rdata <= 32'h0000_7000;
            16'h82E8: cpu_rdata <= {20'd0, cury};
            16'h86E8: cpu_rdata <= {20'd0, curx};
            16'h8AE8: cpu_rdata <= {18'd0, desty};
            16'h8EE8: cpu_rdata <= {18'd0, destx};
            16'h92E8: cpu_rdata <= {18'd0, err_term};
            16'h96E8: cpu_rdata <= {20'd0, map_cnt};
            16'hBEE8: cpu_rdata <= {16'd0, mf_rd_val};
            default:  cpu_rdata <= 32'd0;
        endcase
    end
end

// ----------------------------------------------------------------------------
// Screen Pitch / 32 & Byte Address Calculator (uses 1 of 50 spare Cyclone V DSP blocks, saves ~90 ALMs!)
// Every S3 pitch (640,800,1024,1152,1280,1600) is a multiple of 32 pixels -> low 5 pixel bits depend
// ONLY on addr_x_in[4:0], decoupling shared_baddr[4:0] completely from the DSP multiplier!
// ----------------------------------------------------------------------------
reg [5:0] screen_pitch_div32;
always @(*) begin
    case (screen_width_sel)
        3'b010:  screen_pitch_div32 = 6'd20; // 640 / 32
        3'b100:  screen_pitch_div32 = 6'd25; // 800 / 32
        3'b000:  screen_pitch_div32 = 6'd32; // 1024 / 32
        3'b001:  screen_pitch_div32 = 6'd36; // 1152 / 32
        3'b110:  screen_pitch_div32 = 6'd40; // 1280 / 32
        3'b111:  screen_pitch_div32 = 6'd50; // 1600 / 32
        default: screen_pitch_div32 = 6'd32;
    endcase
end

function automatic [63:0] rep_px64(input [31:0] px, input [1:0] depth);
    case (depth)
        2'd0:    rep_px64 = {8{px[7:0]}};
        2'd3:    rep_px64 = {2{px}};
        default: rep_px64 = {4{px[15:0]}};
    endcase
endfunction

function automatic [7:0] rev8(input [7:0] b);
    rev8 = {b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]};
endfunction

function automatic [63:0] barrel_shift64(input [63:0] hi, input [63:0] lo, input [2:0] sh);
    case (sh)
        3'd0: barrel_shift64 = lo;
        3'd1: barrel_shift64 = {hi[7:0],  lo[63:8]};
        3'd2: barrel_shift64 = {hi[15:0], lo[63:16]};
        3'd3: barrel_shift64 = {hi[23:0], lo[63:24]};
        3'd4: barrel_shift64 = {hi[31:0], lo[63:32]};
        3'd5: barrel_shift64 = {hi[39:0], lo[63:40]};
        3'd6: barrel_shift64 = {hi[47:0], lo[63:48]};
        3'd7: barrel_shift64 = {hi[55:0], lo[63:56]};
    endcase
endfunction

function automatic [31:0] extract_pixel(input [63:0] qw, input [2:0] boff, input [1:0] depth);
    begin
        case (depth)
            2'd0:    extract_pixel = {24'd0, qw[boff*8 +: 8]};
            2'd1,
            2'd2:    extract_pixel = {16'd0, qw[{boff[2:1], 4'd0} +: 16]};
            default: extract_pixel = qw[{boff[2], 5'd0} +: 32];
        endcase
    end
endfunction

function automatic [31:0] apply_mix(input [3:0] op, input [31:0] src, input [31:0] dst);
    reg [3:0] lut;
    integer k;
    begin
        case (op)
            4'h0: lut = 4'b0101;
            4'h1: lut = 4'b0000;
            4'h2: lut = 4'b1111;
            4'h3: lut = 4'b1010;
            4'h4: lut = 4'b0011;
            4'h5: lut = 4'b0110;
            4'h6: lut = 4'b1001;
            4'h7: lut = 4'b1100;
            4'h8: lut = 4'b0111;
            4'h9: lut = 4'b1011;
            4'hA: lut = 4'b1101;
            4'hB: lut = 4'b1110;
            4'hC: lut = 4'b1000;
            4'hD: lut = 4'b0100;
            4'hE: lut = 4'b0010;
            4'hF: lut = 4'b0001;
        endcase
        for (k = 0; k < 32; k = k + 1)
            apply_mix[k] = lut[{src[k], dst[k]}];
    end
endfunction

function automatic [31:0] apply_mix_nodst(input [3:0] op, input [31:0] src);
    begin
        case (op)
            4'h1:    apply_mix_nodst = 32'd0;
            4'h2:    apply_mix_nodst = 32'hFFFF_FFFF;
            4'h4:    apply_mix_nodst = ~src;
            default: apply_mix_nodst = src;
        endcase
    end
endfunction

function automatic [31:0] depth_mask(input [1:0] depth);
    begin
        case (depth)
            2'd0:    depth_mask = 32'h0000_00FF;
            2'd1:    depth_mask = 32'h0000_7FFF;
            2'd2:    depth_mask = 32'h0000_FFFF;
            default: depth_mask = 32'hFFFF_FFFF;
        endcase
    end
endfunction

// ----------------------------------------------------------------------------
// 64-bit Single-QWORD Read Cache (for fallback pixel-by-pixel ROPs / E_PT_RD)
// ----------------------------------------------------------------------------
reg        rc_valid;
reg [18:0] rc_tag;
reg [63:0] rc_data;

// ----------------------------------------------------------------------------
// Drawing Engine Working Registers
// ----------------------------------------------------------------------------
localparam [2:0]
    OP_RECT   = 3'd0,
    OP_BLIT   = 3'd1,
    OP_PAT    = 3'd2,
    OP_LINE_B = 3'd3,
    OP_LINE_V = 3'd4,
    OP_PT     = 3'd5,
    OP_POLY   = 3'd6;

reg  [2:0] op_kind;
reg [11:0] sx, sy;
reg [11:0] dx_pos, dy_pos;
reg [11:0] dx_start, sx_start;
reg [11:0] x_rem, y_rem;
reg        dir_x, dir_y;
reg        line_steep;
reg        line_draw;
reg  [2:0] line_oct;
reg signed [13:0] bres_e;
reg signed [13:0] bres_axstp;
reg signed [13:0] bres_diastp;

reg        ssv_second;
reg  [7:0] ssv_hi_byte;

reg [31:0] pt_word;
reg  [2:0] pt_len;
reg  [5:0] pt_bit_idx;
reg  [5:0] pt_bit_total;
reg        pt_is_mono;
reg [31:0] pt_cur_src;
reg        pt_cur_bit;
reg        pt_newline;

// Shared 64-bit Fast Engine Registers (b_hi shares rc_data; PT Color stages directly in ddr_din/ddr_be/ddr_qaddr)
reg [18:0] ddr_qaddr;      // 19-bit QWORD offset in 4 MB VRAM (ddr_addr = FB_BASE_WORDS | ddr_qaddr)
assign ddr_addr = FB_BASE_WORDS | {10'd0, ddr_qaddr};
reg [18:0] fq_cur;         // next QWORD offset in 4 MB VRAM
reg  [9:0] fq_rem;         // remaining QWORDs to write on current row
reg  [7:0] fq_be0, fq_be1; // first/last QWORD byte masks
reg        fq_first;
reg [63:0] b_lo;           // BLIT barrel-shift low QWORD (high QWORD reuses rc_data)
reg  [8:0] b_ridx;         // blit_buf read pointer
reg  [9:0] b_rd_rem;       // remaining QWORDs to burst-read
reg  [7:0] b_burst_rem;    // remaining beats in active DDR3 read burst
reg  [2:0] b_shift;        // (src_b0[2:0] - dst_b0[2:0]) & 7
reg        b_src_lt_dst;
reg  [1:0] b_prime;
reg  [7:0] pat_cached;     // 1 bit per row 0..7 of 8x8 pattern
reg [11:0] span_cx0, span_cx1, span_sx0;
reg        pt_wr_pend;     // pending 1-beat DDR write inside E_PT_MONO_FAST / E_PT_COLOR_FAST

// Single shared calc_byte_addr input mux (0 extra pitch calculators!)
reg [11:0] addr_x_in, addr_y_in;
always @(*) begin
    case (eng_state)
        E_PT_RD, E_PT_RD_W, E_PT_FAST: begin
            addr_x_in = wait_x;
            addr_y_in = wait_y;
        end
        E_RD_SRC, E_RD_SRC_W: begin
            addr_x_in = (op_kind == OP_PAT) ? (sx_start + {9'd0, dx_pos[2:0]}) : sx;
            addr_y_in = (op_kind == OP_PAT) ? (sy       + {9'd0, dy_pos[2:0]}) : sy;
        end
        E_FAST_ROW: begin
            // For OP_PAT cache miss we need pattern row addr; otherwise clipped dest span start
            addr_x_in = (op_kind == OP_PAT && !pat_cached[dy_pos[2:0]]) ? sx_start : span_cx0;
            addr_y_in = (op_kind == OP_PAT && !pat_cached[dy_pos[2:0]]) ? (sy + {9'd0, dy_pos[2:0]}) : dy_pos;
        end
        E_BLIT_ROW0: begin
            addr_x_in = span_sx0;
            addr_y_in = sy;
        end
        E_BLIT_ROW1: begin
            addr_x_in = span_cx0;
            addr_y_in = dy_pos;
        end
        default: begin
            addr_x_in = dx_pos;
            addr_y_in = dy_pos;
        end
    endcase
end
(* multstyle = "dsp" *) wire [17:0] shared_row_pix32 = addr_y_in * screen_pitch_div32;
wire [18:0] shared_pix_hi  = {1'b0, shared_row_pix32} + {12'd0, addr_x_in[11:5]};
wire [23:0] shared_pix_idx = {shared_pix_hi, addr_x_in[4:0]};
wire [23:0] shared_baddr   = (color_depth == 2'd0) ? shared_pix_idx :
                             (color_depth == 2'd3) ? {shared_pix_idx[21:0], 2'b00} :
                                                     {shared_pix_idx[22:0], 1'b0};

reg [23:0] cur_dst_baddr;
reg [15:0] cur_mix;
reg [31:0] cur_srcval;

reg ddr_own;
assign ddr_active = ddr_own;

wire        f_is_mmio = fifo_rd_q[52];
wire [15:0] f_addr    = fifo_rd_q[51:36];
wire  [3:0] f_be      = fifo_rd_q[35:32];
wire [31:0] f_wdata   = fifo_rd_q[31:0];
wire [15:0] f_dw      = {f_addr[15:2], 2'b00};

wire px_in_clip = !dx_pos[11] && !dy_pos[11] &&
                  (dx_pos >= clip_x1) && (dx_pos <= clip_x2) &&
                  (dy_pos >= clip_y1) && (dy_pos <= clip_y2);

wire [31:0] dmask = depth_mask(color_depth);
wire full_wmask = ((writemask & dmask) == dmask);
wire [1:0] mix_sel = pix_cntl[7:6];

// Fast-path eligibility predicates
wire rop_nodst_fg = (foremix[3:0] == 4'h1) || (foremix[3:0] == 4'h2) ||
                    (foremix[3:0] == 4'h4) || (foremix[3:0] == 4'h7);
wire rop_nodst_bg = (backmix[3:0] == 4'h1) || (backmix[3:0] == 4'h2) ||
                    (backmix[3:0] == 4'h4) || (backmix[3:0] == 4'h7);
wire fg_is_noop   = (foremix[3:0] == 4'h3);
wire bg_is_noop   = (backmix[3:0] == 4'h3);
wire fg_src_const = (foremix[6:5] == 2'd0) || (foremix[6:5] == 2'd1);
wire bg_src_const = (backmix[6:5] == 2'd0) || (backmix[6:5] == 2'd1);

wire pt_mono_fast_ok = dir_x && line_draw && full_wmask && !control1[8] &&
                       (mix_sel == 2'd2) &&
                       (fg_is_noop || (rop_nodst_fg && fg_src_const)) &&
                       (bg_is_noop || (rop_nodst_bg && bg_src_const));

wire pt_color_fast_ok = dir_x && line_draw && full_wmask && !control1[8] &&
                        (mix_sel == 2'd0) && (foremix[3:0] == 4'h7) && (foremix[6:5] == 2'd2);

// Combinational M10K read address so streaming E_FAST_FILL (OP_BLIT & OP_PAT)
// has 0-bubble stall-safe 1-QWORD/clock reads!
wire fast_fill_adv = (eng_state == E_FAST_FILL) && ddr_own && ddr_we && !ddr_busy && (fq_rem != 10'd0) && !yield_req;
wire fast_fill_go0 = (eng_state == E_FAST_FILL) && !ddr_own && start_ok && !yield_req;

function automatic [8:0] pat_buf_slot(input [2:0] row, input [1:0] qsub, input [1:0] depth);
    case (depth)
        2'd0:    pat_buf_slot = {6'd0, row};
        2'd1,
        2'd2:    pat_buf_slot = {5'd0, row, qsub[0]};
        default: pat_buf_slot = {4'd0, row, qsub};
    endcase
endfunction

always @(*) begin
    if (eng_state == E_BLIT_PRIME) begin
        bbuf_raddr = b_ridx;
    end else if (eng_state == E_FAST_FILL && op_kind == OP_BLIT) begin
        bbuf_raddr = (fast_fill_adv || fast_fill_go0) ? (b_ridx + 9'd1) : b_ridx;
    end else if (eng_state == E_FAST_FILL && op_kind == OP_PAT) begin
        bbuf_raddr = pat_buf_slot(dy_pos[2:0], (fast_fill_adv || fast_fill_go0) ? (fq_cur[1:0] + 2'd1) : fq_cur[1:0], color_depth);
    end else if (eng_state == E_FAST_ROW && op_kind == OP_PAT) begin
        bbuf_raddr = pat_buf_slot(dy_pos[2:0], shared_baddr[4:3], color_depth);
    end else begin
        bbuf_raddr = b_ridx;
    end
end

// Shared dual-write decode for 0xA2E8..0xB2E8 and packed MMIO 0x8120..0x8130
// (exact Vision864/Trio64 semantics):
// - control1[9]==1 (32-bit reg mode), 8/15/16bpp, packed MMIO 0x8120..0x8130, or
//   32-bit writes (f_be==4'b1111): direct byte-lane write via f_be (16-bit write
//   f_be=4'b0011 preserves upper 16 bits [31:16] instead of zeroing them!)
// - control1[9]==0 & 32bpp & non-32-bit 0xA2E8..0xB2E8 write: alternating lo/hi
//   16-bit halves via control1[4], auto-toggling on high byte of the 16-bit half.
wire        dw_alt32   = (color_depth == 2'd3) && !control1[9] && (f_be != 4'b1111) && (f_dw[15:8] != 8'h81);
wire        dw_hi_lane = (f_be[1:0] == 2'b00);
wire  [1:0] dw_be16    = dw_hi_lane ? f_be[3:2] : f_be[1:0];
wire [15:0] dw_val16   = dw_hi_lane ? f_wdata[31:16] : f_wdata[15:0];
wire  [3:0] dw_be      = dw_alt32 ? (control1[4] ? {dw_be16, 2'b00} : {2'b00, dw_be16}) : f_be;
wire [31:0] dw_val     = dw_alt32 ? {dw_val16, dw_val16} : f_wdata;
wire        dw_tog_hi  = dw_alt32 && dw_be16[1];

function automatic [11:0] oct_dx(input [2:0] oct);
    case (oct)
        3'd0, 3'd1, 3'd7: oct_dx = 12'd1;
        3'd3, 3'd4, 3'd5: oct_dx = 12'hFFF;
        default:          oct_dx = 12'd0;
    endcase
endfunction

function automatic [11:0] oct_dy(input [2:0] oct);
    case (oct)
        3'd5, 3'd6, 3'd7: oct_dy = 12'd1;
        3'd1, 3'd2, 3'd3: oct_dy = 12'hFFF;
        default:          oct_dy = 12'd0;
    endcase
endfunction

// ----------------------------------------------------------------------------
// Main Accelerator Control & Pixel Engine FSM
// ----------------------------------------------------------------------------
reg [15:0] launch_cmd;
reg        do_launch;
reg        is_pix_trans;
reg  [2:0] pt_wlen;
reg [31:0] pt_wval;
reg [15:0] mf_val;
reg [15:0] next_mix;
reg [31:0] next_src;
reg        rop_needs_dst;
reg        rop_is_noop;
reg        cmp_fail;
reg [31:0] final_px;
reg [23:0] tmp_baddr;
reg  [2:0] boff;
reg  [5:0] bidx_swap;
reg [11:0] nxt_dx, nxt_dy;
integer    bi;

// Single shared extract_pixel across E_RD_SRC, E_RD_DST, E_PT_RD (saves 2x 64-to-32 muxes)
wire [2:0]  rc_boff = (eng_state == E_RD_DST) ? cur_dst_baddr[2:0] : shared_baddr[2:0];
wire [31:0] rc_px   = extract_pixel(rc_data, rc_boff, color_depth);

// Single shared 64-bit barrel shifter + 15bpp mask across OP_BLIT & OP_PAT (GXcopy fast paths)
wire [63:0] blit_sh64  = barrel_shift64(rc_data, b_lo, b_shift);
wire [63:0] fast_raw64 = (op_kind == OP_BLIT) ? blit_sh64 : bbuf_rq;
wire [63:0] fast_out64 = (color_depth == 2'd1) ? (fast_raw64 & 64'h7FFF_7FFF_7FFF_7FFF) : fast_raw64;

// Single shared 8-pixel mono bit window (static pt_word -> eliminates 55:1 pt_word mux!)
wire [39:0] pt_mono_sh = {8'd0, pt_word} >> pt_bit_idx[4:0];
wire  [7:0] mono_win8  = pt_mono_sh[7:0];

// Single shared 2-subtractor 8-pixel clip mask for E_PT_FAST (decoupled from DSP multiply!)
wire pt_y_ok = !wait_y[11] && (wait_y >= clip_y1) && (wait_y <= clip_y2) && !clip_x1[11];
wire signed [12:0] pt_sx     = {wait_x[11], wait_x};
wire signed [12:0] pt_cx1    = {1'b0, clip_x1};
wire signed [12:0] pt_cx2    = clip_x2[11] ? 13'sd2047 : {1'b0, clip_x2};
wire signed [12:0] pt_diff_l = pt_cx1 - pt_sx;
wire signed [12:0] pt_diff_r = pt_cx2 - pt_sx;
reg  [7:0] pt_k_ok;
always @(*) begin : gen_pt_k_ok
    integer ki;
    reg l_ok, r_ok;
    for (ki = 0; ki < 8; ki = ki + 1) begin
        l_ok = pt_diff_l[12] || ((pt_diff_l[11:3] == 9'd0) && (ki[2:0] >= pt_diff_l[2:0]));
        r_ok = !pt_diff_r[12] && ((|pt_diff_r[11:3]) || (ki[2:0] <= pt_diff_r[2:0]));
        pt_k_ok[ki] = pt_y_ok && l_ok && r_ok;
    end
end

// Single shared scalar pixel evaluator across E_STEP & E_RD_SRC + shared rep_px64 across scalar & OP_RECT
wire [15:0] ev_mix = (eng_state == E_RD_SRC)
                     ? ((mix_sel == 2'd3 && ((rc_px & readmask & dmask) == 32'd0)) ? backmix : foremix)
                     : ((op_kind == OP_PT && pt_is_mono) ? (pt_cur_bit ? foremix : backmix) : foremix);
reg  [31:0] ev_src_raw;
always @(*) begin
    case (ev_mix[6:5])
        2'd0:    ev_src_raw = backcolor;
        2'd1:    ev_src_raw = forecolor;
        2'd2:    ev_src_raw = (eng_state == E_RD_SRC) ? 32'd0 : pt_cur_src;
        default: ev_src_raw = (eng_state == E_RD_SRC) ? rc_px : 32'd0;
    endcase
end
wire [31:0] ev_src       = ev_src_raw & dmask;
wire        ev_noop      = (ev_mix[3:0] == 4'h3);
wire        ev_cmp_fail  = control1[8] && (control1[7] != (ev_src == (color_compare & dmask)));
wire        ev_need_dst  = !full_wmask ||
                           (ev_mix[3:0] != 4'h1 && ev_mix[3:0] != 4'h2 &&
                            ev_mix[3:0] != 4'h4 && ev_mix[3:0] != 4'h7);
wire [31:0] ev_nodst_px  = apply_mix_nodst(ev_mix[3:0], ev_src) & dmask;
wire [31:0] dst_mix_px   = ((apply_mix(cur_mix[3:0], cur_srcval, rc_px) & writemask) | (rc_px & ~writemask)) & dmask;
wire [31:0] rect_const_px= apply_mix_nodst(foremix[3:0], ((foremix[6:5] == 2'd0) ? backcolor : forecolor) & dmask) & dmask;
wire [31:0] rep_in_px    = (eng_state == E_DECODE) ? rect_const_px :
                           (eng_state == E_RD_DST) ? dst_mix_px    : ev_nodst_px;
wire [63:0] rep_out64    = rep_px64(rep_in_px, color_depth);

// Shared span byte-length / end-QWORD calculation for E_FAST_ROW & E_BLIT_ROW1
wire [11:0] span_w_w      = span_cx1 - span_cx0;
wire [23:0] span_bytes_m1 = (color_depth == 2'd0) ? {12'd0, span_w_w} :
                            (color_depth == 2'd3) ? {10'd0, span_w_w, 2'b11} : {11'd0, span_w_w, 1'b1};
wire [23:0] dst_span_b1   = shared_baddr + span_bytes_m1;
wire [18:0] dst_span_qw0  = shared_baddr[21:3];
wire [18:0] dst_span_qw1  = (|dst_span_b1[23:22]) ? 19'h7FFFF : dst_span_b1[21:3];
wire  [9:0] dst_span_rem  = dst_span_qw1[9:0] - dst_span_qw0[9:0] + 10'd1;
wire  [7:0] dst_span_be0  = 8'hFF << shared_baddr[2:0];
wire  [7:0] dst_span_be1  = (|dst_span_b1[23:22]) ? 8'hFF : (8'hFF >> (3'd7 - dst_span_b1[2:0]));

// Shared E_PT_FAST chunk / mask / lane calculation (100% independent of DSP multiply for 85 MHz timing!)
wire  [2:0] pt_boff_w  = (color_depth == 2'd0) ? wait_x[2:0] :
                         (color_depth == 2'd3) ? {wait_x[0], 2'b00} : {wait_x[1:0], 1'b0};
wire  [5:0] pt_bleft_w = pt_bit_total - pt_bit_idx;
wire  [3:0] pt_rpix_w  = (|wait_xrem[11:3]) ? 4'd8 : ({1'b0, wait_xrem[2:0]} + 4'd1);
wire  [3:0] pt_bpix_w  = (|pt_bleft_w[5:3]) ? 4'd8 : {1'b0, pt_bleft_w[2:0]};
wire  [3:0] pt_qpix_w  = (color_depth == 2'd0) ? (4'd8 - {1'b0, pt_boff_w}) :
                         (color_depth == 2'd3) ? (4'd2 - {3'd0, pt_boff_w[2]}) :
                                                 (4'd4 - {2'd0, pt_boff_w[2:1]});
wire  [3:0] pt_min1_w  = (pt_qpix_w < pt_rpix_w) ? pt_qpix_w : pt_rpix_w;
wire  [3:0] pt_chunk_w = (pt_min1_w < pt_bpix_w) ? pt_min1_w : pt_bpix_w;
reg   [7:0] pt_cmask8;
always @(*) begin
    case (pt_chunk_w)
        4'd1:    pt_cmask8 = 8'h01;
        4'd2:    pt_cmask8 = 8'h03;
        4'd3:    pt_cmask8 = 8'h07;
        4'd4:    pt_cmask8 = 8'h0F;
        4'd5:    pt_cmask8 = 8'h1F;
        4'd6:    pt_cmask8 = 8'h3F;
        4'd7:    pt_cmask8 = 8'h7F;
        default: pt_cmask8 = 8'hFF;
    endcase
end
wire  [7:0] pt_val_k   = pt_k_ok & pt_cmask8;
wire  [7:0] pt_v_exp   = (color_depth == 2'd0) ? pt_val_k :
                         (color_depth == 2'd3) ? {{4{pt_val_k[1]}}, {4{pt_val_k[0]}}} :
                                                 {{2{pt_val_k[3]}}, {2{pt_val_k[2]}}, {2{pt_val_k[1]}}, {2{pt_val_k[0]}}};
wire  [7:0] pt_b_exp   = (color_depth == 2'd0) ? mono_win8 :
                         (color_depth == 2'd3) ? {{4{mono_win8[1]}}, {4{mono_win8[0]}}} :
                                                 {{2{mono_win8[3]}}, {2{mono_win8[2]}}, {2{mono_win8[1]}}, {2{mono_win8[0]}}};
wire  [7:0] pt_v_sh    = pt_v_exp << pt_boff_w;
wire  [7:0] pt_b_sh    = pt_b_exp << pt_boff_w;
wire  [7:0] pt_v_sh_ok = (|shared_baddr[23:22]) ? 8'd0 : pt_v_sh;
wire [63:0] pt_bg64_w  = rep_px64(pt_cur_src, color_depth); // fg64 stored in b_lo at E_DECODE!

// Shared E_PT_FAST color 15bpp mask + 4:1 byte selector
wire [31:0] c_px32_w = (color_depth == 2'd1) ? (pt_word & 32'h7FFF_7FFF) : pt_word;
wire  [1:0] c_bidx_w = (color_depth == 2'd0) ? pt_bit_idx[1:0] :
                       (color_depth == 2'd3) ? 2'd0 : {pt_bit_idx[0], 1'b0};

// Prebuilt 64-bit candidates for clean 4:1 factored ddr_din mux (eliminates 23:1 ddr_din mux!)
reg [63:0] m_data_w, c_data64_w;
reg  [7:0] m_be_w;
always @(*) begin : gen_pt_data64
    integer di;
    reg [1:0] bsel;
    for (di = 0; di < 8; di = di + 1) begin
        m_data_w[di*8 +: 8]   = pt_b_sh[di] ? b_lo[di*8 +: 8] : pt_bg64_w[di*8 +: 8];
        m_be_w[di]            = pt_v_sh_ok[di] && (pt_b_sh[di] ? !fg_is_noop : !bg_is_noop);
        bsel                  = di[1:0] - pt_boff_w[1:0] + c_bidx_w;
        c_data64_w[di*8 +: 8] = c_px32_w[{bsel, 3'b000} +: 8];
    end
end

// Temporaries for fast span/mono/color calculations
reg [11:0] span_base_x, span_cx0_w, span_cx1_w;
reg [12:0] span_rx0, span_rx1;
reg        span_empty;
reg  [7:0] cur_be;
reg  [7:0] c_be_next;
reg        pt_hit_end;
reg  [1:0] ddr_din_sel;
reg  [7:0] ddr_din_we;

`ifdef VERILATOR
reg s3_accel_trace = 1'b0;
initial s3_accel_trace = $test$plusargs("s3_accel_trace");
`endif

always @(posedge clk) begin
    ddr_din_sel = 2'd0;
    ddr_din_we  = 8'd0;
    if (reset || !enable) begin
        eng_state      <= E_IDLE;
        ddr_own        <= 1'b0;
        ddr_we         <= 1'b0;
        ddr_rd         <= 1'b0;
        ddr_qaddr      <= 19'd0;
        ddr_din        <= 64'd0;
        ddr_be         <= 8'd0;
        ddr_burstcnt   <= 8'd1;
        rc_valid       <= 1'b0;
        rc_tag         <= 19'd0;
        rc_data        <= 64'd0;
        curx           <= 12'd0;
        cury           <= 12'd0;
        destx          <= 14'd0;
        desty          <= 14'd0;
        err_term       <= 14'd0;
        map_cnt        <= 12'd0;
        mip_cnt        <= 12'd0;
        cur_cmd        <= 16'd0;
        advfunc_cntl   <= 16'd0;
        vse_46e8       <= 8'h08;
        forecolor      <= 32'd0;
        backcolor      <= 32'd0;
        writemask      <= 32'hFFFF_FFFF;
        readmask       <= 32'hFFFF_FFFF;
        color_compare  <= 32'd0;
        foremix        <= 16'h0027;
        backmix        <= 16'h0007;
        clip_x1        <= 12'd0;
        clip_y1        <= 12'd0;
        clip_x2        <= 12'h7FF;
        clip_y2        <= 12'h7FF;
        pix_cntl       <= 12'd0;
        control1       <= 12'd0;
        control2       <= 12'd0;
        read_sel       <= 4'd0;
        wait_active    <= 1'b0;
        wait_cmd       <= 16'd0;
        wait_half_valid<= 1'b0;
        ssv_second     <= 1'b0;
        pt_rd_done     <= 1'b0;
        pt_rd_acc      <= 32'd0;
        wb_valid       <= 1'b0;
        wb_ret_decode  <= 1'b0;
        b_lo           <= 64'd0;
        b_ridx         <= 9'd0;
        pat_cached     <= 8'd0;
        fq_cur         <= 19'd0;
        fq_rem         <= 10'd0;
        fq_be0         <= 8'd0;
        fq_be1         <= 8'd0;
        fq_first       <= 1'b0;
        pt_wr_pend     <= 1'b0;
    end else begin
        if (rd_fired && !cpu_wr) begin
            if (pt_rd_done)
                pt_rd_done <= 1'b0;
            else if ({cpu_addr[15:2], 2'b00} == 16'hBEE8)
                read_sel <= read_sel + 4'd1;
        end

        case (eng_state)
            E_IDLE: begin
                ddr_we       <= 1'b0;
                ddr_rd       <= 1'b0;
                ddr_burstcnt <= 8'd1;
                if (fifo_empty && !is_pt_rd)
                    rc_valid <= 1'b0;
                if (wb_idle_flush) begin
                    // Flush color write-combining buffer via E_PT_FAST(pt_wr_pend)
                    wb_ret_decode <= 1'b0;
                    pt_wr_pend    <= 1'b1;
                    eng_state     <= E_PT_FAST;
                end else if (!fifo_empty) begin
                    // fifo_pop reads fifo_mem[fifo_rd_ptr] -> fifo_rd_q valid in E_DECODE next cycle!
                    eng_state <= E_DECODE;
                end else begin
                    ddr_own <= 1'b0;
                    if (is_pt_rd && !pt_rd_done) begin
                        pt_rd_acc    <= 32'd0;
                        pt_rd_idx    <= 3'd0;
                        pt_rd_rowend <= 1'b0;
                        case (cpu_be)
                            4'b1111: begin pt_rd_bytes <= 3'd4; pt_rd_shift <= 2'd0; end
                            4'b0011: begin pt_rd_bytes <= 3'd2; pt_rd_shift <= 2'd0; end
                            4'b1100: begin pt_rd_bytes <= 3'd2; pt_rd_shift <= 2'd2; end
                            4'b0001: begin pt_rd_bytes <= 3'd1; pt_rd_shift <= 2'd0; end
                            4'b0010: begin pt_rd_bytes <= 3'd1; pt_rd_shift <= 2'd1; end
                            4'b0100: begin pt_rd_bytes <= 3'd1; pt_rd_shift <= 2'd2; end
                            4'b1000: begin pt_rd_bytes <= 3'd1; pt_rd_shift <= 2'd3; end
                            default: begin pt_rd_bytes <= 3'd2; pt_rd_shift <= 2'd0; end
                        endcase
                        eng_state <= E_PT_RD;
                    end
                end
            end

            E_DECODE: begin
                if (wb_valid && !(((f_is_mmio && !f_addr[15]) || (f_dw == 16'hE2E8)) && wait_active && pt_color_fast_ok)) begin
                    // Non-color-PIX_TRANS entry while write-combining buffer is dirty: flush wb first!
                    wb_ret_decode <= 1'b1;
                    pt_wr_pend    <= 1'b1;
                    eng_state     <= E_PT_FAST;
                end else begin : decode_entry
                do_launch    = 1'b0;
                launch_cmd   = cur_cmd;
                is_pix_trans = 1'b0;
                pt_wlen      = 3'd2;
                pt_wval      = f_wdata;
                eng_state    <= E_IDLE;

                if ((f_is_mmio && !f_addr[15]) || (f_dw == 16'hE2E8)) begin
                    is_pix_trans = 1'b1;
                    case (f_be)
                        4'b1111: begin pt_wlen = 3'd4; pt_wval = f_wdata; end
                        4'b0011: begin pt_wlen = 3'd2; pt_wval = {16'd0, f_wdata[15:0]}; end
                        4'b1100: begin pt_wlen = 3'd2; pt_wval = {16'd0, f_wdata[31:16]}; end
                        4'b0001: begin pt_wlen = 3'd1; pt_wval = {24'd0, f_wdata[7:0]}; end
                        4'b0010: begin pt_wlen = 3'd1; pt_wval = {24'd0, f_wdata[15:8]}; end
                        4'b0100: begin pt_wlen = 3'd1; pt_wval = {24'd0, f_wdata[23:16]}; end
                        4'b1000: begin pt_wlen = 3'd1; pt_wval = {24'd0, f_wdata[31:24]}; end
                        default: begin pt_wlen = 3'd2; pt_wval = {16'd0, f_wdata[15:0]}; end
                    endcase
                end else begin
                    ddr_own <= 1'b0;
                    case (f_dw)
                        16'h42E8: begin
                            if (f_be[1] && f_wdata[15]) begin
                                wait_active     <= 1'b0;
                                wait_half_valid <= 1'b0;
                                rc_valid        <= 1'b0;
                            end
                        end
                        16'h46E8: begin
                            if (f_be[0]) vse_46e8 <= f_wdata[7:0];
                        end
                        16'h4AE8: begin
                            if (f_be[0]) advfunc_cntl[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) advfunc_cntl[15:8] <= f_wdata[15:8];
                        end

                        // Packed MMIO (0x8100..0x814C)
                        16'h8100: begin
                            if (f_be[1:0] != 2'b00) cury <= f_wdata[11:0];
                            if (f_be[3:2] != 2'b00) curx <= f_wdata[27:16];
                        end
                        16'h8108: begin
                            if (f_be[1:0] != 2'b00) desty <= f_wdata[13:0];
                            if (f_be[3:2] != 2'b00) destx <= f_wdata[29:16];
                        end
                        16'h8110: begin
                            if (f_be[1:0] != 2'b00) err_term <= f_wdata[13:0];
                        end
                        16'h8118: begin
                            if (f_be[0]) launch_cmd[7:0]  = f_wdata[7:0];
                            if (f_be[1]) begin launch_cmd[15:8] = f_wdata[15:8]; do_launch = 1'b1; end
                            cur_cmd <= launch_cmd;
                        end
                        16'h8134: begin
                            if (f_be[1:0] != 2'b00) backmix <= f_wdata[15:0];
                            if (f_be[3:2] != 2'b00) foremix <= f_wdata[31:16];
                        end
                        16'h8138: begin
                            if (f_be[1:0] != 2'b00) clip_y1 <= f_wdata[11:0];
                            if (f_be[3:2] != 2'b00) clip_x1 <= f_wdata[27:16];
                        end
                        16'h813C: begin
                            if (f_be[1:0] != 2'b00) clip_y2 <= f_wdata[11:0];
                            if (f_be[3:2] != 2'b00) clip_x2 <= f_wdata[27:16];
                        end
                        16'h8140: begin
                            if (f_be[1:0] != 2'b00) pix_cntl <= f_wdata[11:0];
                            if (f_be[3:2] != 2'b00) control2 <= f_wdata[27:16];
                        end
                        16'h8144: begin
                            if (f_be[1:0] != 2'b00) control1 <= f_wdata[11:0];
                            if (f_be[3:2] != 2'b00) read_sel <= f_wdata[19:16];
                        end
                        16'h8148: begin
                            if (f_be[1:0] != 2'b00) mip_cnt <= f_wdata[11:0];
                            if (f_be[3:2] != 2'b00) map_cnt <= f_wdata[27:16];
                        end

                        // Classic 8514/A ports
                        16'h82E8: begin
                            if (f_be[0]) cury[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) cury[11:8] <= f_wdata[11:8];
                        end
                        16'h86E8: begin
                            if (f_be[0]) curx[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) curx[11:8] <= f_wdata[11:8];
                        end
                        16'h8AE8: begin
                            if (f_be[0]) desty[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) desty[13:8] <= f_wdata[13:8];
                        end
                        16'h8EE8: begin
                            if (f_be[0]) destx[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) destx[13:8] <= f_wdata[13:8];
                        end
                        16'h92E8: begin
                            if (f_be[0]) err_term[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) err_term[13:8] <= f_wdata[13:8];
                        end
                        16'h96E8: begin
                            if (f_be[0]) map_cnt[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) map_cnt[11:8] <= f_wdata[11:8];
                        end
                        16'h9AE8: begin
                            if (f_be[0]) launch_cmd[7:0] = f_wdata[7:0];
                            if (f_be[1]) begin
                                launch_cmd[15:8] = f_wdata[15:8];
                                do_launch = 1'b1;
                            end
                            cur_cmd <= launch_cmd;
                        end
                        16'h811C,
                        16'h9EE8: begin : ssv_launch
                            reg [7:0] ssv_b0;
                            ssv_b0 = (f_be[1:0] == 2'b01) ? f_wdata[7:0] :
                                     (f_be[1:0] == 2'b10) ? f_wdata[15:8] :
                                     (cur_cmd[12] ? f_wdata[7:0] : f_wdata[15:8]);
                            ssv_hi_byte <= cur_cmd[12] ? f_wdata[15:8] : f_wdata[7:0];
                            if (ssv_b0[3:0] != 4'd0) begin
                                ssv_second <= (f_be[1:0] == 2'b11);
                                line_oct   <= ssv_b0[7:5];
                                line_draw  <= ssv_b0[4] && cur_cmd[0];
                                x_rem      <= {8'd0, ssv_b0[3:0] - 4'd1};
                                dx_pos     <= curx;
                                dy_pos     <= cury;
                                op_kind    <= OP_LINE_V;
                                eng_state  <= E_STEP;
                            end else if (f_be[1:0] == 2'b11) begin
                                ssv_second <= 1'b0;
                                eng_state  <= E_SSV_NEXT;
                            end
                        end
                        16'h8120,
                        16'hA2E8: begin
                            if (dw_be[0]) backcolor[7:0]   <= dw_val[7:0];
                            if (dw_be[1]) backcolor[15:8]  <= dw_val[15:8];
                            if (dw_be[2]) backcolor[23:16] <= dw_val[23:16];
                            if (dw_be[3]) backcolor[31:24] <= dw_val[31:24];
                            if (dw_tog_hi) control1[4] <= ~control1[4];
                        end
                        16'h8124,
                        16'hA6E8: begin
                            if (dw_be[0]) forecolor[7:0]   <= dw_val[7:0];
                            if (dw_be[1]) forecolor[15:8]  <= dw_val[15:8];
                            if (dw_be[2]) forecolor[23:16] <= dw_val[23:16];
                            if (dw_be[3]) forecolor[31:24] <= dw_val[31:24];
                            if (dw_tog_hi) control1[4] <= ~control1[4];
                        end
                        16'h8128,
                        16'hAAE8: begin
                            if (dw_be[0]) writemask[7:0]   <= dw_val[7:0];
                            if (dw_be[1]) writemask[15:8]  <= dw_val[15:8];
                            if (dw_be[2]) writemask[23:16] <= dw_val[23:16];
                            if (dw_be[3]) writemask[31:24] <= dw_val[31:24];
                            if (dw_tog_hi) control1[4] <= ~control1[4];
                        end
                        16'h812C,
                        16'hAEE8: begin
                            if (dw_be[0]) readmask[7:0]   <= dw_val[7:0];
                            if (dw_be[1]) readmask[15:8]  <= dw_val[15:8];
                            if (dw_be[2]) readmask[23:16] <= dw_val[23:16];
                            if (dw_be[3]) readmask[31:24] <= dw_val[31:24];
                            if (dw_tog_hi) control1[4] <= ~control1[4];
                        end
                        16'h8130,
                        16'hB2E8: begin
                            if (dw_be[0]) color_compare[7:0]   <= dw_val[7:0];
                            if (dw_be[1]) color_compare[15:8]  <= dw_val[15:8];
                            if (dw_be[2]) color_compare[23:16] <= dw_val[23:16];
                            if (dw_be[3]) color_compare[31:24] <= dw_val[31:24];
                            if (dw_tog_hi) control1[4] <= ~control1[4];
                        end
                        16'hB6E8: begin
                            if (f_be[0]) backmix[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) backmix[15:8] <= f_wdata[15:8];
                        end
                        16'hBAE8: begin
                            if (f_be[0]) foremix[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) foremix[15:8] <= f_wdata[15:8];
                        end
                        16'hBEE8: begin
                            mf_val = f_wdata[15:0];
                            case (mf_val[15:12])
                                4'h0: mip_cnt  <= mf_val[11:0];
                                4'h1: clip_y1  <= mf_val[11:0];
                                4'h2: clip_x1  <= mf_val[11:0];
                                4'h3: clip_y2  <= mf_val[11:0];
                                4'h4: clip_x2  <= mf_val[11:0];
                                4'hA: pix_cntl <= mf_val[11:0];
                                4'hD: control2 <= mf_val[11:0];
                                4'hE: control1 <= mf_val[11:0];
                                4'hF: read_sel <= mf_val[3:0];
                                default: ;
                            endcase
                        end
                        default: ;
                    endcase
                end

                if (is_pix_trans && wait_active) begin
                    pt_word      <= pt_wval;
                    pt_len       <= pt_wlen;
                    pt_bit_idx   <= 6'd0;
                    pt_newline   <= 1'b0;
                    op_kind      <= OP_PT;
                    pt_wr_pend   <= 1'b0;
                    if (mix_sel == 2'd2) begin
                        pt_is_mono <= 1'b1;
                        // Always canonicalize mono bit stream LSB-first (eliminates bidx_swap mux in E_PT_UNPACK too!)
                        if (!wait_cmd[12] && wait_cmd[10:9] == 2'd2 && pt_wlen == 3'd4)
                            pt_word <= {rev8(pt_wval[7:0]), rev8(pt_wval[15:8]), rev8(pt_wval[23:16]), rev8(pt_wval[31:24])};
                        else if (!wait_cmd[12] && wait_cmd[10:9] != 2'd0 && pt_wlen >= 3'd2)
                            pt_word <= {rev8(pt_wval[23:16]), rev8(pt_wval[31:24]), rev8(pt_wval[7:0]), rev8(pt_wval[15:8])};
                        else
                            pt_word <= {rev8(pt_wval[31:24]), rev8(pt_wval[23:16]), rev8(pt_wval[15:8]), rev8(pt_wval[7:0])};
                        case (wait_cmd[10:9])
                            2'd0:    pt_bit_total <= (pt_wlen == 3'd4) ? 6'd32 : (pt_wlen == 3'd2) ? 6'd16 : 6'd8;
                            2'd1,
                            2'd2:    pt_bit_total <= (pt_wlen == 3'd4) ? 6'd32 : 6'd16;
                            default: pt_bit_total <= 6'd32;
                        endcase
                        if (pt_mono_fast_ok) begin
                            // Store replicated fg64 in b_lo (reuses rep_out64!) and bg32 in pt_cur_src
                            b_lo       <= rep_out64;
                            pt_cur_src <= apply_mix_nodst(backmix[3:0], ((backmix[6:5] == 2'd0) ? backcolor : forecolor) & dmask) & dmask;
                            rc_valid   <= 1'b0;
                            eng_state  <= E_PT_FAST;
                        end else begin
                            eng_state <= E_PT_UNPACK;
                        end
                    end else begin
                        pt_is_mono <= 1'b0;
                        case (color_depth)
                            2'd0: begin
                                pt_bit_total <= {3'd0, pt_wlen};
                                eng_state    <= pt_color_fast_ok ? E_PT_FAST : E_PT_UNPACK;
                            end
                            2'd1, 2'd2: begin
                                pt_bit_total <= (wait_cmd[10:9] != 2'd0 && pt_wlen == 3'd4) ? 6'd2 : 6'd1;
                                eng_state    <= pt_color_fast_ok ? E_PT_FAST : E_PT_UNPACK;
                            end
                            default: begin
                                if (pt_wlen == 3'd4) begin
                                    pt_bit_total <= 6'd1;
                                    eng_state    <= pt_color_fast_ok ? E_PT_FAST : E_PT_UNPACK;
                                end else if (!wait_half_valid) begin
                                    wait_half_data  <= pt_wval[15:0];
                                    wait_half_valid <= 1'b1;
                                    eng_state       <= E_IDLE;
                                end else begin
                                    pt_word         <= {pt_wval[15:0], wait_half_data};
                                    wait_half_valid <= 1'b0;
                                    pt_bit_total    <= 6'd1;
                                    eng_state       <= pt_color_fast_ok ? E_PT_FAST : E_PT_UNPACK;
                                end
                            end
                        endcase
                    end
                end

                if (do_launch) begin
`ifdef VERILATOR
                    if (s3_accel_trace)
                        $display("S3_CMD %04x op=%0d cur=(%0d,%0d) dst=(%0d,%0d) sz=(%0d,%0d) fg=%02x bg=%02x fmix=%02x bmix=%02x pctl=%03x wsel=%0d bpp=%0d",
                                 launch_cmd, launch_cmd[15:13], curx, cury, destx[11:0], desty[11:0],
                                 map_cnt, mip_cnt, forecolor[7:0], backcolor[7:0], foremix[7:0], backmix[7:0],
                                 pix_cntl, screen_width_sel, color_depth);
`endif
                    ssv_second <= 1'b0;
                    if (color_depth == 2'd3 && !control1[9])
                        control1[4] <= 1'b0;
                    // Shared clipped X-span computation for OP_RECT / OP_BLIT / OP_PAT (saves 2x 13b clippers!)
                    span_base_x = (launch_cmd[15:13] == 3'd2) ? curx : destx[11:0];
                    span_rx0    = launch_cmd[5] ? {1'b0, span_base_x} : ({1'b0, span_base_x} - {1'b0, map_cnt});
                    span_rx1    = launch_cmd[5] ? ({1'b0, span_base_x} + {1'b0, map_cnt}) : {1'b0, span_base_x};
                    span_cx0_w  = (span_rx0 < {1'b0, clip_x1}) ? clip_x1 : span_rx0[11:0];
                    span_cx1_w  = (span_rx1 > {1'b0, clip_x2}) ? clip_x2 : span_rx1[11:0];
                    span_empty  = span_rx1[12] || (span_rx1 < {1'b0, clip_x1}) || (span_rx0 > {1'b0, clip_x2});
                    case (launch_cmd[15:13])
                        3'd1: begin // Draw Line
                            if (!launch_cmd[8]) begin
                                dx_pos      <= curx;
                                dy_pos      <= cury;
                                line_draw   <= launch_cmd[0] && launch_cmd[4];
                                dir_x       <= launch_cmd[5];
                                dir_y       <= launch_cmd[7];
                                line_steep  <= launch_cmd[6];
                                line_oct    <= launch_cmd[7:5];
                                bres_e      <= err_term;
                                bres_axstp  <= desty;
                                bres_diastp <= destx;
                                if (!(launch_cmd[2] && map_cnt == 12'd0)) begin
                                    x_rem     <= map_cnt - {11'd0, launch_cmd[2]};
                                    op_kind   <= launch_cmd[3] ? OP_LINE_V : OP_LINE_B;
                                    eng_state <= E_STEP;
                                end
                            end
                        end

                        3'd2: begin // Rectangle Fill
                            if (!launch_cmd[8]) begin
                                wait_active     <= 1'b0;
                                wait_half_valid <= 1'b0;
                                dx_pos      <= curx;
                                dx_start    <= curx;
                                dy_pos      <= cury;
                                dir_x       <= launch_cmd[5];
                                dir_y       <= launch_cmd[7];
                                line_draw   <= launch_cmd[0] && launch_cmd[4];
                                x_rem       <= map_cnt;
                                y_rem       <= mip_cnt;
                                op_kind     <= OP_RECT;
                                if (launch_cmd[0] && launch_cmd[4] &&
                                    (launch_cmd[5] || (curx >= map_cnt)) &&
                                    (mix_sel == 2'd0) && rop_nodst_fg && fg_src_const &&
                                    full_wmask && !control1[8]) begin
                                    ddr_din_sel = 2'd0; ddr_din_we = 8'hFF; // loaded ONCE; static for entire OP_RECT!
                                    span_cx0  <= span_cx0_w;
                                    span_cx1  <= span_cx1_w;
                                    rc_valid  <= 1'b0;
                                    if (span_empty) begin
                                        curx      <= curx;
                                        cury      <= launch_cmd[7] ? (cury + mip_cnt + 12'd1) : (cury - mip_cnt - 12'd1);
                                        eng_state <= E_IDLE;
                                    end else begin
                                        eng_state <= E_FAST_ROW;
                                    end
                                end else begin
                                    eng_state <= E_STEP;
                                end
                            end else begin
                                wait_active     <= 1'b1;
                                wait_cmd        <= launch_cmd;
                                wait_x1         <= curx;
                                wait_x          <= curx;
                                wait_y          <= cury;
                                wait_xrem       <= map_cnt;
                                wait_yrem       <= mip_cnt;
                                wait_half_valid <= 1'b0;
                                dir_x           <= launch_cmd[5];
                                dir_y           <= launch_cmd[7];
                                line_draw       <= launch_cmd[0] && launch_cmd[4];
                                eng_state       <= E_IDLE;
                            end
                        end

                        3'd3: begin // CMD_POLY
                            if (cury <= desty[11:0]) begin
                                wait_active <= 1'b0;
                                sx          <= curx;
                                dx_start    <= curx;
                                sx_start    <= destx[11:0];
                                sy          <= desty[11:0];
                                y_rem       <= desty[11:0] - cury;
                                bres_axstp  <= {2'b00, (destx[11:0] >= curx) ? (destx[11:0] - curx) : (curx - destx[11:0])};
                                dir_x       <= (destx[11:0] >= curx);
                                bres_e      <= 14'sd0;
                                dy_pos      <= cury;
                                dir_y       <= 1'b1;
                                line_draw   <= launch_cmd[0] && launch_cmd[4];
                                op_kind     <= OP_POLY;
                                eng_state   <= E_POLY_EDGE;
                            end
                        end

                        3'd6: begin // Screen-to-Screen BitBLT
                            wait_active <= 1'b0;
                            sx          <= curx;
                            sx_start    <= curx;
                            sy          <= cury;
                            dx_pos      <= destx[11:0];
                            dx_start    <= destx[11:0];
                            dy_pos      <= desty[11:0];
                            dir_x       <= launch_cmd[5];
                            dir_y       <= launch_cmd[7];
                            line_draw   <= launch_cmd[0] && launch_cmd[4];
                            x_rem       <= map_cnt;
                            y_rem       <= mip_cnt;
                            op_kind     <= OP_BLIT;
                            if (launch_cmd[0] && launch_cmd[4] &&
                                (launch_cmd[5] || (destx[11:0] >= map_cnt && curx >= map_cnt)) &&
                                (mix_sel == 2'd0) && (foremix[3:0] == 4'h7) && (foremix[6:5] == 2'd3) &&
                                full_wmask && !control1[8] && !curx[11] && !destx[11]) begin
                                if (span_empty) begin
                                    eng_state <= E_IDLE;
                                end else begin
                                    span_cx0  <= span_cx0_w;
                                    span_cx1  <= span_cx1_w;
                                    span_sx0  <= (launch_cmd[5] ? curx : (curx - map_cnt)) + (span_cx0_w - span_rx0[11:0]);
                                    rc_valid  <= 1'b0;
                                    eng_state <= E_BLIT_ROW0;
                                end
                            end else begin
                                eng_state <= E_STEP;
                            end
                        end

                        3'd7: begin // 8x8 Pattern Fill
                            wait_active <= 1'b0;
                            sx_start    <= curx;
                            sy          <= cury;
                            dx_pos      <= destx[11:0];
                            dx_start    <= destx[11:0];
                            dy_pos      <= desty[11:0];
                            dir_x       <= launch_cmd[5];
                            dir_y       <= launch_cmd[7];
                            line_draw   <= launch_cmd[0] && launch_cmd[4];
                            x_rem       <= map_cnt;
                            y_rem       <= mip_cnt;
                            op_kind     <= OP_PAT;
                            pat_cached  <= 8'd0;
                            if (launch_cmd[0] && launch_cmd[4] &&
                                (curx[2:0] == 3'd0) &&
                                (launch_cmd[5] || (destx[11:0] >= map_cnt)) &&
                                (mix_sel == 2'd0) && (foremix[3:0] == 4'h7) && (foremix[6:5] == 2'd3) &&
                                full_wmask && !control1[8] && !destx[11]) begin
                                if (span_empty) begin
                                    eng_state <= E_IDLE;
                                end else begin
                                    span_cx0  <= span_cx0_w;
                                    span_cx1  <= span_cx1_w;
                                    rc_valid  <= 1'b0;
                                    eng_state <= E_FAST_ROW;
                                end
                            end else begin
                                eng_state <= E_STEP;
                            end
                        end

                        default: ;
                    endcase
                end
                end // decode_entry
            end

            // ================================================================
            // FAST PATH 1: Streaming 64-bit QWORD OP_RECT & Cached OP_PAT
            // ================================================================
            E_FAST_ROW: begin
                if (dy_pos[11] || (dy_pos < clip_y1) || (dy_pos > clip_y2) || (|shared_baddr[23:22])) begin
                    // Row clipped vertically or past 4 MB: skip in 1 cycle
                    if (y_rem != 12'd0) begin
                        y_rem  <= y_rem - 12'd1;
                        dy_pos <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                    end else begin
                        if (op_kind == OP_RECT) begin
                            curx <= dx_start;
                            cury <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                        end
                        ddr_own   <= 1'b0;
                        eng_state <= E_IDLE;
                    end
                end else if (op_kind == OP_PAT && !pat_cached[dy_pos[2:0]]) begin
                    // Cache this pattern row (1/2/4 QWORDs) via shared E_BLIT_RD/_W!
                    b_ridx    <= pat_buf_slot(dy_pos[2:0], 2'd0, color_depth);
                    b_rd_rem  <= (color_depth == 2'd0) ? 10'd1 : (color_depth == 2'd3) ? 10'd4 : 10'd2;
                    ddr_qaddr <= shared_baddr[21:3];
                    eng_state <= E_BLIT_RD;
                end else begin
                    fq_cur    <= dst_span_qw0;
                    fq_rem    <= dst_span_rem;
                    fq_be0    <= dst_span_be0;
                    fq_be1    <= dst_span_be1;
                    fq_first  <= 1'b1;
                    eng_state <= E_FAST_FILL;
                end
            end

            // Unified 1-QWORD/clock streaming write engine for OP_RECT, OP_PAT, and OP_BLIT!
            E_FAST_FILL: begin
                if (!ddr_own) begin
                    if (start_ok && !yield_req) begin
                        cur_be       = (fq_first ? fq_be0 : 8'hFF) & ((fq_rem == 10'd1) ? fq_be1 : 8'hFF);
                        ddr_own      <= 1'b1;
                        ddr_we       <= 1'b1;
                        ddr_burstcnt <= 8'd1;
                        ddr_qaddr    <= fq_cur;
                        if (op_kind != OP_RECT) begin ddr_din_sel = 2'd1; ddr_din_we = 8'hFF; end
                        ddr_be       <= cur_be;
                        fq_cur       <= fq_cur + 19'd1;
                        fq_rem       <= fq_rem - 10'd1;
                        fq_first     <= 1'b0;
                        if (op_kind == OP_BLIT) begin
                            b_lo    <= rc_data;
                            rc_data <= bbuf_rq;
                            b_ridx  <= b_ridx + 9'd1;
                        end
                    end
                end else if (!ddr_busy) begin
                    if (fq_rem == 10'd0) begin
                        ddr_we  <= 1'b0;
                        ddr_own <= 1'b0;
                        if (y_rem != 12'd0) begin
                            y_rem  <= y_rem - 12'd1;
                            dy_pos <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                            if (op_kind == OP_BLIT) begin
                                sy        <= dir_y ? (sy + 12'd1) : (sy - 12'd1);
                                eng_state <= E_BLIT_ROW0;
                            end else begin
                                eng_state <= E_FAST_ROW;
                            end
                        end else begin
                            if (op_kind == OP_RECT) begin
                                curx <= dx_start;
                                cury <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                            end
                            eng_state <= E_IDLE;
                        end
                    end else if (yield_req) begin
                        ddr_we  <= 1'b0;
                        ddr_own <= 1'b0;
                    end else begin
                        // Stream next 64-bit QWORD back-to-back in 1 clock!
                        ddr_qaddr <= fq_cur;
                        if (op_kind != OP_RECT) begin ddr_din_sel = 2'd1; ddr_din_we = 8'hFF; end
                        ddr_be    <= (fq_rem == 10'd1) ? fq_be1 : 8'hFF;
                        fq_cur    <= fq_cur + 19'd1;
                        fq_rem    <= fq_rem - 10'd1;
                        if (op_kind == OP_BLIT) begin
                            b_lo    <= rc_data;
                            rc_data <= bbuf_rq;
                            b_ridx  <= b_ridx + 9'd1;
                        end
                    end
                end
            end

            // ================================================================
            // FAST PATH 2: Burst-Read + Barrel-Shifted 64-bit Streaming OP_BLIT
            // (shares E_BLIT_RD/_W with OP_PAT and E_FAST_FILL with OP_RECT/PAT)
            // ================================================================
            E_BLIT_ROW0: begin
                if (dy_pos[11] || (dy_pos < clip_y1) || (dy_pos > clip_y2) || sy[11] || (|shared_baddr[23:22])) begin
                    if (y_rem != 12'd0) begin
                        y_rem  <= y_rem - 12'd1;
                        sy     <= dir_y ? (sy + 12'd1) : (sy - 12'd1);
                        dy_pos <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                    end else begin
                        eng_state <= E_IDLE;
                    end
                end else begin
                    // Reuse shared dst_span_* for source burst range!
                    b_rd_rem  <= dst_span_rem;
                    ddr_qaddr <= dst_span_qw0;
                    b_shift   <= shared_baddr[2:0]; // stash src byte offset
                    b_ridx    <= 9'd0;
                    eng_state <= E_BLIT_ROW1;
                end
            end

            E_BLIT_ROW1: begin
                if (|shared_baddr[23:22]) begin
                    if (y_rem != 12'd0) begin
                        y_rem     <= y_rem - 12'd1;
                        sy        <= dir_y ? (sy + 12'd1) : (sy - 12'd1);
                        dy_pos    <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                        eng_state <= E_BLIT_ROW0;
                    end else begin
                        eng_state <= E_IDLE;
                    end
                end else begin
                    fq_cur       <= dst_span_qw0;
                    fq_rem       <= dst_span_rem;
                    fq_be0       <= dst_span_be0;
                    fq_be1       <= dst_span_be1;
                    fq_first     <= 1'b1;
                    b_src_lt_dst <= (b_shift < shared_baddr[2:0]);
                    b_shift      <= b_shift - shared_baddr[2:0];
                    eng_state    <= E_BLIT_RD;
                end
            end

            E_BLIT_RD: begin
                if (!ddr_own) begin
                    if (start_ok && !yield_req) begin
                        ddr_own      <= 1'b1;
                        ddr_rd       <= 1'b1;
                        ddr_burstcnt <= (b_rd_rem >= 10'd64) ? 8'd64 : b_rd_rem[7:0];
                        b_burst_rem  <= (b_rd_rem >= 10'd64) ? 8'd64 : b_rd_rem[7:0];
                    end
                end else if (!ddr_busy) begin
                    ddr_rd    <= 1'b0;
                    ddr_qaddr <= ddr_qaddr + {11'd0, ddr_burstcnt};
                    b_rd_rem  <= b_rd_rem - {2'd0, ddr_burstcnt};
                    eng_state <= E_BLIT_RD_W;
                end
            end

            E_BLIT_RD_W: begin
                // Direct combinational M10K write via bbuf_we_w commits on this posedge (0 settle needed!)
                if (ddr_dout_ready) begin
                    b_ridx      <= b_ridx + 9'd1;
                    b_burst_rem <= b_burst_rem - 8'd1;
                    if (b_burst_rem == 8'd1) begin
                        ddr_own <= 1'b0;
                        if (op_kind == OP_PAT) begin
                            pat_cached[dy_pos[2:0]] <= 1'b1;
                            eng_state               <= E_FAST_ROW;
                        end else if (b_rd_rem != 10'd0) begin
                            eng_state <= E_BLIT_RD;
                        end else begin
                            b_ridx    <= 9'd0;
                            b_prime   <= 2'd0;
                            eng_state <= E_BLIT_PRIME;
                        end
                    end
                end
            end

            E_BLIT_PRIME: begin
                // Prime b_lo / rc_data (high QWORD) / bbuf_rq from registered M10K blit_buf:
                //   src_off >= dst_off: b_lo=[0], rc_data=[1], bbuf_rq=[2], b_ridx=2
                //   src_off <  dst_off: b_lo=0,   rc_data=[0], bbuf_rq=[1], b_ridx=1
                if (b_src_lt_dst) begin
                    case (b_prime)
                        2'd0: begin b_lo <= 64'd0; b_ridx <= 9'd1; b_prime <= 2'd1; end // bbuf_rq gets [0]
                        2'd1: begin rc_data <= bbuf_rq; b_prime <= 2'd2; end            // bbuf_rq gets [1]
                        default: eng_state <= E_FAST_FILL;
                    endcase
                end else begin
                    case (b_prime)
                        2'd0: begin b_ridx <= 9'd1; b_prime <= 2'd1; end                  // bbuf_rq gets [0]
                        2'd1: begin b_lo <= bbuf_rq; b_ridx <= 9'd2; b_prime <= 2'd2; end // bbuf_rq gets [1]
                        2'd2: begin rc_data <= bbuf_rq; b_prime <= 2'd3; end              // bbuf_rq gets [2]
                        default: eng_state <= E_FAST_FILL;
                    endcase
                end
            end

            // ================================================================
            // UNIFIED FAST PATH 3 & 4: 64-bit Mono Expansion & Color Write-Combine
            // ================================================================
            E_PT_FAST: begin
                if (pt_wr_pend) begin
                    if (!ddr_own) begin
                        if (start_ok && !yield_req) begin
                            ddr_own      <= 1'b1;
                            ddr_we       <= 1'b1;
                            ddr_burstcnt <= 8'd1;
                        end
                    end else if (!ddr_we) begin
                        if (yield_req) begin
                            ddr_own <= 1'b0;
                        end else begin
                            ddr_we       <= 1'b1;
                            ddr_burstcnt <= 8'd1;
                        end
                    end else if (!ddr_busy) begin
                        ddr_we     <= 1'b0;
                        pt_wr_pend <= 1'b0;
                        wb_valid   <= 1'b0;
                        ddr_be     <= 8'd0;
                        rc_valid   <= 1'b0;
                        if (wb_ret_decode) begin
                            ddr_own       <= 1'b0;
                            wb_ret_decode <= 1'b0;
                            eng_state     <= E_DECODE;
                        end else begin
                            if (yield_req || !wait_active || pt_bit_idx >= pt_bit_total)
                                ddr_own <= 1'b0;
                            if (!wait_active || pt_bit_idx >= pt_bit_total)
                                eng_state <= E_IDLE;
                        end
                    end
                end else if (!wait_active || pt_bit_idx >= pt_bit_total) begin
                    ddr_own   <= 1'b0;
                    eng_state <= E_IDLE;
                end else if (pt_newline) begin
                    if (pt_is_mono) begin
                        if (wait_cmd[10:9] == 2'd0) begin
                            if (pt_bit_idx <= 6'd8 && pt_bit_total > 6'd8) begin
                                pt_bit_idx <= 6'd8;
                                pt_newline <= 1'b0;
                            end else if (pt_bit_idx <= 6'd16 && pt_bit_total > 6'd16) begin
                                pt_bit_idx <= 6'd16;
                                pt_newline <= 1'b0;
                            end else if (pt_bit_idx <= 6'd24 && pt_bit_total > 6'd24) begin
                                pt_bit_idx <= 6'd24;
                                pt_newline <= 1'b0;
                            end else begin
                                pt_bit_idx <= pt_bit_total;
                                ddr_own    <= 1'b0;
                                eng_state  <= E_IDLE;
                            end
                        end else if (wait_cmd[10:9] == 2'd1 && pt_bit_idx <= 6'd16 && pt_bit_total > 6'd16) begin
                            pt_bit_idx <= 6'd16;
                            pt_newline <= 1'b0;
                        end else begin
                            pt_bit_idx <= pt_bit_total;
                            ddr_own    <= 1'b0;
                            eng_state  <= E_IDLE;
                        end
                    end else begin
                        if (wait_cmd[10:9] == 2'd0 && color_depth == 2'd0 && pt_bit_idx < pt_bit_total) begin
                            pt_newline <= 1'b0;
                        end else if (wait_cmd[10:9] == 2'd1 && color_depth == 2'd0 && pt_bit_idx <= 6'd2 && pt_bit_total > 6'd2) begin
                            pt_bit_idx <= 6'd2;
                            pt_newline <= 1'b0;
                        end else if (wait_cmd[10:9] == 2'd1 && (color_depth == 2'd1 || color_depth == 2'd2) && pt_bit_idx <= 6'd1 && pt_bit_total > 6'd1) begin
                            pt_bit_idx <= 6'd1;
                            pt_newline <= 1'b0;
                        end else begin
                            pt_bit_idx <= pt_bit_total;
                            ddr_own    <= 1'b0;
                            eng_state  <= E_IDLE;
                        end
                    end
                end else if (!pt_is_mono && wb_valid && (ddr_qaddr != shared_baddr[21:3])) begin
                    // Color write-combine QWORD crossing: flush staged QWORD first
                    pt_wr_pend <= 1'b1;
                    if (ddr_own && !yield_req) begin
                        ddr_we       <= 1'b1;
                        ddr_burstcnt <= 8'd1;
                    end else begin
                        ddr_own <= 1'b0;
                    end
                end else begin
                    pt_hit_end = ({8'd0, pt_chunk_w} > wait_xrem);
                    // Advance coordinates & bit index (shared for Mono & Color!)
                    pt_bit_idx <= pt_bit_idx + {2'd0, pt_chunk_w};
                    if (pt_hit_end) begin
                        pt_newline <= 1'b1;
                        wait_x     <= wait_x1;
                        wait_xrem  <= map_cnt;
                        wait_y     <= dir_y ? (wait_y + 12'd1) : (wait_y - 12'd1);
                        if (wait_yrem != 12'd0) begin
                            wait_yrem <= wait_yrem - 12'd1;
                        end else begin
                            wait_active <= 1'b0;
                            curx        <= wait_x1;
                            cury        <= dir_y ? (wait_y + 12'd1) : (wait_y - 12'd1);
                        end
                    end else begin
                        wait_x    <= wait_x + {8'd0, pt_chunk_w};
                        wait_xrem <= wait_xrem - {8'd0, pt_chunk_w};
                    end

                    if (pt_is_mono) begin
                        // Load ddr_qaddr/ddr_din/ddr_be unconditionally (breaks |m_be_w -> ena critical path!)
                        ddr_qaddr    <= shared_baddr[21:3];
                        ddr_din_sel  = 2'd2;
                        ddr_din_we   = 8'hFF;
                        ddr_be       <= m_be_w;
                        ddr_burstcnt <= 8'd1;
                        if (|m_be_w) begin
                            pt_wr_pend <= 1'b1;
                            if (ddr_own && !yield_req) ddr_we  <= 1'b1;
                            else                       ddr_own <= 1'b0;
                        end else if ((pt_bit_idx + {2'd0, pt_chunk_w} >= pt_bit_total) || (pt_hit_end && (wait_yrem == 12'd0))) begin
                            ddr_own   <= 1'b0;
                            eng_state <= E_IDLE;
                        end
                    end else begin
                        c_be_next   = (wb_valid ? ddr_be : 8'd0) | pt_v_sh_ok;
                        ddr_din_sel = 2'd3;
                        ddr_din_we  = pt_v_sh;
                        ddr_qaddr   <= shared_baddr[21:3];
                        ddr_be      <= c_be_next;
                        wb_valid    <= |c_be_next;
                        if ((|c_be_next) && ((pt_chunk_w == pt_qpix_w) || pt_hit_end)) begin
                            pt_wr_pend <= 1'b1;
                            if (ddr_own && !yield_req) begin
                                ddr_we       <= 1'b1;
                                ddr_burstcnt <= 8'd1;
                            end else begin
                                ddr_own <= 1'b0;
                            end
                        end else if ((pt_bit_idx + {2'd0, pt_chunk_w} >= pt_bit_total) || (pt_hit_end && (wait_yrem == 12'd0))) begin
                            ddr_own   <= 1'b0;
                            eng_state <= E_IDLE;
                        end
                    end
                end
            end

            // ================================================================
            // GENERAL PIXEL-BY-PIXEL ENGINE (ROPs, Partial Mask, ColorCmp, Lines, Poly)
            // ================================================================
            E_PT_UNPACK: begin
                if (!wait_active || pt_bit_idx >= pt_bit_total) begin
                    eng_state <= E_IDLE;
                end else if (pt_newline) begin
                    if (pt_is_mono) begin
                        if (wait_cmd[10:9] == 2'd0) begin
                            if (pt_bit_idx <= 6'd8 && pt_bit_total > 6'd8) begin
                                pt_bit_idx <= 6'd8;
                                pt_newline <= 1'b0;
                            end else if (pt_bit_idx <= 6'd16 && pt_bit_total > 6'd16) begin
                                pt_bit_idx <= 6'd16;
                                pt_newline <= 1'b0;
                            end else if (pt_bit_idx <= 6'd24 && pt_bit_total > 6'd24) begin
                                pt_bit_idx <= 6'd24;
                                pt_newline <= 1'b0;
                            end else begin
                                eng_state <= E_IDLE;
                            end
                        end else if (wait_cmd[10:9] == 2'd1 && pt_bit_idx <= 6'd16 && pt_bit_total > 6'd16) begin
                            pt_bit_idx <= 6'd16;
                            pt_newline <= 1'b0;
                        end else begin
                            eng_state <= E_IDLE;
                        end
                    end else begin
                        if (wait_cmd[10:9] == 2'd0 && color_depth == 2'd0 && pt_bit_idx < pt_bit_total) begin
                            pt_newline <= 1'b0;
                        end else if (wait_cmd[10:9] == 2'd1 && color_depth == 2'd0 && pt_bit_idx <= 6'd2 && pt_bit_total > 6'd2) begin
                            pt_bit_idx <= 6'd2;
                            pt_newline <= 1'b0;
                        end else if (wait_cmd[10:9] == 2'd1 && (color_depth == 2'd1 || color_depth == 2'd2) && pt_bit_idx <= 6'd1 && pt_bit_total > 6'd1) begin
                            pt_bit_idx <= 6'd1;
                            pt_newline <= 1'b0;
                        end else begin
                            eng_state <= E_IDLE;
                        end
                    end
                end else begin
                    dx_pos <= wait_x;
                    dy_pos <= wait_y;
                    if (pt_is_mono) begin
                        pt_cur_bit <= mono_win8[0];
                        pt_cur_src <= 32'd0;
                    end else begin
                        pt_cur_bit <= 1'b1;
                        case (color_depth)
                            2'd0:    pt_cur_src <= {24'd0, pt_word[pt_bit_idx[1:0]*8 +: 8]};
                            2'd1,
                            2'd2:    pt_cur_src <= {16'd0, pt_word[pt_bit_idx[0]*16 +: 16]};
                            default: pt_cur_src <= pt_word;
                        endcase
                    end
                    pt_bit_idx <= pt_bit_idx + 6'd1;
                    eng_state  <= E_STEP;
                end
            end

            E_STEP: begin
                tmp_baddr = shared_baddr;
                boff      = tmp_baddr[2:0];

                if (!line_draw || !px_in_clip || (|tmp_baddr[23:22])) begin
                    eng_state <= E_NEXT;
                end else begin
                    cur_dst_baddr <= tmp_baddr;
                    if (op_kind == OP_BLIT || op_kind == OP_PAT) begin
                        eng_state <= E_RD_SRC;
                    end else begin
                        cur_mix    <= ev_mix;
                        cur_srcval <= ev_src;
                        if (ev_noop || ev_cmp_fail) begin
                            eng_state <= E_NEXT;
                        end else if (ev_need_dst) begin
                            eng_state <= E_RD_DST;
                        end else begin
                            ddr_qaddr    <= tmp_baddr[21:3];
                            ddr_din_sel  = 2'd0; ddr_din_we = 8'hFF;
                            ddr_be       <= ((color_depth == 2'd0) ? 8'h01 : (color_depth == 2'd3) ? 8'h0F : 8'h03) << boff;
                            ddr_burstcnt <= 8'd1;
                            eng_state    <= E_WR_DST;
                        end
                    end
                end
            end

            E_RD_SRC: begin
                if (rc_valid && rc_tag == shared_baddr[21:3]) begin
                    cur_mix    <= ev_mix;
                    cur_srcval <= ev_src;
                    if (ev_noop || ev_cmp_fail) begin
                        eng_state <= E_NEXT;
                    end else if (ev_need_dst) begin
                        eng_state <= E_RD_DST;
                    end else begin
                        ddr_qaddr    <= cur_dst_baddr[21:3];
                        ddr_din_sel  = 2'd0; ddr_din_we = 8'hFF;
                        ddr_be       <= ((color_depth == 2'd0) ? 8'h01 : (color_depth == 2'd3) ? 8'h0F : 8'h03) << cur_dst_baddr[2:0];
                        ddr_burstcnt <= 8'd1;
                        eng_state    <= E_WR_DST;
                    end
                end else if (!ddr_own) begin
                    if (start_ok) begin
                        ddr_own      <= 1'b1;
                        ddr_rd       <= 1'b1;
                        ddr_burstcnt <= 8'd1;
                        ddr_qaddr    <= shared_baddr[21:3];
                    end
                end else if (!ddr_busy) begin
                    ddr_rd    <= 1'b0;
                    eng_state <= E_RD_SRC_W;
                end
            end

            E_RD_SRC_W: begin
                if (ddr_dout_ready) begin
                    ddr_own   <= 1'b0;
                    rc_valid  <= 1'b1;
                    rc_tag    <= shared_baddr[21:3];
                    rc_data   <= ddr_dout;
                    eng_state <= E_RD_SRC;
                end
            end

            E_RD_DST: begin
                if (rc_valid && rc_tag == cur_dst_baddr[21:3]) begin
                    ddr_qaddr    <= cur_dst_baddr[21:3];
                    ddr_din_sel  = 2'd0; ddr_din_we = 8'hFF;
                    ddr_be       <= ((color_depth == 2'd0) ? 8'h01 : (color_depth == 2'd3) ? 8'h0F : 8'h03) << cur_dst_baddr[2:0];
                    ddr_burstcnt <= 8'd1;
                    eng_state    <= E_WR_DST;
                end else if (!ddr_own) begin
                    if (start_ok) begin
                        ddr_own      <= 1'b1;
                        ddr_rd       <= 1'b1;
                        ddr_burstcnt <= 8'd1;
                        ddr_qaddr    <= cur_dst_baddr[21:3];
                    end
                end else if (!ddr_busy) begin
                    ddr_rd    <= 1'b0;
                    eng_state <= E_RD_DST_W;
                end
            end

            E_RD_DST_W: begin
                if (ddr_dout_ready) begin
                    ddr_own   <= 1'b0;
                    rc_valid  <= 1'b1;
                    rc_tag    <= cur_dst_baddr[21:3];
                    rc_data   <= ddr_dout;
                    eng_state <= E_RD_DST;
                end
            end

            E_WR_DST: begin
                if (!ddr_own) begin
                    if (start_ok) begin
                        ddr_own <= 1'b1;
                        ddr_we  <= 1'b1;
                    end
                end else if (!ddr_busy) begin
                    ddr_own <= 1'b0;
                    ddr_we  <= 1'b0;
                    if (rc_valid && rc_tag == ddr_qaddr) begin
                        for (bi = 0; bi < 8; bi = bi + 1)
                            if (ddr_be[bi]) rc_data[bi*8 +: 8] <= ddr_din[bi*8 +: 8];
                    end
                    eng_state <= E_NEXT;
                end
            end

            E_NEXT: begin
                case (op_kind)
                    OP_RECT: begin
                        if (x_rem != 12'd0) begin
                            x_rem     <= x_rem - 12'd1;
                            dx_pos    <= dir_x ? (dx_pos + 12'd1) : (dx_pos - 12'd1);
                            eng_state <= E_STEP;
                        end else if (y_rem != 12'd0) begin
                            y_rem     <= y_rem - 12'd1;
                            x_rem     <= map_cnt;
                            dx_pos    <= dx_start;
                            dy_pos    <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                            eng_state <= E_STEP;
                        end else begin
                            curx      <= dx_start;
                            cury      <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                            eng_state <= E_IDLE;
                        end
                    end

                    OP_BLIT: begin
                        if (x_rem != 12'd0) begin
                            x_rem     <= x_rem - 12'd1;
                            sx        <= dir_x ? (sx + 12'd1)     : (sx - 12'd1);
                            dx_pos    <= dir_x ? (dx_pos + 12'd1) : (dx_pos - 12'd1);
                            eng_state <= E_STEP;
                        end else if (y_rem != 12'd0) begin
                            y_rem     <= y_rem - 12'd1;
                            x_rem     <= map_cnt;
                            sx        <= sx_start;
                            dx_pos    <= dx_start;
                            sy        <= dir_y ? (sy + 12'd1)     : (sy - 12'd1);
                            dy_pos    <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                            eng_state <= E_STEP;
                        end else begin
                            eng_state <= E_IDLE;
                        end
                    end

                    OP_PAT: begin
                        if (x_rem != 12'd0) begin
                            x_rem     <= x_rem - 12'd1;
                            dx_pos    <= dir_x ? (dx_pos + 12'd1) : (dx_pos - 12'd1);
                            eng_state <= E_STEP;
                        end else if (y_rem != 12'd0) begin
                            y_rem     <= y_rem - 12'd1;
                            x_rem     <= map_cnt;
                            dx_pos    <= dx_start;
                            dy_pos    <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                            eng_state <= E_STEP;
                        end else begin
                            eng_state <= E_IDLE;
                        end
                    end

                    OP_LINE_V: begin
                        if (x_rem != 12'd0) begin
                            x_rem     <= x_rem - 12'd1;
                            dx_pos    <= dx_pos + oct_dx(line_oct);
                            dy_pos    <= dy_pos + oct_dy(line_oct);
                            eng_state <= E_STEP;
                        end else begin
                            curx <= dx_pos + oct_dx(line_oct);
                            cury <= dy_pos + oct_dy(line_oct);
                            if (ssv_second) begin
                                ssv_second <= 1'b0;
                                eng_state  <= E_SSV_NEXT;
                            end else begin
                                eng_state  <= E_IDLE;
                            end
                        end
                    end

                    OP_LINE_B: begin
                        if (bres_e >= 14'sd0) begin
                            bres_e <= bres_e + bres_diastp;
                            nxt_dx = dir_x ? (dx_pos + 12'd1) : (dx_pos - 12'd1);
                            nxt_dy = dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                        end else begin
                            bres_e <= bres_e + bres_axstp;
                            nxt_dx = line_steep ? dx_pos : (dir_x ? (dx_pos + 12'd1) : (dx_pos - 12'd1));
                            nxt_dy = line_steep ? (dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1)) : dy_pos;
                        end
                        dx_pos <= nxt_dx;
                        dy_pos <= nxt_dy;
                        if (x_rem != 12'd0) begin
                            x_rem     <= x_rem - 12'd1;
                            eng_state <= E_STEP;
                        end else begin
                            curx      <= nxt_dx;
                            cury      <= nxt_dy;
                            err_term  <= (bres_e >= 14'sd0) ? (bres_e + bres_diastp) : (bres_e + bres_axstp);
                            eng_state <= E_IDLE;
                        end
                    end

                    OP_PT: begin
                        if (wait_xrem != 12'd0) begin
                            wait_xrem <= wait_xrem - 12'd1;
                            wait_x    <= dir_x ? (wait_x + 12'd1) : (wait_x - 12'd1);
                        end else begin
                            pt_newline <= 1'b1;
                            wait_x     <= wait_x1;
                            wait_xrem  <= map_cnt;
                            wait_y     <= dir_y ? (wait_y + 12'd1) : (wait_y - 12'd1);
                            if (wait_yrem != 12'd0) begin
                                wait_yrem <= wait_yrem - 12'd1;
                            end else begin
                                wait_active <= 1'b0;
                                curx        <= wait_x1;
                                cury        <= dir_y ? (wait_y + 12'd1) : (wait_y - 12'd1);
                            end
                        end
                        eng_state <= E_PT_UNPACK;
                    end

                    OP_POLY: begin
                        if (x_rem != 12'd0) begin
                            x_rem     <= x_rem - 12'd1;
                            dx_pos    <= dx_pos + 12'd1;
                            eng_state <= E_STEP;
                        end else if (dy_pos < sy) begin
                            sx        <= dx_start;
                            dy_pos    <= dy_pos + 12'd1;
                            bres_e    <= bres_e + bres_axstp;
                            eng_state <= E_POLY_EDGE;
                        end else begin
                            curx      <= sx_start;
                            cury      <= sy;
                            eng_state <= E_IDLE;
                        end
                    end

                    default: eng_state <= E_IDLE;
                endcase
            end

            E_POLY_EDGE: begin
                if (y_rem == 12'd0) begin
                    dx_pos    <= (sx <= sx_start) ? sx : sx_start;
                    x_rem     <= (sx <= sx_start) ? (sx_start - sx) : (sx - sx_start);
                    dx_start  <= sx_start;
                    eng_state <= E_STEP;
                end else if ($unsigned(bres_e) >= {2'b00, y_rem}) begin
                    bres_e    <= bres_e - {2'b00, y_rem};
                    dx_start  <= dir_x ? (dx_start + 12'd1) : (dx_start - 12'd1);
                end else begin
                    dx_pos    <= (sx <= dx_start) ? sx : dx_start;
                    x_rem     <= (sx <= dx_start) ? (dx_start - sx) : (sx - dx_start);
                    eng_state <= E_STEP;
                end
            end

            E_PT_RD: begin
                if (color_depth == 2'd3 && pt_rd_bytes == 3'd2 && wait_half_valid) begin
                    pt_rd_acc       <= {16'd0, wait_half_data};
                    wait_half_valid <= 1'b0;
                    pt_rd_done      <= 1'b1;
                    eng_state       <= E_IDLE;
                end else if (!wait_active || pt_rd_rowend || pt_rd_idx >= pt_rd_bytes) begin
                    pt_rd_done <= 1'b1;
                    eng_state  <= E_IDLE;
                end else if (rc_valid && rc_tag == shared_baddr[21:3]) begin : pt_rd_hit
                    reg [31:0] spx;
                    spx = rc_px & dmask & readmask;
                    case (color_depth)
                        2'd0: begin
                            case (pt_rd_idx[1:0])
                                2'd0: pt_rd_acc[7:0]   <= spx[7:0];
                                2'd1: pt_rd_acc[15:8]  <= spx[7:0];
                                2'd2: pt_rd_acc[23:16] <= spx[7:0];
                                2'd3: pt_rd_acc[31:24] <= spx[7:0];
                            endcase
                            pt_rd_idx <= pt_rd_idx + 3'd1;
                        end
                        2'd1, 2'd2: begin
                            if (pt_rd_idx[1]) pt_rd_acc[31:16] <= spx[15:0];
                            else              pt_rd_acc[15:0]  <= spx[15:0];
                            pt_rd_idx <= pt_rd_idx + 3'd2;
                        end
                        default: begin
                            if (pt_rd_bytes == 3'd2) begin
                                pt_rd_acc       <= {16'd0, spx[15:0]};
                                wait_half_data  <= spx[31:16];
                                wait_half_valid <= 1'b1;
                                pt_rd_idx       <= 3'd2;
                            end else begin
                                pt_rd_acc <= spx;
                                pt_rd_idx <= 3'd4;
                            end
                        end
                    endcase
                    if (wait_xrem == 12'd0) begin
                        pt_rd_rowend <= 1'b1;
                        wait_x       <= wait_x1;
                        wait_xrem    <= map_cnt;
                        wait_y       <= dir_y ? (wait_y + 12'd1) : (wait_y - 12'd1);
                        if (wait_yrem == 12'd0) begin
                            wait_active <= 1'b0;
                            curx        <= wait_x1;
                            cury        <= dir_y ? (wait_y + 12'd1) : (wait_y - 12'd1);
                        end else begin
                            wait_yrem <= wait_yrem - 12'd1;
                        end
                    end else begin
                        wait_x    <= dir_x ? (wait_x + 12'd1) : (wait_x - 12'd1);
                        wait_xrem <= wait_xrem - 12'd1;
                    end
                end else if (!ddr_own) begin
                    if (start_ok) begin
                        ddr_own      <= 1'b1;
                        ddr_rd       <= 1'b1;
                        ddr_burstcnt <= 8'd1;
                        ddr_qaddr    <= shared_baddr[21:3];
                    end
                end else if (!ddr_busy) begin
                    ddr_rd    <= 1'b0;
                    eng_state <= E_PT_RD_W;
                end
            end

            E_PT_RD_W: begin
                if (ddr_dout_ready) begin
                    ddr_own   <= 1'b0;
                    rc_valid  <= 1'b1;
                    rc_tag    <= shared_baddr[21:3];
                    rc_data   <= ddr_dout;
                    eng_state <= E_PT_RD;
                end
            end

            E_SSV_NEXT: begin
                if (ssv_hi_byte[3:0] != 4'd0) begin
                    line_oct  <= ssv_hi_byte[7:5];
                    line_draw <= ssv_hi_byte[4] && cur_cmd[0];
                    x_rem     <= {8'd0, ssv_hi_byte[3:0] - 4'd1};
                    dx_pos    <= curx;
                    dy_pos    <= cury;
                    op_kind   <= OP_LINE_V;
                    eng_state <= E_STEP;
                end else begin
                    eng_state <= E_IDLE;
                end
            end

            default: eng_state <= E_IDLE;
        endcase

        // Factored 4:1 byte-enabled ddr_din update (eliminates 23:1 mux across 64 bits!)
        for (bi = 0; bi < 8; bi = bi + 1) begin
            if (ddr_din_we[bi]) begin
                case (ddr_din_sel)
                    2'd0: ddr_din[bi*8 +: 8] <= rep_out64[bi*8 +: 8];
                    2'd1: ddr_din[bi*8 +: 8] <= fast_out64[bi*8 +: 8];
                    2'd2: ddr_din[bi*8 +: 8] <= m_data_w[bi*8 +: 8];
                    2'd3: ddr_din[bi*8 +: 8] <= c_data64_w[bi*8 +: 8];
                endcase
            end
        end
    end
end

endmodule
