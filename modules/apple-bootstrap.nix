{ config, lib, pkgs, ... }:

let
  installAppleBootstrap = pkgs.writeShellScript "install-apple-bootstrap" ''
    set -euo pipefail
    export PATH="${lib.makeBinPath (with pkgs; [ coreutils gnugrep gnused gawk parted util-linux hfsutils ])}:$PATH"

    TOPLEVEL="$1"
    ROOT_PREFIX="''${NIXOS_INSTALL_ROOT:-}"

    if [ -z "''${APPLE_BOOTSTRAP_DEV:-}" ]; then
      ROOT_DEV=$(findmnt -n -o SOURCE "''${ROOT_PREFIX:-/}" || true)
      if [ -z "$ROOT_DEV" ] || [ ! -b "$ROOT_DEV" ]; then
        ROOT_DEV=$(blkid -L nixos || true)
      fi
      DISK="/dev/$(lsblk -no PKNAME "$ROOT_DEV" | head -n1)"
      if [ "$DISK" = "/dev/" ]; then
        DISK="/dev/sda"
      fi
      BOOT_PART_NUM=$(parted -m -s "$DISK" print | awk -F: '$7 ~ /boot/ {print $1; exit}')
      if [ -z "$BOOT_PART_NUM" ]; then
        echo "ERROR: Could not find Apple_Bootstrap partition (flag 'boot') on $DISK" >&2
        exit 1
      fi
      APPLE_BOOTSTRAP_DEV="''${DISK}''${BOOT_PART_NUM}"
    else
      DISK=$(echo "$APPLE_BOOTSTRAP_DEV" | sed -E 's/[0-9]+$//')
      BOOT_PART_NUM=$(echo "$APPLE_BOOTSTRAP_DEV" | grep -oE '[0-9]+$')
    fi

    # Detect preserved Mac OS partition on the same APM disk for dual-boot metadata
    MACOS_PART_NUM=$(parted -m -s "$DISK" print | awk -F: 'NR>2 && $7 !~ /boot/ && ($5 ~ /hfs/ || $6 ~ /Mac|Apple_HFS|OS/) {print $1; exit}' || true)

    TMPDIR=$(mktemp -d)
    export HOME="$TMPDIR"
    trap 'humount >/dev/null 2>&1 || true; rm -rf "$TMPDIR"' EXIT

    KPARAMS=$(cat "$TOPLEVEL/kernel-params")
    LOGHOST_ARG=""
    for arg in $(cat /proc/cmdline 2>/dev/null || true); do
      case "$arg" in
        imac.loghost=*) LOGHOST_ARG="$arg" ;;
      esac
    done
    if [ -n "''${IMAC_LOGHOST:-}" ]; then
      LOGHOST_ARG="imac.loghost=''${IMAC_LOGHOST}"
    fi

    cat > "$TMPDIR/BootX" <<EOF
<CHRP-BOOT>
<COMPATIBLE>MacRISC MacRISC3 MacRISC4</COMPATIBLE>
<DESCRIPTION>NixOS PowerPC Dual-Boot</DESCRIPTION>
<BOOT-SCRIPT>
cr ." NixOS Apple_Bootstrap (hd:''${BOOT_PART_NUM})" cr
boot hd:''${BOOT_PART_NUM},\grub\pmac-boot.elf
</BOOT-SCRIPT>
</CHRP-BOOT>
EOF

    printf '%s\n' "init=$TOPLEVEL/init $KPARAMS console=tty0 $LOGHOST_ARG" > "$TMPDIR/cmdline.txt"

    cat > "$TMPDIR/grub.cfg" <<EOF
set timeout=2
set default=0

menuentry "NixOS PowerPC ($TOPLEVEL)" {
  echo "Loading NixOS Linux kernel (powerpc-linux)..."
  linux (\$root)/grub/vmlinux init=$TOPLEVEL/init $KPARAMS console=tty0 $LOGHOST_ARG
  echo "Loading NixOS initrd..."
  initrd (\$root)/grub/initrd
}
EOF

    if [ -n "$MACOS_PART_NUM" ]; then
      printf 'boot hd:%s,\\:tbxi\n' "$MACOS_PART_NUM" > "$TMPDIR/fallback.txt"
      cat >> "$TMPDIR/grub.cfg" <<EOF

menuentry "Mac OS (Dual-Boot on hd:''${MACOS_PART_NUM} - return to Open Firmware)" {
  exit
}
EOF
    fi

    # Check if there is a previous NixOS generation to keep as rollback
    PREV_TARGET=""
    PROFILE_DIR="''${ROOT_PREFIX}/nix/var/nix/profiles"
    if [ -d "$PROFILE_DIR" ]; then
      for link in $(ls -1dt "$PROFILE_DIR"/system-*-link 2>/dev/null || true); do
        RESOLVED=$(readlink -f "$link" || true)
        if [ -n "$RESOLVED" ] && [ "$RESOLVED" != "$TOPLEVEL" ] && [ -f "$RESOLVED/kernel" ]; then
          PREV_TARGET="$RESOLVED"
          break
        fi
      done
    fi

    if [ -n "$PREV_TARGET" ]; then
      PREV_KPARAMS=$(cat "$PREV_TARGET/kernel-params")
      cat >> "$TMPDIR/grub.cfg" <<EOF

menuentry "NixOS PowerPC Rollback ($PREV_TARGET)" {
  linux (\$root)/grub/vmlinux-prev init=$PREV_TARGET/init $PREV_KPARAMS $LOGHOST_ARG
  initrd (\$root)/grub/initrd-prev
}
EOF
    fi

    echo "Formatting & blessing Apple_Bootstrap on $APPLE_BOOTSTRAP_DEV (hd:''${BOOT_PART_NUM}, Mac OS: ''${MACOS_PART_NUM:-none})..."
    hformat -f -l "NixOS_Boot" "$APPLE_BOOTSTRAP_DEV" >/dev/null
    hmount "$APPLE_BOOTSTRAP_DEV" >/dev/null

    hmkdir ":System"
    hmkdir ":System:Library"
    hmkdir ":System:Library:CoreServices"
    hmkdir ":grub"

    hcopy -r "$TMPDIR/BootX" ":System:Library:CoreServices:BootX"
    hattrib -t tbxi -c chrp ":System:Library:CoreServices:BootX"
    hattrib -b ":System:Library:CoreServices"

    hcopy -r "${pkgs.pmac-boot-elf}/pmac-boot.elf" ":grub:pmac-boot.elf"
    hcopy -r "$TMPDIR/cmdline.txt" ":grub:cmdline.txt"
    if [ -f "$TMPDIR/fallback.txt" ]; then
      hcopy -r "$TMPDIR/fallback.txt" ":grub:fallback.txt"
    fi
    hcopy -r "${pkgs.grub2-ieee1275-elf}/grub.elf" ":grub:grub.elf"
    hcopy -r "$TMPDIR/grub.cfg" ":grub:grub.cfg"
    hcopy -r "$TOPLEVEL/kernel" ":grub:vmlinux"
    hcopy -r "$TOPLEVEL/initrd" ":grub:initrd"

    if [ -n "$PREV_TARGET" ]; then
      hcopy -r "$PREV_TARGET/kernel" ":grub:vmlinux-prev"
      hcopy -r "$PREV_TARGET/initrd" ":grub:initrd-prev"
    fi

    humount >/dev/null
    sync
    echo "Apple_Bootstrap updated and blessed successfully."
  '';
in
{
  boot.loader.external = {
    enable = true;
    installHook = installAppleBootstrap;
  };
}
