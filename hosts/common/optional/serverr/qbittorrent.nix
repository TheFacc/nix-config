{ pkgs, ... }:
{
    # note: some settings, like download path, cannot be set here
    #       (if you want, maybe manually with home-manager: dataDir/.config/qBittorrent/qBittorrent.conf)
    services.qBittorrent = {
        enable = true;
        user = "facc";
        group = "media";
        dataDir = "/home/facc"; #TODO get user?
    };

    # group-writable downloads, so the *arrs (group media) can delete sources when moving season packs out of their folder
    systemd.services.qBittorrent.serviceConfig.UMask = "0002";

    # start after the media disks: a torrent whose files aren't there yet errors and stays stopped.
    # Order only, so downloads to the system disk still work without them.
    systemd.services.qBittorrent.after = [ "mnt-mediapool-mainet.mount" ];
}
