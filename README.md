# bluefin-dakota-apple

Apple MacBook hardware enablement via native **`bootc` container images** for **Project Bluefin**:

1. **2013–2015 Intel MacBooks (`MacBookAir7,1` / `MacBookAir7,2` / `MacBookPro11,x` / `MacBookPro12,1`)** — Custom **Bluefin Dakota** (`ghcr.io/projectbluefin/dakota:stable`, `x86-64-v3`) `bootc` image (`ghcr.io/rsc3/bluefin-dakota-apple:stable`) with pre-compiled Broadcom 802.11ac `wl.ko`, FaceTime HD camera `facetimehd.ko` + firmware, and Apple USB 3.0 SDXC `apple_sdxc.ko`.
2. **Early 2011 MacBook Pro (`MacBookPro8,1` 13" / `MacBookPro8,2` 15" / `MacBookPro8,3` 17")** — Custom **Fedora-based Bluefin** (`ghcr.io/ublue-os/bluefin:stable`, baseline `x86-64` for Sandy Bridge CPUs) `bootc` image + **ready-to-flash Live Installer ISO** with Broadcom BCM4331 Wi-Fi (`wl` + `b43` firmware), `mbpfan`, and dual-GPU / Intel HD 3000-only gmux switching.

> **Why 2011 MacBook Pros use Fedora-based Bluefin instead of Bluefin Dakota:**
> Bluefin Dakota's userspace (`libc`, `systemd`, `gnome-shell`) is compiled for **`x86-64-v3`** (Haswell / 2013+). Early 2011 MacBook Pros have 2nd-gen **Sandy Bridge** CPUs (`x86-64-v2`), which run Fedora-based Bluefin (`x86-64` baseline) natively.

---

## 1. 2013–2015 Intel MacBooks (`Bluefin Dakota` `bootc` Image)

Pre-compiles all out-of-tree Apple kernel modules directly inside a multi-stage `Containerfile` using Dakota's exact bundled GCC toolchain and kernel `.config`, overriding `/usr/lib/bootc/kargs.d/20-lockdown.toml` cleanly inside the image so OS + Wi-Fi + webcam + SDXC update atomically via `bootc upgrade` (`ujust update`).

### Hardware Enabled (2013–2015)

| Component | PCI / USB ID | Driver | Description |
| :--- | :--- | :--- | :--- |
| **Broadcom 802.11ac Wi-Fi** | `14e4:43a0` / `14e4:43b1` / `14e4:4360` | `wl.ko` (`broadcom-sta` `6.30.223.271`) | Compiled against Dakota's exact `linux-X.Y.Z` headers & `.config` |
| **Apple 720p FaceTime HD Camera** | `14e4:1570` | `facetimehd.ko` + firmware | PCIe FaceTime HD webcam driver + extracted sensor/camera firmware |
| **Apple Internal USB 3.0 SDXC Card Reader** | `05ac:8406` (`SSP3`) | `apple_sdxc.ko` + udev rules | Evaluates `\_SB_.PCI0.XHC1.SPWR(1)` / `SRST(1->0)` & retrains xHCI `PSC3` across S3 suspend/resume |

### Switching to the GHCR `bootc` Image (Recommended)

Once `.github/workflows/build-dakota-apple.yml` has published `ghcr.io/rsc3/bluefin-dakota-apple:stable`:

```bash
sudo ./dakota/build-and-switch.sh --remote
sudo systemctl reboot
```

After switching, automatic updates (`uupd.timer`) and `ujust update` (`bootc upgrade`) pull new releases from `ghcr.io/rsc3/bluefin-dakota-apple:stable` with all kernel modules already compiled and verified.

### Building & Switching Locally via Podman

```bash
podman build --format oci -t ghcr.io/rsc3/bluefin-dakota-apple:stable -f dakota/Containerfile .
sudo ./dakota/build-and-switch.sh
sudo systemctl reboot
```

### Post-Install `ujust` Command (2013–2015 MacBooks)

- `ujust apple-hardware-status` — Inspect running kernel, `wl`/`facetimehd`/`apple_sdxc` vermagic, SDXC logs, and NetworkManager devices

---

## 2. Early 2011 MacBook Pro (`MacBookPro8,1` / `8,2` / `8,3`) — Bluefin Image & Live ISO

### Hardware Enabled (Early 2011 MBP)

| Component | PCI / USB ID | Driver / Config | Notes |
| :--- | :--- | :--- | :--- |
| **Broadcom BCM4331 Wi-Fi** | `14e4:4331` | **`wl.ko`** (default) + **`b43` firmware** (`/usr/lib/firmware/b43`) | Compiled against Bluefin's exact kernel using `patches/44-broadcom-wl-fix-linux-6.18-7.2.patch`; switch anytime with `ujust mbp2011-wifi-driver [wl\|b43]` |
| **Dual GPU (15"/17" `8,2` / `8,3`)** | Intel HD 3000 + AMD Radeon HD 6490M/6750M | Custom `iorw`-enabled GRUB + `ujust` helpers | ISO GRUB menu includes both **Default / Dual GPU** and **Intel HD 3000 Only (`outb` gmux switch)**; booting Intel-only automatically persists the config to the installed drive |
| **Thermal / Fans** | Apple SMC (`applesmc`) | **`mbpfan`** (`/etc/mbpfan.conf`, enabled by default) | Keeps dual-GPU 15"/17" models cool (`low=58°C`, `high=75°C`, `max=84°C`) |
| **Webcam** | `05ac:8509` (USB FaceTime HD) | In-kernel `uvcvideo` | Works out of the box (does not use PCIe `facetimehd`) |
| **SDXC Card Reader** | `14e4:16bc` (Broadcom BCM57765) | In-kernel `sdhci_pci` | Optional `ujust mbp2011-sdxc-quirk on` enables `SDHCI_QUIRK2_NO_1_8_V` (`debug_quirks2=4`) if needed for UHS cards |

### Building the Bootable Live ISO Locally (100% Rootless)

```bash
chmod +x mbp2011/build-iso.sh
./mbp2011/build-iso.sh
```

This produces `mbp2011/output/bluefin-mbp2011-stable-x86_64.iso` (hybrid GPT+MBR with `iorw`-enabled `BOOTX64.EFI` for Apple Intel EFI). Flash it to a USB drive:

```bash
sudo dd if=mbp2011/output/bluefin-mbp2011-stable-x86_64.iso of=/dev/sdX bs=4M status=progress oflag=sync
```

### Post-Install `ujust` Commands (Early 2011 MBP)

- `ujust mbp2011-status` — Inspect Wi-Fi, GPUs, `vgaswitcheroo`, and SMC fan speeds
- `ujust mbp2011-wifi-driver wl` / `b43` — Switch between proprietary `wl` and in-kernel `b43`
- `ujust mbp2011-gpu-intel-only` / `mbp2011-gpu-dual` — Toggle permanent Intel HD 3000-only gmux boot
- `ujust mbp2011-sdxc-quirk on` / `off` — Toggle `sdhci debug_quirks2=4` for UHS SDXC cards
- `ujust mbp2011-gtk-renderer auto` / `gl` / `ngl` — Set GTK4 `GSK_RENDERER` if needed

---

## Automatic Updates via GitHub Actions

Push this repository to GitHub to activate:
- `.github/workflows/build-dakota-apple.yml` — Checks daily whether upstream `ghcr.io/projectbluefin/dakota:stable` has updated and automatically builds & publishes `ghcr.io/<owner>/bluefin-dakota-apple:stable` (plus `:YYYYMMDD` version tags).
- `.github/workflows/build-mbp2011.yml` — Rebuilds and publishes `ghcr.io/<owner>/bluefin-mbp2011:stable` weekly (and builds release ISOs via manual workflow dispatch).
