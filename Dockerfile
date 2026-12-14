# syntax=docker/dockerfile:1
FROM node:lts-slim AS node-distribution

FROM ubuntu:latest AS ubuntu-node-base
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates git libatomic1 libstdc++6 \
    && rm -rf /var/lib/apt/lists/* \
    && usermod --login node --home /home/node --move-home ubuntu \
    && groupmod --new-name node ubuntu
COPY --from=node-distribution /usr/local/ /usr/local/
RUN test "$(id -u node)" = 1000 \
    && test "$(id -g node)" = 1000 \
    && grep -q '^ID=ubuntu$' /etc/os-release \
    && node --version \
    && npm --version

FROM ubuntu-node-base AS chrome-repository
ARG TARGETARCH
RUN case "$TARGETARCH" in \
      amd64|arm64) ;; \
      *) printf 'Google Chrome stable is unsupported for TARGETARCH=%s; supported architectures: amd64, arm64\n' "$TARGETARCH" >&2; exit 1 ;; \
    esac \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends curl \
    && install -d -m 0755 /usr/share/keyrings \
    && curl -fsSL https://dl.google.com/linux/linux_signing_key.pub -o /usr/share/keyrings/google-chrome.asc \
    && rm -rf /var/lib/apt/lists/*

FROM ubuntu-node-base AS packages
RUN install -d -o node -g node /opt/pi-runtime \
    && install -d -m 0700 -o node -g node /home/node/.pi /home/node/.pi/agent
WORKDIR /opt/pi-runtime
USER node
ENV HOME=/home/node \
    PI_CODING_AGENT_DIR=/home/node/.pi/agent
RUN npm install --registry=https://registry.npmjs.org --omit=dev --ignore-scripts --no-audit --no-fund --no-update-notifier \
      @earendil-works/pi-coding-agent@1.10.0 \
    && for package in \
      @agent-sh/computer-use-linux \
      @juicesharp/rpiv-advisor @juicesharp/rpiv-web-tools \
      @tintinweb/pi-subagents @tintinweb/pi-tasks \
      pi-hindsight pi-mcp-adapter pi-slate; \
    do node_modules/.bin/pi install "npm:$package"; done \
    && node_modules/.bin/pi install git:github.com/NIXKnight/pi-schedule-prompt@567e0e15a1c895462690b5e9611b91451eceffc3 \
    && test "$(git -C /home/node/.pi/agent/git/github.com/NIXKnight/pi-schedule-prompt rev-parse HEAD)" = 567e0e15a1c895462690b5e9611b91451eceffc3 \
    && test "$(node_modules/.bin/pi --version)" = 1.10.0 \
    && /home/node/.pi/agent/npm/node_modules/.bin/computer-use-linux --help >/dev/null \
    && chmod 0700 /home/node/.pi /home/node/.pi/agent

FROM ubuntu-node-base
COPY --from=chrome-repository /usr/share/keyrings/google-chrome.asc /usr/share/keyrings/google-chrome.asc
COPY --chmod=0644 config/google-chrome.sources /etc/apt/sources.list.d/google-chrome.sources
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      at-spi2-core ca-certificates dbus-x11 fd-find google-chrome-stable libfile-mimeinfo-perl \
      libglib2.0-bin lxterminal openbox ripgrep tigervnc-standalone-server tini util-linux \
      wmctrl x11-utils xclip xdg-utils xdotool xsel \
      fontconfig fontconfig-config fonts-dejavu-core fonts-dejavu-mono fonts-droid-fallback \
      fonts-liberation fonts-liberation-sans-narrow fonts-noto-cjk fonts-noto-color-emoji \
      fonts-noto-core fonts-noto-mono fonts-ubuntu fonts-urw-base35 xfonts-base \
      xfonts-encodings xfonts-utils \
      python3 python3-yaml sqlite3 \
    && rm -rf /var/lib/apt/lists/* \
    && python3 -I -B -c 'import sqlite3, sys, yaml; from yaml import SafeLoader; assert sys.version_info >= (3, 9); connection = sqlite3.connect(":memory:"); assert connection.execute("SELECT 1").fetchone() == (1,); connection.close(); assert yaml.load("ready: true", Loader=SafeLoader) == {"ready": True}' \
    && ln -sTf /usr/bin/fdfind /usr/local/bin/fd \
    && install -d -m 0700 -o node -g node /home/node/.config /home/node/.config/lxterminal \
      /home/node/.pi /home/node/.pi/agent \
    && install -d -o node -g node /workspace \
    && install -d -m 1777 /tmp/.X11-unix

COPY --from=packages --chown=0:0 /opt/pi-runtime/ /opt/pi-runtime/
COPY --from=packages --chown=1000:1000 /home/node/.pi/ /home/node/.pi/
RUN chown 1000:1000 /home/node /home/node/.config /home/node/.config/lxterminal \
      /home/node/.pi /home/node/.pi/agent \
    && chmod 0755 /home/node \
    && chmod 0700 /home/node/.config /home/node/.config/lxterminal /home/node/.pi /home/node/.pi/agent \
    && chmod 0600 /home/node/.pi/agent/settings.json

# Apply the requested deterministic Ubuntu desktop rendering defaults after package rules.
COPY --chmod=0644 config/99-ubuntu-rendering.conf /etc/fonts/conf.d/99-ubuntu-rendering.conf
COPY --chown=node:node --chmod=0600 config/lxterminal.conf /home/node/.config/lxterminal/lxterminal.conf

# Openbox uses the generic XDG MIME defaults for URI and HTML dispatch.
COPY --chown=node:node --chmod=0600 config/mimeapps.list /home/node/.config/mimeapps.list
COPY --chmod=0644 config/chromium.desktop /usr/share/applications/chromium.desktop
COPY --chmod=0755 scripts/chromium /usr/local/bin/chromium

ENV PATH=/opt/pi-runtime/node_modules/.bin:$PATH \
    HOME=/home/node \
    PI_CODING_AGENT_DIR=/home/node/.pi/agent \
    PI_VIEWER=0 \
    LANG=C.UTF-8

COPY --chmod=0755 scripts/pi-desktop /usr/local/bin/pi-desktop
COPY --chmod=0755 scripts/pi-init /usr/local/bin/pi-init

RUN fc-cache -f \
    && command -v chromium >/dev/null \
    && test -x /usr/bin/google-chrome-stable

# Fresh volumes are seeded from the image; bind mounts deliberately replace the complete Pi home.
VOLUME ["/home/node/.pi"]
WORKDIR /workspace
USER node
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/pi-desktop"]
CMD ["pi"]
