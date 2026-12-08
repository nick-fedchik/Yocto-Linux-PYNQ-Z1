// SPDX-License-Identifier: MIT
/*
 * Top-level OpenXC7 DIY SDR FPGA design for Digilent PYNQ-Z1:
 *   - Excludes ck_a[5:0] (Y11, Y12, W11, V11, T5, U10) and Bank 35 VAUX pairs
 *     so Arduino A0..A5 feed unshunted analog signals into PS-XADC (VAUX1/9/6/15/5/13)
 *   - Frees PMOD JA[7:0] and PMOD JB[7:0] for 12-bit 65 MSPS AD9226 parallel bus
 *   - Routes EMIO SPI0, I2C0, I2C1, UART1, CK_IO2..13, CK_IO26..42, CRYPTO_SDA
 *   - Clocks sdr_axi_ring from FCLKCLK[1] (65 MHz), drives S_AXI_HP0 (64-bit)
 *     and IRQF2P[1] (GIC SPI 30), and explicitly binds all 325 PS7 inputs.
 */
`default_nettype none

module sdr_main (
    input  wire [1:0]  sw,
    input  wire [3:0]  btns,
    output wire [3:0]  leds,
    input  wire        ck_uart_rx,
    output wire        ck_uart_tx,
    inout  wire [11:0] ck_io_low,
    inout  wire [16:0] ck_io_high,
    inout  wire        crypto_sda,
    inout  wire        ck_sck,
    inout  wire        ck_mosi,
    inout  wire        ck_miso,
    inout  wire        ck_ss,
    inout  wire        ck_scl,
    inout  wire        ck_sda,
    inout  wire        hdmi_tx_scl,
    inout  wire        hdmi_tx_sda
);
    wire [3:0] fclk_unbuf;
    wire [3:0] fclk_resetn;
    wire       sdr_clk;

    // FCLKCLK[1] = 65.000000 MHz (ARMPLL 1300 MHz / 20 configured by pynq-sdr-ring.ko)
    BUFG fclk1_bufg (
        .I(fclk_unbuf[1]),
        .O(sdr_clk)
    );

    wire        gp0_aresetn;
    wire [11:0] gp0_awid;
    wire [31:0] gp0_awaddr;
    wire [3:0]  gp0_awlen;
    wire [1:0]  gp0_awburst;
    wire        gp0_awvalid;
    wire        gp0_awready;

    wire [31:0] gp0_wdata;
    wire [3:0]  gp0_wstrb;
    wire        gp0_wlast;
    wire        gp0_wvalid;
    wire        gp0_wready;

    wire [11:0] gp0_bid;
    wire [1:0]  gp0_bresp;
    wire        gp0_bvalid;
    wire        gp0_bready;

    wire [11:0] gp0_arid;
    wire [31:0] gp0_araddr;
    wire [3:0]  gp0_arlen;
    wire [1:0]  gp0_arburst;
    wire        gp0_arvalid;
    wire        gp0_arready;

    wire [11:0] gp0_rid;
    wire [31:0] gp0_rdata;
    wire [1:0]  gp0_rresp;
    wire        gp0_rlast;
    wire        gp0_rvalid;
    wire        gp0_rready;

    wire        hp0_aresetn;
    wire [5:0]  hp0_awid;
    wire [31:0] hp0_awaddr;
    wire [3:0]  hp0_awlen;
    wire [1:0]  hp0_awsize;
    wire [1:0]  hp0_awburst;
    wire [1:0]  hp0_awlock;
    wire [3:0]  hp0_awcache;
    wire [2:0]  hp0_awprot;
    wire [3:0]  hp0_awqos;
    wire        hp0_awvalid;
    wire        hp0_awready;

    wire [5:0]  hp0_wid;
    wire [63:0] hp0_wdata;
    wire [7:0]  hp0_wstrb;
    wire        hp0_wlast;
    wire        hp0_wvalid;
    wire        hp0_wready;

    wire [5:0]  hp0_bid;
    wire [1:0]  hp0_bresp;
    wire        hp0_bvalid;
    wire        hp0_bready;

    wire        sdr_irq_f2p1;

    // Synchronize resets to sdr_clk (FCLK1 = 65 MHz)
    reg [1:0] ctrl_rstn_sync = 2'b00;
    wire raw_ctrl_rstn = fclk_resetn[1] & gp0_aresetn;
    always @(posedge sdr_clk or negedge raw_ctrl_rstn) begin
        if (!raw_ctrl_rstn)
            ctrl_rstn_sync <= 2'b00;
        else
            ctrl_rstn_sync <= {ctrl_rstn_sync[0], 1'b1};
    end

    reg [1:0] hp0_rstn_sync = 2'b00;
    wire raw_hp0_rstn = fclk_resetn[1] & hp0_aresetn;
    always @(posedge sdr_clk or negedge raw_hp0_rstn) begin
        if (!raw_hp0_rstn)
            hp0_rstn_sync <= 2'b00;
        else
            hp0_rstn_sync <= {hp0_rstn_sync[0], 1'b1};
    end

    sdr_axi_ring #(
        .ID_WIDTH(12),
        .DEBOUNCE_CYCLES(65000)
    ) u_sdr_axi_ring (
        .aclk(sdr_clk),
        .ctrl_aresetn(ctrl_rstn_sync[1]),
        .hp0_aresetn(hp0_rstn_sync[1]),

        .s_axi_awid(gp0_awid),
        .s_axi_awaddr(gp0_awaddr),
        .s_axi_awlen(gp0_awlen),
        .s_axi_awburst(gp0_awburst),
        .s_axi_awvalid(gp0_awvalid),
        .s_axi_awready(gp0_awready),

        .s_axi_wdata(gp0_wdata),
        .s_axi_wstrb(gp0_wstrb),
        .s_axi_wlast(gp0_wlast),
        .s_axi_wvalid(gp0_wvalid),
        .s_axi_wready(gp0_wready),

        .s_axi_bid(gp0_bid),
        .s_axi_bresp(gp0_bresp),
        .s_axi_bvalid(gp0_bvalid),
        .s_axi_bready(gp0_bready),

        .s_axi_arid(gp0_arid),
        .s_axi_araddr(gp0_araddr),
        .s_axi_arlen(gp0_arlen),
        .s_axi_arburst(gp0_arburst),
        .s_axi_arvalid(gp0_arvalid),
        .s_axi_arready(gp0_arready),

        .s_axi_rid(gp0_rid),
        .s_axi_rdata(gp0_rdata),
        .s_axi_rresp(gp0_rresp),
        .s_axi_rlast(gp0_rlast),
        .s_axi_rvalid(gp0_rvalid),
        .s_axi_rready(gp0_rready),

        .m_axi_awid(hp0_awid),
        .m_axi_awaddr(hp0_awaddr),
        .m_axi_awlen(hp0_awlen),
        .m_axi_awsize(hp0_awsize),
        .m_axi_awburst(hp0_awburst),
        .m_axi_awlock(hp0_awlock),
        .m_axi_awcache(hp0_awcache),
        .m_axi_awprot(hp0_awprot),
        .m_axi_awqos(hp0_awqos),
        .m_axi_awvalid(hp0_awvalid),
        .m_axi_awready(hp0_awready),

        .m_axi_wid(hp0_wid),
        .m_axi_wdata(hp0_wdata),
        .m_axi_wstrb(hp0_wstrb),
        .m_axi_wlast(hp0_wlast),
        .m_axi_wvalid(hp0_wvalid),
        .m_axi_wready(hp0_wready),

        .m_axi_bid(hp0_bid),
        .m_axi_bresp(hp0_bresp),
        .m_axi_bvalid(hp0_bvalid),
        .m_axi_bready(hp0_bready),

        .sw(sw),
        .btns(btns),
        .leds(leds),
        .irq(sdr_irq_f2p1)
    );

    /*
     * EMIO GPIO alignment preserving base DTS gpio-line-names indices:
     *   EMIO[15:0]  (JA0..7, JB0..7) : freed for AD9226 12-bit ADC bus (tied 0)
     *   EMIO[27:16] (CK_IO2..13)     : active IOBUFs
     *   EMIO[33:28] (CK_A0..5)       : freed so Bank 13 digital pads do NOT shunt Bank 35 VAUX!
     *   EMIO[50:34] (CK_IO26..42)    : active IOBUFs
     *   EMIO[51]    (CRYPTO_SDA)     : active IOBUF
     */
    wire [63:0] emio_gpio_o;
    wire [63:0] emio_gpio_tn;
    wire [11:0] emio_ck_low_i;
    wire [16:0] emio_ck_high_i;
    wire        emio_crypto_i;
    wire [63:0] emio_gpio_i = {
        12'b0,
        emio_crypto_i,
        emio_ck_high_i,
        6'b0,
        emio_ck_low_i,
        16'b0
    };

    genvar gi;
    generate
        for (gi = 0; gi < 12; gi = gi + 1) begin : gen_ck_low
            IOBUF u_iobuf_ck_low (
                .I(emio_gpio_o[16 + gi]),
                .O(emio_ck_low_i[gi]),
                .T(~emio_gpio_tn[16 + gi]),
                .IO(ck_io_low[gi])
            );
        end
        for (gi = 0; gi < 17; gi = gi + 1) begin : gen_ck_high
            IOBUF u_iobuf_ck_high (
                .I(emio_gpio_o[34 + gi]),
                .O(emio_ck_high_i[gi]),
                .T(~emio_gpio_tn[34 + gi]),
                .IO(ck_io_high[gi])
            );
        end
    endgenerate
    IOBUF u_iobuf_crypto (
        .I(emio_gpio_o[51]),
        .O(emio_crypto_i),
        .T(~emio_gpio_tn[51]),
        .IO(crypto_sda)
    );

    wire i2c0_sclo, i2c0_scltn, i2c0_scli;
    wire i2c0_sdao, i2c0_sdatn, i2c0_sdai;
    IOBUF u_iobuf_i2c0_scl (.I(i2c0_sclo), .O(i2c0_scli), .T(~i2c0_scltn), .IO(ck_scl));
    IOBUF u_iobuf_i2c0_sda (.I(i2c0_sdao), .O(i2c0_sdai), .T(~i2c0_sdatn), .IO(ck_sda));

    wire i2c1_sclo, i2c1_scltn, i2c1_scli;
    wire i2c1_sdao, i2c1_sdatn, i2c1_sdai;
    IOBUF u_iobuf_i2c1_scl (.I(i2c1_sclo), .O(i2c1_scli), .T(~i2c1_scltn), .IO(hdmi_tx_scl));
    IOBUF u_iobuf_i2c1_sda (.I(i2c1_sdao), .O(i2c1_sdai), .T(~i2c1_sdatn), .IO(hdmi_tx_sda));

    wire        spi0_sclko, spi0_sclktn, spi0_sclki;
    wire        spi0_mo,    spi0_motn,   spi0_si;
    wire        spi0_so,    spi0_stn,    spi0_mi;
    wire [2:0]  spi0_sson;
    wire        spi0_ssntn;
    wire        spi0_ss_unused;
    IOBUF u_iobuf_spi0_sck  (.I(spi0_sclko),   .O(spi0_sclki),     .T(~spi0_sclktn), .IO(ck_sck));
    IOBUF u_iobuf_spi0_mosi (.I(spi0_mo),      .O(spi0_si),        .T(~spi0_motn),   .IO(ck_mosi));
    IOBUF u_iobuf_spi0_miso (.I(spi0_so),      .O(spi0_mi),        .T(~spi0_stn),    .IO(ck_miso));
    IOBUF u_iobuf_spi0_ss0  (.I(spi0_sson[0]), .O(spi0_ss_unused), .T(~spi0_ssntn),  .IO(ck_ss));

    /*
     * Hard Zynq-7000 PS7 macro with all 325 inputs explicitly bound:
     *   - MAXIGP0 clocked by sdr_clk (FCLK1 = 65 MHz)
     *   - SAXIHP0 clocked by sdr_clk (FCLK1 = 65 MHz, 64-bit write bursts)
     *   - IRQF2P = {18'b0, sdr_irq_f2p1, 1'b0} -> IRQF2P[1] = GIC SPI 30 (ID 62)
     */
    (* keep *) PS7 ps7_i (
        .FCLKCLK(fclk_unbuf),
        .FCLKRESETN(fclk_resetn),

        // M_AXI_GP0
        .MAXIGP0ARESETN(gp0_aresetn),
        .MAXIGP0AWID(gp0_awid),
        .MAXIGP0AWADDR(gp0_awaddr),
        .MAXIGP0AWLEN(gp0_awlen),
        .MAXIGP0AWBURST(gp0_awburst),
        .MAXIGP0AWVALID(gp0_awvalid),
        .MAXIGP0WDATA(gp0_wdata),
        .MAXIGP0WSTRB(gp0_wstrb),
        .MAXIGP0WLAST(gp0_wlast),
        .MAXIGP0WVALID(gp0_wvalid),
        .MAXIGP0BREADY(gp0_bready),
        .MAXIGP0ARID(gp0_arid),
        .MAXIGP0ARADDR(gp0_araddr),
        .MAXIGP0ARLEN(gp0_arlen),
        .MAXIGP0ARBURST(gp0_arburst),
        .MAXIGP0ARVALID(gp0_arvalid),
        .MAXIGP0RREADY(gp0_rready),
        .MAXIGP0ACLK(sdr_clk),
        .MAXIGP0AWREADY(gp0_awready),
        .MAXIGP0WREADY(gp0_wready),
        .MAXIGP0BID(gp0_bid),
        .MAXIGP0BRESP(gp0_bresp),
        .MAXIGP0BVALID(gp0_bvalid),
        .MAXIGP0ARREADY(gp0_arready),
        .MAXIGP0RID(gp0_rid),
        .MAXIGP0RDATA(gp0_rdata),
        .MAXIGP0RRESP(gp0_rresp),
        .MAXIGP0RLAST(gp0_rlast),
        .MAXIGP0RVALID(gp0_rvalid),

        // S_AXI_HP0 (64-bit IQ ring DMA master -> PS DDR3 @ 0x1C00_0000)
        .SAXIHP0ACLK(sdr_clk),
        .SAXIHP0ARESETN(hp0_aresetn),
        .SAXIHP0AWID(hp0_awid),
        .SAXIHP0AWADDR(hp0_awaddr),
        .SAXIHP0AWLEN(hp0_awlen),
        .SAXIHP0AWSIZE(hp0_awsize),
        .SAXIHP0AWBURST(hp0_awburst),
        .SAXIHP0AWLOCK(hp0_awlock),
        .SAXIHP0AWCACHE(hp0_awcache),
        .SAXIHP0AWPROT(hp0_awprot),
        .SAXIHP0AWQOS(hp0_awqos),
        .SAXIHP0AWVALID(hp0_awvalid),
        .SAXIHP0AWREADY(hp0_awready),
        .SAXIHP0WID(hp0_wid),
        .SAXIHP0WDATA(hp0_wdata),
        .SAXIHP0WSTRB(hp0_wstrb),
        .SAXIHP0WLAST(hp0_wlast),
        .SAXIHP0WVALID(hp0_wvalid),
        .SAXIHP0WREADY(hp0_wready),
        .SAXIHP0BID(hp0_bid),
        .SAXIHP0BRESP(hp0_bresp),
        .SAXIHP0BVALID(hp0_bvalid),
        .SAXIHP0BREADY(hp0_bready),
        .SAXIHP0ARADDR(32'b0),
        .SAXIHP0ARBURST(2'b0),
        .SAXIHP0ARCACHE(4'b0),
        .SAXIHP0ARID(6'b0),
        .SAXIHP0ARLEN(4'b0),
        .SAXIHP0ARLOCK(2'b0),
        .SAXIHP0ARPROT(3'b0),
        .SAXIHP0ARQOS(4'b0),
        .SAXIHP0ARSIZE(2'b0),
        .SAXIHP0ARVALID(1'b0),
        .SAXIHP0RDISSUECAP1EN(1'b0),
        .SAXIHP0RREADY(1'b0),
        .SAXIHP0WRISSUECAP1EN(1'b0),

        // Explicit zero tie-offs on all remaining PS7 inputs (325/325 bound)
        .DDRARB(4'b0),
        .DMA0ACLK(1'b0),
        .DMA0DAREADY(1'b0),
        .DMA0DRLAST(1'b0),
        .DMA0DRTYPE(2'b0),
        .DMA0DRVALID(1'b0),
        .DMA1ACLK(1'b0),
        .DMA1DAREADY(1'b0),
        .DMA1DRLAST(1'b0),
        .DMA1DRTYPE(2'b0),
        .DMA1DRVALID(1'b0),
        .DMA2ACLK(1'b0),
        .DMA2DAREADY(1'b0),
        .DMA2DRLAST(1'b0),
        .DMA2DRTYPE(2'b0),
        .DMA2DRVALID(1'b0),
        .DMA3ACLK(1'b0),
        .DMA3DAREADY(1'b0),
        .DMA3DRLAST(1'b0),
        .DMA3DRTYPE(2'b0),
        .DMA3DRVALID(1'b0),
        .EMIOCAN0PHYRX(1'b0),
        .EMIOCAN1PHYRX(1'b0),
        .EMIOENET0EXTINTIN(1'b0),
        .EMIOENET0GMIICOL(1'b0),
        .EMIOENET0GMIICRS(1'b0),
        .EMIOENET0GMIIRXCLK(1'b0),
        .EMIOENET0GMIIRXD(8'b0),
        .EMIOENET0GMIIRXDV(1'b0),
        .EMIOENET0GMIIRXER(1'b0),
        .EMIOENET0GMIITXCLK(1'b0),
        .EMIOENET0MDIOI(1'b0),
        .EMIOENET1EXTINTIN(1'b0),
        .EMIOENET1GMIICOL(1'b0),
        .EMIOENET1GMIICRS(1'b0),
        .EMIOENET1GMIIRXCLK(1'b0),
        .EMIOENET1GMIIRXD(8'b0),
        .EMIOENET1GMIIRXDV(1'b0),
        .EMIOENET1GMIIRXER(1'b0),
        .EMIOENET1GMIITXCLK(1'b0),
        .EMIOENET1MDIOI(1'b0),
        .EMIOGPIOO(emio_gpio_o),
        .EMIOGPIOTN(emio_gpio_tn),
        .EMIOGPIOI(emio_gpio_i),
        .EMIOI2C0SCLO(i2c0_sclo),
        .EMIOI2C0SCLTN(i2c0_scltn),
        .EMIOI2C0SDAO(i2c0_sdao),
        .EMIOI2C0SDATN(i2c0_sdatn),
        .EMIOI2C0SCLI(i2c0_scli),
        .EMIOI2C0SDAI(i2c0_sdai),
        .EMIOI2C1SCLO(i2c1_sclo),
        .EMIOI2C1SCLTN(i2c1_scltn),
        .EMIOI2C1SDAO(i2c1_sdao),
        .EMIOI2C1SDATN(i2c1_sdatn),
        .EMIOI2C1SCLI(i2c1_scli),
        .EMIOI2C1SDAI(i2c1_sdai),
        .EMIOPJTAGTCK(1'b0),
        .EMIOPJTAGTDI(1'b0),
        .EMIOPJTAGTMS(1'b0),
        .EMIOSDIO0CDN(1'b0),
        .EMIOSDIO0CLKFB(1'b0),
        .EMIOSDIO0CMDI(1'b0),
        .EMIOSDIO0DATAI(4'b0),
        .EMIOSDIO0WP(1'b0),
        .EMIOSDIO1CDN(1'b0),
        .EMIOSDIO1CLKFB(1'b0),
        .EMIOSDIO1CMDI(1'b0),
        .EMIOSDIO1DATAI(4'b0),
        .EMIOSDIO1WP(1'b0),
        .EMIOSPI0MO(spi0_mo),
        .EMIOSPI0MOTN(spi0_motn),
        .EMIOSPI0SCLKO(spi0_sclko),
        .EMIOSPI0SCLKTN(spi0_sclktn),
        .EMIOSPI0SO(spi0_so),
        .EMIOSPI0STN(spi0_stn),
        .EMIOSPI0SSON(spi0_sson),
        .EMIOSPI0SSNTN(spi0_ssntn),
        .EMIOSPI0MI(spi0_mi),
        .EMIOSPI0SCLKI(spi0_sclki),
        .EMIOSPI0SI(spi0_si),
        .EMIOSPI0SSIN(1'b1),
        .EMIOSPI1MI(1'b0),
        .EMIOSPI1SCLKI(1'b0),
        .EMIOSPI1SI(1'b0),
        .EMIOSPI1SSIN(1'b1),
        .EMIOSRAMINTIN(1'b0),
        .EMIOTRACECLK(1'b0),
        .EMIOTTC0CLKI(3'b0),
        .EMIOTTC1CLKI(3'b0),
        .EMIOUART0CTSN(1'b0),
        .EMIOUART0DCDN(1'b0),
        .EMIOUART0DSRN(1'b0),
        .EMIOUART0RIN(1'b0),
        .EMIOUART0RX(1'b0),
        .EMIOUART1TX(ck_uart_tx),
        .EMIOUART1CTSN(1'b0),
        .EMIOUART1DCDN(1'b0),
        .EMIOUART1DSRN(1'b0),
        .EMIOUART1RIN(1'b0),
        .EMIOUART1RX(ck_uart_rx),
        .EMIOUSB0VBUSPWRFAULT(1'b0),
        .EMIOUSB1VBUSPWRFAULT(1'b0),
        .EMIOWDTCLKI(1'b0),
        .EVENTEVENTI(1'b0),
        .FCLKCLKTRIGN(4'b0),
        .FPGAIDLEN(1'b0),
        .FTMDTRACEINATID(4'b0),
        .FTMDTRACEINCLOCK(1'b0),
        .FTMDTRACEINDATA(32'b0),
        .FTMDTRACEINVALID(1'b0),
        .FTMTF2PDEBUG(32'b0),
        .FTMTF2PTRIG(4'b0),
        .FTMTP2FTRIGACK(4'b0),
        .IRQF2P({18'b0, sdr_irq_f2p1, 1'b0}),
        .MAXIGP1ACLK(1'b0),
        .MAXIGP1ARREADY(1'b0),
        .MAXIGP1AWREADY(1'b0),
        .MAXIGP1BID(12'b0),
        .MAXIGP1BRESP(2'b0),
        .MAXIGP1BVALID(1'b0),
        .MAXIGP1RDATA(32'b0),
        .MAXIGP1RID(12'b0),
        .MAXIGP1RLAST(1'b0),
        .MAXIGP1RRESP(2'b0),
        .MAXIGP1RVALID(1'b0),
        .MAXIGP1WREADY(1'b0),
        .SAXIACPACLK(1'b0),
        .SAXIACPARADDR(32'b0),
        .SAXIACPARBURST(2'b0),
        .SAXIACPARCACHE(4'b0),
        .SAXIACPARID(3'b0),
        .SAXIACPARLEN(4'b0),
        .SAXIACPARLOCK(2'b0),
        .SAXIACPARPROT(3'b0),
        .SAXIACPARQOS(4'b0),
        .SAXIACPARSIZE(2'b0),
        .SAXIACPARUSER(5'b0),
        .SAXIACPARVALID(1'b0),
        .SAXIACPAWADDR(32'b0),
        .SAXIACPAWBURST(2'b0),
        .SAXIACPAWCACHE(4'b0),
        .SAXIACPAWID(3'b0),
        .SAXIACPAWLEN(4'b0),
        .SAXIACPAWLOCK(2'b0),
        .SAXIACPAWPROT(3'b0),
        .SAXIACPAWQOS(4'b0),
        .SAXIACPAWSIZE(2'b0),
        .SAXIACPAWUSER(5'b0),
        .SAXIACPAWVALID(1'b0),
        .SAXIACPBREADY(1'b0),
        .SAXIACPRREADY(1'b0),
        .SAXIACPWDATA(64'b0),
        .SAXIACPWID(3'b0),
        .SAXIACPWLAST(1'b0),
        .SAXIACPWSTRB(8'b0),
        .SAXIACPWVALID(1'b0),
        .SAXIGP0ACLK(1'b0),
        .SAXIGP0ARADDR(32'b0),
        .SAXIGP0ARBURST(2'b0),
        .SAXIGP0ARCACHE(4'b0),
        .SAXIGP0ARID(6'b0),
        .SAXIGP0ARLEN(4'b0),
        .SAXIGP0ARLOCK(2'b0),
        .SAXIGP0ARPROT(3'b0),
        .SAXIGP0ARQOS(4'b0),
        .SAXIGP0ARSIZE(2'b0),
        .SAXIGP0ARVALID(1'b0),
        .SAXIGP0AWADDR(32'b0),
        .SAXIGP0AWBURST(2'b0),
        .SAXIGP0AWCACHE(4'b0),
        .SAXIGP0AWID(6'b0),
        .SAXIGP0AWLEN(4'b0),
        .SAXIGP0AWLOCK(2'b0),
        .SAXIGP0AWPROT(3'b0),
        .SAXIGP0AWQOS(4'b0),
        .SAXIGP0AWSIZE(2'b0),
        .SAXIGP0AWVALID(1'b0),
        .SAXIGP0BREADY(1'b0),
        .SAXIGP0RREADY(1'b0),
        .SAXIGP0WDATA(32'b0),
        .SAXIGP0WID(6'b0),
        .SAXIGP0WLAST(1'b0),
        .SAXIGP0WSTRB(4'b0),
        .SAXIGP0WVALID(1'b0),
        .SAXIGP1ACLK(1'b0),
        .SAXIGP1ARADDR(32'b0),
        .SAXIGP1ARBURST(2'b0),
        .SAXIGP1ARCACHE(4'b0),
        .SAXIGP1ARID(6'b0),
        .SAXIGP1ARLEN(4'b0),
        .SAXIGP1ARLOCK(2'b0),
        .SAXIGP1ARPROT(3'b0),
        .SAXIGP1ARQOS(4'b0),
        .SAXIGP1ARSIZE(2'b0),
        .SAXIGP1ARVALID(1'b0),
        .SAXIGP1AWADDR(32'b0),
        .SAXIGP1AWBURST(2'b0),
        .SAXIGP1AWCACHE(4'b0),
        .SAXIGP1AWID(6'b0),
        .SAXIGP1AWLEN(4'b0),
        .SAXIGP1AWLOCK(2'b0),
        .SAXIGP1AWPROT(3'b0),
        .SAXIGP1AWQOS(4'b0),
        .SAXIGP1AWSIZE(2'b0),
        .SAXIGP1AWVALID(1'b0),
        .SAXIGP1BREADY(1'b0),
        .SAXIGP1RREADY(1'b0),
        .SAXIGP1WDATA(32'b0),
        .SAXIGP1WID(6'b0),
        .SAXIGP1WLAST(1'b0),
        .SAXIGP1WSTRB(4'b0),
        .SAXIGP1WVALID(1'b0),
        .SAXIHP1ACLK(1'b0),
        .SAXIHP1ARADDR(32'b0),
        .SAXIHP1ARBURST(2'b0),
        .SAXIHP1ARCACHE(4'b0),
        .SAXIHP1ARID(6'b0),
        .SAXIHP1ARLEN(4'b0),
        .SAXIHP1ARLOCK(2'b0),
        .SAXIHP1ARPROT(3'b0),
        .SAXIHP1ARQOS(4'b0),
        .SAXIHP1ARSIZE(2'b0),
        .SAXIHP1ARVALID(1'b0),
        .SAXIHP1AWADDR(32'b0),
        .SAXIHP1AWBURST(2'b0),
        .SAXIHP1AWCACHE(4'b0),
        .SAXIHP1AWID(6'b0),
        .SAXIHP1AWLEN(4'b0),
        .SAXIHP1AWLOCK(2'b0),
        .SAXIHP1AWPROT(3'b0),
        .SAXIHP1AWQOS(4'b0),
        .SAXIHP1AWSIZE(2'b0),
        .SAXIHP1AWVALID(1'b0),
        .SAXIHP1BREADY(1'b0),
        .SAXIHP1RDISSUECAP1EN(1'b0),
        .SAXIHP1RREADY(1'b0),
        .SAXIHP1WDATA(64'b0),
        .SAXIHP1WID(6'b0),
        .SAXIHP1WLAST(1'b0),
        .SAXIHP1WRISSUECAP1EN(1'b0),
        .SAXIHP1WSTRB(8'b0),
        .SAXIHP1WVALID(1'b0),
        .SAXIHP2ACLK(1'b0),
        .SAXIHP2ARADDR(32'b0),
        .SAXIHP2ARBURST(2'b0),
        .SAXIHP2ARCACHE(4'b0),
        .SAXIHP2ARID(6'b0),
        .SAXIHP2ARLEN(4'b0),
        .SAXIHP2ARLOCK(2'b0),
        .SAXIHP2ARPROT(3'b0),
        .SAXIHP2ARQOS(4'b0),
        .SAXIHP2ARSIZE(2'b0),
        .SAXIHP2ARVALID(1'b0),
        .SAXIHP2AWADDR(32'b0),
        .SAXIHP2AWBURST(2'b0),
        .SAXIHP2AWCACHE(4'b0),
        .SAXIHP2AWID(6'b0),
        .SAXIHP2AWLEN(4'b0),
        .SAXIHP2AWLOCK(2'b0),
        .SAXIHP2AWPROT(3'b0),
        .SAXIHP2AWQOS(4'b0),
        .SAXIHP2AWSIZE(2'b0),
        .SAXIHP2AWVALID(1'b0),
        .SAXIHP2BREADY(1'b0),
        .SAXIHP2RDISSUECAP1EN(1'b0),
        .SAXIHP2RREADY(1'b0),
        .SAXIHP2WDATA(64'b0),
        .SAXIHP2WID(6'b0),
        .SAXIHP2WLAST(1'b0),
        .SAXIHP2WRISSUECAP1EN(1'b0),
        .SAXIHP2WSTRB(8'b0),
        .SAXIHP2WVALID(1'b0),
        .SAXIHP3ACLK(1'b0),
        .SAXIHP3ARADDR(32'b0),
        .SAXIHP3ARBURST(2'b0),
        .SAXIHP3ARCACHE(4'b0),
        .SAXIHP3ARID(6'b0),
        .SAXIHP3ARLEN(4'b0),
        .SAXIHP3ARLOCK(2'b0),
        .SAXIHP3ARPROT(3'b0),
        .SAXIHP3ARQOS(4'b0),
        .SAXIHP3ARSIZE(2'b0),
        .SAXIHP3ARVALID(1'b0),
        .SAXIHP3AWADDR(32'b0),
        .SAXIHP3AWBURST(2'b0),
        .SAXIHP3AWCACHE(4'b0),
        .SAXIHP3AWID(6'b0),
        .SAXIHP3AWLEN(4'b0),
        .SAXIHP3AWLOCK(2'b0),
        .SAXIHP3AWPROT(3'b0),
        .SAXIHP3AWQOS(4'b0),
        .SAXIHP3AWSIZE(2'b0),
        .SAXIHP3AWVALID(1'b0),
        .SAXIHP3BREADY(1'b0),
        .SAXIHP3RDISSUECAP1EN(1'b0),
        .SAXIHP3RREADY(1'b0),
        .SAXIHP3WDATA(64'b0),
        .SAXIHP3WID(6'b0),
        .SAXIHP3WLAST(1'b0),
        .SAXIHP3WRISSUECAP1EN(1'b0),
        .SAXIHP3WSTRB(8'b0),
        .SAXIHP3WVALID(1'b0)
    );
endmodule

`default_nettype wire
