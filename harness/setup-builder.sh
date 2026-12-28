#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SSH_KEY="$ROOT/harness/ssh/id_ed25519"
CONTAINER="${IMAC_BUILDER_CONTAINER:-imac-nix-builder}"
VOLUME="${IMAC_BUILDER_VOLUME:-imac-nix-store}"
SWAP_GIB="${IMAC_BUILDER_SWAP_GIB:-12}"

mkdir -p "$(dirname "$SSH_KEY")"
if [ ! -f "$SSH_KEY" ]; then
  echo "[setup-builder] Generating local SSH keypair at $SSH_KEY..."
  ssh-keygen -t ed25519 -N "" -C "imac-g3-nixos" -f "$SSH_KEY"
fi
chmod 600 "$SSH_KEY"

docker volume inspect "$VOLUME" >/dev/null 2>&1 || docker volume create "$VOLUME" >/dev/null

if ! docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER"; then
  echo "[setup-builder] Starting $CONTAINER (mounting $ROOT -> /work and $VOLUME -> /nix)..."
  docker run -d --privileged \
    --name "$CONTAINER" \
    -v "$VOLUME:/nix" \
    -v "$ROOT:/work" \
    -w /work \
    nixos/nix:latest \
    sleep infinity >/dev/null
elif ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER"; then
  docker start "$CONTAINER" >/dev/null
fi

docker exec "$CONTAINER" sh -c '
  mkdir -p /etc/nix
  grep -q "experimental-features" /etc/nix/nix.conf 2>/dev/null || \
    printf "experimental-features = nix-command flakes\nsandbox = false\n" >> /etc/nix/nix.conf
'

if [ "$SWAP_GIB" -gt 0 ]; then
  docker exec "$CONTAINER" sh -c "
    if ! grep -q /nix/builder-swap /proc/swaps 2>/dev/null; then
      if [ ! -f /nix/builder-swap ]; then
        echo '[setup-builder] Allocating ${SWAP_GIB} GiB builder swapfile (/nix/builder-swap) for Firefox ThinLTO...'
        dd if=/dev/zero of=/nix/builder-swap bs=1M count=$((SWAP_GIB * 1024)) status=none
        chmod 0600 /nix/builder-swap
        mkswap /nix/builder-swap >/dev/null
      fi
      swapon /nix/builder-swap 2>/dev/null || true
    fi
  "
fi

echo "[setup-builder] Ready! Builder container '$CONTAINER' is active."
echo "  SSH public key: $SSH_KEY.pub"
