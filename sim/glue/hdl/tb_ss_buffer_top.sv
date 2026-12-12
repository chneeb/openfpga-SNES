// Sim-only top: upstream save-state engine + Pocket SDRAM snapshot buffer.
// The 65816 side (SnesCpuBus) drives the engine ports; the SDRAM SNI port is
// modelled in Python (models/sni_port.py).
module tb_ss_buffer_top (
    input wire clk,      // SNES master clock (clk_sys)
    input wire clk_mem,  // SDRAM clock
    input wire reset_n,

    input wire save,
    input wire save_sd,
    input wire load,
    input wire [1:0] slot,
    input wire flush,
    output wire engine_idle,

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
  savestates ss (
      .reset_n(reset_n), .clk(clk),
      .save(save), .save_sd(save_sd), .load(load), .slot(slot),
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
      .clk_sys(clk), .clk_mem(clk_mem), .reset(~reset_n), .flush(flush),
      .ddr_addr(ddr_addr), .ddr_do(ddr_do), .ddr_we(ddr_we), .ddr_be(ddr_be),
      .ddr_req(ddr_req), .ddr_ack(ddr_ack), .ddr_di(ddr_di),
      .hdr_size_dwords(), .engine_idle(engine_idle),
      .clk_host(clk_mem), .host_rd(1'b0), .host_wr(1'b0), .host_addr(18'd0),
      .host_wdata(32'd0), .host_rdata(), .host_flush(1'b0), .host_overflow(), .host_overflow_clr(1'b0),
      .sni_addr(sni_addr), .sni_din(sni_din), .sni_dout(sni_dout),
      .sni_wr_req(sni_wr_req), .sni_rd_req(sni_rd_req), .sni_word(sni_word),
      .sni_ready(sni_ready)
  );
endmodule
