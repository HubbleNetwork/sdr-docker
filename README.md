# sdr-docker

[![CI](https://github.com/HubbleNetwork/sdr-docker/actions/workflows/ci.yml/badge.svg)](https://github.com/HubbleNetwork/sdr-docker/actions/workflows/ci.yml)
[![Docker](https://github.com/HubbleNetwork/sdr-docker/actions/workflows/docker.yml/badge.svg)](https://github.com/HubbleNetwork/sdr-docker/actions/workflows/docker.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

Live rolling spectrogram and packet decoder for SDR devices.  Streams IQ data,
displays a real-time spectrogram, decodes packets, and supports full-duplex TX —
all served as a web dashboard on port **8050**.

Uses [hubble-satnet-decoder](https://github.com/hubblenetwork/hubble-satnet-decoder) for packet
detection and decoding.

## Supported SDR devices

| Device | Interface | Notes |
|--------|-----------|-------|
| **[ADALM-PLUTO (PlutoSDR)](https://www.analog.com/en/resources/evaluation-hardware-and-software/evaluation-boards-kits/adalm-pluto.html#eb-overview)** | Ethernet (`ip:192.168.2.1`) or USB | Default. USB on Mac requires NCM firmware (see below) |
| **[Nuand bladeRF 2.0 Micro A4](https://www.nuand.com/product/bladerf-xa4/)** | USB | Set `SDR_TYPE=bladerf` |

All SDR hardware is accessed through a **single code path**: GNU Radio's
`gr-soapy` block, which wraps SoapySDR.  Adding support for a new device
(RTL-SDR, HackRF, LimeSDR, USRP, …) requires only a SoapySDR module for
that device — zero application code changes.

## Architecture

| Component | Process / Thread | Description |
|-----------|-----------------|-------------|
| **SDR RX** | GNU Radio flowgraph (C++ threads) | `soapy.source` → custom sink that writes into a 2 s shared-memory circular buffer |
| **Processor** | separate OS process | Every 0.5 s: compute spectrogram chunk, render 10 s image, decode. Runs in its own process to avoid GIL contention with the RX thread |
| **Flask server** | main process | Serves web dashboard + JSON API on port 8050 |

### Data flow

```
                      Main Process                          Processor Process
                      ────────────                          ─────────────────
SDR ──gr-soapy──> BufferSink ──> shared-memory IQ buffer ──> 0.5 s chunk ──> spectrogram
                                   (2 s circular)           1.0 s chunk ──> detection + decode
                                                                              │
                                                                         result_queue
                                                                              │
                  Flask (/api/status, /api/packets) <── drain thread <────────┘
```

### Project structure

```
src/stream_web/
├── config.py          # SDR / display constants (protocol constants via hubble-satnet-decoder)
├── gnuradio_rx.py     # GNU Radio RX flowgraph: soapy.source → BufferSink
├── gnuradio_tx.py     # GNU Radio TX flowgraph: soapy.sink (tone / packet file)
├── sdr.py             # Re-exports rx_loop
├── spectrogram.py     # Spectrogram image rendering (computation via hubble-satnet-decoder)
├── processor.py       # Processing loop (runs in separate OS process)
├── hitl.py            # Posts decoded packets to the HITL log harvester
├── app.py             # Flask app, RX/TX routes, API endpoints, orchestration
├── templates/
│   └── index.html     # Dashboard HTML
└── static/
    └── style.css      # Dashboard CSS
```

## Dependencies

The application has two layers of dependencies:

| Layer | What | How to install |
|-------|------|----------------|
| **Python packages** (pip) | hubble-satnet-decoder, flask, numpy, scipy, matplotlib, Pillow | `pip install -e .` |
| **System libraries** (apt / brew / source) | GNU Radio >= 3.9, SoapySDR, per-device SoapySDR modules, device libraries | See platform-specific sections below |

GNU Radio and SoapySDR ship Python bindings that are installed system-wide
(not via pip).  To make them visible inside a virtualenv, always create the
venv with `--system-site-packages`:

```shell
python3 -m venv --system-site-packages .venv
```

The **Dockerfile** serves as the canonical reference for all system-level
dependencies and their build steps.

### Per-SDR system dependencies

| SDR | Device library | SoapySDR module | Notes |
|-----|---------------|-----------------|-------|
| PlutoSDR | libiio (>= 0.23), libad9361-iio | [SoapyPlutoSDR](https://github.com/pothosware/SoapyPlutoSDR) (build from source) | `apt install` on Linux; build both libs from source on macOS |
| bladeRF 2.0 | libbladerf | [SoapyBladeRF](https://github.com/pothosware/SoapyBladeRF) (`soapysdr-module-bladerf` or build from source) | libbladeRF, FPGA and FX3 firmware versions must match — see [bladeRF FPGA / libbladeRF version mismatch](#bladerf-fpga--libbladerf-version-mismatch) |

---

## Quick start

### Environment variables

| Variable | Default | Description |
|----------|---------|-------------|
| `SDR_TYPE` | `pluto` | SDR backend: `pluto` or `bladerf` |
| `PLUTO_URI` | `ip:192.168.2.1` | PlutoSDR connection URI (e.g. `ip:192.168.2.1` or `usb:`) |
| `BLADERF_SERIAL` | *(empty)* | Optional bladeRF serial number for multi-device setups |
| `HITL_ANNOTATE` | *(off)* | `1` posts every decoded phy v1 packet, and each one that was detected but failed to decode, to the HITL log harvester (see [HITL harvester annotations](#hitl-harvester-annotations)) |
| `HITL_HARVESTER_SOCKET` | `/run/hitl/harvester.sock` | The harvester's Unix socket |

---

## Setup — Docker on Linux

Docker is the recommended way to run on Linux.  It works for **both SDR
devices**, over **Ethernet or USB**.

### 1. Install Docker

Official instructions: <https://docs.docker.com/engine/install/>

Quick install with the convenience script:

```shell
curl -fsSL https://get.docker.com -o get-docker.sh
sudo sh ./get-docker.sh
sudo usermod -aG docker $USER
```

Log out and back in, then verify:

```shell
groups | grep docker
```

### 2. Clone and build

```shell
git clone https://github.com/HubbleNetwork/sdr-docker.git
cd sdr-docker/
docker build -t sdr-docker .
```

> **Non-x86 architectures:** download the correct libiio `.deb` from
> [libiio releases](https://github.com/analogdevicesinc/libiio/releases/tag/v0.26)
> and update the `wget` line in the [Dockerfile](./Dockerfile).

### 3. Run

Always pass `--init` (Compose: `init: true`). The app's PID 1 is a small
supervisor (`run_stream.py`) that restarts it when the SDR drops; it doesn't
reap processes it didn't start, so a worker process left behind by a crash
would stay a zombie. `--init` makes Docker's `tini` PID 1, which reaps them.

#### PlutoSDR over Ethernet (default)

No special flags needed — the container reaches Pluto at `192.168.2.1` via the
host network stack:

```shell
docker run --init --restart unless-stopped -d -p 8050:8050 sdr-docker
```

Or use the pre-built image from GitHub Container Registry:

```shell
docker run --init --restart unless-stopped -d -p 8050:8050 ghcr.io/hubblenetwork/sdr-docker:latest
```

To use a different Pluto IP:

```shell
docker run --init --restart unless-stopped -d -p 8050:8050 \
  -e PLUTO_URI=ip:192.168.3.1 sdr-docker
```

#### PlutoSDR over USB

Pass the USB bus into the container:

```shell
docker run --init --restart unless-stopped -d -p 8050:8050 \
  --privileged \
  -e PLUTO_URI=usb: \
  sdr-docker
```

Or, for tighter security, map only `/dev/bus/usb`:

```shell
docker run --init --restart unless-stopped -d -p 8050:8050 \
  --device=/dev/bus/usb \
  -e PLUTO_URI=usb: \
  sdr-docker
```

#### bladeRF Micro A4 (USB)

```shell
docker run --init --restart unless-stopped -d -p 8050:8050 \
  --privileged \
  -e SDR_TYPE=bladerf \
  sdr-docker
```

> The image builds libbladeRF 2.6.0 (Nuand release 2025.10) and bundles FPGA
> v0.16.0, so the bladeRF needs **FX3 firmware >= 2.6.0** — see
> [bladeRF FPGA / libbladeRF version mismatch](#bladerf-fpga--libbladerf-version-mismatch).
> The entrypoint loads the FPGA whenever the bladeRF has no FPGA or a
> different version loaded — no manual `bladeRF-cli` step needed. Override with
> `--build-arg BLADERF_FPGA_VERSION=… --build-arg BLADERF_FPGA_SHA256=…`.

> **Why `--restart unless-stopped`?**  See
> [Connection recovery](#connection-recovery-auto-restart) below.

### 4. Docker Compose (development)

```shell
docker build -t sdr-docker .

# PlutoSDR over Ethernet (default):
docker compose up

# PlutoSDR over USB:
SDR_TYPE=pluto PLUTO_URI=usb: docker compose up

# bladeRF:
SDR_TYPE=bladerf docker compose up
```

> **USB passthrough with Compose:** uncomment the `privileged: true` or
> `devices:` section in [`compose.yml`](./compose.yml).

### 5. Open the dashboard

Navigate to <http://localhost:8050> in a browser.

### 6. Stop

```shell
docker ps
docker kill <container_id>
```

---

## Setup — Native on macOS

Docker Desktop for Mac runs Linux inside a VM, which makes USB device
passthrough unreliable.  **Running natively is recommended on macOS** for both
PlutoSDR (USB) and bladeRF.

### Prerequisites

Install GNU Radio and base SDR support via Homebrew:

```shell
brew install gnuradio libusb cmake
```

This installs GNU Radio 3.10+ with gr-soapy (the unified SDR backend) and
SoapySDR.  Both are linked to the Homebrew Python (currently 3.14).

**For PlutoSDR**, build libiio, libad9361-iio, and SoapyPlutoSDR from source
(none are available as Homebrew formulae):

```shell
# 1. Build libiio from source
#    -DOSX_FRAMEWORK=OFF is critical — without it cmake produces a .framework
#    bundle that requires root to install and causes rpath issues downstream.
git clone --depth 1 --branch v0.25 https://github.com/analogdevicesinc/libiio.git
cd libiio && mkdir build && cd build
cmake .. -DCMAKE_INSTALL_PREFIX=/opt/homebrew \
         -DWITH_TESTS=OFF -DWITH_SERIAL_BACKEND=OFF \
         -DOSX_PACKAGE=OFF -DOSX_FRAMEWORK=OFF
make -j$(sysctl -n hw.ncpu) && make install
cd ../..

# 2. Build libad9361-iio (AD9361 transceiver support library)
#    Same -DOSX_FRAMEWORK=OFF requirement as libiio.
git clone --depth 1 https://github.com/analogdevicesinc/libad9361-iio.git
cd libad9361-iio && mkdir build && cd build
cmake .. -DCMAKE_INSTALL_PREFIX=/opt/homebrew \
         -DOSX_PACKAGE=OFF -DOSX_FRAMEWORK=OFF
make -j$(sysctl -n hw.ncpu) && make install
cd ../..

# 3. Build SoapyPlutoSDR module
git clone --depth 1 https://github.com/pothosware/SoapyPlutoSDR.git
cd SoapyPlutoSDR && mkdir build && cd build
cmake .. -DCMAKE_INSTALL_PREFIX=/opt/homebrew
make -j$(sysctl -n hw.ncpu) && make install
cd ../..

# 4. Fix dynamic library paths (macOS rpath issue)
#    Even with -DOSX_FRAMEWORK=OFF, the built binaries sometimes end up with
#    framework-style references (@rpath/iio.framework/...) instead of dylib
#    references.  These install_name_tool commands patch them to use the
#    correct dylib names and add /opt/homebrew/lib to the rpath search.
for lib in \
  /opt/homebrew/lib/libad9361.0.2.dylib \
  /opt/homebrew/lib/SoapySDR/modules0.8/libPlutoSDRSupport.so; do
  install_name_tool -change \
    "@rpath/iio.framework/Versions/0.25/iio" \
    "@rpath/libiio.0.dylib" "$lib" 2>/dev/null
  install_name_tool -add_rpath /opt/homebrew/lib "$lib" 2>/dev/null
done

# 5. Clean up source trees
rm -rf libiio libad9361-iio SoapyPlutoSDR

# Verify:
SoapySDRUtil --find="driver=plutosdr"
```

> **Why not `sudo make install`?** On Apple Silicon Macs, `/opt/homebrew` is
> owned by the user, so `sudo` is not needed.  If you see permission errors,
> prefix the `make install` commands with `sudo`.

**For bladeRF Micro A4**, install libbladerf and build SoapyBladeRF:

```shell
brew install libbladerf

# Build SoapyBladeRF module
git clone --depth 1 https://github.com/pothosware/SoapyBladeRF.git
cd SoapyBladeRF && mkdir build && cd build
cmake .. -DCMAKE_INSTALL_PREFIX=/opt/homebrew
make -j$(sysctl -n hw.ncpu) && make install
cd ../.. && rm -rf SoapyBladeRF

# Flash FPGA to auto-load (one-time — persists across power cycles).
# Pick the FPGA that matches your libbladeRF (see troubleshooting below).
wget https://www.nuand.com/fpga/v0.14.0/hostedxA4.rbf -O /tmp/hostedxA4.rbf
bladeRF-cli -L /tmp/hostedxA4.rbf

# Verify:
SoapySDRUtil --find="driver=bladerf"
```

**Verifying all modules loaded:**

```shell
SoapySDRUtil --info
# Should list "Available factories... bladerf, plutosdr, rtlsdr"
# If a module shows "dlopen() failed", check the error for missing libraries.
```

### Install Python dependencies

Use a venv with `--system-site-packages` so the Homebrew-installed GNU Radio
and SoapySDR Python bindings are visible inside the venv:

```shell
cd sdr-docker/
python3 -m venv --system-site-packages .venv
source .venv/bin/activate
pip install -e .
```

> **Why `--system-site-packages`?** GNU Radio's Python bindings are installed
> system-wide by Homebrew (into Python 3.14's `site-packages`).  A standard
> venv isolates from system packages and would not see them.  The
> `--system-site-packages` flag allows the venv to fall through to the system
> packages for anything not installed locally.

### Run

**PlutoSDR over USB:**

```shell
PLUTO_URI=usb: python3 run_stream.py
```

**PlutoSDR over Ethernet** (requires NCM firmware — see troubleshooting below):

```shell
python3 run_stream.py
```

**bladeRF Micro A4:**

```shell
SDR_TYPE=bladerf python3 run_stream.py
```

Open <http://localhost:8050>.

---

## Setup — Native on Linux

Running natively (without Docker) on Linux follows the same pattern.

### Prerequisites

```shell
sudo apt update
sudo apt install -y python3-pip python3-venv git

# GNU Radio (with gr-soapy built in) — available in Ubuntu 22.04+ repos.
# For older distros, add the PPA: sudo add-apt-repository -y ppa:gnuradio/gnuradio-releases
sudo apt install -y gnuradio

# SoapySDR runtime and development files
sudo apt install -y libsoapysdr-dev python3-soapysdr

# Build tools (needed to compile SoapySDR device modules from source)
sudo apt install -y cmake g++
```

**PlutoSDR support** (libiio and libad9361 are available as system packages on Linux):

```shell
sudo apt install -y libiio-dev libiio-utils libad9361-dev

git clone --depth 1 https://github.com/pothosware/SoapyPlutoSDR.git
cd SoapyPlutoSDR && mkdir build && cd build
cmake .. && make -j$(nproc) && sudo make install
cd ../.. && rm -rf SoapyPlutoSDR
sudo ldconfig
```

If using **PlutoSDR over USB**, add a udev rule for non-root access:

```shell
echo 'SUBSYSTEM=="usb", ATTR{idVendor}=="0456", ATTR{idProduct}=="b673", MODE="0666"' \
  | sudo tee /etc/udev/rules.d/53-plutosdr.rules
sudo udevadm control --reload-rules && sudo udevadm trigger
```

Verify:

```shell
# PlutoSDR reachable (should list Analog Devices PlutoSDR):
iio_info -s

# SoapySDR sees the module:
SoapySDRUtil --find="driver=plutosdr"
```

**bladeRF support** (optional):

```shell
sudo apt install -y libbladerf-dev libbladerf2 bladerf

git clone --depth 1 https://github.com/pothosware/SoapyBladeRF.git
cd SoapyBladeRF && mkdir build && cd build
cmake .. && make -j$(nproc) && sudo make install
cd ../.. && rm -rf SoapyBladeRF
sudo ldconfig
```

**USB permissions** — add a udev rule so the bladeRF is accessible without
root:

```shell
echo 'SUBSYSTEM=="usb", ATTR{idVendor}=="2cf0", MODE="0666"' \
  | sudo tee /etc/udev/rules.d/53-bladerf.rules
sudo udevadm control --reload-rules && sudo udevadm trigger
```

Unplug and re-plug the bladeRF after applying.

**FPGA bitstream** — the bladeRF 2.0 needs an FPGA image loaded at each
power-on.  Flash it to auto-load so this is handled permanently.  Use the
FPGA that matches your libbladeRF — v0.14.0 for Ubuntu 22.04's libbladeRF
2.4.x (see [bladeRF FPGA / libbladeRF version mismatch](#bladerf-fpga--libbladerf-version-mismatch)):

```shell
wget https://www.nuand.com/fpga/v0.14.0/hostedxA4.rbf -O /tmp/hostedxA4.rbf
bladeRF-cli -L /tmp/hostedxA4.rbf
```

> Capital `-L` writes the FPGA image to flash so it loads automatically on
> every power-on.  If you skip this step, the app will fail on first connect
> and leave the bladeRF in a bad state requiring a power cycle.

Verify with `SoapySDRUtil --info` — you should see `plutosdr` and/or
`bladerf` listed under "Available factories".

### Install and run

```shell
cd sdr-docker/

# --system-site-packages is required so the venv can see
# GNU Radio and SoapySDR Python bindings installed by apt
python3 -m venv --system-site-packages .venv
source .venv/bin/activate
pip install -e .
```

> **NumPy constraint:** `pyproject.toml` pins `numpy>=1.26,<2`.  The GNU Radio
> packages from apt (and Homebrew) are compiled against the NumPy 1.x ABI.
> If NumPy 2.x is installed, `import gnuradio` will fail with
> `_ARRAY_API not found`.

> **GNU Radio vmcircbuf warning:** on native Linux you may see
> `vmcircbuf_prefs::get :error: …/vmcircbuf_default_factory: No such file`.
> This is harmless (GNU Radio falls back automatically), but to silence it:
> ```shell
> mkdir -p ~/.gnuradio/prefs
> echo "shm_open" > ~/.gnuradio/prefs/vmcircbuf_default_factory
> ```

```shell
# PlutoSDR (Ethernet, default):
python3 run_stream.py

# PlutoSDR (USB):
PLUTO_URI=usb: python3 run_stream.py

# bladeRF Micro A4:
SDR_TYPE=bladerf python3 run_stream.py
```

---

## Configuration

All tuneable parameters live in
[`src/stream_web/config.py`](src/stream_web/config.py).  Key settings:

| Parameter | Default | Description |
|-----------|---------|-------------|
| `SDR_TYPE` | `pluto` | SDR backend (`pluto` or `bladerf`) |
| `PLUTO_URI` | `ip:192.168.2.1` | PlutoSDR connection URI |
| `CENTER_FREQ_HZ` | 2.482754875 GHz | Centre frequency |
| `SAMPLE_RATE` | 781 250 Hz | ADC sample rate |
| `RX_INITIAL_GAIN_DB` | 20 | Initial RX gain (adjustable from the UI) |
| `FLASK_PORT` | 8050 | Web server port |
| `SPEC_DURATION_S` | 10.0 | Rolling spectrogram window |
| `DECODE_INTERVAL_S` | 0.5 | Decode cycle interval |

## Web dashboard

The dashboard auto-refreshes every 500 ms and provides:

- **Live spectrogram** — 10 s rolling window with coloured detection boxes
  (orange = PHY v-1, red = PHY v1).
- **Decodes tab** — per-device summary: PHY version, device ID, chipset, RSSI,
  frequency delta, last 10 sequence numbers, last-seen timestamp.
- **Statistics tab** — per-chipset decode success rates.
- **Signal Viewer** — view time-domain + spectrogram plots per device or per
  chipset. Includes symbol timing, frequency labels, and full decode diagnostics.
  Can capture failures for a specific chipset to aid debugging.
- **Gain control** — adjust RX gain from the browser.
- **LO control** — adjust LO frequency in 1 kHz increments.
- **TX Control** — transmit a CW tone or play back IQ files, with attenuation
  control.  Full-duplex (TX runs simultaneously with RX).

### Packet feed API (`/api/packets`)

A poll-and-drain JSONL endpoint for external agents / scripts.  Each call
returns all packets decoded since the last call, one JSON object per line,
then clears the buffer.

**Response format** (`application/x-ndjson`):

```json
{"device_id": "0xBBAABB01", "seq_num": 155, "device_type": "silabs", "timestamp": 1709571234.567, "rssi_dB": -30.6, "channel_num": 13, "freq_offset_hz": 20902.0, "payload_b64": "AQIDBAUGBwgJCgsMDQ=="}
{"device_id": "0xBBAABB01", "seq_num": 156, "device_type": "silabs", "timestamp": 1709571235.102, "rssi_dB": -31.2, "channel_num": 10, "freq_offset_hz": 20910.5, "payload_b64": "AQIDBAUGBwgJCgsMDQ=="}
```

**Fields:**

| Field | Description |
|-------|-------------|
| `device_id` | Network ID as hex string |
| `seq_num` | Packet sequence number |
| `device_type` | Chipset name (e.g. `silabs`, `nordic`, `ti`) |
| `timestamp` | Unix epoch (float, seconds) |
| `rssi_dB` | Signal energy in dBFS |
| `channel_num` | Frequency channel from the decoded header |
| `freq_offset_hz` | Measured frequency offset from nominal channel center (Hz) |
| `payload_b64` | Packet payload as base64-encoded string (empty if no payload) |

**CLI examples:**

```bash
# One-shot: fetch all new packets
curl -s http://localhost:8050/api/packets

# Continuous polling (every 2 seconds), append to JSONL file
while true; do curl -s http://localhost:8050/api/packets >> decodes.jsonl; sleep 2; done

# Pretty-print with jq
curl -s http://localhost:8050/api/packets | jq .

# Filter for a specific device
curl -s http://localhost:8050/api/packets | jq 'select(.device_id == "0xBBAABB01")'

# Monitor in real-time with watch
watch -n 2 'curl -s http://localhost:8050/api/packets | jq .'
```

### HITL harvester annotations

On a HITL hub, the [hitl-log-harvester](https://github.com/HubbleNetwork/hitl-log-harvester)
logs each board's serial output to the warehouse (`dw.hitl_test_runner_logs`), including
the firmware's `HBLR1` `sat_tx` record for every satellite packet a board sends. With
`HITL_ANNOTATE=1`, every phy v1 packet the SDR decodes is posted to the harvester's
`POST /annotations` as a row with `kind='annotation'`, `name='sat_rx'` and
`requester='sdr-docker'`, so each received packet can be matched to the board that sent it.

Mount the harvester's socket folder into the container:

```shell
docker run --init --restart unless-stopped -d -p 8050:8050 \
  -v /run/hitl:/run/hitl -e HITL_ANNOTATE=1 sdr-docker
```

With Compose, set `HITL_ANNOTATE=1` in the environment and uncomment the `/run/hitl`
volume in [`compose.yml`](./compose.yml).

`data` uses the device record's key names and formats, so the match is on
`(eid, seq, tag)`, plus `ch0` against the device's `ch[0]`:

| Key | Meaning |
|-----|---------|
| `evt` | Always `sat_rx` |
| `seq` | Sequence number (10 bits), as the device's `seq` |
| `eid` | Network/ephemeral ID, 8 lowercase hex digits, as the device's `eid` |
| `tag` | Authentication tag, 8 lowercase hex digits, as the device's `tag` |
| `ch0` | Channel of the first frame (the device's `ch[0]`) |
| `phy_ver` | PHY version, always 1: legacy v-1 packets are not posted, since they can't match a device record |
| `rx_start_utc` | Rough time the packet started on air, from the host clock. Late by the RX buffering latency (tens to hundreds of ms) and by any sample drop after the packet |
| `decoded_utc` | When the decode finished |
| `energy_db`, `freq_delta_hz`, `chipset` | Signal level, frequency offset, chipset estimate |
| `rs_corr_header`, `rs_corr_pdu` | Reed-Solomon corrections |
| `num_pdu_symbols`, `payload_bytes`, `payload_hex` | PDU size and payload (`payload_hex` has `2 × payload_bytes` digits) |
| `hdr_syms_rx`, `pdu_syms_rx` | Header and PDU codewords as received, before Reed-Solomon correction: two hex digits per 6-bit symbol. The PDU is de-whitened, so it lines up symbol for symbol with the codeword RS corrects and with the device's `sym` (see below) |
| `hdr_err_pos`, `pdu_err_pos` | Symbol positions in those codewords that RS corrected (`[]` when none). RS can "correct" to the wrong codeword when there are too many errors, so for ground truth compare with the device's `sym` |
| `sdr`, `center_freq_hz` | Receiver, and the LO it was tuned to when the packet was decoded |

The received codewords and error positions need hubble-satnet-decoder 1.3 or later;
with an older decoder they are left out. The `*_err_pos` lists are SUPER arrays:
`GET_ARRAY_LENGTH(rx.extra.data.pdu_err_pos)` counts them, `rx.extra.data.pdu_err_pos[0]`
indexes them.

`device` and `extra` are SUPER columns, so use dot paths rather than
`JSON_EXTRACT_PATH_TEXT`, and quote `"tag"` (a reserved word). A sequence number wraps
every 1024 packets, and the SDK may send the same packet (same `eid`, `seq` and `tag`)
again 10–20 s later on other channels. So match `ch0` too and keep the time window
narrow: the annotation is written about 0–2.5 s after the device's line. Bound both
sides by time as well, so Redshift can skip blocks (the table is sorted by `host_rx_utc`):

```sql
SELECT tx.hostname, tx.port, tx.device.tx::INT AS tx_index,
       tx.host_rx_utc AS tx_utc, rx.host_rx_utc AS rx_utc,
       rx.extra.data.energy_db::FLOAT AS energy_db
FROM dw.hitl_test_runner_logs tx
JOIN dw.hitl_test_runner_logs rx
  ON rx.hostname = tx.hostname
 AND rx.kind = 'annotation'
 AND rx.extra.name::VARCHAR = 'sat_rx'
 AND rx.extra.data.eid::VARCHAR = tx.device.eid::VARCHAR
 AND rx.extra.data.seq::BIGINT = tx.seq
 AND rx.extra.data."tag"::VARCHAR = tx.device."tag"::VARCHAR
 AND rx.extra.data.ch0::INT = tx.device.ch[0]::INT
 AND rx.host_rx_utc BETWEEN tx.host_rx_utc - INTERVAL '3 seconds'
                        AND tx.host_rx_utc + INTERVAL '5 seconds'
WHERE tx.kind = 'record' AND tx.evt = 'sat_tx'
  AND tx.host_rx_utc > DATEADD(day, -1, GETDATE())
  AND rx.host_rx_utc > DATEADD(day, -1, GETDATE());
```

#### Which symbols were received wrong

The device's `sat_tx` record has `sym`: the PDU codeword it sent, before whitening, two hex
digits per symbol, the same format as `pdu_syms_rx`. Comparing the two pair by pair
(characters `2i`, `2i+1` are symbol `i`) gives the symbols the SDR got wrong, whether RS
corrected them or not. Whitening is a per-symbol XOR, so the positions are the same on
air; to see how far off a received tone was (in FSK bins), XOR both sides with the
whitening sequence for `ch0` (`hubble_satnet_decoder.whitening.lfsr7_symbols(ch0, n)`)
first. The device doesn't log the header.

```sql
SELECT tx.port, tx.seq, tx.device.sym::VARCHAR AS sent,
       rx.extra.data.pdu_syms_rx::VARCHAR AS received,
       rx.extra.data.pdu_err_pos AS rs_corrected
FROM ...  -- the sat_tx / sat_rx join above
```

#### Packets that failed to decode: `sat_rx_fail`

A phy v1 packet whose preamble and header were found but whose PDU failed Reed-Solomon
correction is posted as `name='sat_rx_fail'`, once per packet. Each real packet also
triggers false ("phantom") detections inside its own data symbols, and overlapping decode
windows see each packet two or three times, so failures are filtered first (see
`src/stream_web/rx_failures.py`):

- only `pdu_fail` is reported. `header_fail` is tracked, so it still absorbs its own
  phantoms and gives way to a `pdu_fail` of the same packet in a later window, but it isn't
  posted: on air most header failures arrive at full strength (median −43 dB against
  −69 dB for `pdu_fail`), so they are mostly false detections, not weak packets.
  `snr_fail` (no clear preamble) and `pdu_incomplete` (cut off by the decode window and
  tried again in the next) aren't considered;
- the measured synth resolution has to be within 3% of the identified chipset's;
- a failure that starts inside another packet (decoded, cut short, or failed) at a
  frequency that packet is on at that moment (from its hopping sequence) is taken for a
  phantom of it and dropped. Packets from other boards on other channels are kept; one
  that happens to start inside another packet's band at that moment is lost;
- a failure that starts 1–8 slots before another packet, at the same F0 or 63 tone steps
  higher, is that packet's preamble read from too early a start (its `hdr_syms_rx` begins
  with the end of the preamble, `3f003f3f…`) and is dropped; the later packet is kept;
- the same packet seen in several windows (same start and frequency) is reported once,
  keeping the attempt that got furthest.

Times are kept on the count of samples received, so a stalled SDR or a wall-clock step
doesn't duplicate failures. A failure is posted once no later window can contain it, about
2–2.6 s after it started on air.

| Key | Meaning |
|-----|---------|
| `evt` | Always `sat_rx_fail` |
| `reason` | `pdu_fail` |
| `sample_drop` | `true` when the SDR dropped samples during the packet (not an RF failure); absent otherwise |
| `ch0` | Channel of the first frame, from the header. A header RS miscorrection makes it wrong |
| `ch0_est` | Channel of the first frame from the packet's frequency, always (absent if out of range). The chipset's typical frequency offset, learned from its decoded packets, is taken off first: TI and ESP boards run 20–35 kHz high, more than half a channel |
| `f_center_hz`, `chipset_offset_hz` | Packet centre relative to the channel-9 centre (`CENTER_FREQ_HZ`), and the offset taken off it for `ch0_est` (absent until 5 packets of that chipset decoded) |
| `rx_start_utc` | As for `sat_rx` |
| `reported_utc` | When the failure was settled and posted, ~2 s after `rx_start_utc` |
| `energy_db`, `f0_hz`, `chipset`, `synth_res`, `score` | Preamble level, frequency of symbol 0 relative to the SDR centre, chipset, measured synth resolution, detection score |
| `hop_seq_idx`, `pkt_len_idx`, `num_pdu_symbols`, `rs_corr_header` | From the header |
| `hdr_syms_rx` | The header as received (always) |
| `pdu_syms_rx`, `hdr_err_pos` | The de-whitened PDU as received, and the header symbols RS corrected (`pdu_fail` only) |
| `phy_ver`, `sdr`, `center_freq_hz` | As for `sat_rx` |

There is no `seq`, `eid` or `tag`, so a failure matches a device's `sat_tx` only by
channel and time. The failure is written about 0.5–3 s after the device's line, and each
board sends every ~10 s, so the query below keeps the nearest `sat_tx` on the same channel
(with no `sat_rx`) for each failure. Pairing decoded `sat_rx` rows on wa-02 the same way
(2 h on 6 Nov 2026) matched all 764 packets from its own boards to the right board, but the
SDR also hears devices that aren't on the hub, and 298 of their packets paired with a hub
board's `sat_tx` on the same channel. Their failures will too, so expect some pairs that
aren't the board's packet, especially on a hub near other test benches:

```sql
WITH tx AS (
  SELECT hostname, port, line_no, seq, host_rx_utc, device.ch[0]::INT AS ch0,
         device.eid::VARCHAR AS eid, device.sym::VARCHAR AS sym
  FROM dw.hitl_test_runner_logs t
  WHERE kind = 'record' AND evt = 'sat_tx'
    AND host_rx_utc > DATEADD(day, -1, GETDATE())
    AND NOT EXISTS (
      SELECT 1 FROM dw.hitl_test_runner_logs rx
      WHERE rx.hostname = t.hostname AND rx.kind = 'annotation'
        AND rx.extra.name::VARCHAR = 'sat_rx'
        AND rx.extra.data.eid::VARCHAR = t.device.eid::VARCHAR
        AND rx.extra.data.seq::BIGINT = t.seq
        AND rx.host_rx_utc BETWEEN t.host_rx_utc - INTERVAL '3 seconds'
                               AND t.host_rx_utc + INTERVAL '5 seconds')
), f AS (
  SELECT hostname, line_no, host_rx_utc, extra.data AS d,
         COALESCE(extra.data.ch0::INT, extra.data.ch0_est::INT) AS ch0
  FROM dw.hitl_test_runner_logs
  WHERE kind = 'annotation' AND extra.name::VARCHAR = 'sat_rx_fail'
    AND host_rx_utc > DATEADD(day, -1, GETDATE())
)
SELECT * FROM (
  SELECT tx.port, tx.eid, tx.seq, tx.host_rx_utc AS tx_utc, tx.sym,
         f.d.reason::VARCHAR AS reason, f.d.energy_db::FLOAT AS energy_db,
         f.d.pdu_syms_rx::VARCHAR AS pdu_syms_rx,
         ROW_NUMBER() OVER (PARTITION BY f.hostname, f.line_no, f.host_rx_utc
                            ORDER BY ABS(DATEDIFF(ms, tx.host_rx_utc, f.host_rx_utc) - 1500)) AS rn
  FROM f JOIN tx
    ON tx.hostname = f.hostname AND tx.ch0 = f.ch0
   AND f.host_rx_utc BETWEEN tx.host_rx_utc - INTERVAL '1 second'
                         AND tx.host_rx_utc + INTERVAL '4 seconds'
) AS paired
WHERE rn = 1;
```

Posting runs on its own thread with a 1000-entry queue and never slows decoding. Nothing
is retried: a post the harvester refuses, or can't take because it is down or the socket is
missing, counts as `failed`; one that doesn't fit in a full queue counts as `dropped`. The
first failure and the recovery are logged. `/api/status` reports `hitl_annotations`
(`sent`, `sent_by_name` (per annotation name), `failed`, `dropped`, `skipped` (legacy v-1 packets), `queued`, `alive` (the
posting thread is running), `ok` (alive and the last post succeeded)), or `null` when
annotations are off. Mock mode (`SDR_TYPE=mock`) never posts.

### TX API

Full-duplex TX runs simultaneously with RX.  All TX endpoints live under `/api/tx/`.

| Endpoint | Method | Description |
|----------|--------|-------------|
| `/api/tx/start` | POST | Start transmitting. Body: `{"mode":"tone"}` for CW carrier, or `{"mode":"packet","file":"<name>","repeat":true}` for IQ file playback |
| `/api/tx/stop` | POST | Stop transmitting |
| `/api/tx/status` | GET | Current TX state (running, mode, freq, attenuation) |
| `/api/tx/freq` | GET/POST | Get or set TX frequency. POST body: `{"freq_hz": 2482440375}` |
| `/api/tx/attn` | GET/POST | Get or set TX attenuation. POST body: `{"attn_db": 0}` (0 = max power) |
| `/api/tx/files` | GET | List available TX IQ files with name, size, and SHA256 hash |
| `/api/tx/files` | POST | Upload an IQ binary file (multipart form, max 1 GB). Returns `{name, size, sha256}` |
| `/api/tx/files/<name>` | DELETE | Delete a TX file |

**CLI examples:**

```bash
# Start a CW tone at max power
curl -X POST http://localhost:8050/api/tx/start \
  -H 'Content-Type: application/json' -d '{"mode":"tone"}'

# Set attenuation to 0 dB (max power)
curl -X POST http://localhost:8050/api/tx/attn \
  -H 'Content-Type: application/json' -d '{"attn_db": 0}'

# Upload an IQ file for TX
curl -X POST http://localhost:8050/api/tx/files -F "file=@my_waveform.bin"

# List available TX files
curl -s http://localhost:8050/api/tx/files | jq .

# Start packet TX from an uploaded file
curl -X POST http://localhost:8050/api/tx/start \
  -H 'Content-Type: application/json' \
  -d '{"mode":"packet","file":"my_waveform.bin"}'

# Stop TX
curl -X POST http://localhost:8050/api/tx/stop

# Delete a TX file
curl -X DELETE http://localhost:8050/api/tx/files/my_waveform.bin
```

---

## Connection recovery (auto-restart)

The SDR RX thread monitors liveness by tracking the last time IQ samples
arrived.  If no samples are received for **5 seconds**, the connection is
considered lost.

**Why the process exits instead of reconnecting in-process:**  PlutoSDR uses
libiio for its network/USB backend.  Once a libiio pipe breaks (error `-32` /
`EPIPE`), the library's internal state is corrupted and creating a new
`iio_context` in the same process inherits the broken state.  In-process
reconnection does not work — a fresh process is required.

When a connection drop is detected, the process exits with **code 3**.
Docker's `--restart unless-stopped` policy (or `on-failure`) automatically
brings up a clean container, which establishes a fresh libiio context and
reconnects.  A typical recovery cycle takes **5–10 seconds**.

**Initial connection retries are bounded.** If the SDR can't be opened at
startup (unplugged, or a PlutoSDR still booting after a replug), the app
retries every 3 s, `SDR_OPEN_ATTEMPTS_BEFORE_RESTART` times (10, about 30 s),
then exits with code 3 so the next attempt runs in a fresh process.  State left
by a failed open must not block every later open: SoapyPlutoSDR, for one, keeps
a single IIO context per process and used to reuse a context that had no
AD9361 in it forever (the image patches this, see
[`patches/`](./patches/)).  While no SDR is attached, the app therefore
restarts about every 35 s.

Before exiting, the app stops its worker processes (processor and renderers);
each worker also stops by itself if the main process is gone (for example
after a crash). Run the container with `--init` / `init: true` so those
exited workers are reaped rather than left as zombies (see [Run](#3-run)).

For native (non-Docker) usage, wrap the command in a process supervisor or a
simple restart loop:

```shell
while true; do
  python3 run_stream.py
  echo "[supervisor] Process exited ($?), restarting in 5s..."
  sleep 5
done
```

---

## Troubleshooting

### PlutoSDR USB on macOS — NCM firmware

The PlutoSDR ships with RNDIS-mode USB networking, which macOS does not support
natively.  There are two options:

**Option A — Switch Pluto to NCM mode (recommended for Ethernet-over-USB):**

1. Plug in the PlutoSDR.  It appears as a USB mass-storage drive (`PlutoSDR`).
2. Open `config.txt` on the drive and change:
   ```
   usb_ethernet_mode = ncm
   ```
3. Eject the drive and power-cycle the Pluto.
4. After reboot, a new network interface should appear and the Pluto will be
   reachable at `192.168.2.1`.

> You may also need to update the PlutoSDR firmware to a version that supports
> NCM.  See the
> [ADI firmware update guide](https://wiki.analog.com/university/tools/pluto/users/firmware).

**Option B — Use the IIO USB backend (no network needed):**

Run with `PLUTO_URI=usb:` — libiio communicates over raw USB, bypassing
Ethernet entirely.  This is the simplest option on macOS:

```shell
PLUTO_URI=usb: python3 run_stream.py
```

### bladeRF not detected

```shell
# Check that libbladeRF sees the device:
bladeRF-cli -p

# Check that SoapySDR sees the device:
SoapySDRUtil --find="driver=bladerf"

# If SoapySDRUtil shows nothing, verify the SoapyBladeRF module is installed:
SoapySDRUtil --info
# Look for "bladerf" in the list of available modules.
```

### bladeRF FPGA not loaded

The bladeRF 2.0 requires an FPGA bitstream.  If the FPGA has not been
flashed to auto-load (see setup sections above), it must be loaded manually
at each power-on.  Without a loaded FPGA, the app will fail on the first
connection attempt and leave the bladeRF in a bad state that requires a
**USB power cycle** (unplug and re-plug).

**Recommended fix** — flash once so it auto-loads permanently:

```shell
wget https://www.nuand.com/fpga/v0.14.0/hostedxA4.rbf -O /tmp/hostedxA4.rbf
bladeRF-cli -L /tmp/hostedxA4.rbf
```

If you only need to load for the current session (lowercase `-l`):

```shell
bladeRF-cli -l /tmp/hostedxA4.rbf
```

### bladeRF FPGA / libbladeRF version mismatch

libbladeRF, the FPGA bitstream and the FX3 firmware must come from matching
releases.  Check all three with `bladeRF-cli -e version`.

| libbladeRF | FPGA | FX3 firmware | Notes |
|---|---|---|---|
| 2.6.0 (Docker image) | v0.16.0 | >= 2.6.0 | Release 2025.10. Use this. |
| 2.4.x (Ubuntu 22.04), 2.5.0 (Ubuntu 24.04) | v0.14.0 / v0.15.3 | 2.4.0 | RX works, but TX runs ~0.15–0.2% slow relative to RX, which corrupts transmitted packets |

Mismatches seen on a bladeRF 2.0 micro xA4:

- **Old libbladeRF + FPGA v0.16.0:** only ~25% of RX samples arrive, constant
  `0sO0sO…` overflow markers, and `FPGA version (v0.16.0) is newer than
  entries in libbladeRF's compatibility table`.
- **libbladeRF 2.6.0 + firmware 2.4.0:** `Using legacy message size` warning;
  with FPGA v0.14/v0.15 RX and TX streaming are broken, and FPGA v0.16.0 is
  refused (`requires firmware v2.6.0 or later`).
- **Firmware 2.6.0 + FPGA v0.14.0:** refused (`Firmware v2.6.0 requires FPGA
  v0.16.0 or later`).

To update the FX3 firmware to 2.6.0 (persists in flash; firmware 2.4.0 can be
flashed back the same way):

```shell
wget https://www.nuand.com/fx3/bladeRF_fw_v2.6.0.img
wget https://www.nuand.com/fx3/bladeRF_fw_v2.6.0.img.sha256sum
sha256sum -c bladeRF_fw_v2.6.0.img.sha256sum
bladeRF-cli -f bladeRF_fw_v2.6.0.img

# IMPORTANT: power-cycle the bladeRF (unplug & re-plug) after flashing.
```

### bladeRF streaming instability on macOS / Apple Silicon

The bladeRF 2.0 has a [known issue](https://github.com/Nuand/bladeRF/issues/977)
with USB streaming stability on ARM-based platforms (Raspberry Pi 5, Apple
Silicon Macs).  Symptoms include `NIOS II response: Operation timed out` and
`bladerf_sync_rx() returned -1` errors, sometimes after only a few successful
reads.

**Mitigations:**

- **Use GNU Radio** (this project's default) rather than raw SoapySDR calls.
  GNU Radio's C++ streaming threads keep the USB transfer loop tight and
  unblocked, which significantly improves stability.
- **Connect directly** to the Mac — avoid USB hubs.
- **Power-cycle** the bladeRF if it gets into a bad state (streaming errors
  persist until the device is fully unplugged and reconnected).
- For reliable bladeRF operation, **Linux x86** is recommended.

### Docker USB passthrough on macOS

Docker Desktop for Mac runs Linux inside a lightweight VM.  USB devices on the
Mac host are **not** visible inside this VM, so `--privileged` and `--device`
flags do not help.

**Workaround options:**

1. **Run natively** (recommended) — see the macOS setup section above.
2. Use [OrbStack](https://orbstack.dev/) instead of Docker Desktop — it has
   experimental USB passthrough support.
3. For PlutoSDR only: use Ethernet mode (`ip:192.168.2.1`) which works fine
   through Docker on Mac, but requires the NCM firmware change described above.

### PlutoSDR "no device found in this context" on Linux

If `SoapySDRUtil --find="driver=plutosdr"` detects the device but the app
fails with `no device found in this context`, the likely cause is a **libiio
version mismatch** between the host library (e.g. 0.23 from Ubuntu repos) and
the PlutoSDR firmware (e.g. 0.26).

This has already been fixed in the code — the app uses `iio_create_context_from_uri()`
(via the SoapySDR `uri=` key) instead of `iio_create_network_context()` (the
`hostname=` key), which tolerates version differences.

If you still see this error, verify with:

```shell
# Should show the PlutoSDR and its firmware version:
iio_info -s

# Should return device details (not an error):
iio_info -u ip:192.168.2.1
```

### `ModuleNotFoundError: No module named 'gnuradio'` (macOS / Linux native)

GNU Radio's Python bindings are installed system-wide by the package manager
(Homebrew or apt), not via pip.  If your venv was created **without**
`--system-site-packages`, it cannot see them.

**Option A — Recreate the venv** (cleanest):

```shell
rm -rf .venv
python3 -m venv --system-site-packages .venv
source .venv/bin/activate
pip install -e .
```

**Option B — Add a `.pth` file** (if you want to keep your existing venv):

```shell
# macOS (Homebrew)
echo "$(brew --prefix gnuradio)/lib/python3.14/site-packages" \
  > .venv/lib/python3.14/site-packages/gnuradio-brew.pth

# Linux (apt)
echo "/usr/lib/python3/dist-packages" \
  > .venv/lib/python3.*/site-packages/gnuradio-apt.pth
```

Verify with:

```shell
source .venv/bin/activate
python3 -c "from gnuradio import gr, soapy; print('OK')"
```

### USB permissions on Linux

If the SDR is not detected as a non-root user, you likely missed the udev
rule during setup.  See the udev steps in the
[Native on Linux](#setup--native-on-linux) section above.  After applying
the rule, unplug and re-plug the device.
