#!/bin/bash

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
MARK_BEGIN="<!-- MHS35_TOUCH_BEGIN -->"
MARK_END="<!-- MHS35_TOUCH_END -->"

ROTATE=""
DEVICE_NAME="${MHS35_TOUCH_DEVICE:-ADS7846 Touchscreen}"
OUTPUT_NAME="${MHS35_TOUCH_OUTPUT:-SPI-1}"
TARGET_USER="${MHS35_TOUCH_USER:-}"
APPLY_NOW=1
FLIP_HORIZONTAL=0
FLIP_VERTICAL=0

usage() {
  cat <<'EOF'
Usage:
  sudo mhs35-touch-orientation <0|90|180|270> [options]

Options:
  --device=<name>       Touch device name (default: ADS7846 Touchscreen)
  --output=<name>       Output name for touch mapping (default: SPI-1)
  --user=<username>     Target desktop user whose ~/.config/labwc/rc.xml is updated
  --flip-horizontal     Flip touch left/right after rotation mapping
  --flip-vertical       Flip touch up/down after rotation mapping
  --no-flip             Clear touch flip flags
  --no-apply-now        Do not run wlr-randr immediately
  --apply-now           Run wlr-randr immediately (default)
  -h, --help            Show this help

Examples:
  sudo mhs35-touch-orientation 0
  sudo mhs35-touch-orientation 90 --output=SPI-1
  sudo mhs35-touch-orientation 270 --user=pi --no-apply-now
  sudo mhs35-touch-orientation 0 --flip-vertical
  sudo mhs35-touch-orientation 90 --flip-horizontal --flip-vertical
EOF
}

run_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    sudo "$@"
  fi
}

rotate_to_matrix_and_transform() {
  case "$1" in
    0)
      CAL_MATRIX="1 0 0 0 1 0"
      OUTPUT_TRANSFORM="normal"
      ;;
    90)
      CAL_MATRIX="0 1 0 -1 0 1"
      OUTPUT_TRANSFORM="90"
      ;;
    180)
      CAL_MATRIX="-1 0 1 0 -1 1"
      OUTPUT_TRANSFORM="180"
      ;;
    270)
      CAL_MATRIX="0 -1 1 1 0 0"
      OUTPUT_TRANSFORM="270"
      ;;
    *)
      echo "Invalid rotate value: $1"
      usage
      exit 1
      ;;
  esac
}

compose_matrix() {
  local qa="$1"
  local qb="$2"
  local qc="$3"
  local qd="$4"
  local qe="$5"
  local qf="$6"
  local pa pb pc pd pe pf
  local na nb nc nd ne nf

  read -r pa pb pc pd pe pf <<< "$CAL_MATRIX"
  na=$((qa * pa + qb * pd))
  nb=$((qa * pb + qb * pe))
  nc=$((qa * pc + qb * pf + qc))
  nd=$((qd * pa + qe * pd))
  ne=$((qd * pb + qe * pe))
  nf=$((qd * pc + qe * pf + qf))
  CAL_MATRIX="${na} ${nb} ${nc} ${nd} ${ne} ${nf}"
}

apply_touch_flips() {
  # Flips are applied in output space after rotation.
  if [ "$FLIP_HORIZONTAL" -eq 1 ]; then
    compose_matrix -1 0 1 0 1 0
  fi
  if [ "$FLIP_VERTICAL" -eq 1 ]; then
    compose_matrix 1 0 0 0 -1 1
  fi
}

resolve_target_user() {
  local current_user
  current_user="$(id -un)"

  if [ -n "$TARGET_USER" ]; then
    return 0
  fi

  if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    TARGET_USER="$SUDO_USER"
  else
    TARGET_USER="$current_user"
  fi
}

resolve_target_home() {
  TARGET_HOME="$(getent passwd "$TARGET_USER" | awk -F: '{print $6}')"
  if [ -z "${TARGET_HOME:-}" ]; then
    echo "Cannot resolve home directory for user: ${TARGET_USER}"
    exit 1
  fi
}

ensure_labwc_config_base() {
  local config_dir
  config_dir="${TARGET_HOME}/.config/labwc"

  run_root mkdir -p "$config_dir"
  if [ ! -f "$RC_FILE" ]; then
    local tmp_new
    tmp_new="$(mktemp)"
    cat > "$tmp_new" <<'EOF'
<?xml version="1.0"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
</openbox_config>
EOF
    run_root install -m 0644 "$tmp_new" "$RC_FILE"
    rm -f "$tmp_new"
  fi
}

update_labwc_touch_block() {
  local tmp_clean tmp_final block_file
  tmp_clean="$(mktemp)"
  tmp_final="$(mktemp)"
  block_file="$(mktemp)"

  awk -v begin="$MARK_BEGIN" -v end="$MARK_END" '
    BEGIN { skip=0 }
    {
      if (index($0, begin) > 0) {
        skip=1
        next
      }
      if (skip == 1) {
        if (index($0, end) > 0) {
          skip=0
        }
        next
      }
      print $0
    }
  ' "$RC_FILE" > "$tmp_clean"

  cat > "$block_file" <<EOF
  ${MARK_BEGIN}
  <touch deviceName="${DEVICE_NAME}" mapToOutput="${OUTPUT_NAME}" mouseEmulation="yes"/>

  <libinput>
    <device device="${DEVICE_NAME}">
      <calibrationMatrix>${CAL_MATRIX}</calibrationMatrix>
    </device>
  </libinput>
  ${MARK_END}
EOF

  if grep -q '</openbox_config>' "$tmp_clean"; then
    awk -v block_file="$block_file" '
      BEGIN {
        inserted=0
        while ((getline line < block_file) > 0) {
          block = block line "\n"
        }
        close(block_file)
      }
      {
        if (!inserted && $0 ~ /<\/openbox_config>/) {
          printf "%s", block
          inserted=1
        }
        print $0
      }
      END {
        if (!inserted) {
          printf "%s", block
        }
      }
    ' "$tmp_clean" > "$tmp_final"
  else
    cat > "$tmp_final" <<EOF
<?xml version="1.0"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
$(cat "$block_file")
</openbox_config>
EOF
  fi

  run_root install -m 0644 "$tmp_final" "$RC_FILE"
  run_root chown "${TARGET_USER}:${TARGET_USER}" "$RC_FILE" || true
  rm -f "$tmp_clean" "$tmp_final" "$block_file"
}

apply_output_transform_now() {
  if [ "$APPLY_NOW" -ne 1 ]; then
    return 0
  fi

  if ! command -v wlr-randr >/dev/null 2>&1; then
    echo "wlr-randr not found; skipped immediate output transform."
    return 0
  fi

  if [ -z "${WAYLAND_DISPLAY:-}" ]; then
    echo "WAYLAND_DISPLAY is not set; skipped immediate output transform."
    return 0
  fi

  if wlr-randr --output "$OUTPUT_NAME" --transform "$OUTPUT_TRANSFORM"; then
    echo "Applied immediate output transform: ${OUTPUT_NAME} -> ${OUTPUT_TRANSFORM}"
  else
    echo "Warning: immediate transform failed. Persistent touch mapping is still written."
  fi
}

if [ $# -eq 0 ]; then
  usage
  exit 1
fi

while [ $# -gt 0 ]; do
  case "$1" in
    0|90|180|270)
      if [ -n "$ROTATE" ]; then
        echo "Rotate value was provided more than once."
        exit 1
      fi
      ROTATE="$1"
      ;;
    --device=*)
      DEVICE_NAME="${1#*=}"
      ;;
    --output=*)
      OUTPUT_NAME="${1#*=}"
      ;;
    --user=*)
      TARGET_USER="${1#*=}"
      ;;
    --flip-horizontal|--flip-h|--flip-x)
      FLIP_HORIZONTAL=1
      ;;
    --flip-vertical|--flip-v|--flip-y)
      FLIP_VERTICAL=1
      ;;
    --no-flip)
      FLIP_HORIZONTAL=0
      FLIP_VERTICAL=0
      ;;
    --no-apply-now)
      APPLY_NOW=0
      ;;
    --apply-now)
      APPLY_NOW=1
      ;;
    -h|--help|help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1"
      usage
      exit 1
      ;;
  esac
  shift
done

if [ -z "$ROTATE" ]; then
  echo "Rotate value is required: 0, 90, 180, or 270."
  usage
  exit 1
fi

resolve_target_user
if [ "$(id -u)" -ne 0 ] && [ "$TARGET_USER" != "$(id -un)" ]; then
  echo "Target user '${TARGET_USER}' requires root privileges."
  exit 1
fi

resolve_target_home
RC_FILE="${TARGET_HOME}/.config/labwc/rc.xml"

rotate_to_matrix_and_transform "$ROTATE"
apply_touch_flips
ensure_labwc_config_base
update_labwc_touch_block
apply_output_transform_now

echo "Touch orientation updated:"
echo "  - user: ${TARGET_USER}"
echo "  - file: ${RC_FILE}"
echo "  - device: ${DEVICE_NAME}"
echo "  - output: ${OUTPUT_NAME}"
echo "  - rotate: ${ROTATE}"
echo "  - flip_horizontal: ${FLIP_HORIZONTAL}"
echo "  - flip_vertical: ${FLIP_VERTICAL}"
echo "  - matrix: ${CAL_MATRIX}"
echo "If touch behavior does not refresh immediately, restart desktop: sudo systemctl restart lightdm"
