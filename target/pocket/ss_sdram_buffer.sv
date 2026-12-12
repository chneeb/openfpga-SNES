// Snapshot buffer for the upstream save-state engine (rtl/upstream/savestates.sv),
// backed by SDRAM through the upstream controller's SNI port.
//
// Engine side (clk_sys): the engine's 64-bit "DDR" port.
//   * Toggle handshake: a request is outstanding while ddr_req != ddr_ack.
//   * ddr_addr is a 64-bit word index {slot[1:0], byte_addr[19:3]}.
//   * Write data is latched in the first cycle the request is visible, because
//     the engine's next DMA byte starts overwriting ddr_do soon after.
//   * Reads are served from a one-word sequential prefetch when possible. The
//     save/load routine reads by DMA (one byte per 8 master clocks) without
//     polling, so a cold read is only tolerated for ~5 master clocks
//     (see sim/glue, test_latency_budget).
//
// Memory side (clk_mem): rtl/upstream/sdram.sv SNI port.
//   * Edge-triggered sni_rd_req / sni_wr_req; sni_ready drops after the edge
//     and rises when the access is done (sni_dout valid for reads).
//   * SNI accesses only start between ROM (channel 0) accesses, so they never
//     disturb ROM timing.
//   * sni_addr[24] = 1 selects channel 1, i.e. SDRAM banks 2/3, which the
//     Pocket port doesn't use (MiSTer keeps WRAM there).
//   * Each 64-bit word becomes up to four 16-bit accesses. Byte enables are
//     honoured per byte (single-byte SNI writes for partial 16-bit lanes).
//
// The two clocks come from one PLL but are handled as unrelated: requests and
// acks cross as toggles through 2-flop synchronizers, and all multi-bit
// request/response registers are held stable while a toggle is in flight.

module ss_sdram_buffer #(
    // SNI byte address of slot 0, byte 0. Bit 24 selects SDRAM channel 1.
    parameter [24:0] BASE_ADDR = 25'h100_0000
) (
    input wire clk_sys,
    input wire clk_mem,
    input wire reset,  // clk_sys domain, active high

    // Drop the prefetched word (e.g. after the host wrote the buffer)
    input wire flush,

    // Save-state engine (clk_sys)
    input  wire [21:3] ddr_addr,
    input  wire [63:0] ddr_do,
    input  wire        ddr_we,
    input  wire [ 7:0] ddr_be,
    input  wire        ddr_req,
    output reg         ddr_ack = 0,
    output reg  [63:0] ddr_di = 0,

    // SDRAM controller SNI port (clk_mem)
    output reg  [24:0] sni_addr = 0,
    output reg  [15:0] sni_din = 0,
    input  wire [15:0] sni_dout,
    output reg         sni_wr_req = 0,
    output reg         sni_rd_req = 0,
    output reg         sni_word = 0,
    input  wire        sni_ready
);

  // ---------------------------------------------------------------------------
  // clk_sys: engine requests, prefetch, memory operation issue
  // ---------------------------------------------------------------------------

  // Memory operation handed to clk_mem. Held stable while m_req != m_ack_s.
  reg         m_req = 0;
  reg  [21:3] m_addr = 0;
  reg         m_we = 0;
  reg  [ 7:0] m_be = 0;
  reg  [63:0] m_wdata = 0;
  wire [63:0] m_rdata;  // from clk_mem, stable once m_ack_s == m_req

  reg  [ 1:0] m_ack_sync = 0;
  wire        m_ack_s = m_ack_sync[1];
  wire        mem_busy = m_req != m_ack_s;

  always @(posedge clk_sys) m_ack_sync <= {m_ack_sync[0], m_ack};

  localparam OP_NONE = 2'd0, OP_ENGINE = 2'd1, OP_PREFETCH = 2'd2;
  reg [1:0] op_kind = OP_NONE;

  // Engine request accepted but not yet acknowledged
  reg         eng_active = 0;
  reg  [21:3] eng_addr = 0;
  reg         eng_we = 0;
  reg  [ 7:0] eng_be = 0;
  reg  [63:0] eng_data = 0;

  // Prefetch buffer
  reg         pf_valid = 0;
  reg  [21:3] pf_addr = 0;
  reg  [63:0] pf_data = 0;
  reg         pf_want = 0;  // a prefetch of pf_next should be issued
  reg  [21:3] pf_next = 0;

  wire        mem_done = op_kind != OP_NONE && !mem_busy;
  wire        pf_inflight_hit = op_kind == OP_PREFETCH && m_addr == eng_addr;

  task automatic issue(input [1:0] kind, input [21:3] addr, input we, input [7:0] be,
                       input [63:0] data);
    begin
      op_kind <= kind;
      m_addr  <= addr;
      m_we    <= we;
      m_be    <= be;
      m_wdata <= data;
      m_req   <= ~m_req;
    end
  endtask

  always @(posedge clk_sys) begin
    if (reset) begin
      eng_active <= 0;
      pf_valid   <= 0;
      pf_want    <= 0;
      // Toggles (m_req, ddr_ack) and op_kind keep their values so an in-flight
      // memory operation can finish; the engine is reset at the same time.
    end else begin
      // 1. Latch a new engine request in the first cycle it is visible.
      if (!eng_active && ddr_req != ddr_ack) begin
        eng_active <= 1;
        eng_addr   <= ddr_addr;
        eng_we     <= ddr_we;
        eng_be     <= ddr_be;
        eng_data   <= ddr_do;
      end

      // 2. A memory operation finished.
      if (mem_done) begin
        op_kind <= OP_NONE;
        if (op_kind == OP_ENGINE) begin
          if (!eng_we) begin
            ddr_di  <= m_rdata;
            pf_next <= eng_addr + 1'd1;
            pf_want <= 1;
          end
          eng_active <= 0;
          ddr_ack    <= ~ddr_ack;
        end else begin
          pf_valid <= 1;
          pf_addr  <= m_addr;
          pf_data  <= m_rdata;
        end
      end

      // 3. Serve or forward the accepted engine request.
      if (eng_active && !(mem_done && op_kind == OP_ENGINE)) begin
        if (eng_we) begin
          pf_valid <= 0;
          pf_want  <= 0;
          if (!mem_busy && !mem_done) issue(OP_ENGINE, eng_addr, 1'b1, eng_be, eng_data);
        end else if (pf_valid && pf_addr == eng_addr) begin
          // Prefetch hit: answer right away, fetch the next word.
          ddr_di     <= pf_data;
          ddr_ack    <= ~ddr_ack;
          eng_active <= 0;
          pf_valid   <= 0;
          pf_next    <= eng_addr + 1'd1;
          pf_want    <= 1;
        end else if (mem_done && op_kind == OP_PREFETCH && m_addr == eng_addr) begin
          // The prefetch for this word just arrived.
          ddr_di     <= m_rdata;
          ddr_ack    <= ~ddr_ack;
          eng_active <= 0;
          pf_valid   <= 0;
          pf_next    <= eng_addr + 1'd1;
          pf_want    <= 1;
        end else if (!mem_busy && !mem_done && !pf_inflight_hit) begin
          // Prefetch miss: fetch it now.
          pf_valid <= 0;
          pf_want  <= 0;
          issue(OP_ENGINE, eng_addr, 1'b0, 8'hFF, 64'd0);
        end
      end else if (pf_want && !mem_busy && !mem_done && !(!eng_active && ddr_req != ddr_ack)) begin
        // 4. Idle: issue the pending prefetch.
        pf_want <= 0;
        issue(OP_PREFETCH, pf_next, 1'b0, 8'hFF, 64'd0);
      end

      if (flush) begin
        pf_valid <= 0;
        pf_want  <= 0;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // clk_mem: run one 64-bit operation as up to four 16-bit SNI accesses
  // ---------------------------------------------------------------------------

  reg  [ 1:0] m_req_sync = 0;
  wire        m_req_s = m_req_sync[1];
  reg         m_ack = 0;
  reg  [63:0] rdata = 0;
  assign m_rdata = rdata;

  always @(posedge clk_mem) m_req_sync <= {m_req_sync[0], m_req};

  localparam S_IDLE = 3'd0, S_LANE = 3'd1, S_ISSUE = 3'd2, S_SETTLE = 3'd3, S_WAIT = 3'd4,
      S_GAP = 3'd5;
  reg  [2:0] s_state = S_IDLE;
  reg  [1:0] lane = 0;

  wire [1:0] lane_be = m_be[lane*2+:2];
  wire [15:0] lane_wdata = m_wdata[lane*16+:16];
  wire [24:0] lane_addr = BASE_ADDR + {3'b000, m_addr, 3'b000} + {22'd0, lane, 1'b0};

  always @(posedge clk_mem) begin
    case (s_state)
      S_IDLE: begin
        if (m_req_s != m_ack) begin
          lane    <= 0;
          s_state <= S_LANE;
        end
      end

      S_LANE: begin
        // Set up the access for this lane (or skip it)
        if (m_we && lane_be == 2'b00) begin
          s_state <= S_GAP;
        end else begin
          sni_word <= !m_we || lane_be == 2'b11;
          if (m_we && lane_be == 2'b10) begin
            sni_addr <= lane_addr + 1'd1;
            sni_din  <= {8'h00, lane_wdata[15:8]};
          end else begin
            sni_addr <= lane_addr;
            sni_din  <= lane_be == 2'b11 || !m_we ? lane_wdata : {8'h00, lane_wdata[7:0]};
          end
          s_state <= S_ISSUE;
        end
      end

      S_ISSUE: begin
        if (m_we) sni_wr_req <= 1;
        else sni_rd_req <= 1;
        s_state <= S_SETTLE;
      end

      S_SETTLE: begin
        // sni_ready still shows the previous access in this cycle
        s_state <= S_WAIT;
      end

      S_WAIT: begin
        if (sni_ready) begin
          sni_wr_req <= 0;
          sni_rd_req <= 0;
          if (!m_we) rdata[lane*16+:16] <= sni_dout;
          s_state <= S_GAP;
        end
      end

      S_GAP: begin
        // Request lines stay low for at least one cycle between accesses
        if (lane == 2'd3) begin
          m_ack   <= m_req_s;
          s_state <= S_IDLE;
        end else begin
          lane    <= lane + 1'd1;
          s_state <= S_LANE;
        end
      end

      default: s_state <= S_IDLE;
    endcase
  end

endmodule
