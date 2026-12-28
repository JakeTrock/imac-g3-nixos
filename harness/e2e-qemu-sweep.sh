#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_DIR="$ROOT_DIR/harness/run"
SSH_KEY="${IMAC_SSH_KEY:-$ROOT_DIR/harness/ssh/id_ed25519}"
QEMU_BIN="${QEMU_BIN:-$(PATH="$PATH:/opt/homebrew/bin:/usr/local/bin" command -v qemu-system-ppc)}"
QEMU_IMG="${QEMU_IMG:-$(PATH="$PATH:/opt/homebrew/bin:/usr/local/bin" command -v qemu-img)}"
USE_PREBUILT=0
if [ "${1:-}" = "--prebuilt" ]; then
  USE_PREBUILT=1
fi

HTTP_PORT=18080
NETCON_PORT=6666
SSH_PORT=12222

mkdir -p "$RUN_DIR" "$(dirname "$SSH_KEY")"
if [ ! -f "$SSH_KEY" ]; then
  ssh-keygen -t ed25519 -N "" -C "imac-g3-nixos" -f "$SSH_KEY" >/dev/null
fi
chmod 600 "$SSH_KEY"

PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
}
trap cleanup EXIT

SSH_OPTS=(
  -i "$SSH_KEY"
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=3
  -o BatchMode=yes
  -o LogLevel=ERROR
  -p "$SSH_PORT"
)

wait_for_ssh() {
  local label="$1"
  local serial_log="$2"
  local qemu_pid="$3"
  local timeout_sec="${4:-240}"
  local start_ts
  start_ts=$(date +%s)

  echo "[$label] Waiting up to ${timeout_sec}s for SSH on 127.0.0.1:${SSH_PORT}..."
  while true; do
    if ! kill -0 "$qemu_pid" 2>/dev/null; then
      echo "ERROR: [$label] QEMU exited unexpectedly! Last 40 serial lines:" >&2
      tail -n 40 "$serial_log" >&2 || true
      return 1
    fi
    if grep -qE "Kernel panic - not syncing" "$serial_log" 2>/dev/null; then
      echo "ERROR: [$label] Kernel panic detected! Last 50 serial lines:" >&2
      tail -n 50 "$serial_log" >&2 || true
      return 1
    fi
    if ssh "${SSH_OPTS[@]}" root@127.0.0.1 "true" 2>/dev/null; then
      local elapsed=$(( $(date +%s) - start_ts ))
      echo "[$label] SSH connected in ${elapsed}s."
      return 0
    fi
    if [ $(( $(date +%s) - start_ts )) -ge "$timeout_sec" ]; then
      echo "ERROR: [$label] Timed out after ${timeout_sec}s waiting for SSH. Last 50 serial lines:" >&2
      tail -n 50 "$serial_log" >&2 || true
      return 1
    fi
    sleep 2
  done
}

start_udp_listener() {
  local out_file="$1"
  rm -f "$out_file"
  python3 -u - "$NETCON_PORT" "$out_file" <<'PY' &
import socket, sys
port, path = int(sys.argv[1]), sys.argv[2]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", port))
with open(path, "ab", buffering=0) as f:
    while True:
        data, addr = s.recvfrom(4096)
        f.write(data if data.endswith(b"\n") else data + b"\n")
PY
  LAST_PID=$!
  PIDS+=("$LAST_PID")
}

echo "================================================================"
echo "STAGE 0: Preparing harness-bundle"
echo "================================================================"
BUNDLE_DIR="$RUN_DIR/bundle"
if [ "$USE_PREBUILT" -eq 1 ]; then
  if [ ! -f "$BUNDLE_DIR/installer-boot.img" ] || [ ! -f "$BUNDLE_DIR/http/target-store.tar.zst" ]; then
    echo "ERROR: Prebuilt bundle missing in $BUNDLE_DIR (run ./harness/fetch-artifacts.sh first)." >&2
    exit 1
  fi
else
  BUILD_ARCH=$(docker exec imac-nix-builder uname -m)
  case "$BUILD_ARCH" in
    aarch64|arm64) BUILD_SYS="aarch64-linux" ;;
    x86_64) BUILD_SYS="x86_64-linux" ;;
    *) echo "Unsupported builder arch: $BUILD_ARCH" >&2; exit 1 ;;
  esac
  chmod -R u+w "$BUNDLE_DIR" 2>/dev/null || true
  rm -rf "$BUNDLE_DIR"
  mkdir -p "$BUNDLE_DIR"
  BUNDLE_STORE_PATH=$(docker exec imac-nix-builder nix build --no-link --print-out-paths "path:/work#packages.${BUILD_SYS}.harness-bundle")
  docker exec imac-nix-builder tar -C "$BUNDLE_STORE_PATH" -cf - . | tar -C "$BUNDLE_DIR" -xf -
  chmod -R u+w "$BUNDLE_DIR"
fi
cp "$SSH_KEY.pub" "$BUNDLE_DIR/http/authorized_keys"
ls -lh "$BUNDLE_DIR/installer-boot.img" "$BUNDLE_DIR/netboot/" "$BUNDLE_DIR/http/"

echo "================================================================"
echo "PHASE 1: Creating 128 GiB APM Disk with Pre-Existing Mac OS (HFS + HFS+)"
echo "================================================================"
SSD_QCOW2="$RUN_DIR/mac-ssd-128g.qcow2"
rm -f "$SSD_QCOW2"

docker exec imac-nix-builder sh -c '
  set -eu
  RAW=/tmp/mac-ssd-128g.raw
  HFSPLUS_PART=/tmp/macosx-64m.hfsplus
  rm -f "$RAW" "$HFSPLUS_PART"

  # 128 GiB sparse disk (uses <10 MB actual blocks)
  truncate -s 128G "$RAW"
  parted -s "$RAW" mklabel mac
  # sda2: 2 GiB Classic HFS Macintosh_HD (bootable Mac OS + sentinel file)
  parted -s "$RAW" mkpart "Macintosh_HD" hfs 1MiB 2049MiB
  # sda3: 2 GiB HFS+ Mac_OSX volume (exact 2048 MiB so primary + alternate HFS+ headers match)
  parted -s "$RAW" mkpart "Mac_OSX" hfs+ 2049MiB 4097MiB
  # sda4: 60 GiB Mac_Media partition (pushes unallocated Apple_Free past 64 GiB LBA mark!)
  parted -s "$RAW" mkpart "Mac_Media" hfs+ 4097MiB 65536MiB

  hformat -f -l "Macintosh HD" "$RAW" 1 >/dev/null
  hmount "$RAW" 1 >/dev/null
  hmkdir ":System"
  hmkdir ":System:Library"
  hmkdir ":System:Library:CoreServices"

  cat > /tmp/macos-bootx << "EOF"
<CHRP-BOOT>
<COMPATIBLE>MacRISC</COMPATIBLE>
<DESCRIPTION>Mac OS BootX</DESCRIPTION>
<BOOT-SCRIPT>
cr ." *** BOOTED PRESERVED MAC OS PARTITION INTACT ***" cr
</BOOT-SCRIPT>
</CHRP-BOOT>
EOF
  printf "MACOS9-USER-DATA-7F3A9C\n" > /tmp/sentinel.txt

  hcopy -r /tmp/macos-bootx ":System:Library:CoreServices:BootX"
  hattrib -t tbxi -c chrp ":System:Library:CoreServices:BootX"
  hattrib -b ":System:Library:CoreServices"
  hcopy -r /tmp/sentinel.txt ":MacOS9_Sentinel.txt"
  humount >/dev/null

  # Format a byte-exact 2048 MiB HFS+ volume for sda3 (offset 2049 MiB .. 4097 MiB)
  truncate -s 2048M "$HFSPLUS_PART"
  mkfs.hfsplus -v "Mac OS X" "$HFSPLUS_PART" >/dev/null
  dd if="$HFSPLUS_PART" of="$RAW" bs=1M seek=2049 conv=notrunc,sparse status=none
  rm -f "$HFSPLUS_PART"

  parted -s "$RAW" unit MiB print
  qemu-img convert -f raw -O qcow2 "$RAW" /work/harness/run/mac-ssd-128g.qcow2
  rm -f "$RAW"
'
ls -lh "$SSD_QCOW2"

echo "================================================================"
echo "PHASE 2: Booting PPC32 NixOS Live Installer in QEMU mac99 (512 MB RAM)"
echo "================================================================"
start_udp_listener "$RUN_DIR/phase2-netconsole.log"
NETCON_PID="$LAST_PID"

python3 -m http.server "$HTTP_PORT" --bind 127.0.0.1 --directory "$BUNDLE_DIR/http" >"$RUN_DIR/http-server.log" 2>&1 &
HTTP_PID=$!
PIDS+=("$HTTP_PID")

P2_SERIAL="$RUN_DIR/phase2-installer-serial.log"
rm -f "$P2_SERIAL"

"$QEMU_BIN" \
  -M mac99,via=pmu -cpu G3 -m 512M -nographic \
  -prom-env 'boot-device=cd:,\\:tbxi' \
  -drive "file=$SSD_QCOW2,format=qcow2,media=disk" \
  -drive "file=$BUNDLE_DIR/installer-boot.img,format=raw,media=cdrom,readonly=on" \
  -nic "user,model=sungem,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
  </dev/null >"$P2_SERIAL" 2>&1 &
QEMU_P2_PID=$!
PIDS+=("$QEMU_P2_PID")

wait_for_ssh "PHASE2-INSTALLER" "$P2_SERIAL" "$QEMU_P2_PID" 300

echo "[PHASE2] Running automated dual-boot installer over SSH..."
INSTALL_OUT=$(ssh "${SSH_OPTS[@]}" root@127.0.0.1 \
  "/etc/install-dualboot.sh --disk /dev/sda --server http://10.0.2.2:${HTTP_PORT} --loghost 10.0.2.2:${NETCON_PORT}")
echo "$INSTALL_OUT"

RESULT_LINE=$(echo "$INSTALL_OUT" | grep "^INSTALL_RESULT ")
BOOT_PART_NUM=$(echo "$RESULT_LINE" | sed -E 's/.*BOOT_PART_NUM=([^ ]+).*/\1/')
MACOS_PART_NUM=$(echo "$RESULT_LINE" | sed -E 's/.*MACOS_PART_NUM=([^ ]+).*/\1/')
echo "[PHASE2] Installed BOOT_PART_NUM=$BOOT_PART_NUM, preserved MACOS_PART_NUM=$MACOS_PART_NUM"

echo "[PHASE2] Shutting down installer VM..."
ssh "${SSH_OPTS[@]}" root@127.0.0.1 "nohup poweroff -f >/dev/null 2>&1 &" || true
for _ in {1..20}; do
  kill -0 "$QEMU_P2_PID" 2>/dev/null || break
  sleep 1
done
kill "$QEMU_P2_PID" 2>/dev/null || true
wait "$QEMU_P2_PID" 2>/dev/null || true
kill "$NETCON_PID" 2>/dev/null || true

if [ -s "$RUN_DIR/phase2-netconsole.log" ]; then
  echo "[PHASE2] Verified UDP netconsole telemetry from installer:"
  tail -n 5 "$RUN_DIR/phase2-netconsole.log"
else
  echo "WARNING: [PHASE2] No UDP netconsole lines captured" >&2
fi

echo "================================================================"
echo "PHASE 3: Cold-Booting Installed 128 GiB SSD into NixOS (No Installer Media)"
echo "================================================================"
start_udp_listener "$RUN_DIR/phase3-netconsole.log"
NETCON_P3_PID="$LAST_PID"

P3_SERIAL="$RUN_DIR/phase3-nixos-serial.log"
rm -f "$P3_SERIAL"

"$QEMU_BIN" \
  -M mac99,via=pmu -cpu G3 -m 512M -nographic \
  -prom-env "boot-device=hd:${BOOT_PART_NUM},\\\\:tbxi" \
  -drive "file=$SSD_QCOW2,format=qcow2,media=disk" \
  -nic "user,model=sungem,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
  </dev/null >"$P3_SERIAL" 2>&1 &
QEMU_P3_PID=$!
PIDS+=("$QEMU_P3_PID")

wait_for_ssh "PHASE3-INSTALLED-SSD" "$P3_SERIAL" "$QEMU_P3_PID" 300

echo "[PHASE3] Running system, hardware, zram, & Mac OS preservation checks over SSH..."
ssh "${SSH_OPTS[@]}" root@127.0.0.1 '
  set -eu
  echo "--- OS & CPU ---"
  uname -a
  [ "$(uname -m)" = "ppc" ]
  grep -E "cpu|clock|machine|motherboard" /proc/cpuinfo
  grep -E "PRETTY_NAME|VERSION_ID" /etc/os-release

  echo "--- Memory & ZRAM ---"
  free -m
  swapon --show

  echo "--- Partition Table & Root Mount ---"
  parted -s /dev/sda unit GiB print
  findmnt /

  echo "--- Verifying Preserved Mac OS Partitions (HFS & HFS+) ---"
  mkdir -p /tmp/macos9 /tmp/macosx
  mount -t hfs -o ro /dev/sda2 /tmp/macos9
  SENTINEL=$(cat /tmp/macos9/MacOS9_Sentinel.txt)
  echo "Mac OS 9 Sentinel: $SENTINEL"
  [ "$SENTINEL" = "MACOS9-USER-DATA-7F3A9C" ]
  [ -f /tmp/macos9/System/Library/CoreServices/BootX ]
  umount /tmp/macos9

  mount -t hfsplus -o ro /dev/sda3 /tmp/macosx
  ls -la /tmp/macosx
  umount /tmp/macosx
'

echo "[PHASE3] Testing live over-the-air Nix package push & switch-to-configuration over SSH..."
if [ "$USE_PREBUILT" -eq 0 ]; then
  HELLO_PPC=$(docker exec imac-nix-builder nix build --no-link --print-out-paths --impure --expr "
    (import (builtins.getFlake \"path:/work\").inputs.nixpkgs {
      localSystem = \"${BUILD_SYS}\";
      crossSystem = { config = \"powerpc-unknown-linux-gnu\"; };
    }).hello
  ")
  docker exec imac-nix-builder sh -c "nix-store --export \$(nix-store -qR '$HELLO_PPC')" \
    | ssh "${SSH_OPTS[@]}" root@127.0.0.1 "nix-store --import >/dev/null && '$HELLO_PPC/bin/hello'"
fi

ssh "${SSH_OPTS[@]}" root@127.0.0.1 "/nix/var/nix/profiles/system/bin/switch-to-configuration switch"

sleep 2
if [ -s "$RUN_DIR/phase3-netconsole.log" ]; then
  echo "[PHASE3] Verified UDP netconsole telemetry from installed SSD:"
  tail -n 5 "$RUN_DIR/phase3-netconsole.log"
fi

echo "[PHASE3] Shutting down installed NixOS SSD VM..."
ssh "${SSH_OPTS[@]}" root@127.0.0.1 "nohup poweroff -f >/dev/null 2>&1 &" || true
for _ in {1..20}; do
  kill -0 "$QEMU_P3_PID" 2>/dev/null || break
  sleep 1
done
kill "$QEMU_P3_PID" 2>/dev/null || true
wait "$QEMU_P3_PID" 2>/dev/null || true
kill "$NETCON_P3_PID" 2>/dev/null || true

echo "================================================================"
echo "PHASE 4: Dual-Boot Verification — Cold-Booting Preserved Mac OS Partition"
echo "================================================================"
P4_SERIAL="$RUN_DIR/phase4-macos-serial.log"
rm -f "$P4_SERIAL"

timeout 5 "$QEMU_BIN" \
  -M mac99,via=pmu -cpu G3 -m 512M -nographic \
  -prom-env "boot-device=hd:${MACOS_PART_NUM},\\\\:tbxi" \
  -drive "file=$SSD_QCOW2,format=qcow2,media=disk" \
  </dev/null >"$P4_SERIAL" 2>&1 || true

cat "$P4_SERIAL"
grep -q "\*\*\* BOOTED PRESERVED MAC OS PARTITION INTACT \*\*\*" "$P4_SERIAL"

echo "================================================================"
echo "ALL 4 VIRTUALIZED E2E PHASES PASSED!"
echo "================================================================"
