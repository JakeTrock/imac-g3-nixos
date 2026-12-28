# Contributing

Test bootloader, kernel, and installer changes in QEMU before running them on hardware.

## Create a test disk

Create a 128 GiB Apple Partition Map image with HFS and HFS+ partitions followed by free space:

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

## Test in QEMU

Serve `artifacts/http` (with `authorized_keys` inside) on `127.0.0.1:18080`, then boot `artifacts/installer-boot.img` as a CD-ROM:

```bash
python3 -m http.server 18080 --bind 127.0.0.1 --directory artifacts/http &

qemu-system-ppc \
  -M mac99,via=pmu -cpu G3 -m 512M -nographic \
  -prom-env "boot-device=cd:,\\\\:tbxi" \
  -drive file=artifacts/mac-ssd.qcow2,format=qcow2,media=disk \
  -drive file=artifacts/installer-boot.img,format=raw,media=cdrom,readonly=on \
  -nic user,model=sungem,hostfwd=tcp:127.0.0.1:12222-:22
```

In another terminal, run the installer over SSH:

```bash
ssh -p 12222 root@127.0.0.1 \
  "/etc/install-dualboot.sh --disk /dev/sda --server http://10.0.2.2:18080 && poweroff"
```

Boot the installed disk from its bootstrap partition (`hd:4` on this test disk) without the CD:

```bash
qemu-system-ppc \
  -M mac99,via=pmu -cpu G3 -m 512M -nographic \
  -prom-env "boot-device=hd:4,\\\\:tbxi" \
  -drive file=artifacts/mac-ssd.qcow2,format=qcow2,media=disk \
  -nic user,model=sungem,hostfwd=tcp:127.0.0.1:12222-:22
```

Compare Open Firmware handles against `0` and `-1`, never `<= 0`. QEMU uses small positive handles; Apple's BootROM uses `0xff8xxxxx` addresses that are negative as signed 32-bit integers.

## Push updates over SSH

Stream a rebuilt system to a running VM or iMac without reinstalling:

```bash
ARCH=aarch64-linux # or x86_64-linux
TOP=$(docker exec imac-nix-builder nix build --no-link --print-out-paths "path:/work#packages.${ARCH}.targetSys")
docker exec imac-nix-builder sh -c "nix-store --export \$(nix-store -qR '$TOP')" \
  | zstd -T0 -3 \
  | ssh root@169.254.73.2 "zstd -dc | nix-store --import >/dev/null && nix-env -p /nix/var/nix/profiles/system --set '$TOP' && '$TOP/bin/switch-to-configuration' switch"
```

## Files

- `flake.nix` — `ppc32` cross-build, Firefox 140 ESR package, and bundle outputs.
- `modules/pmac-boot.c` — Open Firmware bootloader with Mac OS fallback.
- `modules/imac-g3-hardware.nix` — Linux 6.12 kernel config, `zram` swap, and clock sync.
- `modules/desktop-browser.nix` — Xorg, IceWM, audio, and Firefox 140 ESR setup.
- `install/` — Dual-boot installer, netboot server, and HTTP proxy.
- `patches/` — Big-endian fixes for Linux, Firefox, and `xf86-video-r128`.
