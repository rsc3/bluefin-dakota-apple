#!/usr/bin/env bash
set -euo pipefail

WL_DIR="${WL_DIR:-/home/cox/wl}"
export PATH="${WL_DIR}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/home/linuxbrew/.linuxbrew/bin"

KSRC_DIR="${WL_DIR}/linux-7.2.2"
EXT_DIR="/var/lib/extensions/apple-broadcom"
FORCE_REBUILD=0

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
    # Ensure .gnu.linkonce.this_module matches CONFIG_DEBUG_INFO_BTF_MODULES=y struct module size (000500)
    readelf -S -W "$mod" 2>/dev/null | grep -q "\.gnu\.linkonce\.this_module.*000500" || return 1
    # Ensure cleanup_module relocation offset matches 7.3+ struct module layout (04a8, without char *args)
    if [[ "$(echo "$kver" | cut -d. -f1)" -ge 7 && "$(echo "$kver" | cut -d. -f2)" -ge 3 ]]; then
        readelf -r -W "$mod" 2>/dev/null | grep -q "00000000000004a8.*cleanup_module" || return 1
    fi
}

check_modules_staged() {
    local kver="$1"
    local mod_base="${EXT_DIR}/usr/lib/modules/${kver}/kernel/drivers"
    local m1="${mod_base}/net/wireless/broadcom/wl.ko"
    local m2="${mod_base}/media/pci/facetimehd/facetimehd.ko"
    local m3="${mod_base}/misc/apple_sdxc.ko"

    check_module_valid "$m1" "$kver" && \
    check_module_valid "$m2" "$kver" && \
    check_module_valid "$m3" "$kver"
}

check_modules_compiled_in_wldir() {
    local kver="$1"
    local m1="${WL_DIR}/broadcom-sta-6.30.223.271/amd64/wl.ko"
    local m2="${WL_DIR}/facetimehd/facetimehd.ko"
    local m3="${WL_DIR}/apple-sdxc/apple_sdxc.ko"

    check_module_valid "$m1" "$kver" && \
    check_module_valid "$m2" "$kver" && \
    check_module_valid "$m3" "$kver"
}

ensure_kernel_source() {
    local maj="$1"
    local min="$2"
    local sub="$3"

    # Prefer a matching linux-X.Y tree if it actually contains a Makefile
    if [[ -f "${WL_DIR}/linux-${maj}.${min}/Makefile" ]]; then
        KSRC_DIR="${WL_DIR}/linux-${maj}.${min}"
        return 0
    fi

    # Always use the local linux-7.2.2 kernel source tree offline
    # (works across 7.x releases without requiring network access at boot)
    if [[ -f "${WL_DIR}/linux-7.2.2/Makefile" ]]; then
        KSRC_DIR="${WL_DIR}/linux-7.2.2"
        return 0
    fi

    # Fallback: find any linux-* directory with a Makefile in WL_DIR
    local existing_ksrc
    existing_ksrc="$(find "${WL_DIR}" -maxdepth 2 -name Makefile -path "${WL_DIR}/linux-*/Makefile" 2>/dev/null | head -n 1 || true)"
    if [[ -n "$existing_ksrc" ]]; then
        KSRC_DIR="$(dirname "$existing_ksrc")"
        return 0
    fi

    # Only attempt download if no local kernel tree exists at all
    local tmp_dir="${WL_DIR}/.ksrc-download-$$"
    mkdir -p "$tmp_dir"
    local ktar_url="https://cdn.kernel.org/pub/linux/kernel/v${maj}.x/linux-${maj}.${min}.${sub}.tar.xz"
    if ! curl -fsSLI "$ktar_url" >/dev/null 2>&1; then
        ktar_url="https://cdn.kernel.org/pub/linux/kernel/v${maj}.x/linux-${maj}.${min}.tar.xz"
    fi
    log "Downloading Linux ${maj}.${min} kernel tree from ${ktar_url}..."
    if curl -fsSL "$ktar_url" | tar -xJ --strip-components=1 -C "$tmp_dir"; then
        rm -rf "${WL_DIR}/linux-${maj}.${min}"
        mv "$tmp_dir" "${WL_DIR}/linux-${maj}.${min}"
        KSRC_DIR="${WL_DIR}/linux-${maj}.${min}"
    else
        rm -rf "$tmp_dir"
        log "ERROR: Failed to download kernel tree and no local tree found in ${WL_DIR}."
        return 1
    fi
}

build_for_kernel() {
    local kver="$1"
    local kconfig="$2"

    if [[ "$FORCE_REBUILD" -eq 0 ]] && check_modules_staged "$kver"; then
        log "Modules for kernel ${kver} are already built and staged."
        return 0
    fi

    if [[ "$FORCE_REBUILD" -eq 0 ]] && check_modules_compiled_in_wldir "$kver"; then
        log "Modules for kernel ${kver} are already compiled in ${WL_DIR}."
        if [[ $EUID -eq 0 ]]; then
            stage_for_kernel "$kver"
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

    # Ensure struct module in 7.2 tree matches 7.3+ (where char *args was removed)
    python3 -c '
import sys
p = sys.argv[1] + "/include/linux/module.h"
s = open(p).read()
target = "\t/* The command line arguments (may be mangled).  People like\n\t   keeping pointers to this stuff */\n\tchar *args;\n"
replacement = "#if LINUX_VERSION_CODE < KERNEL_VERSION(7, 3, 0)\n" + target + "#endif\n"
if target in s and "#if LINUX_VERSION_CODE < KERNEL_VERSION(7, 3, 0)" not in s:
    s = s.replace(target, replacement, 1)
    if "#include <linux/version.h>" not in s:
        s = "#include <linux/version.h>\n" + s
    open(p, "w").write(s)
' "${KSRC_DIR}"

    cp -f "$kconfig" "${KSRC_DIR}/.config"
    cp -f "$kconfig" "${WL_DIR}/config-${kver}"

    log "Preparing kernel tree (${KSRC_DIR}) for ${kver}..."
    make -C "${KSRC_DIR}" olddefconfig modules_prepare

    log "Building apple_sdxc.ko..."
    rm -f "${WL_DIR}/apple-sdxc/"*.o "${WL_DIR}/apple-sdxc/".*.o "${WL_DIR}/apple-sdxc/"*.ko "${WL_DIR}/apple-sdxc/"*.mod* "${WL_DIR}/apple-sdxc/".*.cmd
    KBUILD_MODPOST_WARN=1 make -j"$(nproc)" -C "${KSRC_DIR}" M="${WL_DIR}/apple-sdxc" modules

    log "Building facetimehd.ko..."
    rm -f "${WL_DIR}/facetimehd/"*.o "${WL_DIR}/facetimehd/".*.o "${WL_DIR}/facetimehd/"*.ko "${WL_DIR}/facetimehd/"*.mod* "${WL_DIR}/facetimehd/".*.cmd
    KBUILD_MODPOST_WARN=1 make -j"$(nproc)" -C "${KSRC_DIR}" M="${WL_DIR}/facetimehd" modules

    log "Building wl.ko..."
    rm -f "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/"*.o \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/".*.o \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/"*.ko \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/"*.mod* \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/".*.cmd \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/src/shared/"*.o \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/src/shared/".*.cmd \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/src/wl/sys/"*.o \
          "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/src/wl/sys/".*.cmd
    KBUILD_MODPOST_WARN=1 make -j"$(nproc)" -C "${KSRC_DIR}" M="${WL_DIR}/broadcom-sta-6.30.223.271/amd64" modules

    cp -f "${WL_DIR}/facetimehd/facetimehd.ko" "${WL_DIR}/facetimehd.ko"
    cp -f "${WL_DIR}/broadcom-sta-6.30.223.271/amd64/wl.ko" "${WL_DIR}/wl.ko"

    if [[ $EUID -eq 0 ]]; then
        stage_for_kernel "$kver"
    else
        log "Built modules in ${WL_DIR} (run as root to stage into ${EXT_DIR})."
    fi
}

stage_for_kernel() {
    local kver="$1"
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

    if [[ "$kver" == "$(uname -r)" ]]; then
        systemd-sysext refresh --always-refresh=yes
        depmod -a -o "${EXT_DIR}/usr" "${kver}"
        systemd-sysext refresh --always-refresh=yes
    elif [[ -d "/usr/lib/modules/${kver}" ]]; then
        depmod -a -o "${EXT_DIR}/usr" "${kver}" || true
    fi

    log "Successfully staged modules for kernel ${kver}."
}

if [[ $EUID -eq 0 ]]; then
    strip_lockdown_kargs
fi

declare -A SEEN_KVERS=()

if [[ $# -ge 1 ]]; then
    for kver in "$@"; do
        kcfg="/usr/lib/modules/${kver}/config"
        build_for_kernel "$kver" "$kcfg"
        SEEN_KVERS["$kver"]=1
    done
else
    RUNNING_KVER="$(uname -r)"
    build_for_kernel "$RUNNING_KVER" "/usr/lib/modules/${RUNNING_KVER}/config"
    SEEN_KVERS["$RUNNING_KVER"]=1

    while IFS= read -r kcfg; do
        [[ -n "$kcfg" ]] || continue
        kver="$(basename "$(dirname "$kcfg")")"
        if [[ -z "${SEEN_KVERS[$kver]:-}" ]]; then
            build_for_kernel "$kver" "$kcfg"
            SEEN_KVERS["$kver"]=1
        fi
    done < <(find /sysroot/ostree/deploy -path "*/usr/lib/modules/*/config" -type f 2>/dev/null || true)
fi
