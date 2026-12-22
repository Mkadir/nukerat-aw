#!/usr/bin/env bash

# NukeRat one-shot builder for a Linux team server.
#
# Installs the server when needed, creates an operator, starts the team server
# automatically and writes the connection config into the directory the
# builder was launched from.
#
# Usage:
#   sudo bash builder.sh [--name <operator>] [--host <public-ip>] [--port <port>]
#                        [--systemd] [--skip-install]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="${SCRIPT_DIR}/$(basename "${BASH_SOURCE[0]}")"
OUT_DIR="${NUKERAT_OUT_DIR:-$PWD}"
OUT_DIR="$(cd "${OUT_DIR}" && pwd)"
CONFIG_OUT="${OUT_DIR}/nukerat-connection.json"
CLIENT_CONFIG_OUT="${OUT_DIR}/nukerat-client-config.json"
SERVER_LOG="${OUT_DIR}/nukerat-server.log"
SERVER_PIDFILE="${OUT_DIR}/nukerat-server.pid"
VENV_PY="${SCRIPT_DIR}/server/venv/bin/python3"

OPERATOR_NAME="operator"
SKIP_INSTALL=0
USE_SYSTEMD=0
HOST_OVERRIDE="${NUKERAT_HOST:-}"
PORT_OVERRIDE="${NUKERAT_PORT:-}"

usage() {
  cat <<EOF
Usage: sudo bash builder.sh [options]

On a Linux team server the builder installs missing dependencies, creates an
operator, starts the NukeRat team server and writes the connection config to
the directory it was launched from.

Options:
  --name <name>    Operator name to create (default: operator)
  --host <host>    Host/IP written into the connection config
  --port <port>    Team server port (default: value from server.conf)
  --systemd        Install and start a systemd unit instead of nohup
  --skip-install   Do not run install/linux.sh when server/venv is missing
  -h, --help       Show this help
EOF
}

ORIG_ARGS=("$@")

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) OPERATOR_NAME="${2:-}"; shift 2 ;;
    --host) HOST_OVERRIDE="${2:-}"; shift 2 ;;
    --port) PORT_OVERRIDE="${2:-}"; shift 2 ;;
    --systemd) USE_SYSTEMD=1; shift ;;
    --skip-install) SKIP_INSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

OPERATOR_NAME="$(printf '%s' "${OPERATOR_NAME}" | tr -cd 'a-zA-Z0-9_-')"
if [[ -z "${OPERATOR_NAME}" ]]; then
  OPERATOR_NAME="operator"
fi

if [[ "${EUID}" -ne 0 && "${NUKERAT_NO_SUDO:-0}" != "1" ]]; then
  if command -v sudo >/dev/null 2>&1; then
    export NUKERAT_OUT_DIR="${OUT_DIR}"
    exec sudo -E bash "${SCRIPT_PATH}" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
  fi
fi

if [[ "$(uname -s)" != "Linux" ]]; then
  echo "[!] builder.sh targets Linux team servers only (found $(uname -s))." >&2
  exit 1
fi

if [[ ! -f "${SCRIPT_DIR}/nukerat.py" || ! -d "${SCRIPT_DIR}/server" ]]; then
  echo "[!] builder.sh must live inside the NukeRat repository (nukerat.py not found)." >&2
  exit 1
fi

# The NukeRat launcher refuses to run the server as root, so the team server
# runs as the invoking (sudo) user or the first regular local user.
if [[ "${EUID}" -eq 0 ]]; then
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    RUN_USER="${SUDO_USER}"
  else
    RUN_USER="$(awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ { print $1; exit }' /etc/passwd)"
  fi
else
  RUN_USER="$(id -un)"
fi

if [[ -z "${RUN_USER}" || "${RUN_USER}" == "root" ]]; then
  echo "[!] The NukeRat server must run as a non-root user." >&2
  echo "    Run the builder with sudo from a regular account." >&2
  exit 1
fi

shq() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

run_as_user() {
  # Runs a command string as the non-root team server user.
  if [[ "${EUID}" -ne 0 ]]; then
    bash -c "$1"
  elif command -v runuser >/dev/null 2>&1; then
    runuser -u "${RUN_USER}" -- bash -c "$1"
  else
    su -s /bin/bash "${RUN_USER}" -c "$1"
  fi
}

if [[ ! -x "${VENV_PY}" ]]; then
  if [[ "${SKIP_INSTALL}" -eq 1 ]]; then
    echo "[!] ${VENV_PY} not found and --skip-install was set." >&2
    exit 1
  fi
  if [[ "${EUID}" -ne 0 ]]; then
    echo "[!] Installing the server requires root (python3-venv, packages)." >&2
    exit 1
  fi
  echo "[*] Installing NukeRat server dependencies (this can take a while) ..."
  bash "${SCRIPT_DIR}/install/linux.sh" server
fi

if [[ ! -x "${VENV_PY}" ]]; then
  echo "[!] server/venv is still missing after installation." >&2
  exit 1
fi

if [[ "${EUID}" -eq 0 ]]; then
  chown -R "${RUN_USER}:" "${SCRIPT_DIR}/server" "${SCRIPT_DIR}/implants" 2>/dev/null || true
fi

conf_get() {
  # Reads one value from server.conf
  "${VENV_PY}" - "${SCRIPT_DIR}/server/server.conf" "$1" "$2" <<'PY'
import configparser, sys
parser = configparser.ConfigParser(interpolation=None)
parser.read(sys.argv[1], encoding="utf-8")
try:
    print(parser.get(sys.argv[2], sys.argv[3]).strip())
except Exception:
    print("")
PY
}

if [[ -n "${PORT_OVERRIDE}" ]]; then
  run_as_user "cd $(shq "${SCRIPT_DIR}") && $(shq "${VENV_PY}") $(shq "${SCRIPT_DIR}/nukerat.py") server config set server.port $(shq "${PORT_OVERRIDE}")" >/dev/null
fi

PORT="$(conf_get server port || true)"
PORT="${PORT:-9000}"
TLS_FLAG="$(conf_get server.tls tls || true)"
CERTFILE="$(conf_get server.tls certfile || true)"
KEYFILE="$(conf_get server.tls keyfile || true)"
SCHEME="http"
case "${TLS_FLAG,,}" in
  1|true|yes|on)
    if [[ -n "${CERTFILE}" && "${CERTFILE}" != "none" && -f "${CERTFILE}" && \
          -n "${KEYFILE}" && "${KEYFILE}" != "none" && -f "${KEYFILE}" ]]; then
      SCHEME="https"
    fi
    ;;
esac

# Create the operator. key_add writes <name>.key into its working directory,
# so run it from OUT_DIR when that directory is writable by the server user.
KEY_DIR="${OUT_DIR}"
if ! run_as_user "test -w $(shq "${OUT_DIR}")"; then
  KEY_DIR="$(mktemp -d)"
  chmod 755 "${KEY_DIR}"
fi

echo "[*] Creating operator '${OPERATOR_NAME}' ..."
KEY_OUTPUT="$(run_as_user "cd $(shq "${KEY_DIR}") && $(shq "${VENV_PY}") $(shq "${SCRIPT_DIR}/nukerat.py") server key add $(shq "${OPERATOR_NAME}")" 2>&1)" || {
  printf '%s\n' "${KEY_OUTPUT}" >&2
  exit 1
}
OP_LINE="$(printf '%s\n' "${KEY_OUTPUT}" | grep -E '^[^:[:space:]]+:[^:[:space:]]+:[^:[:space:]]+$' | head -n 1 || true)"
if [[ -z "${OP_LINE}" ]]; then
  echo "[!] Failed to parse the operator key:" >&2
  printf '%s\n' "${KEY_OUTPUT}" >&2
  exit 1
fi
OP_USER="${OP_LINE%%:*}"
OP_REST="${OP_LINE#*:}"
OP_PASS="${OP_REST%%:*}"
OP_SECRET="${OP_REST#*:}"

CREATED_KEY="$(ls -t "${KEY_DIR}"/*.key 2>/dev/null | head -n 1 || true)"
if [[ "${KEY_DIR}" != "${OUT_DIR}" && -n "${CREATED_KEY}" ]]; then
  cp "${CREATED_KEY}" "${OUT_DIR}/$(basename "${CREATED_KEY}")"
  CREATED_KEY="${OUT_DIR}/$(basename "${CREATED_KEY}")"
fi

port_open() {
  "${VENV_PY}" - "${PORT}" <<'PY'
import socket, sys
sock = socket.socket()
sock.settimeout(1)
try:
    sock.connect(("127.0.0.1", int(sys.argv[1])))
    sock.close()
    sys.exit(0)
except OSError:
    sys.exit(1)
PY
}

touch "${SERVER_LOG}" "${SERVER_PIDFILE}" 2>/dev/null || true
if [[ "${EUID}" -eq 0 ]]; then
  chown "${RUN_USER}:" "${SERVER_LOG}" "${SERVER_PIDFILE}" 2>/dev/null || true
fi

if port_open; then
  echo "[*] A team server is already listening on port ${PORT}; skipping start."
else
  if [[ "${USE_SYSTEMD}" -eq 1 && "${EUID}" -eq 0 ]] && command -v systemctl >/dev/null 2>&1; then
    echo "[*] Installing systemd unit nukerat-server.service ..."
    cat > /etc/systemd/system/nukerat-server.service <<EOF
[Unit]
Description=NukeRat team server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${RUN_USER}
WorkingDirectory=${SCRIPT_DIR}
ExecStart=${VENV_PY} ${SCRIPT_DIR}/nukerat.py server start
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now nukerat-server.service
  else
    echo "[*] Starting the NukeRat team server in the background ..."
    run_as_user "cd $(shq "${SCRIPT_DIR}") && nohup $(shq "${VENV_PY}") $(shq "${SCRIPT_DIR}/nukerat.py") server start >> $(shq "${SERVER_LOG}") 2>&1 & echo \$! > $(shq "${SERVER_PIDFILE}")"
  fi
fi

export NUKERAT_USER="${OP_USER}"
export NUKERAT_PASS="${OP_PASS}"
export NUKERAT_SECRET="${OP_SECRET}"
export NUKERAT_OP_LINE="${OP_LINE}"
export NUKERAT_PORT="${PORT}"
export NUKERAT_SCHEME="${SCHEME}"
export NUKERAT_HOST_OVERRIDE="${HOST_OVERRIDE}"
export NUKERAT_CONFIG_OUT="${CONFIG_OUT}"
export NUKERAT_CLIENT_CONFIG_OUT="${CLIENT_CONFIG_OUT}"

echo "[*] Waiting for the team server and writing the connection config ..."
"${VENV_PY}" - <<'PY'
import datetime
import json
import os
import socket
import time
import urllib.request

port = int(os.environ.get("NUKERAT_PORT", "9000"))
scheme = os.environ.get("NUKERAT_SCHEME", "http")
user = os.environ["NUKERAT_USER"]
password = os.environ["NUKERAT_PASS"]
secret = os.environ["NUKERAT_SECRET"]
op_line = os.environ["NUKERAT_OP_LINE"]
host_override = os.environ.get("NUKERAT_HOST_OVERRIDE", "").strip()


def wait_port(timeout=180):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=1):
                return True
        except OSError:
            time.sleep(1)
    return False


def login_retry(timeout=180):
    payload = json.dumps({"user": user, "pass": password, "secret": secret}).encode()
    deadline = time.time() + timeout
    last_error = "no response"
    while time.time() < deadline:
        try:
            req = urllib.request.Request(
                "http://127.0.0.1:%d/auth/login" % port,
                data=payload,
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=5) as resp:
                data = json.loads(resp.read().decode())
            token = data.get("access_token")
            if token:
                return token
            last_error = str(data)[:200]
        except Exception as exc:  # noqa: BLE001
            last_error = str(exc)[:200]
        time.sleep(2)
    raise SystemExit("login failed: %s" % last_error)


def detect_host():
    if host_override:
        return host_override
    try:
        with urllib.request.urlopen("https://api.ipify.org", timeout=5) as resp:
            ip = resp.read().decode().strip()
        if ip and " " not in ip:
            return ip
    except Exception:  # noqa: BLE001
        pass
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.connect(("8.8.8.8", 80))
            ip = sock.getsockname()[0]
        finally:
            sock.close()
        if ip and not ip.startswith("127."):
            return ip
    except Exception:  # noqa: BLE001
        pass
    return "127.0.0.1"


if not wait_port():
    raise SystemExit("the team server did not open port %d in time" % port)

token = login_retry()
host = detect_host()
entry = {
    "id": "%d-builder" % int(time.time() * 1000),
    "name": user,
    "ip": "%s://%s" % (scheme, host),
    "port": str(port),
    "user": user,
    "pass": password,
    "secret": secret,
    "token": token,
}
connection = {
    "name": user,
    "operator_key": op_line,
    "protocol": scheme,
    "host": host,
    "port": str(port),
    "url": "%s://%s:%d" % (scheme, host, port),
    "client_config": {"servers": [entry]},
    "created_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
}
with open(os.environ["NUKERAT_CONFIG_OUT"], "w", encoding="utf-8") as handle:
    json.dump(connection, handle, indent=2)
with open(os.environ["NUKERAT_CLIENT_CONFIG_OUT"], "w", encoding="utf-8") as handle:
    json.dump({"servers": [entry]}, handle, indent=2)
print("  Server URL    : %s://%s:%d" % (scheme, host, port))
PY

if [[ "${EUID}" -eq 0 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
  chown "${SUDO_USER}:" "${CONFIG_OUT}" "${CLIENT_CONFIG_OUT}" 2>/dev/null || true
  if [[ -n "${CREATED_KEY:-}" && -f "${CREATED_KEY}" ]]; then
    chown "${SUDO_USER}:" "${CREATED_KEY}" 2>/dev/null || true
  fi
fi

if [[ "${KEY_DIR}" != "${OUT_DIR}" ]]; then
  rm -rf "${KEY_DIR}"
fi

echo
echo "=============================================================="
echo " NukeRat team server is ready"
echo "=============================================================="
echo " Operator      : ${OP_USER}"
echo " Operator key  : ${CREATED_KEY:-<see connection config>}"
echo " Connection    : ${CONFIG_OUT}"
echo " Client config : ${CLIENT_CONFIG_OUT}"
echo " Server log    : ${SERVER_LOG}"
echo
echo " Allow TCP/${PORT} in the firewall/security group."
echo " Use ${CLIENT_CONFIG_OUT} as the GUI config.json, or paste the operator key in Servers -> Add."
