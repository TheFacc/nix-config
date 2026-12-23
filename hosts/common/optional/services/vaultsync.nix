# Headless vault sync, homemade, using rclone bisync/crypt
{ config, pkgs, lib, ... }:

let
  vaultPath  = "/var/lib/obsidian-vault";
  configPath = "/var/lib/vaultsync";
  rcloneConf = "${configPath}/rclone.conf";
  pendingDir = "/run/vaultsync-queue";
  pendingSync = "${pendingDir}/pending-sync";
  watchHermes = pkgs.writeShellScript "vaultsync-watch-hermes" ''
    set -euo pipefail
    # A completed write or rename is safer than syncing a file mid-write.
    # Directory events also cover new subdirectories before recursive watches are installed.
    while IFS= read -r -d ''' event && IFS= read -r -d ''' path; do
      if [[ "$event" == *ISDIR* ]] || [[ "$event" != *CREATE* ]]; then
        : > ${lib.escapeShellArg pendingSync}
      fi
    done < <(
      ${pkgs.inotify-tools}/bin/inotifywait --monitor --recursive --quiet \
        --event close_write --event moved_to --event moved_from \
        --event delete --event create \
        --format '%e%0%w%f%0' --no-newline ${lib.escapeShellArg "${vaultPath}/Hermes"}
    )
  '';
  syncPending = pkgs.writeShellScript "vaultsync-sync-pending" ''
    set -euo pipefail
    # Wait for five quiet seconds, even when one turn edits several files.
    while true; do
      before=$(${pkgs.coreutils}/bin/stat --format=%y ${lib.escapeShellArg pendingSync})
      ${pkgs.coreutils}/bin/sleep 5
      after=$(${pkgs.coreutils}/bin/stat --format=%y ${lib.escapeShellArg pendingSync})
      [[ "$before" == "$after" ]] && break
    done
    while true; do
      state=$(${pkgs.systemd}/bin/systemctl show --property=ActiveState --value vaultsync.service)
      case "$state" in
        active|activating|deactivating) ${pkgs.coreutils}/bin/sleep 1 ;;
        *) break ;;
      esac
    done
    ${pkgs.coreutils}/bin/rm -f ${lib.escapeShellArg pendingSync}
    if ! ${pkgs.systemd}/bin/systemctl start vaultsync.service; then
      # The periodic timer retries; rearming here would loop on a persistent failure.
      exit 1
    fi
  '';
  # Hermes' tools may create files 0600/0644 or dirs 0755 (explicit modes beat default ACLs),
  # which the vault group can't write into. Runs as sandboxed root before each sync; no-op when fine.
  # Hermes can write here, so never follow symlinks: -execdir (no parent swap), chgrp -h, setfacl -P
  # (skips symlink args). Files vanishing mid-run make find fail; ExecStartPre's "-" ignores that.
  # No g+s step: RestrictSUIDSGID forbids it, and new subdirs inherit setgid anyway.
  fixHermesPerms = pkgs.writeShellApplication {
    name = "vaultsync-fix-hermes-perms";
    runtimeInputs = [ pkgs.findutils pkgs.coreutils pkgs.acl ];
    text = builtins.readFile ./vault-group-perms.sh;
  };
  # Most failures (Koofr timeouts, 503s) heal on the next run: alert only on a streak.
  # vaultsync's OnFailure counts failed runs, a successful run resets the count.
  servermon = config.services.servermon;
  alertOnFailure = servermon.enable && servermon.failureAlerts.enable;
  alertAfterFailures = 3; # runs every 5 min, so ~15 min
  failedRuns = "${configPath}/failed-runs";
  failureGate = pkgs.writeShellApplication {
    name = "vaultsync-failure-gate";
    runtimeInputs = [ pkgs.coreutils pkgs.gnused config.systemd.package servermon.notifyPackage ];
    text = ''
      count=$(cat ${failedRuns} 2>/dev/null || true)
      [[ "$count" =~ ^[0-9]+$ ]] || count=0
      count=$((count + 1))
      echo "$count" > ${failedRuns}
      if (( count < ${toString alertAfterFailures} )); then
        echo "vaultsync failed $count time(s) in a row, alerting at ${toString alertAfterFailures}"
        exit 0
      fi
      # A truncated note on Koofr (e.g. a half-finished plugin upload) aborts every run until
      # a client uploads it again. No automatic repair: pushing nixex's copy could let the
      # plugin pull an older version over a newer edit on a client.
      invocation=''${MONITOR_INVOCATION_ID:-$(systemctl show --property=InvocationID --value vaultsync.service)}
      log=$(journalctl _SYSTEMD_INVOCATION_ID="$invocation" -o short-iso --no-pager -q || true)
      mapfile -t broken < <(sed -n 's/.*ERROR : \(.*\): Failed to copy: failed to open source object: file is too short to be encrypted.*/\1/p' <<< "$log" | sort -u)
      if (( ''${#broken[@]} == 0 )); then
        exit 1 # OnFailure sends the usual failure report
      fi
      printf -v notes '%s, ' "''${broken[@]}"
      notes=''${notes%, }
      servermon-notify -s crit -k failure:vaultsync.service \
        -t "Vault sync stuck: broken Koofr copy of $notes" \
        --pre "$(tail -n 15 <<< "$log")" \
        -- "Koofr copy of $notes is broken (too short to decrypt, likely a half-finished upload).
      Open and re-save that note in Obsidian on nixpad (or nixossone) so the plugin re-uploads it; sync resumes on the next run.
      Failed runs in a row: $count."
    '';
  };
  # Important requirement: rclone.conf remote [koofrcrypt] must have filename_encoding = base64
  #                        to ensure compatibility with Remotely Save plugin
in
{
  # Dedicated least-privilege identities
  users.groups.vault = {};
  users.users.vaultsync = {
    isSystemUser = true;
    group = "vault";
    home = configPath;
    createHome = true;
  };

  systemd.tmpfiles.rules = [
    "d ${configPath} 0700 vaultsync vault - -"
    "d ${configPath}/cache 0700 vaultsync vault - -"
    "d ${pendingDir} 0770 vaultsync root - -"
    "d ${vaultPath} 2770 root vault - -"
  ];

  # Two-way sync job (oneshot), safe to trigger by timer
  systemd.services.vaultsync = {
    description = "Two-way encrypted Koofr sync for Obsidian vault";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    onFailure = lib.optional alertOnFailure "vaultsync-failure-gate.service";

    serviceConfig = {
      Type = "oneshot";
      User = "vaultsync";
      Group = "vault";
      # runs only after a successful sync: ends a failure streak
      ExecStartPost = "${pkgs.coreutils}/bin/rm -f ${failedRuns}";
      # "!": root, but still inside the sandbox below (ProtectSystem, ReadWritePaths, capability set);
      # "-": a failed fix-up must not block the sync
      ExecStartPre = "-!${lib.getExe fixHermesPerms} ${lib.escapeShellArg "${vaultPath}/Hermes"} vault";
      ExecStart = pkgs.writeShellScript "vaultsync-bisync" ''
        set -euo pipefail
        # A snapshot can briefly hold the same lock; wait instead of treating that as a sync failure.
        # Use Koofr's native API under crypt, not plain WebDAV: timestamps let
        # bisync detect same-size edits without downloading the vault for hashes.
        # Refuse unsupported timestamp precision rather than silently skip edits.
        if ! ${pkgs.rclone}/bin/rclone backend features "koofrcrypt:" \
          --config "${rcloneConf}" \
          | ${pkgs.jq}/bin/jq -e '.Precision >= 0 and .Precision <= 2000000000' > /dev/null; then
          echo 'vaultsync requires timestamp support: migrate koofrcrypt to the native Koofr backend.' >&2
          exit 1
        fi
        exec ${pkgs.util-linux}/bin/flock -w 600 ${configPath}/bisync.lock \
          ${pkgs.rclone}/bin/rclone bisync \
            "${vaultPath}" "koofrcrypt:" \
            --config "${rcloneConf}" \
            --cache-dir ${configPath}/cache \
            --workdir ${configPath}/.cache/rclone/bisync \
            --transfers 4 \
            --checkers 8 \
            --modify-window 2s \
            --no-update-dir-modtime \
            --timeout 60s \
            --retries 3 \
            --retries-sleep 10s \
            --resilient \
            --recover \
            --max-lock 2m \
            --log-level INFO
      '';
#             --check-access \

      # Hardening
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectControlGroups = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectClock = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      # Only for the "!" fix-up (read Hermes' dirs, chgrp, setfacl); the non-root rclone keeps none.
      # CAP_FSETID: else setfacl clears setgid on dirs (caller not in vault group)
      CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" "CAP_CHOWN" "CAP_FOWNER" "CAP_FSETID" ];
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];

      ReadWritePaths = [
        vaultPath
        configPath
      ];
      UMask = "0007"; # user+group: files 0660, dirs 0770, gid inherited from folder
    };
  };

  # Schedule
  systemd.timers.vaultsync = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5"; # every 5 min
      RandomizedDelaySec = "45s";
      Persistent = true;
      Unit = "vaultsync.service";
    };
  };

  # Runs after each failed sync; fails (-> servermon report of vaultsync's journal) from the
  # third failure in a row, or sends its own alert when it can name a broken note.
  systemd.services.vaultsync-failure-gate = lib.mkIf alertOnFailure {
    description = "Count failed vault syncs, alert on a streak";
    onFailure = [ "servermon-failure@vaultsync.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "vaultsync";
      Group = "vault";
      # read vaultsync's journal, drop alerts into servermon's spool
      SupplementaryGroups = [ "systemd-journal" servermon.group ];
      ExecStart = lib.getExe failureGate;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateNetwork = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [ "AF_UNIX" ];
      ReadWritePaths = [ configPath servermon.spoolDir ];
    };
  };

  # Hermes writes only under Hermes/. A filesystem watcher catches writes from
  # all its tools, including atomic renames, without giving the agent sudo.
  systemd.services.vaultsync-watch-hermes = {
    description = "Queue vault sync after Hermes vault edits";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-tmpfiles-setup.service" ];
    serviceConfig = {
      Type = "simple";
      User = "vaultsync";
      Group = "vault";
      ExecStart = watchHermes;
      Restart = "always";
      RestartSec = "5s";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [ "AF_UNIX" ];
      ReadWritePaths = [ pendingDir ];
    };
  };

  # PathExists keeps a request queued while vaultsync is busy. The watcher may
  # also see files pulled by bisync; a follow-up no-op run drains those events.
  systemd.paths.vaultsync-on-change = {
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathExists = pendingSync;
      Unit = "vaultsync-on-change.service";
    };
  };
  systemd.services.vaultsync-on-change = {
    description = "Run queued Obsidian vault sync";
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      Group = "root";
      ExecStart = syncPending;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [ "AF_UNIX" ];
      ReadWritePaths = [ pendingDir ];
    };
  };

  ###
  # N8N customization to access the vault
  users.users.n8n.extraGroups = lib.mkIf (config.users.users ? n8n) [ "vault" ]; # allow n8n user
  services.n8n = {
    environment = lib.mkIf (config.services ? n8n) {
        N8N_RESTRICT_FILE_ACCESS_TO = vaultPath;
    };
  };
  systemd.services.n8n.serviceConfig = lib.mkIf (config.services ? n8n) {
    ReadWritePaths = [ vaultPath ];
  };
}
