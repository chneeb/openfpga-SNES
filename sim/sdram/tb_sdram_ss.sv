// Layer 1b: ss_sdram_buffer against the REAL rtl/upstream/sdram.sv and a
// behavioural SDRAM (sdram_model.sv), with CPU-like ROM traffic on channel 0
// (like the DSP/LoROM/HiROM maps: ROM_OE pulses twice per CPU cycle, also while
// the CPU is halted for the WRAM refresh). Sim only (Verilator --timing).
//
// Sequence (like a save, a Memory read-back, a Memory write and a load):
//   1. engine writes N 64-bit words + the header (save)
//   2. host reads the blob back through the bridge port (Memory stored)
//   3. host writes a new blob (Memory restored)
//   4. engine reads it back sequentially (load)
// Throughout, ROM reads are checked against the model's pattern.
// Reports data errors, SDRAM protocol violations, SNI re-issues and the
// worst engine ack latency.
`timescale 1ns / 1ps

module tb_sdram_ss;
  parameter int N_WORDS = 2048;  // 16 KiB snapshot
  parameter int ROM_PCT = 60;    // CPU cycles that read ROM
  parameter int HOST_GAP = 70;   // clk_74a cycles between bridge strobes
  parameter int SEED = 1;
  parameter bit RFS1 = 1;        // rfs1 = REFRESH (as SNES.sv), 0 = never refresh

  // Clocks: SNES 21.477 MHz, memory 4x, bridge 74.25 MHz
  bit clk_sys = 0, clk_mem = 0, clk_74a = 0;
  always #23.28 clk_sys = ~clk_sys;
  always #5.82 clk_mem = ~clk_mem;
  always #6.734 clk_74a = ~clk_74a;

  // ---------------------------------------------------------------- SDRAM
  wire [15:0] SDRAM_DQ, SDRAM_DQ_IN;
  wire [12:0] SDRAM_A;
  wire [1:0] SDRAM_BA;
  wire SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE, SDRAM_nRAS, SDRAM_nCAS;
  int proto_errors, refreshes, trfc_viol;

  logic [23:0] rom_addr = 0;
  logic rom_rd = 0, refresh = 0;
  wire [15:0] rom_q;

  wire [24:0] sni_addr;
  wire [15:0] sni_din, sni_dout;
  wire sni_wr_req, sni_rd_req, sni_word, sni_ready;

  sdram sdram (
      .SDRAM_DQ(SDRAM_DQ), .SDRAM_DQ_IN(SDRAM_DQ_IN), .SDRAM_A(SDRAM_A), .SDRAM_DQML(SDRAM_DQML), .SDRAM_DQMH(SDRAM_DQMH),
      .SDRAM_BA(SDRAM_BA), .SDRAM_nCS(SDRAM_nCS), .SDRAM_nWE(SDRAM_nWE),
      .SDRAM_nRAS(SDRAM_nRAS), .SDRAM_nCAS(SDRAM_nCAS), .SDRAM_CLK(), .SDRAM_CKE(),
      .init(1'b0), .clk(clk_mem),
      .addr0(rom_addr), .din0(16'd0), .dout0(rom_q), .wr0(1'b0), .rd0(rom_rd), .word0(1'b0),
      .addr1(24'd0), .din1(16'd0), .dout1(), .wr1(1'b0), .rd1(1'b0), .rfs1(RFS1 & refresh),
      .word1(1'b0),
      .sni_addr(sni_addr), .sni_din(sni_din), .sni_dout(sni_dout), .sni_wr_req(sni_wr_req),
      .sni_rd_req(sni_rd_req), .sni_word(sni_word), .sni_ready(sni_ready)
  );

  sdram_model chip (
      .clk(clk_mem), .dq_w(SDRAM_DQ), .dq_r(SDRAM_DQ_IN), .a(SDRAM_A), .ba(SDRAM_BA), .ncs(SDRAM_nCS),
      .nras(SDRAM_nRAS), .ncas(SDRAM_nCAS), .nwe(SDRAM_nWE), .dqml(SDRAM_DQML),
      .dqmh(SDRAM_DQMH), .errors(proto_errors), .refreshes(refreshes), .trfc_viol(trfc_viol)
  );

  // --------------------------------------------------------------- buffer
  logic [21:3] ddr_addr = 0;
  logic [63:0] ddr_do = 0;
  logic ddr_we = 0, ddr_req = 0;
  logic [7:0] ddr_be = 8'hFF;
  wire ddr_ack;
  wire [63:0] ddr_di;
  logic host_rd = 0, host_wr = 0, host_flush = 0;
  logic [19:2] host_addr = 0;
  logic [31:0] host_wdata = 0;
  wire [31:0] host_rdata;
  wire host_overflow, engine_idle;
  wire [17:0] hdr_size_dwords;

  ss_sdram_buffer buffer (
      .clk_sys(clk_sys), .clk_mem(clk_mem), .reset(1'b0), .flush(1'b0),
      .ddr_addr(ddr_addr), .ddr_do(ddr_do), .ddr_we(ddr_we), .ddr_be(ddr_be),
      .ddr_req(ddr_req), .ddr_ack(ddr_ack), .ddr_di(ddr_di),
      .hdr_size_dwords(hdr_size_dwords), .engine_idle(engine_idle),
      .clk_host(clk_74a), .host_rd(host_rd), .host_wr(host_wr), .host_addr(host_addr),
      .host_wdata(host_wdata), .host_rdata(host_rdata), .host_flush(host_flush),
      .host_overflow(host_overflow), .host_overflow_clr(1'b0),
      .sni_addr(sni_addr), .sni_din(sni_din), .sni_dout(sni_dout), .sni_wr_req(sni_wr_req),
      .sni_rd_req(sni_rd_req), .sni_word(sni_word), .sni_ready(sni_ready)
  );

  // ----------------------------------------------------- CPU / ROM traffic
  // As DSP_LHRomMap/LoROM/HiROM: ROM_ADDR is latched at SYSCLKR, ROM_OE (rd0)
  // pulses for one clock at SYSCLKR and at SYSCLKF of every CPU cycle, whatever
  // the CPU accesses. CPU cycles are 6 or 8 master clocks; a ROM_PCT share
  // reads a new ROM address (checked), the rest keep the address. REFRESH is high
  // for 40 master clocks per scanline (1364); the CPU is halted then, so the
  // address stays and the pulses (8-clock cycles) are where sdram.sv refreshes.
  int rom_checks = 0, rom_errors = 0;
  bit traffic_on = 1;

  function automatic logic [7:0] rom_byte(input logic [23:0] ad);
    logic [15:0] w;
    // pattern(bank, row, col): bank = {0, a[23]}, row = a[13:1], col = a[22:14]
    w = {{1'b0, ad[23]}, ad[6:1], ad[21:14]} ^ 16'hA5C3;
    return ad[0] ? w[15:8] : w[7:0];
  endfunction

  initial begin : cpu
    int line_clk = 0;
    repeat (200) @(posedge clk_sys);  // SDRAM init
    while (1) begin
      bit halted = line_clk < 40;
      int len = halted ? 8 : (($urandom_range(0, 1) != 0) ? 8 : 6);
      bit check = !halted && traffic_on && $urandom_range(0, 99) < ROM_PCT;
      logic [23:0] ad = {4'h0, 20'($urandom)};
      refresh = halted;
      // SYSCLKR at clock 2: new address + pulse; SYSCLKF at the last clock: pulse
      repeat (2) @(posedge clk_sys);
      if (check) rom_addr <= ad;
      rom_rd <= 1;
      @(posedge clk_sys);
      rom_rd <= 0;
      repeat (len - 4) @(posedge clk_sys);
      if (check) begin
        rom_checks++;
        if (rom_q[7:0] !== rom_byte(ad)) begin
          rom_errors++;
          if (rom_errors <= 10)
            $display("[%0t] ROM read %06h: got %02h, want %02h", $time, ad, rom_q[7:0],
                     rom_byte(ad));
        end
      end
      rom_rd <= 1;
      @(posedge clk_sys);
      rom_rd <= 0;
      line_clk = (line_clk + len) % 1364;
    end
  end

  // ----------------------------------------------------------------- engine
  logic [63:0] snap[N_WORDS + 1];
  int max_wr_lat = 0, max_rd_lat = 0, data_errors = 0;

  task automatic engine_op(input logic [18:0] word, input bit we, input logic [63:0] data,
                           input logic [7:0] be, output logic [63:0] q, output int lat);
    @(posedge clk_sys);
    ddr_addr <= word;
    ddr_do <= data;
    ddr_we <= we;
    ddr_be <= be;
    ddr_req <= ~ddr_req;
    @(posedge clk_sys);
    ddr_we <= 0;  // the engine only holds these in the request cycle
    ddr_be <= 8'hFF;
    ddr_do <= ~data;  // and starts overwriting ddr_do right away
    lat = 1;
    while (ddr_ack != ddr_req) begin
      @(posedge clk_sys);
      lat++;
    end
    q = ddr_di;
  endtask

  // ------------------------------------------------------------------- host
  task automatic host_write(input logic [19:2] a, input logic [31:0] d);
    @(posedge clk_74a);
    host_addr <= a;
    host_wdata <= d;
    host_wr <= 1;
    @(posedge clk_74a);
    host_wr <= 0;
    repeat (HOST_GAP - 1) @(posedge clk_74a);
  endtask

  // Bridge reads are buffered: data for strobe i is sampled at strobe i+1
  task automatic host_read_all(input int n_dwords, output logic [31:0] q[]);
    q = new[n_dwords];
    for (int i = 0; i <= n_dwords; i++) begin
      @(posedge clk_74a);
      if (i > 0) q[i-1] = host_rdata;
      if (i < n_dwords) begin
        host_addr <= 18'(i);
        host_rd <= 1;
      end
      @(posedge clk_74a);
      host_rd <= 0;
      repeat (HOST_GAP - 2) @(posedge clk_74a);
    end
  endtask

  function automatic logic [31:0] be32(input logic [63:0] w, input bit hi);
    logic [31:0] d = hi ? w[63:32] : w[31:0];
    return {d[7:0], d[15:8], d[23:16], d[31:24]};  // byte at lowest address first
  endfunction

  int retries = 0;
  always @(posedge clk_mem) if (buffer.s_state == 3'd6) retries++;

  initial begin : main
    logic [63:0] q;
    logic [31:0] hq[];
    int lat;
    void'($urandom(SEED));
    repeat (400) @(posedge clk_sys);

    // 1. Save: data words, then the header (be F0) at word 0
    for (int i = 1; i <= N_WORDS; i++) begin
      snap[i] = {$urandom, $urandom};
      engine_op(19'(i), 1, snap[i], 8'hFF, q, lat);
      if (lat > max_wr_lat) max_wr_lat = lat;
      repeat (64 - lat > 0 ? 64 - lat : 0) @(posedge clk_sys);  // DMA: 8 bytes x 8 clocks
    end
    snap[0] = {14'd0, 18'(N_WORDS * 2 + 2), 32'hAAAA_AAAA};
    engine_op(19'd0, 1, {14'd0, 18'(N_WORDS * 2 + 2), 32'h1234_5678}, 8'hF0, q, lat);
    while (!engine_idle) @(posedge clk_sys);
    $display("save done: max write ack latency %0d clk_sys, header size %0d dwords", max_wr_lat,
             hdr_size_dwords);

    // 2. Host reads the blob back (count dword is whatever was in SDRAM)
    @(posedge clk_74a) host_flush <= 1;
    @(posedge clk_74a) host_flush <= 0;
    host_read_all((N_WORDS + 1) * 2, hq);
    for (int i = 0; i < (N_WORDS + 1) * 2; i++) begin
      if (i == 0) continue;  // count dword not written (be F0)
      if (hq[i] !== be32(snap[i/2], i[0])) begin
        data_errors++;
        if (data_errors <= 10)
          $display("host read dword %0d: got %08h, want %08h", i, hq[i], be32(snap[i/2], i[0]));
      end
    end
    $display("host read-back done: %0d data errors so far", data_errors);

    // 3. Host writes a new blob
    for (int i = 1; i <= N_WORDS; i++) snap[i] = {$urandom, $urandom};
    for (int i = 2; i < (N_WORDS + 1) * 2; i++) host_write(18'(i), be32(snap[i/2], i[0]));
    @(posedge clk_74a) host_flush <= 1;
    @(posedge clk_74a) host_flush <= 0;

    // 4. Load: engine reads sequentially (one word per 64 clk_sys)
    for (int i = 1; i <= N_WORDS; i++) begin
      engine_op(19'(i), 0, 64'd0, 8'hFF, q, lat);
      if (lat > max_rd_lat) max_rd_lat = lat;
      if (q !== snap[i]) begin
        data_errors++;
        if (data_errors <= 20) $display("engine read word %0d: got %016h, want %016h", i, q, snap[i]);
      end
      repeat (64 - lat > 0 ? 64 - lat : 0) @(posedge clk_sys);
    end
    $display("load done: max read ack latency %0d clk_sys", max_rd_lat);

    $display("RESULT data_errors=%0d proto_errors=%0d rom_errors=%0d/%0d sni_reissues=%0d overflow=%0d max_wr_lat=%0d max_rd_lat=%0d refreshes/line=%0.1f trfc_viol=%0d",
             data_errors, proto_errors, rom_errors, rom_checks, retries, host_overflow,
             max_wr_lat, max_rd_lat, real'(refreshes) / ($time / 63.5e3), trfc_viol);
    $finish;
  end
endmodule
