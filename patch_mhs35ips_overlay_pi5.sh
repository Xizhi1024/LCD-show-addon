#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LEGACY_OVERLAY="${SCRIPT_DIR}/usr/mhs35ips-overlay.legacy.dtb"
PATCHED_OVERLAY="${SCRIPT_DIR}/usr/mhs35ips-overlay.dtb"

usage() {
  cat <<'EOF'
Usage:
  ./patch_mhs35ips_overlay_pi5.sh

What it does:
1) Decompiles legacy MHS35IPS overlay (.dtb) to .dts
2) Adds bcm2712 compatibility for Raspberry Pi 5
3) Verifies spi0/gpio references are still present
4) Recompiles patched overlay back to usr/mhs35ips-overlay.dtb
EOF
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ] || [ "${1:-}" = "help" ]; then
  usage
  exit 0
fi

if ! command -v dtc >/dev/null 2>&1; then
  echo "dtc not found. Install device-tree-compiler first."
  exit 1
fi

if [ ! -f "$LEGACY_OVERLAY" ]; then
  if [ -f "$PATCHED_OVERLAY" ]; then
    cp -f "$PATCHED_OVERLAY" "$LEGACY_OVERLAY"
    echo "Created legacy backup: ${LEGACY_OVERLAY}"
  else
    echo "Cannot find overlay source:"
    echo "  ${LEGACY_OVERLAY}"
    echo "  ${PATCHED_OVERLAY}"
    exit 1
  fi
fi

TMP_DTS="$(mktemp)"
trap 'rm -f "$TMP_DTS"' EXIT

dtc -I dtb -O dts -o "$TMP_DTS" "$LEGACY_OVERLAY"

if ! grep -q "spi0" "$TMP_DTS"; then
  echo "Validation failed: spi0 reference missing in decompiled overlay."
  exit 1
fi
if ! grep -q "gpio" "$TMP_DTS"; then
  echo "Validation failed: gpio reference missing in decompiled overlay."
  exit 1
fi

if grep -q "brcm,bcm2712" "$TMP_DTS"; then
  echo "bcm2712 compatibility already present. Recompiling overlay."
else
  sed -i '0,/brcm,bcm2708/s//brcm,bcm2712/' "$TMP_DTS"
fi

dtc -@ -I dts -O dtb -o "$PATCHED_OVERLAY" "$TMP_DTS"
echo "Patched overlay written: ${PATCHED_OVERLAY}"

