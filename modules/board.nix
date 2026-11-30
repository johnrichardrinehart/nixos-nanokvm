# Sipeed NanoKVM Lite/Full (SG2002, "cube" carrier) on mixos.
#
# `boardPkgs` is the riscv64 glibc package set with nixos-nanokvm's overlay
# (kernel, DTB, FIP, U-Boot); userspace comes from its pkgsStatic.
{
  config,
  lib,
  pkgs,
  boardPkgs,
  ...
}:
let
  cfg = config.nanokvm;
  ab = config.nanokvm.ab;
  layout = import ../lib/layout.nix { inherit (ab) slotSizeMiB disk; };
  hex = n: "0x${lib.toLower (lib.toHexString n)}";
  c906l = import ../lib/c906l.nix;

  # Linux must never map the C906L's region (lib/c906l.nix): reserved no-map
  # in the device tree it boots with.
  #
  # The LT6911 HDMI bridge's interrupt output (LT-INT in Sipeed's firmware)
  # is GPIOE1, the PWR_GPIO1 pad, whose reset mux is already GPIO. As
  # hpd-gpios, it lets the lt6911uxe driver read the mode of an LT6911UXE
  # when the input changes; an LT6911UXC ignores it and is polled.
  fdt =
    pkgs.buildPackages.runCommand "sg2002-cube-c906l.dtb"
      { nativeBuildInputs = [ pkgs.buildPackages.dtc ]; }
      ''
        cp ${boardPkgs.sg2002-dtb-mainline-cube} $out
        chmod u+w $out
        node=/reserved-memory/c906l@${lib.toLower (lib.toHexString c906l.base)}
        fdtput -c $out $node
        fdtput -t x $out $node reg ${lib.toHexString c906l.base} ${lib.toHexString c906l.size}
        fdtput -t s $out $node no-map ""

        porte=/soc/gpio@5021000/gpio-controller@0
        last=$(dtc -I dtb -O dts $out 2>/dev/null | sed -n 's/.*phandle = <\(0x[0-9a-f]*\)>.*/\1/p' | sort -u | while read -r p; do echo $((p)); done | sort -n | tail -n 1)
        phandle=$((last + 1))
        fdtput -t u $out $porte phandle $phandle
        # GPIO_ACTIVE_HIGH
        fdtput -t u $out /soc/i2c@4040000/hdmi-bridge@2b hpd-gpios $phandle 1 0
      '';

  bootScript = import ../lib/boot-script.nix { inherit lib; } {
    inherit (ab) maxTries maxUnconfirmedBoots;
    inherit (layout) env;
    inherit armWatchdog;
    fallback = recovery;
  };

  # The SG2002's DesignWare watchdog (WDT0), armed by register writes:
  # U-Boot's DESIGNWARE_WATCHDOG driver hangs U-Boot during startup on
  # this board. TORR 0xff selects the largest timeout, 2^31 cycles of the
  # 25 MHz clock (~86 s); CRR 0x76 restarts the count. Once enabled it
  # cannot be stopped, so the script arms it only before loading a slot.
  # Linux's dw_wdt driver finds it running and feeds it until userspace
  # opens it (watchdog.open_timeout).
  armWatchdog = "mw.l 0x03010004 0xff; mw.l 0x0301000c 0x76; mw.l 0x03010000 1";

  # USB fastboot on the HID USB-C port: whole card as `mmc0`, slots as
  # `slota`/`slotb` (lib/layout.nix).
  recovery = "${layout.fastbootSetup}; fastboot usb 0";

  ubootConfig = ''
    # The boot script keeps the A/B state itself (lib/boot-script.nix):
    # an on-card environment (ENV_IS_IN_MMC) hangs U-Boot during startup.
    CONFIG_ENV_IS_NOWHERE=y
    CONFIG_CMD_MMC=y
    CONFIG_CMD_EXPORTENV=y
    CONFIG_CMD_IMPORTENV=y
    # Watchdog: armed by the boot script, no U-Boot driver (see above).
    CONFIG_CMD_MEMORY=y
    # Let fastboot (recovery, see lib/boot-script.nix) write the card.
    CONFIG_FASTBOOT_FLASH=y
    CONFIG_FASTBOOT_FLASH_MMC=y
    CONFIG_FASTBOOT_FLASH_MMC_DEV=${toString layout.ubootMmc}
    CONFIG_FASTBOOT_MMC_USER_SUPPORT=y
    CONFIG_FASTBOOT_MMC_USER_NAME="mmc0"
  '';
  requiredUbootLines = lib.filter (line: line != "" && !lib.hasPrefix "#" line) (
    lib.splitString "\n" ubootConfig
  );

  uboot =
    (boardPkgs.sg2002-uboot-mainline.override {
      bootCommand = lib.escape [ "\\" "\"" ] bootScript;
      # The C906L's region (lib/c906l.nix) stays out of U-Boot's reach.
      memoryTopHide = c906l.size;
    }).overrideAttrs
      (old: {
        extraConfig = old.extraConfig + ubootConfig;
        # Fail the build if Kconfig renames or drops any of these settings.
        postConfigure = old.postConfigure + ''
          for line in ${lib.escapeShellArgs requiredUbootLines}; do
            if ! grep -Fxq "$line" .config; then
              echo "nanokvm: U-Boot config lost '$line'" >&2
              exit 1
            fi
          done
          # No on-card environment, and no redundancy flags byte in
          # `env export -c` blocks (mkenvimage/fw_printenv use none).
          if grep -Eq '^CONFIG_(ENV_REDUNDANT|ENV_IS_IN_[A-Z0-9_]+)=y' .config; then
            echo "nanokvm: U-Boot must not keep an environment of its own:" >&2
            grep -E '^CONFIG_(ENV_REDUNDANT|ENV_IS_IN_[A-Z0-9_]+)=y' .config >&2
            exit 1
          fi
          if grep -Eq '^CONFIG_(WDT|DESIGNWARE_WATCHDOG)=y' .config; then
            echo "nanokvm: U-Boot's watchdog driver hangs this board; the boot script arms it" >&2
            exit 1
          fi
        '';
      });

  # nixos-nanokvm's SG2002 kernel (its patch set) with a minimal config:
  # allnoconfig plus lib/kernel-config.nix, everything built in. Every
  # requested option must survive Kconfig (ignoreConfigErrors = false).
  kernel =
    (boardPkgs.sg2002-kernel-mainline.override {
      linux_7_2 = lib.makeOverridable (
        args:
        boardPkgs.linux_7_2.override (
          args
          // {
            defconfig = "allnoconfig";
            structuredExtraConfig = import ../lib/kernel-config.nix {
              inherit lib;
              codaFirmware = if cfg.h264Encoder.enable then boardPkgs.sg2002-coda980-firmware else null;
            };
            ignoreConfigErrors = false;
            # The USB controller's gadget driver cannot wake a suspended
            # host; the HID keyboard and mouse need it (pkgs/nanokvm-kvm).
            # A CD-ROM gadget LUN cuts files at 2.36 GB; the limit becomes
            # usb_f_mass_storage.cdrom_max_bytes (default: one DVD+R DL).
            # Some units have an LT6911UXE HDMI bridge, whose mode the
            # driver otherwise does not report on timing queries.
            kernelPatches = (args.kernelPatches or [ ]) ++ [
              {
                name = "dwc2-gadget-remote-wakeup";
                patch = ../patches/linux-7.3-dwc2-gadget-remote-wakeup.patch;
              }
              {
                name = "f_mass_storage-cdrom-max-bytes";
                patch = ../patches/linux-7.3-f_mass_storage-cdrom-max-bytes.patch;
              }
              {
                name = "lt6911uxe-uxe-timing-queries";
                patch = ../patches/linux-7.3-lt6911uxe-uxe-timing-queries.patch;
              }
            ];
          }
        )
      ) { };
    }).overrideAttrs
      (
        old:
        let
          # nixpkgs runs `rm` on the per-module certificates without
          # `xargs -r`; with every driver built in there are none, and a
          # bare `rm` fails the build. Drop this once nixpkgs adds -r.
          broken = "sed 's/$/\\.cer/' modules.order | xargs -d'\\n' rm";
        in
        {
          postInstall =
            lib.throwIfNot (lib.hasInfix broken old.postInstall)
              "modules/board.nix: nixpkgs no longer runs '${broken}'; drop the kernel postInstall workaround"
              (
                builtins.replaceStrings
                  [ broken ]
                  [
                    "sed 's/$/\\.cer/' modules.order | xargs -r -d'\\n' rm"
                  ]
                  old.postInstall
              );
        }
      );

  # OpenSBI must fit the firmware region below the device tree the FSBL
  # places right after it; Linux keeps the same region reserved
  # (riscv.fwsz). Its linker script puts the writable data at the next
  # power of two after the read-only part (one PMP entry each), so the
  # generic build of 1.9, whose read-only part is just over 256 KiB, is
  # 540 KB and hangs the board before U-Boot. Building only the drivers
  # this device tree uses (pkgs/opensbi-sg2002.defconfig) keeps it under
  # 256 KiB; the size check guards the rest.
  firmwareRegion = 512 * 1024;
  opensbi =
    let
      fw = (boardPkgs.sg2002-opensbi-mainline-for uboot).overrideAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          cp ${../pkgs/opensbi-sg2002.defconfig} platform/generic/configs/sg2002_defconfig
        '';
        makeFlags = old.makeFlags ++ [ "PLATFORM_DEFCONFIG=sg2002_defconfig" ];
      });
    in
    pkgs.buildPackages.runCommand "${fw.name}-size-checked" { } ''
      bin=${fw}/share/opensbi/lp64/generic/firmware/fw_dynamic.bin
      size=$(stat -c %s "$bin")
      if [ "$size" -gt ${toString firmwareRegion} ]; then
        echo "nanokvm: OpenSBI ${fw.version} fw_dynamic.bin is $size bytes, more than the ${toString firmwareRegion}-byte firmware region" >&2
        exit 1
      fi
      ln -s ${fw} $out
    '';

  fip = boardPkgs.sg2002-fip-mainline-uboot.override {
    sg2002-uboot-mainline = uboot;
    sg2002-opensbi-mainline = opensbi;
  };

  # Flush the routes before the address is added: adding the address makes
  # the kernel add the connected route, and the default route needs it.
  udhcpcScript = pkgs.writeScript "udhcpc-event" ''
    #!/bin/sh
    case "$1" in
      deconfig)
        ip -4 route flush dev "$interface"
        ip -4 addr flush dev "$interface"
        ;;
      bound | renew)
        ip -4 route flush dev "$interface"
        ip -4 addr flush dev "$interface"
        ip -4 addr add "$ip/''${mask:-24}" dev "$interface"
        for gw in $router; do
          ip -4 route replace default via "$gw" dev "$interface" ||
            echo "udhcpc-event: cannot add default route via $gw on $interface" >&2
        done
        : > /etc/resolv.conf
        for ns in $dns; do echo "nameserver $ns" >> /etc/resolv.conf; done
        ;;
    esac
  '';
in
{
  options.nanokvm = {
    hostName = lib.mkOption {
      type = lib.types.str;
      default = "nanokvm";
    };

    # Built into the image: /etc/os-release (NANOKVM_SOURCE_REPOSITORY,
    # NANOKVM_SOURCE_REVISION) and the splash screen (display.version).
    source = {
      repository = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "github.com/acme/kvm-site";
        description = "The repository of the site configuration that built the image.";
      };
      revision = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = lib.literalExpression "self.rev or self.dirtyRev or null";
        description = "The revision (git commit) of that repository.";
      };
    };

    h264Encoder.enable = lib.mkEnableOption ''
      the Coda980 H.264 encoder. Builds Sipeed's proprietary encoder
      firmware (extracted from their factory image) into the kernel
    '';
  };

  config = {
    nixpkgs.pkgs = boardPkgs.pkgsStatic;
    boot.kernelPackages = boardPkgs.linuxPackagesFor kernel;
    # Below the SG2002 watchdog's ~86 s hardware maximum.
    boot.watchdog.timeout = 60;

    system.build.kernel = kernel;

    nanokvm.ab = {
      envTools = pkgs.callPackage ../pkgs/uboot-env-tools.nix {
        inherit (uboot) src version;
      };
      inherit fdt;
      inherit fip;
      kernelParams = [
        "console=ttyS0,115200"
        "earlycon=sbi"
        # Keep the OpenSBI firmware region reserved.
        "riscv.fwsz=${hex firmwareRegion}"
        # The boot script arms the watchdog; the kernel feeds it until
        # userspace opens it, and nothing may stop it on the way to a reset.
        "watchdog.stop_on_reboot=0"
        "watchdog.open_timeout=120"
        "loglevel=4"
      ];
    };

    etc.hostname.source = pkgs.writeText "hostname" "${cfg.hostName}\n";

    mixos.osRelease = lib.filterAttrs (_: v: v != null) {
      NANOKVM_SOURCE_REPOSITORY = cfg.source.repository;
      NANOKVM_SOURCE_REVISION = cfg.source.revision;
    };

    # mixos runs busybox ntpd when /etc/ntp.conf exists. Its event script
    # keeps /run/ntp-synced only while ntpd reports a stratum below 16
    # (synchronised): the OLED shows UTC and Eastern time only then.
    # busybox ntpd also runs the script with "periodic" while it is not
    # synchronised, so the event name alone is not sufficient.
    etc."ntp.conf".source = pkgs.writeText "ntp.conf" ''
      server pool.ntp.org
    '';
    services.ntpd.run = lib.mkForce (
      pkgs.writeScript "ntpd-run" ''
        #!/bin/sh
        rm -f /run/ntp-synced
        exec /bin/ntpd -n -S ${pkgs.writeScript "ntp-event" ''
          #!/bin/sh
          case "$1" in
            step | stratum | periodic)
              case "''${stratum:-16}" in
                "" | *[!0-9]*) rm -f /run/ntp-synced ;;
                *)
                  if [ "''${stratum:-16}" -lt 16 ]; then
                    touch /run/ntp-synced
                  else
                    rm -f /run/ntp-synced
                  fi
                  ;;
              esac
              ;;
            unsync) rm -f /run/ntp-synced ;;
          esac
        ''}
      ''
    );

    services.dhcp.run = pkgs.writeScript "dhcp-run" ''
      #!/bin/sh
      ip link set eth0 up
      exec udhcpc -f -i eth0 -s ${udhcpcScript}
    '';

    system.build = {
      inherit fip uboot;
    };
  };
}
