{ config, lib, pkgs, modulesPath, ... }:

{
  options.imac.sshAuthorizedKeys = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default =
      if builtins.pathExists ../harness/ssh/id_ed25519.pub then
        [ (lib.strings.trim (builtins.readFile ../harness/ssh/id_ed25519.pub)) ]
      else
        [ ];
    description = "SSH public keys authorized for root (additional keys can be injected at runtime via imac.sshkeyurl= or :grub:authorized_keys).";
  };

  imports = [
    (modulesPath + "/profiles/minimal.nix")
  ];

  config = {

  # Target: Apple iMac G3 DV (New World MacRISC, PowerPC 750 G3, 512 MB RAM)
  nixpkgs.buildPlatform = lib.mkDefault "aarch64-linux";
  nixpkgs.hostPlatform = {
    config = "powerpc-unknown-linux-gnu";
    rust.rustcTarget = "powerpc-unknown-linux-gnu";
    linux-kernel = {
      name = "pmac32-imac-g3";
      baseConfig = "pmac32_defconfig";
      target = "vmlinux";
      # Keep compile fast (~3 min) and build critical boot drivers directly into vmlinux
      autoModules = false;
    };
  };

  boot.kernelPackages = pkgs.linuxPackages_6_12;

  boot.kernelPatches = [
    {
      name = "imac-g3-dv-config-and-prom-bootargs";
      patch = ../patches/ppc32-prom-bootargs-phandle.patch;
      structuredExtraConfig = lib.mapAttrs (_: lib.mkForce) (with lib.kernel; {
        # Partition tables & Apple IDE / SSD / Optical
        MAC_PARTITION = yes;
        MSDOS_PARTITION = yes;
        EFI_PARTITION = yes;
        ATA = yes;
        ATA_SFF = yes;
        ATA_BMDMA = yes;
        PATA_MACIO = yes;
        BLK_DEV_SD = yes;
        BLK_DEV_SR = yes;
        BLK_DEV_LOOP = yes;

        # Filesystems (built-in so initrd mounts without module hunting)
        EXT4_FS = yes;
        HFS_FS = yes;
        HFSPLUS_FS = yes;
        ISO9660_FS = yes;
        JOLIET = yes;
        FAT_FS = yes;
        MSDOS_FS = yes;
        VFAT_FS = yes;
        NLS_CODEPAGE_437 = yes;
        NLS_ISO8859_1 = yes;
        NLS_UTF8 = yes;
        SQUASHFS = yes;
        SQUASHFS_DECOMP_MULTI_PERCPU = yes;
        SQUASHFS_ZSTD = yes;
        SQUASHFS_XZ = yes;
        OVERLAY_FS = yes;
        TMPFS = yes;
        TMPFS_POSIX_ACL = yes;

        # iMac G3 / QEMU mac99 Ethernet + early UDP netconsole telemetry
        NETDEVICES = yes;
        ETHERNET = yes;
        NET_VENDOR_APPLE = yes;
        BMAC = yes;
        NET_VENDOR_SUN = yes;
        SUNGEM = yes;
        NETCONSOLE = yes;
        NETCONSOLE_DYNAMIC = yes;
        CONFIGFS_FS = yes;

        # USB 1.1 OHCI (keyboard, mouse, flash drives) + ADB/PMU/CUDA
        USB_SUPPORT = yes;
        USB = yes;
        USB_OHCI_HCD = yes;
        USB_OHCI_HCD_PCI = yes;
        USB_STORAGE = yes;
        HID = yes;
        HID_GENERIC = yes;
        USB_HID = yes;
        ADB = yes;
        ADB_CUDA = yes;
        ADB_PMU = yes;
        INPUT_ADBHID = yes;
        INPUT_EVDEV = yes;

        # Both CRT framebuffer (Rage 128 + OF FB) and QEMU/ESCC serial (ttyPZ0 via pmac_zilog, no 8250 collision)
        SERIAL_8250 = no;
        SERIAL_PMACZILOG = yes;
        SERIAL_PMACZILOG_TTYS = no;
        SERIAL_PMACZILOG_CONSOLE = yes;
        FB = yes;
        FB_OF = yes;
        FB_ATY128 = yes;
        FRAMEBUFFER_CONSOLE = yes;

        # Omit 235 MB of DWARF kernel debug info so vmlinux + closure fit comfortably in 512 MB RAM
        DEBUG_INFO = no;
        DEBUG_INFO_NONE = yes;
        DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT = no;

        # Compressed RAM swap for 512 MB SDRAM headroom
        ZSMALLOC = yes;
        ZRAM = yes;
        CRYPTO_LZO = yes;
        CRYPTO_ZSTD = yes;

        # Print clean panic traces instead of hanging at interactive xmon> prompt
        XMON_DEFAULT = no;

        # Disable seccomp BPF on 32-bit PowerPC: libseccomp/MDWE breaks ppc32 BSS-PLT & time64 syscalls
        SECCOMP = no;
      });
    }
  ];

  # Output to both physical CRT (tty0) and Apple Zilog ESCC serial (ttyPZ0)
  boot.kernelParams = [
    "console=tty0"
    "console=ttyPZ0,38400n8"
  ];

  # Autoload Apple Screamer audio driver on MacIO bus at boot (built as module in pmac32_defconfig)
  boot.kernelModules = [ "snd-powermac" ];

  # VM & swap tuning benchmarked on 400 MHz PowerPC 750 (512 MB SDRAM + LZO zram0 + PATA SSD):
  # - page-cluster=0 eliminates 8-page (32 KiB) read-ahead decompression penalty on single-page zram faults
  # - swappiness=100 + vfs_cache_pressure=50 keep 128 MiB libxul.so .text hot while compressing cold anon pages in zram0
  # - small dirty byte thresholds avoid bursty writeback stalls on the 66 MB/s pata_macio bus
  boot.kernel.sysctl = {
    "vm.page-cluster" = 0;
    "vm.swappiness" = 100;
    "vm.vfs_cache_pressure" = 50;
    "vm.watermark_boost_factor" = 0;
    "vm.watermark_scale_factor" = 125;
    "vm.dirty_background_bytes" = 8388608;
    "vm.dirty_bytes" = 33554432;
  };

  # Bypass software elevator sorting and excess readahead on non-rotational SSDs
  services.udev.extraRules = ''
    ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none", ATTR{queue/read_ahead_kb}="64"
  '';

  # Trim bloat so cross-build and 400-500 MHz G3 runtime stay lean
  boot.initrd.includeDefaultModules = false;
  boot.initrd.availableKernelModules = [ ];
  boot.initrd.kernelModules = [ ];
  boot.swraid.enable = false;
  systemd.shutdownRamfs.enable = false;
  systemd.oomd.enable = false;
  system.disableInstallerTools = true;
  services.nscd.enableNsncd = false;
  documentation.enable = false;
  xdg.mime.enable = lib.mkDefault false;
  security.sudo.enable = false;

  # Set up 512 MiB LZO zram swap directly via util-linux (avoids cross-building rustc for zram-generator).
  # Benchmarked on physical 400 MHz big-endian PowerPC 750 (64 MiB payload):
  #   lzo: 11.9 MiB/s compress, 35.1 MiB/s decompress (2.0x faster decompress than lz4, 2.9x faster compress than zstd)
  systemd.services.imac-zram = {
    description = "Configure 512 MiB LZO ZRAM compressed swap";
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.util-linux pkgs.coreutils pkgs.gnugrep ];
    script = ''
      if [ -e /sys/block/zram0/disksize ] && { ! grep -q zram0 /proc/swaps || ! grep -Fq '[lzo]' /sys/block/zram0/comp_algorithm; }; then
        swapoff /dev/zram0 2>/dev/null || true
        echo 1 > /sys/block/zram0/reset
        echo lzo > /sys/block/zram0/comp_algorithm 2>/dev/null || true
        echo $((512 * 1024 * 1024)) > /sys/block/zram0/disksize
        mkswap /dev/zram0 >/dev/null
        swapon -p 100 /dev/zram0
      fi
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
  };

  # Dual-mode time synchronization:
  # 1. Standard UDP NTP (systemd-timesyncd) whenever plugged into a normal LAN router
  # 2. Sub-5ms HTTP /__time + Date header fallback over direct Ethernet cable (tunnel, IPv6/IPv4 neighbor Mac proxy,
  #    or plain-HTTP captive-portal Date header even from a 1904/1970 dead-PRAM-battery boot), persisted to Apple PMU RTC.
  services.timesyncd = {
    enable = true;
    servers = [
      "time.apple.com"
      "time.cloudflare.com"
      "0.nixos.pool.ntp.org"
      "1.nixos.pool.ntp.org"
    ];
  };

  systemd.services.imac-clock-sync = {
    description = "Dual-mode HTTP/Proxy & Apple PMU RTC clock sync";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    before = [ "imac-desktop.service" ];
    path = with pkgs; [ curl iproute2 coreutils gawk gnugrep gnused util-linux ];
    script = ''
      set -eu
      # Build candidate /__time endpoints: localhost tunnel, discovered IPv6/IPv4 link-local Mac neighbor, static fallback
      CANDIDATES="http://127.0.0.1:8888/__time"
      for v6 in $(ip -6 neigh show dev eth0 2>/dev/null | awk '/^fe80:/{print $1}'); do
        CANDIDATES="$CANDIDATES http://[$v6%eth0]:8888/__time"
      done
      for v4 in $(ip -4 neigh show dev eth0 2>/dev/null | awk '{print $1}'); do
        CANDIDATES="$CANDIDATES http://$v4:8888/__time"
      done
      CANDIDATES="$CANDIDATES http://169.254.73.1:8888/__time"

      SYNCED=0
      for url in $CANDIDATES; do
        T0=$(date +%s.%N)
        EPOCH=$(curl -fsS --max-time 1.5 --noproxy '*' "$url" 2>/dev/null | head -n1 || true)
        T1=$(date +%s.%N)
        if echo "$EPOCH" | grep -Eq '^[0-9]{10}(\.[0-9]+)?$'; then
          TARGET=$(awk -v e="$EPOCH" -v t0="$T0" -v t1="$T1" 'BEGIN { printf "@%.6f", e + (t1 - t0) / 2.0 }')
          OFFSET=$(awk -v e="$EPOCH" -v t0="$T0" -v t1="$T1" 'BEGIN { d = (e + (t1 - t0) / 2.0) - t1; printf "%.6f", (d < 0 ? -d : d) }')
          if awk -v o="$OFFSET" 'BEGIN { exit !(o > 0.020) }'; then
            date -u -s "$TARGET" >/dev/null
          fi
          hwclock --systohc --utc 2>/dev/null || true
          echo "imac-clock-sync: synced via $url (rtt=$(awk -v t0="$T0" -v t1="$T1" 'BEGIN{printf "%.1fms", (t1-t0)*1000}'), pre-offset=''${OFFSET}s)"
          SYNCED=1
          break
        fi
      done

      # Fallback on normal LAN without Mac proxy: plain-HTTP Date header (works even when RTC is 1904/1970 before TLS works)
      if [ "$SYNCED" -eq 0 ]; then
        HDR_DATE=$(curl -fsSI --max-time 3 "http://detectportal.firefox.com/canonical.html" 2>/dev/null \
          | sed -n 's/^[Dd]ate:[[:space:]]*//p' | tr -d '\r' | head -n1 || true)
        if [ -n "$HDR_DATE" ]; then
          date -u -s "$HDR_DATE" >/dev/null && hwclock --systohc --utc 2>/dev/null || true
          echo "imac-clock-sync: synced via HTTP Date header ($HDR_DATE)"
        fi
      fi
    '';
    serviceConfig.Type = "oneshot";
  };

  systemd.timers.imac-clock-sync = {
    description = "Periodic HTTP/RTC clock drift sync for iMac G3";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15s";
      OnUnitActiveSec = "15min";
      AccuracySec = "5s";
    };
  };

  networking.usePredictableInterfaceNames = false;
  networking.useDHCP = lib.mkDefault true;
  # Use DHCP when plugged into a LAN router, and fall back to 169.254.73.2/16 after 4s on direct Ethernet cable
  networking.dhcpcd.extraConfig = ''
    timeout 4
    profile static_linklocal
    static ip_address=169.254.73.2/16
    static routers=169.254.73.1
    static domain_name_servers=1.1.1.1 8.8.8.8

    interface eth0
    fallback static_linklocal
  '';
  # shortcut: firewall off during LAN bring-up harness, enable nftables/allowedTCPPorts after physical install
  networking.firewall.enable = false;

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
    };
  };

  users.users.root.openssh.authorizedKeys.keys = config.imac.sshAuthorizedKeys;

  # Allow zero-recompile SSH key injection for prebuilt images via kernel cmdline
  # (imac.sshkeyurl=http://HOST:PORT/authorized_keys) or HFS boot volume (:grub:authorized_keys).
  systemd.services.imac-ssh-key-bootstrap = {
    description = "Bootstrap root SSH authorized_keys from kernel cmdline or HFS boot partition";
    wantedBy = [ "multi-user.target" ];
    before = [ "sshd.service" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = with pkgs; [ coreutils curl gnugrep parted util-linux hfsutils ];
    script = ''
      set -eu
      mkdir -p /root/.ssh
      chmod 0700 /root/.ssh
      touch /root/.ssh/authorized_keys
      chmod 0600 /root/.ssh/authorized_keys

      KEY_URL=""
      for arg in $(cat /proc/cmdline 2>/dev/null || true); do
        case "$arg" in
          imac.sshkeyurl=*) KEY_URL="''${arg#imac.sshkeyurl=}" ;;
          imac.liveurl=*)
            if [ -z "$KEY_URL" ]; then
              BASE_URL="''${arg#imac.liveurl=}"
              KEY_URL="''${BASE_URL%/*}/authorized_keys"
            fi
            ;;
        esac
      done

      TMP_KEYS=$(mktemp)
      export HOME=$(mktemp -d)
      trap 'humount >/dev/null 2>&1 || true; rm -rf "$TMP_KEYS" "$HOME"' EXIT

      if [ -n "$KEY_URL" ] && curl -fsSL --max-time 4 --noproxy '*' "$KEY_URL" -o "$TMP_KEYS" 2>/dev/null; then
        grep -E '^ssh-' "$TMP_KEYS" >> /root/.ssh/authorized_keys || true
      fi

      for dev in /dev/sr0 /dev/sda* /dev/sdb*; do
        [ -b "$dev" ] || continue
        if hmount "$dev" >/dev/null 2>&1 || hmount "$dev" 1 >/dev/null 2>&1; then
          if hcopy -r ":grub:authorized_keys" "$TMP_KEYS" >/dev/null 2>&1 || hcopy -r ":authorized_keys" "$TMP_KEYS" >/dev/null 2>&1; then
            grep -E '^ssh-' "$TMP_KEYS" >> /root/.ssh/authorized_keys || true
          fi
          humount >/dev/null 2>&1 || true
        fi
      done

      sort -u -o /root/.ssh/authorized_keys /root/.ssh/authorized_keys
      chmod 0600 /root/.ssh/authorized_keys
    '';
    serviceConfig.Type = "oneshot";
  };

  # Stream kernel logs over UDP netconsole to the harness host once Ethernet gets DHCP
  systemd.services.imac-netconsole = {
    description = "Dynamic UDP netconsole telemetry to harness host";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = with pkgs; [ iproute2 iputils coreutils gnugrep gnused gawk util-linux ];
    script = ''
      set -eu
      LOGHOST=""
      for arg in $(cat /proc/cmdline); do
        case "$arg" in
          imac.loghost=*) LOGHOST="''${arg#imac.loghost=}" ;;
        esac
      done
      if [ -z "$LOGHOST" ]; then
        exit 0
      fi
      HOST_IP="''${LOGHOST%:*}"
      HOST_PORT="''${LOGHOST##*:}"

      DEV=$(ip -4 route get "$HOST_IP" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
      if [ -z "$DEV" ]; then
        DEV=$(ip -4 route show default | awk '{print $5; exit}')
      fi
      if [ -z "$DEV" ]; then
        exit 0
      fi
      LOCAL_IP=$(ip -4 -o addr show dev "$DEV" | awk '{split($4,a,"/"); print a[1]; exit}')
      ping -c 1 -W 2 "$HOST_IP" >/dev/null 2>&1 || true
      GW_IP=$(ip -4 route get "$HOST_IP" | awk '{for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}')
      TARGET_L2="''${GW_IP:-$HOST_IP}"
      ping -c 1 -W 2 "$TARGET_L2" >/dev/null 2>&1 || true
      REMOTE_MAC=$(ip neigh show "$TARGET_L2" dev "$DEV" | awk '{for(i=1;i<=NF;i++) if($i=="lladdr") {print $(i+1); exit}}')

      mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config || true
      mkdir -p /sys/kernel/config/netconsole/harness
      echo 0 > /sys/kernel/config/netconsole/harness/enabled || true
      echo "$DEV" > /sys/kernel/config/netconsole/harness/dev_name
      echo "$LOCAL_IP" > /sys/kernel/config/netconsole/harness/local_ip
      echo "$HOST_IP" > /sys/kernel/config/netconsole/harness/remote_ip
      echo "$HOST_PORT" > /sys/kernel/config/netconsole/harness/remote_port
      if [ -n "$REMOTE_MAC" ]; then
        echo "$REMOTE_MAC" > /sys/kernel/config/netconsole/harness/remote_mac
      fi
      echo 1 > /sys/kernel/config/netconsole/harness/enabled || true
      MSG="<6>imac-g3-nixos: telemetry active on $(hostname) $DEV ($LOCAL_IP -> $HOST_IP:$HOST_PORT)"
      echo "$MSG" > /dev/kmsg || true
      ${pkgs.bash}/bin/bash -c "echo '$MSG' > /dev/udp/$HOST_IP/$HOST_PORT" 2>/dev/null || true
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
  };

  environment.defaultPackages = lib.mkForce [ ];
  environment.systemPackages = with pkgs; [
    parted
    e2fsprogs
    hfsutils
    curl
    zstd
    gnutar
    iproute2
    pciutils
  ];

  # Linux 6.3+ PR_SET_MDWE forbids 32-bit PowerPC ld.so BSS-PLT executable jump stubs (SIGSEGV on exec);
  # a top-level systemd service.d drop-in disables MemoryDenyWriteExecute across all .service units globally.
  systemd.packages = [
    (pkgs.writeTextDir "etc/systemd/system/service.d/10-ppc32-no-mdwe.conf" ''
      [Service]
      MemoryDenyWriteExecute=no
    '')
  ];

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  # Exclude the 446 MB nixpkgs source tree from runtime /etc/nix/registry.json closure
  nix.registry = lib.mkForce { };
  nix.nixPath = lib.mkForce [ ];

  # Replace $out/kernel symlink to 252 MB DWARF-unstripped kernel store path with a stripped 27 MB ELF
  system.systemBuilderCommands = lib.mkAfter ''
    rm -f $out/kernel
    ${pkgs.buildPackages.binutils-unwrapped}/bin/${pkgs.stdenv.cc.targetPrefix}strip \
      --strip-debug ${config.boot.kernelPackages.kernel}/vmlinux -o $out/kernel
    ${pkgs.buildPackages.removeReferencesTo}/bin/remove-references-to \
      -t ${config.boot.kernelPackages.kernel} $out/kernel $out/boot.json
    chmod 0755 $out/kernel
  '';

  system.stateVersion = "25.11";
  };
}
