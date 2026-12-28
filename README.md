# imac-g3-nixos

Reproducible **NixOS 25.11 (`powerpc-unknown-linux-gnu`, Linux 6.12.93)** + **Firefox 140.12.0esr** port, QEMU `mac99` rehearsal harness, and non-destructive Apple Partition Map dual-boot installer for New World PowerPC Macs (built and hardware-verified on a 2000 400 MHz slot-loading **iMac G3 DV `PowerMac2,1`**, 512 MB PC100 SDRAM, 8 MB ATI Rage 128 RL AGP, Apple Screamer audio).

## What Is Included

| Path | Purpose |
| --- | --- |
| `flake.nix` / `flake.lock` | Pin of `nixos-25.11` cross-compiling `powerpc-unknown-linux-gnu` from `aarch64-linux` (Apple Silicon Docker) or `x86_64-linux`, including `-mcpu=750` ThinLTO Firefox 140 ESR |
| `modules/pmac-boot.c` | 11 KB freestanding IEEE-1275 Open Firmware ELF32 loader blessed as `tbxi` on HFS `Apple_Bootstrap`; automatically falls back to Mac OS (`\grub\fallback.txt`) if any Linux boot file is missing |
| `modules/imac-g3-hardware.nix` | `pmac32` Linux 6.12.93 config (`aty128fb`, `pata_macio`, `sungem`/`bmac`, `snd-powermac`), global `MemoryDenyWriteExecute=no` for ppc32 BSS-PLT, 512 MiB LZO `zram`, dual-mode NTP + HTTP `/__time` RTC sync, and dynamic SSH key bootstrap |
| `modules/desktop-browser.nix` | Xorg on `tty7` with patched ATI Rage 128 EXA 2D acceleration + 64-bit G3 FPU uploads, IceWM, Screamer ALSA mixer init, 2 GiB backing swapfile, and Firefox 140 ESR |
| `modules/apple-bootstrap.nix` | Formats and `tbxi`-blesses the 128 MiB HFS `Apple_Bootstrap` partition on every `switch-to-configuration` |
| `modules/live-installer.nix` | 512 MB-RAM-safe Stage 1 network/USB/CD live installer (`23 MB vmlinux` + `10 MB initrd` + HTTP/local `live-store.squashfs`) |
| `patches/ppc32-prom-bootargs-phandle.patch` | Fixes Linux 6.12 signed `(long)prom.chosen > 0` bug on Apple BootROM (`0xff8xxxxx` phandles) that caused `DEFAULT CATCH!, code=300` |
| `patches/firefox-140-bigendian-skia-swgl.patch` | Fixes 32-bit big-endian Gecko `FrameProperties::ReinterpretHelper`, SpiderMonkey `NativeObject::addressOfFixedSlotPrivatePtr` Nunbox offset, Skia X11 ARGB/BGRA byte order, WebRender SWGL swizzles, and PowerPC SVR4 `xptcall` |
| `patches/firefox-140-ppc32-rust-atomics.patch` | Replaces 64-bit hardware atomics (`AtomicU64`) in WebRender / `wgpu` crates for 32-bit PowerPC |
| `patches/xf86-video-r128-ppc32-novbios-fbdev.patch` | Skips x86 VBIOS probe on PowerMac, initializes the 256-entry `DIRECTCOLOR` hardware DAC LUT under `UseFBDev`, and enables Rage 128 EXA 2D blits (43× fills, 17.5× scrolls) |
| `harness/` | `setup-builder.sh`, `fetch-artifacts.sh`, `e2e-qemu-sweep.sh`, `netboot-server.py`, `install-dualboot.sh`, `http-proxy.py`, `deploy-live.sh` |

## Hardware Compatibility

- **Tested on hardware:** Slot-loading iMac G3 DV / Indigo / Graphite / Snow (`PowerMac2,1` / `PowerMac4,1`, Open Firmware 3.x, 350–700 MHz PowerPC 750 / 750CXe, ATI Rage 128 VR/Pro/Ultra, `sungem` or `bmac` Ethernet, 256 MB–1 GB PC100 SDRAM; 512 MB+ recommended for Firefox 140 ESR).
- **Other New World PowerMacs:** Power Mac G3 (Blue & White), Power Mac G4 (PCI/AGP), Cube, and iBook G3 with ATI Rage 128 work with the same kernel and Xorg driver (for Radeon GPUs, switch `Driver "r128"` to `"fbdev"` or `"radeon"` in `modules/desktop-browser.nix`).
- **Original 1999 AirPort card note:** The Lucent/Agere Hermes I card (`mac-io/radio@30000`) lacks AES hardware for WPA2-CCMP; use wired Ethernet, a pocket Ethernet-to-Wi-Fi bridge, or a `mac80211` USB nano adapter.

---

## Path A: Quickstart Using Prebuilt Release Artifacts (No Cross-Compile)

The [Releases](../../releases) page ships prebuilt `powerpc-unknown-linux-gnu` artifacts with **zero baked-in SSH keys**. Your own `harness/ssh/id_ed25519.pub` is injected automatically at boot (`imac.liveurl=` / `:grub:authorized_keys`) and persisted to `/root/.ssh/authorized_keys` during installation.

### 1. Download & verify prebuilt artifacts

```bash
./harness/fetch-artifacts.sh v25.11-g3.1
```

This generates a local SSH keypair at `harness/ssh/id_ed25519` (if not already present), verifies `SHA256SUMS`, unpacks the boot/HTTP bundle into `harness/run/bundle/`, and stages your public key at `harness/run/bundle/http/authorized_keys`.

### 2. Rehearse in QEMU (`mac99`, 512 MB RAM)

Requires `qemu-system-ppc` (e.g. `brew install qemu`) and Docker (used once to format a synthetic HFS/HFS+ Mac OS test disk):

```bash
./harness/setup-builder.sh
./harness/e2e-qemu-sweep.sh --prebuilt
```

### 3. Boot & Dual-Boot Install on a Physical iMac G3 (Direct Ethernet, Zero CD/DVD)

1. Connect an Ethernet cable directly between your host computer and the iMac G3 (auto-MDIX on any modern Mac/USB-Ethernet adapter handles straight-through cables).
2. Identify your Ethernet interface (e.g. `en10` on macOS or `eth0` on Linux) and prepare the TFTP + HTTP directories:
   ```bash
   BUNDLE="$PWD/harness/run/bundle"
   mkdir -p harness/run/physical/tftp
   cp "$BUNDLE"/netboot/{pmac-boot.elf,grub.elf,vmlinux,initrd} harness/run/physical/tftp/
   printf '%s imac.ip=169.254.73.2/16 imac.liveurl=http://169.254.73.1:18080/live-store.squashfs\n' \
     "$(cat "$BUNDLE/netboot/cmdline.txt")" > harness/run/physical/tftp/cmdline.txt
   mkdir -p harness/run/physical/tftp/grub
   cp harness/run/physical/tftp/{cmdline.txt,vmlinux,initrd} harness/run/physical/tftp/grub/
   ```
3. Start the HTTP artifact server and BOOTP+TFTP server on your host:
   ```bash
   # Terminal 1: serve live-store.squashfs, target-store.tar.zst, and your authorized_keys
   python3 -m http.server 18080 --bind 0.0.0.0 --directory "$BUNDLE/http"

   # Terminal 2: answer Open Firmware BOOTP + TFTP on 169.254.73.1 -> 169.254.73.2
   sudo IMAC_IFACE=en10 ./harness/netboot-server.py
   ```
4. Power on the iMac G3 while holding **Cmd + Option + O + F** to enter Open Firmware (`0 >`), then netboot the live installer:
   ```forth
   boot enet:169.254.73.1,pmac-boot.elf,169.254.73.2
   ```
5. Once NixOS Stage 2 finishes booting (~45s), SSH into the live installer and inspect your Apple Partition Map:
   ```bash
   ssh -i harness/ssh/id_ed25519 root@169.254.73.2
   parted -s /dev/sda unit MiB print free
   ```
   Back up your NVRAM and APM header before touching partitions, then install into trailing `Apple_Free` space (>= 4 GiB free; preserves existing Mac OS 9 / OS X partitions intact):
   ```bash
   /etc/install-dualboot.sh --disk /dev/sda --server http://169.254.73.1:18080
   ```
   *(To replace a specific scratch partition instead of using trailing free space, pass `--replace-part <N> --boot-sectors <STARTs:ENDs>`.)*
6. Bless the new `Apple_Bootstrap` partition in Open Firmware (replace `9` with the `BOOT_PART_NUM` printed by `install-dualboot.sh`) or hold **Option** at chime to pick between NixOS, Mac OS X, and Mac OS 9:
   ```forth
   setenv boot-device hd:9,\\:tbxi
   reset-all
   ```

*(USB / CD alternative: `dd` `harness/run/bundle/installer-boot.img` onto a USB flash drive or burn it to CD-R; drop your `authorized_keys` into `:grub:authorized_keys` on the HFS partition if installing offline.)*

### 4. Optional Host HTTP/HTTPS + Time Proxy (Direct Ethernet Cable)

If the iMac is plugged into a normal LAN router, DHCP, DNS, NTP, and HTTPS work directly. If it is tethered directly to your Mac/PC via link-local Ethernet (`169.254.73.2`), run the zero-sudo proxy on your host so Firefox ESR and `imac-clock-sync` reach the internet automatically:

```bash
python3 ./harness/http-proxy.py
```

---

## Path B: Cross-Build Everything from Source (`flake.nix`)

Works on **Apple Silicon macOS / ARM64 Linux (`aarch64-linux`)** and **x86_64 Linux / WSL2 / Intel macOS (`x86_64-linux`)** via Docker. Expect ~45–90 minutes on a cold Nix store (Linux 6.12.93 + GTK3 + Xorg + Firefox 140.12.0esr cross-compile) and <30 seconds for incremental rebuilds.

```bash
# 1. Generate harness/ssh/id_ed25519 and start the imac-nix-builder container + /nix volume + swap
./harness/setup-builder.sh

# 2. Build the full netboot + USB/CD + target SSD bundle (use x86_64-linux on x86 hosts)
docker exec imac-nix-builder nix build -L "path:/work#packages.aarch64-linux.harness-bundle"

# 3. Run the 4-phase automated QEMU mac99 dual-boot verification sweep
./harness/e2e-qemu-sweep.sh

# 4. Push live NixOS configuration changes over SSH to a running iMac G3
./harness/deploy-live.sh root@169.254.73.2
```

### Common Customizations

Edit `flake.nix` or add a module inside `mkImacSystem`:

- `imac.desktop.user` — unprivileged X11/Firefox desktop user (default `"nixos"`).
- `imac.desktop.startupUrl` — initial URL opened by Firefox ESR (default `"https://www.webhamster.com/"`, or write a URL to `~/.startup-url` at runtime).
- `imac.sshAuthorizedKeys` — list of root SSH public keys (defaults to `harness/ssh/id_ed25519.pub` when building via `path:/work#...`).

## Recovery Cheat Sheet

- **Boot picker:** Hold **Option (`Alt`)** immediately after the startup chime to choose NixOS, Mac OS X, or Mac OS 9 graphically.
- **Open Firmware prompt:** Hold **Cmd + Option + O + F** at chime (`setenv boot-device hd:<MACOS_PART>,\\:tbxi` then `mac-boot` to return Mac OS as default).
- **Reset PRAM:** Hold **Cmd + Option + P + R** through two chimes.
