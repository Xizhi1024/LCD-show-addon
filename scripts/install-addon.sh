#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

PREFIX="${PREFIX:-/usr/local}"
UPSTREAM_DIR=""
TARGET_USER=""
SKIP_SYSTEMD=0

usage() {
  cat <<'EOF'
Usage:
  sudo ./scripts/install-addon.sh --upstream-dir <path> [options]

Options:
  --upstream-dir <path>   Absolute path to a separately cloned upstream repo
  --user <name>           Default desktop user for touch helper metadata
  --prefix <path>         Install prefix (default: /usr/local)
  --skip-systemd          Do not install systemd service template
  -h, --help              Show this help
EOF
}

run_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    sudo "$@"
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --upstream-dir)
      [ $# -ge 2 ] || { echo "Missing value for --upstream-dir"; exit 1; }
      UPSTREAM_DIR="$2"
      shift
      ;;
    --user)
      [ $# -ge 2 ] || { echo "Missing value for --user"; exit 1; }
      TARGET_USER="$2"
      shift
      ;;
    --prefix)
      [ $# -ge 2 ] || { echo "Missing value for --prefix"; exit 1; }
      PREFIX="$2"
      shift
      ;;
    --skip-systemd)
      SKIP_SYSTEMD=1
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

if [ -z "$UPSTREAM_DIR" ]; then
  echo "--upstream-dir is required."
  usage
  exit 1
fi

if [ "${UPSTREAM_DIR#/}" = "$UPSTREAM_DIR" ]; then
  echo "--upstream-dir should be an absolute path."
  exit 1
fi

if [ ! -d "$UPSTREAM_DIR" ]; then
  echo "Upstream directory not found: $UPSTREAM_DIR"
  exit 1
fi

if [ ! -f "${UPSTREAM_DIR}/README.md" ]; then
  echo "Warning: ${UPSTREAM_DIR}/README.md not found."
  echo "Continuing, but verify this points to a valid upstream checkout."
fi

BIN_DIR="${PREFIX}/bin"
SHARE_DIR="${PREFIX}/share/lcd-show-addon"
DEFAULT_FILE="/etc/default/lcd-show-addon"
SERVICE_TARGET="/etc/systemd/system/mhs35-console.service"

run_root install -d -m 0755 "$BIN_DIR"
run_root install -d -m 0755 "$SHARE_DIR"

run_root install -m 0755 "${REPO_DIR}/addon/bin/lcd-addon-manager" "${BIN_DIR}/lcd-addon-manager"
run_root install -m 0755 "${REPO_DIR}/addon/bin/mhs35-touch-orientation" "${BIN_DIR}/mhs35-touch-orientation"

tmp_meta="$(mktemp)"
{
  echo "upstream_dir=${UPSTREAM_DIR}"
  if [ -n "$TARGET_USER" ]; then
    echo "default_user=${TARGET_USER}"
  fi
  echo "installed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$tmp_meta"
run_root install -m 0644 "$tmp_meta" "${SHARE_DIR}/addon.env"
rm -f "$tmp_meta"

if [ -n "$TARGET_USER" ]; then
  tmp_default="$(mktemp)"
  {
    echo "LCD_ADDON_USER=${TARGET_USER}"
  } > "$tmp_default"
  run_root install -m 0644 "$tmp_default" "$DEFAULT_FILE"
  rm -f "$tmp_default"
fi

if [ "$SKIP_SYSTEMD" -eq 0 ]; then
  run_root install -m 0644 "${REPO_DIR}/systemd/mhs35-console.service" "$SERVICE_TARGET"
  run_root systemctl daemon-reload
fi

echo "Install complete."
echo "  - executables: ${BIN_DIR}"
echo "  - metadata: ${SHARE_DIR}/addon.env"
if [ "$SKIP_SYSTEMD" -eq 0 ]; then
  echo "  - systemd unit installed: ${SERVICE_TARGET}"
  echo "You can enable console mapping service with:"
  echo "  sudo systemctl enable --now mhs35-console.service"
fi

