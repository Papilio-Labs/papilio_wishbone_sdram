#!/bin/bash
# Pack an OSS build into a loadable .bin. usage: pack_oss.sh <build dir>
# Dual-purpose pins freed as GPIO exactly like the Gowin DDR3 baseline script does
# (mspi, sspi, ready, done, i2c, cpu); jtag stays on.
set -e
D=$1
export PATH=/c/oss-cad-suite/lib:/c/oss-cad-suite/bin:$PATH
cd "$D"
gowin_pack -d GW2A-18 -o top.fs --sspi_as_gpio --mspi_as_gpio --ready_as_gpio --done_as_gpio --i2c_as_gpio --cpu_as_gpio top_pnr.json
python - <<'PY'
bits="".join(l.strip() for l in open("top.fs") if l.strip() and not l.startswith("//"))
assert len(bits)%8==0
open("top.bin","wb").write(int(bits,2).to_bytes(len(bits)//8,"big"))
print("top.bin", len(bits)//8, "bytes")
PY
