#!/usr/bin/env bash
# Standalone systemd-sysext + Auto-Update Installer for Stock Bluefin Dakota
# Installs into /var/lib/apple-broadcom and /var/lib/extensions/apple-broadcom
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Please run with sudo: sudo ./install-sysext.sh" >&2
    exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="/var/lib/apple-broadcom"
EXT_DIR="/var/lib/extensions/apple-broadcom"

echo "[1/5] Preparing persistent build state in ${STATE_DIR}..."
mkdir -p "${STATE_DIR}/bin" "${STATE_DIR}/patches" "${STATE_DIR}/apple-sdxc"
cp -f "${REPO_DIR}/bin/bc" "${STATE_DIR}/bin/bc"
cp -f "${REPO_DIR}/bin/pahole" "${STATE_DIR}/bin/pahole"
chmod +x "${STATE_DIR}/bin/bc" "${STATE_DIR}/bin/pahole"
cp -f "${REPO_DIR}/patches/44-broadcom-wl-fix-linux-6.18-7.2.patch" "${STATE_DIR}/patches/"
cp -f "${REPO_DIR}/src/apple-sdxc/"* "${STATE_DIR}/apple-sdxc/"
cp -f "${REPO_DIR}/scripts/rebuild-modules.sh" "${STATE_DIR}/rebuild-modules.sh"
chmod +x "${STATE_DIR}/rebuild-modules.sh"

# Download sources on first install if not already cached
if [[ ! -d "${STATE_DIR}/facetimehd-firmware" ]]; then
    echo "  Fetching facetimehd-firmware..."
    git clone --depth=1 https://github.com/patjak/facetimehd-firmware.git "${STATE_DIR}/facetimehd-firmware"
    make -C "${STATE_DIR}/facetimehd-firmware"
fi

if [[ ! -d "${STATE_DIR}/facetimehd" ]]; then
    echo "  Fetching facetimehd driver source..."
    git clone --depth=1 https://github.com/patjak/facetimehd.git "${STATE_DIR}/facetimehd"
fi

if [[ ! -d "${STATE_DIR}/broadcom-sta-6.30.223.271" ]]; then
    echo "  Fetching and patching broadcom-sta-6.30.223.271..."
    cd "${STATE_DIR}"
    curl -fsSLO https://launchpad.net/ubuntu/+archive/primary/+sourcefiles/broadcom-sta/6.30.223.271-23ubuntu1.2/broadcom-sta_6.30.223.271.orig.tar.xz
    curl -fsSLO https://launchpad.net/ubuntu/+archive/primary/+sourcefiles/broadcom-sta/6.30.223.271-23ubuntu1.2/broadcom-sta_6.30.223.271-23ubuntu1.2.debian.tar.xz
    tar -xJf broadcom-sta_6.30.223.271.orig.tar.xz
    tar -xJf broadcom-sta_6.30.223.271-23ubuntu1.2.debian.tar.xz
    cd "${STATE_DIR}/broadcom-sta-6.30.223.271"
    while IFS= read -r p; do
        [[ -z "$p" || "$p" == \#* ]] && continue
        patch -p1 < "../debian/patches/$p"
    done < ../debian/patches/series
    patch -p1 -d amd64 < "${STATE_DIR}/patches/44-broadcom-wl-fix-linux-6.18-7.2.patch"
    cp -f amd64/lib/wlc_hybrid.o_shipped amd64/lib/wlc_hybrid.o_amd64
fi

echo "[2/5] Building and staging modules for current and staged kernels..."
WL_DIR="${STATE_DIR}" "${STATE_DIR}/rebuild-modules.sh"

echo "[3/5] Installing /etc/modprobe.d, udev rules, and kargs overrides..."
mkdir -p /etc/modprobe.d /etc/udev/rules.d /etc/bootc/kargs.d /etc/systemd/system /etc/systemd/system/uupd.service.d
install -m 0644 "${REPO_DIR}/custom/modprobe.d/broadcom-wl-blacklist.conf" /etc/modprobe.d/broadcom-wl-blacklist.conf
install -m 0644 "${REPO_DIR}/custom/udev/90-apple-sdxc.rules" /etc/udev/rules.d/90-apple-sdxc.rules
udevadm control --reload-rules 2>/dev/null || true

cat << 'EOF' > /etc/bootc/kargs.d/20-lockdown.toml
kargs = []
EOF

echo "[4/5] Installing automatic rebuild & boot load systemd units..."
cat << EOF > /etc/systemd/system/apple-broadcom-load.service
[Unit]
Description=Rebuild (if needed) and load Broadcom wl, FaceTimeHD, and Apple SDXC modules after systemd-sysext
After=systemd-sysext.service local-fs.target
Wants=systemd-sysext.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=600
Environment=WL_DIR=${STATE_DIR}
ExecStartPre=${STATE_DIR}/rebuild-modules.sh
ExecStart=/bin/sh -c 'modprobe -r b43 b43legacy brcmsmac ssb bcma 2>/dev/null || true; [ -e /sys/bus/pci/drivers/bcma-pci-bridge/0000:03:00.0 ] && echo 0000:03:00.0 > /sys/bus/pci/drivers/bcma-pci-bridge/unbind || true; modprobe wl || true; modprobe videobuf2-dma-sg videobuf2-v4l2 2>/dev/null || true; modprobe facetimehd || true; modprobe apple_sdxc || true'

[Install]
WantedBy=multi-user.target
EOF

cat << EOF > /etc/systemd/system/apple-broadcom-stage-update.service
[Unit]
Description=Pre-build Broadcom wl, FaceTimeHD, and Apple SDXC modules for staged composefs/ostree kernel updates
After=local-fs.target network-online.target

[Service]
Type=oneshot
TimeoutStartSec=900
Environment=WL_DIR=${STATE_DIR}
ExecStart=${STATE_DIR}/rebuild-modules.sh
EOF

cat << 'EOF' > /etc/systemd/system/apple-broadcom-stage-update.path
[Unit]
Description=Watch bootc composefs/ostree deployments and BLS entries for kernel updates

[Path]
PathChanged=/run/composefs
PathChanged=/run/composefs/staged-deployment
PathChanged=/sysroot/composefs/images
PathChanged=/sysroot/state/deploy
PathChanged=/sysroot/ostree/deploy
PathChanged=/boot/loader/entries.staged
PathChanged=/boot/loader/entries
Unit=apple-broadcom-stage-update.service

[Install]
WantedBy=multi-user.target
EOF

cat << EOF > /etc/systemd/system/uupd.service.d/apple-broadcom.conf
[Service]
Environment=WL_DIR=${STATE_DIR}
ExecStopPost=-${STATE_DIR}/rebuild-modules.sh
EOF

systemctl daemon-reload
systemctl enable apple-broadcom-load.service
systemctl enable --now apple-broadcom-stage-update.path

echo "[5/5] Activating modules..."
systemctl start apple-broadcom-load.service || true
echo "Done! All modules staged in ${EXT_DIR} with automatic kernel-update rebuild enabled."
