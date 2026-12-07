#!/usr/bin/env bash
set -euo pipefail

# Unbind bcma-pci-bridge if bound to an Apple Broadcom STA Wi-Fi device and load wl
has_broadcom_wifi=0
has_facetimehd=0

for dev in /sys/bus/pci/devices/*; do
    [[ -f "${dev}/vendor" && -f "${dev}/device" ]] || continue
    vendor="$(cat "${dev}/vendor")"
    device="$(cat "${dev}/device")"
    if [[ "${vendor}" == "0x14e4" ]]; then
        case "${device}" in
            0x43a0|0x43b1|0x4360|0x4331|0x4353|0x432b|0x4357|0x4727)
                has_broadcom_wifi=1
                slot="$(basename "${dev}")"
                if [[ -e "/sys/bus/pci/drivers/bcma-pci-bridge/${slot}" ]]; then
                    echo "${slot}" > /sys/bus/pci/drivers/bcma-pci-bridge/unbind || true
                fi
                ;;
            0x1570)
                has_facetimehd=1
                ;;
        esac
    fi
done

if [[ "${has_broadcom_wifi}" -eq 1 ]]; then
    modprobe -r b43 b43legacy brcmsmac ssb bcma 2>/dev/null || true
    modprobe wl || true
fi

if [[ "${has_facetimehd}" -eq 1 ]]; then
    modprobe videobuf2-dma-sg videobuf2-v4l2 2>/dev/null || true
    modprobe facetimehd || true
fi

if grep -qi "Apple" /sys/class/dmi/id/sys_vendor 2>/dev/null; then
    modprobe apple_sdxc || true
    udevadm trigger --subsystem-match=usb --subsystem-match=block 2>/dev/null || true
fi
