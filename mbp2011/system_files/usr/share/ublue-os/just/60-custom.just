# vim: set ft=make :
# Early 2011 MacBook Pro (MacBookPro8,1 / 8,2 / 8,3) Hardware Management Recipes

# Show status of Wi-Fi, dual GPUs, SMC fans, webcam, and SDXC reader
[group('MacBook Pro 2011')]
mbp2011-status:
    #!/usr/bin/env bash
    echo "=== System Model ==="
    cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null || true
    uname -r
    echo ""
    echo "=== Wi-Fi Driver & Devices ==="
    lsmod | grep -E "^(wl|b43|bcma|applesmc|apple_gmux|i915|radeon|uvcvideo|sdhci_pci)\b" || true
    nmcli device status 2>/dev/null || true
    echo ""
    echo "=== GPUs & vgaswitcheroo ==="
    lspci -nn | grep -iE "VGA|3D|Display|Network|SD Host" || true
    if [[ -r /sys/kernel/debug/vgaswitcheroo/switch ]]; then
        sudo cat /sys/kernel/debug/vgaswitcheroo/switch || true
    fi
    echo ""
    echo "=== Fan Speeds (mbpfan / applesmc) ==="
    systemctl is-active mbpfan.service || true
    for f in /sys/devices/platform/applesmc.*/fan*_input; do
        [[ -r "$f" ]] && echo "$(basename "$f"): $(cat "$f") RPM"
    done

# Switch Broadcom BCM4331 Wi-Fi driver between proprietary 'wl' (default) and in-kernel 'b43'
[group('MacBook Pro 2011')]
mbp2011-wifi-driver driver="wl":
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{ driver }}" in
        wl)
            echo "Switching BCM4331 Wi-Fi driver to proprietary 'wl'..."
            sudo rm -f /etc/modprobe.d/60-mbp2011-broadcom-wl.conf /etc/modprobe.d/61-mbp2011-prefer-b43.conf
            sudo modprobe -r b43 b43legacy brcmsmac ssb bcma 2>/dev/null || true
            sudo /usr/libexec/mbp2011-broadcom-load.sh
            echo "Active driver: wl"
            ;;
        b43)
            echo "Switching BCM4331 Wi-Fi driver to in-kernel 'b43' (using pre-extracted firmware)..."
            sudo ln -sf /dev/null /etc/modprobe.d/60-mbp2011-broadcom-wl.conf
            printf 'blacklist wl\n' | sudo tee /etc/modprobe.d/61-mbp2011-prefer-b43.conf >/dev/null
            sudo modprobe -r wl 2>/dev/null || true
            sudo modprobe bcma || true
            sudo modprobe b43 || true
            echo "Active driver: b43 (firmware in /usr/lib/firmware/b43)"
            ;;
        *)
            echo "Usage: ujust mbp2011-wifi-driver [wl|b43]" >&2
            exit 1
            ;;
    esac

# Permanently disable AMD Radeon dGPU and boot on Intel HD 3000 (for MacBookPro8,2 / 8,3)
[group('MacBook Pro 2011')]
mbp2011-gpu-intel-only:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "Configuring MacBookPro8,2/8,3 for Intel HD 3000 only (gmux outb + i915 kargs)..."
    if [[ ! -f /usr/share/mbp2011/grubx64-iorw.efi ]]; then
        echo "ERROR: /usr/share/mbp2011/grubx64-iorw.efi not found." >&2
        exit 1
    fi
    for target in /boot/efi/EFI/fedora/grubx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI; do
        if [[ -f "$target" ]]; then
            [[ -f "${target}.fedora-orig" ]] || sudo cp -a "$target" "${target}.fedora-orig"
            sudo cp -f /usr/share/mbp2011/grubx64-iorw.efi "$target"
        fi
    done
    printf '%s\n' \
        '# Early 2011 MacBook Pro (8,2 / 8,3) Intel HD 3000-only gmux switch' \
        'outb 0x728 1' \
        'outb 0x710 2' \
        'outb 0x740 2' \
        'outb 0x750 0' \
        'set timeout=2' | sudo tee /boot/grub2/custom.cfg >/dev/null
    sudo rpm-ostree kargs \
        --append-if-missing="i915.modeset=1" \
        --append-if-missing="i915.lvds_channel_mode=2" \
        --append-if-missing="i915.lvds_use_ssc=0" \
        --append-if-missing="radeon.modeset=0" \
        --append-if-missing="modprobe.blacklist=radeon"
    echo "Done! Reboot to switch to Intel HD 3000-only mode."

# Restore default dual-GPU (Intel HD 3000 + AMD Radeon) boot configuration
[group('MacBook Pro 2011')]
mbp2011-gpu-dual:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "Restoring default dual-GPU boot configuration..."
    sudo rm -f /boot/grub2/custom.cfg
    for target in /boot/efi/EFI/fedora/grubx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI; do
        if [[ -f "${target}.fedora-orig" ]]; then
            sudo cp -f "${target}.fedora-orig" "$target"
        fi
    done
    sudo rpm-ostree kargs \
        --delete-if-present="i915.modeset=1" \
        --delete-if-present="i915.lvds_channel_mode=2" \
        --delete-if-present="i915.lvds_use_ssc=0" \
        --delete-if-present="radeon.modeset=0" \
        --delete-if-present="modprobe.blacklist=radeon"
    echo "Done! Reboot to restore default dual-GPU mode."

# Toggle SDHCI 1.8V quirk (debug_quirks2=4) if UHS SDXC cards fail to mount on BCM57765
[group('MacBook Pro 2011')]
mbp2011-sdxc-quirk state="on":
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{ state }}" in
        on)
            printf 'options sdhci debug_quirks2=4\n' | sudo tee /etc/modprobe.d/60-mbp2011-sdhci.conf >/dev/null
            sudo modprobe -r sdhci_pci sdhci 2>/dev/null || true
            sudo modprobe sdhci debug_quirks2=4
            sudo modprobe sdhci_pci
            echo "Enabled SDHCI_QUIRK2_NO_1_8_V (debug_quirks2=4) for BCM57765 SDXC reader."
            ;;
        off)
            sudo rm -f /etc/modprobe.d/60-mbp2011-sdhci.conf
            sudo modprobe -r sdhci_pci sdhci 2>/dev/null || true
            sudo modprobe sdhci
            sudo modprobe sdhci_pci
            echo "Removed SDHCI quirk."
            ;;
        *)
            echo "Usage: ujust mbp2011-sdxc-quirk [on|off]" >&2
            exit 1
            ;;
    esac

# Set GTK4 GSK_RENDERER fallback ('gl', 'ngl', or 'auto') for Intel HD 3000 / Radeon HD 6000
[group('MacBook Pro 2011')]
mbp2011-gtk-renderer mode="auto":
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p "$HOME/.config/environment.d"
    case "{{ mode }}" in
        gl|ngl)
            printf 'GSK_RENDERER=%s\n' "{{ mode }}" > "$HOME/.config/environment.d/60-mbp2011-gsk.conf"
            echo "Set GSK_RENDERER={{ mode }} in ~/.config/environment.d/60-mbp2011-gsk.conf (log out and back in)."
            ;;
        auto)
            rm -f "$HOME/.config/environment.d/60-mbp2011-gsk.conf"
            echo "Cleared GSK_RENDERER override (using GTK4 default)."
            ;;
        *)
            echo "Usage: ujust mbp2011-gtk-renderer [auto|gl|ngl]" >&2
            exit 1
            ;;
    esac
