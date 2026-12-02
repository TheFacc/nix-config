{ pkgs, lib, config, ... }:
let
  hasNvidia = builtins.elem "nvidia" config.services.xserver.videoDrivers;
in
{
  users.groups.docker = {}; # create "docker" group

  # rootful
  virtualisation.docker.enable = true;

  # Agents leave test stacks behind. Weekly, drop what is unused for 7+
  # days: stopped containers, networks, images, build cache.
  virtualisation.docker.autoPrune = {
    enable = true;
    dates = "weekly";
    flags = [ "--all" "--filter" "until=168h" ];
  };
  # Then unused anonymous volumes only (`until` can't combine with
  # --volumes); named volumes, where real data lives, are never touched.
  systemd.services.docker-prune.serviceConfig.ExecStartPost =
    "${lib.getExe config.virtualisation.docker.package} volume prune --force";

  # rootless (issues https://discourse.nixos.org/t/nvidia-docker-container-runtime-doesnt-detect-my-gpu/51336)
  # virtualisation.docker.rootless = {
  #   enable = true;
  #   setSocketVariable = true;
  # };

  hardware.nvidia-container-toolkit.enable = lib.mkIf hasNvidia true;
}
