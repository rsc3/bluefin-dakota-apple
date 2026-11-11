# vim: set ft=make :
# Apple MacBook Hardware Enablement recipes for Bluefin Dakota

# Extract and stage FaceTime HD camera firmware into /var/lib/extensions/apple-broadcom
[group('Hardware')]
setup-apple-webcam-firmware:
    #!/usr/bin/env bash
    set -euo pipefail
    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf "$WORK_DIR"' EXIT
    echo "Cloning and extracting Apple FaceTime HD firmware..."
    git clone --depth=1 https://github.com/patjak/facetimehd-firmware.git "$WORK_DIR/facetimehd-firmware"
    make -C "$WORK_DIR/facetimehd-firmware"
    sudo mkdir -p /var/lib/extensions/apple-broadcom/usr/lib/extension-release.d \
                  /var/lib/extensions/apple-broadcom/usr/lib/firmware/facetimehd
    printf "ID=_any\nARCHITECTURE=x86-64\n" | sudo tee /var/lib/extensions/apple-broadcom/usr/lib/extension-release.d/extension-release.apple-broadcom >/dev/null
    sudo cp -f "$WORK_DIR/facetimehd-firmware/firmware.bin" /var/lib/extensions/apple-broadcom/usr/lib/firmware/facetimehd/
    find "$WORK_DIR/facetimehd-firmware" -name "*.dat" -exec sudo cp -f {} /var/lib/extensions/apple-broadcom/usr/lib/firmware/facetimehd/ \;
    sudo systemd-sysext refresh --always-refresh=yes
    sudo modprobe -r facetimehd 2>/dev/null || true
    sudo modprobe videobuf2-dma-sg videobuf2-v4l2 2>/dev/null || true
    sudo modprobe facetimehd || true
    echo "FaceTime HD firmware staged and module loaded."

# Check status of Broadcom wl, FaceTime HD, and Apple SDXC drivers
[group('Hardware')]
apple-hardware-status:
    #!/usr/bin/env bash
    echo "=== Loaded Apple/Broadcom Kernel Modules ==="
    lsmod | grep -E "^(wl|facetimehd|apple_sdxc)" || echo "None loaded"
    echo ""
    echo "=== Apple SDXC Card Reader Logs ==="
    dmesg | grep "apple_sdxc:" | tail -n 10 || true
    echo ""
    echo "=== Network Interfaces ==="
    nmcli device status
    echo ""
    echo "=== USB Devices ==="
    lsusb

# Force rebuild of out-of-tree Apple/Broadcom kernel modules (sysext mode)
[group('Hardware')]
apple-hardware-rebuild:
    #!/usr/bin/env bash
    if [ -x /var/lib/apple-broadcom/rebuild-modules.sh ]; then
        sudo /var/lib/apple-broadcom/rebuild-modules.sh --force
    elif [ -x "$HOME/wl/rebuild-modules.sh" ]; then
        sudo "$HOME/wl/rebuild-modules.sh" --force
    else
        echo "No local sysext rebuild tree found (modules are pre-compiled in image mode)."
    fi
