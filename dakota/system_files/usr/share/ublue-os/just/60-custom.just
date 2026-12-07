# vim: set ft=make :
# Apple MacBook (2013-2015) hardware helpers for Bluefin Dakota bootc image

# Check status of Broadcom wl, FaceTime HD, and Apple SDXC drivers
[group('Hardware')]
apple-hardware-status:
    #!/usr/bin/env bash
    echo "=== Running Kernel & Loaded Apple/Broadcom Modules ==="
    uname -r
    lsmod | grep -E "^(wl|facetimehd|apple_sdxc)" || echo "None loaded"
    echo ""
    echo "=== Installed Module Vermagic ==="
    for m in wl facetimehd apple_sdxc; do
        printf "%-12s %s\n" "${m}:" "$(modinfo -F vermagic "$m" 2>/dev/null || echo 'missing')"
    done
    echo ""
    echo "=== Apple SDXC Card Reader Logs ==="
    dmesg | grep "apple_sdxc:" | tail -n 10 || true
    echo ""
    echo "=== Network Interfaces ==="
    nmcli device status
    echo ""
    echo "=== USB Devices ==="
    lsusb
