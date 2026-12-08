// SPDX-License-Identifier: MIT
/*
 * OpenXC7 DIY SDR Ring DMA + IEEE-1588 PHC peripheral for Zynq-7000:
 *   - M_AXI_GP0 32-bit AXI3 slave (4 KiB window 0x4000_0000..0x4000_0FFF)
 *   - S_AXI_HP0 64-bit AXI3 master streaming 16-beat (128-byte) INCR bursts
 *     into reserved DDR3 ring buffer 0x1C00_0000..0x1DFF_FFFF (32 MiB)
 *   - Hardware address clamp preventing any write outside 0x1C00_0000..0x1DFF_FFFF
 *   - Write-response (BVALID) ordered WR_OFFSET advancement + IRQF2P[1] (SPI 30)
 *   - 64-bit IEEE-1588 PHC nanosecond clock with Q5.27 fractional addend at 65 MHz
 */
`default_nettype none

module sdr_axi_ring #(
    parameter integer ID_WIDTH        = 12,
    parameter integer DEBOUNCE_CYCLES = 65000
) (
    input  wire                  aclk,
    input  wire                  ctrl_aresetn,
    input  wire                  hp0_aresetn,

    // M_AXI_GP0 32-bit AXI3 Slave (control, status, PHC)
    input  wire [ID_WIDTH-1:0]   s_axi_awid,
    input  wire [31:0]           s_axi_awaddr,
    input  wire [3:0]            s_axi_awlen,
    input  wire [1:0]            s_axi_awburst,
    input  wire                  s_axi_awvalid,
    output reg                   s_axi_awready,

    input  wire [31:0]           s_axi_wdata,
    input  wire [3:0]            s_axi_wstrb,
    input  wire                  s_axi_wlast,
    input  wire                  s_axi_wvalid,
    output reg                   s_axi_wready,

    output reg  [ID_WIDTH-1:0]   s_axi_bid,
    output reg  [1:0]            s_axi_bresp,
    output reg                   s_axi_bvalid,
    input  wire                  s_axi_bready,

    input  wire [ID_WIDTH-1:0]   s_axi_arid,
    input  wire [31:0]           s_axi_araddr,
    input  wire [3:0]            s_axi_arlen,
    input  wire [1:0]            s_axi_arburst,
    input  wire                  s_axi_arvalid,
    output reg                   s_axi_arready,

    output reg  [ID_WIDTH-1:0]   s_axi_rid,
    output reg  [31:0]           s_axi_rdata,
    output reg  [1:0]            s_axi_rresp,
    output reg                   s_axi_rlast,
    output reg                   s_axi_rvalid,
    input  wire                  s_axi_rready,

    // S_AXI_HP0 64-bit AXI3 Master (write-only high-throughput IQ DMA)
    output wire [5:0]            m_axi_awid,
    output reg  [31:0]           m_axi_awaddr,
    output wire [3:0]            m_axi_awlen,
    output wire [1:0]            m_axi_awsize,
    output wire [1:0]            m_axi_awburst,
    output wire [1:0]            m_axi_awlock,
    output wire [3:0]            m_axi_awcache,
    output wire [2:0]            m_axi_awprot,
    output wire [3:0]            m_axi_awqos,
    output reg                   m_axi_awvalid,
    input  wire                  m_axi_awready,

    output wire [5:0]            m_axi_wid,
    output wire [63:0]           m_axi_wdata,
    output wire [7:0]            m_axi_wstrb,
    output wire                  m_axi_wlast,
    output reg                   m_axi_wvalid,
    input  wire                  m_axi_wready,

    input  wire [5:0]            m_axi_bid,
    input  wire [1:0]            m_axi_bresp,
    input  wire                  m_axi_bvalid,
    output wire                  m_axi_bready,

    // Board status I/O & interrupt IRQF2P[1]
    input  wire [1:0]            sw,
    input  wire [3:0]            btns,
    output wire [3:0]            leds,
    output reg                   irq
);
    localparam [1:0] AXI_OKAY   = 2'b00;
    localparam [1:0] AXI_DECERR = 2'b11;

    // Constant S_AXI_HP0 64-bit 16-beat (128-byte) INCR burst attributes
    assign m_axi_awid    = 6'd0;
    assign m_axi_awlen   = 4'd15;   // 16 beats * 8 bytes = 128 bytes/burst
    assign m_axi_awsize  = 2'b11;   // 8 bytes/beat (64-bit)
    assign m_axi_awburst = 2'b01;   // INCR
    assign m_axi_awlock  = 2'b00;   // Normal
    assign m_axi_awcache = 4'b0011; // Normal Non-cacheable Bufferable
    assign m_axi_awprot  = 3'b000;  // Secure data access to DDR3
    assign m_axi_awqos   = 4'b0000;
    assign m_axi_wid     = 6'd0;
    assign m_axi_wstrb   = 8'hFF;
    assign m_axi_bready  = 1'b1;

    // 2-FF input synchronizer & debouncer for SW[1:0] and BTN[3:0]
    wire [5:0] raw_in = {btns, sw};
    reg  [5:0] sync_s1  = 6'd0;
    reg  [5:0] sync_s2  = 6'd0;
    reg  [5:0] deb_val  = 6'd0;
    reg        deb_init = 1'b0;
    reg [16:0] deb_cnt [0:5];
    integer di;

    always @(posedge aclk) begin
        if (!ctrl_aresetn) begin
            sync_s1  <= 6'd0;
            sync_s2  <= 6'd0;
            deb_val  <= 6'd0;
            deb_init <= 1'b0;
            for (di = 0; di < 6; di = di + 1)
                deb_cnt[di] <= 17'd0;
        end else begin
            sync_s1 <= raw_in;
            sync_s2 <= sync_s1;
            if (!deb_init) begin
                deb_val  <= sync_s2;
                deb_init <= 1'b1;
            end else begin
                for (di = 0; di < 6; di = di + 1) begin
                    if (sync_s2[di] == deb_val[di]) begin
                        deb_cnt[di] <= 17'd0;
                    end else if (deb_cnt[di] >= DEBOUNCE_CYCLES - 1) begin
                        deb_val[di] <= sync_s2[di];
                        deb_cnt[di] <= 17'd0;
                    end else begin
                        deb_cnt[di] <= deb_cnt[di] + 17'd1;
                    end
                end
            end
        end
    end

    // Control & status registers
    reg        dma_enable      = 1'b0;
    reg        dma_oneshot     = 1'b0;
    reg        soft_reset_req  = 1'b0;
    reg        soft_reset_pend = 1'b0;
    reg [3:0]  led_ctrl        = 4'h0;
    reg [31:0] clk_counter     = 32'd0;
    reg [31:0] ring_base_reg   = 32'h1C00_0000;
    reg [31:0] ring_mask_reg   = 32'h01FF_FF80;
    reg [6:0]  irq_en_reg      = 7'd0;
    reg [6:0]  irq_stat_reg    = 7'd0;
    reg [31:0] target_bursts   = 32'd64;
    reg [31:0] rate_div_reg    = 32'd0;

    // 64-bit IEEE-1588 PHC nanosecond accumulator (Q5.27 @ 65 MHz: 15.38461538 ns = 0x7B13B13B)
    localparam [31:0] DEFAULT_PTP_ADDEND = 32'h7B13_B13B;
    reg [63:0] ptp_ns          = 64'd0;
    reg [26:0] ptp_subns       = 27'd0;
    reg [31:0] ptp_addend      = DEFAULT_PTP_ADDEND;
    reg [31:0] ptp_hi_shadow   = 32'd0;
    reg [31:0] ptp_set_lo      = 32'd0;
    reg        ptp_load_req    = 1'b0;
    reg [31:0] ptp_load_hi     = 32'd0;

    wire [32:0] ptp_sum = {6'd0, ptp_subns} + {1'b0, ptp_addend};

    // S_AXI_HP0 64-bit burst engine state
    localparam [1:0] HP_IDLE    = 2'd0;
    localparam [1:0] HP_BURST   = 2'd1;
    localparam [1:0] HP_WAIT_B  = 2'd2;
    localparam [1:0] HP_PACE    = 2'd3;

    reg [1:0]  hp_state        = HP_IDLE;
    reg [3:0]  beat_idx        = 4'd0;
    reg [31:0] beat_seq        = 32'd0;
    reg [31:0] wr_offset       = 32'd0;
    reg [31:0] burst_count     = 32'd0;
    reg [31:0] stride_count    = 32'd0;
    reg [31:0] pace_cnt        = 32'd0;
    reg        dma_done        = 1'b0;
    reg [1:0]  last_bresp      = 2'b00;
    reg        bresp_err       = 1'b0;
    reg        ev_block_done   = 1'b0;
    reg        ev_dma_err      = 1'b0;

    wire [15:0] iq_i = 16'h5A00 + beat_seq[15:0];
    wire [15:0] iq_q = 16'hA500 ^ beat_seq[15:0];
    assign m_axi_wdata = {iq_i, iq_q, beat_seq};
    assign m_axi_wlast = (beat_idx == 4'd15);

    wire dma_busy = (hp_state != HP_IDLE) || (dma_enable && !(dma_oneshot && dma_done));
    assign leds   = {dma_done, bresp_err, dma_busy, led_ctrl[0]};

    // Hardware-enforced 32 MiB carveout clamp (bits [31:25] hardwired to 7'b0001_110 -> 0x1C00_0000..0x1DFF_FF80)
    wire [31:0] base_off  = ring_base_reg & 32'h01FF_F000;
    wire [31:0] safe_base = 32'h1C00_0000 | base_off;
    wire [31:0] safe_mask = ring_mask_reg & 32'h01FF_FF80;
    wire [31:0] clamped_awaddr = 32'h1C00_0000 | ((base_off + (wr_offset & safe_mask)) & 32'h01FF_FF80);

    always @(posedge aclk) begin
        ev_block_done <= 1'b0;
        ev_dma_err    <= 1'b0;
        if (soft_reset_req)
            soft_reset_pend <= 1'b1;

        if (!ctrl_aresetn || !hp0_aresetn) begin
            hp_state        <= HP_IDLE;
            soft_reset_pend <= 1'b0;
            m_axi_awvalid   <= 1'b0;
            m_axi_awaddr    <= 32'h1C00_0000;
            m_axi_wvalid    <= 1'b0;
            beat_idx        <= 4'd0;
            beat_seq        <= 32'd0;
            wr_offset       <= 32'd0;
            burst_count     <= 32'd0;
            stride_count    <= 32'd0;
            pace_cnt        <= 32'd0;
            dma_done        <= 1'b0;
            last_bresp      <= 2'b00;
            bresp_err       <= 1'b0;
        end else begin
            case (hp_state)
                HP_IDLE: begin
                    if (soft_reset_req || soft_reset_pend) begin
                        soft_reset_pend <= 1'b0;
                        beat_idx        <= 4'd0;
                        beat_seq        <= 32'd0;
                        wr_offset       <= 32'd0;
                        burst_count     <= 32'd0;
                        stride_count    <= 32'd0;
                        pace_cnt        <= 32'd0;
                        dma_done        <= 1'b0;
                        last_bresp      <= 2'b00;
                        bresp_err       <= 1'b0;
                    end else if (dma_enable && !(dma_oneshot && dma_done)) begin
                        m_axi_awaddr  <= clamped_awaddr;
                        m_axi_awvalid <= 1'b1;
                        m_axi_wvalid  <= 1'b1;
                        beat_idx      <= 4'd0;
                        hp_state      <= HP_BURST;
                    end
                end

                HP_BURST: begin
                    if (m_axi_awvalid && m_axi_awready)
                        m_axi_awvalid <= 1'b0;

                    if (m_axi_wvalid && m_axi_wready) begin
                        beat_seq <= beat_seq + 32'd1;
                        if (beat_idx == 4'd15) begin
                            m_axi_wvalid <= 1'b0;
                            hp_state     <= HP_WAIT_B;
                        end else begin
                            beat_idx <= beat_idx + 4'd1;
                        end
                    end
                end

                HP_WAIT_B: begin
                    if (m_axi_awvalid && m_axi_awready)
                        m_axi_awvalid <= 1'b0;

                    if (m_axi_bvalid && !m_axi_awvalid) begin
                        last_bresp  <= m_axi_bresp;
                        wr_offset   <= (wr_offset + 32'd128) & safe_mask;
                        burst_count <= burst_count + 32'd1;
                        if (m_axi_bresp != 2'b00) begin
                            bresp_err  <= 1'b1;
                            ev_dma_err <= 1'b1;
                        end

                        if (dma_oneshot && (burst_count + 32'd1 >= target_bursts)) begin
                            dma_done      <= 1'b1;
                            stride_count  <= 32'd0;
                            ev_block_done <= 1'b1;
                            hp_state      <= HP_IDLE;
                        end else begin
                            if (target_bursts <= 32'd1 || (stride_count + 32'd1 >= target_bursts)) begin
                                stride_count  <= 32'd0;
                                ev_block_done <= 1'b1;
                            end else begin
                                stride_count <= stride_count + 32'd1;
                            end

                            if (rate_div_reg != 32'd0) begin
                                pace_cnt <= rate_div_reg;
                                hp_state <= HP_PACE;
                            end else begin
                                hp_state <= HP_IDLE;
                            end
                        end
                    end
                end

                HP_PACE: begin
                    if (!dma_enable || pace_cnt <= 32'd1) begin
                        pace_cnt <= 32'd0;
                        hp_state <= HP_IDLE;
                    end else begin
                        pace_cnt <= pace_cnt - 32'd1;
                    end
                end
            endcase
        end
    end

    // M_AXI_GP0 AXI3 Slave write/read FSM + PHC update
    reg                  aw_captured = 1'b0;
    reg [ID_WIDTH-1:0]   aw_id_q     = {ID_WIDTH{1'b0}};
    reg [31:0]           aw_addr_q   = 32'd0;
    reg [1:0]            aw_burst_q  = 2'b01;

    reg                  r_active    = 1'b0;
    reg [3:0]            r_beats_rem = 4'd0;
    reg [31:0]           r_addr_q    = 32'd0;
    reg [1:0]            r_burst_q   = 2'b01;
    reg [3:0]            r_len_q     = 4'd0;

    wire [31:0] r_wrap_mask = {26'd0, r_len_q, 2'b00};

    function [31:0] apply_wstrb(
        input [31:0] cur_val,
        input [31:0] new_val,
        input [3:0]  strb
    );
        begin
            apply_wstrb[ 7: 0] = strb[0] ? new_val[ 7: 0] : cur_val[ 7: 0];
            apply_wstrb[15: 8] = strb[1] ? new_val[15: 8] : cur_val[15: 8];
            apply_wstrb[23:16] = strb[2] ? new_val[23:16] : cur_val[23:16];
            apply_wstrb[31:24] = strb[3] ? new_val[31:24] : cur_val[31:24];
        end
    endfunction

    function [31:0] read_reg_mux(input [3:0] word_idx);
        begin
            case (word_idx)
                4'h0: read_reg_mux = 32'h5344_5231; // "SDR1"
                4'h1: read_reg_mux = {24'd0, led_ctrl, 2'b00, dma_oneshot, dma_enable};
                4'h2: read_reg_mux = {16'd0, deb_val[5:2], 2'b00, deb_val[1:0],
                                      3'b000, bresp_err, last_bresp, dma_done, dma_busy};
                4'h3: read_reg_mux = clk_counter;
                4'h4: read_reg_mux = safe_base;
                4'h5: read_reg_mux = safe_mask;
                4'h6: read_reg_mux = {25'd0, irq_en_reg};
                4'h7: read_reg_mux = {25'd0, irq_stat_reg};
                4'h8: read_reg_mux = 32'd0;
                4'h9: read_reg_mux = target_bursts;
                4'hA: read_reg_mux = wr_offset;
                4'hB: read_reg_mux = burst_count;
                4'hC: read_reg_mux = rate_div_reg;
                4'hD: read_reg_mux = ptp_ns[31:0];
                4'hE: read_reg_mux = ptp_hi_shadow;
                4'hF: read_reg_mux = ptp_addend;
                default: read_reg_mux = 32'd0;
            endcase
        end
    endfunction

    wire [31:0] w_eff_addr = s_axi_awvalid && s_axi_awready ? s_axi_awaddr : aw_addr_q;
    wire [1:0]  w_eff_brst = s_axi_awvalid && s_axi_awready ? s_axi_awburst : aw_burst_q;
    wire        w_in_range = (w_eff_addr[31:12] == 20'h40000);
    wire        r_in_range = (s_axi_araddr[31:12] == 20'h40000);
    wire        r_nxt_ok   = (r_addr_q[31:12] == 20'h40000);

    wire [31:0] r_next_addr =
        (r_burst_q == 2'b00) ? r_addr_q :
        (r_burst_q == 2'b10) ? ((r_addr_q & ~r_wrap_mask) | ((r_addr_q + 32'd4) & r_wrap_mask)) :
                               (r_addr_q + 32'd4);

    reg [6:0] next_irq_stat;

    always @(posedge aclk) begin
        soft_reset_req <= 1'b0;
        ptp_load_req   <= 1'b0;

        if (!ctrl_aresetn) begin
            clk_counter    <= 32'd0;
            dma_enable     <= 1'b0;
            dma_oneshot    <= 1'b0;
            led_ctrl       <= 4'h0;
            ring_base_reg  <= 32'h1C00_0000;
            ring_mask_reg  <= 32'h01FF_FF80;
            irq_en_reg     <= 7'd0;
            irq_stat_reg   <= 7'd0;
            target_bursts  <= 32'd64;
            rate_div_reg   <= 32'd0;
            ptp_ns         <= 64'd0;
            ptp_subns      <= 27'd0;
            ptp_addend     <= DEFAULT_PTP_ADDEND;
            ptp_hi_shadow  <= 32'd0;
            ptp_set_lo     <= 32'd0;
            irq            <= 1'b0;

            aw_captured    <= 1'b0;
            s_axi_awready  <= 1'b1;
            s_axi_wready   <= 1'b0;
            s_axi_bvalid   <= 1'b0;
            s_axi_bresp    <= AXI_OKAY;
            s_axi_bid      <= {ID_WIDTH{1'b0}};

            r_active       <= 1'b0;
            s_axi_arready  <= 1'b1;
            s_axi_rvalid   <= 1'b0;
            s_axi_rlast    <= 1'b0;
            s_axi_rresp    <= AXI_OKAY;
            s_axi_rdata    <= 32'd0;
            s_axi_rid      <= {ID_WIDTH{1'b0}};
        end else begin
            clk_counter <= clk_counter + 32'd1;

            if (ptp_load_req) begin
                ptp_ns    <= {ptp_load_hi, ptp_set_lo};
                ptp_subns <= 27'd0;
            end else begin
                ptp_subns <= ptp_sum[26:0];
                ptp_ns    <= ptp_ns + {58'd0, ptp_sum[32:27]};
            end

            next_irq_stat = irq_stat_reg;

            if (s_axi_awvalid && s_axi_awready) begin
                aw_captured   <= 1'b1;
                aw_id_q       <= s_axi_awid;
                aw_addr_q     <= s_axi_awaddr;
                aw_burst_q    <= s_axi_awburst;
                s_axi_awready <= 1'b0;
                s_axi_wready  <= 1'b1;
            end

            if (s_axi_wvalid && s_axi_wready) begin
                if (w_in_range) begin
                    case (w_eff_addr[5:2])
                        4'h1: begin
                            if (s_axi_wstrb[0]) begin
                                dma_enable  <= s_axi_wdata[0];
                                dma_oneshot <= s_axi_wdata[1];
                                if (s_axi_wdata[2] && !s_axi_wdata[0])
                                    soft_reset_req <= 1'b1;
                                led_ctrl    <= s_axi_wdata[7:4];
                            end
                        end
                        4'h4: ring_base_reg <= apply_wstrb(ring_base_reg, s_axi_wdata, s_axi_wstrb);
                        4'h5: ring_mask_reg <= apply_wstrb(ring_mask_reg, s_axi_wdata, s_axi_wstrb);
                        4'h6: if (s_axi_wstrb[0]) irq_en_reg <= s_axi_wdata[6:0];
                        4'h7: if (s_axi_wstrb[0]) next_irq_stat = next_irq_stat & ~s_axi_wdata[6:0];
                        4'h8: if (s_axi_wstrb[0]) next_irq_stat = next_irq_stat | s_axi_wdata[6:0];
                        4'h9: target_bursts <= apply_wstrb(target_bursts, s_axi_wdata, s_axi_wstrb);
                        4'hC: rate_div_reg  <= apply_wstrb(rate_div_reg, s_axi_wdata, s_axi_wstrb);
                        4'hD: ptp_set_lo    <= apply_wstrb(ptp_set_lo, s_axi_wdata, s_axi_wstrb);
                        4'hE: begin
                            if (&s_axi_wstrb) begin
                                ptp_load_hi  <= s_axi_wdata;
                                ptp_load_req <= 1'b1;
                            end
                        end
                        4'hF: ptp_addend    <= apply_wstrb(ptp_addend, s_axi_wdata, s_axi_wstrb);
                        default: ;
                    endcase
                end

                if (w_eff_brst != 2'b00)
                    aw_addr_q <= w_eff_addr + 32'd4;

                if (s_axi_wlast) begin
                    s_axi_wready <= 1'b0;
                    aw_captured  <= 1'b0;
                    s_axi_bid    <= (s_axi_awvalid && s_axi_awready) ? s_axi_awid : aw_id_q;
                    s_axi_bresp  <= w_in_range ? AXI_OKAY : AXI_DECERR;
                    s_axi_bvalid <= 1'b1;
                end
            end

            if (s_axi_bvalid && s_axi_bready) begin
                s_axi_bvalid  <= 1'b0;
                s_axi_awready <= 1'b1;
            end

            next_irq_stat = next_irq_stat | {5'd0, ev_dma_err, ev_block_done};
            irq_stat_reg <= next_irq_stat;
            irq          <= |(next_irq_stat & irq_en_reg);

            // AXI3 Read channel (atomic latch of ptp_hi_shadow when reading 0x34)
            if (s_axi_arvalid && s_axi_arready) begin
                s_axi_arready <= 1'b0;
                s_axi_rid     <= s_axi_arid;
                s_axi_rdata   <= r_in_range ? read_reg_mux(s_axi_araddr[5:2]) : 32'd0;
                if (r_in_range && s_axi_araddr[5:2] == 4'hD)
                    ptp_hi_shadow <= ptp_ns[63:32];
                s_axi_rresp   <= r_in_range ? AXI_OKAY : AXI_DECERR;
                s_axi_rlast   <= (s_axi_arlen == 4'd0);
                s_axi_rvalid  <= 1'b1;
                r_len_q       <= s_axi_arlen;
                r_burst_q     <= s_axi_arburst;
                r_beats_rem   <= s_axi_arlen;
                r_addr_q      <= (s_axi_arburst == 2'b00) ? s_axi_araddr : (s_axi_araddr + 32'd4);
                r_active      <= (s_axi_arlen != 4'd0);
            end else if (s_axi_rvalid && s_axi_rready) begin
                if (r_active) begin
                    s_axi_rdata <= r_nxt_ok ? read_reg_mux(r_addr_q[5:2]) : 32'd0;
                    if (r_nxt_ok && r_addr_q[5:2] == 4'hD)
                        ptp_hi_shadow <= ptp_ns[63:32];
                    s_axi_rresp <= r_nxt_ok ? AXI_OKAY : AXI_DECERR;
                    s_axi_rlast <= (r_beats_rem == 4'd1);
                    r_addr_q    <= r_next_addr;
                    r_beats_rem <= r_beats_rem - 4'd1;
                    if (r_beats_rem == 4'd1)
                        r_active <= 1'b0;
                end else begin
                    s_axi_rvalid  <= 1'b0;
                    s_axi_rlast   <= 1'b0;
                    s_axi_arready <= 1'b1;
                end
            end
        end
    end
endmodule

`default_nettype wire
