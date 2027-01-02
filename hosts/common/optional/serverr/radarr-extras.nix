{ pkgs, ... }:
# Radarr imports only the film (and .srt) from a download. This also copies the extras folders next to it,
# under the names Jellyfin and Plex know.
# In each Radarr: Settings > Connect > Custom Script, on File Import and File Upgrade,
# path /run/current-system/sw/bin/radarr-copy-extras. Log: journalctl -t radarr-copy-extras
let
  copyExtras = pkgs.writeShellApplication {
    name = "radarr-copy-extras";
    runtimeInputs = with pkgs; [ coreutils util-linux ];
    text = ''
      downloads=/mnt/ssd512/download

      log() { echo "$*"; logger -t radarr-copy-extras -- "$*" || true; }

      case "''${radarr_eventtype:-}" in
        Test) log "test from Radarr: OK"; exit 0 ;;
        Download) ;; # import or upgrade
        *) exit 0 ;;
      esac

      src=$(realpath -- "''${radarr_moviefile_sourcefolder:?}")
      film=''${radarr_movie_path:?}
      # a film downloaded as a single file: the folders next to it belong to other downloads
      [ "$src" != "$downloads" ] || exit 0
      # imported in place: nothing to copy
      [ ! "$src" -ef "$film" ] || exit 0

      umask 002 # group media can edit, like the rest of the library
      shopt -s nullglob
      for dir in "$src"/*/; do
        name=$(basename -- "$dir")
        key=''${name,,}
        case "''${key//[._-]/ }" in
          featurette | featurettes) to="Featurettes" ;;
          extra | extras | bonus | "special features") to="Extras" ;;
          "deleted scene" | "deleted scenes") to="Deleted Scenes" ;;
          "behind the scenes") to="Behind the Scenes" ;;
          interview | interviews) to="Interviews" ;;
          trailer | trailers) to="Trailers" ;;
          short | shorts) to="Shorts" ;;
          *) continue ;;
        esac
        mkdir -p -- "$film/$to"
        if cp -r --no-preserve=mode --update=none -- "$dir." "$film/$to/"; then
          log "copied $name to $film/$to"
        else
          log "FAILED to copy $dir to $film/$to"
          exit 1
        fi
      done
    '';
  };
in
{
  environment.systemPackages = [ copyExtras ];
}
