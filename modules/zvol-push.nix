# SPDX-License-Identifier: MIT OR Apache-2.0
# zvol-push.nix — the SENDER of the streams case of lib.appBackups (nixbackup.zvolPush): a block device that an app keeps a filesystem
# on (a replicated volume's backing zvol, for example) is backed up as what it is, a ZFS stream, frozen for the moment of its snapshot.
#
# One unit per stream, `zvol-push-<name>`, on a calendar. It runs ONLY on the node that has the filesystem mounted (the one place where a
# freeze means anything; with replicated block storage, the Primary): `ConditionPathIsMountPoint`. There it hands one round to znapzend
# (`--runonce=<dataset>`), whose plan this module writes on the dataset first:
#   pre_znap_cmd   fsfreeze --freeze <mountpoint>   (the journal is flushed and the filesystem quiet for the length of `zfs snapshot`)
#   post_znap_cmd  fsfreeze --unfreeze <mountpoint> (and the unit's ExecStopPost thaws it whatever happened in between)
#   destination    <host alias>:<destination root>/<name>, sent raw (`zfs send -w`: no recompression; a fresh destination is created by
#                  the receive itself), only the newest snapshot since the last common one (`--skipIntermediates`: a foreign snapshot
#                  of the dataset, e.g. another job's, never travels), received unmounted.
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
  };

  config = lib.mkIf cfg.enable {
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
        path = [ zfs pkgs.openssh pkgs.coreutils pkgs.util-linux ];
        serviceConfig = {
          Type = "oneshot";
          ExecStartPre = "${pkgs.znapzend}/bin/znapzendzetup import --write ${s.dataset} ${zetup name s}";
          ExecStart = "${pkgs.znapzend}/bin/znapzend --logto=syslog::daemon --loglevel=info --runonce=${s.dataset} --features=recvu,sendRaw --autoCreation --skipIntermediates --skipOnPreSnapCmdFail";
          # whatever failed in between, the filesystem must not stay frozen (a second thaw fails harmlessly)
          ExecStopPost = "-${fsfreeze} --unfreeze ${s.mountpoint}";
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
