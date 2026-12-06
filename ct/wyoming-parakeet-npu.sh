#!/usr/bin/env bash

# Use this repository for the companion install script until it is added to
# the upstream Proxmox VE Helper-Scripts catalog.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/dannerph/wyoming-parakeet-on-intel-npu/main}"
export COMMUNITY_SCRIPTS_URL

_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")

# License: MIT | https://github.com/dannerph/wyoming-parakeet-on-intel-npu/blob/main/LICENSE
# Source: https://github.com/dannerph/wyoming-parakeet-on-intel-npu

APP="wyoming-parakeet-npu"
var_tags="${var_tags:-ai;speech-to-text;homeassistant;intel-npu}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-12}"
var_os="${var_os:-ubuntu}"
var_version="${var_version:-26.04}"
# Device passthrough requires a privileged LXC.
var_unprivileged="${var_unprivileged:-0}"
var_language="${var_language:-de}"

header_info "$APP"
variables
color
catch_errors

host_log() {
  local message="$*"
  local logfile="${BUILD_LOG:-/tmp/wyoming-parakeet-npu-proxmox.log}"
  printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$message" >>"$logfile"
  msg_info "${message} (host log: ${logfile})"
}

function select_language() {
  local choice
  choice=$(whiptail --backtitle "Proxmox VE Helper Scripts" \
    --title "DEFAULT LANGUAGE" \
    --radiolist "\nSelect default transcription language (Home Assistant can still override per request):\n" 22 68 12 \
    "de" "German (Deutsch)" ON \
    "en" "English" OFF \
    "es" "Spanish (Español)" OFF \
    "fr" "French (Français)" OFF \
    "it" "Italian (Italiano)" OFF \
    "nl" "Dutch (Nederlands)" OFF \
    "pl" "Polish (Polski)" OFF \
    "pt" "Portuguese (Português)" OFF \
    "ru" "Russian (Русский)" OFF \
    "uk" "Ukrainian (Українська)" OFF \
    "cs" "Czech (Čeština)" OFF \
    "da" "Danish (Dansk)" OFF \
    "sv" "Swedish (Svenska)" OFF \
    "fi" "Finnish (Suomi)" OFF \
    "el" "Greek (Ελληνικά)" OFF \
    "hu" "Hungarian (Magyar)" OFF \
    "ro" "Romanian (Română)" OFF \
    "bg" "Bulgarian (Български)" OFF \
    "hr" "Croatian (Hrvatski)" OFF \
    "sk" "Slovak (Slovenčina)" OFF \
    "sl" "Slovenian (Slovenščina)" OFF \
    "et" "Estonian (Eesti)" OFF \
    "lv" "Latvian (Latviešu)" OFF \
    "lt" "Lithuanian (Lietuvių)" OFF \
    "mt" "Maltese (Malti)" OFF \
    3>&1 1>&2 2>&3) || exit 1

  var_language="$choice"
  echo -e "${DGN}Using default language: ${BGN}${var_language}${CL}"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local app_dir="/opt/wyoming-parakeet-npu"
  if [[ ! -x "${app_dir}/.venv/bin/wyoming-parakeet-npu" ]]; then
    msg_error "No ${APP} installation found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  $STD git -C "$app_dir" pull --ff-only
  $STD "${app_dir}/.venv/bin/pip" install --upgrade "$app_dir"
  $STD systemctl restart wyoming-parakeet-npu.service
  msg_ok "Updated ${APP}"
  exit
}

host_log "Community Scripts setup wizard initialized; entering start()"
start
host_log "start() returned; checking host NPU and continuing install"

if [[ ! -c /dev/accel/accel0 ]]; then
  msg_error "Intel NPU device /dev/accel/accel0 was not found on the Proxmox host. Load the intel_vpu driver before installing."
  exit 1
fi

host_log "Opening default language selection"
select_language
host_log "Language selected: ${var_language}; entering build_container()"
BUILD_LOG="${BUILD_LOG:-/tmp/wyoming-parakeet-npu-proxmox.log}"
printf '[%s] Starting build_container for %s (CTID=%s)\n' \
  "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$APP" "${CTID:-not-assigned}" >>"$BUILD_LOG"
msg_info "Starting Proxmox LXC creation. Host-side logs: ${BUILD_LOG}${combined_log:+ and ${combined_log}}"
build_container
printf '[%s] build_container completed successfully (CTID=%s)\n' \
  "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "${CTID:-unknown}" >>"$BUILD_LOG"

msg_info "Configuring Intel NPU passthrough and language"
render_gid="$(pct exec "$CTID" -- getent group render | cut -d: -f3 || true)"
if [[ ! "$render_gid" =~ ^[0-9]+$ ]]; then
  render_gid=104
fi

pct set "$CTID" --dev0 "/dev/accel/accel0,gid=${render_gid}"
if [[ -c /dev/dri/renderD128 ]]; then
  pct set "$CTID" --dev1 "/dev/dri/renderD128,gid=${render_gid}"
fi
pct exec "$CTID" -- sed -i "s/^LANGUAGE=.*/LANGUAGE=${var_language}/" /etc/default/wyoming-parakeet-npu
pct stop "$CTID"
pct start "$CTID"
pct exec "$CTID" -- systemctl start --no-block wyoming-parakeet-npu.service
msg_ok "Configured NPU passthrough and language (${var_language})"

description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Wyoming TCP endpoint (default language: ${var_language}):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}tcp://${IP}:10300${CL}"
