`timescale 1ns/1ps
`default_nettype none

module main_tb;
    reg clk = 0;
    wire [3:0] leds;
    integer i;

    main #(.COUNTER_BITS(3)) dut (.clk(clk), .leds(leds));
    always #4 clk = ~clk;

    initial begin
        #1;
        if (leds !== 4'b0000) $fatal(1, "incorrect initial LED state");
        for (i = 1; i <= 16; i = i + 1) begin
            @(posedge clk);
            #1;
            if (leds !== ((i % 8) >= 4 ? 4'b0001 : 4'b0000))
                $fatal(1, "incorrect LED state at cycle %0d", i);
        end
        $display("PASS: counter and LED output");
        $finish;
    end
endmodule

`default_nettype wire
