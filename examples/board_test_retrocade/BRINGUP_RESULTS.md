# Retrocade SDRAM bring-up, Dec 28 2026 (SRAM loads only, via Papilio MCP and the resident loader)

## Fixed in this branch
1. **Chip select pin**: `gateware/constraints/papilio_retrocade.cst` had `sdram_cs_n` on T9. The working
   Mega Drive and SNES builds use L14. With T9 the chip never answered: reads returned the residue
   on the floating data bus (the last value written), FILL A5A5 "passed" until noise flipped a bit.
2. **papilio_sdram_wb hang**: `ctrl_req` was a single-cycle pulse; the controller only samples it
   when idle, so a refresh at the wrong time lost the request and the WB master waited forever.
   Seen in simulation at the 17th direct read.
3. Verify size register is 24 bits, so the full 16M words need two runs (the self-test does 2 x 8M).
4. Added `inject_err` (VFY_CTRL[6]) and `VFY_FAIL_DATA` (0x0020 = {expected, got}) for debugging.

## Gowin results after the chip-select fix (SDRAM clock phase = rPLL CLKOUTP, 22.5 deg steps)
| Phase | Video | Result |
|---|---|---|
| 0   | yes | all patterns FAIL at word 0, GOT 4000/1E0E/BEA1 (same values as 225) |
| 90  | yes (repeated twice) | banks 0-1 (first 16 MB) PASS; first fail 0x800000 (bank 2) for all four patterns |
| 180 | no video, three tries | not readable |
| 225 | yes | same failure as phase 0 |
| 270 | no video | not readable (it did show video before the chip-select fix) |

## Open
- Banks 2 and 3 (addr bit 23 = BA1) fail at phase 90: writes there do not land (reads return old content).
  Check the BA1 line (N14) and whether the board's part really has four banks.
- The corrupted-word run (addresses 0..0xFFFF) fails at word 0 even at phase 90 (GOT 1E0E), while the 8M-word
  runs pass in banks 0-1. Not explained yet.
- Phases 180/270 show no video, so no readout (could be the build, not the SDRAM).
- Read sample point (S_READ_DATA at CAS_LATENCY+2) is tuned to the simulation model, not the real chip: untested alternatives.
- Retention (60 s) result never read for a passing configuration.
- OSS builds were made before the chip-select fix and the reset change; rebuild before testing them.

## Update 2026-12-28 (evening): board debugging after the CS pin fix

All loads were Gowin builds, SRAM only, through the Papilio MCP.

What changed in the self-test:
- Power-on reset is now 2^20 clocks (39 ms). With the old 255-clock reset the HDMI block came out of reset before its PLL locked and video was unreliable.
- Address-line and data-line test (rows 13-14) and a raw DQ capture (row 15): the controller records DQ on 8 consecutive clock edges after every direct-port READ (regs 0x24..0x30 of the wb wrapper).
- `LINETEST` (driver parameter, build arg 4) and a 54 MHz SDRAM clock option (build arg 3).

Findings (phase 0/90/270 at 100 MHz, 90 at 54 MHz, all with the line test):
- All four patterns FAIL at word 0 with the same GOT values in every build: walking-1 GOT 4000, addr=data GOT 1E0E, random GOT BEA1. The same values appear at every phase and at both clock rates, so they are not timing effects.
- Address-line test: only A10 reads back correctly. Address 0 reads back 0x22DB, which is the data written to address 1<<11.
- Data-line test error mask 0xFFFF.
- Raw DQ after the last read (expect 7FFF): BFFF on all 8 samples. BFFF is the value of the previous read, so the bus never changes after that READ command.
- The earlier 90 degree build that passed banks 0-1 had the short reset and no line test. Rebuilding that commit with only the long reset gave No Video, so video and the SDRAM result still vary together between builds. Cause not found.

Not yet done: the LINETEST=0 builds (bins12) were built but could not be loaded because the board went to the DDR3 session. Nothing from the OSS flow was re-run after the CS fix.

## Result 2026-12-28 (night): PASS on the board at 54 MHz, both toolchains

Root causes found:
1. The library controller had only ever been simulated. The simulation model returned read data one clock too late, which hid that the controller never worked on hardware (raw DQ capture: the chip never drove the bus).
2. `papilio_sdram_ctrl.v` is now built on the command engine proven in the Mega Drive and SNES cores (auto-precharge on every access, CKE tied high, CS tied low, CL2, 54 MHz). Same interface to the wb wrapper and the verify engine. Sim model fixed to CAS_LAT clocks. All three sims pass.
3. The rPLL CLKOUTP pin clock from our PLL settings gave no working SDRAM clock. A pin clock taken from the inverted controller clock (`~clk_sdram`, build flag `PIN_CLK_INV`) works.

| Build | Clock | Pin clock | LUT/ALU | Result |
|---|---|---|---|---|
| Gowin EDA 1.9.11 | 54 MHz CL2 | ~clk (180 deg) | 4998 (24%), BSRAM 20 | 4 patterns PASS over 32 MB, corrupt word FAIL at 0x008000 (correct), address and data line tests clean, retention 60 s PASS |
| OSS (yosys + nextpnr-himbaechel, SDRAM clk Fmax 146.9 MHz) | 54 MHz CL2 | ~clk | LUT4 1580 / LUT3 1282 / LUT2 886 / ALU 1266, BSRAM 20 | same: all PASS, retention PASS |
| Gowin EDA | 100 MHz CL3 | ~clk | - | line tests pass; patterns fail sporadically (walking 1 at word 0 once, then all patterns at 0x008000 in cycle 2): timing margin, not solved |
| Gowin EDA | 54 MHz, CLKOUTP pin clock (phases 0/90/180/270) | CLKOUTP | - | fail, identical at all phases: no SDRAM clock |

Stills: `HDMI_still_gowin_54mhz_pass.png`, `HDMI_still_oss_54mhz_pass.png`.
Not done: the 100 MHz margin, why CLKOUTP failed, LVCMOS33 vs no IO_TYPE on the board. HDMI capture showed No Video for long stretches late in the session even for bitstreams that had shown video before, also seen by the DDR3 session; it is not tied to the SDRAM result.
