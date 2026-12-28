{ config, lib, pkgs, ... }:

let
  inherit (lib) mkImageMediaOverride;

  udhcpcScript = pkgs.writeScript "initrd-udhcpc-script" ''
    #!/bin/sh
    if [ "$1" = bound ] || [ "$1" = renew ]; then
      ip addr flush dev "$interface"
      ip addr add "$ip/$mask" dev "$interface"
      if [ -n "''${router:-}" ]; then
        for r in $router; do
          ip route add default via "$r" dev "$interface" || true
          break
        done
      fi
      if [ -n "''${dns:-}" ]; then
        : > /etc/resolv.conf
        for d in $dns; do
          echo "nameserver $d" >> /etc/resolv.conf
        done
      fi
    fi
  '';
in
{
  boot.loader.grub.enable = false;

  fileSystems."/" = mkImageMediaOverride {
    fsType = "tmpfs";
    options = [ "mode=0755" ];
  };

  fileSystems."/nix/.ro-store" = mkImageMediaOverride {
    fsType = "squashfs";
    device = "../nix-store.squashfs";
    options = [ "loop" "threads=multi" ];
    neededForBoot = true;
  };

  fileSystems."/nix/.rw-store" = mkImageMediaOverride {
    fsType = "tmpfs";
    options = [ "mode=0755" ];
    neededForBoot = true;
  };

  fileSystems."/nix/store" = mkImageMediaOverride {
    overlay = {
      lowerdir = [ "/nix/.ro-store" ];
      upperdir = "/nix/.rw-store/store";
      workdir = "/nix/.rw-store/work";
    };
    neededForBoot = true;
  };

  boot.initrd.postDeviceCommands = ''
    LIVE_URL=""
    IMAC_IP=""
    for arg in $(cat /proc/cmdline); do
      case "$arg" in
        imac.liveurl=*) LIVE_URL="''${arg#imac.liveurl=}" ;;
        imac.ip=*) IMAC_IP="''${arg#imac.ip=}" ;;
      esac
    done

    if [ ! -s /nix-store.squashfs ]; then
      mkdir -p /live-mnt
      for dev in /dev/sr0 /dev/sdb2 /dev/sdc2; do
        if [ -b "$dev" ] && mount -t hfs -o ro,part=1 "$dev" /live-mnt 2>/dev/null; then
          if [ -s /live-mnt/live-store.squashfs ]; then
            echo "Copying live-store.squashfs from local media $dev..."
            cp /live-mnt/live-store.squashfs /nix-store.squashfs
            umount /live-mnt
            break
          fi
          umount /live-mnt || true
        fi
      done
    fi

    if [ ! -s /nix-store.squashfs ] && [ -n "$LIVE_URL" ]; then
      mkdir -p /etc
      for iface in $(ls /sys/class/net | grep -v '^lo$'); do
        [ -d "/sys/class/net/$iface/wireless" ] && continue
        echo "[imac-initrd] Bringing up wired interface $iface..."
        ip link set "$iface" up || true
        # Wait up to 12s for physical 100baseTX PHY auto-negotiation carrier
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
          [ "$(cat "/sys/class/net/$iface/carrier" 2>/dev/null || echo 0)" = "1" ] && break
          sleep 1
        done

        CONFIGURED=0
        if [ -n "$IMAC_IP" ]; then
          echo "[imac-initrd] Assigning direct link IP $IMAC_IP on $iface..."
          ip addr flush dev "$iface" || true
          ip addr add "$IMAC_IP" dev "$iface" && CONFIGURED=1
          sleep 1
        elif udhcpc -q -n -t 6 -T 2 -i "$iface" -s ${udhcpcScript}; then
          CONFIGURED=1
        fi

        if [ "$CONFIGURED" = "1" ]; then
          for attempt in 1 2 3 4 5; do
            echo "[imac-initrd] Fetching $LIVE_URL (attempt $attempt/5)..."
            if wget -O /nix-store.squashfs "$LIVE_URL"; then
              LIVE_IFACE="$iface"
              break 2
            fi
            sleep 2
          done
        fi
      done
    fi

    if [ ! -s /nix-store.squashfs ]; then
      echo "FATAL: Failed to acquire /nix-store.squashfs (LIVE_URL=$LIVE_URL)" >&2
      exit 1
    fi
  '';

  boot.initrd.postMountCommands = ''
    if [ -n "''${LIVE_IFACE:-}" ]; then
      ip addr flush dev "$LIVE_IFACE" || true
      ip link set "$LIVE_IFACE" down || true
    fi
  '';

  boot.postBootCommands = ''
    if [ "$(id -u)" -eq 0 ] && [ -f /nix/store/nix-path-registration ]; then
      ${config.nix.package.out}/bin/nix-store --load-db < /nix/store/nix-path-registration
      touch /etc/NIXOS
      ${config.nix.package.out}/bin/nix-env -p /nix/var/nix/profiles/system --set /run/current-system
    fi
  '';

  system.build.liveSquashfs = pkgs.callPackage "${pkgs.path}/nixos/lib/make-squashfs.nix" {
    storeContents = [ config.system.build.toplevel ];
    comp = "zstd -Xcompression-level 6";
  };
}
