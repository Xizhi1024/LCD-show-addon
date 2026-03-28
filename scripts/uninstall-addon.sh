#!/usr/bin/env bash

set -euo pipefail

PREFIX="${PREFIX:-/usr/local}"
REMOVE_SERVICE=0

usage() {
  cat <<'EOF'
Usage:
  sudo ./scripts/uninstall-addon.sh [options]

Options:
  --prefix <path>    Install prefix used during install (default: /usr/local)
  --remove-service   Remove and disable mhs35-console.service
  -h, --help         Show this help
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
    --prefix)
      [ $# -ge 2 ] || { echo "Missing value for --prefix"; exit 1; }
      PREFIX="$2"
      shift
      ;;
    --remove-service)
      REMOVE_SERVICE=1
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

BIN_DIR="${PREFIX}/bin"
SHARE_DIR="${PREFIX}/share/lcd-show-addon"
DEFAULT_FILE="/etc/default/lcd-show-addon"
SERVICE_TARGET="/etc/systemd/system/mhs35-console.service"

run_root rm -f "${BIN_DIR}/lcd-addon-manager"
run_root rm -f "${BIN_DIR}/mhs35-touch-orientation"
run_root rm -rf "${SHARE_DIR}"
run_root rm -f "$DEFAULT_FILE"

if [ "$REMOVE_SERVICE" -eq 1 ]; then
  run_root systemctl disable --now mhs35-console.service || true
  run_root rm -f "$SERVICE_TARGET"
  run_root systemctl daemon-reload
fi

echo "Uninstall complete."

