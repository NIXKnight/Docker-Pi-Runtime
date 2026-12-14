# Docker Pi Runtime

This image provides Pi 1.10.0 on the latest Ubuntu LTS with the official Node.js LTS distribution, a private X11 desktop, VNC access, Google Chrome, Ubuntu desktop fonts, and packaged Pi extensions. The runtime also includes Ubuntu's Python 3 distribution with the standard-library `sqlite3` module, the `python3-yaml` package, and the SQLite CLI for repository workflows. `/home/node/.pi` is declared as persistent storage so authentication, settings, sessions, and managed packages can survive container replacement.

The runtime combines the floating `ubuntu:latest` base with the complete `/usr/local` distribution from the floating official `node:lts-slim` image; Ubuntu's `nodejs` and `npm` packages are not installed. Because both aliases intentionally track upstream, use `--pull` whenever rebuilding.

Ubuntu's default English desktop font packages are installed explicitly, Fontconfig applies deterministic RGB slight hinting through `config/99-ubuntu-rendering.conf`, and LXTerminal uses `Ubuntu Mono 11`.

## Build

```sh
docker build --pull -t docker-pi-runtime:local .
```

The browser is Google Chrome stable installed without a package version pin from Google's signed apt repository. The image preserves the `chromium` command and `chromium.desktop` MIME integration through repository-managed wrapper and desktop files, always enables renderer accessibility, and does not disable Chrome's sandbox. The upstream repository currently provides `amd64` and `arm64` packages; builds fail with a clear error for other `TARGETARCH` values.

## Persistent Pi home

Create a named volume:

```sh
docker volume create docker-pi-runtime-home
```

Initialize it before running Pi. The init command preserves existing settings, ensures `pi-hindsight`, `pi-mcp-adapter`, and `pi-schedule-prompt` are installed, and disables Pi's built-in MCP implementation so only the adapter owns `/mcp`.

```sh
docker run --rm \
  --cap-drop=ALL \
  --security-opt=no-new-privileges \
  --mount type=volume,src=docker-pi-runtime-home,dst=/home/node/.pi \
  --entrypoint /usr/bin/tini \
  docker-pi-runtime:local -- /usr/local/bin/pi-init
```

## Conversational Hindsight memory

`pi-hindsight` is installed as an unpinned Pi package and persists with `/home/node/.pi`. Its Hindsight backend is external and separate from this image; this repository does not run or configure a backend service.

For one global conversational bank rather than repository-oriented project banks, runtime-mount a private `~/.hindsight/config` file containing the plugin's `api_url` setting at `/home/node/.hindsight/config`, pass any required credential through `HINDSIGHT_API_KEY`, set the bank with `HINDSIGHT_BANK_ID`, and set `HINDSIGHT_SCOPING=global`. Pass environment variables by name so Docker reads their values from the launching environment instead of placing values in the command line or image:

```sh
docker run --rm -it \
  --cap-drop=ALL \
  --security-opt=no-new-privileges \
  --mount type=volume,src=docker-pi-runtime-home,dst=/home/node/.pi \
  --mount type=bind,src="$HOME/.config/pi-hindsight/config",dst=/home/node/.hindsight/config,readonly \
  --mount type=bind,src="$PWD",dst=/workspace \
  -e HINDSIGHT_API_KEY \
  -e HINDSIGHT_BANK_ID \
  -e HINDSIGHT_SCOPING=global \
  --entrypoint /usr/bin/tini \
  docker-pi-runtime:local -- pi
```

The mounted config file is required because `pi-hindsight` reads the backend address from `api_url`; keep the file private and inject its actual value only at runtime. `HINDSIGHT_API_KEY` is needed only when required by the external backend. With `HINDSIGHT_SCOPING=global`, the `HINDSIGHT_BANK_ID` bank is the primary recall and retain target for every working directory. Without `~/.hindsight/config`, the extension loads but remains dormant, marks itself as not configured when a prompt starts, and skips recall and retain.

## Interactive CLI

```sh
docker run --rm -it \
  --cap-drop=ALL \
  --security-opt=no-new-privileges \
  --mount type=volume,src=docker-pi-runtime-home,dst=/home/node/.pi \
  --mount type=bind,src="$PWD",dst=/workspace \
  --entrypoint /usr/bin/tini \
  docker-pi-runtime:local -- pi
```

## Bind-mounted Pi home

A host directory can replace the named volume. It must contain the complete Pi home and be writable by container UID/GID 1000. Run the same init command against the bind mount before starting Pi.

```sh
docker run --rm \
  --cap-drop=ALL \
  --security-opt=no-new-privileges \
  --mount type=bind,src=/absolute/path/to/.pi,dst=/home/node/.pi \
  --entrypoint /usr/bin/tini \
  docker-pi-runtime:local -- /usr/local/bin/pi-init
```

## Graphical desktop

Create a TigerVNC password file outside the repository. It must be owned by UID/GID 1000, have mode `0600` or `0400`, and contain the 8- or 16-byte format produced by `tigervncpasswd`.

```sh
install -d -m 0700 "$HOME/.config/tigervnc"
tigervncpasswd "$HOME/.config/tigervnc/docker-pi-runtime.passwd"
chmod 0600 "$HOME/.config/tigervnc/docker-pi-runtime.passwd"
```

Start the desktop after initializing the Pi home:

```sh
docker run --rm -d \
  --name docker-pi-runtime \
  --network bridge \
  --cap-drop=ALL \
  --security-opt=no-new-privileges \
  -e PI_VIEWER=tcp \
  -p 127.0.0.1:5900:5900 \
  --mount type=volume,src=docker-pi-runtime-home,dst=/home/node/.pi \
  --mount type=bind,src="$PWD",dst=/workspace \
  --mount type=bind,src="$HOME/.config/tigervnc/docker-pi-runtime.passwd",dst=/run/pi-vnc-passwd,readonly \
  docker-pi-runtime:local
```

Connect with a TLS-capable VNC client:

```sh
xtigervncviewer -SecurityTypes TLSVnc 127.0.0.1::5900
```

Stop the desktop:

```sh
docker stop docker-pi-runtime
```

A host security profile that blocks Chrome's user-namespace or setuid sandbox operations can prevent browser startup. Correct the host seccomp policy rather than adding `--no-sandbox`.

## Initialization behavior

`scripts/pi-init` reads `~/.pi/agent/settings.json` without printing it, preserves unrelated keys and entries, adds exactly one trailing `-builtin:mcp` entry, and writes semantic changes by atomic rename with private permissions. It invokes official `pi install` commands only when a required declaration or managed installation is missing or the managed Git checkout has the wrong commit.

The scheduler source is `git:github.com/NIXKnight/pi-schedule-prompt@567e0e15a1c895462690b5e9611b91451eceffc3`, installed at `/home/node/.pi/agent/git/github.com/NIXKnight/pi-schedule-prompt`. Initialization replaces legacy `npm:pi-schedule-prompt` declarations, including versioned and object entries, with this pinned source and collapses duplicate managed scheduler declarations while preserving the first entry's resource filters. Inactive npm cache files may remain; they are not declarations. Git is available in both build and runtime stages so existing Pi homes can install the configured Git package.

An existing volume hides the image's bundled Pi home. A read-only settings bind also overrides the bundled declarations: its owner must replace the npm scheduler declaration with the exact Git source separately, and cannot use this initializer to edit that file. Check the effective declarations and Git `HEAD`; package version `0.5.1` alone does not identify the corrected scheduler. Trusted project settings or manually loaded extensions can introduce other sources. The fix retains public extension-hook timing limitations and does not establish a strict idle-only guarantee.

## Published images

The GitHub Actions workflow publishes `linux/amd64` images to `ghcr.io/nixknight/docker-pi-runtime`. Every image is tagged only with the seven-character Git commit SHA that produced it.

```sh
docker pull ghcr.io/nixknight/docker-pi-runtime:<short-sha>
```

## References

- [Docker Official Node.js image variants](https://github.com/nodejs/docker-node#image-variants)
- [Ubuntu 26.04 LTS releases](https://releases.ubuntu.com/26.04/)
- [Ubuntu Chromium Snap transition](https://packages.ubuntu.com/resolute/chromium-browser)
- [Google Linux software repositories](https://www.google.com/linuxrepositories/)
- [Pi package installation and management](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/packages.md#install-and-manage-packages)
- [Pi resource settings](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/settings.md#resources)
- [Pinned pi-schedule-prompt source](https://github.com/NIXKnight/pi-schedule-prompt/tree/567e0e15a1c895462690b5e9611b91451eceffc3)
- [pi-hindsight installation and configuration](https://github.com/anh-chu/pi-hindsight#readme)
