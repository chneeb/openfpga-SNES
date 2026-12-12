// Sim-only stand-in for Intel's altddio_out (sdram.sv drives SDRAM_CLK with it).
module altddio_out #(
    parameter extend_oe_disable = "OFF", invert_output = "OFF", intended_device_family = "",
    lpm_hint = "", lpm_type = "", oe_reg = "", power_up_high = "OFF", width = 1
) (
    input  wire [width-1:0] datain_h,
    input  wire [width-1:0] datain_l,
    input  wire             outclock,
    output wire [width-1:0] dataout,
    input  wire             aclr, aset, oe, outclocken, sclr, sset
);
  assign dataout = outclock ? datain_h : datain_l;
endmodule
