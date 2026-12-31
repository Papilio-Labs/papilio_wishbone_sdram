# papilio_wishbone_sdram

External 32 MB SDRAM controller for the Papilio Retrocade FPGA board, accessible
via the Papilio Wishbone bus. Designed for HDMI framebuffer memory, logic analyzer
capture buffers, and general-purpose large storage.

---

## Features

- **32 MB** — Winbond W9825G6KH-6 (4 banks × 8192 rows × 512 cols × 16-bit)
- **54 MHz SDRAM clock** — dedicated rPLL from the 27 MHz system clock (27 × 2), CAS latency 2. Verified on the Retrocade with the Gowin EDA and the open-source flow. 100 MHz (CL3, tRC 6) builds but has timing margin problems on the board and is not supported yet.
- **Zero CPU stall design** — toggle-handshake CDC between 27 MHz WB and the SDRAM clock
- **Proven command engine** — single-word accesses with auto-precharge, the same engine as the Mega Drive and SNES cores
- **Hardware memory verification** — 4 test patterns run autonomously in FPGA
- **Paged window access** — 256-word sliding window for streaming transfers
- **Dual CLI + programmatic API** — works standalone or with `papilio_os`

---

## Hardware Requirements

- Papilio Retrocade board (Gowin GW2A-LV18PG256C8/I7)
- Winbond W9825G6KH-6 SDRAM (soldered, on-board)
- FPGA bitstream with `papilio_sdram_wb` instantiated in `top.v`

---

## Installation

Add to your `platformio.ini`:
```ini
lib_deps =
    papilio_wishbone_sdram
```

For CLI support, define `ENABLE_PAPILIO_OS` and link with `papilio_os`.

---

## Quick Start

```cpp
#include <SPI.h>
#include <WishboneSPI.h>
#include <PapilioSdram.h>

SPIClass fpgaSPI;
PapilioSdram sdram(0xC000);        // extended-tier base address (default)

void setup() {
    fpgaSPI.begin(1, 4, 2, 3);     // SCLK, MISO, MOSI, CS: GPIO 1-4 on the Retrocade
    wishboneInit(&fpgaSPI, 3);

    // Wait for SDRAM initialization (~200 µs after FPGA power-up)
    while (!sdram.isReady()) delay(1);

    // Write and read a word
    sdram.writeWord(0x000000, 0xBEEF);
    uint16_t val = sdram.readWord(0x000000);  // → 0xBEEF

    // Fill a region
    sdram.fill(0x010000, 1024, 0x0000);

    // Block transfer (handles page boundaries automatically)
    uint16_t buf[512];
    sdram.readBlock(0x008000, buf, 512);   // word address 0x8000 in the SDRAM
}
```

---

## Programmatic API

### Initialization

```cpp
PapilioSdram sdram(0xC000);        // base address optional, default 0xC000
sdram.begin();                     // optional: re-checks init_done
bool ready = sdram.isReady();
```

### Single-Word Access

```cpp
sdram.writeWord(uint32_t addr, uint16_t data);
uint16_t data = sdram.readWord(uint32_t addr);
```

Addresses are **word addresses** (0 = first word, 1 = second word, etc.).
Maximum address: `0xFFFFFF` (16,777,215 words = 32 MB).

### Block Access

```cpp
// Write/read blocks (handles page boundaries internally)
sdram.writeBlock(uint32_t startAddr, const uint16_t* buf, uint32_t count);
sdram.readBlock (uint32_t startAddr, uint16_t* buf,       uint32_t count);
```

### Fill

```cpp
sdram.fill(uint32_t startAddr, uint32_t count, uint16_t value);
```

### Hardware Verification

```cpp
// Non-blocking
sdram.startVerify(SDRAM_PAT_WALKING, 0, SDRAM_TOTAL_WORDS);
while (sdram.verifyRunning()) delay(10);
bool ok = sdram.verifyPassed();
uint32_t failAt = sdram.verifyFailAddress();  // valid only when !passed

// Blocking helper
bool ok = sdram.verify(SDRAM_PAT_ADDR, 0x100000, 4096);
```

**Patterns:**

| Constant             | Description               |
|---------------------|---------------------------|
| `SDRAM_PAT_WALKING`  | Walking ones              |
| `SDRAM_PAT_ADDR`     | Address-as-data           |
| `SDRAM_PAT_RANDOM`   | LFSR pseudo-random        |
| `SDRAM_PAT_FILL`     | Fixed value 0xA5A5        |

---

## CLI Interface (requires `ENABLE_PAPILIO_OS`)

```cpp
#include <PapilioSdram.h>
#include <PapilioSdramOS.h>

PapilioSdram   sdram(0xC000);
PapilioSdramOS sdramOS(&sdram);  // auto-registers all commands
```

**Commands:**

```
sdram status                        — show init_done and memory size
sdram read <addr>                   — read word (hex address)
sdram write <addr> <data>           — write word
sdram fill <addr> <count> <value>   — fill region
sdram dump <addr> [count=16]        — hex dump
sdram verify [pattern] [start] [size]  — hardware verification (waits for the result)
sdram verifystart [pattern] [start] [size]  — start a verification and return
sdram verifyresult                  — running, PASS, or FAIL with the first bad address
sdram tutorial                      — interactive guided walkthrough
sdram help                          — show all commands
```

**For AI and automation (Papilio OS 0.4.0 machine mode):** the commands print through `PapilioOS.out()`, so their output comes
back in the reply, and they publish argument specs and read-only flags, so the Papilio Loader MCP shows them as `sdram_status`,
`sdram_read`, `sdram_write`, ... tools. Addresses and data are hex. `tutorial` is hidden from machines. A machine call must answer
within a few seconds, so for long runs use `sdram verifystart [pattern] [start] [size]` (returns at once) and poll
`sdram verifyresult` (running, PASS, or FAIL with the first failing address) instead of `sdram verify`, which waits.

---

## Gateware

### Register Map

Base address: `0xC000` (Wishbone extended tier). The window spans `0xC000-0xC4FF`, clear of HDMI (`0x2000-0x9FFF`) and DDR3 (`0xA000-0xB0FF`).

| Offset | Name      | Access | Description                                          |
|--------|----------|--------|------------------------------------------------------|
| 0x0000 | CSR       | R      | `[0]` = `init_done`                                 |
| 0x0004 | PAGE_REG  | R/W    | `[12:0]` = page number (0–8191)                     |
| 0x0008 | DIR_ADDR  | R/W    | `[23:0]` = direct word address for single R/W       |
| 0x000C | DIR_DATA  | R/W    | Write = write to DIR_ADDR; Read = read from DIR_ADDR |
| 0x0010 | VFY_CTRL  | R/W    | `[1:0]`=pattern; `[7]`=start; `[9]`=pass, `[8]`=done |
| 0x0014 | VFY_START | R/W    | `[23:0]` = verify region start (word address)       |
| 0x0018 | VFY_SIZE  | R/W    | `[23:0]` = verify region size (words)               |
| 0x001C | VFY_FAIL  | R      | `[23:0]` = first failure address                    |
| 0x0100–0x01FF | PAGE_WIN | R/W | 256-word sliding window into current page      |

### Integration in `top.v`

```verilog
// Declare SDRAM ports in top module
output wire [12:0] sdram_addr,
output wire [1:0]  sdram_ba,
inout  wire [15:0] sdram_dq,
output wire        sdram_clk,
output wire        sdram_cke,
output wire        sdram_cs_n,
output wire        sdram_ras_n,
output wire        sdram_cas_n,
output wire        sdram_we_n,
output wire [1:0]  sdram_dqm,

// rPLL for the 54 MHz SDRAM clock (27 MHz * 2, VCO 864 MHz). Use CLKOUT only: the wrapper's sdram_clk
// output is the inverted controller clock (180 degrees), which is what the chip needs. Do NOT use the
// rPLL CLKOUTP phase output for the pin clock: it gave no working SDRAM clock on the Retrocade.
rPLL #(.FCLKIN("27"), .IDIV_SEL(0), .FBDIV_SEL(1), .ODIV_SEL(16), .DEVICE("GW2A-18C"))
    pll_sdram (.CLKIN(clk), .CLKOUT(clk_sdram), .LOCK(pll_lock), .RESET(1'b0), .RESET_P(1'b0),
               .CLKFB(1'b0), .FBDSEL(6'b0), .IDSEL(6'b0), .ODSEL(6'b0), .PSDA(4'b0), .DUTYDA(4'b0), .FDLY(4'b0));

// Instantiate in EXT_SLOT_CONNECT
`define EXT_SLOT_SDRAM papilio_sdram_wb #(.BASE_ADDR(16'hC000)) u_sdram ( \
    .clk(clk), .clk_sdram(clk_sdram), .rst(rst),                          \
    .wb_adr_i(wb_adr), .wb_dat_i(wb_dat_m2s), .wb_dat_o(wb_dat_sdram),   \
    .wb_we_i(wb_we), .wb_cyc_i(wb_cyc), .wb_stb_i(wb_stb_sdram),         \
    .wb_ack_o(wb_ack_sdram),                                               \
    .sdram_addr(sdram_addr), .sdram_ba(sdram_ba), .sdram_dq(sdram_dq),    \
    .sdram_clk(sdram_clk), .sdram_cke(sdram_cke), .sdram_cs_n(sdram_cs_n),\
    .sdram_ras_n(sdram_ras_n), .sdram_cas_n(sdram_cas_n),                 \
    .sdram_we_n(sdram_we_n), .sdram_dqm(sdram_dqm));
```

---

## Supported Boards

| Board              | Constraint File                              |
|-------------------|----------------------------------------------|
| Papilio Retrocade  | `gateware/constraints/papilio_retrocade.cst` |

---

## Testing

### Simulation

```powershell
cd tests/sim
python run_all_sims.py
```

Requires Icarus Verilog (`iverilog`) in PATH.

### Hardware Tests

```powershell
cd tests/hw
pio test -e esp32
```

Requires an FPGA with the correct bitstream and a USB connection to the ESP32.

### Full Test Suite

```powershell
python run_all_tests.py
```

---

## Development

See [gateware/README.md](gateware/README.md) for module architecture, timing tables,
and resource utilization.

See [AI_SKILL.md](AI_SKILL.md) for AI assistant guidance on this library.

---

## License

MIT — see `LICENSE`. One file is the exception: `gateware/papilio_sdram_ctrl.v` derives from nand2mario's `sdram.v` and stays GPL-3.0 (see its header). A design that includes that file is bound by the GPL-3.0 terms.
