# LCD-show Addon (Pi5 / Bookworm Release)
# MHS35 IPS 
This repository is an addon layer for the LCD-show ecosystem, focused on Pi5 and Bookworm workflows.

Release info:
- Version: `pi5-drm-v1.1.0`
- Date: `2026-03-27`

## What This Repository Contains

Included:
- addon installer and uninstaller
- touch orientation helper (labwc)
- SPI console mapping helper
- basic diagnostics command
- systemd unit template

Not included:
- full upstream driver source trees
- upstream overlays, dtb/dtbo, deb packages, game bundles, or other binary payloads

## Upstream Relationship

This repository is an addon project, not an upstream mirror.
Get upstream drivers from the original sources:
- `https://github.com/goodtft/LCD-show`
- `https://github.com/lcdwiki/LCD-show-retropie`

See [UPSTREAM.md](UPSTREAM.md) for policy details.

## Migrated Workflow (From Legacy README Logic)

1. Prepare system image (for example RetroPie or Raspberry Pi OS)
```bash
https://retropie.org.uk/download/
```

2. Clone upstream driver repository separately
```bash
git clone https://github.com/lcdwiki/LCD-show-retropie.git
cd LCD-show-retropie
```

3. Run upstream driver command for your panel (example)
```bash
sudo ./MHS35IPS-show 90 --backend=drm --no-reboot
```

4. Install this addon repository
```bash
git clone <your-repo-url> LCD-show-addon
cd LCD-show-addon
sudo ./scripts/install-addon.sh --upstream-dir /absolute/path/to/LCD-show-retropie --user pi
```

5. Use addon commands
```bash
lcd-addon-manager drm-check
sudo lcd-addon-manager console-enable
sudo lcd-addon-manager touch-rotate 90
```

## Common Commands

Touch rotation:
```bash
sudo lcd-addon-manager touch-rotate 0
sudo lcd-addon-manager touch-rotate 90
sudo lcd-addon-manager touch-rotate 180
sudo lcd-addon-manager touch-rotate 270
```

Touch flip:
```bash
sudo mhs35-touch-orientation 0 --flip-horizontal
sudo mhs35-touch-orientation 0 --flip-vertical
sudo mhs35-touch-orientation 0 --flip-horizontal --flip-vertical
```

Console mapping:
```bash
sudo lcd-addon-manager console-enable
sudo lcd-addon-manager console-disable
sudo lcd-addon-manager console-map-once
```

Uninstall addon:
```bash
sudo ./scripts/uninstall-addon.sh --remove-service
```

## Install Paths

Default prefix is `/usr/local`:
- executables: `/usr/local/bin`
- metadata: `/usr/local/share/lcd-show-addon`
- optional unit: `/etc/systemd/system/mhs35-console.service`

## Publishing and License Notes

- The `LICENSE` in this repository applies only to files in this repository.
- Upstream projects keep their own licensing and copyright terms.
- If third-party files are later added, keep their license texts and attribution intact.
