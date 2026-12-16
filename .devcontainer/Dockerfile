# engram is a Go binary. Build it in a throwaway stage so the runtime image
# keeps no Go toolchain (see S8 in odd/tasks/devcontainer-hardening.md).
# v3.7.2 declares `go 1.26.11`, so the builder must be >= 1.26.
FROM golang:1.27-bookworm AS engram
ARG ENGRAM_VERSION=v3.7.2
ENV GOBIN=/out
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    mkdir -p /out \
    && go install "github.com/Gentleman-Programming/engram/v3/cmd/engram@${ENGRAM_VERSION}" \
    && test -x /out/engram

FROM mcr.microsoft.com/devcontainers/base:debian13@sha256:41ff7ce12ec45f2704f27a6e091831186ad922ec8112e6339425bfefdf5a70f9

LABEL org.opencontainers.image.title="secured-gitops-tailscale-homelab devcontainer"
LABEL org.opencontainers.image.description="Podman devcontainer with the omp and opencode coding agents configured via gentle-ai, kubectl pointed at the tailnet API server; no tailscale client, no host toolchain, no inherited credentials."
LABEL org.opencontainers.image.licenses="MIT"
LABEL org.opencontainers.image.source="https://github.com/Seom88/secured-gitops-tailscale-homelab"

# Args
ARG KUBECTL_VERSION=v1.37.1
ARG HELM_VERSION=v3.22.1
ARG STARSHIP_VERSION=v1.27.0
ARG NODE_VERSION=24.22.0
ARG PNPM_VERSION=12.15.0
ARG VELERO_VERSION=v1.18.4
ARG JUST_VERSION=1.59.0
ARG JUST_SHA256=409044617b6f06517c1035e55ca38c8c856ff8b650e41bc2aa1ef82d5903a23e
ARG K9S_VERSION=v0.51.0
ARG K9S_SHA256=c3752ad51a5a4015a113819c4eeb6e55a4d0e4b8e652494797532f6fc8161dd7
ARG GENTLE_AI_VERSION=v5.3.0
ARG GENTLE_AI_SHA256=d17f34087857b7108f5aec027a25f6e663956a111f22a0cdf243d8d4b68a2c5b
ARG TRIVY_VERSION=v0.77.0
ARG TRIVY_SHA256=c9504e6ff8184b91e8e7266c84ad8538f76347f1e5488e07cb083855883cd9a6

ARG DEBIAN_FRONTEND=noninteractive

# Image contents: AI-agent support (the omp and opencode coding agents,
# gentle-ai agent configuration, engram memory binary, codegraph) plus the
# operator toolchain (kubectl, helm, velero, k9s,
# just, trivy), node/pnpm, python3 + uv + a venv, and shellcheck for the native
# pre-commit hook. Deliberately absent: no tailscale client, no
# container-engine socket, no Go toolchain (engram is built in a throwaway
# stage), and none of the host's toolchains are inherited.
# Cache mounts need a BuildKit-capable builder (Buildah 1.33+ / podman).
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update \
    && apt-get install -y --no-install-recommends \
        bash-completion \
        ca-certificates \
        curl \
        fish \
        git \
        jq \
        less \
        procps \
        ripgrep \
        wl-clipboard \
        xclip \
        xz-utils \
        iputils-ping \
        traceroute \
        dnsutils \
        telnet \
        shellcheck \
        yq \
        python3 \
        python3-venv \
        python3-pip \
    && (grep -qxF /usr/bin/fish /etc/shells || printf '%s\n' /usr/bin/fish >> /etc/shells)

# My shell config: starship prompt (gruvbox-rainbow preset) and fish shell.
RUN curl -fsSL https://starship.rs/install.sh | sh -s -- --yes --version "${STARSHIP_VERSION}" \
    && starship --version \
    && install -d -o vscode -g vscode /home/vscode/.config/fish/conf.d \
    && starship preset gruvbox-rainbow -o /home/vscode/.config/starship.toml \
    && sed -i 's/^\$username\\$/${env_var.project}\\/' /home/vscode/.config/starship.toml \
    && printf '%s\n' \
        '' \
        '[env_var.project]' \
        'variable = "PROJECT_NAME"' \
        'default = "gitops"' \
        'format = "[$env_value ]($style)"' \
        'style = "bg:color_orange fg:color_fg0"' \
        >> /home/vscode/.config/starship.toml \
    && grep -Fq '${env_var.project}' /home/vscode/.config/starship.toml \
    && printf '%s\n' 'starship init fish | source' > /home/vscode/.config/fish/conf.d/starship.fish \
    && chown -R vscode:vscode /home/vscode/.config

# Fish is the login shell for the vscode user (installed via apt above).
RUN usermod -s /usr/bin/fish vscode

# Pre-create writable state paths owned by vscode. Vscode's devcontainer
# extension expects the vscode user to have a writable home. Podman/buildah may
# leave /home/vscode root-owned, preventing Dev Containers lifecycle markers and
# VS Code Server installation. Creating these paths in the image avoids needing
# a host-side wrapper or a root ownership repair after container startup.
RUN install -d -m 700 -o vscode -g vscode /run/user/1000 \
    && install -d -o vscode -g vscode /home/vscode/.cache \
    && install -d -o vscode -g vscode /home/vscode/.cache/pip \
    && install -d -o vscode -g vscode /home/vscode/.cache/pycache \
    && install -d -o vscode -g vscode /home/vscode/.local \
    && install -d -o vscode -g vscode /home/vscode/.local/share \
    && install -d -o vscode -g vscode /home/vscode/.local/share/pnpm \
    && install -d -o vscode -g vscode /home/vscode/.local/share/pnpm/bin \
    && install -d -o vscode -g vscode /home/vscode/.local/state \
    && install -d -m 0755 -o vscode -g vscode /home/vscode/.local/bin \
    && install -d -m 700 -o vscode -g vscode /home/vscode/.ssh \
    && install -d -m 700 -o vscode -g vscode /home/vscode/.kube \
    && install -d -o vscode -g vscode \
        /home/vscode/.devcontainer \
        /home/vscode/.vscode-server \
        /home/vscode/.vscode-remote \
        /home/vscode/.local/share/fish \
        /home/vscode/.engram \
        /home/vscode/.codegraph \
        /home/vscode/.omp \
        /home/vscode/.gentle-ai \
        /home/vscode/.config/opencode \
        /home/vscode/.local/share/opencode \
        /home/vscode/.ssh-known-hosts

# Prebuilt engram; the omp MCP entry in ~/.omp/agent/mcp.json points at this absolute path.
COPY --from=engram --chown=vscode:vscode /out/engram /home/vscode/.local/bin/engram

# K8s
RUN set -eu \
    && curl -fsSLo /tmp/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
    && curl -fsSLo /tmp/kubectl.sha256 "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl.sha256" \
    && echo "$(cat /tmp/kubectl.sha256)  /tmp/kubectl" | sha256sum -c \
    && install -o root -g root -m 0755 /tmp/kubectl /usr/local/bin/kubectl \
    && kubectl version --client \
    && rm -f /tmp/kubectl /tmp/kubectl.sha256

# k9s (pinned tarball, checksum-verified; avoids webi's bootstrap and root $HOME)
RUN set -eu \
    && curl -fsSLo /tmp/k9s.tar.gz "https://github.com/derailed/k9s/releases/download/${K9S_VERSION}/k9s_Linux_amd64.tar.gz" \
    && echo "${K9S_SHA256}  /tmp/k9s.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/k9s.tar.gz -C /tmp k9s \
    && install -m 0755 /tmp/k9s /usr/local/bin/k9s \
    && rm -rf /tmp/k9s* \
    && command -v k9s \
    && k9s version

# Helm
RUN curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | DESIRED_VERSION="${HELM_VERSION}" bash \
    && helm version

# Velero
RUN set -eu \
    && curl -fsSLo /tmp/velero.tar.gz "https://github.com/vmware-tanzu/velero/releases/download/${VELERO_VERSION}/velero-${VELERO_VERSION}-linux-amd64.tar.gz" \
    && tar -xzf /tmp/velero.tar.gz -C /tmp \
    && install -m 0755 /tmp/velero-${VELERO_VERSION}-linux-amd64/velero /usr/local/bin/velero \
    && rm -rf /tmp/velero*

# just (pinned tarball, checksum-verified; the repo's justfile recipes run inside the container)
RUN set -eu \
    && curl -fsSLo /tmp/just.tar.gz "https://github.com/casey/just/releases/download/${JUST_VERSION}/just-${JUST_VERSION}-x86_64-unknown-linux-musl.tar.gz" \
    && echo "${JUST_SHA256}  /tmp/just.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/just.tar.gz -C /tmp just \
    && install -m 0755 /tmp/just /usr/local/bin/just \
    && rm -rf /tmp/just* \
    && just --version

# gentle-ai (Gentleman-Programming): configures AI coding agents — engram
# memory, ODD guidance, curated skills, MCP servers. Pinned tarball,
# sha256-verified against the release checksums.txt (k9s/just pattern).
# The agent configuration itself runs in post-create.sh (it needs the
# opencode binary and the vscode user's home).
RUN set -eu \
    && curl -fsSLo /tmp/gentle-ai.tar.gz "https://github.com/Gentleman-Programming/gentle-ai/releases/download/${GENTLE_AI_VERSION}/gentle-ai_${GENTLE_AI_VERSION#v}_linux_amd64.tar.gz" \
    && echo "${GENTLE_AI_SHA256}  /tmp/gentle-ai.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/gentle-ai.tar.gz -C /tmp gentle-ai \
    && install -m 0755 /tmp/gentle-ai /usr/local/bin/gentle-ai \
    && rm -rf /tmp/gentle-ai* \
    && gentle-ai version

# trivy (pinned tarball, checksum-verified against the release
# checksums.txt; k9s/just/gentle-ai pattern). Static binary: `trivy image`
# pulls layers from the registry directly, so local CVE triage
# (.trivyignore re-checks, `just scan`) works with no container engine here.
RUN set -eu \
    && curl -fsSLo /tmp/trivy.tar.gz "https://github.com/aquasecurity/trivy/releases/download/${TRIVY_VERSION}/trivy_${TRIVY_VERSION#v}_Linux-64bit.tar.gz" \
    && echo "${TRIVY_SHA256}  /tmp/trivy.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/trivy.tar.gz -C /tmp trivy \
    && install -m 0755 /tmp/trivy /usr/local/bin/trivy \
    && rm -f /tmp/trivy.tar.gz /tmp/trivy \
    && trivy --version

# python
COPY --from=ghcr.io/astral-sh/uv:0.13.10 /uv /uvx /usr/local/bin/
ENV PYTHONPYCACHEPREFIX=/home/vscode/.cache/pycache

ENV VIRTUAL_ENV=/opt/venv \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1
RUN python3 -m venv "${VIRTUAL_ENV}" \
    && chown -R vscode:vscode "${VIRTUAL_ENV}"
ENV PATH="${VIRTUAL_ENV}/bin:${PATH}"

USER vscode
RUN --mount=type=cache,target=/home/vscode/.cache/pip,uid=1000,gid=1000 \
    pip install \
        pre-commit \
        ruff \
        pyyaml \
        requests \
        jinja2 \
        yamllint

# nodejs
ENV FNM_DIR=/home/vscode/.local/share/fnm \
    PNPM_HOME=/home/vscode/.local/share/pnpm
ENV PATH="${FNM_DIR}:${FNM_DIR}/aliases/default/bin:${PNPM_HOME}/bin:${PNPM_HOME}:/home/vscode/.local/bin:/home/vscode/.opencode/bin:${PATH}"

# The fnm installer itself is not version-pinned; the node version it installs is.
RUN curl -fsSL https://fnm.vercel.app/install | bash -s -- --install-dir "${FNM_DIR}" --skip-shell \
    && fnm install "${NODE_VERSION}" \
    && fnm default "${NODE_VERSION}" \
    && node --version \
    && npm --version

# pnpm. PNPM_HOME and its bin/ are pre-created as vscode above: the cache mount
# below only creates $PNPM_HOME/store, and if it also had to create the parent
# it would leave it root-owned, making `pnpm setup` fail to create bin/.
RUN --mount=type=cache,target=/home/vscode/.npm,uid=1000,gid=1000 \
    npm install -g pnpm@${PNPM_VERSION} \
    && pnpm setup \
    && pnpm --version

# Install codegraph
RUN --mount=type=cache,target=/home/vscode/.local/share/pnpm/store,uid=1000,gid=1000 \
    set -eu \
    && pnpm add -g @colbymchenry/codegraph@1.6.2

# omp (oh-my-pi) coding agent: official standalone installer with
# SHA-256-verified downloads (https://omp.sh/docs/install). Not version-
# pinned: the build takes the latest release and scripts/agent-update.sh
# (postStartCommand) updates it on every container start — the image is
# rebuilt rarely. The installer script itself is not version-pinned either —
# same precedent as the fnm installer.
RUN set -eu \
    && curl -fsSL https://omp.sh/install | sh -s -- --binary \
    && omp --version \
    && mkdir -p ~/.config/fish/completions \
    && omp completions fish > ~/.config/fish/completions/omp.fish

# opencode coding agent: official installer, not version-pinned (the installer
# script itself is not pinned either — same precedent as the fnm/omp
# installers): the build takes the latest release and
# scripts/agent-update.sh (postStartCommand) updates it on every container
# start. Installs to ~/.opencode/bin, which the ENV PATH above already
# covers; --no-modify-path leaves the image shell config untouched. The
# installer picks the AVX2 or baseline build from the build host's CPU flags.
RUN curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path \
    && "$HOME/.opencode/bin/opencode" --version
