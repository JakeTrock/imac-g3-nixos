{
  description = "NixOS PowerPC 32-bit (ppc32) port & dual-boot harness for iMac G3 DV";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/b6018f87da91d19d0ab4cf979885689b469cdd41";
  };

  outputs = { self, nixpkgs }:
    let
      buildSystems = [ "aarch64-linux" "x86_64-linux" ];
      forAllBuildSystems = nixpkgs.lib.genAttrs buildSystems;

      ppc32Overlay = final: prev: {
        # Reuse glibc cross-stdenv for setuid wrappers instead of compiling a second musl GCC
        pkgsStatic = prev;

        # Single-core G3 does not need Intel TBB threading in libblake3
        libblake3 = prev.libblake3.override { useTBB = false; };

        # libvpx lacks a 32-bit big-endian powerpc-linux-gcc assembly target; use generic-gnu C
        libvpx =
          if prev.stdenv.hostPlatform.isPower && prev.stdenv.hostPlatform.is32bit then
            prev.libvpx.overrideAttrs (old: {
              configureFlags = map (f: if f == "--target=powerpc-linux-gcc" then "--target=generic-gnu" else f) old.configureFlags;
            })
          else
            prev.libvpx;

        # Skip Valgrind & QEMU-emulated GObject Introspection across GTK/X11 ppc32 cross-builds
        libdrm = prev.libdrm.override { withValgrind = false; };
        alsa-utils = prev.alsa-utils.override {
          withPipewireLib = false;
          alsa-plugins = final.runCommand "empty-alsa-plugins" { } "mkdir -p $out/lib/alsa-lib";
        };
        gobject-introspection = prev.gobject-introspection.overrideAttrs (old: {
          meta = old.meta // { badPlatforms = (old.meta.badPlatforms or [ ]) ++ [ "powerpc-linux" ]; };
        });
        gobject-introspection-unwrapped = prev.gobject-introspection-unwrapped.overrideAttrs (old: {
          meta = old.meta // { badPlatforms = (old.meta.badPlatforms or [ ]) ++ [ "powerpc-linux" ]; };
        });
        at-spi2-core =
          if prev.stdenv.hostPlatform.isPower && prev.stdenv.hostPlatform.is32bit then
            (prev.at-spi2-core.override { withIntrospection = false; }).overrideAttrs (old: {
              mesonFlags = (old.mesonFlags or [ ]) ++ [ "-Dintrospection=disabled" ];
            })
          else
            prev.at-spi2-core;

        # Lean X11-only GTK3 & cross-safe librsvg loaders.cache on 32-bit PowerPC
        gtk3 =
          if prev.stdenv.hostPlatform.isPower && prev.stdenv.hostPlatform.is32bit then
            (prev.gtk3.override {
              trackerSupport = false;
              cupsSupport = false;
              broadwaySupport = false;
              waylandSupport = false;
              compileSchemas = false;
            }).overrideAttrs (old: {
              mesonFlags = (old.mesonFlags or [ ]) ++ [ "-Dwayland_backend=false" ];
              postInstall = (old.postInstall or "") + ''
                schemaDir="$out/share/gsettings-schemas/$name/glib-2.0/schemas"
                if [ -d "$schemaDir" ]; then
                  ${final.buildPackages.glib.dev}/bin/glib-compile-schemas "$schemaDir"
                fi
              '';
            })
          else
            prev.gtk3;

        librsvg =
          if prev.stdenv.hostPlatform.isPower && prev.stdenv.hostPlatform.is32bit then
            prev.librsvg.overrideAttrs (_: {
              doCheck = false;
              postInstall = ''
                GDK_PIXBUF="$out/${final.gdk-pixbuf.binaryDir}"
                mkdir -p "$GDK_PIXBUF"
                sed \
                  -e "s|${final.lib.getLib final.buildPackages.gdk-pixbuf}|${final.lib.getLib final.gdk-pixbuf}|g" \
                  -e "s|${final.lib.getLib final.buildPackages.librsvg}|$out|g" \
                  "${final.lib.getLib final.buildPackages.librsvg}/${final.gdk-pixbuf.binaryDir}/loaders.cache" \
                  > "$GDK_PIXBUF/loaders.cache"
              '';
            })
          else
            prev.librsvg;

        # Cross-compiled Firefox 140 ESR for 32-bit Big-Endian PowerPC 750 (iMac G3)
        # Includes Skia ARGB32/RasterPipeline + WebRender SWGL big-endian swizzle patch
        firefox-esr-ppc32 =
          let
            dummyWasi = final.emptyDirectory // { targetPrefix = ""; };
            dummyGtkMod = final.emptyDirectory // { gtkModule = ""; };
            unwrapped = (prev.firefox-esr-140-unwrapped.override {
              pkgs = final // {
                rust = {
                  override = _: {
                    packages.stable = final.buildPackages.rust.packages.stable // {
                      rustc = final.buildPackages.rust.packages.stable.rustc // {
                        llvmPackages = final.llvmPackages_21;
                      };
                    };
                  };
                };
              };
              gtk3 = final.gtk3;
              crashreporterSupport = false;
              webrtcSupport = false;
              pipewireSupport = false;
              waylandSupport = false;
              pulseaudioSupport = false;
              jackSupport = false;
              sndioSupport = false;
              alsaSupport = true;
              gssSupport = false;
              geolocationSupport = false;
              ffmpegSupport = false;
              pkgsCross = {
                wasi32 = {
                  llvmPackages.libcxx = dummyWasi;
                  stdenv.cc = dummyWasi;
                };
              };
            }).overrideAttrs (old: {
              doInstallCheck = false;
              patches = (old.patches or [ ]) ++ [
                ./patches/firefox-140-bigendian-skia-swgl.patch
                ./patches/firefox-140-ppc32-rust-atomics.patch
              ];
              postPatch = (old.postPatch or "") + ''
                printf '{"files":{}}\n' > third_party/rust/wgpu-hal/.cargo-checksum.json
                printf '{"files":{}}\n' > third_party/rust/wgpu-core/.cargo-checksum.json
                # Keep crate-local ThinLTO + -Wl,--gc-sections inside 8 GiB builder RAM (avoid 4.5 GiB/proc bitcode + single-CGU spikes on glean/style)
                substituteInPlace config/makefiles/rust.mk \
                  --replace-fail 'cargo_rustc_flags += -Clto$(if $(filter full,$(MOZ_LTO_RUST_CROSS)),=fat)' \
                                 '# crate-local ThinLTO + ld.bfd --gc-sections' \
                  --replace-fail 'RUSTFLAGS += -Cembed-bitcode=yes' \
                                 '# no cross-crate bitcode' \
                  --replace-fail '$(TARGET_RECIPES) $(HOST_RECIPES): RUSTFLAGS += -C codegen-units=1' \
                                 '$(TARGET_RECIPES): RUSTFLAGS += -C codegen-units=4'
                # Actually omit unwind tables when --disable-frame-pointers / --disable-crashreporter are set (saves ~13 MiB .eh_frame)
                substituteInPlace build/moz.configure/toolchain.configure \
                  --replace-fail 'disable=["-fomit-frame-pointer", "-funwind-tables"]' \
                                 'disable=["-fomit-frame-pointer", "-fno-unwind-tables", "-fno-asynchronous-unwind-tables"]'
              '';
              env = (old.env or { }) // {
                # Schedule for PowerPC 750 (G3: dual integer ALU + FPU + folded BPU, 32 KiB L1 I/D, 512 KiB L2).
                # Compact cold DOM/WebIDL glue with -Os for the 32 KiB L1 I-cache while SpiderMonkey (MOZ_JS_OPTIMIZE_FLAGS),
                # Skia blitters (skia_opt_flags), and SWGL software WebRender (cc-rs CXXFLAGS_*) build at -O3 -mcpu=750.
                MOZ_OPTIMIZE_FLAGS = "-Os -mcpu=750 -mtune=750 -fomit-frame-pointer";
                NIX_CFLAGS_COMPILE_powerpc_unknown_linux_gnu = "-mcpu=750 -mtune=750 -fomit-frame-pointer -fno-unwind-tables -fno-asynchronous-unwind-tables";
                CFLAGS_powerpc_unknown_linux_gnu = "-O3 -mcpu=750 -mtune=750 -fomit-frame-pointer";
                CXXFLAGS_powerpc_unknown_linux_gnu = "-O3 -mcpu=750 -mtune=750 -fomit-frame-pointer";
                NIX_CFLAGS_LINK_powerpc_unknown_linux_gnu = "-latomic -Wl,--gc-sections -Wl,-O2";
              };
              preConfigure =
                (builtins.replaceStrings
                  [ "export WASM_CC=" "export WASM_CXX=" ]
                  [ "# WASM_CC=" "# WASM_CXX=" ]
                  old.preConfigure)
                + ''
                  REAL_RUSTC="$(command -v rustc)"
                  cat > "$TMPDIR/ppc750-rustc" <<EOF
                  #!/bin/sh
                  case " \$* " in
                    *" --target powerpc-unknown-linux-gnu "*|*" --target=powerpc-unknown-linux-gnu "*)
                      exec "$REAL_RUSTC" -C target-cpu=750 -C force-frame-pointers=no "\$@"
                      ;;
                    *)
                      exec "$REAL_RUSTC" "\$@"
                      ;;
                  esac
                  EOF
                  chmod +x "$TMPDIR/ppc750-rustc"
                  export RUSTC="$TMPDIR/ppc750-rustc"
                '';
              configureFlags =
                (builtins.filter
                  (f:
                    !(prev.lib.hasPrefix "--with-wasi-sysroot=" f)
                    && !(prev.lib.hasPrefix "--enable-default-toolkit=" f)
                    && !(prev.lib.hasPrefix "--enable-optimize" f)
                    && !(builtins.elem f [
                      "--enable-alsa"
                      "--disable-alsa"
                      "--enable-jack"
                      "--disable-jack"
                      "--enable-pulseaudio"
                      "--disable-pulseaudio"
                      "--enable-sndio"
                      "--disable-sndio"
                      "--disable-ffmpeg"
                      "--disable-release"
                      "--enable-release"
                      "--enable-necko-wifi"
                      "--disable-necko-wifi"
                      "--enable-negotiateauth"
                      "--disable-negotiateauth"
                    ])
                  )
                  old.configureFlags)
                ++ [
                  "--enable-release"
                  "--enable-optimize"
                  "--disable-cargo-incremental"
                  "--disable-frame-pointers"
                  "--enable-strip"
                  "--enable-install-strip"
                  "--enable-default-toolkit=cairo-gtk3-x11-only"
                  "--enable-ffmpeg"
                  "--enable-linker=bfd"
                  "--enable-audio-backends=alsa"
                  "--without-wasm-sandboxed-libraries"
                  "--disable-webspeech"
                  "--disable-necko-wifi"
                  "--disable-negotiateauth"
                ];
            });
            wrapLean = prev.wrapFirefox.override {
              libva = final.emptyDirectory;
              libgbm = final.emptyDirectory;
              cups = final.emptyDirectory;
              vulkan-loader = final.emptyDirectory;
              libpulseaudio = final.emptyDirectory;
              libcanberra-gtk3 = dummyGtkMod;
              speechd-minimal = final.emptyDirectory;
            };
          in
          wrapLean unwrapped {
            pname = "firefox-esr";
            useGlvnd = false;
            cfg = {
              speechSynthesisSupport = false;
              ffmpegSupport = false;
            };
            extraPrefs = ''
              // Big-endian PowerPC 750 (iMac G3 DV 400MHz, 512 MB RAM, Rage 128 X11 fbdev) tuning
              defaultPref("gfx.webrender.all", true);
              defaultPref("gfx.webrender.software", true);
              defaultPref("gfx.webrender.max-partial-present-rects", 1);
              defaultPref("layers.acceleration.disabled", false);
              defaultPref("fission.autostart", false);
              defaultPref("dom.ipc.processCount", 1);
              defaultPref("dom.ipc.processPrelaunch.enabled", false);
              defaultPref("browser.newtab.preload", false);
              defaultPref("browser.newtabpage.enabled", false);
              defaultPref("browser.newtabpage.activity-stream.feeds.telemetry", false);
              defaultPref("browser.newtabpage.activity-stream.feeds.topsites", false);
              defaultPref("extensions.pocket.enabled", false);
              defaultPref("browser.cache.memory.capacity", 32768);
              defaultPref("image.mem.decode_bytes_at_a_time", 16384);
              defaultPref("browser.tabs.unloadOnLowMemory", true);
              defaultPref("browser.sessionstore.interval", 60000);
              defaultPref("browser.sessionstore.resume_from_crash", false);
              defaultPref("toolkit.cosmeticAnimations.enabled", false);
              defaultPref("ui.prefersReducedMotion", 0);
              defaultPref("browser.shell.checkDefaultBrowser", false);
              defaultPref("browser.aboutwelcome.enabled", false);
              defaultPref("trailhead.firstrun.didSeeAboutWelcome", true);
              defaultPref("datareporting.policy.dataSubmissionEnabled", false);
              defaultPref("datareporting.healthreport.uploadEnabled", false);
              defaultPref("toolkit.telemetry.enabled", false);
              defaultPref("app.shield.optoutstudies.enabled", false);
              defaultPref("media.autoplay.default", 0);
              defaultPref("media.autoplay.blocking_policy", 0);
              pref("network.proxy.type", 2);
              pref("network.proxy.autoconfig_url", "data:application/x-ns-proxy-autoconfig;charset=utf-8,function%20FindProxyForURL(u%2Ch)%7Bif(isPlainHostName(h)%7C%7CshExpMatch(h%2C%22127.*%22)%7C%7CshExpMatch(h%2C%22localhost%22)%7C%7CshExpMatch(h%2C%22169.254.*%22))return%20%22DIRECT%22%3Breturn%20%22PROXY%20127.0.0.1%3A8888%3B%20PROXY%20169.254.73.1%3A8888%3B%20DIRECT%22%3B%7D");
            '';
          };

        # libressl fails on 32-bit PowerPC assembly/types; GNU netcat has zero SSL dependency
        netcat = prev.netcat-gnu;

        # Drop dnstap/protobuf from bind.host so we do not cross-compile protobuf for `host`
        bind = (prev.bind.override {
          fstrm = null;
          protobufc = null;
          enableGSSAPI = false;
        }).overrideAttrs (old: {
          configureFlags = builtins.filter (f: f != "--enable-dnstap") old.configureFlags;
        });

        # 32-bit PowerPC lacks native 64-bit hardware atomics; link libatomic across all Nix C++ Meson components
        nix =
          if prev.stdenv.hostPlatform.isPower && prev.stdenv.hostPlatform.is32bit then
            prev.nix.overrideAllMesonComponents (_: old: {
              env = (old.env or { }) // {
                NIX_CFLAGS_LINK = "-latomic";
              };
            })
          else
            prev.nix;

        # Classic HFS formatting & tbxi blessing utility for New World Apple_Bootstrap
        hfsutils = prev.stdenv.mkDerivation {
          pname = "hfsutils";
          version = "3.2.6";
          src = prev.fetchurl {
            url = "http://deb.debian.org/debian/pool/main/h/hfsutils/hfsutils_3.2.6.orig.tar.gz";
            hash = "sha256-vJ0i1tJSuSDsnN8Y4At2VaYYmz809C5Y1bsVKVcomEA=";
          };
          nativeBuildInputs = [ prev.buildPackages.updateAutotoolsGnuConfigScriptsHook ];
          postPatch = ''
            sed -i "s|ar rc|${prev.stdenv.cc.targetPrefix}ar rc|g" libhfs/Makefile.in librsrc/Makefile.in
          '';
          configureFlags = [ "--without-tcl" "--without-tk" ];
          env.NIX_CFLAGS_COMPILE = "-std=gnu89 -Wno-implicit-int -Wno-implicit-function-declaration -Wno-int-conversion";
          preInstall = "mkdir -p $out/bin $out/man/man1";
        };

        # Lightweight shell replacement for Rust switch-to-configuration-ng so live SSH upgrades
        # work without cross-compiling rustc from source
        switch-to-configuration-ng = prev.writeShellApplication {
          name = "switch-to-configuration-ng";
          runtimeInputs = with final; [ coreutils nix ];
          text = ''
            ACTION="''${1:-switch}"
            if [ -z "''${TOPLEVEL:-}" ]; then
              echo "TOPLEVEL not set" >&2
              exit 1
            fi
            if [ -n "''${PRE_SWITCH_CHECK:-}" ] && [ -x "''${PRE_SWITCH_CHECK:-}" ]; then
              "$PRE_SWITCH_CHECK" "$TOPLEVEL" "$ACTION"
            fi
            case "$ACTION" in
              dry-activate)
                echo "Would activate $TOPLEVEL"
                ;;
              boot)
                "$INSTALL_BOOTLOADER" "$TOPLEVEL"
                ;;
              test)
                "$TOPLEVEL/activate"
                "''${SYSTEMD}/bin/systemctl" daemon-reload || true
                "''${SYSTEMD}/bin/systemctl" start --no-block multi-user.target || true
                ;;
              switch|*)
                "$INSTALL_BOOTLOADER" "$TOPLEVEL"
                "$TOPLEVEL/activate"
                "''${SYSTEMD}/bin/systemctl" daemon-reload || true
                "''${SYSTEMD}/bin/systemctl" start --no-block multi-user.target || true
                ;;
            esac
          '';
        };

        # GRUB 2.12 cross-built for PowerPC IEEE-1275 (New World Open Firmware 3.x)
        grub2-ieee1275 = prev.grub2.overrideAttrs (old: {
          pname = "grub-ieee1275";
          patches = (old.patches or [ ]) ++ [
            ./patches/grub-macrisc-pmac32.patch
          ];
          configureFlags = (builtins.filter (f: f != "--enable-grub-mount") (old.configureFlags or [ ])) ++ [
            "--with-platform=ieee1275"
            "--target=powerpc"
            "--program-prefix="
            "--disable-werror"
            "--disable-grub-mount"
          ];
          grubTarget = "powerpc-ieee1275";
        });

        # Self-contained IEEE-1275 GRUB ELF embedding APM, HFS/HFS+, ext4, ISO9660, and OF TFTP/HTTP
        grub2-ieee1275-elf =
          let
            # Embedded rescue-mode config runs before `normal` loads; GRUB then enters normal ($prefix/grub.cfg)
            earlyCfg = prev.writeText "grub-early.cfg" ''
              search --no-floppy --file --set=root /grub/grub.cfg
              set prefix=($root)/grub
            '';
            flattenElf = prev.writeText "flatten-elf32.c" ''
              #include <stdint.h>
              #include <stdio.h>
              #include <stdlib.h>
              #include <string.h>
              static uint16_t r16(const uint8_t *p) { return ((uint16_t)p[0] << 8) | p[1]; }
              static uint32_t r32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3]; }
              static void w16(uint8_t *p, uint16_t v) { p[0] = v >> 8; p[1] = v & 0xff; }
              static void w32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = (v >> 16) & 0xff; p[2] = (v >> 8) & 0xff; p[3] = v & 0xff; }
              int main(int argc, char **argv) {
                if (argc != 3) return 1;
                FILE *f = fopen(argv[1], "rb");
                if (!f) return 1;
                fseek(f, 0, SEEK_END);
                long sz = ftell(f);
                fseek(f, 0, SEEK_SET);
                uint8_t *d = calloc(1, sz);
                if (fread(d, 1, sz, f) != (size_t)sz) return 1;
                fclose(f);
                uint32_t entry = r32(d + 24), phoff = r32(d + 28);
                uint16_t phentsz = r16(d + 42), phnum = r16(d + 44);
                uint32_t base = 0xffffffffU, end = 0;
                for (uint16_t i = 0; i < phnum; i++) {
                  const uint8_t *ph = d + phoff + i * phentsz;
                  if (r32(ph) != 1) continue;
                  uint32_t v = r32(ph + 8), m = r32(ph + 20);
                  if (v < base) base = v;
                  if (v + m > end) end = v + m;
                }
                uint32_t total = end - base, doff = 0x1000;
                uint8_t *out = calloc(1, doff + total);
                memcpy(out, d, 16);
                w16(out + 16, 2); w16(out + 18, 20); w32(out + 20, 1);
                w32(out + 24, entry); w32(out + 28, 52); w32(out + 32, 0);
                w32(out + 36, 0); w16(out + 40, 52); w16(out + 42, 32);
                w16(out + 44, 1); w16(out + 46, 0); w16(out + 48, 0); w16(out + 50, 0);
                uint8_t *oph = out + 52;
                w32(oph + 0, 1); w32(oph + 4, doff); w32(oph + 8, base); w32(oph + 12, base);
                w32(oph + 16, total); w32(oph + 20, total); w32(oph + 24, 7); w32(oph + 28, 0x1000);
                for (uint16_t i = 0; i < phnum; i++) {
                  const uint8_t *ph = d + phoff + i * phentsz;
                  if (r32(ph) != 1) continue;
                  uint32_t poff = r32(ph + 4), v = r32(ph + 8), fsz = r32(ph + 16);
                  memcpy(out + doff + (v - base), d + poff, fsz);
                }
                FILE *of = fopen(argv[2], "wb");
                if (!of || fwrite(out, 1, doff + total, of) != doff + total) return 1;
                fclose(of);
                return 0;
              }
            '';
          in
          prev.runCommand "grub-ieee1275-elf" {
            nativeBuildInputs = [ final.buildPackages.grub2 final.buildPackages.stdenv.cc ];
          } ''
            mkdir -p $out
            grub-mkimage \
              -d ${final.grub2-ieee1275}/lib/grub/powerpc-ieee1275 \
              -O powerpc-ieee1275 \
              -c ${earlyCfg} \
              -p /grub \
              -o grub-raw.elf \
              normal configfile search search_fs_file search_fs_uuid search_label \
              part_apple part_msdos part_gpt hfs hfsplus ext2 iso9660 squash4 \
              linux reboot halt echo test ls cat sleep ofnet net tftp http boot
            cc -O2 ${flattenElf} -o $out/flatten-elf32
            $out/flatten-elf32 grub-raw.elf $out/grub.elf
            chmod 0755 $out/grub.elf
          '';

        pmac-boot-elf =
          let
            lds = prev.writeText "pmac-boot.lds" ''
              ENTRY(_start)
              SECTIONS {
                . = 0x00c00000;
                .text : { *(.text.start) *(.text*) }
                .rodata : { *(.rodata*) *(.sdata2*) }
                .data : { *(.data*) *(.got*) *(.sdata*) }
                .bss : { *(.sbss*) *(.bss*) *(COMMON) }
                /DISCARD/ : { *(.note*) *(.comment*) *(.eh_frame*) }
              }
            '';
          in
          prev.runCommand "pmac-boot-elf" {
            depsBuildBuild = [ final.buildPackages.stdenv.cc ];
            nativeBuildInputs = [ final.stdenv.cc ];
          } ''
            mkdir -p $out
            ${final.stdenv.cc.targetPrefix}cc -O2 -m32 -mcpu=750 -fno-PIC -ffreestanding -fno-builtin -fno-stack-protector \
              -nostdlib -static -Wl,--build-id=none,-N,-T,${lds} \
              ${./modules/pmac-boot.c} -o pmac-boot-raw.elf
            ${final.grub2-ieee1275-elf}/flatten-elf32 pmac-boot-raw.elf $out/pmac-boot.elf
            chmod 0755 $out/pmac-boot.elf
          '';
      };

      mkImacSystem = { buildSystem, extraModules ? [ ] }:
        nixpkgs.lib.nixosSystem {
          modules = [
            ./modules/imac-g3-hardware.nix
            ./modules/apple-bootstrap.nix
            ./modules/desktop-browser.nix
            ({ ... }: {
              nixpkgs.buildPlatform = buildSystem;
              nixpkgs.overlays = [ ppc32Overlay ];
              networking.hostName = "imac-g3";
              fileSystems."/" = {
                device = "/dev/disk/by-label/nixos";
                fsType = "ext4";
                options = [ "noatime" ];
              };
            })
          ] ++ extraModules;
        };

      mkImacInstaller = { buildSystem, extraModules ? [ ] }:
        nixpkgs.lib.nixosSystem {
          modules = [
            ./modules/imac-g3-hardware.nix
            ./modules/live-installer.nix
            ({ ... }: {
              nixpkgs.buildPlatform = buildSystem;
              nixpkgs.overlays = [ ppc32Overlay ];
              networking.hostName = "imac-g3-installer";
              environment.etc."install-dualboot.sh" = {
                source = ./harness/install-dualboot.sh;
                mode = "0755";
              };
            })
          ] ++ extraModules;
        };

      mkBundle = { buildSystem, targetCfg, installerCfg, name ? "imac-g3-harness-bundle" }:
        let
          nativePkgs = nixpkgs.legacyPackages.${buildSystem};
          crossPkgs = import nixpkgs {
            localSystem = buildSystem;
            crossSystem = { config = "powerpc-unknown-linux-gnu"; };
            overlays = [ ppc32Overlay ];
          };
          targetSys = targetCfg.config.system.build.toplevel;
          installerTop = installerCfg.config.system.build.toplevel;
          installerKernel = "${installerTop}/kernel";
          installerInitrd = "${installerCfg.config.system.build.initialRamdisk}/initrd";
          installerSquashfs = installerCfg.config.system.build.liveSquashfs;
          grubElf = "${crossPkgs.grub2-ieee1275-elf}/grub.elf";
          pmacBootElf = "${crossPkgs.pmac-boot-elf}/pmac-boot.elf";
          nativeHfsutils = (import nixpkgs { system = buildSystem; overlays = [ ppc32Overlay ]; }).hfsutils;
          targetClosure = nativePkgs.closureInfo { rootPaths = [ targetSys ]; };
        in
        nativePkgs.runCommand name {
          nativeBuildInputs = with nativePkgs; [ parted gnutar zstd nativeHfsutils ];
        } ''
          export HOME="$TMPDIR"
          mkdir -p $out/netboot $out/http

          cp ${grubElf} $out/netboot/grub.elf
          cp ${pmacBootElf} $out/netboot/pmac-boot.elf
          cp ${installerKernel} $out/netboot/vmlinux
          cp ${installerInitrd} $out/netboot/initrd
          cp ${installerSquashfs} $out/http/live-store.squashfs

          KPARAMS="${toString installerCfg.config.boot.kernelParams}"
          echo "init=${installerTop}/init $KPARAMS" > $out/netboot/cmdline.txt
          echo "init=${installerTop}/init $KPARAMS imac.liveurl=http://10.0.2.2:18080/live-store.squashfs imac.loghost=10.0.2.2:6666" > $out/netboot/qemu-cmdline.txt

          cat > $out/netboot/grub.cfg <<EOF
set timeout=1
set default=0

menuentry "NixOS PowerPC Live Network Installer" {
  echo "Loading NixOS PowerPC Live Installer kernel..."
  linux (\$root)/grub/vmlinux init=${installerTop}/init $KPARAMS imac.liveurl=http://10.0.2.2:18080/live-store.squashfs imac.loghost=10.0.2.2:6666
  echo "Loading NixOS PowerPC Live Installer initrd..."
  initrd (\$root)/grub/initrd
}
EOF

          # Pack target SSD system closure as a single zstd tarball + DB registration for fast HTTP streaming
          cp ${targetClosure}/registration $out/http/registration
          echo "${targetSys}" > $out/http/toplevel
          tar --owner=0 --group=0 --numeric-owner -cf - \
            --files-from=${targetClosure}/store-paths \
            | zstd -T0 -3 > $out/http/target-store.tar.zst

          # Build an APM + blessed HFS bootable installer disk/USB/CD image (works in QEMU & USB/CD fallback)
          IMG="$out/installer-boot.img"
          KSIZE=$(stat -c%s "$out/netboot/vmlinux")
          ISIZE=$(stat -c%s "$out/netboot/initrd")
          MIB=$(( (KSIZE + ISIZE) / 1048576 + 48 ))
          truncate -s "''${MIB}M" "$IMG"
          parted -s "$IMG" mklabel mac
          parted -s "$IMG" mkpart "NixOS_Installer" hfs 1MiB "$((MIB - 1))MiB"

          cat > BootX <<'EOF'
<CHRP-BOOT>
<COMPATIBLE>MacRISC MacRISC3 MacRISC4</COMPATIBLE>
<DESCRIPTION>NixOS PowerPC Live Installer</DESCRIPTION>
<BOOT-SCRIPT>
cr ." Booting NixOS PowerPC Live Installer..." cr
boot cd:2,\grub\pmac-boot.elf
</BOOT-SCRIPT>
</CHRP-BOOT>
EOF

          hformat -f -l "NixOS_Inst" "$IMG" 1 >/dev/null
          hmount "$IMG" 1 >/dev/null
          hmkdir ":System"
          hmkdir ":System:Library"
          hmkdir ":System:Library:CoreServices"
          hmkdir ":grub"
          hcopy -r BootX ":System:Library:CoreServices:BootX"
          hattrib -t tbxi -c chrp ":System:Library:CoreServices:BootX"
          hattrib -b ":System:Library:CoreServices"
          hcopy -r "$out/netboot/pmac-boot.elf" ":grub:pmac-boot.elf"
          hcopy -r "$out/netboot/qemu-cmdline.txt" ":grub:cmdline.txt"
          hcopy -r "$out/netboot/grub.elf" ":grub:grub.elf"
          hcopy -r "$out/netboot/grub.cfg" ":grub:grub.cfg"
          hcopy -r "$out/netboot/vmlinux" ":grub:vmlinux"
          hcopy -r "$out/netboot/initrd" ":grub:initrd"
          humount >/dev/null
          parted -s "$IMG" set 2 boot on
        '';

    in
    {
      overlays.default = ppc32Overlay;

      nixosConfigurations = {
        # Default Apple Silicon / ARM64 Linux cross-builder configurations
        imac-g3 = mkImacSystem { buildSystem = "aarch64-linux"; };
        imac-g3-installer = mkImacInstaller { buildSystem = "aarch64-linux"; };

        # x86_64 Linux / WSL2 / Intel Mac Docker cross-builder configurations
        imac-g3-x86_64 = mkImacSystem { buildSystem = "x86_64-linux"; };
        imac-g3-installer-x86_64 = mkImacInstaller { buildSystem = "x86_64-linux"; };
      };

      packages = forAllBuildSystems (buildSystem:
        let
          crossPkgs = import nixpkgs {
            localSystem = buildSystem;
            crossSystem = { config = "powerpc-unknown-linux-gnu"; };
            overlays = [ ppc32Overlay ];
          };
          targetCfg = mkImacSystem { inherit buildSystem; };
          installerCfg = mkImacInstaller { inherit buildSystem; };
          cleanKeyModule = ({ lib, ... }: {
            imac.sshAuthorizedKeys = lib.mkForce [ ];
          });
        in
        {
          targetSys = targetCfg.config.system.build.toplevel;
          grub-elf = crossPkgs.grub2-ieee1275-elf;
          pmac-boot-elf = crossPkgs.pmac-boot-elf;
          firefox-esr-ppc32 = crossPkgs.firefox-esr-ppc32;

          # Local Stage 1 & Stage 2 bundle (embeds local harness/ssh/id_ed25519.pub if present)
          harness-bundle = mkBundle {
            inherit buildSystem targetCfg installerCfg;
          };

          # Distributable release bundle with zero baked-in SSH keys (keys are injected at runtime via HTTP or HFS)
          release-bundle = mkBundle {
            inherit buildSystem;
            name = "imac-g3-release-bundle";
            targetCfg = mkImacSystem { inherit buildSystem; extraModules = [ cleanKeyModule ]; };
            installerCfg = mkImacInstaller { inherit buildSystem; extraModules = [ cleanKeyModule ]; };
          };
        }
      );
    };
}
