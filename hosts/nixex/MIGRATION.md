# nixex: move to the ex-nixook laptop

Runbook for install day. The old nixex stays untouched until the new one is verified (rollback, step 7).
Do not merge this branch into `flakes` before step 8: the old hardware can't boot this config.

Placeholders: `<new-ts-name>` is the name Tailscale gives the new box before cutover (e.g. `nixex-1`).
The laptop has two NVMe disks: the system goes on the 256 GB SSSTC (Windows until now), the 512 GB Samsung
PM981 keeps the old nixook system and stays untouched. Which one is `nvme0n1` can change between boots,
so the steps pick the disk by model, later by label.

nixpad builds the system and pushes it over SSH, both for the install and for every rebuild. "On nixpad"
means in this branch's checkout, with `hosts/common/optional/services/syncthing-devices.json` (gitignored)
copied into it.

## 1. Before

BIOS (F2 on the laptop):
- TPM on.
- Secure Boot Control off. This BIOS has no way to enroll our own keys (no Setup Mode, only a choice between
  two factory keysets), so the system boots unsigned.
- Boot by AC Plugin on: the laptop starts again after a power cut that drained the battery.
- Fast BIOS Mode off: it can skip USB sticks and keyboards at startup.
- No passwords, and Password On Boot off: a power-on or disk password would stop unattended reboots. A supervisor
  password is optional and adds little here, see the TPM note in step 3.
- Storage in AHCI mode, not RAID/RST/VMD, if the NVMe doesn't show up in the installer.

USB stick with the NixOS installer (minimal ISO, unstable channel, so its kernel and systemd are as new
as the system's).

The new box copies straight from the old one, as facc with sudo: root can't log in over SSH on either. Both are
tagged `tag:serverr`, so in the Tailscale admin console, Access controls, allow `tag:serverr` to reach `tag:serverr`
on tcp:22 and, in the `ssh` rules, to log in there as `facc`. Take both entries out again after step 6. Check from
the new box, once it is installed: `ssh facc@nixex true`.

On nixpad, build the system:

```sh
nix build 'path:.#nixosConfigurations.nixex.config.system.build.toplevel'
```

Nothing else to stage: rclone configs come with the state copy (`/var/lib/vaultsync`, `~/.config/rclone`),
the old box has no SSH host keys (Tailscale SSH only) and sops reads the age key, not SSH keys.

## 2. Install

Use Ethernet if you can: it comes up by itself on the installed system, Wi-Fi has to be set up again
after install. Boot the installer on the laptop, then on its console:

```sh
sudo passwd root   # only for this installer session
ip -br a           # the address to use as <ip>
```

The rest is typed on nixpad. `ssh root@<ip>`, then in that session (this erases the 256 GB disk, Windows included):

```sh
DISK=/dev/$(lsblk -dno NAME,MODEL | awk '/SSSTC/{print $1}')
lsblk -o NAME,SIZE,MODEL,FSTYPE,LABEL $DISK   # must be the 238.5G SSSTC with the Windows partitions; stop if not
```

```sh
parted -s $DISK -- mklabel gpt \
  mkpart ESP fat32 1MiB 1GiB set 1 esp on \
  mkpart cryptroot 1GiB 100%
mkfs.fat -F32 -n NIXEX-ESP ${DISK}p1   # hardware-configuration.nix finds both partitions by these labels
# Letters and digits only: they are on the same keys in the Italian layout (the boot prompt's) and the US one
# (rescue sticks)
cryptsetup luksFormat --type luks2 --label nixex-luks ${DISK}p2
cryptsetup open ${DISK}p2 cryptroot

mkfs.btrfs -L nixex /dev/mapper/cryptroot
mount /dev/mapper/cryptroot /mnt
for s in @ @home @nix @log; do btrfs subvolume create /mnt/$s; done
umount /mnt

o=compress=zstd,noatime
mount -o subvol=@,$o /dev/mapper/cryptroot /mnt
mkdir -p /mnt/{home,nix,var/log,boot}
mount -o subvol=@home,$o /dev/mapper/cryptroot /mnt/home
mount -o subvol=@nix,$o /dev/mapper/cryptroot /mnt/nix
mount -o subvol=@log,$o /dev/mapper/cryptroot /mnt/var/log
mount -o fmask=0077,dmask=0077 ${DISK}p1 /mnt/boot
```

Still there, check the hardware file against what the installer detects:

```sh
nixos-generate-config --root /mnt --show-hardware-config | grep -i kernelmodules
```

`hosts/nixex/hardware-configuration.nix` already has the modules this laptop reported as nixook. If the
installer lists one it lacks (e.g. `thunderbolt`, `vmd`), add it there and build again. Ignore the rest of the output.

Units that must not run on both boxes at once (one Telegram poller per bot token, Syncthing,
vault pushes). Saved in facc's home so later steps load it with `. ~/nixex-units.sh` (bash or zsh);
timers and path units come first so nothing restarts a stopped service:

```sh
mkdir -p /mnt/home/facc
cat > /mnt/home/facc/nixex-units.sh <<'EOF'
units=(
  vaultsync.timer servermon-arr.timer vault-snapshot.timer vault-snapshot-offsite.timer
  cloudflare-archive.timer jellyfin-backup.timer
  vaultsync-on-change.path vault-save-request.path
  vaultsync-on-change vault-save-request vault-snapshot-requested
  vaultsync vaultsync-watch-hermes vault-snapshot vault-snapshot-offsite cloudflare-archive jellyfin-backup
  hermes-agent hermes-backend vault-history-web telegram-bot-api tg-c2c n8n caddy
  plex tautulli jellyfin sonarr sonarr-dupsvc radarr radarr-dupsvc prowlarr qBittorrent flaresolverr
  syncthing servermon servermon-arr
)
EOF
```

Then, from a normal terminal on nixpad, not one inside T3 Code: its wrapper shows programs a modified
glibc folder, so `nix copy` stops there with a hash mismatch.

```sh
ip=<ip>
sudo -v   # sudo's password now, so its prompt doesn't collide with ssh's on the next line
sudo cat /var/lib/sops-nix/keys.txt | ssh root@$ip 'install -D -m 600 /dev/stdin /mnt/var/lib/sops-nix/keys.txt'
nix copy --no-check-sigs --to "ssh-ng://root@$ip?remote-store=local%3Froot=%2Fmnt" ./result
ssh root@$ip nixos-install --no-root-passwd --no-channel-copy --system "$(readlink -f result)"
ssh -t root@$ip "nixos-enter --root /mnt -c 'passwd facc && chown -R facc:users /home/facc'"
ssh root@$ip reboot   # and pull the USB stick
```

First boot asks for the LUKS passphrase. Log in as facc on the console, then:

```sh
sudo nmcli --ask device wifi connect '<ssid>'   # Wi-Fi only; prompts for the password
sudo tailscale up --ssh   # open the printed URL; the box joins as <new-ts-name>. Then give it `tag:serverr`
. ~/nixex-units.sh && sudo systemctl stop "${units[@]}"
ip -br link               # update network.interfaces in services/servermon.nix if not enp3s0
```

Until cutover, run the stop line right after every boot (steps 3 and 4 reboot), and keep the box off when
you're not working on it. The sops key from step 2 already unlocks the shared secrets, so on its own this box
starts servermon and Hermes with the old box's Telegram bots: alerts arrive twice, both signed `nixex`, and the
two Hermes compete for the same messages.

## 3. TPM unlock

```sh
sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs= /dev/disk/by-label/nixex-luks
sudo systemd-cryptenroll /dev/disk/by-label/nixex-luks   # slots: password + tpm2
sudo reboot                  # no keyboard input: it must reach the login prompt by itself
```

The empty `--tpm2-pcrs=` is on purpose. Without Secure Boot, tying the key to PCR 7 would not keep another
system out, it would only bring the prompt back after a BIOS change. So the disk is unreadable outside this
laptop, but whoever has the whole laptop and boots their own system on it can unlock it.

Recovery: the passphrase always works at the prompt. If the TPM gets reset (some BIOS updates do), boot with the
passphrase and re-enroll:

```sh
sudo systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs= /dev/disk/by-label/nixex-luks
```

## 4. Headless check and desktop on demand

Desktop (LightDM logs facc into XFCE):

```sh
sudo systemctl start display-manager
sudo systemctl stop display-manager
```

RustDesk, once, on the laptop's own screen with the desktop running:
Settings > Security > enable "Direct IP access", set a permanent password.
Connect from another RustDesk to the box's Tailscale name or IP.

Then close the lid and, from another machine (zsh or bash):

```sh
h=facc@<new-ts-name>
before=$(ssh $h cat /proc/sys/kernel/random/boot_id)
ssh -t $h sudo reboot
# give it a couple of minutes: nobody types the passphrase, the TPM must unlock the disk
after=$(ssh $h cat /proc/sys/kernel/random/boot_id)   # empty = not reachable yet: wait, retry
[ -n "$before" ] && [ -n "$after" ] && [ "$after" != "$before" ] && echo REBOOTED
ssh $h systemctl is-system-running   # running; degraded means: systemctl --failed
# before the copy in step 5, services that miss their data (tg-c2c for one) may be listed there
ssh -t $h '. ~/nixex-units.sh && sudo systemctl stop "${units[@]}"'
```

## 5. Cutover

1. Tailscale admin console: rename the old machine `nixex` to `nixex-old`.
2. Stop everything on both boxes, from the new one:

```sh
. ~/nixex-units.sh
ssh -t facc@nixex-old "sudo systemctl stop ${units[*]} display-manager"
sudo systemctl stop "${units[@]}"
ssh facc@nixex-old "systemctl is-active ${units[*]} | grep -vxE 'inactive|failed' || echo ALL STOPPED"
# must print exactly ALL STOPPED (nothing at all = ssh failed)
```

The array expands locally, so both boxes get the same list. Units the old box lacks only print an error.

3. Check that both boxes give the same numbers to the same names. State is copied with
   `--numeric-ids`, so a mismatch hands files to the wrong account:

```sh
diff <(ssh facc@nixex-old getent passwd | cut -d: -f1,3 | sort) <(getent passwd | cut -d: -f1,3 | sort)
diff <(ssh facc@nixex-old getent group | cut -d: -f1,3 | sort) <(getent group | cut -d: -f1,3 | sort)
```

   Compared on 28 Dec 2026: no blocker. Fine: accounts that own nothing copied, such as sddm on the old box,
   lightdm and colord on the new one, wpa_supplicant, geoclue, fwupd-refresh, systemd-oom, systemd-coredump, nscd,
   nm-iodine, polkituser, podman, resolvconf.
   Blocker: a different number for facc, media, plex, caddy, sonarr, radarr, syncthing or any
   account pinned in `hosts/nixex/default.nix`. Pin the old number there on nixpad (5.8 commits it).
   NixOS won't change the ID of an account that already exists, so also change it by hand and
   hand over what the new number already owns:

```sh
sudo usermod -u <old-uid> <user>      # or: sudo groupmod -g <old-gid> <group>
sudo find / /home /var/log -xdev -uid <new-uid> -exec chown -h <old-uid> {} +   # -gid / chgrp for a group
# on nixpad
nixos-rebuild switch --flake 'path:.#nixex' --target-host facc@<new-ts-name> --elevate sudo --ask-elevate-password
```

   Then re-run the stop line and this check.

4. Copy state. n8n and prowlarr use DynamicUser, so their data is under `/var/lib/private`.
   `/var/lib/tailscale` is not copied: the new box keeps its own node and takes the name in 5.7.
   About 27 GB, with the cast photos (`metadata/People`, 3.7 GB): Jellyfin's database lists them, and it only
   downloads photos for newly added people. Left out: Jellyfin's old backups (16 GB), caches and logs.

   rsync has no terminal to ask for the old box's sudo password, so a private folder there hands it over. Not in
   `/dev/shm`: it is emptied when the SSH session ends. From the new box, as facc:

```sh
ssh -t facc@nixex-old 'umask 077; mkdir -p /tmp/nixex-move && cd /tmp/nixex-move &&
  printf "#!/bin/sh\ncat /tmp/nixex-move/pw\n" > ask && chmod 700 ask &&
  printf "sudo password of the old box: " && read -rs p && printf "%s\n" "$p" > pw &&
  SUDO_ASKPASS=$PWD/ask sudo -A true && echo READY'   # must end with READY
```

   Then as root on the new box. The copy stops at the first failure and ends with `COPY OK` only if everything
   went through. Add `-n` to `pull` to only list what it would do.

```sh
sudo -i
install -d -m 0700 /var/lib/private
(
  pull() {
    rsync -aHAX --numeric-ids -e 'ssh -o StrictHostKeyChecking=accept-new' \
      --rsync-path='SUDO_ASKPASS=/tmp/nixex-move/ask sudo -A rsync' "$@"
  }
  for d in caddy hermes jellyfin obsidian-vault plex plexpy radarr sonarr servermon \
           telegram-bot-api telegram-bot-api-secrets vault-history vault-snapshot vaultsync \
           private/n8n private/prowlarr; do
    skip=()
    case $d in
      jellyfin) skip=(--exclude=/data/backups/ --exclude=/log/) ;;
      plex) skip=("--exclude=/Plex Media Server/Cache/" "--exclude=/Plex Media Server/Logs/"
                  "--exclude=/Plex Media Server/Crash Reports/") ;;
    esac
    pull --delete --mkpath "${skip[@]}" "facc@nixex-old:/var/lib/$d/" "/var/lib/$d/" \
      || { echo "FAILED: $d"; exit 1; }
  done
  # whole home (qBittorrent settings and torrents, rclone, syncthing identity, gh, TgC2C...), without
  # the old config checkout and keeping this box's Home Manager profile
  pull --exclude=.cache/ --exclude=dotfiles/nix-config/ \
    --exclude=.nix-profile --exclude=.local/state/nix/ --exclude=.local/state/home-manager/ \
    facc@nixex-old:/home/facc/ /home/facc/ || { echo "FAILED: home"; exit 1; }
  # the copy brought links into the old box's /nix/store (git config among them): relink
  systemctl restart home-manager-facc || { echo "FAILED: home-manager"; exit 1; }
  echo "COPY OK"
)
exit   # back to facc
ssh facc@nixex-old rm -r /tmp/nixex-move   # the password; only after COPY OK
```

   Then the old SSD's `/mnt/ssd512`, which becomes a plain folder on the system disk. The disk itself stays in the
   old box. A first pass ran on 28 Dec 2026 with everything still running; this one adds the unfinished downloads,
   which only copy cleanly with qBittorrent stopped. The script leaves out finished downloads that the library
   already has. It must end with `COPY OK`:

```sh
sudo bash ~/copy-ssd512.sh final   # from ~/agent-files/nixex-install on nixpad
```

   It has to finish before Syncthing starts: with the wallpapers missing, Syncthing could take them for deleted and
   delete them on the other machines too.

   Not copied on purpose: Nextcloud, Copyparty and Jellyseerr (dropped), container images (downloaded again),
   `/etc/media-monitor.env` and `/root/.hermes` (nothing uses them any more). Set by hand: the LAN address and
   Taildrive shares (5.7), the RustDesk password (step 4), Wi-Fi if wanted (step 2).

   Before Jellyfin starts on the copy, do steps 2-4 of the recipe in
   `~/agent-files/nixex-install/rehearsal/README.md` on nixpad. They repair the version links that hide 210
   episodes and add the plugin that joins the 1080p and 4K copies. A test run kept the account, watched marks,
   manual matches and custom images.

5. Power off the old box, only once 5.3 shows no blocker and 5.4 printed `COPY OK`.
   Otherwise fix the cause and re-run 5.4 (rsync only sends the difference).

```sh
ssh -t facc@nixex-old sudo poweroff
```

6. Move the disks: 16TB (USB), and 16TBb if it's back from nixossone. The pool works without 16TBb.
7. Tailscale admin console: rename `<new-ts-name>` to `nixex` (untick auto-generate), and check that it has the
   tag `tag:serverr` like the old box and that its key expiry is off (otherwise it drops off the tailnet in
   180 days, and there's no other way in). The new box has its own SSH host keys, so on each machine that
   connected to the old one: `ssh-keygen -R nixex` (and the `nixex.<tailnet>.ts.net` name if used).
   Then on the new box, what the old one had set by hand:

```sh
tailscale drive share mainet /mnt/mediapool/mainet   # Taildrive shares, as facc
tailscale drive share ssd512 /mnt/ssd512              # a folder now, same share name
nmcli -t con show --active   # the Ethernet profile's name, usually "Wired connection 1"
sudo nmcli con mod "Wired connection 1" ipv4.method manual ipv4.addresses 192.168.1.147/24 \
  ipv4.gateway 192.168.1.1 ipv4.dns "1.1.1.1 8.8.4.4 1.0.0.1"   # same LAN address as the old box
```

   Leave `ipv6.method` on auto: without IPv6, remote devices fall back to a slow Tailscale relay.
8. On nixpad, commit any ID pins from 5.3 and the servermon fixes, then rebuild and reboot:

```sh
git add hosts/nixex hosts/common/optional/services/servermon.nix
git commit -m "chore(nixex): settle IDs and disk names from install day"
git push
nixos-rebuild boot --flake 'path:.#nixex' --target-host facc@nixex --elevate sudo --ask-elevate-password
ssh -t facc@nixex sudo reboot
```

## 6. Verify

```sh
systemctl --failed                    # empty
systemctl list-timers                 # the 6 timers from step 2 are scheduled
for m in /mnt/media/16TB /mnt/media/16TBb /mnt/mediapool/mainet; do
  findmnt "$m" >/dev/null || echo "MISSING $m"
done                                  # prints nothing (16TBb only if you left it unplugged)
tailscale drive list                  # mainet and ssd512, both as facc
sudo find /var/lib /home/facc /mnt/ssd512/ /mnt/media/16TB /mnt/media/16TBb -xdev \
  \( -nouser -o -nogroup \) -print | head   # empty: every copied file has a known owner
sudo systemctl start vaultsync.service vault-snapshot.service
journalctl -u vaultsync -u vault-snapshot -n 30
journalctl -u smartd -b | grep 'monitor" list'   # one line each: usb-Seagate..., nvme-SSSTC..., nvme-PM981...
```

By hand:
- Jellyfin: steps 5 and 6 of the recipe from 5.4 (scan, merge versions, check the watched marks).
- Plex still belongs to the account: `curl -s localhost:32400/identity` says `claimed="1"`. If not, sign in at
  localhost:32400/web through `ssh -L 32400:localhost:32400 nixex`.
- Plex and Jellyfin play a file.
- qBittorrent: recheck the unfinished downloads, they keep their progress. Missing files are expected for finished
  downloads left out in 5.4 (remove those entries, not the files) and for torrents on 16TBb while it's away.
  For the ones to seed forever: right-click > Limit share ratio > no limit.
- Sonarr, Radarr (and 4K), Prowlarr: no health errors, root folders on the pool.
- Syncthing (`ssh -L 8384:localhost:8384 nixex`, open localhost:8384): folders up to date.
- Hermes dashboard on `https://nixex.<tailnet>.ts.net:8443` loads; if caddy shows a cert error,
  `sudo systemctl restart caddy`.
- servermon sends its Telegram startup message.
- The headless check from step 4 against `facc@nixex`, disks attached (skip its stop line).

## 7. Rollback

The old box and its system disk are unchanged.

1. Power off the new box, move the disks back.
2. Tailscale admin console: rename the new box (e.g. `nixex-new`) and `nixex-old` back to `nixex`.
3. Boot the old box. Its state is as of the cutover: anything changed on the new box since is not there.

Boot its existing generation and don't rebuild it: this branch, and `flakes` once merged, only fit the new laptop.

## 8. Merge

Once the new box has run cleanly for a while, mark the PR ready and merge it into `flakes`.

## 9. Later: a disk of its own for downloads

`/mnt/ssd512` shares the 256 GB system disk for now (servermon warns below 50 GB free). Once the laptop's internal
512 GB disk is free for it: format it, stop what uses the folder (`qBittorrent`,
`syncthing`, Sonarr, Radarr, Plex and Jellyfin), copy the folder's content onto the disk, then add a
`fileSystems."/mnt/ssd512"` entry with its UUID in `hardware-configuration.nix`. Nothing changes in the apps.
