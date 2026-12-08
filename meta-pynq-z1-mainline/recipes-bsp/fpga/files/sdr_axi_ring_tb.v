// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

module sdr_axi_ring_tb;
    reg         aclk = 1'b0;
    reg         ctrl_aresetn = 1'b0;
    reg         hp0_aresetn  = 1'b0;

    always #7.692 aclk = ~aclk; // ~65 MHz

    // M_AXI_GP0 signals
    reg  [11:0] awid = 12'd0;
    reg  [31:0] awaddr = 32'd0;
    reg  [3:0]  awlen = 4'd0;
    reg  [1:0]  awburst = 2'b01;
    reg         awvalid = 1'b0;
    wire        awready;

    reg  [31:0] wdata = 32'd0;
    reg  [3:0]  wstrb = 4'hF;
    reg         wlast = 1'b0;
    reg         wvalid = 1'b0;
    wire        wready;

    wire [11:0] bid;
    wire [1:0]  bresp;
    wire        bvalid;
    reg         bready = 1'b1;

    reg  [11:0] arid = 12'd0;
    reg  [31:0] araddr = 32'd0;
    reg  [3:0]  arlen = 4'd0;
    reg  [1:0]  arburst = 2'b01;
    reg         arvalid = 1'b0;
    wire        arready;

    wire [11:0] rid;
    wire [31:0] rdata;
    wire [1:0]  rresp;
    wire        rlast;
    wire        rvalid;
    reg         rready = 1'b1;

    // S_AXI_HP0 64-bit signals + behavioral DDR3 slave model
    wire [5:0]  m_awid;
    wire [31:0] m_awaddr;
    wire [3:0]  m_awlen;
    wire [1:0]  m_awsize;
    wire [1:0]  m_awburst;
    wire [1:0]  m_awlock;
    wire [3:0]  m_awcache;
    wire [2:0]  m_awprot;
    wire [3:0]  m_awqos;
    wire        m_awvalid;
    reg         m_awready = 1'b1;

    wire [5:0]  m_wid;
    wire [63:0] m_wdata;
    wire [7:0]  m_wstrb;
    wire        m_wlast;
    wire        m_wvalid;
    reg         m_wready = 1'b1;

    reg  [5:0]  m_bid = 6'd0;
    reg  [1:0]  m_bresp = 2'b00;
    reg         m_bvalid = 1'b0;
    wire        m_bready;

    reg  [1:0]  sw = 2'b01;
    reg  [3:0]  btns = 4'b0010;
    wire [3:0]  leds;
    wire        irq;

    sdr_axi_ring #(
        .ID_WIDTH(12),
        .DEBOUNCE_CYCLES(4)
    ) dut (
        .aclk(aclk),
        .ctrl_aresetn(ctrl_aresetn),
        .hp0_aresetn(hp0_aresetn),
        .s_axi_awid(awid), .s_axi_awaddr(awaddr), .s_axi_awlen(awlen),
        .s_axi_awburst(awburst), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wlast(wlast),
        .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bid(bid), .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_arid(arid), .s_axi_araddr(araddr), .s_axi_arlen(arlen),
        .s_axi_arburst(arburst), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rid(rid), .s_axi_rdata(rdata), .s_axi_rresp(rresp),
        .s_axi_rlast(rlast), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .m_axi_awid(m_awid), .m_axi_awaddr(m_awaddr), .m_axi_awlen(m_awlen),
        .m_axi_awsize(m_awsize), .m_axi_awburst(m_awburst), .m_axi_awlock(m_awlock),
        .m_axi_awcache(m_awcache), .m_axi_awprot(m_awprot), .m_axi_awqos(m_awqos),
        .m_axi_awvalid(m_awvalid), .m_axi_awready(m_awready),
        .m_axi_wid(m_wid), .m_axi_wdata(m_wdata), .m_axi_wstrb(m_wstrb),
        .m_axi_wlast(m_wlast), .m_axi_wvalid(m_wvalid), .m_axi_wready(m_wready),
        .m_axi_bid(m_bid), .m_axi_bresp(m_bresp), .m_axi_bvalid(m_bvalid), .m_axi_bready(m_bready),
        .sw(sw), .btns(btns), .leds(leds), .irq(irq)
    );

    // Behavioral 4 KiB slice of DDR3 @ 0x1C00_0000
    reg [63:0] ddr_mem [0:511];
    reg [31:0] cur_awaddr = 32'd0;
    reg [3:0]  cur_beat   = 4'd0;

    wire [31:0] eff_awaddr = (m_awvalid && m_awready) ? m_awaddr : cur_awaddr;
    wire [3:0]  eff_beat   = (m_awvalid && m_awready) ? 4'd0     : cur_beat;

    always @(posedge aclk) begin
        if (m_bvalid && m_bready)
            m_bvalid <= 1'b0;

        if (m_awvalid && m_awready) begin
            if (m_awaddr < 32'h1C00_0000 || m_awaddr >= 32'h1E00_0000)
                $fatal(1, "S_AXI_HP0 address escaped 32 MiB carveout: %h", m_awaddr);
            if (m_awsize !== 2'b11 || m_awlen !== 4'd15)
                $fatal(1, "Unexpected AWSIZE=%b AWLEN=%0d", m_awsize, m_awlen);
            cur_awaddr <= m_awaddr;
            cur_beat   <= 4'd0;
        end

        if (m_wvalid && m_wready) begin
            ddr_mem[(((eff_awaddr - 32'h1C00_0000) >> 3) + eff_beat) & 9'h1FF] <= m_wdata;
            if (m_wlast) begin
                if (eff_beat !== 4'd15)
                    $fatal(1, "WLAST asserted on beat %0d instead of 15", eff_beat);
                m_bresp  <= 2'b00;
                m_bvalid <= 1'b1;
                cur_beat <= 4'd0;
            end else begin
                cur_beat <= eff_beat + 4'd1;
            end
        end
    end

    task axi_write(input [31:0] addr, input [31:0] data);
        begin
            @(posedge aclk);
            awid <= 12'h1; awaddr <= addr; awlen <= 4'd0; awburst <= 2'b01; awvalid <= 1'b1;
            wdata <= data; wstrb <= 4'hF; wlast <= 1'b1; wvalid <= 1'b1;
            while (!awready) @(posedge aclk);
            @(posedge aclk);
            awvalid <= 1'b0;
            while (!wready) @(posedge aclk);
            @(posedge aclk);
            wvalid <= 1'b0; wlast <= 1'b0;
            while (!bvalid) @(posedge aclk);
            @(posedge aclk);
        end
    endtask

    task axi_read(input [31:0] addr, output [31:0] data);
        begin
            @(posedge aclk);
            arid <= 12'h2; araddr <= addr; arlen <= 4'd0; arburst <= 2'b01; arvalid <= 1'b1;
            while (!arready) @(posedge aclk);
            @(posedge aclk);
            arvalid <= 1'b0;
            while (!rvalid) @(posedge aclk);
            data = rdata;
            @(posedge aclk);
        end
    endtask

    reg [31:0] v, t0, t1;
    integer i;
    initial begin
        repeat (5) @(posedge aclk);
        ctrl_aresetn <= 1'b1;
        hp0_aresetn  <= 1'b1;
        repeat (5) @(posedge aclk);

        // 1. Check ID_REG = "SDR1" (0x53445231)
        axi_read(32'h4000_0000, v);
        if (v !== 32'h5344_5231) $fatal(1, "Unexpected ID_REG: %h", v);

        // 2. Verify hardware address clamp rejects rogue RING_BASE outside 0x1C00_0000..0x1DFF_FFFF
        axi_write(32'h4000_0010, 32'h0010_0000);
        axi_read(32'h4000_0010, v);
        if (v !== 32'h1C10_0000) $fatal(1, "Hardware base clamp failed: %h", v);
        axi_write(32'h4000_0010, 32'h1C00_0000);
        axi_write(32'h4000_0014, 32'h0000_0180); // 512 B wrap (4 bursts) for wrap test

        // 3. Verify 64-bit PHC nanosecond clock advances ~15.38 ns/cycle
        axi_read(32'h4000_0034, t0);
        repeat (65) @(posedge aclk);
        axi_read(32'h4000_0034, t1);
        if ((t1 - t0) < 32'd980 || (t1 - t0) > 32'd1100)
            $fatal(1, "PHC 65-cycle delta out of range (~1000 ns): %0d", t1 - t0);

        // 4. Run ONE_SHOT transfer of 6 bursts (768 bytes, wraps 512 B ring -> wr_offset = 256)
        axi_write(32'h4000_0024, 32'd6);          // TARGET_BURSTS = 6
        axi_write(32'h4000_0018, 32'h0000_0001);  // IRQ_EN = BLOCK_DONE
        axi_write(32'h4000_0004, 32'h0000_0003);  // DMA_ENABLE | ONE_SHOT

        while (irq !== 1'b1) @(posedge aclk);

        axi_read(32'h4000_002C, v);
        if (v !== 32'd6) $fatal(1, "Expected BURST_COUNT=6, got %0d", v);
        axi_read(32'h4000_0028, v);
        if (v !== 32'd256) $fatal(1, "Expected wrapped WR_OFFSET=256, got %0d", v);

        // Verify wrapped beats 64..95 landed at ddr_mem[0..31] and beats 32..63 at ddr_mem[32..63]
        for (i = 0; i < 32; i = i + 1) begin
            if (ddr_mem[i] !== {16'(16'h5A00 + 64 + i), 16'(16'hA500 ^ (64 + i)), 32'(64 + i)})
                $fatal(1, "DDR ring wrap mismatch at word %0d: %h", i, ddr_mem[i]);
            if (ddr_mem[32 + i] !== {16'(16'h5A00 + 32 + i), 16'(16'hA500 ^ (32 + i)), 32'(32 + i)})
                $fatal(1, "DDR ring upper half mismatch at word %0d: %h", 32 + i, ddr_mem[32 + i]);
        end

        // Clear W1C IRQ -> irq must deassert
        axi_write(32'h4000_001C, 32'h0000_0001);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "IRQ did not deassert after W1C");

        // 5. Verify high RING_BASE (0x1DFF_F000) + large mask NEVER escapes 0x1C00_0000..0x1DFF_FFFF
        axi_write(32'h4000_0004, 32'h0000_0004);  // SOFT_RESET in HP_IDLE
        axi_write(32'h4000_0010, 32'h1DFF_F000);  // 4 KiB below top of 32 MiB carveout
        axi_write(32'h4000_0014, 32'h01FF_FF80);  // Full 32 MiB mask -> crosses 0x1E00_0000 unless clamped!
        axi_write(32'h4000_0024, 32'd40);         // 40 * 128 B = 5120 B (> 4096 B, wraps at 0x1E00_0000 -> 0x1C00_0000!)
        axi_write(32'h4000_0004, 32'h0000_0003);  // DMA_ENABLE | ONE_SHOT
        while (irq !== 1'b1) @(posedge aclk);
        axi_write(32'h4000_001C, 32'h0000_0001);

        $display("PASS: sdr_axi_ring 64-bit S_AXI_HP0 DMA + hardware clamp + PHC + IRQ_F2P[1] verified");
        $finish;
    end
endmodule

`default_nettype wire
