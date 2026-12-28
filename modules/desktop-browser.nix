{ config, lib, pkgs, ... }:

let
  cfg = config.imac.desktop;

  # Auto-fallback PAC: uses host HTTP/CONNECT proxy (127.0.0.1:8888 or 169.254.73.1:8888) on direct Ethernet cable,
  # and falls back seamlessly to DIRECT whenever plugged into a normal LAN router.
  proxyPac = pkgs.writeText "imac-proxy.pac" ''
    function FindProxyForURL(url, host) {
      if (isPlainHostName(host) ||
          shExpMatch(host, "127.*") ||
          shExpMatch(host, "localhost") ||
          shExpMatch(host, "169.254.*")) {
        return "DIRECT";
      }
      return "PROXY 169.254.73.1:8888; DIRECT";
    }
  '';

  # Apple PowerMac GPUs (such as ATI Rage 128 RL AGP on iMac G3) report PCI class
  # 0x038000 (Display controller) rather than 0x030000 (x86 VGA). Widen fbdev's PCI
  # class mask from 0x00ffffff to 0x00ff0000 so FBDevPciProbe claims 0x03xxxx GPUs.
  xf86videofbdevPpc = pkgs.xorg.xf86videofbdev.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace src/fbdev.c \
        --replace-fail "0x00030000, 0x00ffffff" "0x00030000, 0x00ff0000"
    '';
  });

  # ATI Rage 128 EXA 2D hardware acceleration + 2 KB VRAM hardware cursor + 64-bit G3 FPU stfd UploadToScreen
  # Fixes upstream non-x86 NULL VBIOS crash and uses aty128fb's 1024x768@75Hz (60 kHz) Apple CRT builtin mode.
  xf86videor128Ppc = pkgs.xorg.xf86videor128.overrideAttrs (old: {
    env = (old.env or { }) // {
      NIX_CFLAGS_COMPILE = "-O3 -mcpu=750 -mtune=750";
    };
    patches = (old.patches or [ ]) ++ [
      ../patches/xf86-video-r128-ppc32-novbios-fbdev.patch
    ];
  });

  xorgConf = pkgs.writeText "imac-xorg.conf" ''
    Section "Files"
      ModulePath "${pkgs.xorg.xorgserver}/lib/xorg/modules"
      ModulePath "${xf86videor128Ppc}/lib/xorg/modules"
      ModulePath "${xf86videofbdevPpc}/lib/xorg/modules"
      ModulePath "${pkgs.xorg.xf86inputlibinput}/lib/xorg/modules"
    EndSection

    Section "ServerFlags"
      Option "DontVTSwitch" "false"
      Option "AutoAddDevices" "true"
      Option "AutoEnableDevices" "true"
      Option "BlankTime" "0"
      Option "StandbyTime" "0"
      Option "SuspendTime" "0"
      Option "OffTime" "0"
    EndSection

    Section "InputClass"
      Identifier "libinput pointer catchall"
      MatchIsPointer "on"
      MatchDevicePath "/dev/input/event*"
      Driver "libinput"
    EndSection

    Section "InputClass"
      Identifier "libinput keyboard catchall"
      MatchIsKeyboard "on"
      MatchDevicePath "/dev/input/event*"
      Driver "libinput"
    EndSection

    Section "Device"
      Identifier "ATY Rage128"
      Driver "r128"
      Option "UseFBDev" "true"
      Option "AccelMethod" "EXA"
    EndSection

    Section "Monitor"
      Identifier "iMac G3 CRT"
    EndSection

    Section "Screen"
      Identifier "Default Screen"
      Device "ATY Rage128"
      Monitor "iMac G3 CRT"
      DefaultDepth 24
    EndSection
  '';

  icewmPrefs = pkgs.writeText "icewm-preferences" ''
    Theme="icedesert/default.theme"
    TaskBarShowCPUStatus=1
    TaskBarShowMEMStatus=1
    TaskBarShowNetStatus=1
    TaskBarShowClock=1
    TaskBarShowWorkspaces=0
    WorkspaceNames=" 1 "
    OpaqueMove=0
    OpaqueResize=0
  '';

  icewmMenu = pkgs.writeText "icewm-menu" ''
    prog "Firefox ESR" firefox firefox
    prog "XTerm" xterm xterm -bg black -fg white -fa "DejaVu Sans Mono" -fs 10
  '';

  xsessionScript = pkgs.writeShellScript "imac-xsession" ''
    export DISPLAY=:0
    export HOME="/home/${cfg.user}"
    export USER="${cfg.user}"
    export LOGNAME="${cfg.user}"
    export MOZ_WEBRENDER=1
    export MOZ_ACCELERATED=0
    export GDK_BACKEND=x11
    export PATH="/run/current-system/sw/bin:$PATH"

    mkdir -p "$HOME/.icewm"
    ln -sf ${icewmPrefs} "$HOME/.icewm/preferences"
    ln -sf ${icewmMenu} "$HOME/.icewm/menu"

    ${pkgs.xorg.xset}/bin/xset s off -dpms || true
    ${pkgs.xorg.xsetroot}/bin/xsetroot -solid "#1d3557" || true

    exec ${pkgs.dbus}/bin/dbus-run-session -- ${pkgs.bash}/bin/bash -c '
      ${pkgs.icewm}/bin/icewm-session &
      WM_PID=$!
      sleep 2
      URL="${cfg.startupUrl}"
      if [ -f "$HOME/.startup-url" ]; then
        URL="$(cat "$HOME/.startup-url")"
      fi
      ${pkgs.firefox-esr-ppc32}/bin/firefox "$URL" >/tmp/firefox.log 2>&1 &
      wait "$WM_PID"
    '
  '';
in
{
  options.imac.desktop = {
    user = lib.mkOption {
      type = lib.types.str;
      default = "nixos";
      description = "Unprivileged desktop user running IceWM and Firefox ESR.";
    };
    startupUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://www.webhamster.com/";
      description = "Default URL opened by Firefox ESR on desktop launch (overrideable at runtime via ~/.startup-url).";
    };
  };

  config = {
  # 2 GiB SSD backing swap behind 512 MiB LZO zram so multi-tab Firefox never OOMs on 512 MB SDRAM
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 2048;
      priority = 10;
    }
  ];

  users.users.${cfg.user} = {
    isNormalUser = true;
    uid = 1000;
    extraGroups = [ "video" "input" "audio" "tty" ];
  };

  services.dbus.enable = true;
  xdg.mime.enable = true;

  fonts.fontconfig.enable = true;
  fonts.packages = with pkgs; [
    dejavu_fonts
    freefont_ttf
  ];

  environment.etc."imac-proxy.pac".source = proxyPac;
  environment.etc."X11/xorg.conf".source = xorgConf;

  # Ensure Xorg finds xkbcomp in PATH when compiling XKB keymaps
  systemd.services.imac-desktop = {
    description = "iMac G3 X11 Desktop (IceWM + Firefox ESR on ATI Rage 128 EXA)";
    after = [ "systemd-user-sessions.service" "network.target" "dbus.service" "imac-zram.service" "imac-clock-sync.service" "imac-audio-init.service" ];
    wantedBy = [ "multi-user.target" ];
    path = with pkgs; [
      coreutils
      util-linux
      procps
      xorg.xorgserver
      xorg.xauth
      xorg.xset
      xorg.xkbcomp
    ];
    script = ''
      set -eu
      export XAUTHORITY="/home/${cfg.user}/.Xauthority"
      mkdir -p /tmp/.X11-unix
      chmod 1777 /tmp/.X11-unix
      rm -f /tmp/.X0-lock /tmp/.X11-unix/X0 "$XAUTHORITY"
      touch "$XAUTHORITY"
      COOKIE="$(mcookie)"
      xauth -f "$XAUTHORITY" add :0 . "$COOKIE"
      chown "${cfg.user}:users" "$XAUTHORITY"
      chmod 0600 "$XAUTHORITY"

      chvt 7 || true
      ${pkgs.xorg.xorgserver}/bin/Xorg :0 vt7 -nolisten tcp -noreset \
        -auth "$XAUTHORITY" \
        -config ${xorgConf} \
        -xkbdir ${pkgs.xkeyboard_config}/etc/X11/xkb \
        -logfile /var/log/Xorg.0.log &
      X_PID=$!

      for _ in $(seq 1 40); do
        if DISPLAY=:0 XAUTHORITY="$XAUTHORITY" ${pkgs.xorg.xset}/bin/xset q >/dev/null 2>&1; then
          break
        fi
        sleep 0.5
      done

      runuser -u "${cfg.user}" -- env XAUTHORITY="$XAUTHORITY" DISPLAY=:0 ${xsessionScript} &
      SESS_PID=$!
      wait "$X_PID"
    '';
    serviceConfig = {
      Restart = "on-failure";
      RestartSec = 3;
    };
  };

  # Unmute Apple Screamer Master/Headphone/Speaker PCM at boot after snd-powermac loads
  systemd.services.imac-audio-init = {
    description = "Initialize Apple Screamer ALSA mixer levels";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" ];
    wants = [ "systemd-modules-load.service" ];
    path = [ pkgs.alsa-utils ];
    script = ''
      amixer -c 0 sset Master 80% unmute 2>/dev/null || true
      amixer -c 0 sset Headphone 80% unmute 2>/dev/null || true
      amixer -c 0 sset Speaker 80% unmute 2>/dev/null || true
      amixer -c 0 sset "Auto Mute" off 2>/dev/null || true
    '';
    serviceConfig.Type = "oneshot";
  };

  environment.systemPackages = with pkgs; [
    firefox-esr-ppc32
    icewm
    xterm
    scrot
    alsa-utils
    xorg.xinit
    xorg.xauth
    xorg.xset
    xorg.xsetroot
    xorg.xwd
    xorg.xwininfo
    xorg.xdpyinfo
    xorg.x11perf
  ];
  };
}
