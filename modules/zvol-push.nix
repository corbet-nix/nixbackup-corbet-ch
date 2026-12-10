# SPDX-License-Identifier: MIT OR Apache-2.0
# zvol-push.nix — the SENDER of the streams case of lib.appBackups (nixbackup.zvolPush): a block device that an app keeps a filesystem
# on (a replicated volume's backing zvol, for example) is backed up as what it is, a ZFS stream, frozen for the moment of its snapshot.
#
# One unit per stream, `zvol-push-<name>`, on a calendar. It runs ONLY on the node that has the filesystem mounted (the one place where a
# freeze means anything; with replicated block storage, the Primary): `ConditionPathIsMountPoint`. There it hands one round to znapzend
# (`--runonce=<dataset>`), whose plan this module writes on the dataset first:
#   pre_znap_cmd   fsfreeze --freeze <mountpoint>   (the journal is flushed and the filesystem quiet for the length of `zfs snapshot`)
#   post_znap_cmd  fsfreeze --unfreeze <mountpoint> (and the unit's ExecStopPost thaws it if a round died in between)
#   destination    <host alias>:<destination root>/<name>, sent raw (`zfs send -w`: no recompression), only the newest snapshot since
#                  the last common one (`--skipIntermediates`: a foreign snapshot of the dataset, e.g. another job's, never travels),
#                  received unmounted.
# znapzend 0.23 never creates a destination for a raw send: it skips a missing one with a warning and exits 0 (and its --autoCreation
# would make a filesystem, while the source is a volume). So the unit's round is a script around it:
#   1. note the time, run znapzend's round;
#   2. find this round's snapshot (the newest of the dataset in znapzend's name format, created at or after that time; none = the
#      freeze or the snapshot failed: the unit fails);
#   3. no destination yet: the first round sends that snapshot in full (`zfs send -w <snap> | ssh <alias> zfs recv -u <dst>`), which
#      creates the volume under the node's subtree (the receiver's parent exists, its `zfs allow` grants create and receive).
# The ARRIVAL is proven by the stream's entry in nixbackup.backups (modules/backups.nix, unit backup-proof-zvol-push-<name>): after a
# successful round it finds the round's snapshot again and asks the receiver, over the same forced command, for <dst>@<that snapshot>.
# A clean round thaws in post_znap_cmd, so the ExecStopPost thaw finds nothing frozen; it stays quiet on exactly that answer
# (EINVAL, "not frozen") and reports any other one.
# znapzend does the snapshot, the incremental send and both retentions; this module adds the freeze, the primary-only condition and the
# declared plan (see README "Deliberately out of scope": nixbackup still schedules nothing of znapzend's own beyond this one round).
# Each sender keeps its own chain (its own destination subtree): when the mounting node changes, the new node continues from the last
# snapshot it has in common with its own subtree, or sends in full once.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixbackup.zvolPush;
  zfs = config.boot.zfs.package;
  fsfreeze = "${pkgs.util-linux}/bin/fsfreeze";
  # the znapzend snapshot name of zetup's tsformat (%Y-%m-%d-%H%M%S)
  snapPattern = "@[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}$";
  round = name: s: pkgs.writeShellScript "zvol-push-${name}" ''
    set -uo pipefail
    ds=${lib.escapeShellArg s.dataset}
    dst=${lib.escapeShellArg "${cfg.destinationRoot}/${name}"}
    alias=${lib.escapeShellArg cfg.hostAlias}
    start=$(date +%s)
    ${pkgs.znapzend}/bin/znapzend --logto=syslog::daemon --loglevel=info --runonce="$ds" \
      --features=recvu,sendRaw --autoCreation --skipIntermediates --skipOnPreSnapCmdFail
    zrc=$?
    snap=$(zfs list -H -o name -t snapshot -s creation -d 1 "$ds" | grep -E '${snapPattern}' | tail -n 1)
    [ -n "$snap" ] || { echo "zvol-push ${name}: $ds has no znapzend snapshot" >&2; exit 1; }
    created=$(zfs get -Hp -o value creation "$snap")
    [ "$created" -ge "$start" ] || { echo "zvol-push ${name}: no snapshot this round (the newest, $snap, is older; znapzend exit $zrc)" >&2; exit 1; }
    if ! ssh "$alias" zfs list -H -o name "$dst" >/dev/null 2>&1; then
      echo "zvol-push ${name}: $alias:$dst does not exist: first round, sending $snap in full"
      zfs send -w "$snap" | ssh "$alias" zfs recv -u "$dst" || { echo "zvol-push ${name}: the full send of $snap failed" >&2; exit 1; }
    fi
    [ "$zrc" = 0 ] || { echo "zvol-push ${name}: znapzend exited $zrc" >&2; exit 1; }
    echo "zvol-push ${name}: $snap sent to $alias:$dst (the arrival is proven by backup-proof-zvol-push-${name})"
  '';
  # nixbackup.backups proof: `<proof> <start epoch>`: the round's snapshot (created since the start) is on the receiver
  proof = name: s: pkgs.writeShellScript "zvol-push-${name}-proof" ''
    set -uo pipefail
    export PATH=${lib.makeBinPath [ zfs pkgs.openssh pkgs.coreutils pkgs.gnugrep ]}
    ds=${lib.escapeShellArg s.dataset}
    dst=${lib.escapeShellArg "${cfg.destinationRoot}/${name}"}
    snap=$(zfs list -H -o name -t snapshot -s creation -d 1 "$ds" | grep -E '${snapPattern}' | tail -n 1)
    [ -n "$snap" ] && [ "$(zfs get -Hp -o value creation "$snap")" -ge "$1" ] || { echo "zvol-push ${name}: no snapshot of $ds since the run's start" >&2; exit 1; }
    ssh ${lib.escapeShellArg cfg.hostAlias} zfs list -H -o name -t snapshot "$dst@''${snap#*@}" >/dev/null \
      || { echo "zvol-push ${name}: the receiver holds no $dst@''${snap#*@}" >&2; exit 1; }
  '';
  thaw = name: s: pkgs.writeShellScript "zvol-push-${name}-thaw" ''
    out=$(${fsfreeze} --unfreeze ${lib.escapeShellArg s.mountpoint} 2>&1)
    case $?:$out in
      0:*) echo "zvol-push ${name}: ${s.mountpoint} was still frozen after the round: thawed" >&2 ;;
      *"Invalid argument"*) ;;
      *) echo "zvol-push ${name}: thawing ${s.mountpoint}: $out" >&2; exit 1 ;;
    esac
  '';
  zetup = name: s: pkgs.writeText "zvol-push-${name}.zetup" ''
    dst_home=${cfg.hostAlias}:${cfg.destinationRoot}/${name}
    dst_home_plan=${cfg.destinationPlan}
    enabled=on
    mbuffer=off
    mbuffer_size=1G
    post_znap_cmd=${fsfreeze} --unfreeze ${s.mountpoint}
    pre_znap_cmd=${fsfreeze} --freeze ${s.mountpoint}
    recursive=off
    src=${s.dataset}
    src_plan=${cfg.sourcePlan}
    tsformat=%Y-%m-%d-%H%M%S
    zend_delay=0
  '';
in
{
  options.nixbackup.zvolPush = {
    enable = lib.mkEnableOption "frozen ZFS snapshots of mounted zvols, sent as increments to a receiver (znapzend, one round per night)";

    streams = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          dataset = lib.mkOption { type = lib.types.str; description = "The zvol (or dataset) to snapshot and send."; };
          mountpoint = lib.mkOption { type = lib.types.str; description = "Where its filesystem is mounted on the node that may send (frozen around the snapshot)."; };
          after = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; description = "Units the round runs after (e.g. the mount unit)."; };
        };
      });
      default = { };
      description = "The streams, by name (the name is the destination's last path element).";
    };

    hostAlias = lib.mkOption { type = lib.types.str; description = "The ssh Host alias of the receiver (no `@`: znapzend splits user@host badly)."; };
    hostName = lib.mkOption { type = lib.types.str; description = "The receiver's address."; };
    user = lib.mkOption { type = lib.types.str; description = "The receiver's stream user."; };
    identityFile = lib.mkOption { type = lib.types.str; description = "This node's ssh identity for the receiver."; };
    knownHosts = lib.mkOption { type = lib.types.str; description = "The receiver's host key line(s) (`<address> ssh-ed25519 ...`)."; };
    destinationRoot = lib.mkOption { type = lib.types.str; description = "This node's own subtree on the receiver."; };
    sourcePlan = lib.mkOption { type = lib.types.str; example = "1weeks=>1days"; description = "znapzend retention on the node (canonical units)."; };
    destinationPlan = lib.mkOption { type = lib.types.str; example = "30days=>1days,1years=>1months"; description = "znapzend retention on the receiver (canonical units)."; };
    onCalendar = lib.mkOption { type = lib.types.str; example = "*-*-* 02:00:00 Europe/Zurich"; description = "When the nightly round runs."; };
    runMinutes = lib.mkOption {
      type = lib.types.ints.positive;
      description = "The measured duration of the longest round (a first full send), for the derived freshness deadline of the arrival proofs (nixbackup.backups).";
    };
  };

  imports = [ ./backups.nix ];

  config = lib.mkIf cfg.enable {
    # every stream is a backup job with an arrival proof (modules/backups.nix)
    nixbackup.backups = lib.mapAttrs'
      (name: s: lib.nameValuePair "zvol-push-${name}" { unit = "zvol-push-${name}"; proof = proof name s; inherit (cfg) runMinutes; })
      cfg.streams;

    # NixOS's /etc/ssh/ssh_config includes no ssh_config.d/*.conf, so the alias goes into ssh_config itself (a snippet there was never read:
    # every round failed with "Could not resolve hostname", 2026-12-09).
    programs.ssh.extraConfig = ''
      Host ${cfg.hostAlias}
        HostName ${cfg.hostName}
        User ${cfg.user}
        IdentityFile ${cfg.identityFile}
        IdentitiesOnly yes
        BatchMode yes
        StrictHostKeyChecking yes
        UserKnownHostsFile /etc/ssh/zvol-push-known-hosts
        ServerAliveInterval 30
    '';
    environment.etc."ssh/zvol-push-known-hosts".text = cfg.knownHosts + "\n";

    systemd.services = lib.mapAttrs'
      (name: s: lib.nameValuePair "zvol-push-${name}" {
        description = "Frozen ZFS snapshot of ${s.dataset} and its increment to ${cfg.hostAlias} (only where ${s.mountpoint} is mounted)";
        restartIfChanged = false;
        stopIfChanged = false;
        after = s.after ++ [ "network-online.target" ];
        wants = [ "network-online.target" ];
        unitConfig.ConditionPathIsMountPoint = s.mountpoint;
        path = [ zfs pkgs.openssh pkgs.coreutils pkgs.util-linux pkgs.gnugrep ];
        serviceConfig = {
          Type = "oneshot";
          ExecStartPre = "${pkgs.znapzend}/bin/znapzendzetup import --write ${s.dataset} ${zetup name s}";
          ExecStart = round name s;
          # whatever failed in between, the filesystem must not stay frozen
          ExecStopPost = thaw name s;
        };
      })
      cfg.streams;

    systemd.timers = lib.mapAttrs'
      (name: _: lib.nameValuePair "zvol-push-${name}" {
        description = "Nightly frozen snapshot and increment of ${name}";
        wantedBy = [ "timers.target" ];
        timerConfig = { OnCalendar = cfg.onCalendar; Persistent = false; };
      })
      cfg.streams;
  };
}
