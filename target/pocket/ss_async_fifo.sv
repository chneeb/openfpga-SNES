// Small dual-clock FIFO with Gray-coded pointers (no vendor IP, so it
// simulates in Icarus). Show-ahead: rd_data is valid while !rd_empty.
module ss_async_fifo #(
    parameter WIDTH = 32,
    parameter ADDR_BITS = 3  // depth = 2**ADDR_BITS
) (
    input wire wr_clk,
    input wire wr_en,
    input wire [WIDTH-1:0] wr_data,
    output wire wr_full,

    input wire rd_clk,
    input wire rd_en,
    output wire [WIDTH-1:0] rd_data,
    output wire rd_empty
);
  localparam DEPTH = 1 << ADDR_BITS;

  reg [WIDTH-1:0] mem[DEPTH];

  // Binary and Gray pointers, one extra bit for full/empty
  reg [ADDR_BITS:0] wr_bin = 0, wr_gray = 0;
  reg [ADDR_BITS:0] rd_bin = 0, rd_gray = 0;

  reg [ADDR_BITS:0] rd_gray_w1 = 0, rd_gray_w2 = 0;  // rd pointer in wr_clk
  reg [ADDR_BITS:0] wr_gray_r1 = 0, wr_gray_r2 = 0;  // wr pointer in rd_clk

  function automatic [ADDR_BITS:0] bin2gray(input [ADDR_BITS:0] b);
    bin2gray = b ^ (b >> 1);
  endfunction

  wire [ADDR_BITS:0] wr_bin_next = wr_bin + 1'd1;
  wire [ADDR_BITS:0] rd_bin_next = rd_bin + 1'd1;

  assign wr_full = wr_gray == {~rd_gray_w2[ADDR_BITS:ADDR_BITS-1], rd_gray_w2[ADDR_BITS-2:0]};
  assign rd_empty = rd_gray == wr_gray_r2;
  assign rd_data = mem[rd_bin[ADDR_BITS-1:0]];

  always @(posedge wr_clk) begin
    {rd_gray_w2, rd_gray_w1} <= {rd_gray_w1, rd_gray};
    if (wr_en && !wr_full) begin
      mem[wr_bin[ADDR_BITS-1:0]] <= wr_data;
      wr_bin  <= wr_bin_next;
      wr_gray <= bin2gray(wr_bin_next);
    end
  end

  always @(posedge rd_clk) begin
    {wr_gray_r2, wr_gray_r1} <= {wr_gray_r1, wr_gray};
    if (rd_en && !rd_empty) begin
      rd_bin  <= rd_bin_next;
      rd_gray <= bin2gray(rd_bin_next);
    end
  end
endmodule
