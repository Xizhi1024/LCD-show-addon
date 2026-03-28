#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

if [ -d /boot/firmware ]; then
  BOOT_DIR="/boot/firmware"
else
  BOOT_DIR="/boot"
fi

CONFIG_FILE="${BOOT_DIR}/config.txt"
if [ -f "${BOOT_DIR}/cmdline.txt" ]; then
  CMDLINE_FILE="${BOOT_DIR}/cmdline.txt"
elif [ -f /boot/cmdline.txt ]; then
  CMDLINE_FILE="/boot/cmdline.txt"
else
  CMDLINE_FILE="${BOOT_DIR}/cmdline.txt"
fi
OVERLAY_DIR="${BOOT_DIR}/overlays"
DRM_CHECK_PATTERN='piscreen|mi0283qt|drm|spi|fb|ads7846|ili9486'

BACKUP_ROOT="${SCRIPT_DIR}/.system_backup/mhs35ips"
LATEST_FILE="${BACKUP_ROOT}/LATEST_BACKUP"
DM_STATE_FILE="${BACKUP_ROOT}/LAST_DISPLAY_MANAGER"
CONSOLE_SERVICE_SOURCE="${SCRIPT_DIR}/etc/mhs35-console.service"
CONSOLE_SERVICE_TARGET="/etc/systemd/system/mhs35-console.service"

DRM_PRIORITY_BEGIN="# MHS_BEGIN_DRM_PRIORITY_V1"
DRM_PRIORITY_END="# MHS_END_DRM_PRIORITY_V1"

INSTALL_REQUESTED_BACKEND=""
INSTALL_EFFECTIVE_BACKEND=""
INSTALL_FALLBACK_REASON=""

WAYVNC_PIN_SERVICE_NAME="wayvnc-pin-hdmi.service"
WAYVNC_PIN_SERVICE_TARGET="/etc/systemd/system/${WAYVNC_PIN_SERVICE_NAME}"
VNC_TARGET_OUTPUT="${MHS35IPS_VNC_OUTPUT:-HDMI-A-1}"
VNC_TARGET_VIDEO_MODE="${MHS35IPS_VNC_MODE:-1920x1080M@60D}"
VNC_CONTROL_SOCKET="${MHS35IPS_VNC_SOCKET:-/tmp/wayvnc/wayvncctl.sock}"

TOUCH_ORIENT_SCRIPT_SOURCE="${SCRIPT_DIR}/mhs35-touch-orientation.sh"
TOUCH_ORIENT_SCRIPT_TARGET="/usr/local/bin/mhs35-touch-orientation"

run_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    sudo "$@"
  fi
}

is_interactive() {
  [ -t 0 ] && [ -t 1 ]
}

require_approval() {
  local auto_yes="$1"
  shift
  local title="$1"
  shift

  if [ "$auto_yes" -eq 1 ]; then
    return 0
  fi

  if ! is_interactive; then
    echo "High-risk operation requires approval, but no interactive terminal was detected."
    echo "Re-run with --yes to pre-approve this operation."
    exit 2
  fi

  echo "$title"
  while [ "$#" -gt 0 ]; do
    echo "  - $1"
    shift
  done
  read -r -p "Continue? [y/N] " confirm
  case "$confirm" in
    y|Y|yes|YES)
      return 0
      ;;
    *)
      echo "Aborted."
      exit 0
      ;;
  esac
}

parse_yes_only() {
  local arg
  CMD_AUTO_YES=0
  REMAINING_ARGS=()
  for arg in "$@"; do
    case "$arg" in
      --yes)
        CMD_AUTO_YES=1
        ;;
      *)
        REMAINING_ARGS+=("$arg")
        ;;
    esac
  done
}

count_fixed_line() {
  local line="$1"
  local file="$2"
  grep -F -x -c "$line" "$file" || true
}

count_fixed_line_in_text() {
  local line="$1"
  local text="$2"
  printf '%s\n' "$text" | grep -F -x -c "$line" || true
}

print_diff_or_preview() {
  local old_file="$1"
  local new_file="$2"

  if command -v diff >/dev/null 2>&1; then
    diff -u "$old_file" "$new_file" || true
  else
    echo "diff command not found. Previewing tail of new file:"
    tail -n 40 "$new_file"
  fi
}

display_manager_exists() {
  local unit="$1"
  run_root systemctl list-unit-files "$unit" --no-legend 2>/dev/null | awk '{print $1}' | grep -qx "$unit"
}

detect_display_manager() {
  local unit
  local candidates=(
    "display-manager.service"
    "lightdm.service"
    "gdm3.service"
    "sddm.service"
    "lxdm.service"
    "xdm.service"
  )

  for unit in "${candidates[@]}"; do
    if display_manager_exists "$unit"; then
      printf '%s\n' "$unit"
      return 0
    fi
  done

  return 1
}

print_emergency_recovery() {
  cat <<'EOF'
Emergency offline recovery (if SSH is unreachable after reboot):
1) Power off Pi and mount the boot partition on another computer.
2) Edit config.txt (Bookworm path is /boot/firmware/config.txt from Linux).
3) Remove or comment display managed blocks:
   # MHS_BEGIN_INSTALL_V1 ... # MHS_END_INSTALL_V1
   # MHS_BEGIN_DRM_PRIORITY_V1 ... # MHS_END_DRM_PRIORITY_V1
4) For HDMI output, keep/restore:
   dtoverlay=vc4-kms-v3d
   max_framebuffers=2
5) Save, reinsert SD card, and boot again.
EOF
}

find_spi_fb_index() {
  local fb idx name size
  SPI_FB_FOUND=0

  # Most reliable path for fbtft/fbdev on this panel.
  for fb in /sys/bus/spi/devices/spi0.0/graphics/fb*; do
    [ -e "$fb" ] || continue
    idx="${fb##*fb}"
    SPI_FB_FOUND=1
    printf '%s\n' "$idx"
    return 0
  done

  for fb in /sys/class/graphics/fb*; do
    [ -d "$fb" ] || continue
    idx="${fb##*fb}"
    name="$(tr -d '\0' < "$fb/name" 2>/dev/null || true)"
    if echo "$name" | grep -Eiq 'ili9486|fbtft|piscreen|mi0283qt'; then
      SPI_FB_FOUND=1
      printf '%s\n' "$idx"
      return 0
    fi
  done

  for fb in /sys/class/graphics/fb*; do
    [ -d "$fb" ] || continue
    idx="${fb##*fb}"
    size="$(run_root cat "$fb/virtual_size" 2>/dev/null || true)"
    case "$size" in
      480,320|320,480)
        SPI_FB_FOUND=1
        printf '%s\n' "$idx"
        return 0
        ;;
    esac
  done

  printf '0\n'
  return 0
}

map_tty1_to_spi_fb() {
  local fb_idx
  local fb_detected=0

  SPI_FB_FOUND=0
  fb_idx="$(find_spi_fb_index)"
  fb_idx="${fb_idx:-0}"
  if [ "${SPI_FB_FOUND:-0}" -eq 1 ]; then
    fb_detected=1
  fi

  run_root systemctl enable getty@tty1
  run_root systemctl start getty@tty1 || true
  run_root con2fbmap 1 "$fb_idx" || true
  run_root chvt 1 || true

  if [ "$fb_detected" -eq 1 ]; then
    echo "  - tty1 mapped to fb${fb_idx} (auto-detected SPI framebuffer)"
  else
    echo "  - SPI framebuffer not detected, tty1 mapped to fb0 fallback"
  fi
}

enable_console_mode() {
  parse_yes_only "$@"
  if [ "${#REMAINING_ARGS[@]}" -gt 0 ]; then
    echo "Unknown option(s) for console-enable: ${REMAINING_ARGS[*]}"
    exit 1
  fi

  local dm_unit

  if [ ! -f "$CONSOLE_SERVICE_SOURCE" ]; then
    echo "Missing service template: ${CONSOLE_SERVICE_SOURCE}"
    exit 1
  fi

  dm_unit="$(detect_display_manager || true)"
  require_approval "$CMD_AUTO_YES" "Console mode will make system service changes:" \
    "Install ${CONSOLE_SERVICE_TARGET}" \
    "Disable current display manager: ${dm_unit:-none detected}" \
    "Enable mhs35-console.service and map tty1 to SPI framebuffer"

  run_root install -m 0644 "$CONSOLE_SERVICE_SOURCE" "$CONSOLE_SERVICE_TARGET"
  run_root systemctl daemon-reload

  if [ -n "$dm_unit" ]; then
    mkdir -p "$BACKUP_ROOT"
    printf '%s\n' "$dm_unit" > "$DM_STATE_FILE"
    run_root systemctl disable --now "$dm_unit" || true
  fi

  run_root systemctl enable mhs35-console.service
  run_root systemctl start mhs35-console.service || true
  map_tty1_to_spi_fb

  echo "Console mode enabled."
  if [ -n "$dm_unit" ]; then
    echo "  - ${dm_unit} disabled"
  else
    echo "  - no display manager service detected"
  fi
  echo "  - getty@tty1 enabled"
  echo "  - mhs35-console.service enabled"
  echo "Reboot recommended to verify persistent behavior."
}

disable_console_mode() {
  local dm_unit=""

  run_root systemctl disable --now mhs35-console.service || true
  run_root rm -f "$CONSOLE_SERVICE_TARGET"
  run_root systemctl daemon-reload

  if [ -f "$DM_STATE_FILE" ]; then
    dm_unit="$(tr -d '[:space:]' < "$DM_STATE_FILE")"
    if [ -n "$dm_unit" ] && ! display_manager_exists "$dm_unit"; then
      dm_unit=""
    fi
  fi

  if [ -z "$dm_unit" ]; then
    dm_unit="$(detect_display_manager || true)"
  fi

  echo "Console mode service removed."
  if [ -n "$dm_unit" ]; then
    run_root systemctl enable --now "$dm_unit" || true
    echo "${dm_unit} was re-enabled. Reboot to apply cleanly."
  else
    echo "No display manager service found."
    echo "Install desktop packages first, then enable a display manager (for example lightdm)."
  fi
}

wayvnc_service_exists() {
  run_root systemctl cat wayvnc.service >/dev/null 2>&1
}

detect_wayvnc_service_user() {
  local service_user
  service_user="$(run_root systemctl show -p User --value wayvnc.service 2>/dev/null | tr -d '[:space:]' || true)"
  if [ -z "$service_user" ]; then
    service_user="vnc"
  fi
  printf '%s\n' "$service_user"
}

detect_wayvnc_service_group() {
  local fallback_user="$1"
  local service_group
  service_group="$(run_root systemctl show -p Group --value wayvnc.service 2>/dev/null | tr -d '[:space:]' || true)"
  if [ -z "$service_group" ]; then
    service_group="$fallback_user"
  fi
  printf '%s\n' "$service_group"
}

detect_wayvnc_socket_path() {
  local socket_path
  socket_path="$(run_root systemctl cat wayvnc.service 2>/dev/null | sed -n -E 's/.*--socket[=[:space:]]([^[:space:]]+).*/\1/p' | tail -n 1)"
  if [ -z "$socket_path" ]; then
    socket_path="$VNC_CONTROL_SOCKET"
  fi
  printf '%s\n' "$socket_path"
}

ensure_virtual_hdmi_cmdline() {
  local video_arg line tmp_file
  video_arg="video=${VNC_TARGET_OUTPUT}:${VNC_TARGET_VIDEO_MODE}"

  if ! run_root test -f "$CMDLINE_FILE"; then
    echo "Warning: ${CMDLINE_FILE} was not found. Virtual HDMI token was not applied."
    return 0
  fi

  tmp_file="$(mktemp)"
  run_root cp -f "$CMDLINE_FILE" "$tmp_file"
  run_root chown "$(id -u):$(id -g)" "$tmp_file" || true

  line="$(tr '\n' ' ' < "$tmp_file" | sed -E "s@(^| )video=${VNC_TARGET_OUTPUT}:[^ ]+@@g" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"
  if [ -n "$line" ]; then
    printf '%s %s\n' "$line" "$video_arg" > "$tmp_file"
  else
    printf '%s\n' "$video_arg" > "$tmp_file"
  fi

  run_root install -m 0644 "$tmp_file" "$CMDLINE_FILE"
  rm -f "$tmp_file"
  echo "Ensured virtual HDMI token in ${CMDLINE_FILE}: ${video_arg}"
}

install_wayvnc_pin_service() {
  local socket_path="$1"
  local service_user="$2"
  local service_group="$3"
  local wayvncctl_bin tmp_service

  wayvncctl_bin="$(command -v wayvncctl 2>/dev/null || true)"
  if [ -z "$wayvncctl_bin" ]; then
    echo "wayvncctl command not found. Skipping ${WAYVNC_PIN_SERVICE_NAME} setup."
    return 0
  fi

  tmp_service="$(mktemp)"
  cat > "$tmp_service" <<EOF
[Unit]
Description=Pin wayvnc capture output to ${VNC_TARGET_OUTPUT}
After=wayvnc.service graphical.target
Wants=wayvnc.service

[Service]
Type=oneshot
User=${service_user}
Group=${service_group}
ExecStart=/bin/sh -c 'for i in \$(seq 1 30); do ${wayvncctl_bin} -S ${socket_path} output-set ${VNC_TARGET_OUTPUT} && exit 0; sleep 1; done; exit 0'
RemainAfterExit=yes

[Install]
WantedBy=graphical.target
EOF

  run_root install -m 0644 "$tmp_service" "$WAYVNC_PIN_SERVICE_TARGET"
  rm -f "$tmp_service"

  run_root systemctl daemon-reload
  run_root systemctl enable "$WAYVNC_PIN_SERVICE_NAME"
  if run_root systemctl is-active --quiet wayvnc.service; then
    run_root systemctl restart "$WAYVNC_PIN_SERVICE_NAME" || true
  else
    echo "wayvnc.service is not active now. ${WAYVNC_PIN_SERVICE_NAME} will run at next graphical boot."
  fi
  echo "Configured ${WAYVNC_PIN_SERVICE_NAME} (output=${VNC_TARGET_OUTPUT}, socket=${socket_path})."
}

configure_post_install_vnc_hdmi() {
  local effective_backend socket_path service_user service_group

  read_install_metadata
  effective_backend="${INSTALL_EFFECTIVE_BACKEND:-unknown}"
  if [ "$effective_backend" != "drm" ]; then
    echo "Skipping VNC HDMI pin setup because effective backend is ${effective_backend}."
    return 0
  fi

  ensure_virtual_hdmi_cmdline

  if ! wayvnc_service_exists; then
    echo "wayvnc.service not detected. Skipping ${WAYVNC_PIN_SERVICE_NAME} setup."
    return 0
  fi

  socket_path="$(detect_wayvnc_socket_path)"
  service_user="$(detect_wayvnc_service_user)"
  service_group="$(detect_wayvnc_service_group "$service_user")"
  install_wayvnc_pin_service "$socket_path" "$service_user" "$service_group"
}

deploy_touch_orientation_helper() {
  if [ ! -f "$TOUCH_ORIENT_SCRIPT_SOURCE" ]; then
    echo "Touch orientation helper source not found: ${TOUCH_ORIENT_SCRIPT_SOURCE}"
    return 0
  fi

  if run_root install -m 0755 "$TOUCH_ORIENT_SCRIPT_SOURCE" "$TOUCH_ORIENT_SCRIPT_TARGET"; then
    echo "Installed touch orientation helper: ${TOUCH_ORIENT_SCRIPT_TARGET}"
  else
    echo "Warning: failed to install touch orientation helper to ${TOUCH_ORIENT_SCRIPT_TARGET}"
  fi
}

ensure_paths() {
  if [ ! -f "$CONFIG_FILE" ]; then
    echo "Cannot find ${CONFIG_FILE}"
    exit 1
  fi
  mkdir -p "$BACKUP_ROOT"
}

validate_rotate() {
  local rotate="$1"
  case "$rotate" in
    0|90|180|270)
      return 0
      ;;
    *)
      echo "Invalid rotate value: ${rotate}. Use one of: 0 90 180 270"
      return 1
      ;;
  esac
}

latest_backup_dir() {
  if [ -f "$LATEST_FILE" ]; then
    local latest
    latest="$(cat "$LATEST_FILE")"
    if [ -n "$latest" ] && [ -d "$latest" ]; then
      printf '%s\n' "$latest"
      return 0
    fi
  fi

  local newest
  newest="$(find "$BACKUP_ROOT" -maxdepth 1 -mindepth 1 -type d -name 'backup-*' | sort | tail -n 1)"
  if [ -n "${newest:-}" ] && [ -d "$newest" ]; then
    printf '%s\n' "$newest"
    return 0
  fi

  return 1
}

do_backup() {
  ensure_paths

  local timestamp backup_dir wayvnc_pin_enabled=0
  timestamp="$(date +%Y%m%d-%H%M%S)"
  backup_dir="${BACKUP_ROOT}/backup-${timestamp}"
  mkdir -p "$backup_dir"

  run_root cp -f "$CONFIG_FILE" "${backup_dir}/config.txt"
  if run_root test -f "$CMDLINE_FILE"; then
    run_root cp -f "$CMDLINE_FILE" "${backup_dir}/cmdline.txt"
  fi

  for overlay in mhs35ips mhs35; do
    if run_root test -f "${OVERLAY_DIR}/${overlay}.dtbo"; then
      run_root cp -f "${OVERLAY_DIR}/${overlay}.dtbo" "${backup_dir}/${overlay}.dtbo"
    fi
    if run_root test -f "${OVERLAY_DIR}/${overlay}-overlay.dtb"; then
      run_root cp -f "${OVERLAY_DIR}/${overlay}-overlay.dtb" "${backup_dir}/${overlay}-overlay.dtb"
    fi
  done
  if run_root test -f "${OVERLAY_DIR}/piscreen.dtbo"; then
    run_root cp -f "${OVERLAY_DIR}/piscreen.dtbo" "${backup_dir}/piscreen.dtbo"
  fi
  if [ -f "${SCRIPT_DIR}/.have_installed" ]; then
    cp -f "${SCRIPT_DIR}/.have_installed" "${backup_dir}/.have_installed"
  fi
  if run_root test -f "$WAYVNC_PIN_SERVICE_TARGET"; then
    run_root cp -f "$WAYVNC_PIN_SERVICE_TARGET" "${backup_dir}/${WAYVNC_PIN_SERVICE_NAME}"
  fi
  if run_root systemctl is-enabled "$WAYVNC_PIN_SERVICE_NAME" >/dev/null 2>&1; then
    wayvnc_pin_enabled=1
  fi

  {
    echo "created_at=${timestamp}"
    echo "boot_dir=${BOOT_DIR}"
    echo "config_file=${CONFIG_FILE}"
    echo "cmdline_file=${CMDLINE_FILE}"
    echo "wayvnc_pin_service=${WAYVNC_PIN_SERVICE_TARGET}"
    echo "wayvnc_pin_enabled=${wayvnc_pin_enabled}"
  } > "${backup_dir}/backup.meta"

  printf '%s\n' "$backup_dir" > "$LATEST_FILE"
  echo "Backup completed: ${backup_dir}"
}

do_restore() {
  ensure_paths

  local backup_dir wayvnc_pin_enabled
  if ! backup_dir="$(latest_backup_dir)"; then
    echo "No backup found under ${BACKUP_ROOT}"
    exit 1
  fi

  if [ ! -f "${backup_dir}/config.txt" ]; then
    echo "Backup is incomplete: missing ${backup_dir}/config.txt"
    exit 1
  fi

  run_root cp -f "${backup_dir}/config.txt" "$CONFIG_FILE"
  if [ -f "${backup_dir}/cmdline.txt" ]; then
    run_root cp -f "${backup_dir}/cmdline.txt" "$CMDLINE_FILE"
  else
    echo "Backup missing cmdline.txt, keeping current ${CMDLINE_FILE}."
  fi

  for overlay in mhs35ips mhs35; do
    if [ -f "${backup_dir}/${overlay}.dtbo" ]; then
      run_root cp -f "${backup_dir}/${overlay}.dtbo" "${OVERLAY_DIR}/${overlay}.dtbo"
    else
      run_root rm -f "${OVERLAY_DIR}/${overlay}.dtbo"
    fi

    if [ -f "${backup_dir}/${overlay}-overlay.dtb" ]; then
      run_root cp -f "${backup_dir}/${overlay}-overlay.dtb" "${OVERLAY_DIR}/${overlay}-overlay.dtb"
    else
      run_root rm -f "${OVERLAY_DIR}/${overlay}-overlay.dtb"
    fi
  done
  if [ -f "${backup_dir}/piscreen.dtbo" ]; then
    run_root cp -f "${backup_dir}/piscreen.dtbo" "${OVERLAY_DIR}/piscreen.dtbo"
  fi

  if [ -f "${backup_dir}/.have_installed" ]; then
    cp -f "${backup_dir}/.have_installed" "${SCRIPT_DIR}/.have_installed"
  else
    rm -f "${SCRIPT_DIR}/.have_installed"
  fi

  if [ -f "${backup_dir}/${WAYVNC_PIN_SERVICE_NAME}" ]; then
    run_root install -m 0644 "${backup_dir}/${WAYVNC_PIN_SERVICE_NAME}" "$WAYVNC_PIN_SERVICE_TARGET"
    run_root systemctl daemon-reload
    wayvnc_pin_enabled="$(sed -n 's/^wayvnc_pin_enabled=\(.*\)$/\1/p' "${backup_dir}/backup.meta" 2>/dev/null | tail -n 1)"
    if [ "$wayvnc_pin_enabled" = "1" ]; then
      run_root systemctl enable --now "$WAYVNC_PIN_SERVICE_NAME" || true
    else
      run_root systemctl disable --now "$WAYVNC_PIN_SERVICE_NAME" || true
    fi
  else
    if run_root test -f "$WAYVNC_PIN_SERVICE_TARGET"; then
      run_root systemctl disable --now "$WAYVNC_PIN_SERVICE_NAME" || true
      run_root rm -f "$WAYVNC_PIN_SERVICE_TARGET"
      run_root systemctl daemon-reload
    fi
  fi

  run_root sync
  run_root sync

  echo "Restore completed from: ${backup_dir}"
  echo "Reboot now to apply restored display settings."
  echo
  print_emergency_recovery
}

read_install_metadata() {
  INSTALL_REQUESTED_BACKEND=""
  INSTALL_EFFECTIVE_BACKEND=""
  INSTALL_FALLBACK_REASON=""

  if [ ! -f "${SCRIPT_DIR}/.have_installed" ]; then
    return 0
  fi

  INSTALL_REQUESTED_BACKEND="$(sed -n 's/.*requested_backend=\([^:]*\).*/\1/p' "${SCRIPT_DIR}/.have_installed" | tail -n 1)"
  INSTALL_EFFECTIVE_BACKEND="$(sed -n 's/.*effective_backend=\([^:]*\).*/\1/p' "${SCRIPT_DIR}/.have_installed" | tail -n 1)"
  INSTALL_FALLBACK_REASON="$(sed -n 's/.*fallback_reason=\([^:]*\).*/\1/p' "${SCRIPT_DIR}/.have_installed" | tail -n 1)"

  # Backward compatibility with older record format.
  if [ -z "$INSTALL_EFFECTIVE_BACKEND" ]; then
    INSTALL_EFFECTIVE_BACKEND="$(sed -n 's/.*backend=\([^:]*\).*/\1/p' "${SCRIPT_DIR}/.have_installed" | tail -n 1)"
  fi
}

detect_config_overlay_line() {
  run_root awk '
    /^[[:space:]]*dtoverlay=piscreen([,:].*)?$/ {line=$0}
    /^[[:space:]]*dtoverlay=(mhs35ips|mhs35)([,:].*)?$/ {line=$0}
    END {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      print line
    }
  ' "$CONFIG_FILE"
}

detect_backend_label() {
  local overlay_line="$1"
  read_install_metadata

  if [ -n "$INSTALL_EFFECTIVE_BACKEND" ]; then
    echo "${INSTALL_EFFECTIVE_BACKEND} (recorded)"
    return 0
  fi

  if echo "$overlay_line" | grep -Eq '^dtoverlay=piscreen,drm'; then
    echo "drm (configured)"
    return 0
  fi
  if echo "$overlay_line" | grep -Eq '^dtoverlay=(mhs35ips|mhs35)'; then
    echo "fbdev (configured)"
    return 0
  fi

  echo "auto (unknown)"
}

print_drm_devices() {
  local cards card card_base card_label of_name compatible connector status connectors any_connected

  cards="$(run_root sh -c 'ls -1 /dev/dri/card* 2>/dev/null' || true)"
  if [ -z "$cards" ]; then
    echo "No DRM card devices found."
    return 0
  fi

  while IFS= read -r card; do
    [ -n "$card" ] || continue
    card_base="$(basename "$card")"
    of_name="$(tr -d '\0' < "/sys/class/drm/${card_base}/device/of_node/name" 2>/dev/null || true)"
    compatible="$(tr -d '\0' < "/sys/class/drm/${card_base}/device/of_node/compatible" 2>/dev/null || true)"

    card_label="drm-device"
    if echo "${compatible} ${of_name}" | grep -Eiq 'mi0283qt|piscreen'; then
      card_label="mi0283qt"
    elif echo "${compatible} ${of_name}" | grep -Eiq 'hdmi|vc4'; then
      card_label="vc4-hdmi"
    fi

    connectors=""
    any_connected=0
    for connector in /sys/class/drm/${card_base}-*; do
      [ -e "${connector}/status" ] || continue
      status="$(run_root cat "${connector}/status" 2>/dev/null || echo unknown)"
      if [ "$status" = "connected" ]; then
        any_connected=1
      fi
      if [ -n "$connectors" ]; then
        connectors="${connectors}, "
      fi
      connectors="${connectors}$(basename "$connector")=${status}"
    done

    if [ "$any_connected" -eq 1 ]; then
      status="connected"
    else
      status="disconnected"
    fi

    if [ -n "$connectors" ]; then
      echo "${card}: ${card_label} [${status}] (${connectors})"
    else
      echo "${card}: ${card_label} [${status}]"
    fi
  done <<< "$cards"
}

remove_drm_priority_block() {
  local in_file="$1"
  local out_file="$2"

  awk -v begin="$DRM_PRIORITY_BEGIN" -v end="$DRM_PRIORITY_END" '
    function trim(s) {
      gsub(/^[ \t]+|[ \t]+$/, "", s)
      return s
    }
    BEGIN { skip=0 }
    {
      t=trim($0)
      if (skip == 1) {
        if (t == end) {
          skip=0
        }
        next
      }
      if (t == begin) {
        skip=1
        next
      }
      print $0
    }
  ' "$in_file" > "$out_file"
}

extract_drm_priority_block() {
  local file="$1"
  awk -v begin="$DRM_PRIORITY_BEGIN" -v end="$DRM_PRIORITY_END" '
    function trim(s) {
      gsub(/^[ \t]+|[ \t]+$/, "", s)
      return s
    }
    BEGIN { inside=0 }
    {
      t=trim($0)
      if (t == begin) { inside=1; next }
      if (inside && t == end) { inside=0; exit }
      if (inside) { print $0 }
    }
  ' "$file"
}

append_drm_priority_block() {
  local file="$1"
  local mode="$2"
  local last_section=""

  last_section="$(grep -E '^[[:space:]]*\[[^]]+\][[:space:]]*$' "$file" | tail -n 1 | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]' || true)"
  if [ "${last_section:-}" != "[all]" ]; then
    printf '\n[all]\n' >> "$file"
  fi

  {
    printf '\n'
    printf '%s\n' "$DRM_PRIORITY_BEGIN"
    printf '# mode=%s\n' "$mode"
    printf 'hdmi_force_hotplug=1\n'
    printf 'hdmi_drive=2\n'
    if [ "$mode" = "1920x1080@60" ]; then
      printf 'hdmi_group=2\n'
      printf 'hdmi_mode=82\n'
    fi
    printf '%s\n' "$DRM_PRIORITY_END"
  } >> "$file"
}

validate_drm_priority_mode() {
  local mode="$1"
  case "$mode" in
    preferred|1920x1080@60)
      return 0
      ;;
    *)
      echo "Invalid mode: ${mode}. Use preferred or 1920x1080@60."
      return 1
      ;;
  esac
}

validate_drm_priority_enabled() {
  local file="$1"
  local mode="$2"
  local begin_count end_count block directives
  local line_count

  begin_count="$(count_fixed_line "$DRM_PRIORITY_BEGIN" "$file")"
  end_count="$(count_fixed_line "$DRM_PRIORITY_END" "$file")"
  if [ "$begin_count" -ne 1 ] || [ "$end_count" -ne 1 ]; then
    echo "Validation failed: DRM priority block marker count mismatch."
    return 1
  fi

  block="$(extract_drm_priority_block "$file")"
  directives="$(printf '%s\n' "$block" | sed -E '/^[[:space:]]*#/d; /^[[:space:]]*$/d')"

  line_count="$(count_fixed_line_in_text "hdmi_force_hotplug=1" "$directives")"
  [ "$line_count" -eq 1 ] || { echo "Validation failed: missing hdmi_force_hotplug=1"; return 1; }
  line_count="$(count_fixed_line_in_text "hdmi_drive=2" "$directives")"
  [ "$line_count" -eq 1 ] || { echo "Validation failed: missing hdmi_drive=2"; return 1; }

  if [ "$mode" = "1920x1080@60" ]; then
    line_count="$(count_fixed_line_in_text "hdmi_group=2" "$directives")"
    [ "$line_count" -eq 1 ] || { echo "Validation failed: missing hdmi_group=2"; return 1; }
    line_count="$(count_fixed_line_in_text "hdmi_mode=82" "$directives")"
    [ "$line_count" -eq 1 ] || { echo "Validation failed: missing hdmi_mode=82"; return 1; }
  fi

  return 0
}

validate_drm_priority_disabled() {
  local file="$1"
  local begin_count end_count

  begin_count="$(count_fixed_line "$DRM_PRIORITY_BEGIN" "$file")"
  end_count="$(count_fixed_line "$DRM_PRIORITY_END" "$file")"

  if [ "$begin_count" -ne 0 ] || [ "$end_count" -ne 0 ]; then
    echo "Validation failed: DRM priority block still present."
    return 1
  fi
  return 0
}

apply_config_with_rollback() {
  local new_file="$1"
  local validation_kind="$2"
  local mode="${3:-}"
  local timestamp backup_file post_file

  timestamp="$(date +%Y%m%d-%H%M%S)"
  backup_file="${BACKUP_ROOT}/config.txt.priority.${timestamp}.bak"
  post_file="$(mktemp)"

  run_root cp -f "$CONFIG_FILE" "$backup_file"
  run_root install -m 0644 "$new_file" "$CONFIG_FILE"

  run_root cp -f "$CONFIG_FILE" "$post_file"
  run_root chown "$(id -u):$(id -g)" "$post_file"

  if [ "$validation_kind" = "enable" ]; then
    if ! validate_drm_priority_enabled "$post_file" "$mode"; then
      echo "Rolling back DRM priority config update..."
      run_root cp -f "$backup_file" "$CONFIG_FILE" || true
      run_root sync || true
      run_root sync || true
      rm -f "$post_file"
      echo "Manual recovery command: sudo ./MHS35IPS-manager.sh restore"
      exit 2
    fi
  else
    if ! validate_drm_priority_disabled "$post_file"; then
      echo "Rolling back DRM priority config update..."
      run_root cp -f "$backup_file" "$CONFIG_FILE" || true
      run_root sync || true
      run_root sync || true
      rm -f "$post_file"
      echo "Manual recovery command: sudo ./MHS35IPS-manager.sh restore"
      exit 2
    fi
  fi

  run_root sync
  run_root sync
  rm -f "$post_file"
}

drm_priority_status_brief() {
  local begin_count mode
  begin_count="$(count_fixed_line "$DRM_PRIORITY_BEGIN" "$CONFIG_FILE")"
  if [ "$begin_count" -eq 0 ]; then
    echo "disabled"
    return 0
  fi

  mode="$(extract_drm_priority_block "$CONFIG_FILE" | sed -n 's/^[[:space:]]*# mode=\(.*\)$/\1/p' | head -n 1)"
  if [ -z "$mode" ]; then
    mode="unknown"
  fi
  echo "enabled (mode=${mode})"
}

do_drm_hdmi_priority_status() {
  ensure_paths
  local status block

  status="$(drm_priority_status_brief)"
  echo "DRM HDMI priority: ${status}"
  if echo "$status" | grep -q '^enabled'; then
    echo "--- Managed DRM priority block ---"
    block="$(extract_drm_priority_block "$CONFIG_FILE")"
    if [ -n "$block" ]; then
      echo "$block"
    else
      echo "(empty block)"
    fi
  fi
}

do_drm_hdmi_priority_enable() {
  local mode="preferred"
  local auto_yes=0
  local arg
  local tmp_config new_config

  for arg in "$@"; do
    case "$arg" in
      --mode=*)
        mode="${arg#*=}"
        ;;
      --yes)
        auto_yes=1
        ;;
      *)
        echo "Unknown option for drm-hdmi-priority-enable: ${arg}"
        exit 1
        ;;
    esac
  done

  validate_drm_priority_mode "$mode"
  ensure_paths

  tmp_config="$(mktemp)"
  new_config="$(mktemp)"

  run_root cp -f "$CONFIG_FILE" "$tmp_config"
  run_root chown "$(id -u):$(id -g)" "$tmp_config"

  remove_drm_priority_block "$tmp_config" "$new_config"
  append_drm_priority_block "$new_config" "$mode"

  echo "Config diff preview (${CONFIG_FILE}):"
  print_diff_or_preview "$tmp_config" "$new_config"
  echo

  require_approval "$auto_yes" "DRM HDMI priority enable will update boot config:" \
    "Write managed block ${DRM_PRIORITY_BEGIN}...${DRM_PRIORITY_END}" \
    "Set mode=${mode}"

  apply_config_with_rollback "$new_config" "enable" "$mode"
  rm -f "$tmp_config" "$new_config"
  echo "DRM HDMI priority enabled (mode=${mode})."
}

do_drm_hdmi_priority_disable() {
  local auto_yes=0
  local arg
  local tmp_config new_config begin_count

  for arg in "$@"; do
    case "$arg" in
      --yes)
        auto_yes=1
        ;;
      *)
        echo "Unknown option for drm-hdmi-priority-disable: ${arg}"
        exit 1
        ;;
    esac
  done

  ensure_paths
  begin_count="$(count_fixed_line "$DRM_PRIORITY_BEGIN" "$CONFIG_FILE")"
  if [ "$begin_count" -eq 0 ]; then
    echo "DRM HDMI priority is already disabled."
    return 0
  fi

  tmp_config="$(mktemp)"
  new_config="$(mktemp)"

  run_root cp -f "$CONFIG_FILE" "$tmp_config"
  run_root chown "$(id -u):$(id -g)" "$tmp_config"

  remove_drm_priority_block "$tmp_config" "$new_config"

  echo "Config diff preview (${CONFIG_FILE}):"
  print_diff_or_preview "$tmp_config" "$new_config"
  echo

  require_approval "$auto_yes" "DRM HDMI priority disable will update boot config:" \
    "Remove managed block ${DRM_PRIORITY_BEGIN}...${DRM_PRIORITY_END}"

  apply_config_with_rollback "$new_config" "disable"
  rm -f "$tmp_config" "$new_config"
  echo "DRM HDMI priority disabled."
}

do_drm_check() {
  local overlay_line
  local backend_label
  local kernel_lines
  local requested_backend effective_backend fallback_reason priority_status

  ensure_paths
  read_install_metadata

  overlay_line="$(detect_config_overlay_line)"
  backend_label="$(detect_backend_label "$overlay_line")"
  requested_backend="${INSTALL_REQUESTED_BACKEND:-unknown}"
  effective_backend="${INSTALL_EFFECTIVE_BACKEND:-unknown}"
  fallback_reason="${INSTALL_FALLBACK_REASON:-none}"
  if [ "$effective_backend" = "unknown" ]; then
    effective_backend="$(printf '%s\n' "$backend_label" | awk '{print $1}')"
  fi
  priority_status="$(drm_priority_status_brief)"

  echo "=== MHS35IPS DRM Status ==="
  echo "Backend: ${backend_label}"
  echo "Requested backend: ${requested_backend}"
  echo "Effective backend: ${effective_backend}"
  echo "Fallback reason: ${fallback_reason}"
  if [ -n "$overlay_line" ]; then
    echo "Config overlay: ${overlay_line}"
  else
    echo "Config overlay: (not found)"
  fi
  echo "DRM HDMI priority: ${priority_status}"
  echo

  echo "--- DRM Devices ---"
  print_drm_devices
  echo

  echo "--- Kernel Messages (last 20) ---"
  kernel_lines="$(run_root dmesg | grep -E "$DRM_CHECK_PATTERN" | tail -20 || true)"
  if [ -n "$kernel_lines" ]; then
    echo "$kernel_lines"
  else
    echo "No matching kernel messages."
  fi
  echo

  echo "--- Recommendations ---"
  if echo "$backend_label" | grep -q '^drm'; then
    echo "- Wayland should run on a DRM card if piscreen is initialized."
    echo "- If SPI stays blank, lower SPI speed (for example 24000000) and retest."
    if [ "$priority_status" = "disabled" ]; then
      echo "- To prioritize HDMI/VNC resolution, run: sudo ./MHS35IPS-manager.sh drm-hdmi-priority-enable"
    fi
  else
    echo "- Current stack is not DRM-first; use: sudo ./MHS35IPS-manager.sh install 90 --backend=drm --no-reboot"
    echo "- For pure console on SPI, keep fbdev and run: sudo ./MHS35IPS-manager.sh console-enable"
  fi
  echo "- Console: keep fbdev emulation enabled or map tty1 with console-enable."
}

do_install() {
  local rotate="$1"
  shift
  local dry_run=0
  local has_yes=0
  local arg
  validate_rotate "$rotate"

  if [ ! -f "${SCRIPT_DIR}/MHS35IPS-show" ]; then
    echo "Cannot find ${SCRIPT_DIR}/MHS35IPS-show"
    exit 1
  fi

  for arg in "$@"; do
    if [ "$arg" = "--dry-run" ]; then
      dry_run=1
    fi
    if [ "$arg" = "--yes" ]; then
      has_yes=1
    fi
  done

  local show_args=("$@")
  if [ "$dry_run" -eq 0 ]; then
    require_approval "$has_yes" "Install will modify boot display configuration:" \
      "Run one-click backup to ${BACKUP_ROOT}" \
      "Invoke MHS35IPS-show to update ${CONFIG_FILE} and overlays" \
      "Deploy touch orientation helper to ${TOUCH_ORIENT_SCRIPT_TARGET}" \
      "If DRM backend is effective, persist VNC->HDMI pin service (${WAYVNC_PIN_SERVICE_NAME})" \
      "If DRM backend is effective, update ${CMDLINE_FILE} with virtual HDMI token"
    if [ "$has_yes" -eq 0 ]; then
      show_args+=(--yes)
    fi
    do_backup
  else
    echo "Dry-run requested: manager backup step is skipped."
  fi

  echo "Running installer: MHS35IPS-show rotate=${rotate}"
  bash "${SCRIPT_DIR}/MHS35IPS-show" "$rotate" "${show_args[@]}"
  if [ "$dry_run" -eq 1 ]; then
    echo "Dry-run note: install would also deploy ${TOUCH_ORIENT_SCRIPT_TARGET}"
    echo "Dry-run note: if DRM backend becomes effective, install would also update ${CMDLINE_FILE}"
    echo "Dry-run note: if DRM backend becomes effective, install would also configure ${WAYVNC_PIN_SERVICE_NAME}"
    echo "Dry-run completed. No persistent changes were made."
  else
    deploy_touch_orientation_helper
    configure_post_install_vnc_hdmi
    echo "Install command completed."
    echo "Reboot manually to apply new display settings (unless --reboot was used)."
  fi
}

do_touch_rotate() {
  local rotate="$1"
  shift || true
  validate_rotate "$rotate"

  if [ ! -x "$TOUCH_ORIENT_SCRIPT_TARGET" ]; then
    deploy_touch_orientation_helper
  fi

  if [ -x "$TOUCH_ORIENT_SCRIPT_TARGET" ]; then
    run_root "$TOUCH_ORIENT_SCRIPT_TARGET" "$rotate" "$@"
    return 0
  fi

  if [ -f "$TOUCH_ORIENT_SCRIPT_SOURCE" ]; then
    run_root bash "$TOUCH_ORIENT_SCRIPT_SOURCE" "$rotate" "$@"
    return 0
  fi

  echo "Touch orientation helper is unavailable."
  exit 1
}

show_menu() {
  echo "========================================"
  echo " MHS35IPS Manager"
  echo "========================================"
  echo "1) One-click Backup"
  echo "2) One-click Restore (latest backup)"
  echo "3) One-click Install MHS35IPS-show (backend auto)"
  echo "4) Print Emergency Offline Recovery Guide"
  echo "5) Enable Console Mode (tty on SPI screen)"
  echo "6) Disable Console Mode service"
  echo "7) DRM Diagnostic Check"
  echo "8) Enable DRM HDMI Priority"
  echo "9) Disable DRM HDMI Priority"
  echo "10) DRM HDMI Priority Status"
  echo "11) Touch Rotate (labwc, ADS7846)"
  echo "0) Exit"
  echo
  read -r -p "Select option: " choice

  case "$choice" in
    1)
      do_backup
      ;;
    2)
      do_restore
      ;;
    3)
      read -r -p "Rotate (0/90/180/270, default 90): " rotate
      rotate="${rotate:-90}"
      do_install "$rotate" --no-reboot
      ;;
    4)
      print_emergency_recovery
      ;;
    5)
      enable_console_mode
      ;;
    6)
      disable_console_mode
      ;;
    7)
      do_drm_check
      ;;
    8)
      do_drm_hdmi_priority_enable
      ;;
    9)
      do_drm_hdmi_priority_disable
      ;;
    10)
      do_drm_hdmi_priority_status
      ;;
    11)
      read -r -p "Rotate (0/90/180/270, default 0): " rotate
      rotate="${rotate:-0}"
      do_touch_rotate "$rotate"
      ;;
    0)
      echo "Exit."
      ;;
    *)
      echo "Invalid option."
      exit 1
      ;;
  esac
}

usage() {
  cat <<'EOF'
Usage:
  sudo ./MHS35IPS-manager.sh
  sudo ./MHS35IPS-manager.sh backup
  sudo ./MHS35IPS-manager.sh restore
  sudo ./MHS35IPS-manager.sh install [0|90|180|270] [--dry-run] [--reboot|--no-reboot] [--panel=mhs35|mhs35ips] [--backend=auto|drm|fbdev] [--keep-hdmi] [--use-legacy-overlay] [--speed=32000000] [--yes] [--rebuild-overlay]
  sudo ./MHS35IPS-manager.sh emergency
  sudo ./MHS35IPS-manager.sh console-enable [--yes]
  sudo ./MHS35IPS-manager.sh console-disable
  sudo ./MHS35IPS-manager.sh drm-check
  sudo ./MHS35IPS-manager.sh drm-hdmi-priority-enable [--mode=preferred|1920x1080@60] [--yes]
  sudo ./MHS35IPS-manager.sh drm-hdmi-priority-disable [--yes]
  sudo ./MHS35IPS-manager.sh drm-hdmi-priority-status
  sudo ./MHS35IPS-manager.sh touch-rotate [0|90|180|270] [--output=SPI-1] [--device=ADS7846 Touchscreen] [--user=pi] [--flip-horizontal] [--flip-vertical] [--no-flip] [--no-apply-now]
EOF
}

main() {
  if [ $# -eq 0 ]; then
    show_menu
    exit 0
  fi

  case "$1" in
    backup)
      do_backup
      ;;
    restore)
      do_restore
      ;;
    install)
      shift
      rotate="90"
      extra_args=()

      if [ $# -gt 0 ] && [[ "$1" =~ ^(0|90|180|270)$ ]]; then
        rotate="$1"
        shift
      fi
      if [ $# -gt 0 ]; then
        extra_args=("$@")
      fi
      if [ ${#extra_args[@]} -eq 0 ]; then
        extra_args=(--no-reboot)
      fi
      do_install "$rotate" "${extra_args[@]}"
      ;;
    emergency)
      print_emergency_recovery
      ;;
    console-enable)
      shift
      enable_console_mode "$@"
      ;;
    console-disable)
      disable_console_mode
      ;;
    drm-check)
      do_drm_check
      ;;
    drm-hdmi-priority-enable)
      shift
      do_drm_hdmi_priority_enable "$@"
      ;;
    drm-hdmi-priority-disable)
      shift
      do_drm_hdmi_priority_disable "$@"
      ;;
    drm-hdmi-priority-status)
      do_drm_hdmi_priority_status
      ;;
    touch-rotate)
      shift
      rotate="0"
      if [ $# -gt 0 ] && [[ "$1" =~ ^(0|90|180|270)$ ]]; then
        rotate="$1"
        shift
      fi
      do_touch_rotate "$rotate" "$@"
      ;;
    -h|--help|help)
      usage
      ;;
    *)
      usage
      exit 1
      ;;
  esac
}

main "$@"
