# SPDX-License-Identifier: MIT OR Apache-2.0
# files-pull.nix — copy a short list of FILES from a remote host home, on a schedule, verified.
#
# For the small state of a box that has no snapshot-capable file system to replicate from (an XFS or ext4 VM) and whose state is a
# handful of files: a host key, a mesh identity, a quota ledger. This host reaches OUT over ssh and only READS (the same trust direction
# as btrbkPull: the remote holds no credential into this side). One run per job:
#
#   1. `tar` of the listed paths on the remote, streamed into a STAGING directory beside the destination (same file system);
#   2. `sha256sum` of the same paths on the remote, compared with the staged copies: a file that changed between the two reads, a path
#      missing on the remote or a short stream fails the run and leaves the destination as it was;
#   3. each verified file is renamed into place (atomic per file), the staging directory is removed.
#
# The destination holds the CURRENT copy only; its history is the snapshots of the dataset it lives on (pair it with whatever takes
# local snapshots there). A job's exit code is the verdict: a failed pull is a failed unit, never a silent partial copy.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixbackup.filesPull;

  job = lib.types.submodule {
    options = {
      remote = lib.mkOption {
        type = lib.types.str;
        example = "root@[2001:db8::1]";
        description = "The ssh destination (user@host). The user must be able to read every listed path.";
      };
      sshOptions = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "-i" "/root/.ssh/id_ed25519" "-o" "HostKeyAlias=box" "-o" "UserKnownHostsFile=/etc/nixbackup/box.known_hosts" ];
        description = "Extra ssh arguments: the identity, the pinned host key. BatchMode and StrictHostKeyChecking=yes are always set.";
      };
      root = lib.mkOption {
        type = lib.types.str;
        example = "/data";
        description = "The remote directory the paths are relative to.";
      };
      paths = lib.mkOption {
        type = lib.types.nonEmptyListOf lib.types.str;
        example = [ "system/conf/ssh/ssh_host_ed25519_key" "apps/data/ledger/ledger.jsonl" ];
        description = "Files below `root` to copy, relative, no `..`. Each one must exist on the remote, or the run fails.";
      };
      destination = lib.mkOption {
        type = lib.types.str;
        example = "/tank/backups/files/box";
        description = "The local directory that receives the files at their relative paths (it must exist: the dataset is the operator's).";
      };
      schedule = lib.mkOption {
        type = lib.types.str;
        default = "weekly";
        description = "systemd OnCalendar of the pull (Persistent: a missed run is made up).";
      };
      runMinutes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 1;
        description = "The run time assumed for the arrival proof's limit until a run has been measured (a handful of small files: a minute).";
      };
    };
  };

  script = name: j: pkgs.writeShellScript "nixbackup-files-pull-${name}" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.openssh pkgs.gnutar pkgs.coreutils pkgs.diffutils ]}
    dest=${lib.escapeShellArg j.destination}
    [ -d "$dest" ] || { echo "nixbackup-files-pull-${name}: the destination $dest does not exist" >&2; exit 1; }
    stage=$(mktemp -d "$dest/.incoming.XXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    ssh_() { ssh -o BatchMode=yes -o StrictHostKeyChecking=yes ${lib.escapeShellArgs j.sshOptions} ${lib.escapeShellArg j.remote} "$@"; }
    paths=(${lib.escapeShellArgs j.paths})
    # 1. the copy; owner, group and mode as on the remote
    ssh_ "cd ${lib.escapeShellArg j.root} && tar -cf - -- ${lib.escapeShellArgs j.paths}" | tar -xf - --same-owner --same-permissions -C "$stage"
    # 2. the proof: the remote's sums against the staged files
    ssh_ "cd ${lib.escapeShellArg j.root} && sha256sum -- ${lib.escapeShellArgs j.paths}" > "$stage/.remote.sha256"
    (cd "$stage" && sha256sum -- "''${paths[@]}") > "$stage/.local.sha256"
    if ! cmp -s "$stage/.remote.sha256" "$stage/.local.sha256"; then
      echo "nixbackup-files-pull-${name}: the copy differs from the remote (changed during the pull, or truncated); the destination is unchanged" >&2
      exit 1
    fi
    # 3. into place, one rename per file
    for p in "''${paths[@]}"; do
      install -d -m 0700 "$dest/$(dirname -- "$p")"
      mv -f -- "$stage/$p" "$dest/$p"
    done
    # the verified sums go with the copy: the arrival proof (nixbackup.backups) checks the destination against them
    install -m 0600 "$stage/.remote.sha256" "$dest/.nixbackup-files-pull.sha256"
    echo "nixbackup-files-pull-${name}: ''${#paths[@]} file(s) copied from ${j.remote} and verified (sha256)"
  '';
in
{
  options.nixbackup.filesPull = {
    jobs = lib.mkOption {
      type = lib.types.attrsOf job;
      default = { };
      description = "Named pulls; each becomes nixbackup-files-pull-<name>.service and its timer.";
    };
  };

  imports = [ ./backups.nix ];

  config = lib.mkIf (cfg.jobs != { }) {
    # arrival proof: the sums this run verified are in the destination (written after the renames) and every file matches them
    nixbackup.backups = lib.mapAttrs' (name: j: lib.nameValuePair "files-pull-${name}" {
      unit = "nixbackup-files-pull-${name}";
      inherit (j) runMinutes;
      proof = pkgs.writeShellScript "files-pull-${name}-proof" ''
        set -uo pipefail
        export PATH=${lib.makeBinPath [ pkgs.coreutils ]}
        sums=${lib.escapeShellArg j.destination}/.nixbackup-files-pull.sha256
        [ -e "$sums" ] && [ "$(stat -c %Y "$sums")" -ge "$1" ] || { echo "files-pull ${name}: no sums of this run in the destination" >&2; exit 1; }
        cd ${lib.escapeShellArg j.destination} && sha256sum --quiet -c "$sums"
      '';
    }) cfg.jobs;


    assertions = lib.mapAttrsToList (name: j: {
      assertion = lib.all (p: !(lib.hasPrefix "/" p) && !(lib.elem ".." (lib.splitString "/" p))) j.paths;
      message = "nixbackup.filesPull.jobs.${name}.paths must be relative and contain no `..`";
    }) cfg.jobs;

    systemd.services = lib.mapAttrs' (name: j: lib.nameValuePair "nixbackup-files-pull-${name}" {
      description = "Pull and verify ${toString (lib.length j.paths)} file(s) from ${j.remote} (nixbackup.filesPull.${name})";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = [ j.destination ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = script name j;
        UMask = "0077";
      };
    }) cfg.jobs;

    systemd.timers = lib.mapAttrs' (name: j: lib.nameValuePair "nixbackup-files-pull-${name}" {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = j.schedule; Persistent = true; };
    }) cfg.jobs;
  };
}
