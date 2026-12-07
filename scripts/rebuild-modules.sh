#!/usr/bin/env bash
set -euo pipefail

WL_DIR="${WL_DIR:-/home/cox/wl}"
BREW_PREFIX="/home/linuxbrew/.linuxbrew"
[[ -d "${BREW_PREFIX}/opt" ]] || BREW_PREFIX="/var/home/linuxbrew/.linuxbrew"

export PATH="${WL_DIR}/bin:${BREW_PREFIX}/opt/bison/bin:${BREW_PREFIX}/opt/flex/bin:${BREW_PREFIX}/opt/pkgconf/bin:${BREW_PREFIX}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
if [[ -d "${BREW_PREFIX}/opt/openssl@3/lib/pkgconfig" ]]; then
    export PKG_CONFIG_PATH="${BREW_PREFIX}/opt/openssl@3/lib/pkgconfig${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}"
    export LD_LIBRARY_PATH="${BREW_PREFIX}/opt/openssl@3/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
fi

KSRC_DIR=""
EXT_DIR="/var/lib/extensions/apple-broadcom"
FORCE_REBUILD=0
ACTIVE_MNTS=()

cleanup_mounts() {
    local i mnt
    for (( i=${#ACTIVE_MNTS[@]}-1; i>=0; i-- )); do
        mnt="${ACTIVE_MNTS[$i]}"
        [[ -n "$mnt" ]] || continue
        umount "$mnt" 2>/dev/null || umount -l "$mnt" 2>/dev/null || true
        rmdir "$mnt" 2>/dev/null || true
    done
}
trap cleanup_mounts EXIT

if [[ "${1:-}" == "--force" ]]; then
    FORCE_REBUILD=1
    shift
fi

log() {
    echo "[apple-broadcom-rebuild] $*"
}

strip_lockdown_kargs() {
    if [ -d /boot ]; then
        while IFS= read -r conf; do
            [ -n "$conf" ] || continue
            if grep -q "lockdown=integrity" "$conf" 2>/dev/null; then
                log "Stripping lockdown=integrity from ${conf}..."
                sed -i 's/ *lockdown=integrity//g' "$conf"
            fi
        done < <(find /boot -name "*.conf" -type f 2>/dev/null || true)
    fi
}

check_module_valid() {
    local mod="$1"
    local kver="$2"
    [[ -f "$mod" ]] || return 1
    local v
    v="$(modinfo -F vermagic "$mod" 2>/dev/null | awk '{print $1}')"
    [[ "$v" == "$kver" ]] || return 1
    readelf -S -W "$mod" 2>/dev/null | grep -q "\.gnu\.linkonce\.this_module" || return 1
    # Extra struct module layout sanity checks for Linux 7.3.x
    local maj min
    maj="$(echo "$kver" | cut -d. -f1)"
    min="$(echo "$kver" | cut -d. -f2)"
    if [[ "$maj" == "7" && "$min" == "3" ]]; then
        readelf -S -W "$mod" 2>/dev/null | grep -q "\.gnu\.linkonce\.this_module.*000500" || return 1
        readelf -r -W "$mod" 2>/dev/null | grep -q "00000000000004a8.*cleanup_module" || return 1
    fi
}

check_modules_staged_ko() {
    local kver="$1"
    local mod_root="${EXT_DIR}/usr/lib/modules/${kver}"
    local mod_base="${mod_root}/kernel/drivers"
    local stamp="${mod_root}/.ksrc-version"
    local m1="${mod_base}/net/wireless/broadcom/wl.ko"
    local m2="${mod_base}/media/pci/facetimehd/facetimehd.ko"
    local m3="${mod_base}/misc/apple_sdxc.ko"

    [[ -f "$stamp" ]] && [[ "$(cat "$stamp" 2>/dev/null)" == "$kver" ]] && \
    check_module_valid "$m1" "$kver" && \
    check_module_valid "$m2" "$kver" && \
    check_module_valid "$m3" "$kver"
}

check_depmod_staged() {
    local kver="$1"
    local mod_root="${EXT_DIR}/usr/lib/modules/${kver}"
    [[ -f "${mod_root}/modules.dep.bin" ]] && \
    grep -q "kernel/drivers/net/wireless/broadcom/wl.ko:" "${mod_root}/modules.dep" 2>/dev/null
}

check_modules_compiled_in_wldir() {
    local kver="$1"
    local stamp="${WL_DIR}/.built-ksrc-version"
    local m1="${WL_DIR}/broadcom-sta-6.30.223.271/amd64/wl.ko"
    local m2="${WL_DIR}/facetimehd/facetimehd.ko"
    local m3="${WL_DIR}/apple-sdxc/apple_sdxc.ko"

    [[ -f "$stamp" ]] && [[ "$(cat "$stamp" 2>/dev/null)" == "$kver" ]] && \
    check_module_valid "$m1" "$kver" && \
    check_module_valid "$m2" "$kver" && \
    check_module_valid "$m3" "$kver"
}

ensure_kernel_source() {
    local maj="$1"
    local min="$2"
    local sub="$3"
    local kbase
    if [[ "$sub" == "0" ]]; then
        kbase="${maj}.${min}"
    else
        kbase="${maj}.${min}.${sub}"
    fi

    # Remove leftover empty directory if present
    if [[ -d "${WL_DIR}/linux-${maj}.${min}" && ! -f "${WL_DIR}/linux-${maj}.${min}/Makefile" ]]; then
        rmdir "${WL_DIR}/linux-${maj}.${min}" 2>/dev/null || true
    fi

    # Require an exact kernel source match (point releases can alter struct sk_buff / cfg80211_ops)
    if [[ -f "${WL_DIR}/linux-${kbase}/Makefile" ]]; then
        KSRC_DIR="${WL_DIR}/linux-${kbase}"
        return 0
    fi
    if [[ "$sub" == "0" && -f "${WL_DIR}/linux-${maj}.${min}.0/Makefile" ]]; then
        KSRC_DIR="${WL_DIR}/linux-${maj}.${min}.0"
        return 0
    fi

    local local_tar=""
    if [[ -f "${WL_DIR}/linux-${kbase}.tar.xz" ]]; then
        local_tar="${WL_DIR}/linux-${kbase}.tar.xz"
    elif [[ "$sub" == "0" && -f "${WL_DIR}/linux-${maj}.${min}.0.tar.xz" ]]; then
        local_tar="${WL_DIR}/linux-${maj}.${min}.0.tar.xz"
    fi

    local tmp_dir="${WL_DIR}/.ksrc-download-$$"
    rm -rf "$tmp_dir"
    mkdir -p "$tmp_dir"

    if [[ -n "$local_tar" ]]; then
        log "Extracting cached kernel archive ${local_tar}..."
        if tar -xJf "$local_tar" --strip-components=1 -C "$tmp_dir"; then
            rm -rf "${WL_DIR}/linux-${kbase}"
            mv "$tmp_dir" "${WL_DIR}/linux-${kbase}"
            KSRC_DIR="${WL_DIR}/linux-${kbase}"
            return 0
        fi
        rm -rf "$tmp_dir"
        log "ERROR: Failed to extract ${local_tar}."
        return 1
    fi

    local ktar_url="https://cdn.kernel.org/pub/linux/kernel/v${maj}.x/linux-${kbase}.tar.xz"
    log "Downloading exact Linux ${kbase} kernel source from ${ktar_url}..."
    if curl -fsSL "$ktar_url" | tar -xJ --strip-components=1 -C "$tmp_dir"; then
        rm -rf "${WL_DIR}/linux-${kbase}"
        mv "$tmp_dir" "${WL_DIR}/linux-${kbase}"
        KSRC_DIR="${WL_DIR}/linux-${kbase}"
        return 0
    else
        rm -rf "$tmp_dir"
        log "ERROR: Failed to download Linux ${kbase} source from ${ktar_url} (refusing to use mismatched kernel headers)."
        return 1
    fi
}

run_depmod_for_kernel() {
    local kver="$1"
    local base_usr_dir="${2:-}"

    if [[ "$kver" == "$(uname -r)" ]]; then
        systemd-sysext refresh --always-refresh=yes
        depmod -a -o "${EXT_DIR}/usr" "${kver}"
        systemd-sysext refresh --always-refresh=yes
        return 0
    fi

    if [[ -n "$base_usr_dir" && -d "${base_usr_dir}/lib/modules/${kver}" ]]; then
        local ovl_mnt
        ovl_mnt="$(mktemp -d /tmp/apple-broadcom-ovl.XXXXXX)"
        ACTIVE_MNTS+=("$ovl_mnt")
        if mount -t overlay overlay -o "ro,lowerdir=${EXT_DIR}/usr:${base_usr_dir}" "$ovl_mnt"; then
            depmod -b "$ovl_mnt" -m /lib/modules -o "${EXT_DIR}/usr" -a "${kver}"
            umount "$ovl_mnt" 2>/dev/null || umount -l "$ovl_mnt" 2>/dev/null || true
        else
            log "WARN: Failed to mount overlay for depmod of ${kver}; depmod will run on boot."
        fi
        rmdir "$ovl_mnt" 2>/dev/null || true
        return 0
    fi

    if [[ -d "/usr/lib/modules/${kver}" ]]; then
        depmod -a -o "${EXT_DIR}/usr" "${kver}" || true
    fi
}

stage_for_kernel() {
    local kver="$1"
    local base_usr_dir="${2:-}"
    log "Staging modules and firmware for ${kver} in ${EXT_DIR}..."
    mkdir -p "${EXT_DIR}/usr/lib/extension-release.d" \
             "${EXT_DIR}/usr/lib/firmware/facetimehd" \
             "${EXT_DIR}/usr/lib/modules/${kver}/kernel/drivers/media/pci/facetimehd" \
             "${EXT_DIR}/usr/lib/modules/${kver}/kernel/drivers/net/wireless/broadcom" \
             "${EXT_DIR}/usr/lib/modules/${kver}/kernel/drivers/misc"

    cat << 'EOF' > "${EXT_DIR}/usr/lib/extension-release.d/extension-release.apple-broadcom"
ID=_any
ARCHITECTURE=x86-64
EOF

    cp -f "${WL_DIR}/facetimehd-firmware/firmware.bin" "${EXT_DIR}/usr/lib/firmware/facetimehd/"
    find "${WL_DIR}/facetimehd-firmware" -name "*.dat" -exec cp -f {} "${EXT_DIR}/usr/lib/firmware/facetimehd/" \;
    cp -f "${WL_DIR}/facetimehd/facetimehd.ko" \
          "${EXT_DIR}/usr/lib/modules/${kver}/kernel/drivers/media/pci/facetimehd/"
    cp -f "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/wl.ko" \
          "${EXT_DIR}/usr/lib/modules/${kver}/kernel/drivers/net/wireless/broadcom/"
    cp -f "${WL_DIR}/apple-sdxc/apple_sdxc.ko" \
          "${EXT_DIR}/usr/lib/modules/${kver}/kernel/drivers/misc/"
    printf '%s\n' "$kver" > "${EXT_DIR}/usr/lib/modules/${kver}/.ksrc-version"

    run_depmod_for_kernel "$kver" "$base_usr_dir"

    log "Successfully staged modules for kernel ${kver}."
}

build_for_kernel() {
    local kver="$1"
    local kconfig="$2"
    local base_usr_dir="${3:-}"

    if [[ "$FORCE_REBUILD" -eq 0 ]] && check_modules_staged_ko "$kver"; then
        if check_depmod_staged "$kver"; then
            log "Modules and depmod indices for kernel ${kver} are already built and staged."
            return 0
        fi
        if [[ $EUID -eq 0 ]]; then
            log "Modules for ${kver} are staged; generating depmod indices..."
            run_depmod_for_kernel "$kver" "$base_usr_dir"
            if check_depmod_staged "$kver"; then
                log "Successfully generated depmod indices for kernel ${kver}."
                return 0
            fi
        else
            log "Modules for ${kver} are compiled (run as root to update depmod indices)."
            return 0
        fi
    fi

    if [[ "$FORCE_REBUILD" -eq 0 ]] && check_modules_compiled_in_wldir "$kver"; then
        log "Modules for kernel ${kver} are already compiled in ${WL_DIR}."
        if [[ $EUID -eq 0 ]]; then
            stage_for_kernel "$kver" "$base_usr_dir"
        fi
        return 0
    fi

    if [[ ! -f "$kconfig" ]]; then
        log "WARN: Kernel config not found at ${kconfig}; skipping ${kver}."
        return 1
    fi

    log "Rebuilding wl.ko, facetimehd.ko, and apple_sdxc.ko for kernel ${kver}..."

    local maj min rest sub extra
    maj="$(echo "$kver" | cut -d. -f1)"
    min="$(echo "$kver" | cut -d. -f2)"
    rest="$(echo "$kver" | cut -s -d. -f3-)"
    sub="$(echo "$rest" | sed 's/[^0-9].*//')"
    [[ -n "$sub" ]] || sub="0"
    extra="$(echo "$rest" | sed 's/^[0-9]*//')"

    ensure_kernel_source "$maj" "$min" "$sub"

    sed -i \
        -e "s/^VERSION = .*/VERSION = ${maj}/" \
        -e "s/^PATCHLEVEL = .*/PATCHLEVEL = ${min}/" \
        -e "s/^SUBLEVEL = .*/SUBLEVEL = ${sub}/" \
        -e "s/^EXTRAVERSION =.*/EXTRAVERSION = ${extra}/" \
        "${KSRC_DIR}/Makefile"

    rm -f "${KSRC_DIR}/.config"
    cp -f "$kconfig" "${KSRC_DIR}/.config"
    if [[ "$(realpath "$kconfig" 2>/dev/null || echo "$kconfig")" != "$(realpath "${WL_DIR}/config-${kver}" 2>/dev/null || echo "${WL_DIR}/config-${kver}")" ]]; then
        rm -f "${WL_DIR}/config-${kver}"
        cp -f "$kconfig" "${WL_DIR}/config-${kver}"
    fi

    log "Preparing kernel tree (${KSRC_DIR}) for ${kver}..."
    make -C "${KSRC_DIR}" olddefconfig modules_prepare

    log "Building apple_sdxc.ko..."
    rm -f "${WL_DIR}/apple-sdxc/"*.o "${WL_DIR}/apple-sdxc/".*.o "${WL_DIR}/apple-sdxc/"*.ko "${WL_DIR}/apple-sdxc/"*.mod* "${WL_DIR}/apple-sdxc/".*.cmd "${WL_DIR}/apple-sdxc/modules.order" "${WL_DIR}/apple-sdxc/Module.symvers"
    KBUILD_MODPOST_WARN=1 make -j"$(nproc)" -C "${KSRC_DIR}" M="${WL_DIR}/apple-sdxc" modules

    log "Building facetimehd.ko..."
    rm -f "${WL_DIR}/facetimehd/"*.o "${WL_DIR}/facetimehd/".*.o "${WL_DIR}/facetimehd/"*.ko "${WL_DIR}/facetimehd/"*.mod* "${WL_DIR}/facetimehd/".*.cmd "${WL_DIR}/facetimehd/modules.order" "${WL_DIR}/facetimehd/Module.symvers"
    KBUILD_MODPOST_WARN=1 make -j"$(nproc)" -C "${KSRC_DIR}" M="${WL_DIR}/facetimehd" modules

    log "Building wl.ko..."
    rm -f "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/"*.o \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/".*.o \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/"*.ko \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/"*.mod* \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/".*.cmd \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/modules.order" \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/Module.symvers" \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/src/shared/"*.o \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/src/shared/".*.cmd \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/src/wl/sys/"*.o \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/src/wl/sys/".*.cmd
    KBUILD_MODPOST_WARN=1 make -j"$(nproc)" -C "${KSRC_DIR}" M="${WL_DIR}/broadcom-sta-6.30.223.271/amd64" modules

    rm -f "${WL_DIR}/facetimehd.ko" "${WL_DIR}/wl.ko" "${WL_DIR}/.built-ksrc-version"
    cp -f "${WL_DIR}/facetimehd/facetimehd.ko" "${WL_DIR}/facetimehd.ko"
    cp -f "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/wl.ko" "${WL_DIR}/wl.ko"
    printf '%s\n' "$kver" > "${WL_DIR}/.built-ksrc-version"

    if [[ $EUID -eq 0 ]]; then
        stage_for_kernel "$kver" "$base_usr_dir"
    else
        log "Built modules in ${WL_DIR} (run as root to stage into ${EXT_DIR})."
    fi
}

discover_composefs_digests() {
    python3 -c '
import glob, os, re, subprocess

seen = []
def add(d):
    if d and d not in seen and os.path.exists(f"/sysroot/composefs/images/{d}"):
        seen.append(d)

# 1. Check bootc status JSON (staged, booted, rollback)
try:
    out = subprocess.check_output(["bootc", "status", "--format=json"], text=True, stderr=subprocess.DEVNULL)
    for m in re.findall(r"\b[0-9a-f]{64,128}\b", out):
        add(m)
except Exception:
    pass

# 2. Check /run/composefs/staged-deployment if present
if os.path.isfile("/run/composefs/staged-deployment"):
    try:
        data = open("/run/composefs/staged-deployment", "rb").read().decode("latin1")
        for m in re.findall(r"[0-9a-f]{64,128}", data):
            add(m)
    except Exception:
        pass

# 3. Check the 2 newest deployments in /sysroot/state/deploy and /sysroot/composefs/images
for pat in ["/sysroot/state/deploy/*", "/sysroot/composefs/images/*"]:
    paths = sorted(glob.glob(pat), key=lambda p: os.path.getmtime(p), reverse=True)
    for p in paths[:2]:
        add(os.path.basename(p))

for d in seen:
    print(d)
' 2>/dev/null || true
}

if [[ $EUID -eq 0 ]]; then
    strip_lockdown_kargs
fi

declare -A SEEN_KVERS=()

if [[ $# -eq 2 && -f "$2" ]]; then
    build_for_kernel "$1" "$2"
    SEEN_KVERS["$1"]=1
elif [[ $# -ge 1 ]]; then
    for kver in "$@"; do
        kcfg="/usr/lib/modules/${kver}/config"
        [[ -f "$kcfg" ]] || kcfg="${WL_DIR}/config-${kver}"
        build_for_kernel "$kver" "$kcfg"
        SEEN_KVERS["$kver"]=1
    done
else
    RUNNING_KVER="$(uname -r)"
    build_for_kernel "$RUNNING_KVER" "/usr/lib/modules/${RUNNING_KVER}/config"
    SEEN_KVERS["$RUNNING_KVER"]=1

    # Inspect staged/deployed bootc composefs images (Bluefin Dakota)
    if [[ $EUID -eq 0 ]] && command -v bootc >/dev/null 2>&1 && [[ -d /sysroot/composefs/images ]]; then
        while IFS= read -r digest; do
            [[ -n "$digest" ]] || continue
            cfs_mnt="$(mktemp -d /tmp/apple-broadcom-cfs.XXXXXX)"
            ACTIVE_MNTS+=("$cfs_mnt")
            if bootc internals cfs -- --system mount "$digest" "$cfs_mnt" 2>/dev/null; then
                for kcfg in "$cfs_mnt"/usr/lib/modules/*/config; do
                    [[ -f "$kcfg" ]] || continue
                    kver="$(basename "$(dirname "$kcfg")")"
                    if [[ -z "${SEEN_KVERS[$kver]:-}" ]]; then
                        log "Found kernel ${kver} in composefs image ${digest:0:16}..."
                        build_for_kernel "$kver" "$kcfg" "$cfs_mnt/usr"
                        SEEN_KVERS["$kver"]=1
                    fi
                done
                umount "$cfs_mnt" 2>/dev/null || umount -l "$cfs_mnt" 2>/dev/null || true
            fi
            rmdir "$cfs_mnt" 2>/dev/null || true
        done < <(discover_composefs_digests)
    fi

    # Fallback: inspect classic ostree deployments if present
    while IFS= read -r kcfg; do
        [[ -n "$kcfg" ]] || continue
        kver="$(basename "$(dirname "$kcfg")")"
        if [[ -z "${SEEN_KVERS[$kver]:-}" ]]; then
            usr_dir="$(dirname "$(dirname "$(dirname "$kcfg")")")"
            build_for_kernel "$kver" "$kcfg" "$usr_dir"
            SEEN_KVERS["$kver"]=1
        fi
    done < <(find /sysroot/ostree/deploy -path "*/usr/lib/modules/*/config" -type f 2>/dev/null || true)
fi
