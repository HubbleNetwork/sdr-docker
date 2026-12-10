#!/usr/bin/env bash
set -euo pipefail

FPGA_PATH="/usr/share/Nuand/bladeRF/hostedxA4.rbf"
WANT_FPGA="${BLADERF_FPGA_VERSION:-}"

if [ "${SDR_TYPE:-pluto}" = "bladerf" ]; then
    if bladeRF-cli -p 2>/dev/null | grep -q "bladeRF"; then
        HAVE_FPGA=$(bladeRF-cli -e version 2>/dev/null \
            | sed -n 's/^ *FPGA version: *\([0-9][0-9.]*\).*/\1/p')
        if [ -n "$WANT_FPGA" ] && [ "$HAVE_FPGA" != "$WANT_FPGA" ]; then
            echo "[entrypoint] bladeRF FPGA is '${HAVE_FPGA:-not loaded}', want ${WANT_FPGA} — loading ${FPGA_PATH}..."
            bladeRF-cli -l "$FPGA_PATH" || {
                echo "[entrypoint] WARNING: FPGA load failed. The bladeRF may need a power cycle."
                echo "[entrypoint] Continuing anyway — the app will retry on connection."
            }
        else
            echo "[entrypoint] bladeRF FPGA ${HAVE_FPGA} already loaded."
        fi
    else
        echo "[entrypoint] No bladeRF detected on USB — skipping FPGA load."
    fi
fi

exec "$@"
