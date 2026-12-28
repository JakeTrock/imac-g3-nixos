# NixOS for the iMac DV

NixOS 25.11 and Firefox 140 ESR for 32-bit New World PowerPC Macs, tested on a 400 MHz iMac G3 DV with 512 MB of RAM. A small Open Firmware loader boots Linux 6.12 from an HFS bootstrap partition and falls back to Mac OS if a boot file is missing. Local patches fix big-endian crashes and color bugs in Linux, Firefox, and the ATI Rage 128 X11 driver. The live installer runs in RAM from Ethernet, USB, or CD-R and keeps existing Mac OS 9 and Mac OS X partitions intact.

<p>
  <img src="assets/imac-g3-firefox.jpg" width="440" alt="NixOS 25.11 and Firefox 140 ESR on a Blueberry iMac G3 DV" />
</p>

## Build

Download prebuilt files from [Releases](../../releases):

```bash
mkdir -p artifacts/netboot artifacts/http
gh release download v25.11-g3.1 --dir artifacts
(cd artifacts && shasum -a 256 -c SHA256SUMS)
mv artifacts/{pmac-boot.elf,grub.elf,vmlinux,initrd,cmdline.txt,grub.cfg} artifacts/netboot/
mv artifacts/{live-store.squashfs,target-store.tar.zst,registration,toplevel} artifacts/http/
gzip -dc artifacts/installer-boot.img.gz > artifacts/installer-boot.img
```

Or build from source with Docker on Apple Silicon or `x86_64` Linux (give Docker at least 12 GiB of RAM and swap):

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

### Boot the installer

Connect the iMac to your computer over Ethernet, copy in your SSH key, and start both servers (replace sample interface `en10` with yours):

```bash
cp ~/.ssh/id_ed25519.pub artifacts/http/authorized_keys

mkdir -p tftp/grub
cp artifacts/netboot/{pmac-boot.elf,grub.elf,vmlinux,initrd} tftp/
printf '%s imac.ip=169.254.73.2/16 imac.liveurl=http://169.254.73.1:18080/live-store.squashfs\n' \
  "$(cat artifacts/netboot/cmdline.txt)" > tftp/grub/cmdline.txt
cp tftp/{vmlinux,initrd} tftp/grub/

# Terminal 1
python3 -m http.server 18080 --bind 0.0.0.0 --directory artifacts/http

# Terminal 2
sudo IMAC_IFACE=en10 IMAC_TFTP_ROOT="$PWD/tftp" ./install/netboot-server.py
```

Hold **Cmd + Option + O + F** at power-on, then boot over Ethernet in Open Firmware:

```forth
boot enet:169.254.73.1,pmac-boot.elf,169.254.73.2
```

For USB or CD-R instead, write `artifacts/installer-boot.img` to the disk, copy `authorized_keys` to `:grub:authorized_keys` on its HFS partition, and hold **Option** at the chime.

### Install to disk

SSH in, check for at least 4 GiB of free space (`Apple_Free`) after your Mac OS partitions, and run the installer:

```bash
ssh root@169.254.73.2
parted -s /dev/sda unit MiB print free
/etc/install-dualboot.sh --disk /dev/sda --server http://169.254.73.1:18080
```

Set the bootstrap partition as the default boot disk in Open Firmware (replace sample `9` with `BOOT_PART_NUM` from the installer output), or hold **Option** at the chime to pick an OS:

```forth
setenv boot-device hd:9,\\:tbxi
reset-all
```

When wired directly to your computer instead of a router, run `python3 ./install/http-proxy.py` on your computer for internet and clock sync.

See [CONTRIBUTING.md](CONTRIBUTING.md) for QEMU testing and file notes.
