// Sim-only top: upstream save-state engine + SDRAM snapshot buffer +
// Pocket save-state controller (APF commands and bridge).
// The 65816 side (SnesCpuBus) drives the engine ports; the SDRAM SNI port is
// modelled in Python (models/sni_port.py).
module tb_ss_system_top #(
    parameter START_TIMEOUT = 24'd2000,
    parameter DONE_TIMEOUT = 26'd4000000
) (
    input wire clk,      // SNES master clock (clk_sys)
    input wire clk_mem,  // SDRAM clock
    input wire reset_n,

    input wire clk_74a,
    input wire allow,
    input wire save_sd,
    input wire [1:0] slot,

    // APF host commands and bridge
    input wire savestate_start,
    output wire savestate_start_ack,
    output wire savestate_start_busy,
    output wire savestate_start_ok,
    output wire savestate_start_err,
    input wire savestate_load,
    output wire savestate_load_ack,
    output wire savestate_load_busy,
    output wire savestate_load_ok,
    output wire savestate_load_err,
    output wire [31:0] savestate_size,
    input wire bridge_rd,
    input wire bridge_wr,
    input wire [31:0] bridge_addr,
    input wire [31:0] bridge_wr_data,
    output wire [31:0] bridge_rd_data,
    output wire host_overflow,

    input wire [3:0] ram_size,
    input wire [7:0] rom_type,
    input wire sysclkf_ce,
    input wire sysclkr_ce,
    input wire romsel_n,
    input wire [15:0] rom_q,
    input wire [23:0] ca,
    input wire cpurd_n,
    input wire cpuwr_n,
    input wire [7:0] pa,
    input wire pard_n,
    input wire pawr_n,
    input wire [7:0] di,
    output wire [7:0] ss_do,
    input wire [7:0] spc_di,
    input wire [7:0] ppu_di,
    input wire [7:0] bsram_di,
    input wire [7:0] dspn_di,
    input wire [7:0] gsu_di,
    input wire [7:0] cx4_di,
    input wire cx4_ss_ok,
    input wire sa1_active,
    input wire [23:0] sa1_a,
    input wire [7:0] sa1_di,
    input wire sa1_rd_n,
    input wire sa1_wr_n,
    input wire sa1_sa1_romsel,
    input wire sa1_sns_romsel,
    output wire ss_busy,

    // Engine <-> buffer, exposed for checks
    output wire [63:0] ddr_do,
    output wire [63:0] ddr_di,
    output wire ddr_req,
    output wire ddr_ack,
    output wire [21:3] ddr_addr,
    output wire ddr_we,
    output wire [7:0] ddr_be,

    // SNI port
    output wire [24:0] sni_addr,
    output wire [15:0] sni_din,
    input wire [15:0] sni_dout,
    output wire sni_wr_req,
    output wire sni_rd_req,
    output wire sni_word,
    input wire sni_ready
);
  wire ss_save, ss_load, engine_idle, engine_flush;
  wire [17:0] hdr_size_dwords;
  wire host_rd, host_wr, host_flush, host_overflow_clr;
  wire [19:2] host_addr;
  wire [31:0] host_wdata;

  ss_controller #(
      .START_TIMEOUT(START_TIMEOUT),
      .DONE_TIMEOUT(DONE_TIMEOUT)
  ) controller (
      .clk_74a(clk_74a), .clk_sys(clk), .allow(allow),
      .savestate_start(savestate_start), .savestate_start_ack(savestate_start_ack),
      .savestate_start_busy(savestate_start_busy), .savestate_start_ok(savestate_start_ok),
      .savestate_start_err(savestate_start_err),
      .savestate_load(savestate_load), .savestate_load_ack(savestate_load_ack),
      .savestate_load_busy(savestate_load_busy), .savestate_load_ok(savestate_load_ok),
      .savestate_load_err(savestate_load_err),
      .savestate_size(savestate_size),
      .bridge_rd(bridge_rd), .bridge_wr(bridge_wr), .bridge_addr(bridge_addr),
      .bridge_wr_data(bridge_wr_data),
      .host_rd(host_rd), .host_wr(host_wr), .host_addr(host_addr), .host_wdata(host_wdata),
      .host_flush(host_flush),
      .host_overflow(host_overflow),
      .host_overflow_clr(host_overflow_clr),
      .ss_save(ss_save), .ss_load(ss_load), .ss_busy(ss_busy), .engine_idle(engine_idle),
      .hdr_size_dwords(hdr_size_dwords), .engine_flush(engine_flush)
  );

  savestates ss (
      .reset_n(reset_n), .clk(clk),
      .save(ss_save), .save_sd(save_sd), .load(ss_load), .slot(slot),
      .ram_size(ram_size), .rom_type(rom_type),
      .sysclkf_ce(sysclkf_ce), .sysclkr_ce(sysclkr_ce),
      .romsel_n(romsel_n), .rom_q(rom_q),
      .ca(ca), .cpurd_n(cpurd_n), .cpuwr_n(cpuwr_n),
      .pa(pa), .pard_n(pard_n), .pawr_n(pawr_n),
      .di(di), .ss_do(ss_do),
      .rom_addr(), .ext_addr(),
      .spc_di(spc_di),
      .ddr_di(ddr_di), .ddr_do(ddr_do), .ddr_ack(ddr_ack), .ddr_addr(ddr_addr),
      .ddr_we(ddr_we), .ddr_be(ddr_be), .ddr_req(ddr_req),
      .aram_sel(), .dsp_regs_sel(), .smp_regs_sel(),
      .ppu_di(ppu_di),
      .bsram_sel(), .bsram_di(bsram_di),
      .dspn_regs_sel(), .dspn_ram_sel(), .dspn_di(dspn_di),
      .gsu_regs_sel(), .gsu_di(gsu_di),
      .cx4_regs_sel(), .cx4_cache_sel(), .cx4_di(cx4_di), .cx4_ss_ok(cx4_ss_ok),
      .sa1_active(sa1_active), .sa1_a(sa1_a), .sa1_di(sa1_di),
      .sa1_rd_n(sa1_rd_n), .sa1_wr_n(sa1_wr_n),
      .sa1_sa1_romsel(sa1_sa1_romsel), .sa1_sns_romsel(sa1_sns_romsel),
      .ss_do_ovr(), .ss_rom_ovr(), .ss_busy(ss_busy)
  );

  ss_sdram_buffer buffer (
      .clk_sys(clk), .clk_mem(clk_mem), .reset(~reset_n), .flush(engine_flush),
      .ddr_addr(ddr_addr), .ddr_do(ddr_do), .ddr_we(ddr_we), .ddr_be(ddr_be),
      .ddr_req(ddr_req), .ddr_ack(ddr_ack), .ddr_di(ddr_di),
      .hdr_size_dwords(hdr_size_dwords), .engine_idle(engine_idle),
      .clk_host(clk_74a), .host_rd(host_rd), .host_wr(host_wr), .host_addr(host_addr),
      .host_wdata(host_wdata), .host_rdata(bridge_rd_data), .host_flush(host_flush),
      .host_overflow(host_overflow), .host_overflow_clr(host_overflow_clr),
      .sni_addr(sni_addr), .sni_din(sni_din), .sni_dout(sni_dout),
      .sni_wr_req(sni_wr_req), .sni_rd_req(sni_rd_req), .sni_word(sni_word),
      .sni_ready(sni_ready)
  );
endmodule
