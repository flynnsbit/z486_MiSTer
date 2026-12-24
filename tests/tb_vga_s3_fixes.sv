`timescale 1ns/1ps
module tb_vga_s3_fixes;
    reg clk_sys = 0, clk_vga = 0, rst_n = 0;
    always #5 clk_sys = ~clk_sys;
    always #5 clk_vga = ~clk_vga;

    reg [1:0] video_card_mode = 2'd1; // 1 = S3 Trio64
    reg [3:0] io_address = 0;
    reg io_read = 0, io_write = 0, io_b_cs = 0, io_c_cs = 0, io_d_cs = 0;
    reg [7:0] io_writedata = 0;
    wire [7:0] io_readdata;
    reg [16:0] mem_address = 0;
    reg mem_read = 0, mem_write = 0;
    reg [7:0] mem_writedata = 0;
    wire [7:0] mem_readdata;
    wire [10:0] vga_height;
    wire [8:0] vga_width;
    wire [3:0] vga_flags;
    wire vga_horiz_sync, vga_vert_sync, vga_blank_n;

    vga #(.ONDEMAND_SCANOUT(1'b0)) dut (
        .clk_sys(clk_sys), .rst_n(rst_n), .clk_vga(clk_vga),
        .clock_rate_vga(28'd85000000),
        .dotclk(1'b0), .dotclk_valid(1'b0),
        .video_card_mode(video_card_mode),
        .io_address(io_address),
        .io_read(io_read), .io_write(io_write),
        .io_b_cs(io_b_cs), .io_c_cs(io_c_cs), .io_d_cs(io_d_cs),
        .io_writedata(io_writedata), .io_readdata(io_readdata),
        .mem_address(mem_address), .mem_read(mem_read), .mem_write(mem_write),
        .mem_writedata(mem_writedata), .mem_readdata(mem_readdata),
        .mem_write_dword(1'b0), .mem_writedata_dword(32'd0),
        .vga_f60(1'b0), .vga_lores(1'b0), .vga_border(1'b0),
        .vga_tvmode(1'b0), .vga_vstretch(1'b0), .vga_vzoom(1'b0), .vga_vodd(1'b0),
        .fb_native(1'b1), .fb_pixel(8'h00), .fb_native16(1'b0), .fb_native24(1'b0),
        .fb_rgb(24'd0), .fb_pix_ce(1'b0),
        .scanline_req_valid(1'b0), .scanline_frame_start(1'b0), .scanline_y(11'd0),
        .vga_width(vga_width), .vga_height(vga_height), .vga_flags(vga_flags),
        .vga_horiz_sync(vga_horiz_sync), .vga_vert_sync(vga_vert_sync), .vga_blank_n(vga_blank_n)
    );

    task io_wr(input [11:0] port, input [7:0] val);
        begin
            @(posedge clk_sys);
            io_address <= port[3:0]; io_writedata <= val; io_write <= 1'b1;
            io_b_cs <= (port[11:4] == 8'h3B);
            io_c_cs <= (port[11:4] == 8'h3C);
            io_d_cs <= (port[11:4] == 8'h3D);
            @(posedge clk_sys);
            io_write <= 0; io_b_cs <= 0; io_c_cs <= 0; io_d_cs <= 0;
            @(posedge clk_sys);
        end
    endtask

    task io_rd(input [11:0] port, output [7:0] val);
        begin
            @(posedge clk_sys);
            io_address <= port[3:0]; io_read <= 1'b1;
            io_b_cs <= (port[11:4] == 8'h3B);
            io_c_cs <= (port[11:4] == 8'h3C);
            io_d_cs <= (port[11:4] == 8'h3D);
            @(posedge clk_sys);
            io_read <= 0; io_b_cs <= 0; io_c_cs <= 0; io_d_cs <= 0;
            @(posedge clk_sys);
            val = io_readdata;
        end
    endtask

    task crtc_wr(input [7:0] idx, input [7:0] val);
        begin io_wr(12'h3D4, idx); io_wr(12'h3D5, val); end
    endtask

    task seq_wr(input [7:0] idx, input [7:0] val);
        begin io_wr(12'h3C4, idx); io_wr(12'h3C5, val); end
    endtask

    task atc_wr(input [7:0] idx, input [7:0] val);
        reg [7:0] dummy;
        begin io_rd(12'h3DA, dummy); io_wr(12'h3C0, idx); io_wr(12'h3C0, val); end
    endtask

    reg [7:0] rv;
    integer fails = 0;

    initial begin
        rst_n = 0; repeat(10) @(posedge clk_sys); rst_n = 1; repeat(5) @(posedge clk_sys);

        // --- TEST 1: S3 Trio64 Mode 13h immune to ET4000 0x3CD / 0x3CB / ATC 16h probes ---
        video_card_mode = 2'd1; // S3 Trio64
        io_wr(12'h3C2, 8'h63);  // Misc output: color 3Dx
        seq_wr(8'h04, 8'h0E);   // Chain-4 enabled
        seq_wr(8'h02, 8'h0F);   // Map mask all planes
        io_wr(12'h3CE, 8'h06); io_wr(12'h3CF, 8'h05); io_wr(12'h3CE, 8'h08); io_wr(12'h3CF, 8'hFF); // Graphics A0000 64KB
        // ET4000 probe writes 0x55 to 0x3CD, 0x11 to 0x3CB, 0x90 to ATC 16h
        io_wr(12'h3CD, 8'h55);
        io_wr(12'h3CB, 8'h11);
        atc_wr(8'h16, 8'h90);
        io_rd(12'h3CD, rv);
        if (rv !== 8'hFF) begin $display("FAIL T1a: 3CD read on S3 = %02x (expected FF)", rv); fails++; end
        if (dut.host_chain4_seg !== 2'd0) begin $display("FAIL T1b: host_chain4_seg=%0d (expected 0)", dut.host_chain4_seg); fails++; end
        // Verify write to A000:0000 lands in bank 0 (not bank 1!)
        @(posedge clk_sys); mem_address <= 17'h00000; mem_writedata <= 8'hA5; mem_write <= 1;
        @(posedge clk_sys); mem_write <= 0; repeat(2) @(posedge clk_sys);
        @(posedge clk_sys); mem_address <= 17'h00000; mem_read <= 1;
        @(posedge clk_sys); mem_read <= 0; repeat(2) @(posedge clk_sys);
        if (mem_readdata !== 8'hA5) begin $display("FAIL T1c: Mode13 readback=%02x (expected A5)", mem_readdata); fails++; end
        else $display("PASS T1: S3 Trio64 Mode 13h immune to ET4000 0x3CD/0x3CB/ATC16 probes");

        // --- TEST 2: S3 Trio64 VBE 0x105 (1024x768i, s3-trio64.rom table 0x077b) deinterlaces to 1024x768 progressive! ---
        crtc_wr(8'h38, 8'h48); // unlock S3 CR31..3F
        crtc_wr(8'h39, 8'hA5); // unlock S3 CR40..6F
        crtc_wr(8'h31, 8'h09); // enhanced mode mapping + >256KB
        crtc_wr(8'h11, 8'h04); // unlock CR00..07, VRE=4
        crtc_wr(8'h00, 8'h99); // HT=153
        crtc_wr(8'h01, 8'h7F); // HDE=127 (1024 px)
        crtc_wr(8'h02, 8'h80); // HBS=128
        crtc_wr(8'h06, 8'h97); // VT[7:0]=0x97 (407)
        crtc_wr(8'h07, 8'h1F); crtc_wr(8'h09, 8'h40); // VT[8]=1(407), VDE[8]=1(383), VRS[8]=1(384), VBS[8]=1(384)
        crtc_wr(8'h10, 8'h80); // VRS[7:0]=0x80 (384)
        crtc_wr(8'h12, 8'h7F); // VDE[7:0]=0x7F (383)
        crtc_wr(8'h13, 8'h80); // Offset=128 (1024 bytes/line)
        crtc_wr(8'h15, 8'h80); // VBS[7:0]=0x80 (384)
        crtc_wr(8'h16, 8'h00); // VBE=0
        crtc_wr(8'h42, 8'h20); // CR42[5]=1 INTERLACE!
        atc_wr(8'h30, 8'h41);  // PAS=1, graphic mode
        repeat(5) @(posedge clk_sys);
        if (dut.s3_interlace !== 1'b1) begin $display("FAIL T2a: s3_interlace=%0d", dut.s3_interlace); fails++; end
        if (vga_width !== 9'd128) begin $display("FAIL T2b: vga_width=%0d (expected 128)", vga_width); fails++; end
        if (vga_height !== 11'd768) begin $display("FAIL T2c: vga_height=%0d (expected 768)", vga_height); fails++; end
        if (dut.v_tot_eff !== 11'd815) begin $display("FAIL T2d: v_tot_eff=%0d (expected 815)", dut.v_tot_eff); fails++; end
        if (dut.v_disp_eff !== 11'd767) begin $display("FAIL T2e: v_disp_eff=%0d (expected 767)", dut.v_disp_eff); fails++; end
        if (dut.v_bs_eff !== 11'd768) begin $display("FAIL T2f: v_bs_eff=%0d (expected 768)", dut.v_bs_eff); fails++; end
        if (dut.v_be_eff !== 8'd0) begin $display("FAIL T2g: v_be_eff=%0d (expected 0)", dut.v_be_eff); fails++; end
        if (dut.v_rs_eff !== 11'd768) begin $display("FAIL T2h: v_rs_eff=%0d (expected 768)", dut.v_rs_eff); fails++; end
        if (dut.v_re_eff !== 4'd8) begin $display("FAIL T2i: v_re_eff=%0d (expected 8)", dut.v_re_eff); fails++; end
        else $display("PASS T2: S3 Trio64 CR42[5] 1024x768i -> progressive 1024x768 (VT=815 VDE=767 VBS=768 VBE=0 VRS=768 VRE=8)");

        // --- TEST 3: Non-interlaced S3 Vision864 1024x768 (CR42[5]=0) untouched ---
        crtc_wr(8'h42, 8'h00);
        crtc_wr(8'h07, 8'hFD); // VDE[9:8]=10 (512+255=767), VBS[8]=1
        crtc_wr(8'h09, 8'h20); // VBS[9]=1 (768)
        crtc_wr(8'h12, 8'hFF); // VDE[7:0]=0xFF -> 767
        crtc_wr(8'h15, 8'h00); // VBS[7:0]=0x00 -> 768
        repeat(5) @(posedge clk_sys);
        if (dut.s3_interlace !== 1'b0 || vga_height !== 11'd768) begin
            $display("FAIL T3: non-interlace s3_interlace=%0d vga_height=%0d", dut.s3_interlace, vga_height); fails++;
        end else $display("PASS T3: S3 progressive 1024x768 (CR42[5]=0) untouched -> height=768");

        // --- TEST 4: ET4000AX 0x3CD still works normally when video_card_mode=0 ---
        video_card_mode = 2'd0;
        repeat(3) @(posedge clk_sys);
        io_wr(12'h3CD, 8'h21);
        io_rd(12'h3CD, rv);
        if (rv !== 8'h21) begin $display("FAIL T4a: ET4000 3CD readback=%02x (expected 21)", rv); fails++; end
        if (dut.seg_wr[3:0] !== 4'h1 || dut.seg_rd[3:0] !== 4'h2) begin $display("FAIL T4b: seg_rd=%x seg_wr=%x", dut.seg_rd, dut.seg_wr); fails++; end
        else $display("PASS T4: ET4000AX 0x3CD banking preserved cleanly");

        if (fails == 0) $display("ALL 4 VGA S3/ET4000 FIX TESTS PASSED!");
        else begin $display("FAILED %0d TESTS", fails); $fatal(1); end
        $finish;
    end
endmodule
