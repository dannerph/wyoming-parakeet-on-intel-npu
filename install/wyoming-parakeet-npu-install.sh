#!/usr/bin/env bash

# Copyright (c) 2026 cibernox
# License: MIT | https://github.com/dannerph/wyoming-parakeet-on-intel-npu/blob/main/LICENSE
# Source: https://github.com/dannerph/wyoming-parakeet-on-intel-npu

LOG_FILE="/var/log/wyoming-parakeet-npu-install.log"
mkdir -p "${LOG_FILE%/*}"
touch "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

log() {
  printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"
}

download_logged() {
  local url="$1" destination="$2" http_status curl_rc bytes
  log "GET ${url}"
  if http_status="$(curl --fail --location --silent --show-error \
    --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 900 \
    --output "$destination" --write-out '%{http_code}' "$url")"; then
    bytes="$(stat -c '%s' "$destination" 2>/dev/null || echo 0)"
    log "GET succeeded: HTTP ${http_status}, ${bytes} bytes saved to ${destination}"
  else
    curl_rc=$?
    log "GET FAILED: HTTP ${http_status:-unknown}, curl exit ${curl_rc}: ${url}"
    return "$curl_rc"
  fi
}

log "Starting ${APPLICATION:-wyoming-parakeet-npu} install; full output is being logged to ${LOG_FILE}"
log "Install context: OS=${PCT_OSTYPE:-unknown} ${PCT_OSVERSION:-unknown}, arch=${PCT_ARCH:-unknown}, CTID=${CTID:-unknown}"

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors

log "Running container setup and operating-system update"
setting_up_container
network_check
update_os

msg_info "Installing system dependencies"
log "Installing apt dependencies required by Python, OpenVINO, and the NPU runtime"
$STD apt-get install -y --no-install-recommends \
  ca-certificates \
  curl \
  git \
  libsndfile1 \
  libtbb12 \
  libtbbmalloc2 \
  ocl-icd-libopencl1 \
  python3 \
  python3-dev \
  python3-pip \
  python3-venv \
  tzdata
msg_ok "Installed system dependencies"

msg_info "Installing Intel NPU userspace driver and Level Zero"
NPU_VERSION="${NPU_VERSION:-1.39.1}"
LEVEL_ZERO_VERSION="1.34.0"
DOWNLOAD_DIR="/tmp/wyoming-parakeet-npu-driver"
mkdir -p "$DOWNLOAD_DIR"
cd "$DOWNLOAD_DIR"

RELEASE_API_URL="https://api.github.com/repos/intel/linux-npu-driver/releases/tags/v${NPU_VERSION}"
RELEASE_JSON="${DOWNLOAD_DIR}/release.json"
download_logged "$RELEASE_API_URL" "$RELEASE_JSON"
RELEASE_URL="$(python3 - "$RELEASE_JSON" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as release_file:
    release = json.load(release_file)

print(next((asset["browser_download_url"] for asset in release.get("assets", [])
            if asset["name"].endswith("ubuntu2604.tar.gz")), ""))
PY
)"
if [[ -z "$RELEASE_URL" ]]; then
  log "ERROR: GitHub release ${NPU_VERSION} has no asset ending in ubuntu2604.tar.gz"
  msg_error "Could not find the Ubuntu 26.04 driver archive for Intel NPU driver ${NPU_VERSION}. See ${LOG_FILE}."
  exit 1
fi

download_logged "$RELEASE_URL" "${DOWNLOAD_DIR}/npu-driver.tar.gz"
log "Extracting Intel NPU driver archive"
$STD tar -xzf npu-driver.tar.gz
DRIVER_DEB_COUNT="$(find "$DOWNLOAD_DIR" -maxdepth 1 -type f -name '*.deb' | wc -l)"
log "Intel NPU archive contains ${DRIVER_DEB_COUNT} Debian package(s): $(find "$DOWNLOAD_DIR" -maxdepth 1 -type f -name '*.deb' -printf '%f ' 2>/dev/null)"
if [[ "$DRIVER_DEB_COUNT" -eq 0 ]]; then
  log "ERROR: Driver archive extracted without any .deb packages"
  msg_error "Intel NPU driver archive contained no Debian packages. See ${LOG_FILE}."
  exit 1
fi
log "Installing Intel NPU driver packages from ${DOWNLOAD_DIR}"
$STD apt-get install -y ./*.deb

LEVEL_ZERO_URL="https://snapshot.ppa.launchpadcontent.net/kobuk-team/intel-graphics/ubuntu/20261110T100000Z/pool/main/l/level-zero-loader/libze1_${LEVEL_ZERO_VERSION}-1~26.04~ppa1_amd64.deb"
download_logged "$LEVEL_ZERO_URL" "${DOWNLOAD_DIR}/libze1.deb"
log "Installing Level Zero loader"
$STD apt-get install -y ./libze1.deb
ldconfig
msg_ok "Installed Intel NPU userspace driver and Level Zero"

if ! getent group render >/dev/null 2>&1; then
  groupadd --system render
fi

APP_DIR="/opt/wyoming-parakeet-npu"
DATA_DIR="/var/lib/wyoming-parakeet-npu"
msg_info "Installing Wyoming Parakeet"
APP_GIT_URL="https://github.com/dannerph/wyoming-parakeet-on-intel-npu.git"
log "Cloning application source: ${APP_GIT_URL}"
$STD git clone --depth 1 "$APP_GIT_URL" "$APP_DIR"
log "Creating virtual environment at ${APP_DIR}/.venv"
$STD python3 -m venv "${APP_DIR}/.venv"
log "Upgrading pip"
$STD "${APP_DIR}/.venv/bin/pip" install --upgrade pip
log "Installing application and Python dependencies from ${APP_DIR}"
$STD "${APP_DIR}/.venv/bin/pip" install "$APP_DIR"
mkdir -p "$DATA_DIR"
msg_ok "Installed Wyoming Parakeet"

cat >/etc/default/wyoming-parakeet-npu <<EOF
TZ=Etc/UTC
LANGUAGE=en
DEVICE=NPU
ENCODER_BUCKETS=5
ENCODER_LAZY_BUCKETS=20
WYOMING_URI=tcp://0.0.0.0:10300
DATA_DIR=${DATA_DIR}
EOF

cat >/etc/systemd/system/wyoming-parakeet-npu.service <<EOF
[Unit]
Description=Wyoming Parakeet STT on Intel NPU
After=network-online.target
Wants=network-online.target
ConditionPathExists=/dev/accel/accel0

[Service]
Type=simple
EnvironmentFile=/etc/default/wyoming-parakeet-npu
WorkingDirectory=${APP_DIR}
ExecStartPre=${APP_DIR}/.venv/bin/python -m scripts.bootstrap --data-dir ${DATA_DIR}
ExecStart=${APP_DIR}/.venv/bin/wyoming-parakeet-npu
SupplementaryGroups=render
Restart=on-failure
RestartSec=5
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable wyoming-parakeet-npu.service
if [[ -c /dev/accel/accel0 ]]; then
  log "NPU device exists in the LXC; starting the service asynchronously"
  $STD systemctl start --no-block wyoming-parakeet-npu.service
else
  log "NPU device is not present in the LXC yet; service is enabled but not started"
  msg_warn "NPU passthrough is not configured inside this LXC yet; the service will start after Proxmox passes through /dev/accel/accel0 and restarts the container."
fi

rm -rf "$DOWNLOAD_DIR"
motd_ssh
customize
cleanup_lxc

log "Install script completed successfully"
msg_ok "Native Wyoming Parakeet installation complete. Configure settings in /etc/default/wyoming-parakeet-npu."
msg_ok "Install diagnostics: ${LOG_FILE}"
