{ pkgs, ... }:
{
    services.plex = {
        enable = true;
        openFirewall = true;
        user = "plex";
        group = "media";
        # dataDir = "/var/lib/plexmediaserver";
    };

#trying earlier shutdown
systemd.services.plex = {
  # don't scan (and empty the trash of) the library before the media pool is up
  unitConfig.RequiresMountsFor = [ "/mnt/mediapool/mainet" ];
  wantedBy = [ "mnt-mediapool-mainet.mount" ]; # start again when the pool comes back
  serviceConfig = {
    # 1. Ask the server itself to quit (MAINPID is only its wrapper) and wait for it.
    #    The module's SIGQUIT made the wrapper dump core, so every normal stop counted as a failure (and an alert)
    ExecStop = [
      "-${pkgs.procps}/bin/pkill -TERM -P $MAINPID"
      "-${pkgs.util-linux}/bin/waitpid $MAINPID"
    ];
    TimeoutStopSec = "10s"; # then stop waiting

    # 2. Then SIGKILL what's left: the plug-in helper ignores every other signal
    KillMode = "mixed";
  };
};

}
