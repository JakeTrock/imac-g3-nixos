#!/bin/sh
set -eu

DISK="/dev/sda"
SERVER="http://10.0.2.2:18080"
LOGHOST=""
REPLACE_PART=""
BOOT_SECTORS=""

while [ $# -gt 0 ]; do
  case "$1" in
    --disk) DISK="$2"; shift 2 ;;
    --server) SERVER="$2"; shift 2 ;;
    --loghost) LOGHOST="$2"; shift 2 ;;
    --replace-part) REPLACE_PART="$2"; shift 2 ;;
    --boot-sectors) BOOT_SECTORS="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

echo "=== [install-dualboot] Inspecting Apple Partition Map on $DISK ==="
PTABLE=$(parted -m -s "$DISK" unit MiB print)
echo "$PTABLE"

if ! echo "$PTABLE" | head -n 2 | grep -q ":mac:"; then
  echo "ERROR: $DISK does not have an Apple Partition Map (mac). Refusing to overwrite." >&2
  exit 1
fi

MACOS_PART=$(echo "$PTABLE" | awk -F: 'NR>2 && $7 !~ /boot/ && ($5 ~ /hfs/ || $6 ~ /Mac|Apple_HFS|OS/) {print $1; exit}')
if [ -n "$MACOS_PART" ]; then
  echo "Preserving existing Mac OS partition at ${DISK}${MACOS_PART}."
fi

# Reuse existing NixOS partitions if re-running, otherwise allocate in trailing Apple_Free space
BOOT_NUM=$(echo "$PTABLE" | awk -F: 'NR>2 && $7 ~ /boot/ {print $1; exit}')
ROOT_NUM=$(echo "$PTABLE" | awk -F: 'NR>2 && $6 == "NixOS" {print $1; exit}')

if [ -z "$BOOT_NUM" ] || [ -z "$ROOT_NUM" ]; then
  if [ -n "$REPLACE_PART" ]; then
    if [ -z "$BOOT_SECTORS" ]; then
      echo "ERROR: --replace-part requires --boot-sectors STARTs:ENDs for Apple_Bootstrap" >&2
      exit 1
    fi
    B_START="${BOOT_SECTORS%:*}"
    B_END="${BOOT_SECTORS#*:}"

    REPL_LINE=$(parted -m -s "$DISK" unit s print | awk -F: -v p="$REPLACE_PART" '$1 == p {print; exit}')
    if [ -z "$REPL_LINE" ]; then
      echo "ERROR: Target partition ${DISK}${REPLACE_PART} not found in APM!" >&2
      exit 1
    fi
    R_START=$(echo "$REPL_LINE" | cut -d: -f2)
    R_END=$(echo "$REPL_LINE" | cut -d: -f3)

    if [ -z "$BOOT_NUM" ]; then
      echo "Creating Apple_Bootstrap in Apple_Free (${B_START}..${B_END})..."
      parted -s "$DISK" mkpart "NixOS_Boot" hfs "$B_START" "$B_END"
      BOOT_NUM=$(parted -m -s "$DISK" unit s print | awk -F: '$6 == "NixOS_Boot" {print $1; exit}')
      parted -s "$DISK" set "$BOOT_NUM" boot on
    fi

    echo "Replacing partition ${DISK}${REPLACE_PART} (${R_START}..${R_END}) with NixOS (Apple_UNIX_SVR2 ext4)..."
    parted -s "$DISK" rm "$REPLACE_PART"
    parted -s "$DISK" mkpart "NixOS" ext4 "$R_START" "$R_END"
    ROOT_NUM=$(parted -m -s "$DISK" unit s print | awk -F: '$6 == "NixOS" {print $1; exit}')
    partprobe "$DISK" || true
    udevadm settle || sleep 2
  else
    FREE_LINE=$(parted -m -s "$DISK" unit MiB print free | grep ":free;" | tail -n 1 || true)
    if [ -z "$FREE_LINE" ]; then
      echo "ERROR: No unallocated Apple_Free space on $DISK. Shrink Mac OS first to dual-boot safely." >&2
      exit 1
    fi
    FREE_START=$(echo "$FREE_LINE" | awk -F: '{gsub(/MiB/,"",$2); printf "%d", int($2 + 1)}')
    FREE_END=$(echo "$FREE_LINE" | awk -F: '{gsub(/MiB/,"",$3); printf "%d", int($3 - 1)}')
    FREE_SIZE=$((FREE_END - FREE_START))

    if [ "$FREE_SIZE" -lt 1024 ]; then
      echo "ERROR: Only ${FREE_SIZE} MiB free on $DISK (need >= 1024 MiB). Refusing to touch Mac OS." >&2
      exit 1
    fi

    BOOT_END=$((FREE_START + 128))
    echo "Creating 128 MiB Apple_Bootstrap (${FREE_START}..${BOOT_END} MiB) + NixOS ext4 (${BOOT_END}..${FREE_END} MiB)..."
    parted -s "$DISK" mkpart "NixOS_Boot" hfs "${FREE_START}MiB" "${BOOT_END}MiB"
    BOOT_NUM=$(parted -m -s "$DISK" unit MiB print | awk -F: '$6 == "NixOS_Boot" {print $1; exit}')
    parted -s "$DISK" set "$BOOT_NUM" boot on

    parted -s "$DISK" mkpart "NixOS" ext4 "${BOOT_END}MiB" "${FREE_END}MiB"
    ROOT_NUM=$(parted -m -s "$DISK" unit MiB print | awk -F: '$6 == "NixOS" {print $1; exit}')
    partprobe "$DISK" || true
    udevadm settle || sleep 2
  fi
fi

BOOT_PART="${DISK}${BOOT_NUM}"
ROOT_PART="${DISK}${ROOT_NUM}"

echo "=== [install-dualboot] Formatting NixOS root on $ROOT_PART ==="
mkfs.ext4 -F -L nixos -O ^metadata_csum_seed,^orphan_file "$ROOT_PART"
mkdir -p /mnt
mount "$ROOT_PART" /mnt
mkdir -p /mnt/nix/store /mnt/nix/var/nix/profiles /mnt/etc /mnt/boot

echo "=== [install-dualboot] Streaming PowerPC NixOS closure from $SERVER ==="
TOPLEVEL=$(curl -fsSL "$SERVER/toplevel" | tr -d '\r\n')
curl -fsSL "$SERVER/registration" -o /tmp/registration
curl -fsSL "$SERVER/target-store.tar.zst" | zstd -d | tar -xf - -C /mnt

echo "=== [install-dualboot] Registering Nix store database ==="
nix-store --store /mnt --load-db < /tmp/registration
touch /mnt/etc/NIXOS
ln -sfn "$TOPLEVEL" /mnt/nix/var/nix/profiles/system-1-link
ln -sfn system-1-link /mnt/nix/var/nix/profiles/system

# Persist caller SSH authorized_keys onto target root (supports zero-recompile prebuilt releases)
mkdir -p /mnt/root/.ssh
chmod 0700 /mnt/root/.ssh
touch /mnt/root/.ssh/authorized_keys
if [ -s /root/.ssh/authorized_keys ]; then
  cat /root/.ssh/authorized_keys >> /mnt/root/.ssh/authorized_keys
fi
if curl -fsSL --max-time 4 "$SERVER/authorized_keys" -o /tmp/install_authorized_keys 2>/dev/null; then
  grep -E '^ssh-' /tmp/install_authorized_keys >> /mnt/root/.ssh/authorized_keys || true
fi
sort -u -o /mnt/root/.ssh/authorized_keys /mnt/root/.ssh/authorized_keys
chmod 0600 /mnt/root/.ssh/authorized_keys

echo "=== [install-dualboot] Installing & blessing Apple_Bootstrap on $BOOT_PART ==="
mkdir -p /mnt/dev /mnt/proc /mnt/sys /mnt/tmp
mount --bind /dev /mnt/dev
mount -t proc proc /mnt/proc
mount -t sysfs sysfs /mnt/sys

CHROOT_BIN="$(command -v chroot)"
HOME=/tmp \
PATH="$TOPLEVEL/sw/bin:$TOPLEVEL/sw/sbin" \
APPLE_BOOTSTRAP_DEV="$BOOT_PART" \
IMAC_LOGHOST="$LOGHOST" \
  "$CHROOT_BIN" /mnt "$TOPLEVEL/bin/switch-to-configuration" boot

sync
umount /mnt/sys /mnt/proc /mnt/dev
umount /mnt
sync

echo "=== [install-dualboot] COMPLETE ==="
echo "INSTALL_RESULT BOOT_PART_NUM=${BOOT_NUM} ROOT_PART_NUM=${ROOT_NUM} MACOS_PART_NUM=${MACOS_PART:-none} TOPLEVEL=${TOPLEVEL}"
