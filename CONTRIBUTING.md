# Contributing & QEMU Rehearsals

Before testing bootloader, kernel, or partition changes on physical Open Firmware 3.x hardware, rehearse them in `qemu-system-ppc -M mac99,via=pmu -cpu G3 -m 512M`.

## 1. Create a Synthetic Dual-Boot Apple Partition Map Disk

Inside `imac-nix-builder` (or any Linux host with `parted`, `hfsutils`, `hfsprogs`, and `qemu-img`), create a sparse 128 GiB APM disk containing pre-existing Classic HFS and HFS+ Mac OS partitions followed by trailing `Apple_Free` space:

```bash
docker exec imac-nix-builder sh -c '
  set -eu
  RAW=/tmp/mac-ssd.raw
  truncate -s 128G "$RAW"
  parted -s "$RAW" mklabel mac
  parted -s "$RAW" mkpart "Macintosh_HD" hfs 1MiB 2049MiB
  parted -s "$RAW" mkpart "Mac_OSX" hfs+ 2049MiB 4097MiB
  hformat -f -l "Macintosh HD" "$RAW" 1 >/dev/null
  qemu-img convert -f raw -O qcow2 "$RAW" /work/artifacts/mac-ssd.qcow2
  rm -f "$RAW"
'
```

## 2. Rehearse Live Boot & Dual-Boot Installation in QEMU `mac99`

Serve `artifacts/http` (including `authorized_keys`) on `127.0.0.1:18080`, then boot `artifacts/installer-boot.img` as a virtual CD-ROM:

```bash
python3 -m http.server 18080 --bind 127.0.0.1 --directory artifacts/http &

qemu-system-ppc \
  -M mac99,via=pmu -cpu G3 -m 512M -nographic \
  -prom-env "boot-device=cd:,\\\\:tbxi" \
  -drive file=artifacts/mac-ssd.qcow2,format=qcow2,media=disk \
  -drive file=artifacts/installer-boot.img,format=raw,media=cdrom,readonly=on \
  -nic user,model=sungem,hostfwd=tcp:127.0.0.1:12222-:22
```

From another terminal, run the installer over SSH against QEMU's user-mode gateway (`10.0.2.2:18080`):

```bash
ssh -p 12222 root@127.0.0.1 \
  "/etc/install-dualboot.sh --disk /dev/sda --server http://10.0.2.2:18080 && poweroff"
```

Then cold-boot the installed NixOS `Apple_Bootstrap` partition (`hd:4,\\:tbxi` on the 2-partition synthetic disk above) with no installer media attached:

```bash
qemu-system-ppc \
  -M mac99,via=pmu -cpu G3 -m 512M -nographic \
  -prom-env "boot-device=hd:4,\\\\:tbxi" \
  -drive file=artifacts/mac-ssd.qcow2,format=qcow2,media=disk \
  -nic user,model=sungem,hostfwd=tcp:127.0.0.1:12222-:22
```

*(Note: QEMU's OpenBIOS allocates small positive device-tree `phandle` values, whereas Apple's physical BootROM allocates handles at `0xff8xxxxx`—always avoid signed `<= 0` comparisons on IEEE-1275 handles.)*

## 3. Pushing Incremental NixOS Changes Over SSH

To test configuration or package edits on a running VM or physical iMac without reinstalling:

```bash
ARCH=aarch64-linux # or x86_64-linux
TOP=$(docker exec imac-nix-builder nix build --no-link --print-out-paths "path:/work#packages.${ARCH}.targetSys")
docker exec imac-nix-builder sh -c "nix-store --export \$(nix-store -qR '$TOP')" \
  | zstd -T0 -3 \
  | ssh root@169.254.73.2 "zstd -dc | nix-store --import >/dev/null && nix-env -p /nix/var/nix/profiles/system --set '$TOP' && '$TOP/bin/switch-to-configuration' switch"
```

## 4. Repository Layout

- `flake.nix` — Cross-compilation overlay (`ppc32Overlay`), `-mcpu=750` ThinLTO Firefox 140 ESR build, and `install-bundle` / `release-bundle` outputs.
- `modules/pmac-boot.c` — Freestanding IEEE-1275 ELF32 bootloader with `\grub\fallback.txt` Mac OS recovery.
- `modules/imac-g3-hardware.nix` — Linux 6.12.93 `pmac32` config, global `MemoryDenyWriteExecute=no` drop-in for 32-bit PowerPC BSS-PLT, 512 MiB LZO `zram`, and dual-mode NTP/HTTP clock sync.
- `modules/desktop-browser.nix` — Xorg (`tty7`) + patched `xf86-video-r128` EXA + IceWM + Screamer ALSA + Firefox 140 ESR.
- `patches/` — Kernel `prom_init.c` phandle fix, Firefox 140 big-endian Skia/SWGL/Gecko/SpiderMonkey Nunbox GC & 32-bit Rust atomics patches, and `xf86-video-r128` PowerMac `UseFBDev` DAC LUT + EXA patch.
