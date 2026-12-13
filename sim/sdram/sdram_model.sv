// The DQ bus is split (dq_w/dq_r) because Verilator can't simulate the
// procedural tristate in sdram.sv; run.sh patches a copy of sdram.sv to match.
//
// Behavioural SDR SDRAM (32M x 16, 4 banks, 8192 rows, CL 2) for simulating
// rtl/upstream/sdram.sv. Sim only.
//
// Commands are sampled on the rising edge after the controller registered them.
// Read data appears two edges after the READ command was sampled and is held
// for one cycle, which is where sdram.sv captures it (state[3] -> rbuf).
//
// Protocol checks (counted in `errors`, first ones printed):
//   ACTIVE on an open bank, READ/WRITE on a closed bank or before tRCD
//   (2 cycles), AUTO REFRESH with a bank open.
// Unwritten locations read as pattern(bank, row, col), so ROM reads can be
// checked without preloading.
module sdram_model (
    input  wire        clk,
    input  wire [15:0] dq_w,   // controller -> chip (write data)
    output wire [15:0] dq_r,   // chip -> controller (read data)
    input  wire [12:0] a,
    input  wire [ 1:0] ba,
    input  wire        ncs,
    input  wire        nras,
    input  wire        ncas,
    input  wire        nwe,
    input  wire        dqml,
    input  wire        dqmh,
    output int         errors,
    output int         refreshes,     // AUTO REFRESH commands
    output int         trfc_viol      // ACTIVE/REFRESH < TRFC cycles after a REFRESH
);
  localparam int TRFC = 6;  // ~63 ns at 85.9 MHz
  longint      ref_at = -100;
  logic [15:0] mem[bit [33:0]];  // {bank, row, col[8:0]}
  logic [12:0] open_row[4];
  bit          is_open [4];
  longint      act_at  [4];
  longint      cyc = 0;

  logic [15:0] rd_data_next, dq_out;
  bit          rd_next = 0, dq_oe = 0;
  assign dq_r = dq_oe ? dq_out : 16'hxxxx;

  initial begin
    errors = 0;
    refreshes = 0;
    trfc_viol = 0;
  end

  function automatic logic [15:0] pattern(input logic [1:0] b, input logic [12:0] r,
                                          input logic [8:0] c);
    return {b, r[5:0], c[7:0]} ^ 16'hA5C3;
  endfunction

  function automatic logic [15:0] rd(input logic [1:0] b, input logic [12:0] r,
                                     input logic [8:0] c);
    bit [33:0] k = {b, r, c};
    return mem.exists(k) ? mem[k] : pattern(b, r, c);
  endfunction

  task automatic err(input string msg);
    errors++;
    if (errors <= 20) $display("[%0t] SDRAM protocol: %s", $time, msg);
  endtask

  always @(posedge clk) begin
    cyc++;
    // Read data pipeline: sampled command -> next edge drives dq for one cycle
    dq_oe <= rd_next;
    if (rd_next) dq_out <= rd_data_next;
    rd_next <= 0;

    if (!ncs) begin
      case ({nras, ncas, nwe})
        3'b011: begin  // ACTIVE
          if (cyc - ref_at < TRFC) trfc_viol++;
          if (is_open[ba]) err($sformatf("ACTIVE on open bank %0d", ba));
          is_open[ba]  = 1;
          open_row[ba] = a;
          act_at[ba]   = cyc;
        end
        3'b101, 3'b100: begin  // READ / WRITE (A10 = auto precharge)
          if (!is_open[ba]) err($sformatf("%s on closed bank %0d", nwe ? "READ" : "WRITE", ba));
          else if (cyc - act_at[ba] < 2) err($sformatf("tRCD violated on bank %0d", ba));
          if (is_open[ba]) begin
            bit [33:0] k = {ba, open_row[ba], a[8:0]};
            if (nwe) begin
              rd_data_next <= rd(ba, open_row[ba], a[8:0]);
              rd_next      <= 1;
            end else begin
              logic [15:0] w = rd(ba, open_row[ba], a[8:0]);
              if (!dqml) w[7:0] = dq_w[7:0];
              if (!dqmh) w[15:8] = dq_w[15:8];
              mem[k] = w;
            end
          end
          if (a[10]) is_open[ba] = 0;
        end
        3'b001: begin  // AUTO REFRESH
          for (int b = 0; b < 4; b++) if (is_open[b]) err($sformatf("REFRESH with bank %0d open", b));
          if (cyc - ref_at < TRFC) trfc_viol++;
          refreshes++;
          ref_at = cyc;
        end
        3'b010: begin  // PRECHARGE
          if (a[10]) for (int b = 0; b < 4; b++) is_open[b] = 0;
          else is_open[ba] = 0;
        end
        default: ;  // LOAD MODE, NOP
      endcase
    end
  end
endmodule
