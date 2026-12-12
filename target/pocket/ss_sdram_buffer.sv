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
//   * sdram.sv can lose sni_ready, because ROM requests (rd0 edges) restart its
//     shared sequencer:
//       - write: the restart clears is_sni at st_num 3; the write still
//         completes, but sni_ready is only set if is_sni is still set.
//       - read: a rd0 edge in the st_num 3 cycle takes over the command slot,
//         so the SNI read's CAS is never issued, and read/is_sni are cleared.
//     During a save/load the CPU keeps fetching through the ROM port, so both
//     happen. An access without sni_ready after SNI_WR/RD_TIMEOUT cycles is issued
//     again (accesses are idempotent; the controller only accepts the new
//     request once a hidden one has finished).
//   * sni_addr[24] = 1 selects channel 1, i.e. SDRAM banks 2/3, which the
//     Pocket port doesn't use (MiSTer keeps WRAM there).
//   * Each 64-bit word becomes up to four 16-bit accesses. Byte enables are
//     honoured per byte (single-byte SNI writes for partial 16-bit lanes).
//
// Host side (clk_host = clk_74a): the APF bridge reads/writes the snapshot as
// 32-bit big-endian words (byte at the lowest address in bits [31:24]), so the
// file the Pocket stores is the raw buffer content.
//   * Reads: the bridge samples bridge_rd_data at the *next* read strobe, so a
//     one-word sequential prefetch keeps host_rdata ready in time.
//   * Writes go through a small dual-clock FIFO.
// Memory-side priority: host write > engine > host read.
//
// The clocks come from one PLL but are handled as unrelated: requests and
// acks cross as toggles through 2-flop synchronizers, and all multi-bit
// request/response registers are held stable while a toggle is in flight.

module ss_sdram_buffer #(
    // SNI byte address of slot 0, byte 0. Bit 24 selects SDRAM channel 1.
    parameter [24:0] BASE_ADDR = 25'h100_0000,
    // clk_mem cycles to wait for sni_ready before re-issuing an access. Reads
    // are time-critical for the engine's load DMA and normally take ~8 cycles.
    parameter [5:0] SNI_WR_TIMEOUT = 6'd32,
    parameter [5:0] SNI_RD_TIMEOUT = 6'd20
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

    // Snapshot info for the controller (clk_sys)
    output reg  [17:0] hdr_size_dwords = 0,  // size field of the last header write
    output wire        engine_idle,           // no engine request or memory op pending

    // Host (APF bridge) port (clk_host)
    input  wire        clk_host,
    input  wire        host_rd,     // one-cycle pulse per read strobe
    input  wire        host_wr,     // one-cycle pulse per write strobe
    input  wire [19:2] host_addr,   // byte address within slot 0
    input  wire [31:0] host_wdata,
    output reg  [31:0] host_rdata = 0,
    input  wire        host_flush,  // drop cached/prefetched host read data
    output reg         host_overflow = 0,  // sticky: a host write found the FIFO full
    input  wire        host_overflow_clr,  // clears host_overflow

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
  assign engine_idle = !eng_active && ddr_req == ddr_ack && op_kind != OP_ENGINE;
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

      // Remember the snapshot size from the engine's header write (word 0,
      // upper dword = {14'd0, size[19:2]})
      if (eng_active && eng_we && eng_addr == 0 && eng_be[4] && !mem_busy && !mem_done)
        hdr_size_dwords <= eng_data[49:32];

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
  // clk_host: bridge reads (with prefetch) and writes
  // ---------------------------------------------------------------------------

  // Host writes: clk_host -> clk_mem FIFO of {word address, data}
  wire        hw_empty;
  wire        hw_full;
  wire [49:0] hw_q;
  reg         hw_pop = 0;

  ss_async_fifo #(
      .WIDTH(50),
      .ADDR_BITS(5)
  ) host_write_fifo (
      .wr_clk(clk_host),
      .wr_en(host_wr),
      .wr_data({host_addr, host_wdata}),
      .wr_full(hw_full),
      .rd_clk(clk_mem),
      .rd_en(hw_pop),
      .rd_data(hw_q),
      .rd_empty(hw_empty)
  );

  // Host reads: one outstanding 32-bit read, toggle handshake to clk_mem
  reg         h_rreq = 0;
  reg  [19:2] h_raddr = 0;
  wire        h_rack;  // from clk_mem
  wire [31:0] h_rresp;  // from clk_mem, stable once h_rack_s == h_rreq
  reg  [ 1:0] h_rack_sync = 0;
  wire        h_rack_s = h_rack_sync[1];

  reg         h_active = 0;  // a read is in flight
  reg         dem_pending = 0;  // the bridge is waiting for dem_addr
  reg  [19:2] dem_addr = 0;
  reg         hpf_valid = 0;
  reg  [19:2] hpf_addr = 0;
  reg  [31:0] hpf_data = 0;
  reg         hpf_want = 0;
  reg  [19:2] hpf_next = 0;

  wire        h_done = h_active && h_rreq == h_rack_s;

  always @(posedge clk_host) begin
    h_rack_sync <= {h_rack_sync[0], h_rack};

    if (h_done) begin
      h_active <= 0;
      if (dem_pending && h_raddr == dem_addr) begin
        host_rdata  <= h_rresp;
        dem_pending <= 0;
        hpf_next    <= h_raddr + 1'd1;
        hpf_want    <= 1;
      end else begin
        hpf_valid <= 1;
        hpf_addr  <= h_raddr;
        hpf_data  <= h_rresp;
      end
    end

    if (host_rd) begin
      if (hpf_valid && hpf_addr == host_addr) begin
        host_rdata <= hpf_data;
        hpf_valid  <= 0;
        hpf_next   <= host_addr + 1'd1;
        hpf_want   <= 1;
      end else if (h_done && h_raddr == host_addr) begin
        host_rdata <= h_rresp;
        hpf_valid  <= 0;
        hpf_next   <= host_addr + 1'd1;
        hpf_want   <= 1;
      end else begin
        dem_pending <= 1;
        dem_addr    <= host_addr;
        hpf_want    <= 0;
      end
    end else if (!h_active && !h_done) begin
      if (dem_pending) begin
        h_raddr  <= dem_addr;
        h_rreq   <= ~h_rreq;
        h_active <= 1;
      end else if (hpf_want) begin
        hpf_want <= 0;
        h_raddr  <= hpf_next;
        h_rreq   <= ~h_rreq;
        h_active <= 1;
      end
    end

    if (host_wr || host_flush) begin
      hpf_valid <= 0;
      hpf_want  <= 0;
    end
    if (host_flush) dem_pending <= 0;
    if (host_overflow_clr) host_overflow <= 0;
    if (host_wr && hw_full) host_overflow <= 1;
  end

  // ---------------------------------------------------------------------------
  // clk_mem: run each operation as a sequence of 16-bit SNI accesses
  // ---------------------------------------------------------------------------

  reg  [ 1:0] m_req_sync = 0;
  wire        m_req_s = m_req_sync[1];
  reg         m_ack = 0;
  reg  [63:0] rdata = 0;
  assign m_rdata = rdata;

  reg [1:0] h_rreq_sync = 0;
  wire h_rreq_s = h_rreq_sync[1];
  reg h_rack_r = 0;
  reg [31:0] h_rresp_r = 0;
  assign h_rack  = h_rack_r;
  assign h_rresp = h_rresp_r;

  always @(posedge clk_mem) begin
    m_req_sync  <= {m_req_sync[0], m_req};
    h_rreq_sync <= {h_rreq_sync[0], h_rreq};
  end

  localparam SRC_ENGINE = 2'd0, SRC_HOST_WR = 2'd1, SRC_HOST_RD = 2'd2;
  localparam S_IDLE = 3'd0, S_LANE = 3'd1, S_ISSUE = 3'd2, S_SETTLE = 3'd3, S_WAIT = 3'd4,
      S_GAP = 3'd5, S_RETRY = 3'd6;

  reg  [ 5:0] wait_cnt = 0;

  reg  [ 2:0] s_state = S_IDLE;
  reg  [ 1:0] src = SRC_ENGINE;
  reg  [ 1:0] lane = 0;
  reg  [ 1:0] last_lane = 0;
  reg  [24:0] o_base = 0;
  reg         o_we = 0;
  reg  [ 7:0] o_be = 0;
  reg  [63:0] o_wdata = 0;

  wire [ 1:0] lane_be = o_be[lane*2+:2];
  wire [15:0] lane_wdata = o_wdata[lane*16+:16];
  wire [24:0] lane_addr = o_base + {22'd0, lane, 1'b0};

  // Host words are big-endian; SDRAM 16-bit words hold {byte a+1, byte a}
  wire [31:0] hw_data = hw_q[31:0];
  wire [19:2] hw_addr = hw_q[49:32];

  always @(posedge clk_mem) begin
    hw_pop <= 0;

    case (s_state)
      S_IDLE: begin
        lane <= 0;
        // Host writes first: the Pocket writes the whole blob before it sends
        // the load command and never writes while a save/load runs, so this
        // only ensures the blob is in SDRAM before the engine reads it.
        if (!hw_empty && !hw_pop) begin
          src       <= SRC_HOST_WR;
          o_base    <= BASE_ADDR + {5'b00000, hw_addr, 2'b00};
          o_we      <= 1;
          o_be      <= 8'h0F;
          o_wdata   <= {32'd0, hw_data[7:0], hw_data[15:8], hw_data[23:16], hw_data[31:24]};
          last_lane <= 2'd1;
          s_state   <= S_LANE;
        end else if (m_req_s != m_ack) begin
          src       <= SRC_ENGINE;
          o_base    <= BASE_ADDR + {3'b000, m_addr, 3'b000};
          o_we      <= m_we;
          o_be      <= m_we ? m_be : 8'hFF;
          o_wdata   <= m_wdata;
          last_lane <= 2'd3;
          s_state   <= S_LANE;
        end else if (h_rreq_s != h_rack_r) begin
          src       <= SRC_HOST_RD;
          o_base    <= BASE_ADDR + {5'b00000, h_raddr, 2'b00};
          o_we      <= 0;
          o_be      <= 8'h0F;
          last_lane <= 2'd1;
          s_state   <= S_LANE;
        end
      end

      S_LANE: begin
        // Set up the access for this lane (or skip it)
        if (o_we && lane_be == 2'b00) begin
          s_state <= S_GAP;
        end else begin
          sni_word <= !o_we || lane_be == 2'b11;
          if (o_we && lane_be == 2'b10) begin
            sni_addr <= lane_addr + 1'd1;
            sni_din  <= {8'h00, lane_wdata[15:8]};
          end else begin
            sni_addr <= lane_addr;
            sni_din  <= lane_be == 2'b11 || !o_we ? lane_wdata : {8'h00, lane_wdata[7:0]};
          end
          s_state <= S_ISSUE;
        end
      end

      S_ISSUE: begin
        if (o_we) sni_wr_req <= 1;
        else sni_rd_req <= 1;
        wait_cnt <= 0;
        s_state  <= S_SETTLE;
      end

      S_SETTLE: begin
        // sni_ready still shows the previous access in this cycle
        s_state <= S_WAIT;
      end

      S_WAIT: begin
        wait_cnt <= wait_cnt + 1'd1;
        if (sni_ready) begin
          sni_wr_req <= 0;
          sni_rd_req <= 0;
          if (!o_we) rdata[lane*16+:16] <= sni_dout;
          s_state <= S_GAP;
        end else if (wait_cnt == (o_we ? SNI_WR_TIMEOUT : SNI_RD_TIMEOUT)) begin
          // Acknowledgement lost (see header): drop the request, issue it again
          sni_wr_req <= 0;
          sni_rd_req <= 0;
          s_state    <= S_RETRY;
        end
      end

      S_RETRY: begin
        // Request line low for one cycle so the controller sees a new edge
        s_state <= S_ISSUE;
      end

      S_GAP: begin
        // Request lines stay low for at least one cycle between accesses
        if (lane == last_lane) begin
          case (src)
            SRC_ENGINE: m_ack <= m_req_s;
            SRC_HOST_WR: hw_pop <= 1;
            default: begin
              h_rresp_r <= {rdata[7:0], rdata[15:8], rdata[23:16], rdata[31:24]};
              h_rack_r  <= h_rreq_s;
            end
          endcase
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
