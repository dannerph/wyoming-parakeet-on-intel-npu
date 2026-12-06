#!/usr/bin/env bash

# Copyright (c) 2026 cibernox
# License: MIT | https://github.com/dannerph/wyoming-parakeet-on-intel-npu/blob/main/LICENSE
# Source: https://github.com/dannerph/wyoming-parakeet-on-intel-npu

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors

download_or_fail() {
  local url="$1" destination="$2" description="$3" http_status curl_rc
  if http_status="$(curl --fail --location --silent --show-error \
    --output "$destination" --write-out '%{http_code}' "$url")"; then
    return 0
  else
    curl_rc=$?
    msg_error "${description} request failed: HTTP ${http_status:-unknown}, curl exit ${curl_rc}: ${url}"
    return "$curl_rc"
  fi
}

setting_up_container
network_check
update_os

msg_info "Installing system dependencies"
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
if ! API_STATUS="$(curl --fail --location --silent --show-error \
  --output "$RELEASE_JSON" --write-out '%{http_code}' "$RELEASE_API_URL")"; then
  msg_error "Could not fetch Intel NPU release metadata: ${RELEASE_API_URL} (HTTP ${API_STATUS:-unknown})"
  exit 1
fi
RELEASE_URL="$(python3 - "$RELEASE_JSON" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as release_file:
    release = json.load(release_file)

print(next((asset["browser_download_url"] for asset in release.get("assets", [])
            if asset["name"].endswith("ubuntu2604.tar.gz")), ""))
PY
)"
rm -f "$RELEASE_JSON"
if [[ -z "$RELEASE_URL" ]]; then
  msg_error "Could not find the Ubuntu 26.04 driver archive for Intel NPU driver ${NPU_VERSION}."
  exit 1
fi

download_or_fail "$RELEASE_URL" "${DOWNLOAD_DIR}/npu-driver.tar.gz" "Intel NPU driver archive"
$STD tar -xzf npu-driver.tar.gz
$STD apt-get install -y ./*.deb

LEVEL_ZERO_URL="https://snapshot.ppa.launchpadcontent.net/kobuk-team/intel-graphics/ubuntu/20261110T100000Z/pool/main/l/level-zero-loader/libze1_${LEVEL_ZERO_VERSION}-1~26.04~ppa1_amd64.deb"
download_or_fail "$LEVEL_ZERO_URL" "${DOWNLOAD_DIR}/libze1.deb" "Level Zero package"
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
$STD git clone --depth 1 "$APP_GIT_URL" "$APP_DIR"
$STD python3 -m venv "${APP_DIR}/.venv"
$STD "${APP_DIR}/.venv/bin/pip" install --upgrade pip
# The NPU driver release is verified against this OpenVINO version; newer
# plugins can crash (heap corruption) against an older compiler/driver.
OPENVINO_VERSION="${OPENVINO_VERSION:-2026.4.1}"
$STD "${APP_DIR}/.venv/bin/pip" install "$APP_DIR" "openvino==${OPENVINO_VERSION}"
mkdir -p "$DATA_DIR"
msg_ok "Installed Wyoming Parakeet"

cat >/etc/default/wyoming-parakeet-npu <<EOF
TZ=Etc/UTC
LANGUAGE=en
DEVICE=NPU
MODEL_REPO=OpenVoiceOS/primeline-parakeet-onnx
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
  $STD systemctl start --no-block wyoming-parakeet-npu.service
else
  msg_warn "NPU passthrough is not configured inside this LXC yet; the service will start after Proxmox passes through /dev/accel/accel0 and restarts the container."
fi

rm -rf "$DOWNLOAD_DIR"
motd_ssh
customize
cleanup_lxc

msg_ok "Native Wyoming Parakeet installation complete. Configure settings in /etc/default/wyoming-parakeet-npu."
