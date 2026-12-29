/*
 * SdramCLI.ino - papilio_wishbone_sdram example
 *
 * Starts PapilioOS with the SDRAM commands. Open a serial terminal at 115200 baud and type 'sdram help',
 * or drive it from the Papilio Loader MCP (the sdram_* tools appear after app_connect).
 *
 * Hardware: Papilio Retrocade with a bitstream that has papilio_sdram_wb at 0x8000.
 * Build with -DENABLE_PAPILIO_OS (the template's platformio.ini already does).
 */

#include <Arduino.h>
#include <SPI.h>
#include <WishboneSPI.h>
#include <PapilioOS.h>
#include <PapilioSdram.h>
#include <PapilioSdramOS.h>

static const int kSpiClock = 1;
static const int kSpiMiso = 4;
static const int kSpiMosi = 2;
static const int kSpiChipSelect = 3;

SPIClass fpgaSPI;
PapilioSdram   sdram(0x8000);
PapilioSdramOS sdramOS(&sdram);   // registers the 'sdram' commands

void setup() {
    Serial.begin(115200);
    delay(1000);
    fpgaSPI.begin(kSpiClock, kSpiMiso, kSpiMosi, kSpiChipSelect);
    wishboneInit(&fpgaSPI, kSpiChipSelect);
    PapilioOS.begin();

    Serial.print("Waiting for the SDRAM...");
    if (sdram.begin(2000)) Serial.println(" ready");
    else                   Serial.println(" TIMEOUT (check the FPGA bitstream)");

    Serial.println("Type 'sdram help' for the SDRAM commands.");
}

void loop() {
    PapilioOS.handle();
    delay(10);
}
