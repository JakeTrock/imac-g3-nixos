#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SSH_KEY="${IMAC_SSH_KEY:-$ROOT/harness/ssh/id_ed25519}"
TARGET="${1:-}"
SSH_OPTS=(-i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)

if [ -z "$TARGET" ]; then
  if ssh "${SSH_OPTS[@]}" root@169.254.73.2 true 2>/dev/null; then
    TARGET="root@169.254.73.2"
  else
    IFACE=$(ifconfig 2>/dev/null | awk '/^[a-z0-9]+:/{i=$1; sub(/:/,"",i)} /inet 169\.254\./{print i}' | tail -n1)
    V6_NEIGH=$(ndp -an 2>/dev/null | awk -v i="${IFACE:-en10}" '$3 == i && $1 ~ /^fe80::/ && $2 != "(incomplete)" {sub(/%.*/, "", $1); print $1; exit}')
    if [ -n "$V6_NEIGH" ]; then
      TARGET="root@${V6_NEIGH}%${IFACE:-en10}"
    else
      echo "ERROR: Pass target explicitly (e.g. ./harness/deploy-live.sh root@192.168.1.50)" >&2
      exit 1
    fi
  fi
fi
echo "Using target: $TARGET"

BUILD_ARCH=$(docker exec imac-nix-builder uname -m)
case "$BUILD_ARCH" in
  aarch64|arm64) BUILD_SYS="aarch64-linux" ;;
  x86_64) BUILD_SYS="x86_64-linux" ;;
  *) echo "Unsupported builder arch: $BUILD_ARCH" >&2; exit 1 ;;
esac

echo "[1/4] Resolving targetSys store path inside imac-nix-builder ($BUILD_SYS)..."
TOPLEVEL=$(docker exec imac-nix-builder nix build --no-link --print-out-paths "path:/work#packages.${BUILD_SYS}.targetSys")
echo "      TOPLEVEL=$TOPLEVEL"

echo "[2/4] Computing missing Nix store paths on $TARGET..."
ssh "${SSH_OPTS[@]}" "$TARGET" 'nix path-info --all 2>/dev/null || nix-store -q --requisites /run/current-system' | sort -u > /tmp/imac-have-paths.txt
docker exec imac-nix-builder nix path-info -r "$TOPLEVEL" | sort -u > /tmp/imac-need-paths.txt
comm -23 /tmp/imac-need-paths.txt /tmp/imac-have-paths.txt > /tmp/imac-delta-paths.txt
COUNT=$(wc -l < /tmp/imac-delta-paths.txt | tr -d ' ')
echo "      Streaming $COUNT new store paths via nix-store --export/--import to $TARGET..."

if [ "$COUNT" -gt 0 ]; then
  docker cp /tmp/imac-delta-paths.txt imac-nix-builder:/tmp/imac-delta-paths.txt
  docker exec imac-nix-builder sh -c 'nix-store --export $(cat /tmp/imac-delta-paths.txt)' \
    | zstd -T0 -3 \
    | ssh "${SSH_OPTS[@]}" "$TARGET" 'zstd -dc | nix-store --import >/dev/null'
fi

echo "[3/4] Setting system profile and switching live NixOS configuration..."
ssh "${SSH_OPTS[@]}" "$TARGET" "
  nix-env -p /nix/var/nix/profiles/system --set '$TOPLEVEL'
  '$TOPLEVEL/bin/switch-to-configuration' switch
  systemctl restart systemd-modules-load.service systemd-sysctl.service imac-zram.service || true
  systemctl start imac-audio-init.service imac-clock-sync.service || true
  udevadm trigger --subsystem-match=block || true
  systemctl restart imac-desktop.service || true
"

echo "[4/4] Verifying imac-desktop & Firefox ESR status..."
ssh "${SSH_OPTS[@]}" "$TARGET" 'systemctl status imac-desktop --no-pager -l | head -n 25 || true'
