// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

/*
 * Zynq-7000 M_AXI_GP0 AXI3 32-bit slave register peripheral with PL->PS IRQ
 * Mapped 4 KiB aperture: 0x4000_0000 .. 0x4000_0FFF (outside -> DECERR 2'b11)
 *   0x00 ID_REG         (RO)  : 32'h5059_4E31 ("PYN1")
 *   0x04 CTRL_REG       (RW)  : [3:0] manual LED state, [7:4] per-LED override enable (reset 0xF0: all LEDs off)
 *   0x08 STATUS_REG     (RO)  : {22'b0, btns_deb[3:0], sw_deb[1:0], leds[3:0]}
 *   0x0C COUNT_REG      (RO)  : 32-bit free-running cycle counter on aclk (100 MHz)
 *   0x10 SCRATCH_REG    (RW)  : 32-bit read/write test register (supports WSTRB)
 *   0x14 IRQ_EN_REG     (RW)  : [6:0] IRQ enable ([1:0]=SW, [5:2]=BTN, [6]=SW_TRIG)
 *   0x18 IRQ_STAT_REG   (RW1C): [6:0] latched pending events (write 1 to clear)
 *   0x1C IRQ_TRIG_REG   (WO)  : [6:0] write 1 to inject event into IRQ_STAT_REG
 *   0x20 RGB4_PWM_REG   (RW)  : [23:16] LD4_R, [15:8] LD4_G, [7:0] LD4_B 8-bit PWM duty (24.41 kHz)
 *   0x24 RGB5_PWM_REG   (RW)  : [23:16] LD5_R, [15:8] LD5_G, [7:0] LD5_B 8-bit PWM duty (24.41 kHz)
 *   0x28 AUDIO_CTRL_REG (RW)  : [0] aud_en (AUD_SD), [1] mic_en (M_CLK 2.5 MHz), [31:16] tone half-period div (1.5625 MHz base)
 *   0x2C PDM_MIC_REG    (RO)  : [31:16] 16-bit frame seq, [15:0] 1-density over 4096 PDM clocks (1.6384 ms)
 */
module axi_led_ctrl #(
    parameter integer ID_WIDTH        = 12,
    parameter integer BLINK_BIT       = 26,
    parameter integer DEBOUNCE_CYCLES = 100000,
    parameter integer PDM_WINDOW_BITS = 4096
) (
    input  wire                  aclk,
    input  wire                  aresetn,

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
    output wire                  s_axi_rlast,
    output reg                   s_axi_rvalid,
    input  wire                  s_axi_rready,

    input  wire [1:0]            sw,
    input  wire [3:0]            btns,
    output wire [3:0]            leds,
    output wire [5:0]            rgb_leds,
    output reg                   aud_pwm,
    output wire                  aud_sd,
    output reg                   m_clk,
    input  wire                  m_data,
    output reg                   irq
);
    localparam [1:0] AXI_RESP_OKAY   = 2'b00;
    localparam [1:0] AXI_RESP_DECERR = 2'b11;

    function addr_in_4k_window(input [31:0] addr);
        begin
            addr_in_4k_window = (addr[29:12] == 18'd0);
        end
    endfunction

    function [31:0] axi_next_addr(
        input [31:0] addr,
        input [1:0]  burst,
        input [3:0]  burst_len
    );
        reg [31:0] wrap_mask;
        begin
            wrap_mask = {26'd0, burst_len, 2'b11};
            case (burst)
                2'b00:   axi_next_addr = addr; // FIXED
                2'b10:   axi_next_addr = (addr & ~wrap_mask) | ((addr + 32'd4) & wrap_mask); // WRAP
                default: axi_next_addr = addr + 32'd4; // INCR
            endcase
        end
    endfunction

    // 2-FF input synchronizers + per-channel debounce + edge detector for {btns[3:0], sw[1:0]}
    reg [1:0] sw_meta = 2'b00, sw_sync = 2'b00;
    reg [3:0] btns_meta = 4'b0000, btns_sync = 4'b0000;
    always @(posedge aclk) begin
        if (!aresetn) begin
            sw_meta   <= 2'b00;
            sw_sync   <= 2'b00;
            btns_meta <= 4'b0000;
            btns_sync <= 4'b0000;
        end else begin
            sw_meta   <= sw;
            sw_sync   <= sw_meta;
            btns_meta <= btns;
            btns_sync <= btns_meta;
        end
    end

    localparam integer DEB_TOP = (DEBOUNCE_CYCLES > 1) ? (DEBOUNCE_CYCLES - 1) : 0;
    wire [5:0] raw_in = {btns_sync, sw_sync};
    reg  [5:0] deb_state;
    reg  [5:0] deb_edge;
    reg        deb_init  = 1'b0;
    reg  [1:0] init_wait = 2'd0;

    always @(posedge aclk) begin
        if (!aresetn) begin
            deb_init  <= 1'b0;
            init_wait <= 2'd0;
        end else if (!deb_init) begin
            if (init_wait == 2'd2)
                deb_init <= 1'b1;
            else
                init_wait <= init_wait + 2'd1;
        end
    end

    genvar ch;
    generate
        for (ch = 0; ch < 6; ch = ch + 1) begin : gen_debounce
            reg [19:0] cnt = 20'd0;
            always @(posedge aclk) begin
                if (!aresetn) begin
                    deb_state[ch] <= 1'b0;
                    deb_edge[ch]  <= 1'b0;
                    cnt           <= 20'd0;
                end else if (!deb_init) begin
                    deb_edge[ch] <= 1'b0;
                    cnt          <= 20'd0;
                    if (init_wait == 2'd2)
                        deb_state[ch] <= raw_in[ch];
                end else if (raw_in[ch] == deb_state[ch]) begin
                    cnt          <= 20'd0;
                    deb_edge[ch] <= 1'b0;
                end else if (cnt == DEB_TOP[19:0]) begin
                    deb_state[ch] <= raw_in[ch];
                    cnt           <= 20'd0;
                    deb_edge[ch]  <= 1'b1;
                end else begin
                    cnt          <= cnt + 20'd1;
                    deb_edge[ch] <= 1'b0;
                end
            end
        end
    endgenerate

    wire [1:0] sw_deb   = deb_state[1:0];
    wire [3:0] btns_deb = deb_state[5:2];

    // Free-running counter and registers
    reg [31:0] cycle_count    = 32'd0;
    reg [31:0] ctrl_reg       = 32'h0000_00F0;
    reg [31:0] scratch_reg    = 32'd0;
    reg [23:0] rgb4_pwm_reg   = 24'd0;
    reg [23:0] rgb5_pwm_reg   = 24'd0;
    reg [31:0] audio_ctrl_reg = 32'd0;
    reg [6:0]  irq_en_reg     = 7'd0;
    reg [6:0]  irq_stat_reg   = 7'd0;
    reg [6:0]  w1c_pulse      = 7'd0;
    reg [6:0]  trig_pulse     = 7'd0;

    wire [3:0] hw_leds = {3'b000, cycle_count[BLINK_BIT]};
    genvar g;
    generate
        for (g = 0; g < 4; g = g + 1) begin : gen_leds
            assign leds[g] = ctrl_reg[g + 4] ? ctrl_reg[g] : hw_leds[g];
        end
    endgenerate

    // 6-channel 8-bit PWM for LD4 (B,G,R) and LD5 (B,G,R) at 100 MHz / 4096 = 24.41 kHz
    wire [7:0] pwm_phase = cycle_count[11:4];
    function pwm_out_bit(input [7:0] duty, input [7:0] phase);
        begin
            if (duty == 8'd0)
                pwm_out_bit = 1'b0;
            else if (duty == 8'd255)
                pwm_out_bit = 1'b1;
            else
                pwm_out_bit = (phase < duty);
        end
    endfunction

    assign rgb_leds[0] = pwm_out_bit(rgb4_pwm_reg[7:0],   pwm_phase); // LD4_B
    assign rgb_leds[1] = pwm_out_bit(rgb4_pwm_reg[15:8],  pwm_phase); // LD4_G
    assign rgb_leds[2] = pwm_out_bit(rgb4_pwm_reg[23:16], pwm_phase); // LD4_R
    assign rgb_leds[3] = pwm_out_bit(rgb5_pwm_reg[7:0],   pwm_phase); // LD5_B
    assign rgb_leds[4] = pwm_out_bit(rgb5_pwm_reg[15:8],  pwm_phase); // LD5_G
    assign rgb_leds[5] = pwm_out_bit(rgb5_pwm_reg[23:16], pwm_phase); // LD5_R

    // Audio square-wave/PWM tone generator (prescaled by 64 -> 1.5625 MHz tick)
    wire        aud_en       = audio_ctrl_reg[0];
    wire        mic_en       = audio_ctrl_reg[1];
    wire [15:0] aud_half_div = audio_ctrl_reg[31:16];
    reg  [5:0]  aud_presc    = 6'd0;
    reg  [15:0] aud_div_cnt  = 16'd0;
    assign aud_sd = aud_en;

    always @(posedge aclk) begin
        if (!aresetn || !aud_en || aud_half_div == 16'd0) begin
            aud_presc   <= 6'd0;
            aud_div_cnt <= 16'd0;
            aud_pwm     <= 1'b0;
        end else begin
            aud_presc <= aud_presc + 6'd1;
            if (aud_presc == 6'd63) begin
                if (aud_div_cnt + 16'd1 >= aud_half_div) begin
                    aud_div_cnt <= 16'd0;
                    aud_pwm     <= ~aud_pwm;
                end else begin
                    aud_div_cnt <= aud_div_cnt + 16'd1;
                end
            end
        end
    end

    // Onboard PDM microphone clock (100 MHz / 40 = 2.50 MHz) and 1-density window counter
    reg        m_data_meta = 1'b0, m_data_sync = 1'b0;
    reg  [5:0] pdm_clk_cnt = 6'd0;
    reg [15:0] pdm_bit_cnt = 16'd0;
    reg [15:0] pdm_acc     = 16'd0;
    reg [15:0] pdm_ones    = 16'd0;
    reg [15:0] pdm_seq     = 16'd0;

    always @(posedge aclk) begin
        if (!aresetn) begin
            m_data_meta <= 1'b0;
            m_data_sync <= 1'b0;
        end else begin
            m_data_meta <= m_data;
            m_data_sync <= m_data_meta;
        end
    end

    always @(posedge aclk) begin
        if (!aresetn || !mic_en) begin
            pdm_clk_cnt <= 6'd0;
            m_clk       <= 1'b0;
            pdm_bit_cnt <= 16'd0;
            pdm_acc     <= 16'd0;
            if (!aresetn) begin
                pdm_ones <= 16'd0;
                pdm_seq  <= 16'd0;
            end
        end else begin
            if (pdm_clk_cnt == 6'd19) begin
                pdm_clk_cnt <= 6'd0;
                m_clk       <= ~m_clk;
                if (!m_clk) begin
                    // Rising edge of m_clk: sample synchronized PDM bitstream
                    if (pdm_bit_cnt + 16'd1 >= PDM_WINDOW_BITS[15:0]) begin
                        pdm_ones    <= pdm_acc + {15'd0, m_data_sync};
                        pdm_seq     <= pdm_seq + 16'd1;
                        pdm_bit_cnt <= 16'd0;
                        pdm_acc     <= 16'd0;
                    end else begin
                        pdm_bit_cnt <= pdm_bit_cnt + 16'd1;
                        pdm_acc     <= pdm_acc + {15'd0, m_data_sync};
                    end
                end
            end else begin
                pdm_clk_cnt <= pdm_clk_cnt + 6'd1;
            end
        end
    end

    always @(posedge aclk) begin
        if (!aresetn)
            cycle_count <= 32'd0;
        else
            cycle_count <= cycle_count + 32'd1;
    end

    // AXI3 Write FSM (supports decoupled AW/W arrival, WSTRB, FIXED/INCR/WRAP, 4 KiB decode)
    reg                aw_active   = 1'b0;
    reg [ID_WIDTH-1:0] aw_id_q     = {ID_WIDTH{1'b0}};
    reg [31:0]         aw_addr_q   = 32'd0;
    reg [3:0]          aw_len_q    = 4'd0;
    reg [1:0]          aw_burst_q  = 2'b01;
    reg                aw_err_q    = 1'b0;

    reg                w_buffered  = 1'b0;
    reg [31:0]         w_data_q    = 32'd0;
    reg [3:0]          w_strb_q    = 4'd0;
    reg                w_last_q    = 1'b0;

    wire aw_fire = s_axi_awvalid && s_axi_awready;
    wire w_fire  = s_axi_wvalid  && s_axi_wready;

    task apply_reg_write(
        input [31:0] addr,
        input [31:0] data,
        input [3:0]  strb
    );
        begin
            if (addr_in_4k_window(addr) && addr[11:6] == 6'd0) begin
                case (addr[5:2])
                    4'h1: begin
                        if (strb[0]) ctrl_reg[7:0]   <= data[7:0];
                        if (strb[1]) ctrl_reg[15:8]  <= data[15:8];
                        if (strb[2]) ctrl_reg[23:16] <= data[23:16];
                        if (strb[3]) ctrl_reg[31:24] <= data[31:24];
                    end
                    4'h4: begin
                        if (strb[0]) scratch_reg[7:0]   <= data[7:0];
                        if (strb[1]) scratch_reg[15:8]  <= data[15:8];
                        if (strb[2]) scratch_reg[23:16] <= data[23:16];
                        if (strb[3]) scratch_reg[31:24] <= data[31:24];
                    end
                    4'h5: begin
                        if (strb[0]) irq_en_reg <= data[6:0];
                    end
                    4'h6: begin
                        if (strb[0]) w1c_pulse <= data[6:0];
                    end
                    4'h7: begin
                        if (strb[0]) trig_pulse <= data[6:0];
                    end
                    4'h8: begin
                        if (strb[0]) rgb4_pwm_reg[7:0]   <= data[7:0];
                        if (strb[1]) rgb4_pwm_reg[15:8]  <= data[15:8];
                        if (strb[2]) rgb4_pwm_reg[23:16] <= data[23:16];
                    end
                    4'h9: begin
                        if (strb[0]) rgb5_pwm_reg[7:0]   <= data[7:0];
                        if (strb[1]) rgb5_pwm_reg[15:8]  <= data[15:8];
                        if (strb[2]) rgb5_pwm_reg[23:16] <= data[23:16];
                    end
                    4'hA: begin
                        if (strb[0]) audio_ctrl_reg[7:0]   <= data[7:0];
                        if (strb[1]) audio_ctrl_reg[15:8]  <= data[15:8];
                        if (strb[2]) audio_ctrl_reg[23:16] <= data[23:16];
                        if (strb[3]) audio_ctrl_reg[31:24] <= data[31:24];
                    end
                    default: ;
                endcase
            end
        end
    endtask

    wire [6:0] next_irq_stat = (irq_stat_reg & ~w1c_pulse) | {1'b0, deb_edge} | trig_pulse;

    always @(posedge aclk) begin
        if (!aresetn) begin
            irq_stat_reg <= 7'd0;
            irq          <= 1'b0;
        end else begin
            irq_stat_reg <= next_irq_stat;
            irq          <= |(next_irq_stat & irq_en_reg);
        end
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_awready <= 1'b1;
            s_axi_wready  <= 1'b1;
            s_axi_bvalid  <= 1'b0;
            s_axi_bid     <= {ID_WIDTH{1'b0}};
            s_axi_bresp   <= AXI_RESP_OKAY;
            aw_active      <= 1'b0;
            aw_err_q       <= 1'b0;
            w_buffered     <= 1'b0;
            ctrl_reg       <= 32'h0000_00F0;
            scratch_reg    <= 32'd0;
            rgb4_pwm_reg   <= 24'd0;
            rgb5_pwm_reg   <= 24'd0;
            audio_ctrl_reg <= 32'd0;
            irq_en_reg     <= 7'd0;
            w1c_pulse      <= 7'd0;
            trig_pulse     <= 7'd0;
        end else begin
            w1c_pulse  <= 7'd0;
            trig_pulse <= 7'd0;
            if (s_axi_bvalid && s_axi_bready) begin
                s_axi_bvalid  <= 1'b0;
                s_axi_awready <= 1'b1;
                s_axi_wready  <= 1'b1;
            end

            if (aw_fire && w_fire) begin
                apply_reg_write(s_axi_awaddr, s_axi_wdata, s_axi_wstrb);
                if (s_axi_wlast) begin
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b0;
                    s_axi_bid     <= s_axi_awid;
                    s_axi_bresp   <= addr_in_4k_window(s_axi_awaddr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                    s_axi_bvalid  <= 1'b1;
                end else begin
                    aw_active     <= 1'b1;
                    aw_id_q       <= s_axi_awid;
                    aw_len_q      <= s_axi_awlen;
                    aw_burst_q    <= s_axi_awburst;
                    aw_err_q      <= !addr_in_4k_window(s_axi_awaddr);
                    aw_addr_q     <= axi_next_addr(s_axi_awaddr, s_axi_awburst, s_axi_awlen);
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b1;
                end
            end else if (aw_fire && w_buffered) begin
                apply_reg_write(s_axi_awaddr, w_data_q, w_strb_q);
                w_buffered <= 1'b0;
                if (w_last_q) begin
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b0;
                    s_axi_bid     <= s_axi_awid;
                    s_axi_bresp   <= addr_in_4k_window(s_axi_awaddr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                    s_axi_bvalid  <= 1'b1;
                end else begin
                    aw_active     <= 1'b1;
                    aw_id_q       <= s_axi_awid;
                    aw_len_q      <= s_axi_awlen;
                    aw_burst_q    <= s_axi_awburst;
                    aw_err_q      <= !addr_in_4k_window(s_axi_awaddr);
                    aw_addr_q     <= axi_next_addr(s_axi_awaddr, s_axi_awburst, s_axi_awlen);
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b1;
                end
            end else if (aw_fire) begin
                aw_active     <= 1'b1;
                aw_id_q       <= s_axi_awid;
                aw_addr_q     <= s_axi_awaddr;
                aw_len_q      <= s_axi_awlen;
                aw_burst_q    <= s_axi_awburst;
                aw_err_q      <= 1'b0;
                s_axi_awready <= 1'b0;
            end else if (w_fire && aw_active) begin
                apply_reg_write(aw_addr_q, s_axi_wdata, s_axi_wstrb);
                if (s_axi_wlast) begin
                    aw_active    <= 1'b0;
                    s_axi_wready <= 1'b0;
                    s_axi_bid    <= aw_id_q;
                    s_axi_bresp  <= (aw_err_q || !addr_in_4k_window(aw_addr_q)) ? AXI_RESP_DECERR : AXI_RESP_OKAY;
                    s_axi_bvalid <= 1'b1;
                end else begin
                    aw_err_q  <= aw_err_q || !addr_in_4k_window(aw_addr_q);
                    aw_addr_q <= axi_next_addr(aw_addr_q, aw_burst_q, aw_len_q);
                end
            end else if (w_fire && !aw_active) begin
                w_buffered   <= 1'b1;
                w_data_q     <= s_axi_wdata;
                w_strb_q     <= s_axi_wstrb;
                w_last_q     <= s_axi_wlast;
                s_axi_wready <= 1'b0;
            end
        end
    end

    // AXI3 Read FSM (supports single-beat and FIXED/INCR/WRAP bursts with RID + RLAST + 4 KiB decode)
    reg [3:0]  rd_beats_left = 4'd0;
    reg [3:0]  rd_len_q      = 4'd0;
    reg [31:0] rd_addr_q     = 32'd0;
    reg [1:0]  rd_burst_q    = 2'b01;

    assign s_axi_rlast = (rd_beats_left == 4'd0);

    function [31:0] read_reg_mux(input [31:0] addr);
        begin
            if (!addr_in_4k_window(addr) || addr[11:6] != 6'd0) begin
                read_reg_mux = 32'h0000_0000;
            end else begin
                case (addr[5:2])
                    4'h0: read_reg_mux = 32'h5059_4E31; // "PYN1"
                    4'h1: read_reg_mux = ctrl_reg;
                    4'h2: read_reg_mux = {22'd0, btns_deb, sw_deb, leds};
                    4'h3: read_reg_mux = cycle_count;
                    4'h4: read_reg_mux = scratch_reg;
                    4'h5: read_reg_mux = {25'd0, irq_en_reg};
                    4'h6: read_reg_mux = {25'd0, irq_stat_reg};
                    4'h8: read_reg_mux = {8'd0, rgb4_pwm_reg};
                    4'h9: read_reg_mux = {8'd0, rgb5_pwm_reg};
                    4'hA: read_reg_mux = audio_ctrl_reg;
                    4'hB: read_reg_mux = {pdm_seq, pdm_ones};
                    default: read_reg_mux = 32'h0000_0000;
                endcase
            end
        end
    endfunction

    wire [31:0] next_rd_addr = axi_next_addr(rd_addr_q, rd_burst_q, rd_len_q);

    always @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_arready <= 1'b1;
            s_axi_rvalid  <= 1'b0;
            s_axi_rid     <= {ID_WIDTH{1'b0}};
            s_axi_rdata   <= 32'd0;
            s_axi_rresp   <= AXI_RESP_OKAY;
            rd_beats_left <= 4'd0;
            rd_len_q      <= 4'd0;
            rd_addr_q     <= 32'd0;
            rd_burst_q    <= 2'b01;
        end else begin
            if (s_axi_arvalid && s_axi_arready) begin
                s_axi_arready <= 1'b0;
                s_axi_rid     <= s_axi_arid;
                s_axi_rdata   <= read_reg_mux(s_axi_araddr);
                s_axi_rresp   <= addr_in_4k_window(s_axi_araddr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                s_axi_rvalid  <= 1'b1;
                rd_beats_left <= s_axi_arlen;
                rd_len_q      <= s_axi_arlen;
                rd_addr_q     <= s_axi_araddr;
                rd_burst_q    <= s_axi_arburst;
            end else if (s_axi_rvalid && s_axi_rready) begin
                if (rd_beats_left == 4'd0) begin
                    s_axi_rvalid  <= 1'b0;
                    s_axi_arready <= 1'b1;
                end else begin
                    rd_beats_left <= rd_beats_left - 4'd1;
                    rd_addr_q     <= next_rd_addr;
                    s_axi_rdata   <= read_reg_mux(next_rd_addr);
                    s_axi_rresp   <= addr_in_4k_window(next_rd_addr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                end
            end
        end
    end
endmodule

`default_nettype wire
