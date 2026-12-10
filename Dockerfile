FROM ubuntu:22.04

# Workaround for hash-sum-mismatch on ARM mirrors
RUN echo 'Acquire::http::Pipeline-Depth "0";' > /etc/apt/apt.conf.d/99fixmirror && \
    echo 'Acquire::http::No-Cache=True;' >> /etc/apt/apt.conf.d/99fixmirror && \
    echo 'Acquire::BrokenProxy=true;' >> /etc/apt/apt.conf.d/99fixmirror

# Install prerequisites
RUN rm -rf /var/lib/apt/lists/* && \
    apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        software-properties-common wget python3-pip git cmake && \
    rm -rf /var/lib/apt/lists/*

# Add the GNU Radio PPA repository and install GNU Radio
RUN add-apt-repository -y ppa:gnuradio/gnuradio-releases && \
    apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --fix-missing gnuradio gnuradio-dev

# Download and install libiio (PlutoSDR support)
RUN ARCH=$(dpkg --print-architecture) && \
    if [ "$ARCH" = "arm64" ] || [ "$ARCH" = "aarch64" ]; then \
        DEB="libiio-0.26.g-Ubuntu-arm64v8.deb"; \
    else \
        DEB="libiio-0.26.ga0eca0d-Linux-Ubuntu-22.04.deb"; \
    fi && \
    wget "https://github.com/analogdevicesinc/libiio/releases/download/v0.26/$DEB" && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y "./$DEB" && \
    rm "$DEB"

# Install SoapySDR + bladeRF + PlutoSDR SoapySDR modules
RUN apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        libsoapysdr-dev python3-soapysdr soapysdr-tools libbladerf2 \
        build-essential pkg-config libusb-1.0-0-dev libedit-dev libncurses-dev \
        libcurl4-openssl-dev && \
    rm -rf /var/lib/apt/lists/*

ARG BLADERF_RELEASE=2025.10
RUN git clone --depth 1 --branch "${BLADERF_RELEASE}" --recurse-submodules --shallow-submodules \
        https://github.com/Nuand/bladeRF.git /tmp/bladeRF && \
    cmake -S /tmp/bladeRF/host -B /tmp/bladeRF/build -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/usr/local -DINSTALL_UDEV_RULES=OFF -DBUILD_DOCUMENTATION=OFF && \
    cmake --build /tmp/bladeRF/build -j"$(nproc)" && cmake --install /tmp/bladeRF/build && \
    rm -rf /tmp/bladeRF
ENV LD_LIBRARY_PATH=/usr/local/lib

# Build SoapyPlutoSDR module from source (PlutoSDR via gr-soapy)
# No ldconfig here: SoapySDR dlopen()s these modules by absolute path, so they
# never go through the ld.so cache. Running ldconfig under the arm64 leg's QEMU
# emulation segfaults intermittently (~12% of calls), which is what made the
# multi-arch build fail at random steps.
#
# Pinned so the patch below keeps applying. The patch drops the driver's
# process-wide IIO context when an open fails: otherwise a context made while
# the Pluto was unplugged or still booting is reused by every later open, and
# the app never reconnects after a replug. To move the pin, check the patch
# still applies and is still needed upstream.
ARG SOAPYPLUTOSDR_COMMIT=0046115838a3c024e5f5869701c45a8d85060d6e
COPY patches/soapyplutosdr-reset-context-on-open-failure.patch /tmp/
RUN git init -q /tmp/SoapyPlutoSDR && cd /tmp/SoapyPlutoSDR && \
    git fetch -q --depth 1 https://github.com/pothosware/SoapyPlutoSDR.git "$SOAPYPLUTOSDR_COMMIT" && \
    git checkout -q FETCH_HEAD && \
    git apply /tmp/soapyplutosdr-reset-context-on-open-failure.patch && \
    mkdir build && cd build && \
    cmake .. && make -j"$(nproc)" && make install && \
    cd / && rm -rf /tmp/SoapyPlutoSDR

ARG BLADERF_FPGA_VERSION=0.16.0
ARG BLADERF_FPGA_SHA256=c0d1ed6a38900629ec7983ddd27b2d438ca7a7d2b897d37364ff0c2511210ace
ENV BLADERF_FPGA_VERSION=${BLADERF_FPGA_VERSION}
RUN mkdir -p /usr/share/Nuand/bladeRF && \
    wget -q "https://www.nuand.com/fpga/v${BLADERF_FPGA_VERSION}/hostedxA4.rbf" \
         -O /usr/share/Nuand/bladeRF/hostedxA4.rbf && \
    echo "${BLADERF_FPGA_SHA256}  /usr/share/Nuand/bladeRF/hostedxA4.rbf" | sha256sum -c -

# Without these lines the GNU Radio vmcircbuf backend fails to initialise
RUN mkdir -p /root/.gnuradio/prefs && \
    echo "vmcircbuf_default_factory=shmem" > /root/.gnuradio/prefs/vmcircbuf_default_factory
ENV HOME=/root
ENV PYTHONUNBUFFERED=1

# Copy source code into the container
WORKDIR /app
COPY pyproject.toml README.md /app/
COPY run_stream.py /app/
COPY src/ /app/src/
COPY entrypoint.sh /app/

# Optionally install hubble-satnet-decoder from a local source tree.
# In CI, set USE_LOCAL_DECODER=1 and copy the source into decoder-src/
# before building. Normal builds leave decoder-src/ empty and install from PyPI.
ARG USE_LOCAL_DECODER=0
COPY decoder-src* /tmp/decoder-src/

# Install the python package (pulls hubble-satnet-decoder from PyPI as a dependency).
# GNU Radio from the Ubuntu PPA is compiled against NumPy 1.x; pip must not upgrade numpy
# beyond 1.x or gnuradio fails to import. --ignore-installed is needed because some system
# distutils packages (blinker, etc.) can't be pip-uninstalled cleanly.
RUN python3 -m pip install --upgrade pip setuptools wheel

# DECODER_CACHE_BUST is set to a fresh value by CI so this layer always re-resolves
# hubble-satnet-decoder against PyPI instead of reusing a stale cached layer.
ARG DECODER_CACHE_BUST=0
RUN echo "decoder cache bust: ${DECODER_CACHE_BUST}" && \
    python3 -m pip install --ignore-installed -e . "numpy>=1.26,<2"

# For a local decoder build, override the PyPI decoder that `-e .` just pulled with the copied
# source (--no-deps, so only the decoder package is replaced) so the local version wins.
RUN if [ "$USE_LOCAL_DECODER" = "1" ]; then \
        python3 -m pip install --ignore-installed --no-deps /tmp/decoder-src; \
    fi

# Start the live spectrogram + decoder web server
EXPOSE 8050
ENTRYPOINT ["/app/entrypoint.sh"]
CMD ["python3", "run_stream.py"]
