#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="${IMAC_GITHUB_REPO:-JakeTrock/imac-g3-nixos}"
TAG="${1:-v25.11-g3.1}"
OUT_DIR="${2:-$ROOT/harness/run/bundle}"
SSH_KEY="$ROOT/harness/ssh/id_ed25519"

mkdir -p "$OUT_DIR/netboot" "$OUT_DIR/http" "$ROOT/artifacts/$TAG" "$(dirname "$SSH_KEY")"
if [ ! -f "$SSH_KEY" ]; then
  echo "[fetch-artifacts] Generating local SSH keypair at $SSH_KEY..."
  ssh-keygen -t ed25519 -N "" -C "imac-g3-nixos" -f "$SSH_KEY"
fi
chmod 600 "$SSH_KEY"

echo "[fetch-artifacts] Downloading prebuilt ppc32 release '$TAG' from $REPO..."
gh release download "$TAG" --repo "$REPO" --dir "$ROOT/artifacts/$TAG" --clobber

echo "[fetch-artifacts] Verifying SHA-256 checksums..."
(cd "$ROOT/artifacts/$TAG" && shasum -a 256 -c SHA256SUMS)

echo "[fetch-artifacts] Unpacking bundle into $OUT_DIR..."
for f in pmac-boot.elf grub.elf vmlinux initrd cmdline.txt qemu-cmdline.txt grub.cfg; do
  cp "$ROOT/artifacts/$TAG/$f" "$OUT_DIR/netboot/$f"
done
for f in live-store.squashfs target-store.tar.zst registration toplevel; do
  cp "$ROOT/artifacts/$TAG/$f" "$OUT_DIR/http/$f"
done
zstd -d -f "$ROOT/artifacts/$TAG/installer-boot.img.zst" -o "$OUT_DIR/installer-boot.img"
cp "$SSH_KEY.pub" "$OUT_DIR/http/authorized_keys"

echo "[fetch-artifacts] Ready in $OUT_DIR!"
echo "  Your SSH public key ($SSH_KEY.pub) is staged at $OUT_DIR/http/authorized_keys"
