#!/usr/bin/env bash
set -euo pipefail

# Build (or export OCI layout from rootless Podman) and switch Bluefin Dakota to
# the custom Apple MacBook bootc image, cleaning up legacy sysext overrides.
#
# Usage:
#   sudo ./dakota/build-and-switch.sh            # Stage local OCI build via --transport oci
#   sudo ./dakota/build-and-switch.sh --remote   # Track ghcr.io/rsc3/bluefin-dakota-apple:stable for uupd/ujust update

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE_REF="${IMAGE_REF:-ghcr.io/rsc3/bluefin-dakota-apple:stable}"
MODE="local"

# Use /var/tmp instead of /tmp (tmpfs is 3.9 GiB) for large container layer archives
export TMPDIR="${TMPDIR:-/var/tmp}"

if [[ "${1:-}" == "--remote" ]]; then
    MODE="remote"
fi

if [[ "${EUID}" -ne 0 ]]; then
    echo "Please run as root: sudo $0 $*" >&2
    exit 1
fi

USER_HOME=""
if [[ -n "${SUDO_USER:-}" ]]; then
    USER_HOME="$(getent passwd "${SUDO_USER}" | cut -d: -f6)"
fi
export OCI_DIR="${OCI_DIR:-${USER_HOME:-/var/tmp}/.cache/dakota-apple-oci}"

echo "[1/4] Cleaning up legacy systemd-sysext update hooks and validating composefs streams..."
systemctl disable --now apple-broadcom-stage-update.path apple-broadcom-load.service 2>/dev/null || true
rm -f /etc/systemd/system/apple-broadcom-stage-update.path \
      /etc/systemd/system/apple-broadcom-stage-update.service \
      /etc/systemd/system/apple-broadcom-load.service \
      /etc/systemd/system/multi-user.target.wants/apple-broadcom-load.service \
      /etc/systemd/system/uupd.service.d/apple-broadcom.conf \
      /etc/modprobe.d/broadcom-wl-blacklist.conf \
      /etc/bootc/kargs.d/20-lockdown.toml
systemctl daemon-reload 2>/dev/null || true

RUNNING_KVER="$(uname -r)"
if [[ -d /var/lib/extensions/apple-broadcom/usr/lib/modules ]]; then
    for kdir in /var/lib/extensions/apple-broadcom/usr/lib/modules/*; do
        [[ -d "${kdir}" ]] || continue
        if [[ "$(basename "${kdir}")" != "${RUNNING_KVER}" ]]; then
            echo "  Removing stale sysext module overlay: ${kdir}"
            rm -rf "${kdir}"
        fi
    done
fi

# Validate composefs streams and restore any unlinked local OCI manifest ref if needed
if [[ -d /sysroot/composefs/streams ]]; then
    unshare -m bash -euo pipefail -c '
        mount --make-rprivate /
        mount -o remount,rw /sysroot

        removed_layers=0
        for llink in /sysroot/composefs/streams/oci-layer-*; do
            [[ -L "${llink}" ]] || continue
            ldigest="${llink##*/oci-layer-}"
            if ! bootc internals cfs -- --system oci layer --json "${ldigest}" >/dev/null 2>&1; then
                rm -f "${llink}"
                removed_layers=$((removed_layers + 1))
            fi
        done
        if [[ "${removed_layers}" -gt 0 ]]; then
            echo "  Removed ${removed_layers} legacy-format composefs layer stream symlink(s)"
        fi

        # If the booted local OCI manifest symlink was unlinked while OCI_DIR is present, restore it
        if [[ -f "${OCI_DIR}/index.json" ]]; then
            tgt_mf="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[\"manifests\"][0][\"digest\"])" "${OCI_DIR}/index.json" 2>/dev/null || echo "")"
            if [[ -n "${tgt_mf}" && ! -L "/sysroot/composefs/streams/oci-manifest-${tgt_mf}" ]]; then
                echo "  Restoring booted local OCI manifest stream (${tgt_mf})..."
                bootc internals cfs -- --system oci pull --bootable "oci:${OCI_DIR}:stable" "localhost/bootc-${tgt_mf}" >/dev/null
            fi
        fi

        for mlink in /sysroot/composefs/streams/oci-manifest-*; do
            [[ -L "${mlink}" ]] || continue
            mdigest="${mlink##*/oci-manifest-}"
            if ! bootc internals cfs -- --system oci inspect "@${mdigest}" >/dev/null 2>&1; then
                echo "  Removing invalid composefs manifest stream: $(basename "${mlink}")"
                rm -f "${mlink}"
            fi
        done

        if [[ -d /sysroot/composefs/streams/refs/oci ]]; then
            for rlink in /sysroot/composefs/streams/refs/oci/*; do
                [[ -L "${rlink}" ]] || continue
                if [[ ! -e "${rlink}" ]]; then
                    echo "  Removing dangling composefs OCI ref: $(basename "${rlink}")"
                    rm -f "${rlink}"
                fi
            done
        fi

        bootc internals cfs -- --system oci images >/dev/null
    '
fi

echo "[2/4] Preserving and unlocking NetworkManager Wi-Fi connection profiles..."
mkdir -p /etc/NetworkManager/system-connections
for other_conn in /sysroot/state/deploy/*/etc/NetworkManager/system-connections/*.nmconnection; do
    [[ -f "${other_conn}" ]] || continue
    base_conn="$(basename "${other_conn}")"
    if [[ ! -f "/etc/NetworkManager/system-connections/${base_conn}" ]]; then
        echo "  Restoring profile ${base_conn} into /etc/NetworkManager/system-connections/"
        cp -a "${other_conn}" "/etc/NetworkManager/system-connections/${base_conn}"
        chmod 0600 "/etc/NetworkManager/system-connections/${base_conn}"
    fi
done

for conn_file in /etc/NetworkManager/system-connections/*.nmconnection; do
    [[ -f "${conn_file}" ]] || continue
    if grep -q '^type=wifi' "${conn_file}" && grep -q '^interface-name=wlp3s0$' "${conn_file}"; then
        echo "  Clearing interface-name=wlp3s0 lock in $(basename "${conn_file}")"
        sed -i '/^interface-name=wlp3s0$/d' "${conn_file}"
        chmod 0600 "${conn_file}"
    fi
done
nmcli connection reload 2>/dev/null || true

if [[ "${MODE}" == "remote" ]]; then
    echo "[3/4] Checking remote registry image ${IMAGE_REF}..."
    if ! skopeo inspect "docker://${IMAGE_REF}" >/dev/null 2>&1; then
        echo ""
        echo "NOTE: ${IMAGE_REF} is not publicly pullable from GHCR yet (HTTP 403/404)."
        echo "  1. Wait for the GitHub Actions build at https://github.com/rsc3/bluefin-dakota-apple/actions to finish (~8-10 min after git push)."
        echo "  2. On first publish, GHCR may default new packages to Private — if so, set visibility to Public at:"
        echo "     https://github.com/users/rsc3/packages/container/bluefin-dakota-apple/settings"
        echo "  3. Then re-run: sudo $0 --remote"
        echo ""
        echo "[4/4] Current bootc deployment status:"
        bootc status
        exit 0
    fi
    echo "  Switching bootc to remote registry image ${IMAGE_REF}..."
    bootc switch "${IMAGE_REF}"
else
    echo "[3/4] Preparing pure OCI layout for composefs bootc switch..."
    podman rmi -f "${IMAGE_REF}" >/dev/null 2>&1 || true

    if [[ -f "${OCI_DIR}/index.json" ]]; then
        echo "  Using pre-exported OCI layout at ${OCI_DIR}"
    elif [[ -n "${SUDO_USER:-}" ]] && sudo -u "${SUDO_USER}" env TMPDIR=/var/tmp podman image exists "${IMAGE_REF}" 2>/dev/null; then
        echo "  Exporting pure OCI layout from ${SUDO_USER}'s rootless Podman storage to ${OCI_DIR}..."
        rm -rf "${OCI_DIR}"
        sudo -u "${SUDO_USER}" env TMPDIR=/var/tmp skopeo copy --format oci \
            "containers-storage:${IMAGE_REF}" "oci:${OCI_DIR}:stable"
    else
        echo "  Building ${IMAGE_REF} (--format oci) and exporting OCI layout to ${OCI_DIR}..."
        podman build --format oci -t "${IMAGE_REF}" -f "${REPO_DIR}/dakota/Containerfile" "${REPO_DIR}"
        rm -rf "${OCI_DIR}"
        skopeo copy --format oci "containers-storage:${IMAGE_REF}" "oci:${OCI_DIR}:stable"
    fi

    echo "  Staging oci:${OCI_DIR}:stable via bootc switch --transport oci..."
    bootc switch --transport oci "${OCI_DIR}:stable"
fi

echo "[4/4] Verifying bootc deployment status..."
bootc status
echo ""
echo "Done! Reboot ('sudo systemctl reboot') to boot into the updated Dakota Apple bootc image."
