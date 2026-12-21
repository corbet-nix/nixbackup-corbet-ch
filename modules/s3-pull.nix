# SPDX-License-Identifier: MIT OR Apache-2.0
# nixbackup.s3Pull -- nightly S3-to-ZFS prefix syncs with a wall-clock run budget, retries, fail-closed
# ZFS parent layout convergence, status/kept tracking, an arrival proof, and optional Prometheus
# textfile metering.
#
# Each declared source (`<volume>` -> `<bucket>/<prefix>`) is synced with `rclone sync --size-only`
# from the S3 remote into the leaf dataset mount `<mountRoot>/<bucket>/<prefix>`. Two things are
# never done implicitly:
#
#   - a missing leaf dataset is never auto-created (the layout unit converges only `<datasetRoot>`
#     and each bucket parent, and logs an error for a missing leaf -- creating every leaf by
#     default would start an accidental full download from S3);
#   - credentials never live in the store: they arrive as systemd credentials (two plain files, or
#     one shell-sourceable environment file) and are read back into `RCLONE_CONFIG_<UPPER>_*`
#     environment variables at run time.
#
# Log stats and the arrival proof are delegated to the caller-supplied `cbkp` binary
# (`cbkp pull-stats`, `cbkp pull-proof`); this module contains no private values and no hardcoded
# remote, pool or secret paths.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixbackup.s3Pull;
  esc = lib.escapeShellArg;
  remoteUpper = lib.toUpper cfg.remote.name;
  cbkpBin = if cfg.cbkpPackage == null then "cbkp" else "${cfg.cbkpPackage}/bin/cbkp";

  buckets = lib.unique (
    map (rpath: lib.head (lib.splitString "/" rpath)) (lib.attrValues cfg.sources)
  );

  syncScript = pkgs.writeShellScript cfg.unitName ''
    set -u
    export PATH=${
      lib.makeBinPath [
        cfg.rclonePackage
        cfg.zfsPackage
        pkgs.coreutils
        pkgs.findutils
        pkgs.jq
        pkgs.gnugrep
      ]
    }:$PATH
    state="''${STATE_DIRECTORY:-/var/lib/${cfg.stateDirectory}}"
    mkdir -p "$state" "$state/kept"
    status="$state/status.json"
    started=$(date +%s)
    export RCLONE_CONFIG=/dev/null

    # credentials: plain one-value files, or one shell-sourceable file defining the RCLONE_CONFIG_* pair
    ${lib.optionalString (cfg.credentials != null) ''
      read_cred() { local v=""; [ -f "$1" ] && v=$(cat "$1"); printf '%s' "$v" | tr -d '\r'; }
      export RCLONE_CONFIG_${remoteUpper}_ACCESS_KEY_ID="$(read_cred "''${CREDENTIALS_DIRECTORY:-}/access-key-id")"
      export RCLONE_CONFIG_${remoteUpper}_SECRET_ACCESS_KEY="$(read_cred "''${CREDENTIALS_DIRECTORY:-}/secret-access-key")"
    ''}
    ${lib.optionalString (cfg.credentials == null) ''
      set -a; . "''${CREDENTIALS_DIRECTORY:-}/env" || true; set +a
    ''}
    if [ -z "''${RCLONE_CONFIG_${remoteUpper}_ACCESS_KEY_ID:-}" ] || [ -z "''${RCLONE_CONFIG_${remoteUpper}_SECRET_ACCESS_KEY:-}" ]; then
      jq -n --argjson started "$started" --argjson finished "$(date +%s)" \
        '{ok: false, started: $started, finished: $finished, error: "the S3 credentials could not be loaded"}' \
        > "$status.tmp" && mv -f "$status.tmp" "$status"
      echo "${cfg.unitName}: the S3 credentials could not be loaded" >&2
      exit 1
    fi

    export RCLONE_CONFIG_${remoteUpper}_TYPE=s3
    export RCLONE_CONFIG_${remoteUpper}_PROVIDER=${esc cfg.remote.provider}
    export RCLONE_CONFIG_${remoteUpper}_ENDPOINT=${esc cfg.remote.endpoint}
    ${lib.optionalString (cfg.remote.region != "") ''
      export RCLONE_CONFIG_${remoteUpper}_REGION=${esc cfg.remote.region}
    ''}
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        k: v: "export RCLONE_CONFIG_${remoteUpper}_${lib.toUpper k}=${esc v}"
      ) cfg.remote.extraEnv
    )}

    prior_success=0
    [ -f "$status" ] && prior_success=$(jq -r '.lastSuccess // 0' "$status" 2>/dev/null || echo 0)
    case "$prior_success" in *[!0-9]*|"") prior_success=0 ;; esac

    deadline=$((started + ${toString cfg.runBudgetSeconds}))
    results_json='{}'
    failed=0
    partial=false
    st_bytes=0
    st_seen=0
    last_kept=""

    record() { # record <rpath> <ok> <rc> [error]
      local key="${cfg.meter.sourceLabel}/$1"
      if [ $# -ge 4 ]; then
        results_json=$(printf '%s' "$results_json" | jq --arg k "$key" --argjson ok "$2" --argjson rc "$3" --arg e "$4" '.[$k] = {ok: $ok, rc: $rc, error: $e}')
      else
        results_json=$(printf '%s' "$results_json" | jq --arg k "$key" --argjson ok "$2" --argjson rc "$3" '.[$k] = {ok: $ok, rc: $rc}')
      fi
    }

    retry() { # retry <cmd...>: up to cfg.retries attempts while the wall-clock budget lasts
      local attempt=0 rc=1
      while [ "$attempt" -lt ${toString cfg.retries} ]; do
        [ "$(date +%s)" -lt "$deadline" ] || break
        attempt=$((attempt + 1))
        "$@"; rc=$?
        [ "$rc" -eq 0 ] && return 0
        if [ "$attempt" -lt ${toString cfg.retries} ] && [ ${toString cfg.retrySleepSeconds} -gt 0 ]; then
          sleep ${toString cfg.retrySleepSeconds}
        fi
      done
      return $rc
    }

    ${lib.optionalString cfg.meter.enable ''
      meter_file="$state/meter.json"
      [ -f "$meter_file" ] || printf '{"bytes":0,"listing":0,"buckets":{}}' > "$meter_file"
      write_meter() {
        local keep='${builtins.toJSON (lib.unique (lib.attrValues cfg.sources))}' tmp
        jq --argjson keep "$keep" '.buckets = (.buckets | with_entries(select(.key as $k | ($keep | index($k)) != null)))' "$meter_file" > "$meter_file.tmp" && mv -f "$meter_file.tmp" "$meter_file"
        mkdir -p ${esc cfg.meter.textfileDir}
        tmp="${cfg.meter.textfileDir}/${cfg.meter.fileName}.tmp.$$"
        {
          echo "# HELP corbet_s3_pull_transferred_bytes_total Bytes transferred by ${cfg.unitName} syncs."
          echo "# TYPE corbet_s3_pull_transferred_bytes_total counter"
          echo "corbet_s3_pull_transferred_bytes_total{source=\"${cfg.meter.sourceLabel}\"} $(jq -r '.bytes // 0' "$meter_file")"
          echo "# HELP corbet_s3_pull_listing_bytes_estimate_total Estimated listing bytes by ${cfg.unitName} syncs."
          echo "# TYPE corbet_s3_pull_listing_bytes_estimate_total counter"
          echo "corbet_s3_pull_listing_bytes_estimate_total{source=\"${cfg.meter.sourceLabel}\"} $(jq -r '.listing // 0' "$meter_file")"
          echo "# HELP corbet_s3_bucket_bytes Logical-referenced bytes of each synced bucket dataset."
          echo "# TYPE corbet_s3_bucket_bytes gauge"
          jq -r --arg s "${cfg.meter.sourceLabel}" '.buckets | to_entries[] | "corbet_s3_bucket_bytes{source=\"\($s)\",bucket=\"\(.key)\"} \(.value)"' "$meter_file"
        } > "$tmp" && mv -f "$tmp" "${cfg.meter.textfileDir}/${cfg.meter.fileName}"
      }
      bucket_bytes() { # bucket_bytes <rpath>: logicalreferenced of the leaf dataset, 0 when unreadable
        local bb
        bb=$(zfs get -Hp -o value logicalreferenced "${cfg.datasetRoot}/$1" 2>/dev/null || echo 0)
        case "$bb" in *[!0-9]*|"") bb=0 ;; esac
        printf '%s' "$bb"
      }
      update_meter() { # update_meter <rpath>: add this pull's stats (listing estimated as seen * 300)
        local bb l
        bb=$(bucket_bytes "$1")
        l=$(( ''${st_seen:-0} * 300 ))
        jq --argjson b "''${st_bytes:-0}" --argjson l "$l" --arg r "$1" --argjson bb "$bb" \
          '.bytes += $b | .listing += $l | .buckets[$r] = $bb' "$meter_file" > "$meter_file.tmp" && mv -f "$meter_file.tmp" "$meter_file"
        write_meter
      }
      update_bucket() { # update_bucket <rpath>: refresh only the bucket gauge
        jq --arg r "$1" --argjson bb "$(bucket_bytes "$1")" '.buckets[$r] = $bb' "$meter_file" > "$meter_file.tmp" && mv -f "$meter_file.tmp" "$meter_file"
        write_meter
      }
    ''}

    pull() { # pull <rpath> <dir>: one rclone sync attempt, bounded by the remaining budget
      local rpath=$1 dir=$2 left log rc st
      left=$((deadline - $(date +%s)))
      [ "$left" -ge 60 ] || left=60
      log="$state/pull.log"
      mkdir -p "$dir"
      timeout -k 60 "$left" rclone sync "${cfg.remote.name}:$rpath" "$dir" \
        --size-only --transfers ${toString cfg.transfers} --checkers ${toString cfg.checkers} \
        ${lib.escapeShellArgs cfg.extraRcloneArgs} \
        --stats-log-level NOTICE --use-json-log --log-level NOTICE 2>&1 | tee "$log" >&2
      rc=''${PIPESTATUS[0]}
      st_bytes=0; st_seen=0; last_kept=""
      st=$(${cbkpBin} pull-stats "$log" | tail -n 1)
      read -r st_bytes st_seen last_kept <<<"$st" || true
      ${lib.optionalString cfg.meter.enable "update_meter \"$rpath\""}
      return $rc
    }

    run_volume() { # run_volume <volume> <rpath>
      local v=$1 rpath=$2 ds dir only rc
      ds="${cfg.datasetRoot}/$rpath"
      dir="${cfg.mountRoot}/$rpath"
      only="''${STORAGE_BACKUP_ONLY:-}"
      if [ -n "$only" ]; then
        case " $only " in
          *" $v "*) ;;
          *) partial=true; echo "${cfg.unitName}: $v skipped (STORAGE_BACKUP_ONLY)"; return 0 ;;
        esac
      fi
      if [ "$(date +%s)" -ge "$deadline" ]; then
        record "$rpath" false 1 "run budget exhausted, not started"
        failed=$((failed + 1))
        echo "${cfg.unitName}: $v: run budget exhausted, not started" >&2
        return 1
      fi
      if ! zfs list -H -o name "$ds" >/dev/null 2>&1; then
        record "$rpath" false 1 "dataset $ds missing"
        failed=$((failed + 1))
        echo "${cfg.unitName}: $v: dataset $ds missing; refusing to sync into a non-dataset" >&2
        return 1
      fi
      retry pull "$rpath" "$dir"; rc=$?
      if [ "$rc" -eq 0 ]; then
        ${lib.optionalString cfg.meter.enable "update_bucket \"$rpath\""}
        printf '%s\n' "''${last_kept:-}" > "$state/kept/$v.tmp" && mv -f "$state/kept/$v.tmp" "$state/kept/$v"
        record "$rpath" true 0
      else
        failed=$((failed + 1))
        record "$rpath" false "$rc"
        echo "${cfg.unitName}: $v: sync failed (exit $rc)" >&2
      fi
      return $rc
    }

    ${lib.concatMapStringsSep "\n" (v: "run_volume ${esc v} ${esc cfg.sources.${v}}") (
      lib.attrNames cfg.sources
    )}

    finished=$(date +%s)
    ok=true
    [ "$failed" -eq 0 ] && [ "$partial" = false ] || ok=false
    last_success=$prior_success
    [ "$ok" = true ] && last_success=$finished
    jq -n --argjson ok "$ok" --argjson started "$started" --argjson finished "$finished" \
      --argjson lastSuccess "$last_success" --argjson partial "$partial" --argjson buckets "$results_json" \
      '{ok: $ok, started: $started, finished: $finished, lastSuccess: $lastSuccess, partial: $partial, buckets: $buckets}' \
      > "$status.tmp" && mv -f "$status.tmp" "$status"
    [ "$failed" -eq 0 ]
  '';

  layoutScript = pkgs.writeShellScript "${cfg.unitName}-layout" ''
    set -u
    export PATH=${
      lib.makeBinPath [
        cfg.zfsPackage
        pkgs.coreutils
      ]
    }:$PATH
    rc=0
    ensure() {
      if ! zfs list -H -o name "$1" >/dev/null 2>&1; then
        zfs create -p -o compression=lz4 -o primarycache=metadata "$1" \
          || { echo "${cfg.unitName}-layout: cannot create $1" >&2; rc=1; }
      fi
    }
    ensure ${esc cfg.datasetRoot}
    ${lib.concatMapStringsSep "\n" (b: "ensure ${esc "${cfg.datasetRoot}/${b}"}") buckets}
    # leaf datasets are never created here (see the module header): a missing one is an error, so
    # an accidental full download from S3 can never start unnoticed
    ${lib.concatMapStringsSep "\n" (v: ''
      if ! zfs list -H -o name ${esc "${cfg.datasetRoot}/${cfg.sources.${v}}"} >/dev/null 2>&1; then
        echo "${cfg.unitName}-layout: leaf dataset ${cfg.datasetRoot}/${cfg.sources.${v}} is missing; refusing a full download from S3 (not creating it)" >&2
        rc=1
      fi
    '') (lib.attrNames cfg.sources)}
    ${lib.optionalString (cfg.layout.readmeText != null) ''
      mkdir -p ${esc cfg.mountRoot}
      printf '%s' ${esc cfg.layout.readmeText} > ${esc "${cfg.mountRoot}/README.md"}
    ''}
    exit $rc
  '';

  proofScript = pkgs.writeShellScript "${cfg.unitName}-proof" ''
    export STATE_DIR="/var/lib/${cfg.stateDirectory}"
    export VOLUMES="${
      lib.concatStringsSep " " (
        map (v: "${v}=${cfg.mountRoot}/${cfg.sources.${v}}") (lib.attrNames cfg.sources)
      )
    }"
    exec ${cbkpBin} pull-proof "$1"
  '';
in
{
  imports = [ ./backups.nix ];

  options.nixbackup.s3Pull = {
    enable = lib.mkEnableOption "nightly S3-to-ZFS prefix sync with wall-clock budget, arrival proof, and optional Prometheus meter (cbkp pull-stats/pull-proof)";

    cbkpPackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "Package providing bin/cbkp (pull-stats and pull-proof). Required when enabled.";
    };

    rclonePackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.rclone;
      defaultText = lib.literalExpression "pkgs.rclone";
      description = "rclone.";
    };

    zfsPackage = lib.mkOption {
      type = lib.types.package;
      default = config.boot.zfs.package;
      defaultText = lib.literalExpression "config.boot.zfs.package";
      description = "ZFS tools (zfs).";
    };

    unitName = lib.mkOption {
      type = lib.types.str;
      default = "nixbackup-s3-pull";
      description = "systemd service, timer, and nixbackup.backups id; the layout unit (when enabled) is \"<unitName>-layout\".";
    };

    datasetRoot = lib.mkOption {
      type = lib.types.str;
      example = "tank/backups/s3/store";
      description = "ZFS dataset root below which <datasetRoot>/<bucket>/<prefix> datasets live. Must be non-empty and must not start with /.";
    };

    mountRoot = lib.mkOption {
      type = lib.types.str;
      default = "/${cfg.datasetRoot}";
      defaultText = lib.literalExpression ''"/''${config.nixbackup.s3Pull.datasetRoot}"'';
      description = "Filesystem mount root corresponding to datasetRoot. Must start with / and not be / itself.";
    };

    sources = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        vol-a = "bucket/vol-a";
      };
      description = "Map of <volume> -> <bucket>/<prefix> remote paths to sync. Must be non-empty when enabled.";
    };

    remote = {
      name = lib.mkOption {
        type = lib.types.str;
        default = "src";
        description = "rclone remote name (alphanumeric).";
      };
      provider = lib.mkOption {
        type = lib.types.str;
        default = "Other";
        description = "rclone S3 provider.";
      };
      endpoint = lib.mkOption {
        type = lib.types.str;
        example = "https://s3.example.org";
        description = "S3 endpoint URL.";
      };
      region = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Optional S3 region.";
      };
      extraEnv = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          FORCE_PATH_STYLE = "true";
        };
        description = "Extra RCLONE_CONFIG_<UPPER>_<KEY> values.";
      };
    };

    credentials = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            accessKeyIdFile = lib.mkOption {
              type = lib.types.str;
              description = "File holding the S3 access key id (loaded via a systemd credential).";
            };
            secretAccessKeyFile = lib.mkOption {
              type = lib.types.str;
              description = "File holding the S3 secret access key (loaded via a systemd credential).";
            };
          };
        }
      );
      default = null;
      description = "Plain one-value credential files, loaded via systemd LoadCredential (access-key-id, secret-access-key). Mutually exclusive with environmentFile.";
    };

    environmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Path to a shell-sourceable environment file defining the RCLONE_CONFIG_<UPPER>_ACCESS_KEY_ID and _SECRET_ACCESS_KEY pair, loaded via systemd LoadCredential. Mutually exclusive with credentials.";
    };

    stateDirectory = lib.mkOption {
      type = lib.types.str;
      default = cfg.unitName;
      defaultText = lib.literalExpression "config.nixbackup.s3Pull.unitName";
      description = "Relative systemd StateDirectory= below /var/lib/.";
    };

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "*-*-* 03:40:00";
      description = "OnCalendar= of the timer (Persistent = true).";
    };

    randomizedDelaySec = lib.mkOption {
      type = lib.types.str;
      default = "10min";
      description = "RandomizedDelaySec= of the timer.";
    };

    runBudgetSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 18 * 3600;
      description = "Wall-clock budget checked before starting each volume and enforced via timeout -k 60 per sync, so status.json is written before runtimeMaxSec kills the unit.";
    };

    runtimeMaxSec = lib.mkOption {
      type = lib.types.str;
      default = "20h";
      description = "systemd RuntimeMaxSec=.";
    };

    runMinutes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 120;
      description = "Assumed run time for nixbackup.backups until measured.";
    };

    retries = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4;
      description = "Total attempts per volume before recording a failure.";
    };

    retrySleepSeconds = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 300;
      description = "Sleep in seconds between failed attempts.";
    };

    transfers = lib.mkOption {
      type = lib.types.ints.positive;
      default = 8;
      description = "rclone --transfers.";
    };

    checkers = lib.mkOption {
      type = lib.types.ints.positive;
      default = 8;
      description = "rclone --checkers.";
    };

    extraRcloneArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "--timeout"
        "180s"
        "--contimeout"
        "30s"
        "--retries"
        "3"
        "--low-level-retries"
        "10"
        "--retries-sleep"
        "30s"
        "--stats"
        "1h"
      ];
      description = "Additional arguments passed to rclone sync.";
    };

    after = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra after units for the sync service.";
    };

    requires = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra requires units for the sync service.";
    };

    meter = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Write Prometheus textfile counters/gauges (corbet_s3_pull_transferred_bytes_total, corbet_s3_pull_listing_bytes_estimate_total, corbet_s3_bucket_bytes) on each volume sync.";
      };
      sourceLabel = lib.mkOption {
        type = lib.types.str;
        default = "s3";
        description = "source label value in the emitted metrics and meter.json.";
      };
      textfileDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/node-exporter-textfile";
        description = "Directory where the .prom file is written atomically.";
      };
      fileName = lib.mkOption {
        type = lib.types.str;
        default = "${cfg.unitName}.prom";
        defaultText = lib.literalExpression ''"''${config.nixbackup.s3Pull.unitName}.prom"'';
        description = "Filename inside textfileDir (must not contain / or ..).";
      };
    };

    layout = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Create \"<unitName>-layout.service\" converging <datasetRoot> and each bucket parent <datasetRoot>/<bucket> without ever creating missing leaf volume datasets.";
      };
      readmeText = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional README content written to <mountRoot>/README.md by the layout unit.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.cbkpPackage != null;
        message = "nixbackup.s3Pull.enable requires nixbackup.s3Pull.cbkpPackage";
      }
      {
        assertion = cfg.sources != { };
        message = "nixbackup.s3Pull.enable requires at least one entry in nixbackup.s3Pull.sources";
      }
      {
        assertion = cfg.datasetRoot != "" && !(lib.hasPrefix "/" cfg.datasetRoot);
        message = "nixbackup.s3Pull.datasetRoot must be non-empty and must not start with /";
      }
      {
        assertion = lib.hasPrefix "/" cfg.mountRoot && cfg.mountRoot != "/";
        message = "nixbackup.s3Pull.mountRoot must start with / and must not be /";
      }
      {
        assertion = cfg.remote.endpoint != "";
        message = "nixbackup.s3Pull.remote.endpoint must be non-empty";
      }
      {
        assertion = builtins.match "[A-Za-z0-9]+" cfg.remote.name != null;
        message = "nixbackup.s3Pull.remote.name must be alphanumeric";
      }
      {
        assertion = (cfg.credentials != null) != (cfg.environmentFile != null);
        message = "nixbackup.s3Pull: set exactly one of credentials or environmentFile";
      }
    ]
    ++ lib.concatMap (v: [
      {
        assertion = builtins.match "[A-Za-z0-9._-]+" v != null;
        message = "nixbackup.s3Pull.sources: volume name ${v} must match [A-Za-z0-9._-]+";
      }
      {
        assertion =
          let
            p = cfg.sources.${v};
          in
          lib.hasInfix "/" p
          && !(lib.hasPrefix "/" p)
          && !(lib.hasSuffix "/" p)
          && !(lib.elem ".." (lib.splitString "/" p));
        message = "nixbackup.s3Pull.sources.${v}: remote path must be <bucket>/<prefix> with no leading/trailing / and no .. segment";
      }
    ]) (lib.attrNames cfg.sources)
    ++
      lib.optional
        (
          !cfg.meter.enable
          || (
            cfg.meter.fileName != ""
            && !(lib.hasInfix "/" cfg.meter.fileName)
            && cfg.meter.fileName != "."
            && cfg.meter.fileName != ".."
          )
        )
        {
          assertion = true;
          message = "nixbackup.s3Pull.meter.fileName must be a plain filename";
        }
    # the meter assertion in the failing direction (kept separate so the message appears only then)
    ++ lib.optional cfg.meter.enable {
      assertion =
        cfg.meter.fileName != ""
        && !(lib.hasInfix "/" cfg.meter.fileName)
        && cfg.meter.fileName != "."
        && cfg.meter.fileName != "..";
      message = "nixbackup.s3Pull.meter.fileName must be a plain filename (no /, not . or ..)";
    };

    nixbackup.backups.${cfg.unitName} = {
      unit = cfg.unitName;
      runMinutes = cfg.runMinutes;
      proof = proofScript;
    };

    systemd.services.${cfg.unitName} = {
      description = "Nightly S3-to-ZFS prefix sync (${cfg.unitName})";
      after = [
        "network-online.target"
        "zfs-mount.service"
      ]
      ++ cfg.after
      ++ lib.optional cfg.layout.enable "${cfg.unitName}-layout.service";
      requires = lib.optional cfg.layout.enable "${cfg.unitName}-layout.service" ++ cfg.requires;
      wants = [ "network-online.target" ];
      restartIfChanged = false;
      stopIfChanged = false;
      serviceConfig = {
        Type = "exec";
        ExecStart = syncScript;
        StateDirectory = cfg.stateDirectory;
        Nice = 19;
        IOSchedulingClass = "idle";
        RuntimeMaxSec = cfg.runtimeMaxSec;
        LoadCredential =
          if cfg.credentials != null then
            [
              "access-key-id:${cfg.credentials.accessKeyIdFile}"
              "secret-access-key:${cfg.credentials.secretAccessKeyFile}"
            ]
          else
            [ "env:${cfg.environmentFile}" ];
      };
    };

    systemd.services."${cfg.unitName}-layout" = lib.mkIf cfg.layout.enable {
      description = "Converge the parent ZFS datasets of ${cfg.unitName} (no data moves)";
      after = [ "zfs-mount.service" ];
      wantedBy = [ "multi-user.target" ];
      restartIfChanged = true;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecCondition = "${pkgs.bash}/bin/bash -c '! ${pkgs.systemd}/bin/systemctl is-active --quiet ${cfg.unitName}.service'";
        ExecStart = layoutScript;
      };
    };

    systemd.timers.${cfg.unitName} = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        RandomizedDelaySec = cfg.randomizedDelaySec;
        Persistent = true;
      };
    };
  };
}
