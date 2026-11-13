# Dux Shell, formerly Dank Material Shell (system-wide, nixpkgs module).
# Upstream rebranded to Dux Labs in 2.0; the CLI and user unit are still `dms`.
# After first boot, run `dms setup` once to deploy niri integration files under ~/.config/niri/dms/.
# Theming (matugen), audio wavelength (cava), system monitoring and clipboard are built in;
# calendar and VPN backends are detected at runtime, configure them in DMS settings.
{ lib, pkgs, ... }:
let
  # Random wallpaper from this folder every 10 minutes. The lock screen follows the
  # desktop wallpaper as long as no lock-screen wallpaper is set in DMS settings.
  # DMS keeps these in its mutable session.json (no module option), so merge them in
  # before the shell starts. DMS cycles the folder of the current wallpaper, so start
  # from a random image there unless the current one is already inside it.
  wallFolder = "$HOME/Pictures/walls/DesktopWallCopies";
  applyWallpaperCycling = pkgs.writeShellScript "dms-wallpaper-cycling" ''
    dir="${wallFolder}"
    [ -d "$dir" ] || exit 0
    session="''${XDG_STATE_HOME:-$HOME/.local/state}/dms/session.json"
    mkdir -p "$(dirname "$session")"
    [ -s "$session" ] || echo '{}' > "$session"
    first=$(${pkgs.findutils}/bin/find "$dir" -maxdepth 1 -type f \
      \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.webp' \) \
      | ${pkgs.coreutils}/bin/shuf -n 1)
    tmp=$(mktemp "$session.XXXXXX")
    ${pkgs.jq}/bin/jq --arg dir "$dir" --arg first "$first" '
      .perMonitorWallpaper = false
      | .wallpaperCyclingEnabled = true
      | .wallpaperCyclingRandom = true
      | .wallpaperCyclingMode = "interval"
      | .wallpaperCyclingInterval = 600
      | .wallpaperCyclingFolderPath = $dir
      | if ((.wallpaperPath // "") | startswith($dir + "/")) or $first == "" then .
        else .wallpaperPath = $first end
    ' "$session" > "$tmp" && mv "$tmp" "$session" || rm -f "$tmp"
  '';
in
{
  # Backend for the DMS power profile switcher; the shell's module stopped enabling it.
  services.power-profiles-daemon.enable = lib.mkDefault true;

  systemd.user.services.dms.serviceConfig.ExecStartPre = [ "${applyWallpaperCycling}" ];

  programs.dux-shell = {
    enable = true;

    systemd = {
      enable = true;
      restartIfChanged = true;
    };
  };
}
