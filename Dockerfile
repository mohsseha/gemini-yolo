FROM node:20-slim

WORKDIR /app

# Force dpkg not to sync to disk (speeds up apt installs in Docker)
RUN echo "force-unsafe-io" > /etc/dpkg/dpkg.cfg.d/force-unsafe-io

# Tell compilers to use all 12 cores automatically
ENV MAKEFLAGS="-j12"
ENV PIP_NO_CACHE_DIR=1

# ==============================================================================
# Dockerfile Layer Caching Strategy
# ==============================================================================
# Structured from LEAST to MOST frequently changed:
#   Layer 1: Heavy stable system + media + Python libs  (changes: rarely)
#   Layer 2: Power CLI tools + doc converters + mDNS    (changes: rarely)
#   Layer 3: Docker CE CLI                              (changes: occasionally)
#   Layer 4: uv (Python package manager)               (changes: occasionally)
#   Layer 5: User creation (ARG-dependent)             (changes: per user)
#   Layer 6: gemini-cli npm install                    (changes: weekly)
#
# The uv cache ($HOME/.cache/uv) and Docker socket (/var/run/docker.sock)
# are bind-mounted at runtime from the host so the container shares the host's
# already-downloaded wheels and can see/spawn sibling containers without
# bundling those assets into the image.
# ==============================================================================

# Layer 1: Heavy stable system deps, media, and Python ML/vision libs
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y \
    git \
    curl \
    wget \
    bash \
    ca-certificates \
    procps \
    build-essential \
    ffmpeg \
    libsm6 \
    libxext6 \
    python3 \
    python3-pip \
    python3-venv \
    python3-numpy \
    python3-scipy \
    python3-pandas \
    python3-matplotlib \
    python3-pil \
    python3-opencv \
    python3-bs4 \
    python3-requests \
    poppler-utils \
    tesseract-ocr \
    pandoc \
    imagemagick \
    && rm -rf /var/lib/apt/lists/*

# Layer 2: Power CLI tools + Office doc converters + mDNS support
# Kept separate so layer 1 cache survives if we add/remove tools here.
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y \
    jq \
    less \
    tree \
    zip \
    unzip \
    sqlite3 \
    ripgrep \
    fd-find \
    bat \
    git-lfs \
    gosu \
    shellcheck \
    antiword \
    docx2txt \
    catdoc \
    unrtf \
    libnss-mdns \
    iputils-ping \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s /usr/bin/batcat /usr/local/bin/bat   || true \
    && ln -s /usr/bin/fdfind /usr/local/bin/fd    || true \
    && sed -i 's/^hosts:.*/hosts:          files mdns4_minimal [NOTFOUND=return] dns/' /etc/nsswitch.conf

# Layer 3: Docker CE CLI — lets the agent see/manage host containers via the
# bind-mounted /var/run/docker.sock (sibling-container model, not DinD).
RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
    && chmod a+r /etc/apt/keyrings/docker.asc \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
       > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -y docker-ce-cli \
    && rm -rf /var/lib/apt/lists/*

# Layer 4: uv — fast Python package manager.
# Wheels are NOT baked in; they come from the host's ~/.cache/uv bind-mount.
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR="/usr/local/bin" sh

# Layer 5: Create non-root user matching the host user (ARG-dependent, breaks
# cache when UID/GID changes — intentional, see gemini-yolo.sh hash logic).
ARG HOST_UID=1000
ARG HOST_GID=1000
ARG HOST_USER=appuser

RUN group_name=$(getent group $HOST_GID | cut -d: -f1); \
    if [ -z "$group_name" ]; then \
        groupadd -g $HOST_GID $HOST_USER; \
        group_name=$HOST_USER; \
    fi; \
    if ! id -u $HOST_UID >/dev/null 2>&1; then \
        useradd --create-home --shell /bin/bash --uid $HOST_UID --gid $HOST_GID $HOST_USER; \
    else \
        existing_user=$(id -nu $HOST_UID); \
        usermod -l $HOST_USER $existing_user || true; \
    fi

# Layer 6: Install Gemini CLI — most volatile layer; always fetches latest.
# Placed last so weekly --no-cache rebuilds only redo this step.
RUN npm install -g @google/gemini-cli

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
CMD ["bash"]
