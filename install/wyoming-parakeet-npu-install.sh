#!/usr/bin/env bash

# Copyright (c) 2026 cibernox
# License: MIT | https://github.com/dannerph/wyoming-parakeet-on-intel-npu/blob/main/LICENSE
# Source: https://github.com/dannerph/wyoming-parakeet-on-intel-npu

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors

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
RELEASE_URL="$(curl -fsSL "$RELEASE_API_URL" |
  python3 -c 'import json,sys; d=json.load(sys.stdin); print(next((a["browser_download_url"] for a in d.get("assets",[]) if a["name"].endswith("ubuntu2604.tar.gz")), ""))')"
if [[ -z "$RELEASE_URL" ]]; then
  msg_error "Could not find the Ubuntu 26.04 driver archive for Intel NPU driver ${NPU_VERSION}."
  exit 1
fi

$STD curl -fL "$RELEASE_URL" -o npu-driver.tar.gz
$STD tar -xzf npu-driver.tar.gz
$STD apt-get install -y ./*.deb

LEVEL_ZERO_URL="https://snapshot.ppa.launchpadcontent.net/kobuk-team/intel-graphics/ubuntu/20261110T100000Z/pool/main/l/level-zero-loader/libze1_${LEVEL_ZERO_VERSION}-1~26.04~ppa1_amd64.deb"
$STD curl -fL "$LEVEL_ZERO_URL" -o libze1.deb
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
  $STD systemctl start --no-block wyoming-parakeet-npu.service
else
  msg_warn "NPU passthrough is not configured inside this LXC yet; the service will start after Proxmox passes through /dev/accel/accel0 and restarts the container."
fi

rm -rf "$DOWNLOAD_DIR"
motd_ssh
customize
cleanup_lxc

msg_ok "Native Wyoming Parakeet installation complete. Configure settings in /etc/default/wyoming-parakeet-npu."
