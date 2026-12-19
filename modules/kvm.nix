# Web KVM: HDMI video, USB keyboard and mouse, ATX buttons (pkgs/nanokvm-kvm).
#
# Listens on localhost by default and has no login of its own: reach it
# through SSH, which already holds the keys that may log in:
#   ssh -L 8080:localhost:8080 root@nanokvm, then http://localhost:8080
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nanokvm.kvm;
  kvm = pkgs.callPackage ../pkgs/nanokvm-kvm { inherit (cfg) title favicon; };
  h264 = config.nanokvm.h264Encoder.enable;
  args = [
    "--listen"
    cfg.listenAddress
    "--port"
    (toString cfg.port)
    "--mode"
    cfg.mode
    "--quality"
    (toString cfg.jpegQuality)
    "--max-fps"
    (toString cfg.maxFps)
    # Which ATX lines are wired, set in the UI; kept across reboots.
    "--atx-config"
    "/state/nanokvm-kvm-atx"
    "--usb-watchdog"
    (if cfg.usbWatchdog.enable then "on" else "off")
  ]
  ++ lib.optionals (cfg.usbWatchdog.holdPath != null) [
    "--usb-hold"
    cfg.usbWatchdog.holdPath
  ]
  ++ lib.optionals h264 [
    "--h264-bridge"
    (lib.getExe' pkgs.sg2002-h264-bridge "sg2002-h264-bridge")
  ]
  ++ lib.optionals (cfg.viewPort != null) [
    "--view-port"
    (toString cfg.viewPort)
  ]
  ++ lib.optionals cfg.c906l.enable [
    "--c906l"
    "${pkgs.callPackage ../pkgs/nanokvm-kvm/c906l { }}/firmware.bin"
  ]
  ++ lib.optionals (cfg.basicAuth.user != null && cfg.basicAuth.hashedPassword != null) [
    "--basic-auth-user"
    cfg.basicAuth.user
    "--basic-auth-hash"
    cfg.basicAuth.hashedPassword
  ];
in
{
  options.nanokvm.kvm = {
    enable = lib.mkEnableOption "the web KVM" // {
      default = true;
    };
    usbWatchdog = {
      enable =
        lib.mkEnableOption ''
          binding the USB gadget again when it stays "not attached" for 3 s
          while bound: after some reboots and power cycles, the target does
          not enumerate the keyboard and mouse again until then. Retries back
          off up to 60 s while the target is off''
        // {
          default = true;
        };
      holdPath = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "/run/hil-windows-install.lock";
        description = ''
          The watchdog waits while this path exists. hil-windows-install
          (test-infrastructure) holds this lock while it reconfigures the
          gadget for an installation and binds it by itself.
        '';
      };
    };
    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = ''
        Address the web UI listens on. Without basicAuth, anyone who reaches
        it controls the target's keyboard, mouse and power.
      '';
    };
    basicAuth = {
      user = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "HTTP Basic Auth username for the web UI and WebSocket.";
      };
      hashedPassword = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          crypt(3) password hash (e.g. from `openssl passwd -6`, like NixOS
          `users.users.<name>.hashedPassword`) for HTTP Basic Auth.
        '';
      };
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 8080;
    };
    viewPort = lib.mkOption {
      type = lib.types.nullOr lib.types.port;
      default = null;
      example = 8081;
      description = ''
        A second port on listenAddress for viewers, or null for none. Its
        clients get the same page, video and status, but the server ignores
        all of their input (keys, pointer, ATX buttons, video mode). A
        reverse proxy can send the clients that may only watch to this port.
      '';
    };
    title = lib.mkOption {
      type = lib.types.str;
      default = "NanoKVM";
      example = "kvm.example.local";
      description = "Title of the web UI's page: the browser's title bar and tab.";
    };
    favicon = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "SVG file for the web UI's page icon, or null for none. The build adds PNG copies for browsers without SVG icons.";
    };
    mode = lib.mkOption {
      type = lib.types.enum (
        [
          "tiles"
          "mjpeg"
          "mjpeg-half"
        ]
        ++ lib.optional h264 "h264"
      );
      default = "tiles";
      description = "Initial video mode; viewers can switch it in the UI.";
    };
    jpegQuality = lib.mkOption {
      type = lib.types.ints.between 10 95;
      default = 70;
    };
    maxFps = lib.mkOption {
      type = lib.types.ints.between 1 60;
      default = 30;
    };
    c906l.enable =
      lib.mkEnableOption ''
        MJPEG encoding shared with the 700 MHz C906L: it encodes the bottom
        part of each changed band while this core encodes the top. Off or
        failing, the main core does it all''
      // {
        default = true;
      };
  };

  config = lib.mkIf cfg.enable {
    packages = [ kvm ] ++ lib.optional h264 pkgs.sg2002-h264-bridge;
    services.nanokvm-kvm.run = pkgs.writeScript "nanokvm-kvm-run" ''
      #!/bin/sh
      # ATX header pads to GPIO: A23 power button, A24 power LED, A25 reset
      # button (pinmux base 0x03001000, function 3).
      devmem 0x0300105c 32 0x3
      devmem 0x03001060 32 0x3
      devmem 0x03001054 32 0x3
      exec ${lib.getExe kvm} ${lib.escapeShellArgs args}
    '';
  };
}
