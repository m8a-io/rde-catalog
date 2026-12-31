# m8aio/rde: the m8a remote development environment (RDE) image (ADR-INF-007 §3.6).
#
# One image for every language. It carries Mise and the system libraries of
# both foundational variants (CGO toolchain, node-gyp dependencies), the dev
# user, an interactive shell and editors, and the m8a CLI. It does NOT contain
# a language runtime: Mise installs the versions a repository declares in its
# mise.toml, into the user's persistent home volume.
FROM cgr.dev/chainguard/wolfi-base

LABEL org.opencontainers.image.title="m8aio/rde" \
      org.opencontainers.image.description="m8a remote development environment: Mise, build toolchains, dev tools and the m8a CLI"

USER root

# Renovate-managed pins.
ARG MISE_VERSION=2026.12.23
ARG M8A_CLI_VERSION=0.12.2
ARG GH_VERSION=2.108.0

# build-base covers CGO and node-gyp; python3 and make cover node-gyp.
# posix-libc-utils: provides ldd. VS Code Remote-SSH reads the glibc version from `ldd --version` and
# refuses the host without it (glibc 2.44 no longer ships ldd in the main package).
# libssl3, libcrypto3: OpenSSL 3 libraries next to the image's own OpenSSL 4. Prebuilt programs in VS Code
# (extension signature check, Copilot) look for libssl.so.3 and do not know version 4.
# Remove them once VS Code supports OpenSSL 4: OpenSSL 3.6 gets no more upstream fixes since 2026-11-01.
RUN apk add --no-cache \
    bash \
    build-base \
    ca-certificates \
    curl \
    git \
    gzip \
    jq \
    libcrypto3 \
    libssl3 \
    libstdc++ \
    make \
    net-tools \
    openssh-client \
    posix-libc-utils \
    procps \
    python3 \
    shadow \
    sudo \
    tzdata \
    unzip \
    vim \
    wget \
    zsh

# gh CLI from the official release (not in the Wolfi apk registry).
RUN ARCH=$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/') && \
    curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${ARCH}.tar.gz" \
      -o /tmp/gh.tar.gz && \
    tar -xzf /tmp/gh.tar.gz -C /tmp && \
    mv /tmp/gh_${GH_VERSION}_linux_${ARCH}/bin/gh /usr/local/bin/gh && \
    rm -rf /tmp/gh.tar.gz /tmp/gh_${GH_VERSION}_linux_${ARCH}

# Mise itself. The tools it installs live under the user's home (below).
RUN curl -fsSL https://mise.run | MISE_VERSION="v${MISE_VERSION}" MISE_INSTALL_PATH=/usr/local/bin/mise sh \
    && mise --version

# The m8a CLI, baked in at a known version (release tags have no "v").
RUN ARCH=$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/') && \
    curl -fsSL "https://github.com/m8a-io/m8a-cli-releases/releases/download/${M8A_CLI_VERSION}/m8a-linux-${ARCH}" \
      -o /usr/local/bin/m8a && \
    chmod 0755 /usr/local/bin/m8a

# Claude Code settings for every session in an RDE. They outrank user and repository
# settings. Local memory is off: it is lost with the RDE, so what is
# worth keeping goes into the docs.
COPY --chmod=0644 claude-managed-settings.json /etc/claude-code/managed-settings.json

# The 'dev' user (UID 1001, as the workspace templates expect).
RUN useradd dev \
    --create-home \
    --shell=/bin/zsh \
    --groups=root \
    --uid=1001 \
    --user-group && \
    mkdir -p /etc/sudoers.d && \
    echo "dev ALL=(ALL) NOPASSWD:ALL" >>/etc/sudoers.d/nopasswd

# Mise data on the persistent home volume: the first start installs the
# toolchains, later starts reuse them. Shims put them on PATH.
ENV MISE_DATA_DIR=/home/dev/.local/share/mise
ENV PATH=/home/dev/.local/share/mise/shims:$PATH

USER dev
WORKDIR /home/dev
