# syntax=docker/dockerfile:1
FROM node:slim AS packages
RUN install -d -o node -g node /opt/pi-runtime
WORKDIR /opt/pi-runtime
USER node
RUN npm install --registry=https://registry.npmjs.org --omit=dev --ignore-scripts --no-audit --no-fund --no-update-notifier \
      @earendil-works/pi-coding-agent \
      @agent-sh/computer-use-linux \
      @juicesharp/rpiv-advisor @juicesharp/rpiv-web-tools \
      @tintinweb/pi-subagents @tintinweb/pi-tasks \
      pi-mcp-adapter pi-slate \
    && node node_modules/@agent-sh/computer-use-linux/npm/install.js \
    && node_modules/.bin/pi --version >/dev/null \
    && node_modules/.bin/computer-use-linux --help >/dev/null

FROM node:slim
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      at-spi2-core ca-certificates chromium dbus-x11 fonts-dejavu-mono libfile-mimeinfo-perl \
      libglib2.0-bin lxterminal openbox ripgrep tigervnc-standalone-server tini util-linux \
      wmctrl x11-utils xdg-utils xdotool \
    && rm -rf /var/lib/apt/lists/* \
    && install -d -m 0700 -o node -g node /home/node/.config /home/node/.pi /home/node/.pi/agent \
    && install -d -o node -g node /workspace \
    && install -d -m 1777 /tmp/.X11-unix

COPY --from=packages --chown=0:0 /opt/pi-runtime/ /opt/pi-runtime/
# Let configured npm package declarations resolve to the baked package while keeping user settings writable.
RUN node <<'PI_NPM_LINKS'
const { execFileSync } = require('node:child_process');
const { mkdirSync, symlinkSync } = require('node:fs');
const { dirname, join } = require('node:path');
const runtime = '/opt/pi-runtime';
const globalRoot = execFileSync('npm', ['root', '-g'], { encoding: 'utf8' }).trim();
for (const name of Object.keys(require(`${runtime}/package.json`).dependencies)) {
  const pkg = join(runtime, 'node_modules', name);
  if (!require(`${pkg}/package.json`).pi?.extensions?.length) continue;
  const link = join(globalRoot, name);
  mkdirSync(dirname(link), { recursive: true });
  symlinkSync(pkg, link, 'dir');
}
PI_NPM_LINKS

# Openbox uses the generic XDG MIME defaults for URI and HTML dispatch.
COPY --chown=node:node --chmod=0600 <<'MIMEAPPS' /home/node/.config/mimeapps.list
[Default Applications]
x-scheme-handler/http=chromium.desktop;
x-scheme-handler/https=chromium.desktop;
text/html=chromium.desktop;
application/xhtml+xml=chromium.desktop;

# Debian's Chromium launcher does not declare the standard XHTML MIME type.
[Added Associations]
application/xhtml+xml=chromium.desktop;
MIMEAPPS

# Expose Chromium page controls to Computer Use on the private AT-SPI bus.
COPY --chmod=0644 <<'CHROMIUM' /etc/chromium.d/pi-desktop
CHROMIUM_FLAGS="$CHROMIUM_FLAGS --force-renderer-accessibility"
CHROMIUM

ENV PATH=/opt/pi-bin:/opt/pi-runtime/node_modules/.bin:$PATH \
    HOME=/home/node \
    PI_CODING_AGENT_DIR=/home/node/.pi/agent \
    PI_OFFLINE=1 \
    PI_VIEWER=0 \
    LANG=C.UTF-8

# The mount over ~/.pi must not hide baked packages. Load each package by its manifest while
# preserving explicit user/project declarations, exclusions, and built-in MCP selection.
COPY --chmod=0755 <<'PI_WRAPPER' /opt/pi-bin/pi
#!/usr/bin/env node
const { readFileSync, realpathSync } = require('node:fs');
const { homedir } = require('node:os');
const { basename, join, matchesGlob, posix, relative, resolve } = require('node:path');
const runtime = '/opt/pi-runtime';
const cli = `${runtime}/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js`;
const args = process.argv.slice(2);
const defaults = [];
const env = process.env;
const run = () => process.execve(process.execPath, [process.execPath, cli, ...defaults, ...args], env);
const expand = path => path === '~' ? homedir() : path.replace(/^~\//, `${homedir()}/`);
const array = value => Array.isArray(value) ? value : [];
const settings = dir => {
  try { return JSON.parse(readFileSync(join(dir, 'settings.json'), 'utf8').replace(/^\uFEFF/, '')) ?? {}; }
  catch { return {}; } // Pi owns settings diagnostics; do not echo settings or parse errors.
};
const flags = [];
const explicit = [];
let first;
let agent = env.PI_CODING_AGENT_DIR || join(homedir(), '.pi/agent');
for (let i = 0; i < args.length && args[i] !== '--'; i++) {
  const arg = args[i];
  if (arg === '--agent-dir') {
    if (!args[i + 1]) run(); // Keep Pi's error for the missing value.
    agent = args[++i];
    continue;
  }
  first ??= arg;
  if (arg === '--extension' || arg === '-e') {
    if (args[i + 1]) explicit.push(args[++i]);
  } else {
    flags.push(arg);
  }
}
if (['auth', 'login', 'logout', 'install', 'remove', 'uninstall', 'update', 'list', 'config', 'mcp'].includes(first) ||
    flags.some(arg => ['--no-extensions', '-ne', '--version', '-v'].includes(arg))) run();

const userDir = resolve(expand(agent));
const projectDir = resolve('.pi');
const user = settings(userDir);
// Let Pi decide project trust and handle any project declarations. Do not load a second copy.
const project = flags.some(arg => arg === '-na' || arg === '--no-approve') ? {} : settings(projectDir);
const userExtensions = array(user.extensions);
const projectExtensions = array(project.extensions);
const declared = (value, dir, name, pkg) => {
  const source = typeof value === 'string' ? value : value?.source;
  if (typeof source !== 'string') return false;
  if (source === `npm:${name}` || source.startsWith(`npm:${name}@`)) return true;
  if (!/^(?:\/|\.\.?\/|~\/)/.test(source)) return false;
  try { return realpathSync(resolve(dir, expand(source))) === pkg; }
  catch { return false; }
};
const excluded = (file, dir, patterns) => {
  const exact = (sign) => patterns.some(pattern => typeof pattern === 'string' && pattern.startsWith(sign) &&
    resolve(dir, expand(pattern.slice(1))) === file);
  return exact('-') || (!exact('+') && patterns.some(pattern => typeof pattern === 'string' && pattern.startsWith('!') &&
    [file, relative(dir, file), basename(file)].some(path => matchesGlob(path, pattern.slice(1)))));
};
for (const name of Object.keys(require(`${runtime}/package.json`).dependencies)) {
  const pkg = `${runtime}/node_modules/${name}`;
  const entries = require(`${pkg}/package.json`).pi?.extensions;
  if (!entries?.length) continue;
  // Avoid a second MCP backend unless the mounted profile explicitly disables Pi's built-in MCP.
  if (name === 'pi-mcp-adapter' && (!userExtensions.includes('-builtin:mcp') ||
      projectExtensions.includes('+builtin:mcp') || explicit.includes('builtin:mcp') || flags.includes('--no-mcp'))) continue;
  if (array(user.packages).some(value => declared(value, userDir, name, pkg)) ||
      array(project.packages).some(value => declared(value, projectDir, name, pkg)) ||
      explicit.some(value => declared(value, process.cwd(), name, pkg))) continue;
  if (entries.some(entry => {
    const file = posix.resolve(pkg, entry);
    return excluded(file, userDir, userExtensions) || excluded(file, projectDir, projectExtensions);
  })) continue;
  defaults.push('--extension', pkg);
}
run();
PI_WRAPPER

COPY --chmod=0755 <<'LAUNCHER' /usr/local/bin/pi-desktop
#!/bin/bash
set -euo pipefail
umask 077

fail() { printf 'pi-desktop: %s\n' "$*" >&2; exit 1; }

[[ $EUID -ne 0 && $# -gt 0 ]] || fail 'non-root user and a terminal command are required'
unset DBUS_SESSION_BUS_ADDRESS DBUS_SYSTEM_BUS_ADDRESS AT_SPI_BUS_ADDRESS NO_AT_BRIDGE WAYLAND_DISPLAY
unset COMPUTER_USE_LINUX_ENABLE_SHELL COMPUTER_USE_LINUX_FORCE_YDOTOOL_KEYBOARD COMPUTER_USE_LINUX_FORCE_YDOTOOL_POINTER
unset COMPUTER_USE_LINUX_FORCE_PORTAL_KEYBOARD COMPUTER_USE_LINUX_FORCE_PORTAL_POINTER PIXELFLUX_CU PIXELFLUX_CU_TOKEN
export DISPLAY=:17 XDG_SESSION_TYPE=x11 GDK_BACKEND=x11 XDG_RUNTIME_DIR=/tmp/pi-desktop
export COMPUTER_USE_LINUX_SCREENSHOT_BACKEND=x11 COMPUTER_USE_LINUX_FORCE_XDOTOOL_KEYBOARD=1 COMPUTER_USE_LINUX_INDICATOR=0
mkdir -m 0700 -- "$XDG_RUNTIME_DIR" || fail 'cannot create the private runtime directory; recreate the container if it was uncleanly stopped'
export XAUTHORITY="$XDG_RUNTIME_DIR/Xauthority"
children=()
viewer_socket=
cleanup() {
    local status=$?
    trap - EXIT
    if ((${#children[@]})); then
        kill -TERM "${children[@]}" 2>/dev/null || true
        wait "${children[@]}" 2>/dev/null || true
    fi
    if [[ -n $viewer_socket && -S $viewer_socket && ! -L $viewer_socket ]]; then
        rm -f -- "$viewer_socket"
    fi
    rm -rf -- "$XDG_RUNTIME_DIR"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

# Write one FamilyLocal MIT-MAGIC-COOKIE-1 record directly to a private file.
# The random credential never passes through argv, the environment, or stdout.
node --input-type=commonjs - "$XAUTHORITY" <<'COOKIE'
const { randomBytes } = require('node:crypto');
const { writeFileSync } = require('node:fs');
const { hostname } = require('node:os');
const field = (value) => {
  const data = Buffer.isBuffer(value) ? value : Buffer.from(value);
  const length = Buffer.alloc(2);
  length.writeUInt16BE(data.length);
  return [length, data];
};
const familyLocal = Buffer.from([1, 0]);
const displayNumber = process.env.DISPLAY.slice(1);
const record = Buffer.concat([familyLocal, ...field(hostname()), ...field(displayNumber),
  ...field('MIT-MAGIC-COOKIE-1'), ...field(randomBytes(16))]);
writeFileSync(process.argv[2], record, { flags: 'wx', mode: 0o600 });
COOKIE

rfb_socket="$XDG_RUNTIME_DIR/pi.vnc"
case $PI_VIEWER in
    0) ;;
    1)
        [[ -d /viewer && ! -L /viewer && $(stat -c '%u:%a' /viewer) == "$EUID:700" ]] \
            || fail 'viewer requires /viewer owned by the runtime user with mode 0700'
        [[ ! -e /viewer/pi.vnc && ! -L /viewer/pi.vnc ]] || fail 'viewer socket path is already in use'
        viewer_socket=/viewer/pi.vnc
        rfb_socket=$viewer_socket
        ;;
    tcp)
        rfb_password=/run/pi-vnc-passwd
        [[ -f $rfb_password && ! -L $rfb_password && -r $rfb_password &&
           $(stat -c '%u:%a:%s' -- "$rfb_password") =~ ^${EUID}:(400|600):(8|16)$ ]] \
            || fail 'TCP viewer requires a readable TigerVNC password file at /run/pi-vnc-passwd, owned by the runtime user with mode 0400 or 0600'
        [[ ,$(findmnt -nro VFS-OPTIONS -M "$rfb_password"), == *,ro,* ]] \
            || fail 'TCP viewer requires /run/pi-vnc-passwd to be mounted read-only'
        rfb_socket=
        # Docker forwards to the container interface; restrict the host side when publishing the port.
        rfb_args=(-rfbport 5900 -localhost=0 -interface 0.0.0.0 -UseIPv6=0 -SecurityTypes TLSVnc -PasswordFile "$rfb_password" -noclipboard)
        ;;
    *) fail 'PI_VIEWER must be 0, 1, or tcp' ;;
esac

# Unix modes have no TCP endpoint; their only RFB endpoint is an owner-only socket.
if [[ -n $rfb_socket ]]; then
    rfb_args=(-rfbport -1 -rfbunixpath "$rfb_socket" -rfbunixmode 0600 -SecurityTypes None)
fi
Xtigervnc "$DISPLAY" -geometry 1280x800 -depth 24 -auth "$XAUTHORITY" -nolisten tcp \
    "${rfb_args[@]}" -AcceptCutText=0 -SendCutText=0 -SetPrimary=0 -SendPrimary=0 -AllowOverride=desktop &
x_pid=$!
children+=("$x_pid")

ready() {
    local pid=$1 message=$2 attempt
    shift 2
    for ((attempt=0; attempt<50; attempt++)); do
        kill -0 "$pid" 2>/dev/null || fail "$message (process exited)"
        if timeout 1s "$@" >/dev/null 2>&1; then return 0; fi
        sleep 0.1
    done
    fail "$message (timed out)"
}
ready "$x_pid" 'private X display did not become ready' xdpyinfo
if [[ -n $rfb_socket ]]; then
    [[ -S $rfb_socket && ! -L $rfb_socket && $(stat -c '%u:%a' "$rfb_socket") == "$EUID:600" ]] \
        || fail 'viewer socket was not created with the required owner and mode'
fi

export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/session.sock"
dbus-daemon --session --nofork --nopidfile --address="$DBUS_SESSION_BUS_ADDRESS" &
bus_pid=$!
children+=("$bus_pid")
ready "$bus_pid" 'private D-Bus did not become ready' gdbus call --session --dest org.freedesktop.DBus \
    --object-path /org/freedesktop/DBus --method org.freedesktop.DBus.ListNames
# Enable GTK accessibility before any terminal or browser starts.
timeout 10s gdbus call --session --dest org.a11y.Bus --object-path /org/a11y/bus \
    --method org.freedesktop.DBus.Properties.Set org.a11y.Status IsEnabled '<true>' >/dev/null
timeout 10s gdbus call --session --dest org.a11y.Bus --object-path /org/a11y/bus \
    --method org.a11y.Bus.GetAddress >/dev/null
printf '%s\n' "$DBUS_SESSION_BUS_ADDRESS" > "$XDG_RUNTIME_DIR/session-bus"

openbox &
wm_pid=$!
children+=("$wm_pid")
ready "$wm_pid" 'Openbox did not register as the X window manager' wmctrl -m

lxterminal --no-remote --title=Pi --geometry=120x38 --working-directory="$PWD" -e "$@" &
children+=("$!")
wait -n "${children[@]}"
LAUNCHER

WORKDIR /workspace
USER node
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/pi-desktop"]
CMD ["pi"]
