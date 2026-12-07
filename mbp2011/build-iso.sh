#!/usr/bin/env bash
# Rootless End-to-End OS Image + Bootable Live Installer ISO Builder
# Target: Early 2011 MacBook Pro (MacBookPro8,1 / 8,2 / 8,3 - Sandy Bridge x86-64-v2)
# Base:   ghcr.io/ublue-os/bluefin:stable (Fedora Atomic, baseline x86-64)
#
# Runs 100% rootless using podman + podman unshare + skopeo + mksquashfs + mtools + xorrisofs.
# Zero sudo or loop mounts required.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MBP_DIR="${REPO_ROOT}/mbp2011"

BASE_IMAGE="${BASE_IMAGE:-ghcr.io/ublue-os/bluefin:stable}"
IMAGE_REGISTRY="${IMAGE_REGISTRY:-ghcr.io/rsc3}"
IMAGE_NAME="${IMAGE_NAME:-bluefin-mbp2011}"
IMAGE_TAG="${IMAGE_TAG:-stable}"
FULL_IMAGE="${IMAGE_REGISTRY}/${IMAGE_NAME}:${IMAGE_TAG}"
LIVE_IMAGE="localhost/${IMAGE_NAME}-live:${IMAGE_TAG}"
ISOPACK_IMAGE="localhost/${IMAGE_NAME}-isopack:latest"

ISO_LABEL="BLUEFIN_MBP2011"
EXTRA_KARGS="${EXTRA_KARGS:-}"
WORK_DIR="${WORK_DIR:-${MBP_DIR}/.work}"
OUT_DIR="${OUT_DIR:-${MBP_DIR}/output}"
ISO_NAME="${IMAGE_NAME}-${IMAGE_TAG}-x86_64.iso"

PACK_ONLY=0
if [[ "${1:-}" == "--pack-only" ]]; then
    PACK_ONLY=1
    shift
fi

log() {
    printf '\n\033[1;36m==> %s\033[0m\n' "$*"
}

cleanup_dir() {
    local target="$1"
    [[ -e "$target" ]] || return 0
    podman unshare bash -c '
        target="$1"
        while IFS= read -r mp; do
            [[ -n "$mp" ]] && umount -l "$mp" 2>/dev/null || true
        done < <(awk -v p="$target" '\''index($5, p) == 1 { print $5 }'\'' /proc/self/mountinfo | sort -r)
        rm -rf "$target"
    ' _ "$target" 2>/dev/null || rm -rf "$target" 2>/dev/null || true
}

for cmd in podman skopeo mksquashfs; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: Required tool '$cmd' not found in PATH." >&2
        exit 1
    fi
done

mkdir -p "${OUT_DIR}"

if [[ "${PACK_ONLY}" -eq 0 ]]; then
log "[1/6] Building custom Bluefin OS image (${FULL_IMAGE})..."
podman build \
    --build-arg BASE_IMAGE="${BASE_IMAGE}" \
    --build-arg IMAGE_REGISTRY="${IMAGE_REGISTRY}" \
    --build-arg IMAGE_NAME="${IMAGE_NAME}" \
    --build-arg IMAGE_TAG="${IMAGE_TAG}" \
    -t "${FULL_IMAGE}" \
    -f "${MBP_DIR}/Containerfile" \
    "${REPO_ROOT}"

log "[2/6] Building Live ISO rootfs container (${LIVE_IMAGE})..."
podman build \
    --build-arg OS_IMAGE="${FULL_IMAGE}" \
    -t "${LIVE_IMAGE}" \
    -f "${MBP_DIR}/iso/Containerfile.live" \
    "${REPO_ROOT}"

log "[3/6] Building ISO packager tool image (${ISOPACK_IMAGE})..."
podman build \
    --build-arg BASE_IMAGE="${BASE_IMAGE}" \
    -t "${ISOPACK_IMAGE}" \
    -f "${MBP_DIR}/iso/Containerfile.isopack" \
    "${REPO_ROOT}"

log "[4/6] Exporting Live rootfs and embedding offline OS container image..."
cleanup_dir "${WORK_DIR}"
mkdir -p "${WORK_DIR}/rootfs" "${WORK_DIR}/isoroot/boot/grub" "${WORK_DIR}/isoroot/LiveOS" "${WORK_DIR}/crunroot"

# Save the installable OS image to an OCI archive for offline Anaconda install
podman save --format oci-archive -o "${WORK_DIR}/os-image.oci.tar" "${FULL_IMAGE}"

# Export Live rootfs preserving numeric UIDs/GIDs/permissions inside rootless userns
CTR_ID="$(podman create "${LIVE_IMAGE}" /usr/bin/bash)"
cleanup_ctr() {
    podman rm -f "${CTR_ID}" >/dev/null 2>&1 || true
}
trap cleanup_ctr EXIT

podman export "${CTR_ID}" | podman unshare tar --numeric-owner -p -xf - -C "${WORK_DIR}/rootfs"
podman rm -f "${CTR_ID}" >/dev/null 2>&1 || true
trap - EXIT

# Extract kernel + live initramfs to ISO boot directory
cp -f "${WORK_DIR}/rootfs/boot/live-vmlinuz" "${WORK_DIR}/isoroot/boot/vmlinuz"
cp -f "${WORK_DIR}/rootfs/boot/live-initramfs.img" "${WORK_DIR}/isoroot/boot/initramfs.img"
chmod 0644 "${WORK_DIR}/isoroot/boot/vmlinuz" "${WORK_DIR}/isoroot/boot/initramfs.img"
podman unshare rm -f "${WORK_DIR}/rootfs/boot/live-vmlinuz" "${WORK_DIR}/rootfs/boot/live-initramfs.img"

# Populate /var/lib/containers/storage inside the Live rootfs with our installable OS image
podman unshare skopeo copy \
    "oci-archive:${WORK_DIR}/os-image.oci.tar" \
    "containers-storage:[overlay@${WORK_DIR}/rootfs/var/lib/containers/storage+${WORK_DIR}/crunroot]${FULL_IMAGE}"

# Verify embedded containers-storage image is readable
echo "Verifying embedded offline install image in live containers-storage..."
podman unshare skopeo inspect --no-tags \
    "containers-storage:[overlay@${WORK_DIR}/rootfs/var/lib/containers/storage+${WORK_DIR}/crunroot]${FULL_IMAGE}" \
    | sed -n '1,15p'

# Free the temporary OCI tarball before squashing
rm -f "${WORK_DIR}/os-image.oci.tar"
cleanup_dir "${WORK_DIR}/crunroot"

log "[5/6] Compressing LiveOS/squashfs.img (zstd)..."
podman unshare mksquashfs \
    "${WORK_DIR}/rootfs" \
    "${WORK_DIR}/isoroot/LiveOS/squashfs.img" \
    -comp zstd \
    -Xcompression-level 10 \
    -noappend

# Read PRETTY_NAME for GRUB menu
PRETTY_NAME="$(
    bash -c 'source "$1" >/dev/null 2>&1; echo "${PRETTY_NAME:-Bluefin}"' _ "${WORK_DIR}/rootfs/usr/lib/os-release"
)"
sed \
    -e "s|@PRETTY_NAME@|${PRETTY_NAME}|g" \
    -e "s|@EXTRA_KARGS@|${EXTRA_KARGS}|g" \
    "${MBP_DIR}/iso/grub.cfg.tmpl" > "${WORK_DIR}/isoroot/boot/grub/grub.cfg"

# Reclaim rootfs disk space before final ISO assembly
cleanup_dir "${WORK_DIR}/rootfs"
else
    chmod 0644 "${WORK_DIR}/isoroot/boot/vmlinuz" "${WORK_DIR}/isoroot/boot/initramfs.img"
    cleanup_dir "${WORK_DIR}/rootfs"
fi

log "[6/6] Packaging hybrid UEFI (with iorw/outb gmux support) + BIOS ISO..."
podman run --rm \
    --volume "${WORK_DIR}:/work:Z" \
    --volume "${OUT_DIR}:/out:Z" \
    --env ISO_LABEL="${ISO_LABEL}" \
    --env ISO_NAME="${ISO_NAME}" \
    "${ISOPACK_IMAGE}" \
    bash -euo pipefail -c '
        ISOROOT="/work/isoroot"
        mkdir -p "${ISOROOT}/EFI/BOOT/fonts" "${ISOROOT}/boot/grub/fonts" "${ISOROOT}/boot/grub/x86_64-efi"

        # Copy GRUB unicode font and EFI modules
        cp -f /usr/share/grub/unicode.pf2 "${ISOROOT}/boot/grub/fonts/unicode.pf2"
        cp -f /usr/share/grub/unicode.pf2 "${ISOROOT}/EFI/BOOT/fonts/unicode.pf2"
        cp -a /usr/lib/grub/x86_64-efi/*.mod "${ISOROOT}/boot/grub/x86_64-efi/"
        cp -f "${ISOROOT}/boot/grub/grub.cfg" "${ISOROOT}/EFI/BOOT/grub.cfg"
        cp -f "${ISOROOT}/boot/grub/grub.cfg" "${ISOROOT}/EFI/BOOT/BOOT.conf"

        # Build EFI GRUB binary with iorw (outb) compiled in for MacBookPro8,2/8,3 gmux switching
        cat << EOF > /tmp/iso-efi-early.cfg
search --no-floppy --set=root --label "${ISO_LABEL}"
set prefix=(\$root)/boot/grub
configfile (\$root)/boot/grub/grub.cfg
EOF
        grub2-mkimage \
            -O x86_64-efi \
            -d /usr/lib/grub/x86_64-efi \
            -c /tmp/iso-efi-early.cfg \
            -o "${ISOROOT}/EFI/BOOT/BOOTX64.EFI" \
            -p /boot/grub \
            all_video boot cat chain configfile echo efi_gop efi_uga ext2 fat font \
            gfxmenu gfxterm gzio halt iorw iso9660 linux loadenv ls normal \
            part_gpt part_msdos reboot search search_fs_file search_fs_uuid \
            search_label sleep test true video_bochs video_cirrus

        # Verify outb/iorw is embedded inside BOOTX64.EFI
        grep -aF "outb" "${ISOROOT}/EFI/BOOT/BOOTX64.EFI" >/dev/null
        echo "Verified: outb command is built into EFI/BOOT/BOOTX64.EFI"

        # Build BIOS El Torito boot image (fallback)
        grub2-mkimage \
            -O i386-pc-eltorito \
            -d /usr/lib/grub/i386-pc \
            -o "${ISOROOT}/boot/eltorito.img" \
            -p /boot/grub \
            iso9660 biosdisk part_gpt part_msdos normal linux boot configfile search search_label iorw

        # Create 36 MiB FAT32 EFI System Partition image using mtools (no mount/sudo needed)
        rm -f /work/efiboot.img
        truncate -s 36M /work/efiboot.img
        mkfs.vfat -F 32 -n EFI /work/efiboot.img
        mmd -i /work/efiboot.img ::/EFI ::/EFI/BOOT ::/EFI/BOOT/fonts
        mcopy -i /work/efiboot.img "${ISOROOT}/EFI/BOOT/BOOTX64.EFI" ::/EFI/BOOT/BOOTX64.EFI
        mcopy -i /work/efiboot.img "${ISOROOT}/EFI/BOOT/grub.cfg" ::/EFI/BOOT/grub.cfg
        mcopy -i /work/efiboot.img "${ISOROOT}/EFI/BOOT/BOOT.conf" ::/EFI/BOOT/BOOT.conf
        mcopy -i /work/efiboot.img "${ISOROOT}/EFI/BOOT/fonts/unicode.pf2" ::/EFI/BOOT/fonts/unicode.pf2

        # Assemble hybrid GPT+MBR ISO bootable on Apple Intel EFI (Option-key boot picker)
        xorrisofs \
            -R \
            -V "${ISO_LABEL}" \
            -partition_offset 16 \
            -appended_part_as_gpt \
            -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B /work/efiboot.img \
            -iso_mbr_part_type EBD0A0A2-B9E5-4433-87C0-68B6B72699C7 \
            -c boot.cat --boot-catalog-hide \
            -b boot/eltorito.img \
            -no-emul-boot \
            -boot-load-size 4 \
            -boot-info-table \
            --grub2-boot-info \
            -eltorito-alt-boot \
            -e --interval:appended_partition_2:all:: \
            -no-emul-boot \
            -iso-level 3 \
            --grub2-mbr /usr/lib/grub/i386-pc/boot_hybrid.img \
            -o "/out/${ISO_NAME}" \
            "${ISOROOT}"
    '

# Clean up build scratch directory
cleanup_dir "${WORK_DIR}"

(cd "${OUT_DIR}" && sha256sum "${ISO_NAME}" | tee "${ISO_NAME}-CHECKSUM")

log "DONE! Bootable ISO ready:"
ls -lh "${OUT_DIR}/${ISO_NAME}" "${OUT_DIR}/${ISO_NAME}-CHECKSUM"
