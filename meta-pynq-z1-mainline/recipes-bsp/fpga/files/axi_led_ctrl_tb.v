// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

module axi_led_ctrl_tb;
    reg         aclk = 1'b0;
    reg         aresetn = 1'b0;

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

    reg  [1:0]  sw = 2'b10;
    reg  [3:0]  btns = 4'b0101;
    wire [3:0]  leds;
    wire [5:0]  rgb_leds;
    wire        aud_pwm;
    wire        aud_sd;
    wire        m_clk;
    reg         m_data = 1'b1;
    wire        irq;

    axi_led_ctrl #(
        .ID_WIDTH(12),
        .BLINK_BIT(2),
        .DEBOUNCE_CYCLES(4),
        .PDM_WINDOW_BITS(8)
    ) dut (
        .aclk(aclk),
        .aresetn(aresetn),
        .s_axi_awid(awid),
        .s_axi_awaddr(awaddr),
        .s_axi_awlen(awlen),
        .s_axi_awburst(awburst),
        .s_axi_awvalid(awvalid),
        .s_axi_awready(awready),
        .s_axi_wdata(wdata),
        .s_axi_wstrb(wstrb),
        .s_axi_wlast(wlast),
        .s_axi_wvalid(wvalid),
        .s_axi_wready(wready),
        .s_axi_bid(bid),
        .s_axi_bresp(bresp),
        .s_axi_bvalid(bvalid),
        .s_axi_bready(bready),
        .s_axi_arid(arid),
        .s_axi_araddr(araddr),
        .s_axi_arlen(arlen),
        .s_axi_arburst(arburst),
        .s_axi_arvalid(arvalid),
        .s_axi_arready(arready),
        .s_axi_rid(rid),
        .s_axi_rdata(rdata),
        .s_axi_rresp(rresp),
        .s_axi_rlast(rlast),
        .s_axi_rvalid(rvalid),
        .s_axi_rready(rready),
        .sw(sw),
        .btns(btns),
        .leds(leds),
        .rgb_leds(rgb_leds),
        .aud_pwm(aud_pwm),
        .aud_sd(aud_sd),
        .m_clk(m_clk),
        .m_data(m_data),
        .irq(irq)
    );

    always #5 aclk = ~aclk;

    task axi_read_single(
        input  [11:0] id,
        input  [31:0] addr,
        output [31:0] data_out
    );
        begin
            @(posedge aclk);
            arid    <= id;
            araddr  <= addr;
            arlen   <= 4'd0;
            arburst <= 2'b01;
            arvalid <= 1'b1;
            while (!arready) @(posedge aclk);
            @(posedge aclk);
            arvalid <= 1'b0;
            while (!rvalid) @(posedge aclk);
            if (rid !== id) $fatal(1, "RID mismatch: got %h expected %h", rid, id);
            if (rlast !== 1'b1) $fatal(1, "RLAST not asserted on single read");
            if (rresp !== 2'b00) $fatal(1, "RRESP error: %b", rresp);
            data_out = rdata;
            @(posedge aclk);
        end
    endtask

    task axi_write_single(
        input [11:0] id,
        input [31:0] addr,
        input [31:0] data_in,
        input [3:0]  strb_in,
        input [1:0]  skew_mode // 0=same cycle, 1=AW first, 2=W first
    );
        begin
            @(posedge aclk);
            awid    <= id;
            awaddr  <= addr;
            awlen   <= 4'd0;
            awburst <= 2'b01;
            wdata   <= data_in;
            wstrb   <= strb_in;
            wlast   <= 1'b1;
            if (skew_mode == 2'd0) begin
                awvalid <= 1'b1;
                wvalid  <= 1'b1;
                @(posedge aclk);
                awvalid <= 1'b0;
                wvalid  <= 1'b0;
            end else if (skew_mode == 2'd1) begin
                awvalid <= 1'b1;
                @(posedge aclk);
                awvalid <= 1'b0;
                @(posedge aclk);
                wvalid  <= 1'b1;
                @(posedge aclk);
                wvalid  <= 1'b0;
            end else begin
                wvalid  <= 1'b1;
                @(posedge aclk);
                wvalid  <= 1'b0;
                @(posedge aclk);
                awvalid <= 1'b1;
                @(posedge aclk);
                awvalid <= 1'b0;
            end
            while (!bvalid) @(posedge aclk);
            if (bid !== id) $fatal(1, "BID mismatch: got %h expected %h", bid, id);
            if (bresp !== 2'b00) $fatal(1, "BRESP error: %b", bresp);
            @(posedge aclk);
        end
    endtask

    reg [31:0] val, val2;

    initial begin
        repeat (3) @(posedge aclk);
        aresetn <= 1'b1;
        repeat (3) @(posedge aclk);

        // 1. Check ID_REG == "PYN1" and default LEDs OFF (CTRL_REG == 0xF0)
        if (leds !== 4'b0000 || rgb_leds !== 6'b000000 || aud_sd !== 1'b0 || m_clk !== 1'b0)
            $fatal(1, "Peripherals not idle-off after reset: leds=%b rgb=%b", leds, rgb_leds);
        axi_read_single(12'h1A3, 32'h4000_0000, val);
        if (val !== 32'h5059_4E31) $fatal(1, "ID_REG mismatch: %h", val);

        // 2. Check free-running COUNT_REG advances
        axi_read_single(12'h055, 32'h4000_000C, val);
        axi_read_single(12'h056, 32'h4000_000C, val2);
        if (val2 <= val) $fatal(1, "COUNT_REG did not increment: %0d -> %0d", val, val2);

        // 3. Test SCRATCH_REG with same-cycle, AW-first, and W-first + WSTRB
        axi_write_single(12'h222, 32'h4000_0010, 32'hDEAD_BEEF, 4'hF, 2'd0);
        axi_read_single(12'h223, 32'h4000_0010, val);
        if (val !== 32'hDEAD_BEEF) $fatal(1, "SCRATCH same-cycle mismatch: %h", val);

        axi_write_single(12'h333, 32'h4000_0010, 32'h0000_CAFE, 4'b0011, 2'd1);
        axi_read_single(12'h334, 32'h4000_0010, val);
        if (val !== 32'hDEAD_CAFE) $fatal(1, "SCRATCH AW-first WSTRB mismatch: %h", val);

        // 4. Test CTRL_REG software LED override (W-first) + STATUS_REG sw/btns readback
        axi_write_single(12'h444, 32'h4000_0004, 32'h0000_00FA, 4'hF, 2'd2);
        #1;
        if (leds !== 4'b1010) $fatal(1, "LED override mismatch: %b", leds);
        axi_read_single(12'h445, 32'h4000_0008, val);
        if (val[9:0] !== {4'b0101, 2'b10, 4'b1010})
            $fatal(1, "STATUS_REG mismatch: %h", val);

        // 5. Test 2-beat INCR burst read (0x00 ID_REG, 0x04 CTRL_REG)
        @(posedge aclk);
        arid    <= 12'h777;
        araddr  <= 32'h4000_0000;
        arlen   <= 4'd1;
        arburst <= 2'b01;
        arvalid <= 1'b1;
        while (!arready) @(posedge aclk);
        @(posedge aclk);
        arvalid <= 1'b0;
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h5059_4E31 || rlast !== 1'b0 || rid !== 12'h777)
            $fatal(1, "Burst beat 0 mismatch: data=%h rlast=%b rid=%h", rdata, rlast, rid);
        @(posedge aclk);
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h0000_00FA || rlast !== 1'b1 || rid !== 12'h777)
            $fatal(1, "Burst beat 1 mismatch: data=%h rlast=%b rid=%h", rdata, rlast, rid);
        @(posedge aclk);

        // 6. Test 2-beat INCR burst write (0x04 CTRL_REG = 0xF5, 0x08 RO ignored) + WRAP read
        @(posedge aclk);
        awid    <= 12'h888;
        awaddr  <= 32'h4000_0004;
        awlen   <= 4'd1;
        awburst <= 2'b01;
        awvalid <= 1'b1;
        wdata   <= 32'h0000_00F5;
        wstrb   <= 4'hF;
        wlast   <= 1'b0;
        wvalid  <= 1'b1;
        @(posedge aclk);
        awvalid <= 1'b0;
        wdata   <= 32'hAAAA_5555;
        wlast   <= 1'b1;
        @(posedge aclk);
        wvalid  <= 1'b0;
        while (!bvalid) @(posedge aclk);
        if (bid !== 12'h888 || bresp !== 2'b00)
            $fatal(1, "Burst write response mismatch: bid=%h bresp=%b", bid, bresp);
        @(posedge aclk);
        if (leds !== 4'b0101) $fatal(1, "Burst write CTRL_REG LED mismatch: %b", leds);

        // 2-beat WRAP burst read starting at 0x04 wraps back to 0x00
        @(posedge aclk);
        arid    <= 12'h889;
        araddr  <= 32'h4000_0004;
        arlen   <= 4'd1;
        arburst <= 2'b10; // WRAP
        arvalid <= 1'b1;
        while (!arready) @(posedge aclk);
        @(posedge aclk);
        arvalid <= 1'b0;
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h0000_00F5 || rlast !== 1'b0 || rresp !== 2'b00)
            $fatal(1, "WRAP beat 0 mismatch: data=%h rlast=%b rresp=%b", rdata, rlast, rresp);
        @(posedge aclk);
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h5059_4E31 || rlast !== 1'b1 || rresp !== 2'b00)
            $fatal(1, "WRAP beat 1 mismatch: data=%h rlast=%b rresp=%b", rdata, rlast, rresp);
        @(posedge aclk);

        // 7. Test out-of-window DECERR (outside 4 KiB 0x4000_0000..0x4000_0FFF)
        @(posedge aclk);
        awid    <= 12'h999;
        awaddr  <= 32'h4000_1004;
        awlen   <= 4'd0;
        awburst <= 2'b01;
        awvalid <= 1'b1;
        wdata   <= 32'h0000_00FF;
        wstrb   <= 4'hF;
        wlast   <= 1'b1;
        wvalid  <= 1'b1;
        @(posedge aclk);
        awvalid <= 1'b0;
        wvalid  <= 1'b0;
        while (!bvalid) @(posedge aclk);
        if (bid !== 12'h999 || bresp !== 2'b11)
            $fatal(1, "Expected DECERR on out-of-window write, got bid=%h bresp=%b", bid, bresp);
        @(posedge aclk);
        if (leds !== 4'b0101) $fatal(1, "Out-of-window write mutated CTRL_REG!");

        @(posedge aclk);
        arid    <= 12'h99A;
        araddr  <= 32'h4000_1000;
        arlen   <= 4'd0;
        arburst <= 2'b01;
        arvalid <= 1'b1;
        while (!arready) @(posedge aclk);
        @(posedge aclk);
        arvalid <= 1'b0;
        while (!rvalid) @(posedge aclk);
        if (rid !== 12'h99A || rresp !== 2'b11 || rlast !== 1'b1)
            $fatal(1, "Expected DECERR on out-of-window read, got rid=%h rresp=%b", rid, rresp);
        @(posedge aclk);

        // 8. Test PL->PS IRQ_F2P: initial quiet state, bounce rejection, debounced edge, W1C, and SW_TRIG
        if (irq !== 1'b0) $fatal(1, "IRQ asserted unexpectedly after reset");
        axi_read_single(12'hA00, 32'h4000_0018, val);
        if (val !== 32'h0000_0000) $fatal(1, "Initial IRQ_STAT non-zero: %h", val);

        // Enable all 7 interrupt sources (SW[1:0], BTN[3:0], SW_TRIG)
        axi_write_single(12'hA01, 32'h4000_0014, 32'h0000_007F, 4'hF, 2'd0);
        if (irq !== 1'b0) $fatal(1, "IRQ asserted with empty IRQ_STAT");

        // Short 2-cycle contact bounce (< DEBOUNCE_CYCLES=4) on btns[1] must be rejected
        btns[1] <= 1'b1;
        repeat (2) @(posedge aclk);
        btns[1] <= 1'b0;
        repeat (8) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "Glitch (< DEBOUNCE_CYCLES) falsely triggered IRQ");

        // Valid sustained press on btns[1] (bit 3 of IRQ_STAT) and toggle on sw[0] (bit 0)
        btns[1] <= 1'b1;
        sw[0]   <= 1'b1;
        repeat (8) @(posedge aclk);
        if (irq !== 1'b1) $fatal(1, "Debounced BTN1 + SW0 edges did not assert IRQ");
        axi_read_single(12'hA02, 32'h4000_0018, val);
        if (val !== 32'h0000_0009) $fatal(1, "Expected IRQ_STAT=0x09 (BTN1|SW0), got %h", val);

        // Partial W1C clear of SW0 (0x01) must leave BTN1 (0x08) pending and keep IRQ high
        axi_write_single(12'hA03, 32'h4000_0018, 32'h0000_0001, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b1) $fatal(1, "IRQ dropped while BTN1 still pending");
        axi_read_single(12'hA04, 32'h4000_0018, val);
        if (val !== 32'h0000_0008) $fatal(1, "Expected IRQ_STAT=0x08 after partial W1C, got %h", val);

        // Clear remaining BTN1 (0x08) -> IRQ must deassert cleanly
        axi_write_single(12'hA05, 32'h4000_0018, 32'h0000_0008, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "IRQ did not deassert after full W1C clear");

        // Software self-test trigger via IRQ_TRIG_REG (bit 6 = 0x40) + mask gating check
        axi_write_single(12'hA06, 32'h4000_001C, 32'h0000_0040, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b1) $fatal(1, "IRQ_TRIG_REG did not assert IRQ");
        axi_write_single(12'hA07, 32'h4000_0014, 32'h0000_0000, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "Disabling IRQ_EN did not gate IRQ line");
        axi_write_single(12'hA08, 32'h4000_0018, 32'h0000_0040, 4'h1, 2'd0);
        axi_read_single(12'hA09, 32'h4000_0018, val);
        if (val !== 32'h0000_0000) $fatal(1, "Expected IRQ_STAT=0 after W1C, got %h", val);

        // 9. Test RGB4/RGB5 8-bit PWM registers (0x20, 0x24): full, zero, and 50% (128/256) duty
        axi_write_single(12'hB01, 32'h4000_0020, 32'h00FF_00FF, 4'h7, 2'd0);
        axi_write_single(12'hB02, 32'h4000_0024, 32'h0000_FF00, 4'h7, 2'd0);
        #1;
        if (rgb_leds !== 6'b010_101)
            $fatal(1, "Expected rgb_leds=010_101 at full/zero duty, got %b", rgb_leds);

        axi_write_single(12'hB03, 32'h4000_0020, 32'h0000_0080, 4'h7, 2'd0);
        begin : pwm_mid_check
            integer k, hi_cnt;
            hi_cnt = 0;
            for (k = 0; k < 4096; k = k + 1) begin
                @(posedge aclk);
                if (rgb_leds[0] === 1'b1) hi_cnt = hi_cnt + 1;
            end
            if (hi_cnt != 2048)
                $fatal(1, "Expected 2048/4096 high cycles at duty=128, got %0d", hi_cnt);
        end

        // 10. Test Audio tone generator (0x28: aud_en=1, mic_en=1, aud_half_div=1) & PDM Mic (0x2C)
        axi_write_single(12'hC01, 32'h4000_0028, 32'h0001_0003, 4'hF, 2'd0);
        begin : aud_pdm_check
            integer k, saw_hi, saw_lo;
            saw_hi = 0;
            saw_lo = 0;
            for (k = 0; k < 400; k = k + 1) begin
                @(posedge aclk);
                if (aud_pwm === 1'b1) saw_hi = 1;
                if (aud_pwm === 1'b0) saw_lo = 1;
            end
            if (aud_sd !== 1'b1 || !saw_hi || !saw_lo)
                $fatal(1, "Audio check failed: aud_sd=%b saw_hi=%0d saw_lo=%0d", aud_sd, saw_hi, saw_lo);
        end
        axi_read_single(12'hC02, 32'h4000_002C, val);
        if (val[31:16] == 16'd0 || val[15:0] != 16'd8)
            $fatal(1, "PDM_MIC_REG unexpected all-ones value (expected seq>=1, ones=8): %h", val);

        // Toggle m_data on every m_clk negedge -> expect 4/8 (50% density)
        begin : pdm_toggle_check
            integer edges;
            for (edges = 0; edges < 20; edges = edges + 1) begin
                @(negedge m_clk);
                m_data <= ~m_data;
            end
        end
        axi_read_single(12'hC03, 32'h4000_002C, val);
        if (val[15:0] != 16'd4)
            $fatal(1, "PDM_MIC_REG unexpected 50%% toggle density (expected 4/8): %h", val);

        $display("PASS: axi_led_ctrl AXI3 + RGB PWM + Audio/PDM + debounce + IRQ_F2P verified");
        $finish;
    end
endmodule

`default_nettype wire
