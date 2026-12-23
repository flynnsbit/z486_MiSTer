`timescale 1ns/1ps

module tb_iobus_adapter;
    reg clk = 1'b0;
    reg reset_n = 1'b0;
    always #5 clk = ~clk;

    reg [31:2] cpu_addr = '0;
    reg [3:0] cpu_be = '0;
    reg [31:0] cpu_din = '0;
    wire [31:0] cpu_dout;
    reg cpu_io_rd = 1'b0;
    reg cpu_io_wr = 1'b0;
    wire cpu_io_ready;
    wire [15:0] io_address;
    wire io_read;
    wire io_write;
    wire [7:0] io_writedata;

    // Model SB16 sound.v + sound_dsp.v destructive read on 0x22A:
    // read_buffer = {0x04, 0x05} (DSP v4.05); io_read pops [15:8] <= [7:0] on edge+1,
    // and sound.v continuously registers readdata <= read_buffer[15:8] every cycle.
    reg [15:0] dsp_read_buf = 16'h0405;
    reg [7:0]  sim_readdata = 8'hff;
    always @(posedge clk) begin
        if (!reset_n) begin
            dsp_read_buf <= 16'h0405;
            sim_readdata <= 8'hff;
        end else begin
            sim_readdata <= (io_address == 16'h022A) ? dsp_read_buf[15:8] : 8'hff;
            if (io_read && io_address == 16'h022A)
                dsp_read_buf[15:8] <= dsp_read_buf[7:0];
        end
    end

    iobus_adapter dut (
        .clk(clk),
        .reset_n(reset_n),
        .cpu_addr(cpu_addr),
        .cpu_be(cpu_be),
        .cpu_din(cpu_din),
        .cpu_dout(cpu_dout),
        .cpu_io_rd(cpu_io_rd),
        .cpu_io_wr(cpu_io_wr),
        .cpu_io_ready(cpu_io_ready),
        .io_address(io_address),
        .io_read(io_read),
        .io_write(io_write),
        .io_writedata(io_writedata),
        .io_readdata(sim_readdata),
        .ide_address(),
        .ide_read(),
        .ide_write(),
        .ide_writedata(),
        .ide_readdata(32'h0),
        .ide_32(),
        .ide_hold(1'b0),
        .vga_wr_pending(1'b0),
        .s3_accel_en(1'b0),
        .s3_io_req(),
        .s3_io_wr(),
        .s3_io_addr(),
        .s3_io_be(),
        .s3_io_wdata(),
        .s3_io_wait(1'b0),
        .s3_io_rdata(32'h0),
        .s3_io_rvalid(1'b0),
        .direct_readdata(8'hff),
        .direct_handled(1'b0)
    );

    integer write_count = 0;
    reg previous_write = 1'b0;
    always @(posedge clk) begin
        if (io_write) begin
            if (previous_write)
                $fatal(1, "adjacent bytes were merged into one io_write level");
            case (write_count)
                0: if (io_address != 16'h0388 || io_writedata != 8'haa)
                       $fatal(1, "first byte mismatch: %04x=%02x", io_address, io_writedata);
                1: if (io_address != 16'h0389 || io_writedata != 8'h55)
                       $fatal(1, "second byte mismatch: %04x=%02x", io_address, io_writedata);
                default: $fatal(1, "unexpected extra write pulse");
            endcase
            write_count <= write_count + 1;
        end
        previous_write <= io_write;
    end

    task automatic measure_io_read(input [15:0] port, output integer cycles, output [7:0] val);
        integer c;
        begin
            @(negedge clk);
            cpu_addr  = {16'h0, port[15:2]};
            cpu_be    = 4'b0001 << port[1:0];
            cpu_io_rd = 1'b1;
            c = 0;
            do begin
                @(posedge clk);
                c = c + 1;
            end while (!cpu_io_ready);
            val = cpu_dout[port[1:0]*8 +: 8];
            @(negedge clk);
            cpu_io_rd = 1'b0;
            repeat (2) @(posedge clk);
            cycles = c;
        end
    endtask

    integer c_unpaced, c_joy, c_sbdsp, c_dsp_v1, c_dsp_v2;
    reg [7:0] v_dummy, v_dsp_maj, v_dsp_min;

    initial begin
        repeat (4) @(posedge clk);
        reset_n = 1'b1;

        @(negedge clk);
        cpu_addr = 16'h0388 >> 2;
        cpu_be = 4'b0011;
        cpu_din = 32'h0000_55aa;
        cpu_io_wr = 1'b1;
        do @(posedge clk); while (!cpu_io_ready);
        @(negedge clk);
        cpu_io_wr = 1'b0;
        repeat (3) @(posedge clk);

        if (write_count != 2)
            $fatal(1, "expected two byte-write pulses, got %0d", write_count);

        // Unpaced port (0x80) vs ISA-paced gameport (0x201) and SB DSP status (0x22C)
        measure_io_read(16'h0080, c_unpaced, v_dummy);
        measure_io_read(16'h0201, c_joy, v_dummy);
        measure_io_read(16'h022C, c_sbdsp, v_dummy);
        measure_io_read(16'h022A, c_dsp_v1, v_dsp_maj);
        measure_io_read(16'h022A, c_dsp_v2, v_dsp_min);
        if (c_unpaced > 6)
            $fatal(1, "unpaced port 0x80 took too long: %0d cycles", c_unpaced);
        if (c_joy < 50)
            $fatal(1, "gameport 0x201 was not ISA-paced: %0d cycles", c_joy);
        if (c_sbdsp < 50)
            $fatal(1, "SB DSP 0x22C was not ISA-paced: %0d cycles", c_sbdsp);
        if (c_dsp_v1 < 50 || c_dsp_v2 < 50)
            $fatal(1, "SB DSP 0x22A was not ISA-paced: %0d/%0d cycles", c_dsp_v1, c_dsp_v2);
        if (v_dsp_maj !== 8'h04 || v_dsp_min !== 8'h05)
            $fatal(1, "SB DSP 0x22A destructive read corrupted by pacing: got %02x.%02x, expected 04.05", v_dsp_maj, v_dsp_min);

        $display("iobus_adapter test passed (0x80=%0dc, 0x201=%0dc, 0x22C=%0dc, 0x22A=%02x.%02x)",
                 c_unpaced, c_joy, c_sbdsp, v_dsp_maj, v_dsp_min);
        $finish;
    end
endmodule
