#!/usr/bin/env bash
set -eoux pipefail

IMAGE_INFO="$(cat /usr/share/ublue-os/image-info.json)"
IMAGE_TAG="$(jq -c -r '."image-tag"' <<<"$IMAGE_INFO")"
IMAGE_REF="$(jq -c -r '."image-ref"' <<<"$IMAGE_INFO")"
IMAGE_REF="${IMAGE_REF##*://}"
IMAGE_REF="${IMAGE_REF#ostree-unverified-registry:}"
IMAGE_REF="${IMAGE_REF#ostree-image-signed:}"

# 1. Configure GNOME Live Environment
tee /usr/share/glib-2.0/schemas/zz2-org.gnome.shell.gschema.override <<'EOF'
[org.gnome.shell]
welcome-dialog-last-shown-version='4294967295'
favorite-apps = ['anaconda.desktop', 'org.mozilla.firefox.desktop', 'org.gnome.Nautilus.desktop', 'org.gnome.Ptyxis.desktop']
EOF

# Disable suspend/sleep during live environment and installation
tee /usr/share/glib-2.0/schemas/zz3-bluefin-installer-power.gschema.override <<'EOF'
[org.gnome.settings-daemon.plugins.power]
sleep-inactive-ac-type='nothing'
sleep-inactive-battery-type='nothing'
sleep-inactive-ac-timeout=0
sleep-inactive-battery-timeout=0

[org.gnome.desktop.session]
idle-delay=uint32 0
EOF

rm -f /etc/xdg/autostart/org.gnome.Software.desktop
mkdir -p /usr/share/gnome-shell/search-providers
tee /usr/share/gnome-shell/search-providers/org.gnome.Software-search-provider.ini <<'EOF'
DefaultDisabled=true
EOF

glib-compile-schemas /usr/share/glib-2.0/schemas

for svc in \
    rpm-ostree-countme.service \
    tailscaled.service \
    bootloader-update.service \
    brew-upgrade.timer \
    brew-update.timer \
    brew-setup.service \
    rpm-ostreed-automatic.timer \
    uupd.timer \
    ublue-system-setup.service \
    flatpak-preinstall.service; do
    systemctl disable "$svc" 2>/dev/null || true
done
systemctl --global disable podman-auto-update.timer ublue-user-setup.service 2>/dev/null || true

# 2. Install Anaconda Live installer & browser
dnf install -y \
    libblockdev-btrfs \
    libblockdev-lvm \
    libblockdev-dm \
    anaconda-live \
    firefox

# 3. Bluefin Anaconda Profile
mkdir -p /etc/anaconda/profile.d /usr/share/anaconda/post-scripts
tee /etc/anaconda/profile.d/bluefin.conf <<'EOF'
# Anaconda configuration file for Bluefin (Early 2011 MacBook Pro Edition)

[Profile]
profile_id = bluefin

[Profile Detection]
os_id = bluefin

[Network]
default_on_boot = FIRST_WIRED_WITH_LINK

[Bootloader]
efi_dir = fedora
menu_auto_hide = False

[Storage]
default_scheme = BTRFS
btrfs_compression = zstd:1
default_partitioning =
    /     (min 1 GiB, max 70 GiB)
    /home (min 500 MiB, free 50 GiB)
    /var  (btrfs)

[User Interface]
custom_stylesheet = /usr/share/anaconda/pixmaps/silverblue/fedora-silverblue.css
webui_web_engine = slitherer
hidden_spokes =
    NetworkSpoke
    PasswordSpoke
    UserSpoke
hidden_webui_pages =
    anaconda-screen-accounts

[Localization]
use_geolocation = False
EOF

. /etc/os-release
echo "Bluefin MBP 2011 release ${VERSION_ID:-45} (${VERSION_CODENAME:-})" >/etc/system-release
sed -i 's/ANACONDA_PRODUCTVERSION=.*/ANACONDA_PRODUCTVERSION=""/' /usr/{,s}bin/liveinst 2>/dev/null || true
sed -i 's|^Icon=.*|Icon=/usr/share/pixmaps/fedora-logo-icon.png|' /usr/share/applications/liveinst.desktop 2>/dev/null || true
sed -i 's| Fedora| Bluefin|' /usr/share/anaconda/gnome/fedora-welcome 2>/dev/null || true
sed -i 's|Activities|in the dock|' /usr/share/anaconda/gnome/fedora-welcome 2>/dev/null || true
sed -i -e "s/Fedora/Bluefin/g" -e "s/CentOS/Bluefin/g" /usr/share/anaconda/gnome/org.fedoraproject.welcome-screen.desktop 2>/dev/null || true

# Fetch Bluefin Anaconda branding artwork (best-effort, no git needed)
mkdir -p /tmp/branding /usr/share/anaconda/pixmaps/silverblue
if curl -fsSL https://github.com/projectbluefin/branding/archive/refs/heads/main.tar.gz | tar -xz --strip-components=1 -C /tmp/branding; then
    cp -r /tmp/branding/anaconda/* /usr/share/anaconda/pixmaps/silverblue/ || true
fi
rm -rf /tmp/branding

# 4. Interactive Kickstart: offline install from embedded containers-storage image
tee -a /usr/share/anaconda/interactive-defaults.ks <<EOF
ostreecontainer --url=${IMAGE_REF}:${IMAGE_TAG} --transport=containers-storage --no-signature-verification
%include /usr/share/anaconda/post-scripts/install-configure-upgrade.ks
%include /usr/share/anaconda/post-scripts/disable-fedora-flatpak.ks
%include /usr/share/anaconda/post-scripts/install-flatpaks.ks
%include /usr/share/anaconda/post-scripts/mbp2011-gpu-carryover.ks
EOF

# Point installed system at the registry ref for future bootc/ujust updates
tee /usr/share/anaconda/post-scripts/install-configure-upgrade.ks <<EOF
%post --erroronfail
bootc switch --mutate-in-place --transport registry ${IMAGE_REF}:${IMAGE_TAG} || true
%end
EOF

tee /usr/share/anaconda/post-scripts/disable-fedora-flatpak.ks <<'EOF'
%post --erroronfail
systemctl disable flatpak-add-fedora-repos.service || true
%end
EOF

# Copy pre-installed flatpaks if present in the live ISO
tee /usr/share/anaconda/post-scripts/install-flatpaks.ks <<'EOF'
%post --erroronfail --nochroot
if [ -d /var/lib/flatpak/repo ]; then
    deployment="$(ostree rev-parse --repo=/mnt/sysimage/ostree/repo ostree/0/1/0)"
    target="/mnt/sysimage/ostree/deploy/default/deploy/$deployment.0/var/lib/"
    mkdir -p "$target"
    rsync -aAXUHKP /var/lib/flatpak "$target"
fi
%end
EOF

# Automatically persist Intel HD 3000-only gmux switch + kargs if booted with mbp2011.intel_only=1
tee /usr/share/anaconda/post-scripts/mbp2011-gpu-carryover.ks <<'EOF'
%post --erroronfail --nochroot
set -euo pipefail
if grep -qw "mbp2011.intel_only=1" /proc/cmdline; then
    echo "Detected mbp2011.intel_only=1 in live cmdline; persisting Intel HD 3000-only config..."
    if [ -f /usr/share/mbp2011/grubx64-iorw.efi ]; then
        for target in \
            /mnt/sysimage/boot/efi/EFI/fedora/grubx64.efi \
            /mnt/sysimage/boot/efi/EFI/BOOT/BOOTX64.EFI; do
            if [ -f "$target" ]; then
                [ -f "${target}.fedora-orig" ] || cp -a "$target" "${target}.fedora-orig"
                cp -f /usr/share/mbp2011/grubx64-iorw.efi "$target"
            fi
        done
    fi
    mkdir -p /mnt/sysimage/boot/grub2
    cat << 'GRUBEOF' > /mnt/sysimage/boot/grub2/custom.cfg
# Early 2011 MacBook Pro (8,2 / 8,3) Intel HD 3000-only gmux switch
outb 0x728 1
outb 0x710 2
outb 0x740 2
outb 0x750 0
set timeout=2
GRUBEOF
    KARGS="i915.modeset=1 i915.lvds_channel_mode=2 i915.lvds_use_ssc=0 radeon.modeset=0 modprobe.blacklist=radeon"
    for entry in /mnt/sysimage/boot/loader/entries/*.conf; do
        [ -f "$entry" ] || continue
        sed -i "/^options / s|$| ${KARGS}|" "$entry"
    done
    # Ensure future rpm-ostree / bootc deployments also inherit these kargs on first boot
    deployment="$(ostree rev-parse --repo=/mnt/sysimage/ostree/repo ostree/0/1/0 2>/dev/null || true)"
    if [ -n "$deployment" ]; then
        etc_dir="/mnt/sysimage/ostree/deploy/default/deploy/${deployment}.0/etc"
        mkdir -p "${etc_dir}/systemd/system/multi-user.target.wants"
        cat << 'UNITEOF' > "${etc_dir}/systemd/system/mbp2011-persist-intel-kargs.service"
[Unit]
Description=Persist Early 2011 MacBook Pro Intel-only kargs in rpm-ostree
After=local-fs.target
ConditionPathExists=!/var/lib/mbp2011-intel-kargs-persisted

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'rpm-ostree kargs --append-if-missing=i915.modeset=1 --append-if-missing=i915.lvds_channel_mode=2 --append-if-missing=i915.lvds_use_ssc=0 --append-if-missing=radeon.modeset=0 --append-if-missing=modprobe.blacklist=radeon && touch /var/lib/mbp2011-intel-kargs-persisted'

[Install]
WantedBy=multi-user.target
UNITEOF
        ln -sf /etc/systemd/system/mbp2011-persist-intel-kargs.service \
            "${etc_dir}/systemd/system/multi-user.target.wants/mbp2011-persist-intel-kargs.service"
    fi
fi
%end
EOF
