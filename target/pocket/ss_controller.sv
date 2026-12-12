// Pocket save-state controller: connects the APF host commands (0x00A0 save,
// 0x00A4 load, via core_bridge_cmd.v) and the APF bridge to the upstream
// save-state engine and the SDRAM snapshot buffer (ss_sdram_buffer.sv).
//
// Flow (host side):
//   Save: host sends 0x00A0 with "start" -> ack, busy -> engine runs at the
//         next NMI/IRQ and streams the state into the buffer -> ok + size.
//         The host then reads `savestate_size` bytes from BRIDGE_BASE.
//   Load: host writes the blob to BRIDGE_BASE, then sends 0x00A4 with
//         "load" -> ack, busy -> engine checks the header and restores the
//         state at the next NMI/IRQ -> ok. A missing/invalid header or an
//         engine that never starts ends in err after a timeout.
//
// The engine only starts at an NMI (or IRQ, if the game doesn't use NMI), so
// a game that has both disabled can't be saved or loaded until it enables
// one. The engine keeps such a request latched; this is an upstream
// limitation.
module ss_controller #(
    parameter [3:0] BRIDGE_REGION = 4'h4,  // bridge_addr[31:28] of the blob
    // clk_sys cycles (21.48 MHz) to wait for the engine to start / finish
    parameter START_TIMEOUT = 24'd10_000_000,  // ~0.47 s
    parameter DONE_TIMEOUT = 26'd40_000_000,  // ~1.9 s
    parameter QUIET_CYCLES = 9'd256  // engine/buffer idle this long = done
) (
    input wire clk_74a,
    input wire clk_sys,

    // Save states possible for the loaded cartridge (any domain; synchronized)
    input wire allow,

    // APF host commands (clk_74a)
    input  wire savestate_start,
    output reg  savestate_start_ack = 0,
    output reg  savestate_start_busy = 0,
    output reg  savestate_start_ok = 0,
    output reg  savestate_start_err = 0,

    input  wire savestate_load,
    output reg  savestate_load_ack = 0,
    output reg  savestate_load_busy = 0,
    output reg  savestate_load_ok = 0,
    output reg  savestate_load_err = 0,

    output reg [31:0] savestate_size = 0,

    // APF bridge (clk_74a)
    input wire        bridge_rd,
    input wire        bridge_wr,
    /* verilator lint_off UNUSEDSIGNAL */
    input wire [31:0] bridge_addr,  // only [31:28] and [19:2] are used
    /* verilator lint_on UNUSEDSIGNAL */
    input wire [31:0] bridge_wr_data,

    // To ss_sdram_buffer host port (clk_74a)
    output reg         host_rd = 0,
    output reg         host_wr = 0,
    output reg  [19:2] host_addr = 0,
    output reg  [31:0] host_wdata = 0,
    output reg         host_flush = 0,
    input  wire        host_overflow,          // blob words were lost (clk_74a)
    output reg         host_overflow_clr = 0,

    // Engine and buffer engine side (clk_sys)
    output reg         ss_save = 0,
    output reg         ss_load = 0,
    input  wire        ss_busy,
    input  wire        engine_idle,
    input  wire [17:0] hdr_size_dwords,
    output reg         engine_flush = 0
);

  // ---------------------------------------------------------------------------
  // clk_74a
  // ---------------------------------------------------------------------------

  reg [2:0] start_sync = 0, load_sync = 0;
  reg [1:0] allow_sync = 0;
  wire allow_s = allow_sync[1];
  wire start_s = start_sync[1];
  wire load_s = load_sync[1];
  wire start_rise = start_sync[1] & ~start_sync[2];
  wire load_rise = load_sync[1] & ~load_sync[2];

  // Command to clk_sys: toggle + kind; result back: toggle + ok flag
  reg cmd_req = 0;
  reg cmd_is_load = 0;
  wire cmd_ack;
  wire cmd_ok;
  reg [1:0] cmd_ack_sync = 0;
  wire cmd_ack_s = cmd_ack_sync[1];

  reg active = 0;
  reg prev_bridge_rd = 0;

  wire in_region = bridge_addr[31:28] == BRIDGE_REGION;

  always @(posedge clk_74a) begin
    allow_sync   <= {allow_sync[0], allow};
    start_sync   <= {start_sync[1:0], savestate_start};
    load_sync    <= {load_sync[1:0], savestate_load};
    cmd_ack_sync <= {cmd_ack_sync[0], cmd_ack};

    host_flush <= 0;
    host_overflow_clr <= 0;

    // Bridge strobes into the buffer's host port
    prev_bridge_rd <= bridge_rd;
    host_rd <= bridge_rd && !prev_bridge_rd && in_region;
    host_wr <= bridge_wr && in_region;
    if ((bridge_rd && !prev_bridge_rd) || bridge_wr) host_addr <= bridge_addr[19:2];
    if (bridge_wr) host_wdata <= bridge_wr_data;

    // Acks follow the request line once accepted
    if (!start_s) savestate_start_ack <= 0;
    if (!load_s) savestate_load_ack <= 0;

    if (!active && !allow_s && (start_rise || load_rise)) begin
      // Not possible for this cartridge: refuse right away
      if (start_rise) begin
        savestate_start_ack  <= 1;
        savestate_start_busy <= 0;
        savestate_start_ok   <= 0;
        savestate_start_err  <= 1;
      end else begin
        savestate_load_ack  <= 1;
        savestate_load_busy <= 0;
        savestate_load_ok   <= 0;
        savestate_load_err  <= 1;
      end
    end else if (!active) begin
      if (start_rise) begin
        active               <= 1;
        cmd_is_load          <= 0;
        cmd_req              <= ~cmd_req;
        host_flush           <= 1;
        savestate_start_ack  <= 1;
        savestate_start_busy <= 1;
        savestate_start_ok   <= 0;
        savestate_start_err  <= 0;
        savestate_load_ok    <= 0;
        savestate_load_err   <= 0;
      end else if (load_rise) begin
        active               <= 1;
        cmd_is_load          <= 1;
        cmd_req              <= ~cmd_req;
        host_flush           <= 1;
        savestate_load_ack   <= 1;
        savestate_load_busy  <= 1;
        savestate_load_ok    <= 0;
        savestate_load_err   <= 0;
        savestate_start_ok   <= 0;
        savestate_start_err  <= 0;
      end
    end else if (cmd_ack_s == cmd_req) begin
      active <= 0;
      if (cmd_is_load) begin
        savestate_load_busy <= 0;
        // A blob the buffer didn't fully receive must not count as loaded
        savestate_load_ok   <= cmd_ok && !host_overflow;
        savestate_load_err  <= !cmd_ok || host_overflow;
      end else begin
        savestate_start_busy <= 0;
        savestate_start_ok   <= cmd_ok;
        savestate_start_err  <= !cmd_ok;
        // Header size is in dwords and may cut off a partial last dword;
        // report one extra dword, rounded up to 8 bytes.
        savestate_size <= {11'd0, hdr_size_dwords, 2'b00} + 32'd11 & ~32'd7;
      end
      host_flush <= 1;
      host_overflow_clr <= 1;
    end
  end

  // ---------------------------------------------------------------------------
  // clk_sys
  // ---------------------------------------------------------------------------

  reg [1:0] cmd_req_sync = 0;
  wire cmd_req_s = cmd_req_sync[1];
  reg cmd_ack_r = 0;
  reg cmd_ok_r = 0;
  assign cmd_ack = cmd_ack_r;
  assign cmd_ok  = cmd_ok_r;

  localparam P_IDLE = 2'd0, P_PULSE = 2'd1, P_WAIT_BUSY = 2'd2, P_WAIT_DONE = 2'd3;
  reg [1:0] phase = P_IDLE;
  reg [25:0] timer = 0;
  reg [8:0] quiet = 0;
  reg [3:0] pulse = 0;

  always @(posedge clk_sys) begin
    cmd_req_sync <= {cmd_req_sync[0], cmd_req};
    engine_flush <= 0;

    case (phase)
      P_IDLE: begin
        if (cmd_req_s != cmd_ack_r) begin
          // cmd_is_load is stable while the toggle is in flight
          engine_flush <= cmd_is_load;
          ss_save      <= !cmd_is_load;
          ss_load      <= cmd_is_load;
          pulse        <= 4'd15;
          phase        <= P_PULSE;
        end
      end

      P_PULSE: begin
        // The engine detects the rising edge; hold the level briefly
        if (pulse == 0) begin
          ss_save <= 0;
          ss_load <= 0;
          timer   <= 0;
          phase   <= P_WAIT_BUSY;
        end else begin
          pulse <= pulse - 1'd1;
        end
      end

      P_WAIT_BUSY: begin
        timer <= timer + 1'd1;
        if (ss_busy) begin
          timer <= 0;
          quiet <= 0;
          phase <= P_WAIT_DONE;
        end else if (timer == {2'b00, START_TIMEOUT}) begin
          cmd_ok_r  <= 0;
          cmd_ack_r <= cmd_req_s;
          phase     <= P_IDLE;
        end
      end

      P_WAIT_DONE: begin
        timer <= timer + 1'd1;
        if (ss_busy || !engine_idle) quiet <= 0;
        else quiet <= quiet + 1'd1;

        if (quiet == QUIET_CYCLES) begin
          cmd_ok_r  <= 1;
          cmd_ack_r <= cmd_req_s;
          phase     <= P_IDLE;
        end else if (timer == DONE_TIMEOUT) begin
          cmd_ok_r  <= 0;
          cmd_ack_r <= cmd_req_s;
          phase     <= P_IDLE;
        end
      end
    endcase
  end
endmodule
