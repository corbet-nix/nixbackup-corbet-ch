# SPDX-License-Identifier: MIT OR Apache-2.0
# app-receiver.nix — the RECEIVER of lib.appBackups (nixbackup.appReceiver): the host where the per-app backups land.
#
# Feed it the `host` and `verifyItems` views of lib.appBackups; it owns what the copies need on this host and nothing else:
#
#   datasets   one per S3 bucket (the pull writes the objects as files) and one per files app (the push writes its trees), created and
#              shaped by `app-backups-layout` (a oneshot, re-run on every change of the list): mounted where the caller says, root-owned
#              (buckets) or owned by the unprivileged receiver user (files), each with a marker the writers check first, so a dataset
#              that is not mounted is never written through its empty mountpoint. A bucket with a `seed` (local trees that already hold
#              its objects) is filled from them once, locally, by `app-backups-seed@<bucket>`, before its first pull may run.
#              The stream destinations (`<streamRoot>/<sender>/<sub>`) are parents only: the senders' receives create the zvols below,
#              volmode=none (no device nodes for backups), with a ZFS delegation for the unprivileged stream user. Pair them with
#              nixbackup.destinations (`receiveDestinations` below) so they stay read-only and unmounted.
#   doors      the ssh keys of the senders, each restricted (`restrict`, `from=`) to a FORCED COMMAND: files keys to rrsync -wo on
#              their own app's directory (scripts/app-backups/recv-files.sh), sender-node keys to the zfs allowlist of their own subtree
#              (scripts/app-backups/recv-zfs.py). Opening the ssh port to the senders is the caller's (its firewall knows its links).
#   verify     `app-backups-verify`, started by `app-backups-arrived.path` whenever a writer drops its arrival stamp (an event, never a
#              timer), runs scripts/app-backups/verify.sh at IDLE CPU and IO priority, so it never takes performance from the host's
#              own work. Its verdicts are stamp files (a bare epoch): `monitorTargets` below hands them to nixbackup.monitor as
#              kind = "stampfile" targets.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixbackup.appReceiver;
  scripts = ../scripts/app-backups;
  zfs = config.boot.zfs.package;
  arrived = "${cfg.stateDir}/arrived";

  recvFiles = pkgs.writeShellScript "app-backup-recv-files" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.rrsync pkgs.rsync ]}
    exec ${pkgs.bash}/bin/bash ${scripts}/recv-files.sh "$@"
  '';
  recvZfs = pkgs.writeShellScript "app-backup-recv-zfs" ''
    export ZFS=${zfs}/bin/zfs
    exec ${pkgs.python3}/bin/python3 -I ${scripts}/recv-zfs.py "$@"
  '';
  verifyItems = pkgs.writeText "app-backups-verify.json" (builtins.toJSON cfg.verifyItems);
  q = lib.escapeShellArg;

  layout = pkgs.writeShellScript "app-backups-layout" ''
    set -u
    export PATH=${lib.makeBinPath [ zfs pkgs.coreutils pkgs.util-linux pkgs.systemd ]}
    has() { zfs list -H -o name "$1" >/dev/null 2>&1; }
    setp() { [ "$(zfs get -H -o value "$2" "$1")" = "$3" ] || zfs set "$2=$3" "$1" || echo "$1: cannot set $2=$3" >&2; }
    rc=0
    # mounted <dataset> <mountpoint>: every mount on that place is this dataset. A dataset can be mounted twice on one place, and
    # findmnt then prints one line per mount. The order does not say which one is visible (a moved mount keeps its old id), so
    # anything else in the list refuses.
    mounted() { [ "$(findmnt -n -o SOURCE -M "$2" 2>/dev/null | sort -u)" = "$1" ]; }
    # mk <dataset> <mountpoint> <owner> <marker file>: a writable copy dataset, mounted, with its marker
    mk() {
      local ds=$1 mp=$2 owner=$3 marker=$4
      if ! has "$ds"; then
        zfs create -p -o mountpoint="$mp" -o canmount=on -o xattr=sa -o acltype=posix -o compression=lz4 -o recordsize=1M "$ds" \
          || { echo "$ds: cannot create" >&2; rc=1; return 1; }
        echo "$ds: created at $mp"
      fi
      setp "$ds" mountpoint "$mp"; setp "$ds" canmount on; setp "$ds" readonly off
      if ! mounted "$ds" "$mp"; then
        zfs mount "$ds" 2>/dev/null
        mounted "$ds" "$mp" || { echo "$ds: not mounted at $mp: left without its marker" >&2; rc=1; return 1; }
      fi
      chown "$owner" "$mp" && chmod 0700 "$mp"
      mkdir -p "$(dirname "$mp/$marker")"
      printf '%s\n' "$ds" >"$mp/$marker"
    }
    ${lib.concatMapStringsSep "\n" (b: ''
      if mk ${q b.dataset} ${q b.mount} root:root .app-backup/dataset; then
        ${if b.seed == { } then "touch ${q b.mount}/.app-backup/ready" else ''
          [ -e ${q b.mount}/.app-backup/ready ] || systemctl start --no-block ${q "app-backups-seed@${b.bucket}.service"}''}
      fi
    '') cfg.buckets}
    ${lib.concatMapStringsSep "\n" (f: "mk ${q f.dataset} ${q f.mount} ${q "${cfg.files.user}:${cfg.files.user}"} .app-backup-dataset || true") cfg.files.apps}
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (sender: prefix: ''
      if ! has ${q prefix}; then
        zfs create -p -o canmount=off -o volmode=none ${q prefix} || { echo ${q "${prefix}: cannot create"} >&2; rc=1; }
      fi
      if has ${q prefix}; then
        setp ${q prefix} volmode none
        zfs allow -u ${q cfg.streams.user} create,destroy,mount,receive,rollback,hold,release,userprop,volsize,volmode,refreservation,readonly ${q prefix} \
          || { echo ${q "${prefix}: cannot delegate to ${cfg.streams.user}"} >&2; rc=1; }
      fi
    '') (lib.optionalAttrs (cfg.streams.resources != [ ]) cfg.streams.prefixes))}
    exit $rc
  '';

  seed = pkgs.writeShellScript "app-backups-seed" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.rsync pkgs.jq ]}
    b=$1
    plan=$(jq -c --arg b "$b" '.[] | select(.bucket == $b)' ${pkgs.writeText "app-backups-seeds.json" (builtins.toJSON cfg.buckets)})
    mp=$(jq -r .mount <<<"$plan")
    [ -f "$mp/.app-backup/dataset" ] || { echo "seed $b: $mp is not the dataset" >&2; exit 1; }
    # local copies only (never the network): the trees that already hold the bucket's objects, with their modification times
    for prefix in $(jq -r '.seed | keys[]' <<<"$plan"); do
      from=$(jq -r --arg p "$prefix" '.seed[$p]' <<<"$plan")
      echo "seed $b: $from -> $prefix/"
      rsync -a --no-owner --no-group "$from/" "$mp/$prefix/"
    done
    touch "$mp/.app-backup/ready"
    echo "seed $b: ready"
  '';

  idle = {
    Nice = 19;
    CPUSchedulingPolicy = "idle";
    IOSchedulingClass = "idle";
  };
in
{
  options.nixbackup.appReceiver = {
    enable = lib.mkEnableOption "the receiver of nixbackup's per-app backups (lib.appBackups): datasets, forced-command doors, idle-priority verification";

    arrivalSchedule = lib.mkOption {
      type = lib.types.str;
      example = "*-*-* 02:00:00 Europe/Zurich";
      description = "OnCalendar of the senders' nightly runs: the verification is started by their arrivals, so this schedule bounds it (nixbackup.backups).";
    };

    verifyRunMinutes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "The run time assumed for the verification's arrival-proof limit until a run has been measured.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/app-backups";
      description = "Arrival stamps (arrived/), verdicts (verified/, failed/). The S3 pulls write their arrival stamps here through a hostPath.";
    };

    buckets = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "lib.appBackups' `host.buckets`: { bucket; dataset; mount; seed; } for every live bucket.";
    };

    files = {
      user = lib.mkOption { type = lib.types.str; default = "app-backup"; description = "The unprivileged user the files pushes write as."; };
      apps = lib.mkOption { type = lib.types.listOf lib.types.attrs; default = [ ]; description = "lib.appBackups' `host.files`: { app; dataset; mount; }."; };
      keys = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "The PUBLIC key of each files app's push (app -> `ssh-ed25519 ...`). An app without a key gets no door.";
      };
      from = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; description = "Source addresses the files keys are accepted from (`from=`)."; };
    };

    streams = {
      user = lib.mkOption { type = lib.types.str; default = "zvol-stream"; description = "The unprivileged user the senders' receives run as (ZFS delegation)."; };
      resources = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; description = "lib.appBackups' `host.streams`."; };
      prefixes = lib.mkOption { type = lib.types.attrsOf lib.types.str; default = { }; description = "lib.appBackups' `host.streamPrefixes`: sender -> its destination subtree."; };
      senders = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule {
          options = {
            address = lib.mkOption { type = lib.types.str; description = "The one address the sender's key is accepted from."; };
            key = lib.mkOption { type = lib.types.str; description = "The sender's PUBLIC key (`ssh-ed25519 ...`)."; };
          };
        });
        default = { };
        description = "The sender nodes, by name (the names of `prefixes`).";
      };
    };

    verifyItems = lib.mkOption { type = lib.types.listOf lib.types.attrs; default = [ ]; description = "lib.appBackups' `verifyItems`."; };

    monitorTargets = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      description = "Derived: one nixbackup.monitor stampfile target per verified item (merge it into nixbackup.monitor.targets).";
      default = lib.listToAttrs (map
        (i: {
          name = "app-backup-${i.id}";
          value = { kind = "stampfile"; maxAgeHours = cfg.maxAgeHours; paths = [ "${cfg.stateDir}/verified/${i.id}" ]; };
        })
        cfg.verifyItems);
    };

    maxAgeHours = lib.mkOption { type = lib.types.int; default = 26; description = "Freshness deadline of a verdict (a nightly set plus the verification)."; };

    receiveDestinations = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = "Derived: the stream destination roots, for nixbackup.destinations.datasets.";
      default = if cfg.streams.resources == [ ] then [ ] else lib.attrValues cfg.streams.prefixes;
    };
  };

  imports = [ ./backups.nix ];

  config = lib.mkIf cfg.enable {
    # The verification is itself the destination's proof of every arrival; its entry proves that the run judged every set that had
    # arrived before it started: for every arrival stamp older than the run, a verdict `verified` at least as new, and no newer `failed`.
    nixbackup.backups.app-backups-verify = {
      unit = "app-backups-verify";
      runMinutes = cfg.verifyRunMinutes;
      schedule = cfg.arrivalSchedule;
      boundBy = "the arrival of a set (the senders' nightly pushes and pulls write arrived/<id>)";
      proof = pkgs.writeShellScript "app-backups-verify-proof" ''
        set -uo pipefail
        export PATH=${lib.makeBinPath [ pkgs.coreutils ]}
        st=${lib.escapeShellArg cfg.stateDir} bad=0
        ids=" ${lib.concatMapStringsSep " " (i: i.id) cfg.verifyItems} "
        for a in "$st"/arrived/*; do
          [ -f "$a" ] || continue
          [ "$(stat -c %Y "$a")" -lt "$1" ] || continue
          id=$(basename "$a"); id=''${id%%@*}
          case "$ids" in *" $id "*) ;; *) continue ;; esac  # declared items only
          v=$st/verified/$id f=$st/failed/$id
          if [ ! -e "$v" ] || [ "$v" -ot "$a" ]; then echo "app-backups-verify: $id arrived ($(basename "$a")) without a verdict 'verified' since" >&2; bad=1
          elif [ -e "$f" ] && [ "$f" -nt "$v" ]; then echo "app-backups-verify: $id failed after its last pass" >&2; bad=1; fi
        done
        exit "$bad"
      '';
    };

    assertions = [{
      assertion = lib.all (s: cfg.streams.senders ? ${s}) (lib.optionals (cfg.streams.resources != [ ]) (lib.attrNames cfg.streams.prefixes));
      message = "nixbackup.appReceiver: every stream prefix needs its sender (address and key) in streams.senders.";
    }];

    users.groups.app-backups = { };
    users.groups.${cfg.files.user} = lib.mkIf (cfg.files.apps != [ ]) { };
    users.users.${cfg.files.user} = lib.mkIf (cfg.files.apps != [ ]) {
      isSystemUser = true;
      group = cfg.files.user;
      extraGroups = [ "app-backups" ];
      home = "${cfg.stateDir}/${cfg.files.user}";
      createHome = true;
      shell = "${pkgs.bash}/bin/bash"; # sshd runs the forced command through the login shell
      hashedPassword = "*"; # no password; "*" (not "!") because sshd refuses an account whose password field is locked
      openssh.authorizedKeys.keys = lib.concatMap
        (f: lib.optional (cfg.files.keys ? ${f.app})
          ''restrict,from="${lib.concatStringsSep "," cfg.files.from}",command="${recvFiles} ${f.app} ${f.mount} ${arrived}" ${cfg.files.keys.${f.app}}'')
        cfg.files.apps;
    };
    users.groups.${cfg.streams.user} = lib.mkIf (cfg.streams.resources != [ ]) { };
    users.users.${cfg.streams.user} = lib.mkIf (cfg.streams.resources != [ ]) {
      isSystemUser = true;
      group = cfg.streams.user;
      extraGroups = [ "app-backups" ];
      home = "${cfg.stateDir}/${cfg.streams.user}";
      createHome = true;
      shell = "${pkgs.bash}/bin/bash";
      hashedPassword = "*";
      openssh.authorizedKeys.keys = lib.mapAttrsToList
        (sender: s: ''restrict,from="${s.address}",command="${recvZfs} ${sender} ${cfg.streams.prefixes.${sender}} ${arrived}" ${s.key}'')
        (lib.filterAttrs (n: _: cfg.streams.prefixes ? ${n}) cfg.streams.senders);
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0755 root root -"
      "d ${arrived} 2770 root app-backups -"
      "d ${cfg.stateDir}/verified 0755 root root -"
      "d ${cfg.stateDir}/failed 0755 root root -"
    ];

    systemd.services.app-backups-layout = {
      description = "The datasets of the per-app backups (nixbackup.appReceiver), converged";
      after = [ "zfs-mount.service" ];
      wantedBy = [ "multi-user.target" ];
      restartIfChanged = true;
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = layout; };
    };

    systemd.services."app-backups-seed@" = {
      description = "Seed the S3 copy %i from the local trees that already hold its objects (once, before its first pull)";
      restartIfChanged = false;
      stopIfChanged = false;
      serviceConfig = idle // { Type = "oneshot"; ExecStart = "${seed} %i"; };
    };

    systemd.paths.app-backups-arrived = {
      description = "A night's per-app backup set has arrived";
      wantedBy = [ "paths.target" ];
      pathConfig = { PathChanged = arrived; Unit = "app-backups-verify.service"; };
    };

    systemd.services.app-backups-verify = {
      # started by every arrival: a night's burst of arrivals must never hit the start rate limit (start-limit-hit left a set
      # unverified); the loop of verify.sh picks up what arrives while it runs
      unitConfig.StartLimitIntervalSec = 0;
      description = "Verify the arrived per-app backups (idle priority: never takes performance from the host's own work)";
      restartIfChanged = false;
      stopIfChanged = false;
      path = [ zfs pkgs.coreutils pkgs.diffutils pkgs.findutils pkgs.gawk pkgs.gnused pkgs.jq pkgs.sqlite pkgs.util-linux pkgs.systemd pkgs.xfsprogs pkgs.e2fsprogs ];
      serviceConfig = idle // { Type = "oneshot"; ExecStart = "${pkgs.bash}/bin/bash ${scripts}/verify.sh ${verifyItems} ${cfg.stateDir}"; };
    };
  };
}
