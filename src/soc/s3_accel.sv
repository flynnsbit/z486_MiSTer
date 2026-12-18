// S3 Vision864 / Trio64 8514/A 2D Graphics Accelerator Engine
// Implements classic 8514/A I/O ports (0x42E8..0xFEE8) + S3 MMIO (0xA0000..0xAFFFF,
// packed 0x8100..0x814E, PIX_TRANS 0x0000..0x7FFF / 0xE2E8) directly against the
// HPS DDR3 SVGA framebuffer (base 0x3F80_0000).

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
    input  wire [15:0] cpu_addr,
    input  wire  [3:0] cpu_be,
    input  wire [31:0] cpu_wdata,
    output wire        cpu_wait,
    output reg  [31:0] cpu_rdata,
    output reg         cpu_rvalid,

    output wire        busy,

    // DDR3 master interface (shared arbiter slot)
    input  wire        start_ok,
    output wire        ddr_active,
    output reg  [28:0] ddr_addr,
    output reg  [63:0] ddr_din,
    output reg   [7:0] ddr_be,
    output reg         ddr_we,
    output reg         ddr_rd,
    input  wire [63:0] ddr_dout,
    input  wire        ddr_dout_ready,
    input  wire        ddr_busy
);

// ----------------------------------------------------------------------------
// 512-entry x 52-bit Write Command/Data FIFO (M10K BRAM)
// Entry = {addr[15:0], be[3:0], wdata[31:0]}
// ----------------------------------------------------------------------------
localparam FIFO_BITS  = 9;
localparam FIFO_DEPTH = 1 << FIFO_BITS;

(* ramstyle = "M10K, no_rw_check" *) reg [51:0] fifo_mem [0:FIFO_DEPTH-1];
reg [FIFO_BITS-1:0] fifo_wr_ptr;
reg [FIFO_BITS-1:0] fifo_rd_ptr;
reg [FIFO_BITS:0]   fifo_cnt;

wire fifo_empty = (fifo_cnt == 0);
wire fifo_high  = (fifo_cnt >= 10'd496);

reg [51:0] fifo_rd_q;
reg        fifo_rd_valid;
wire       fifo_pop;
wire       fifo_push = enable && cpu_req && cpu_wr && !fifo_high;

always @(posedge clk) begin
    if (fifo_push)
        fifo_mem[fifo_wr_ptr] <= {cpu_addr, cpu_be, cpu_wdata};
    if (fifo_pop)
        fifo_rd_q <= fifo_mem[fifo_rd_ptr];
end

always @(posedge clk) begin
    if (reset || !enable) begin
        fifo_wr_ptr   <= 0;
        fifo_rd_ptr   <= 0;
        fifo_cnt      <= 0;
        fifo_rd_valid <= 1'b0;
    end else begin
        if (fifo_push) fifo_wr_ptr <= fifo_wr_ptr + 1'd1;
        if (fifo_pop)  fifo_rd_ptr <= fifo_rd_ptr + 1'd1;
        case ({fifo_push, fifo_pop})
            2'b10: fifo_cnt <= fifo_cnt + 1'd1;
            2'b01: fifo_cnt <= fifo_cnt - 1'd1;
            default: ;
        endcase
        fifo_rd_valid <= fifo_pop;
    end
end

// ----------------------------------------------------------------------------
// 8514/A & S3 Accelerator Register File
// ----------------------------------------------------------------------------
reg [11:0] curx, cury;
reg [11:0] curx2, cury2;
reg [13:0] destx, desty;
reg [13:0] destx2, desty2;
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
localparam [3:0]
    E_IDLE      = 4'd0,
    E_DECODE    = 4'd1,
    E_STEP      = 4'd2,
    E_RD_SRC    = 4'd3,
    E_RD_SRC_W  = 4'd4,
    E_RD_DST    = 4'd5,
    E_RD_DST_W  = 4'd6,
    E_WR_DST    = 4'd7,
    E_NEXT      = 4'd8,
    E_PT_UNPACK = 4'd9,
    E_SSV_NEXT  = 4'd10;

reg [3:0] eng_state;
wire eng_busy = (eng_state != E_IDLE);
assign busy = !fifo_empty || fifo_rd_valid || eng_busy;

wire is_stat_rd = (cpu_addr[15:1] == 15'h4D74) || (cpu_addr[15:1] == 15'h408C) ||
                  (cpu_addr[15:1] == 15'h2174) || (cpu_addr[15:1] == 15'h40F6);
wire rd_needs_drain = cpu_req && !cpu_wr && !is_stat_rd && (!fifo_empty || fifo_rd_valid || eng_busy);
assign cpu_wait = enable && ((cpu_req && cpu_wr && fifo_high) || rd_needs_drain);

assign fifo_pop = enable && (eng_state == E_IDLE) && !fifo_rd_valid && !fifo_empty;

// ----------------------------------------------------------------------------
// CPU Read Path
// ----------------------------------------------------------------------------
wire  [7:0] gp_fifo_stat = (fifo_cnt >= 10'd480) ? 8'hFF : 8'h00;
wire [15:0] gp_stat_val  = {5'd0, ~busy, busy, 1'b0, gp_fifo_stat};

function automatic [31:0] get_dual_rd(input [31:0] r, input [1:0] depth, input [11:0] c1);
    begin
        case (depth)
            2'd0:    get_dual_rd = {24'd0, r[7:0]};
            2'd1,
            2'd2:    get_dual_rd = {16'd0, r[15:0]};
            default: get_dual_rd = c1[9] ? r : (c1[4] ? {16'd0, r[31:16]} : {16'd0, r[15:0]});
        endcase
    end
endfunction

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
        case ({cpu_addr[15:2], 2'b00})
            16'h42E8: cpu_rdata <= 32'd0;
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
            16'hA2E8: cpu_rdata <= get_dual_rd(backcolor,     color_depth, control1);
            16'hA6E8: cpu_rdata <= get_dual_rd(forecolor,     color_depth, control1);
            16'hAAE8: cpu_rdata <= get_dual_rd(writemask,     color_depth, control1);
            16'hAEE8: cpu_rdata <= get_dual_rd(readmask,      color_depth, control1);
            16'hB2E8: cpu_rdata <= get_dual_rd(color_compare, color_depth, control1);
            16'hB6E8: cpu_rdata <= {16'd0, backmix};
            16'hBAE8: cpu_rdata <= {16'd0, foremix};
            16'hBEE8: cpu_rdata <= {16'd0, mf_rd_val};
            default:  cpu_rdata <= 32'd0;
        endcase
    end
end

// ----------------------------------------------------------------------------
// Screen Pitch & Byte Address Calculator (0 DSPs: shift-add for S3 pitches)
// screen_width_sel = {CR50[7:6], CR50[0]}:
//   000=1024, 001=1152, 010=640, 100=800, 110=1280, 111=1600
// ----------------------------------------------------------------------------
function automatic [23:0] calc_byte_addr(
    input [11:0] x,
    input [11:0] y,
    input  [2:0] wsel,
    input  [1:0] depth
);
    reg [23:0] row_pix;
    reg [23:0] pix;
    begin
        case (wsel)
            3'b010:  row_pix = {3'b0, y, 9'd0} + {5'b0, y, 7'd0};                      // 640
            3'b100:  row_pix = {3'b0, y, 9'd0} + {4'b0, y, 8'd0} + {7'b0, y, 5'd0};    // 800
            3'b000:  row_pix = {2'b0, y, 10'd0};                                       // 1024
            3'b001:  row_pix = {2'b0, y, 10'd0} + {5'b0, y, 7'd0};                     // 1152
            3'b110:  row_pix = {2'b0, y, 10'd0} + {4'b0, y, 8'd0};                     // 1280
            3'b111:  row_pix = {2'b0, y, 10'd0} + {3'b0, y, 9'd0} + {6'b0, y, 6'd0};   // 1600
            default: row_pix = {2'b0, y, 10'd0};
        endcase
        pix = row_pix + {12'd0, x};
        case (depth)
            2'd0:    calc_byte_addr = pix;
            2'd1,
            2'd2:    calc_byte_addr = {pix[22:0], 1'b0};
            default: calc_byte_addr = {pix[21:0], 2'b00};
        endcase
    end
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
    begin
        case (op)
            4'h0: apply_mix = ~dst;
            4'h1: apply_mix = 32'd0;
            4'h2: apply_mix = 32'hFFFF_FFFF;
            4'h3: apply_mix = dst;
            4'h4: apply_mix = ~src;
            4'h5: apply_mix = src ^ dst;
            4'h6: apply_mix = ~(src ^ dst);
            4'h7: apply_mix = src;
            4'h8: apply_mix = ~(src & dst);
            4'h9: apply_mix = (~src) | dst;
            4'hA: apply_mix = src | (~dst);
            4'hB: apply_mix = src | dst;
            4'hC: apply_mix = src & dst;
            4'hD: apply_mix = src & (~dst);
            4'hE: apply_mix = (~src) & dst;
            4'hF: apply_mix = ~(src | dst);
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
// 64-bit Single-QWORD Read Cache (speeds up BitBLTs & Patterns up to 8x)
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
    OP_PT     = 3'd5;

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

reg [23:0] cur_src_baddr;
reg [23:0] cur_dst_baddr;
reg [15:0] cur_mix;
reg [31:0] cur_srcval;
reg        fast_en;

reg ddr_own;
assign ddr_active = ddr_own;

wire [15:0] f_addr  = fifo_rd_q[51:36];
wire  [3:0] f_be    = fifo_rd_q[35:32];
wire [31:0] f_wdata = fifo_rd_q[31:0];
wire [15:0] f_dw    = {f_addr[15:2], 2'b00};

wire px_in_clip = !dx_pos[11] && !dy_pos[11] &&
                  (dx_pos >= clip_x1) && (dx_pos <= clip_x2) &&
                  (dy_pos >= clip_y1) && (dy_pos <= clip_y2);

wire [31:0] dmask = depth_mask(color_depth);
wire full_wmask = ((writemask & dmask) == dmask);
wire [1:0] mix_sel = pix_cntl[7:6];

function automatic [31:0] set_dual_wr(
    input [31:0] old_r,
    input [31:0] val,
    input  [3:0] be,
    input  [1:0] depth,
    input [11:0] c1
);
    begin
        if (be == 4'b1111) begin
            set_dual_wr = val;
        end else begin
            case (depth)
                2'd0:    set_dual_wr = {24'd0, val[7:0]};
                2'd1,
                2'd2:    set_dual_wr = {16'd0, val[15:0]};
                default: begin
                    if (c1[9])      set_dual_wr = val;
                    else if (c1[4]) set_dual_wr = {val[15:0], old_r[15:0]};
                    else            set_dual_wr = {old_r[31:16], val[15:0]};
                end
            endcase
        end
    end
endfunction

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
reg  [7:0] fast_be;
reg [63:0] fast_din;
reg  [3:0] chunk_px;
reg [11:0] nxt_dx, nxt_dy;
integer    bi;

`ifdef VERILATOR
reg s3_accel_trace = 1'b0;
initial s3_accel_trace = $test$plusargs("s3_accel_trace");
`endif

always @(posedge clk) begin
    if (reset || !enable) begin
        eng_state      <= E_IDLE;
        ddr_own        <= 1'b0;
        ddr_we         <= 1'b0;
        ddr_rd         <= 1'b0;
        ddr_addr       <= 29'd0;
        ddr_din        <= 64'd0;
        ddr_be         <= 8'd0;
        rc_valid       <= 1'b0;
        rc_tag         <= 19'd0;
        rc_data        <= 64'd0;
        curx           <= 12'd0;
        cury           <= 12'd0;
        curx2          <= 12'd0;
        cury2          <= 12'd0;
        destx          <= 14'd0;
        desty          <= 14'd0;
        destx2         <= 14'd0;
        desty2         <= 14'd0;
        err_term       <= 14'd0;
        map_cnt        <= 12'd0;
        mip_cnt        <= 12'd0;
        cur_cmd        <= 16'd0;
        advfunc_cntl   <= 16'd0;
        forecolor      <= 32'd0;
        backcolor      <= 32'd0;
        writemask      <= 32'hFFFF_FFFF;
        readmask       <= 32'hFFFF_FFFF;
        color_compare  <= 32'd0;
        foremix        <= 16'h0027;
        backmix        <= 16'h0007;
        clip_x1        <= 12'd0;
        clip_y1        <= 12'd0;
        clip_x2        <= 12'hFFF;
        clip_y2        <= 12'hFFF;
        pix_cntl       <= 12'd0;
        control1       <= 12'd0;
        control2       <= 12'd0;
        read_sel       <= 4'd0;
        wait_active    <= 1'b0;
        wait_cmd       <= 16'd0;
        wait_half_valid<= 1'b0;
        ssv_second     <= 1'b0;
        fast_en        <= 1'b0;
    end else begin
        if (rd_fired && !cpu_wr) begin
            if ({cpu_addr[15:2], 2'b00} == 16'hBEE8)
                read_sel <= read_sel + 4'd1;
            else if (color_depth == 2'd3 && !control1[9] &&
                     ({cpu_addr[15:2], 2'b00} == 16'hA2E8 || {cpu_addr[15:2], 2'b00} == 16'hA6E8 ||
                      {cpu_addr[15:2], 2'b00} == 16'hAAE8 || {cpu_addr[15:2], 2'b00} == 16'hAEE8 ||
                      {cpu_addr[15:2], 2'b00} == 16'hB2E8))
                control1[4] <= ~control1[4];
        end

        case (eng_state)
            E_IDLE: begin
                ddr_own <= 1'b0;
                ddr_we  <= 1'b0;
                ddr_rd  <= 1'b0;
                if (fifo_empty && !fifo_rd_valid)
                    rc_valid <= 1'b0;
                if (fifo_rd_valid)
                    eng_state <= E_DECODE;
            end

            E_DECODE: begin
                do_launch    = 1'b0;
                launch_cmd   = cur_cmd;
                is_pix_trans = 1'b0;
                pt_wlen      = 3'd2;
                pt_wval      = f_wdata;
                eng_state    <= E_IDLE;

                if (!f_addr[15] || (f_dw == 16'hE2E8)) begin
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
                    case (f_dw)
                        16'h42E8: begin
                            if (f_be[1] && f_wdata[15]) begin
                                wait_active <= 1'b0;
                                rc_valid    <= 1'b0;
                            end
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
                        16'h8104: begin
                            if (f_be[1:0] != 2'b00) cury2 <= f_wdata[11:0];
                            if (f_be[3:2] != 2'b00) curx2 <= f_wdata[27:16];
                        end
                        16'h8108: begin
                            if (f_be[1:0] != 2'b00) desty <= f_wdata[13:0];
                            if (f_be[3:2] != 2'b00) destx <= f_wdata[29:16];
                        end
                        16'h810C: begin
                            if (f_be[1:0] != 2'b00) desty2 <= f_wdata[13:0];
                            if (f_be[3:2] != 2'b00) destx2 <= f_wdata[29:16];
                        end
                        16'h8110: begin
                            if (f_be[1:0] != 2'b00) err_term <= f_wdata[13:0];
                        end
                        16'h8118: begin
                            if (f_be[0]) launch_cmd[7:0]  = f_wdata[7:0];
                            if (f_be[1]) begin launch_cmd[15:8] = f_wdata[15:8]; do_launch = 1'b1; end
                            cur_cmd <= launch_cmd;
                        end
                        16'h8120: backcolor <= f_wdata;
                        16'h8124: forecolor <= f_wdata;
                        16'h8128: writemask <= f_wdata;
                        16'h812C: readmask  <= f_wdata;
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
                            if (f_be[3:2] != 2'b00) cury2 <= f_wdata[27:16];
                        end
                        16'h86E8: begin
                            if (f_be[0]) curx[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) curx[11:8] <= f_wdata[11:8];
                            if (f_be[3:2] != 2'b00) curx2 <= f_wdata[27:16];
                        end
                        16'h8AE8: begin
                            if (f_be[0]) desty[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) desty[13:8] <= f_wdata[13:8];
                            if (f_be[3:2] != 2'b00) desty2 <= f_wdata[29:16];
                        end
                        16'h8EE8: begin
                            if (f_be[0]) destx[7:0]  <= f_wdata[7:0];
                            if (f_be[1]) destx[13:8] <= f_wdata[13:8];
                            if (f_be[3:2] != 2'b00) destx2 <= f_wdata[29:16];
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
                        16'h9EE8: begin
                            ssv_second <= (f_be[1:0] == 2'b11);
                            if (cur_cmd[12]) begin
                                line_oct    <= f_wdata[7:5];
                                line_draw   <= f_wdata[4] && cur_cmd[0];
                                x_rem       <= {8'd0, f_wdata[3:0]};
                                ssv_hi_byte <= f_wdata[15:8];
                            end else begin
                                line_oct    <= f_wdata[15:13];
                                line_draw   <= f_wdata[12] && cur_cmd[0];
                                x_rem       <= {8'd0, f_wdata[11:8]};
                                ssv_hi_byte <= f_wdata[7:0];
                            end
                            dx_pos    <= curx;
                            dy_pos    <= cury;
                            op_kind   <= OP_LINE_V;
                            fast_en   <= 1'b0;
                            eng_state <= E_STEP;
                        end
                        16'hA2E8: begin
                            backcolor <= set_dual_wr(backcolor, f_wdata, f_be, color_depth, control1);
                            if (color_depth == 2'd3 && !control1[9] && f_be != 4'b1111) control1[4] <= ~control1[4];
                        end
                        16'hA6E8: begin
                            forecolor <= set_dual_wr(forecolor, f_wdata, f_be, color_depth, control1);
                            if (color_depth == 2'd3 && !control1[9] && f_be != 4'b1111) control1[4] <= ~control1[4];
                        end
                        16'hAAE8: begin
                            writemask <= set_dual_wr(writemask, f_wdata, f_be, color_depth, control1);
                            if (color_depth == 2'd3 && !control1[9] && f_be != 4'b1111) control1[4] <= ~control1[4];
                        end
                        16'hAEE8: begin
                            readmask <= set_dual_wr(readmask, f_wdata, f_be, color_depth, control1);
                            if (color_depth == 2'd3 && !control1[9] && f_be != 4'b1111) control1[4] <= ~control1[4];
                        end
                        16'hB2E8: begin
                            color_compare <= set_dual_wr(color_compare, f_wdata, f_be, color_depth, control1);
                            if (color_depth == 2'd3 && !control1[9] && f_be != 4'b1111) control1[4] <= ~control1[4];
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
                    fast_en      <= 1'b0;
                    if (mix_sel == 2'd2) begin
                        pt_is_mono <= 1'b1;
                        case (wait_cmd[10:9])
                            2'd0:    pt_bit_total <= 6'd8;
                            2'd1,
                            2'd2:    pt_bit_total <= (pt_wlen == 3'd4) ? 6'd32 : 6'd16;
                            default: pt_bit_total <= 6'd32;
                        endcase
                        eng_state <= E_PT_UNPACK;
                    end else begin
                        pt_is_mono <= 1'b0;
                        case (color_depth)
                            2'd0: begin
                                pt_bit_total <= (wait_cmd[10:9] == 2'd0) ? 6'd1 :
                                                (wait_cmd[10:9] == 2'd2) ? 6'd4 : {3'd0, pt_wlen};
                                eng_state    <= E_PT_UNPACK;
                            end
                            2'd1, 2'd2: begin
                                pt_bit_total <= (wait_cmd[10:9] == 2'd2 && pt_wlen == 3'd4) ? 6'd2 : 6'd1;
                                eng_state    <= E_PT_UNPACK;
                            end
                            default: begin
                                if (pt_wlen == 3'd4) begin
                                    pt_bit_total <= 6'd1;
                                    eng_state    <= E_PT_UNPACK;
                                end else if (!wait_half_valid) begin
                                    wait_half_data  <= pt_wval[15:0];
                                    wait_half_valid <= 1'b1;
                                    eng_state       <= E_IDLE;
                                end else begin
                                    pt_word         <= {pt_wval[15:0], wait_half_data};
                                    wait_half_valid <= 1'b0;
                                    pt_bit_total    <= 6'd1;
                                    eng_state       <= E_PT_UNPACK;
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
                    fast_en    <= 1'b0;
                    if (color_depth == 2'd3 && !control1[9])
                        control1[4] <= 1'b0;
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
                                if (launch_cmd[3]) begin
                                    if (map_cnt != 12'd0) begin
                                        x_rem     <= map_cnt - {11'd0, launch_cmd[2]};
                                        op_kind   <= OP_LINE_V;
                                        eng_state <= E_STEP;
                                    end
                                end else begin
                                    x_rem     <= (map_cnt != 12'd0 && launch_cmd[2]) ? (map_cnt - 12'd1) : map_cnt;
                                    op_kind   <= OP_LINE_B;
                                    eng_state <= E_STEP;
                                end
                            end
                        end

                        3'd2: begin // Rectangle Fill
                            if (!launch_cmd[8]) begin
                                wait_active <= 1'b0;
                                dx_pos      <= curx;
                                dx_start    <= curx;
                                dy_pos      <= cury;
                                dir_x       <= launch_cmd[5];
                                dir_y       <= launch_cmd[7];
                                line_draw   <= launch_cmd[0] && launch_cmd[4];
                                x_rem       <= (map_cnt != 12'd0 && launch_cmd[2]) ? (map_cnt - 12'd1) : map_cnt;
                                y_rem       <= mip_cnt;
                                op_kind     <= OP_RECT;
                                fast_en     <= launch_cmd[5] && launch_cmd[0] && launch_cmd[4] &&
                                               (mix_sel == 2'd0) &&
                                               ((foremix[3:0] == 4'h1) || (foremix[3:0] == 4'h2) ||
                                                ((foremix[3:0] == 4'h7) && (foremix[6:5] == 2'd0 || foremix[6:5] == 2'd1))) &&
                                               full_wmask && !control1[8];
                                eng_state   <= E_STEP;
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

                        3'd3: begin // Polygon Fill endpoint tracking
                            if (cury < desty[11:0] && cury2 < desty2[11:0]) begin
                                curx  <= destx[11:0];
                                cury  <= desty[11:0];
                                curx2 <= destx2[11:0];
                                cury2 <= desty2[11:0];
                            end else begin
                                if (cury  == desty[11:0])  curx  <= destx[11:0];
                                if (cury2 == desty2[11:0]) curx2 <= destx2[11:0];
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
                            eng_state   <= E_STEP;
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
                            eng_state   <= E_STEP;
                        end

                        default: ;
                    endcase
                end
            end

            E_PT_UNPACK: begin
                if (!wait_active || pt_bit_idx >= pt_bit_total) begin
                    eng_state <= E_IDLE;
                end else if (pt_newline) begin
                    if (pt_is_mono) begin
                        if (wait_cmd[10:9] == 2'd0) begin
                            eng_state <= E_IDLE;
                        end else if (pt_bit_idx <= 6'd16 && pt_bit_total > 6'd16) begin
                            pt_bit_idx <= 6'd16;
                            pt_newline <= 1'b0;
                        end else begin
                            eng_state <= E_IDLE;
                        end
                    end else begin
                        eng_state <= E_IDLE;
                    end
                end else begin
                    dx_pos <= wait_x;
                    dy_pos <= wait_y;
                    if (pt_is_mono) begin
                        bidx_swap  = {pt_bit_idx[5:3], (3'd7 - pt_bit_idx[2:0])};
                        pt_cur_bit <= pt_word[bidx_swap[4:0]];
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
                tmp_baddr = calc_byte_addr(dx_pos, dy_pos, screen_width_sel, color_depth);
                boff      = tmp_baddr[2:0];

                if (fast_en && op_kind == OP_RECT) begin
                    if ((|tmp_baddr[23:22]) || dy_pos[11] || (dy_pos < clip_y1) || (dy_pos > clip_y2)) begin
                        // Entire row is outside 4MB VRAM or Y scissors: skip whole row in 1 cycle!
                        x_rem     <= 12'd0;
                        eng_state <= E_NEXT;
                    end else if (!px_in_clip) begin
                        eng_state <= E_NEXT;
                    end else begin
                        final_px = ((foremix[3:0] == 4'h1) ? 32'd0 : (foremix[3:0] == 4'h2) ? 32'hFFFF_FFFF : (foremix[6:5] == 2'd0) ? backcolor : forecolor) & dmask;
                        fast_be  = 8'd0;
                        chunk_px = 4'd0;
                        case (color_depth)
                            2'd0: begin
                                fast_din = {8{final_px[7:0]}};
                                for (bi = 0; bi < 8; bi = bi + 1) begin
                                    if (bi[2:0] >= boff &&
                                        ({8'd0, chunk_px} <= x_rem) &&
                                        ((dx_pos + {8'd0, chunk_px}) <= clip_x2)) begin
                                        fast_be[bi] = 1'b1;
                                        chunk_px    = chunk_px + 4'd1;
                                    end
                                end
                            end
                            2'd1, 2'd2: begin
                                fast_din = {4{final_px[15:0]}};
                                for (bi = 0; bi < 4; bi = bi + 1) begin
                                    if (bi[1:0] >= boff[2:1] &&
                                        ({8'd0, chunk_px} <= x_rem) &&
                                        ((dx_pos + {8'd0, chunk_px}) <= clip_x2)) begin
                                        fast_be[bi*2 +: 2] = 2'b11;
                                        chunk_px           = chunk_px + 4'd1;
                                    end
                                end
                            end
                            default: begin
                                fast_din = {2{final_px}};
                                for (bi = 0; bi < 2; bi = bi + 1) begin
                                    if (bi[0] >= boff[2] &&
                                        ({8'd0, chunk_px} <= x_rem) &&
                                        ((dx_pos + {8'd0, chunk_px}) <= clip_x2)) begin
                                        fast_be[bi*4 +: 4] = 4'b1111;
                                        chunk_px           = chunk_px + 4'd1;
                                    end
                                end
                            end
                        endcase
                        if (chunk_px > 4'd1) begin
                            dx_pos <= dx_pos + {8'd0, chunk_px} - 12'd1;
                            x_rem  <= x_rem  - {8'd0, chunk_px} + 12'd1;
                        end
                        ddr_addr  <= FB_BASE_WORDS | {10'd0, tmp_baddr[21:3]};
                        ddr_din   <= fast_din;
                        ddr_be    <= fast_be;
                        eng_state <= E_WR_DST;
                    end
                end else if (!line_draw || !px_in_clip || (|tmp_baddr[23:22])) begin
                    eng_state <= E_NEXT;
                end else begin
                    cur_dst_baddr <= tmp_baddr;
                    if (op_kind == OP_BLIT || op_kind == OP_PAT) begin
                        if (op_kind == OP_PAT)
                            cur_src_baddr <= calc_byte_addr(sx_start + {9'd0, dx_pos[2:0]},
                                                            sy       + {9'd0, dy_pos[2:0]},
                                                            screen_width_sel, color_depth);
                        else
                            cur_src_baddr <= calc_byte_addr(sx, sy, screen_width_sel, color_depth);
                        eng_state <= E_RD_SRC;
                    end else begin
                        next_mix = (op_kind == OP_PT && pt_is_mono) ? (pt_cur_bit ? foremix : backmix) : foremix;
                        case (next_mix[6:5])
                            2'd0: next_src = backcolor;
                            2'd1: next_src = forecolor;
                            2'd2: next_src = pt_cur_src;
                            default: next_src = 32'd0;
                        endcase
                        cur_mix       <= next_mix;
                        cur_srcval    <= next_src & dmask;
                        rop_is_noop   = (next_mix[3:0] == 4'h3);
                        cmp_fail      = control1[8] && (control1[7] != ((next_src & dmask) == (color_compare & dmask)));
                        rop_needs_dst = !full_wmask ||
                                        (next_mix[3:0] != 4'h1 && next_mix[3:0] != 4'h2 &&
                                         next_mix[3:0] != 4'h4 && next_mix[3:0] != 4'h7);
                        if (rop_is_noop || cmp_fail) begin
                            eng_state <= E_NEXT;
                        end else if (rop_needs_dst) begin
                            eng_state <= E_RD_DST;
                        end else begin
                            final_px = apply_mix(next_mix[3:0], next_src & dmask, 32'd0) & dmask;
                            ddr_addr <= FB_BASE_WORDS | {10'd0, tmp_baddr[21:3]};
                            case (color_depth)
                                2'd0:    begin ddr_din <= {8{final_px[7:0]}};  ddr_be <= 8'b0000_0001 << boff; end
                                2'd1,
                                2'd2:    begin ddr_din <= {4{final_px[15:0]}}; ddr_be <= 8'b0000_0011 << {boff[2:1], 1'b0}; end
                                default: begin ddr_din <= {2{final_px}};       ddr_be <= 8'b0000_1111 << {boff[2], 2'b00}; end
                            endcase
                            eng_state <= E_WR_DST;
                        end
                    end
                end
            end

            E_RD_SRC: begin
                if (rc_valid && rc_tag == cur_src_baddr[21:3]) begin : src_hit_eval
                    reg [31:0] spx;
                    spx = extract_pixel(rc_data, cur_src_baddr[2:0], color_depth);
                    if (mix_sel == 2'd3) begin
                        if (op_kind == OP_PAT)
                            next_mix = ((spx & readmask & dmask) == (readmask & dmask)) ? foremix : backmix;
                        else
                            next_mix = (spx == (forecolor & dmask)) ? foremix :
                                       (spx == (backcolor & dmask)) ? backmix : 16'h0067;
                    end else begin
                        next_mix = foremix;
                    end
                    case (next_mix[6:5])
                        2'd0: next_src = backcolor;
                        2'd1: next_src = forecolor;
                        2'd3: next_src = spx;
                        default: next_src = 32'd0;
                    endcase
                    cur_mix       <= next_mix;
                    cur_srcval    <= next_src & dmask;
                    rop_is_noop   = (next_mix[3:0] == 4'h3);
                    cmp_fail      = control1[8] && (control1[7] != ((next_src & dmask) == (color_compare & dmask)));
                    rop_needs_dst = !full_wmask ||
                                    (next_mix[3:0] != 4'h1 && next_mix[3:0] != 4'h2 &&
                                     next_mix[3:0] != 4'h4 && next_mix[3:0] != 4'h7);
                    if (rop_is_noop || cmp_fail) begin
                        eng_state <= E_NEXT;
                    end else if (rop_needs_dst) begin
                        eng_state <= E_RD_DST;
                    end else begin
                        final_px = apply_mix(next_mix[3:0], next_src & dmask, 32'd0) & dmask;
                        ddr_addr <= FB_BASE_WORDS | {10'd0, cur_dst_baddr[21:3]};
                        case (color_depth)
                            2'd0:    begin ddr_din <= {8{final_px[7:0]}};  ddr_be <= 8'b0000_0001 << cur_dst_baddr[2:0]; end
                            2'd1,
                            2'd2:    begin ddr_din <= {4{final_px[15:0]}}; ddr_be <= 8'b0000_0011 << {cur_dst_baddr[2:1], 1'b0}; end
                            default: begin ddr_din <= {2{final_px}};       ddr_be <= 8'b0000_1111 << {cur_dst_baddr[2], 2'b00}; end
                        endcase
                        eng_state <= E_WR_DST;
                    end
                end else if (!ddr_own) begin
                    if (start_ok) begin
                        ddr_own  <= 1'b1;
                        ddr_rd   <= 1'b1;
                        ddr_addr <= FB_BASE_WORDS | {10'd0, cur_src_baddr[21:3]};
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
                    rc_tag    <= cur_src_baddr[21:3];
                    rc_data   <= ddr_dout;
                    eng_state <= E_RD_SRC;
                end
            end

            E_RD_DST: begin
                if (rc_valid && rc_tag == cur_dst_baddr[21:3]) begin : dst_hit_eval
                    reg [31:0] dpx, mpx;
                    dpx = extract_pixel(rc_data, cur_dst_baddr[2:0], color_depth);
                    mpx = apply_mix(cur_mix[3:0], cur_srcval, dpx);
                    final_px = ((mpx & writemask) | (dpx & ~writemask)) & dmask;
                    ddr_addr <= FB_BASE_WORDS | {10'd0, cur_dst_baddr[21:3]};
                    case (color_depth)
                        2'd0:    begin ddr_din <= {8{final_px[7:0]}};  ddr_be <= 8'b0000_0001 << cur_dst_baddr[2:0]; end
                        2'd1,
                        2'd2:    begin ddr_din <= {4{final_px[15:0]}}; ddr_be <= 8'b0000_0011 << {cur_dst_baddr[2:1], 1'b0}; end
                        default: begin ddr_din <= {2{final_px}};       ddr_be <= 8'b0000_1111 << {cur_dst_baddr[2], 2'b00}; end
                    endcase
                    eng_state <= E_WR_DST;
                end else if (!ddr_own) begin
                    if (start_ok) begin
                        ddr_own  <= 1'b1;
                        ddr_rd   <= 1'b1;
                        ddr_addr <= FB_BASE_WORDS | {10'd0, cur_dst_baddr[21:3]};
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
                    if (rc_valid && rc_tag == ddr_addr[18:0]) begin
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
                            x_rem     <= (map_cnt != 12'd0 && cur_cmd[2]) ? (map_cnt - 12'd1) : map_cnt;
                            dx_pos    <= dx_start;
                            dy_pos    <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                            eng_state <= E_STEP;
                        end else begin
                            curx      <= dir_x ? (dx_pos + 12'd1) : (dx_pos - 12'd1);
                            cury      <= dir_y ? (dy_pos + 12'd1) : (dy_pos - 12'd1);
                            fast_en   <= 1'b0;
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

                    default: eng_state <= E_IDLE;
                endcase
            end

            E_SSV_NEXT: begin
                line_oct  <= ssv_hi_byte[7:5];
                line_draw <= ssv_hi_byte[4] && cur_cmd[0];
                x_rem     <= {8'd0, ssv_hi_byte[3:0]};
                dx_pos    <= curx;
                dy_pos    <= cury;
                op_kind   <= OP_LINE_V;
                eng_state <= E_STEP;
            end

            default: eng_state <= E_IDLE;
        endcase
    end
end

endmodule
