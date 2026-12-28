# nixos for the iMac DV

This repository cross-compiles and installs NixOS 25.11 (`powerpc-unknown-linux-gnu`, Linux 6.12.93) with Firefox 140 ESR, IceWM, and ATI Rage 128 EXA 2D acceleration on New World 32-bit PowerPC Macs such as the 400 MHz slot-loading iMac G3 DV (`PowerMac2,1`). It ships a freestanding 11 KB IEEE-1275 Open Firmware bootloader (`modules/pmac-boot.c`) that loads Linux directly from a 128 MiB HFS `Apple_Bootstrap` partition and automatically falls back to Mac OS if any boot file is missing. Included patches fix 32-bit big-endian bugs across Linux `prom_init.c`, Gecko layout, SpiderMonkey's Nunbox garbage collector, Skia/SWGL X11 byte order, and the `xf86-video-r128` hardware DAC palette while tuning `libxul.so` (`-mcpu=750`, ThinLTO) and LZO `zram` for 512 MB of PC100 SDRAM. The live installer boots into RAM over Open Firmware Ethernet, USB, or CD-R and installs alongside existing Mac OS 9 and Mac OS X partitions without overwriting them.

<p>
  <img src="assets/imac-g3-firefox.jpg" width="440" alt="NixOS 25.11 and Firefox 140.12.0esr running on a 400 MHz Blueberry iMac G3 DV" />
</p>

## Build

Either download the prebuilt `ppc32` artifacts from [Releases](../../releases) (skipping compilation):

```bash
mkdir -p artifacts/netboot artifacts/http
gh release download v25.11-g3.1 --dir artifacts
(cd artifacts && shasum -a 256 -c SHA256SUMS)
mv artifacts/{pmac-boot.elf,grub.elf,vmlinux,initrd,cmdline.txt,grub.cfg} artifacts/netboot/
mv artifacts/{live-store.squashfs,target-store.tar.zst,registration,toplevel} artifacts/http/
gzip -dc artifacts/installer-boot.img.gz > artifacts/installer-boot.img
```

Or cross-build everything from source on Apple Silicon (`aarch64-linux`) or `x86_64-linux` via Docker (~60 min cold build; allocate >=12 GiB container RAM+swap for Firefox ThinLTO):

```bash
cp ~/.ssh/id_ed25519.pub ./ssh_authorized_keys

docker volume create imac-nix-store
docker run -d --privileged --name imac-nix-builder \
  -v imac-nix-store:/nix -v "$PWD:/work" -w /work \
  nixos/nix:latest sleep infinity

docker exec imac-nix-builder sh -c '
  printf "experimental-features = nix-command flakes\nsandbox = false\n" >> /etc/nix/nix.conf
  ARCH=$(uname -m | sed "s/arm64/aarch64/")-linux
  OUT=$(nix build --no-link --print-out-paths -L "path:/work#packages.${ARCH}.install-bundle")
  mkdir -p /work/artifacts && cp -rL "$OUT"/* /work/artifacts/ && chmod -R u+w /work/artifacts
'
```

## Install

### 1. Boot the Live Installer (Direct Ethernet, No CD/DVD Required)

Connect an Ethernet cable between your host machine (`en10` / `eth0`) and the iMac G3, stage your SSH public key, and serve BOOTP/TFTP + HTTP:

```bash
cp ~/.ssh/id_ed25519.pub artifacts/http/authorized_keys

mkdir -p tftp/grub
cp artifacts/netboot/{pmac-boot.elf,grub.elf,vmlinux,initrd} tftp/
printf '%s imac.ip=169.254.73.2/16 imac.liveurl=http://169.254.73.1:18080/live-store.squashfs\n' \
  "$(cat artifacts/netboot/cmdline.txt)" > tftp/grub/cmdline.txt
cp tftp/{vmlinux,initrd} tftp/grub/

# Terminal 1: HTTP store server
python3 -m http.server 18080 --bind 0.0.0.0 --directory artifacts/http

# Terminal 2: Open Firmware BOOTP + TFTP server (replace en10 with your Ethernet interface)
sudo IMAC_IFACE=en10 IMAC_TFTP_ROOT="$PWD/tftp" ./install/netboot-server.py
```

Power on the iMac G3 holding **Cmd + Option + O + F** and boot the live installer from Open Firmware:

```forth
boot enet:169.254.73.1,pmac-boot.elf,169.254.73.2
```

*(USB / CD-R alternative: write `artifacts/installer-boot.img` to a USB drive or CD-R and copy your `authorized_keys` into `:grub:authorized_keys` on its HFS partition, then hold **Option** at the startup chime.)*

### 2. Partition & Install Dual-Boot NixOS

Once NixOS Stage 2 comes up (~45s), SSH in, verify free Apple Partition Map space (`>= 4 GiB` `Apple_Free` after your Mac OS partitions), and run the installer:

```bash
ssh root@169.254.73.2
parted -s /dev/sda unit MiB print free
/etc/install-dualboot.sh --disk /dev/sda --server http://169.254.73.1:18080
```

Bless the newly created `Apple_Bootstrap` partition (`BOOT_PART_NUM` printed by the installer, e.g. `9`) in Open Firmware—or hold **Option** at chime to switch between NixOS, Mac OS X, and Mac OS 9:

```forth
setenv boot-device hd:9,\\:tbxi
reset-all
```

If the iMac stays tethered directly to your host computer over Ethernet rather than a LAN router, run `python3 ./install/http-proxy.py` on the host so Firefox ESR and `imac-clock-sync` reach the internet over `169.254.73.1:8888`.

---

See [CONTRIBUTING.md](CONTRIBUTING.md) for QEMU `mac99` virtualized rehearsals, live SSH store streaming, and patch notes.
