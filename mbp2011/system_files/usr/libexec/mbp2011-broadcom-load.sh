#!/usr/bin/env bash
set -euo pipefail

# Respect user choice if they switched to the in-kernel b43 driver via ujust
if grep -qsE '^[[:space:]]*blacklist[[:space:]]+wl\b' /etc/modprobe.d/*.conf 2>/dev/null; then
    modprobe b43 2>/dev/null || true
    exit 0
fi

# Check if a Broadcom STA-supported Wi-Fi PCI card is present (e.g. 14e4:4331 on 2011 MBP)
has_broadcom_wifi=0
for dev in /sys/bus/pci/devices/*; do
    [[ -f "${dev}/vendor" && -f "${dev}/device" ]] || continue
    vendor="$(cat "${dev}/vendor")"
    device="$(cat "${dev}/device")"
    if [[ "${vendor}" == "0x14e4" ]]; then
        case "${device}" in
            0x4331|0x43a0|0x43b1|0x4360|0x4353|0x432b|0x4357|0x4727)
                has_broadcom_wifi=1
                slot="$(basename "${dev}")"
                if [[ -e "/sys/bus/pci/drivers/bcma-pci-bridge/${slot}" ]]; then
                    echo "${slot}" > /sys/bus/pci/drivers/bcma-pci-bridge/unbind || true
                fi
                ;;
        esac
    fi
done

if [[ "${has_broadcom_wifi}" -eq 1 ]]; then
    modprobe -r b43 b43legacy brcmsmac ssb bcma 2>/dev/null || true
    modprobe wl || true
fi
