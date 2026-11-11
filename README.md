# bluefin-dakota-apple

Standalone **`systemd-sysext` + Automatic Kernel-Update Rebuild** hardware enablement for **Intel Apple MacBooks (`MacBookAir7,1` / `MacBookAir7,2` / `MacBookPro11,x` / `MacBookPro12,1`)** running stock **Project Bluefin Dakota** (`ghcr.io/projectbluefin/dakota`).

No custom container images to maintain or rebase—your machine stays on official `ghcr.io/projectbluefin/dakota:stable` and automatically recompiles the out-of-tree kernel modules locally whenever Dakota updates its kernel.

---

## Hardware Enabled

| Component | PCI / USB ID | Driver | Description |
| :--- | :--- | :--- | :--- |
| **Broadcom 802.11ac Wi-Fi** | `14e4:43a0` / `14e4:43b1` / `14e4:4360` | `wl.ko` (`broadcom-sta` `6.30.223.271`) | Patched for Linux `>= 6.18` & `7.x` `cfg80211_ops` (`struct wireless_dev *`) |
| **Apple 720p FaceTime HD Camera** | `14e4:1570` | `facetimehd.ko` + firmware | PCIe FaceTime HD webcam driver + locally extracted firmware |
| **Apple Internal USB 3.0 SDXC Card Reader** | `05ac:8406` (`SSP3`) | `apple_sdxc.ko` + udev rules | Evaluates `\_SB_.PCI0.XHC1.SPWR(1)` / `SRST(1->0)` & retrains xHCI `PSC3` across S3 suspend/resume |

---

## One-Command Installation

```bash
git clone https://github.com/rsc3/bluefin-dakota-apple.git
cd bluefin-dakota-apple
sudo ./install-sysext.sh
```

### What `install-sysext.sh` Does

1. **Sets up `/var/lib/apple-broadcom`**:
   - Caches the local kernel header tree, `apple_sdxc` source, `facetimehd` source & firmware, `bc`/`pahole` build shims, and patched `broadcom-sta-6.30.223.271` source so future rebuilds work **100% offline**.
2. **Stages `/var/lib/extensions/apple-broadcom` (`systemd-sysext`)**:
   - Builds `wl.ko`, `facetimehd.ko`, and `apple_sdxc.ko` against `/usr/lib/modules/$(uname -r)/config`, merges the system extension into `/usr`, and runs `depmod`.
3. **Configures Automatic Rebuilds on Kernel Updates (`apple-broadcom-stage-update.path` & `apple-broadcom-load.service`)**:
   - Disables kernel lockdown via `/etc/bootc/kargs.d/20-lockdown.toml` (`kargs = []`).
   - Watches `/sysroot/ostree/deploy` and `/boot/loader/entries` (`apple-broadcom-stage-update.path`) to pre-compile and stage modules as soon as a new Bluefin Dakota update is downloaded.
   - On every boot (`ExecStartPre=/var/lib/apple-broadcom/rebuild-modules.sh`), verifies that `wl.ko`, `facetimehd.ko`, and `apple_sdxc.ko` exist for `$(uname -r)` with matching `vermagic` and `struct module` layout (`0x500` size / `0x4a8` `cleanup_module` offset), rebuilding offline if needed, refreshing `systemd-sysext`, and loading the drivers immediately.
