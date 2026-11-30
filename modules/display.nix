# Status screen on the NanoKVM's OLED (SSD1306, 128x64, 1 bpp, /dev/fb0):
# nanokvm-oled shows a splash with the project's logo and build revision,
# then hostname, slot and health, IP address, link, SoC temperature, CPU
# utilisation and uptime, drawn straight into the framebuffer. Text wider
# than its place (a long hostname) scrolls.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nanokvm.display;
  oled = pkgs.callPackage ../pkgs/nanokvm-oled {
    inherit (pkgs.buildPackages)
      spleen
      runCommand
      emptyFile
      librsvg
      netpbm
      ;
    inherit (cfg) version logo headerIcon;
  };
in
{
  options.nanokvm.display = {
    enable = lib.mkEnableOption "the status screen on the OLED" // {
      default = true;
    };
    version = lib.mkOption {
      type = lib.types.str;
      default =
        let
          rev = config.nanokvm.source.revision;
        in
        if rev == null then
          "dev"
        else
          lib.substring 0 7 rev + lib.optionalString (lib.hasSuffix "-dirty" rev) "-dirty";
      defaultText = lib.literalMD "the first 7 characters of `nanokvm.source.revision`, else `dev`";
      description = "Build identifier shown on the splash screen.";
    };
    logo = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        SVG image shown for 3 s after the splash, fit into 128x64. Its dark
        parts are the lit pixels.
      '';
    };
    headerIcon = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        SVG image for the icon at the left of the header bar (9x9), in
        place of the project's mark. It is drawn on a dark tile; its dark
        parts are the lit pixels.
      '';
    };
    brightness = lib.mkOption {
      type = lib.types.ints.between 0 255;
      default = 255;
      description = "OLED contrast, via the ssd1307fb backlight device.";
    };
  };

  config = lib.mkIf cfg.enable {
    packages = [ oled ];
    services.nanokvm-oled.run = pkgs.writeScript "nanokvm-oled-run" ''
      #!/bin/sh
      for bl in /sys/class/backlight/ssd1307fb*/brightness; do
        [ -e "$bl" ] && echo ${toString cfg.brightness} > "$bl"
      done
      exec ${lib.getExe oled} /dev/fb0
    '';
  };
}
