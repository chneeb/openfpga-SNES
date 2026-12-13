#
# user core constraints
#
# put your clock groups in here as well as any net assignments
#

# The core PLL is mf_pllbase_inst (NTSC builds) or mf_pllbase_pal_inst (PAL
# builds); mf_pllbase* matches both. Outputs: [0] clk_mem_85_9, [1]
# clk_sys_21_48 (related, analysed together), [2]/[3] video.
set_clock_groups -asynchronous \
 -group { bridge_spiclk } \
 -group { clk_74a } \
 -group { clk_74b } \
 -group { ic|mp1|mf_pllbase*|altera_pll_i|*[0].*|divclk \
          ic|mp1|mf_pllbase*|altera_pll_i|*[1].*|divclk } \
 -group { ic|mp1|mf_pllbase*|altera_pll_i|*[2].*|divclk } \
 -group { ic|mp1|mf_pllbase*|altera_pll_i|*[3].*|divclk }

derive_clock_uncertainty

# SNES (clk_sys) <-> SDRAM controller (clk_mem), as in MiSTer's SNES.sdc:
# sdram.sv registers its inputs on a request edge (old_rd0/old_wr0) and the
# SNES samples ROM data several clk_mem cycles after the request.
set_max_delay 20 -from [get_registers { ic|snes|main|* }] \
                 -to   [get_registers { ic|snes|sdram|addr[*][*] \
                                        ic|snes|sdram|din[*][*]* \
                                        ic|snes|sdram|rfs* \
                                        ic|snes|sdram|write[*] \
                                        ic|snes|sdram|read[*] \
                                        ic|snes|sdram|word[*] \
                                        ic|snes|sdram|old_* \
                                        ic|snes|sdram|is_sni[*] \
                                        ic|snes|sdram|st_num[*]* \
                                        ic|snes|sdram|state[1]* \
                                        ic|snes|sdram|SDRAM_nCAS \
                                        ic|snes|sdram|SDRAM_nRAS \
                                        ic|snes|sdram|SDRAM_nWE \
                                        ic|snes|sdram|SDRAM_DQ[*]* \
                                        ic|snes|sdram|SDRAM_A[*] \
                                        ic|snes|sdram|SDRAM_BA[*] }]

set_max_delay 23 -from [get_registers { ic|snes|sdram|* }] \
                 -to   [get_registers { ic|snes|main|* }]
