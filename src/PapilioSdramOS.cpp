#include "PapilioSdramOS.h"

#ifdef ENABLE_PAPILIO_OS

PapilioSdramOS* PapilioSdramOS::_instance = nullptr;

PapilioSdramOS::PapilioSdramOS(PapilioSdram* device) : _device(device) {
    _instance = this;
    registerCommands();
}

void PapilioSdramOS::registerCommands() {
    // Addresses and data are hex words (a 0x prefix is fine); counts are decimal or 0x hex.
    static const PapilioArgSpec addrArg[]  = {{"addr", PAPILIO_ARG_STRING, true, "Hex word address, e.g. 0x10"}};
    static const PapilioArgSpec writeArgs[] = {
        {"addr", PAPILIO_ARG_STRING, true, "Hex word address"},
        {"data", PAPILIO_ARG_STRING, true, "Hex 16-bit value"},
    };
    static const PapilioArgSpec fillArgs[] = {
        {"addr", PAPILIO_ARG_STRING, true, "Hex word address"},
        {"count", PAPILIO_ARG_INT, true, "Number of words"},
        {"value", PAPILIO_ARG_STRING, true, "Hex 16-bit value"},
    };
    static const PapilioArgSpec dumpArgs[] = {
        {"addr", PAPILIO_ARG_STRING, true, "Hex word address"},
        {"count", PAPILIO_ARG_INT, false, "Words to show, 1-256 (default 16)"},
    };
    static const PapilioArgSpec verifyArgs[] = {
        {"pattern", PAPILIO_ARG_STRING, false, "walking, addr, random or fill (default walking)"},
        {"start", PAPILIO_ARG_STRING, false, "Hex start word address (default 0)"},
        {"size", PAPILIO_ARG_INT, false, "Words to test (default: to the end)"},
    };

    PapilioOS.registerCommand("sdram", "help",     handleHelp,     "Show all sdram commands", nullptr, 0, true, false);
    PapilioOS.registerCommand("sdram", "status",   handleStatus,   "Show SDRAM controller status", nullptr, 0, true, false);
    PapilioOS.registerCommand("sdram", "read",     handleRead,     "Read a 16-bit word", addrArg, 1, true, false);
    PapilioOS.registerCommand("sdram", "write",    handleWrite,    "Write a 16-bit word", writeArgs, 2, false, false);
    PapilioOS.registerCommand("sdram", "fill",     handleFill,     "Fill a region with a value", fillArgs, 3, false, false);
    PapilioOS.registerCommand("sdram", "dump",     handleDump,     "Hex dump of words", dumpArgs, 2, true, false);
    PapilioOS.registerCommand("sdram", "verify",   handleVerify,   "Hardware verify, waits for the result (long runs outlast a machine call: use verifystart)", verifyArgs, 3, false, false);
    PapilioOS.registerCommand("sdram", "verifystart",  handleVerifyStart,  "Start a hardware verify and return at once", verifyArgs, 3, false, false);
    PapilioOS.registerCommand("sdram", "verifyresult", handleVerifyResult, "Show whether the verify is running, and its result", nullptr, 0, true, false);
    PapilioOS.registerCommand("sdram", "tutorial", handleTutorial, "Interactive step-by-step walkthrough (people only)", nullptr, 0, true, true);
}

// ----------------------------------------------------------------
void PapilioSdramOS::handleHelp(int argc, char** argv) {
    PapilioOS.out().println("sdram commands:");
    PapilioOS.out().println("  status                        - controller state");
    PapilioOS.out().println("  read <addr>                   - read word at hex address");
    PapilioOS.out().println("  write <addr> <data>           - write word");
    PapilioOS.out().println("  fill <addr> <count> <value>   - fill region");
    PapilioOS.out().println("  dump <addr> [count=16]        - hex dump");
    PapilioOS.out().println("  verify [walking|addr|random|fill] [start=0] [size=all]");
    PapilioOS.out().println("  verifystart [pattern] [start] [size] - start a verify, return at once");
    PapilioOS.out().println("  verifyresult                  - running, PASS or FAIL");
    PapilioOS.out().println("  tutorial                      - guided walkthrough");
}

// ----------------------------------------------------------------
void PapilioSdramOS::handleStatus(int argc, char** argv) {
    if (!_instance) return;
    PapilioSdram* d = _instance->_device;
    PapilioOS.out().print("SDRAM status: ");
    if (d->isReady()) {
        PapilioOS.out().println("READY (init_done)");
    } else {
        PapilioOS.out().println("NOT READY (waiting for init_done)");
    }
    PapilioOS.out().printf("  Memory size:   %lu MB\r\n", d->getMemorySizeBytes() / (1024*1024));
    PapilioOS.out().printf("  Base address:  0x%04X\r\n", d->getBaseAddress());
    PapilioOS.out().printf("  Page size:     %u words (%u bytes)\r\n", SDRAM_PAGE_WORDS, SDRAM_PAGE_BYTES);
}

// ----------------------------------------------------------------
void PapilioSdramOS::handleRead(int argc, char** argv) {
    if (!_instance || argc < 2) {
        PapilioOS.out().println("Usage: sdram read <addr>");
        return;
    }
    uint32_t addr = strtoul(argv[1], nullptr, 16);
    uint16_t data = _instance->_device->readWord(addr);
    PapilioOS.out().printf("  [0x%06lX] = 0x%04X (%u)\r\n", addr, data, data);
}

// ----------------------------------------------------------------
void PapilioSdramOS::handleWrite(int argc, char** argv) {
    if (!_instance || argc < 3) {
        PapilioOS.out().println("Usage: sdram write <addr> <data>");
        return;
    }
    uint32_t addr = strtoul(argv[1], nullptr, 16);
    uint16_t data = (uint16_t)strtoul(argv[2], nullptr, 16);
    _instance->_device->writeWord(addr, data);
    PapilioOS.out().printf("  Wrote 0x%04X to [0x%06lX]\r\n", data, addr);
}

// ----------------------------------------------------------------
void PapilioSdramOS::handleFill(int argc, char** argv) {
    if (!_instance || argc < 4) {
        PapilioOS.out().println("Usage: sdram fill <addr> <count> <value>");
        return;
    }
    uint32_t addr  = strtoul(argv[1], nullptr, 16);
    uint32_t count = strtoul(argv[2], nullptr, 0);
    uint16_t val   = (uint16_t)strtoul(argv[3], nullptr, 16);
    _instance->_device->fill(addr, count, val);
    PapilioOS.out().printf("  Filled %lu words at 0x%06lX with 0x%04X\r\n", count, addr, val);
}

// ----------------------------------------------------------------
void PapilioSdramOS::handleDump(int argc, char** argv) {
    if (!_instance || argc < 2) {
        PapilioOS.out().println("Usage: sdram dump <addr> [count=16]");
        return;
    }
    uint32_t addr  = strtoul(argv[1], nullptr, 16);
    uint32_t count = (argc >= 3) ? strtoul(argv[2], nullptr, 0) : 16;
    if (count > 256) count = 256;

    PapilioSdram* d = _instance->_device;
    for (uint32_t i = 0; i < count; i++) {
        if ((i % 8) == 0) PapilioOS.out().printf("  %06lX: ", addr + i);
        PapilioOS.out().printf("%04X ", d->readWord(addr + i));
        if ((i % 8) == 7) PapilioOS.out().println("");
    }
    if (count % 8 != 0) PapilioOS.out().println("");
}

// ----------------------------------------------------------------
const char* PapilioSdramOS::patternName(SdramPattern p) {
    switch (p) {
        case SDRAM_PAT_WALKING: return "walking-ones";
        case SDRAM_PAT_ADDR:    return "address-as-data";
        case SDRAM_PAT_RANDOM:  return "pseudo-random";
        case SDRAM_PAT_FILL:    return "fill(0xA5A5)";
        default:                return "unknown";
    }
}

SdramPattern PapilioSdramOS::parsePattern(const char* s) {
    if (!s) return SDRAM_PAT_WALKING;
    if (strncmp(s, "addr",   4) == 0) return SDRAM_PAT_ADDR;
    if (strncmp(s, "random", 6) == 0) return SDRAM_PAT_RANDOM;
    if (strncmp(s, "fill",   4) == 0) return SDRAM_PAT_FILL;
    return SDRAM_PAT_WALKING;
}

void PapilioSdramOS::handleVerify(int argc, char** argv) {
    if (!_instance) return;
    PapilioSdram* d   = _instance->_device;
    SdramPattern  pat = (argc >= 2) ? parsePattern(argv[1]) : SDRAM_PAT_WALKING;
    uint32_t      start = (argc >= 3) ? strtoul(argv[2], nullptr, 16) : 0;
    uint32_t      size  = (argc >= 4) ? strtoul(argv[3], nullptr, 0) : SDRAM_TOTAL_WORDS;

    PapilioOS.out().printf("  Starting hardware verify: %s from 0x%06lX, %lu words...\r\n",
                     patternName(pat), start, size);
    d->startVerify(pat, start, size);

    uint32_t t0 = millis();
    while (d->verifyRunning()) {
        delay(100);
        PapilioOS.out().print(".");
    }
    uint32_t elapsed = millis() - t0;
    PapilioOS.out().println("");
    PapilioOS.out().printf("  Done in %lu ms. Result: %s\r\n", elapsed,
                     d->verifyPassed() ? "PASS" : "FAIL");
    if (!d->verifyPassed()) {
        PapilioOS.out().printf("  First failure at word address: 0x%06lX\r\n", d->verifyFailAddress());
    }
}

// ----------------------------------------------------------------
void PapilioSdramOS::handleVerifyStart(int argc, char** argv) {
    if (!_instance) return;
    PapilioSdram* d = _instance->_device;
    SdramPattern pat = (argc >= 2) ? parsePattern(argv[1]) : SDRAM_PAT_WALKING;
    uint32_t start = (argc >= 3) ? strtoul(argv[2], nullptr, 16) : 0;
    uint32_t size  = (argc >= 4) ? strtoul(argv[3], nullptr, 0) : SDRAM_TOTAL_WORDS;
    d->startVerify(pat, start, size);
    PapilioOS.out().printf("  Verify started: %s from 0x%06lX, %lu words. Use sdram verifyresult.\r\n", patternName(pat), start, size);
}

void PapilioSdramOS::handleVerifyResult(int argc, char** argv) {
    if (!_instance) return;
    PapilioSdram* d = _instance->_device;
    if (d->verifyRunning()) {
        PapilioOS.out().println("  Verify: running");
        return;
    }
    if (d->verifyPassed()) PapilioOS.out().println("  Verify: PASS");
    else PapilioOS.out().printf("  Verify: FAIL, first failure at word address 0x%06lX\r\n", d->verifyFailAddress());
}

void PapilioSdramOS::handleTutorial(int argc, char** argv) {
    if (!_instance) return;
    PapilioSdram* d = _instance->_device;

    PapilioOS.out().println("\r\n=== SDRAM Tutorial ===");
    PapilioOS.out().println("This tutorial walks through using the external SDRAM on your Papilio Retrocade.");
    PapilioOS.out().println("Type 'exit' at any prompt to quit.\r\n");

    // Step 1: Check status
    PapilioOS.out().println("Step 1: Check that the SDRAM controller has initialized.");
    PapilioOS.out().println("  Try: sdram status");
    PapilioOS.out().println("  The SDRAM needs ~200µs to initialize after power-up.");
    if (!d->isReady()) {
        PapilioOS.out().println("  [WARNING] SDRAM is not yet ready. Check FPGA bitstream and hardware.");
    } else {
        PapilioOS.out().println("  [OK] SDRAM is ready.");
    }

    // Step 2: Write and read back
    PapilioOS.out().println("\r\nStep 2: Write and read a word.");
    PapilioOS.out().println("  Writing 0xBEEF to address 0x000010...");
    d->writeWord(0x000010, 0xBEEF);
    uint16_t v = d->readWord(0x000010);
    PapilioOS.out().printf("  Read back: 0x%04X  %s\r\n", v,
                     (v == 0xBEEF) ? "[PASS]" : "[FAIL - check FPGA]");

    // Step 3: Memory verification
    PapilioOS.out().println("\r\nStep 3: Run hardware memory verification (small region).");
    PapilioOS.out().println("  Testing first 1024 words with walking-ones pattern...");
    bool ok = d->verify(SDRAM_PAT_WALKING, 0, 1024);
    PapilioOS.out().printf("  Result: %s\r\n", ok ? "PASS" : "FAIL");

    // Step 4: Full verify
    PapilioOS.out().println("\r\nStep 4: Run a full 32 MB verify (this takes ~1 second).");
    PapilioOS.out().println("  Try: sdram verify addr");
    PapilioOS.out().println("  While running, the HDMI display will continue unaffected.");

    PapilioOS.out().println("\r\n=== Tutorial complete ===");
    PapilioOS.out().println("Commands to explore further:");
    PapilioOS.out().println("  sdram dump 0 32         - Inspect first 32 words");
    PapilioOS.out().println("  sdram fill 0 1000 DEAD  - Fill region");
    PapilioOS.out().println("  sdram verify random     - Pseudo-random pattern test");
}

#endif // ENABLE_PAPILIO_OS
