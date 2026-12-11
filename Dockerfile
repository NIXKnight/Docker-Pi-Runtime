# syntax=docker/dockerfile:1
FROM node:slim AS packages
RUN install -d -o node -g node /opt/pi-runtime
WORKDIR /opt/pi-runtime
USER node
RUN npm install --registry=https://registry.npmjs.org --omit=dev --ignore-scripts --no-audit --no-fund --no-update-notifier \
      @earendil-works/pi-coding-agent \
    && node_modules/.bin/pi --version >/dev/null

FROM node:slim
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates dbus-x11 fonts-dejavu-mono libglib2.0-bin lxterminal openbox ripgrep \
      tigervnc-standalone-server tini util-linux wmctrl x11-utils \
    && rm -rf /var/lib/apt/lists/* \
    && install -d -m 0700 -o node -g node /home/node/.config /home/node/.pi /home/node/.pi/agent \
    && install -d -o node -g node /workspace \
    && install -d -m 1777 /tmp/.X11-unix

COPY --from=packages --chown=0:0 /opt/pi-runtime/ /opt/pi-runtime/

ENV PATH=/opt/pi-runtime/node_modules/.bin:$PATH \
    HOME=/home/node \
    PI_CODING_AGENT_DIR=/home/node/.pi/agent \
    PI_OFFLINE=1 \
    PI_VIEWER=0 \
    LANG=C.UTF-8

COPY --chmod=0755 <<'LAUNCHER' /usr/local/bin/pi-desktop
#!/bin/bash
set -euo pipefail
umask 077

fail() { printf 'pi-desktop: %s\n' "$*" >&2; exit 1; }

[[ $EUID -ne 0 && $# -gt 0 ]] || fail 'non-root user and a terminal command are required'
unset DBUS_SESSION_BUS_ADDRESS DBUS_SYSTEM_BUS_ADDRESS AT_SPI_BUS_ADDRESS WAYLAND_DISPLAY
export DISPLAY=:17 XDG_SESSION_TYPE=x11 GDK_BACKEND=x11 XDG_RUNTIME_DIR=/tmp/pi-desktop NO_AT_BRIDGE=1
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
