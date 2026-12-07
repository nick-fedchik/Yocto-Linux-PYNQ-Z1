`default_nettype none

module main #(
    parameter COUNTER_BITS = 27
) (
    input wire clk,
    output wire [3:0] leds
);
    reg [COUNTER_BITS-1:0] counter = 0;

    always @(posedge clk)
        counter <= counter + 1'b1;

    assign leds = {3'b000, counter[COUNTER_BITS-1]};
endmodule

`default_nettype wire
