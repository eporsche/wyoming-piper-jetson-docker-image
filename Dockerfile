##########################
# 1) Builder stage
##########################
FROM nvcr.io/nvidia/12.6.11-devel:12.6.11-devel-aarch64-ubuntu22.04 AS builder

ARG PIPER_VERSION=1.3.1          # Must be >=1.3.0 for wyoming-piper 2.1.2
ARG PIPER_BRANCH=main
ARG WYOMING_PIPER_BRANCH=main

ENV DEBIAN_FRONTEND=noninteractive \
    PIP_WHEEL_DIR=/opt/wheels \
    PIP_EXTRA_INDEX_URL="https://pypi.jetson-ai-lab.io/jp6/cu126"

# Build tools + Python
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      python3 \
      python3-dev \
      python3-venv \
      python3-pip \
      git \
      ca-certificates \
      curl \
      jq \
      build-essential \
      ninja-build \
      bash && \
    rm -rf /var/lib/apt/lists/*

# Install CMake 3.26+ (piper1-gpl requires it, Ubuntu 22.04 ships 3.22)
RUN curl -L https://github.com/Kitware/CMake/releases/download/v3.28.3/cmake-3.28.3-linux-aarch64.tar.gz | \
    tar -xz -C /usr/local --strip-components=1

# Build venv + common Python build tooling (cacheable as long as requirements don't change)
RUN python3 -m venv /opt/build-venv && \
    . /opt/build-venv/bin/activate && \
    pip install --upgrade pip wheel setuptools uv && \
    uv pip install --no-cache-dir \
        build==1.2.2 \
        scikit-build \
        zeroconf && \
    mkdir -p "${PIP_WHEEL_DIR}"

##########################
# Build piper-tts (piper1-gpl)
##########################
RUN . /opt/build-venv/bin/activate && \
    echo "Building piper1-tts ${PIPER_VERSION} (${PIPER_BRANCH})" && \
    git clone --branch "${PIPER_BRANCH}" --depth 1 \
        https://github.com/OHF-voice/piper1-gpl /src/piper1-tts && \
    cd /src/piper1-tts && \
    \
    # Drop onnxruntime dependency from setup.py (we install onnxruntime-gpu ourselves)
    sed -i -e 's|"onnxruntime.*",||g' setup.py && \
    \
    # Fix the package version if it differs from ARG
    codebase_version=$(grep -Po '(?<=version=")[^"]+' setup.py) && \
    if [ "$codebase_version" != "${PIPER_VERSION}" ]; then \
      echo "Fixed piper1-tts codebase version: ${codebase_version} --> ${PIPER_VERSION}"; \
      sed -i "s/version=\"${codebase_version}\"/version=\"${PIPER_VERSION}\"/" setup.py; \
    fi && \
    \
    python3 setup.py build_ext --inplace && \
    python3 -m build --sdist --wheel --outdir "${PIP_WHEEL_DIR}" && \
    \
    echo "Built piper-tts wheel(s) in ${PIP_WHEEL_DIR}" && \
    ls -l "${PIP_WHEEL_DIR}"

##########################
# Build wyoming-piper
##########################
RUN . /opt/build-venv/bin/activate && \
    echo "Building wyoming-piper (${WYOMING_PIPER_BRANCH})" && \
    git clone --branch="${WYOMING_PIPER_BRANCH}" \
        https://github.com/rhasspy/wyoming-piper /src/wyoming-piper && \
    cd /src/wyoming-piper && \
    \
    # Relax piper-tts pin (we control piper-tts version)
    sed -i.bak -E 's/"piper-tts==[^"]+"/"piper-tts"/' pyproject.toml && \
    \
    python3 -m build --wheel --outdir "${PIP_WHEEL_DIR}" && \
    echo "Built wyoming-piper wheel(s) in ${PIP_WHEEL_DIR}" && \
    ls -l "${PIP_WHEEL_DIR}"

# At this point, builder stage has:
#   /opt/wheels/piper_tts*.whl
#   /opt/wheels/wyoming_piper*.whl


##########################
# 2) Runtime stage
##########################
FROM nvcr.io/nvidia/12.6.11-devel:12.6.11-devel-aarch64-ubuntu22.04

ARG BUILD_DATE
ARG VERSION

LABEL maintainer="you"
LABEL build_version="Wyoming Piper Jetson version:- ${VERSION:-dev} Build-date:- ${BUILD_DATE:-unknown}"

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    TMPDIR=/run/piper-temp \
    PIP_EXTRA_INDEX_URL="https://pypi.jetson-ai-lab.io/jp6/cu126"

# Create TMPDIR before installing packages (ca-certificates needs it)
RUN mkdir -p /run/piper-temp

# Workaround for QEMU segfault in ldconfig during cross-compilation (runtime stage)
RUN if [ ! -f /usr/sbin/ldconfig.real ]; then \
      cp -a /usr/sbin/ldconfig /usr/sbin/ldconfig.real 2>/dev/null || true; \
    fi && \
    ln -sf /bin/true /usr/sbin/ldconfig

# Minimal runtime deps (no compiler, no git, etc.)
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      python3 \
      python3-venv \
      python3-pip \
      ca-certificates \
      wget \
      bash && \
    rm -rf /var/lib/apt/lists/*

# Restore ldconfig after package installation (runtime stage)
RUN rm -f /usr/sbin/ldconfig && \
    if [ -f /usr/sbin/ldconfig.real ]; then \
      mv /usr/sbin/ldconfig.real /usr/sbin/ldconfig; \
    fi

# Download cuDNN local installer
RUN wget -O /tmp/cudnn.deb \
    "https://developer.download.nvidia.com/compute/cudnn/9.1.1/local_installers/cudnn-local-tegra-repo-ubuntu2204-9.1.1_1.0-1_arm64.deb"

# Install cuDNN local repo .deb
RUN apt-get update && \
    apt-get install -y --no-install-recommends /tmp/cudnn.deb && \
    rm -f /tmp/cudnn.deb && \
    rm -rf /var/lib/apt/lists/*

# Copy cuDNN keyring to system keyrings
RUN cp /var/cudnn-local-tegra-repo-ubuntu2204-9.1.1/cudnn-*-keyring.gpg /usr/share/keyrings/

# Install cudnn-cuda-12 from the cuDNN repo
RUN apt-get update && \
    apt-get install -y --no-install-recommends cudnn-cuda-12 && \
    rm -rf /var/lib/apt/lists/*

# Copy pre-built wheels from builder
COPY --from=builder /opt/wheels /opt/wheels

# Create runtime venv and install wheels + GPU runtime deps
RUN python3 -m venv /opt/wyoming && \
    . /opt/wyoming/bin/activate && \
    pip install --upgrade pip wheel setuptools && \
    \
    # Install our pre-built wheels first (fast, cacheable)
    pip install \
      /opt/wheels/piper_tts*.whl \
      /opt/wheels/wyoming_piper*.whl && \
    \
    # Runtime deps: numpy + onnxruntime-gpu from Jetson index
    # Pin numpy<2 for compatibility with onnxruntime-gpu compiled against NumPy 1.x
    pip install \
      "numpy<2" \
      onnxruntime-gpu && \
    \
    # Optionally clean up wheel directory to save image size
    rm -rf /opt/wheels && \
    rm -rf /root/.cache/pip

# Use venv by default
ENV PATH="/opt/wyoming/bin:${PATH}"

# Piper-specific runtime config
ENV \
  PIPER_PORT="10200" \
  PIPER_VOICE="en_US-lessac-medium" \
  PIPER_CACHE="/data" \
  PIPER_LENGTH_SCALE="1.0" \
  PIPER_NOISE_SCALE="0.667" \
  PIPER_NOISE_W="0.8" \
  PIPER_SPEAKER="0"

# Copy and set up entrypoint script
COPY start_wyoming-piper /start_wyoming-piper
RUN chmod +x /start_wyoming-piper

VOLUME /data
EXPOSE 10200

ENTRYPOINT ["/start_wyoming-piper"]
CMD ["wyoming_piper"]
