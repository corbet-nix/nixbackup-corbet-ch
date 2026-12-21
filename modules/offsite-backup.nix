# SPDX-License-Identifier: MIT OR Apache-2.0
# nixbackup.offsiteBackup -- the last-resort off-site backup: one sealed set per run to PostgreSQL
# (`cbkp offsite push`), a monthly check of the store (`cbkp offsite check`), its arrival proof
# (`cbkp offsite prove`, registered in nixbackup.backups), and the optional spool receive door
# (`cbkp offsite receive` behind a restricted forced SSH command).
#
# The module is the public, parameterized deployment logic for the last-resort off-site backup.
# Mechanism (units, timers, credential loading, arrival proof, the spool door) lives here; every
# secret and every host-specific value is an input. The caller supplies the item list, the single
# age recipient, the PostgreSQL host, the budget/retention numbers, the spool directory and the
# spool SSH door credentials. The `cbkp` package is caller-supplied, matching how s3Pull and
# pgDump consume `cbkp`; this module contains no backup shell logic of its own.
#
# Boundary: the module does NOT create a unit that unseals the caller's credential source files
# (for example a sealed database password). `pg.passFile` is accepted as an already-plain path
# and is loaded as the systemd credential `pgpass`; how the caller produces that plain file
# (and removes it) stays the caller's plumbing.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixbackup.offsiteBackup;
  esc = lib.escapeShellArg;
  cbkpBin = if cfg.cbkpPackage == null then "cbkp" else "${cfg.cbkpPackage}/bin/cbkp";

  renderItem =
    i:
    {
      inherit (i)
        name
        kind
        min
        max
        ;
    }
    // lib.optionalAttrs (i.path != null) { inherit (i) path; }
    // lib.optionalAttrs (i.dir != null) { inherit (i) dir; }
    // lib.optionalAttrs (i.glob != null) { inherit (i) glob; }
    // lib.optionalAttrs (i.paths != [ ]) { inherit (i) paths; }
    // lib.optionalAttrs (i.published != [ ]) { inherit (i) published; }
    // lib.optionalAttrs (i.stanza != "X25519") { inherit (i) stanza; }
    // lib.optionalAttrs (i.maxAgeDays != null) { inherit (i) maxAgeDays; };

  itemsJson = pkgs.writeText "offsite-items.json" (builtins.toJSON (map renderItem cfg.items));

  commonEnv = {
    ITEMS = "${itemsJson}";
    RECIPIENT = cfg.recipient;
    BUDGET = toString cfg.budgetBytes;
    KEEP_DAILY = toString cfg.keep.daily;
    KEEP_WEEKLY = toString cfg.keep.weekly;
    KEEP_MONTHLY = toString cfg.keep.monthly;
  };

  pgEnv = lib.optionalAttrs cfg.upload {
    PGHOST = cfg.pg.host;
    PGSSLMODE = "verify-full";
  };

  proofScript = pkgs.writeShellScript "offsite-backup-proof" ''
    export ITEMS=${esc "${itemsJson}"}
    export RECIPIENT=${esc cfg.recipient}
    export BUDGET=${toString cfg.budgetBytes}
    export KEEP_DAILY=${toString cfg.keep.daily}
    export KEEP_WEEKLY=${toString cfg.keep.weekly}
    export KEEP_MONTHLY=${toString cfg.keep.monthly}
    ${lib.optionalString cfg.upload ''
      export PGHOST=${esc cfg.pg.host}
      export PGSSLMODE=verify-full
    ''}
    exec ${cbkpBin} offsite prove "$1"
  '';

  spoolHome = if cfg.spool.home != null then cfg.spool.home else builtins.dirOf cfg.spool.directory;

  receiveScript = pkgs.writeShellScript "${cfg.push.unitName}-spool-receive" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils ]}
    export SPOOL_DIR=${esc cfg.spool.directory}
    export MAX_BYTES=${toString cfg.spool.maxBytes}
    export KEEP=${toString cfg.spool.keep}
    exec ${cbkpBin} offsite receive
  '';

  spoolFrom =
    entry: if entry.from != null then entry.from else lib.concatStringsSep "," cfg.spool.from;

  spoolKeys = map (
    entry: ''restrict,from="${spoolFrom entry}",command="${receiveScript}" ${entry.key}''
  ) cfg.spool.authorizedKeys;

  boundTimerName = lib.removeSuffix ".service" cfg.proof.boundByUnit;
  # Timer-started: the push unit's own timer bounds the job, so the backups
  # registration carries neither schedule nor boundBy (backups.nix reads the
  # unit's timer). Event-started: the bound unit's timer is the schedule.
  boundSchedule =
    if cfg.push.schedule != null then
      null
    else
      (config.systemd.timers.${boundTimerName}.timerConfig.OnCalendar or null);
in
{
  imports = [ ./backups.nix ];

  options.nixbackup.offsiteBackup = {
    enable = lib.mkEnableOption "last-resort off-site backup: daily sealed set to PostgreSQL, monthly check, arrival proof (cbkp offsite)";

    cbkpPackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "Package providing bin/cbkp (offsite push|check|prove|receive). Required when enabled.";
    };

    upload = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Upload the sealed set to PostgreSQL (UPLOAD=1). False is a dry run that builds and measures only (UPLOAD=0), with no pgpass credential and no PGHOST.";
    };

    recipient = lib.mkOption {
      type = lib.types.str;
      example = "age1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq";
      description = "The single age X25519 recipient of every sealed item. Must be an age recipient (age1 plus 58 bech32 characters).";
    };

    items = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.str;
              example = "recovery-guide";
              description = "Item name ([a-z0-9-]+, unique).";
            };
            kind = lib.mkOption {
              type = lib.types.enum [
                "text"
                "dir"
                "file"
                "luks"
                "raw"
                "spool"
              ];
              description = "How cbkp reads the item.";
            };
            min = lib.mkOption {
              type = lib.types.ints.unsigned;
              description = "Minimum ciphertext size in bytes; a smaller item fails the run.";
            };
            max = lib.mkOption {
              type = lib.types.ints.positive;
              description = "Maximum ciphertext size in bytes; a larger item fails the run. Must exceed min.";
            };
            path = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Single source file (text, file and raw items).";
            };
            dir = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Source directory (dir, luks and spool items).";
            };
            glob = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "File glob below dir (dir items).";
            };
            paths = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Source files (file items).";
            };
            published = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Published header paths (luks items).";
            };
            stanza = lib.mkOption {
              type = lib.types.str;
              default = "X25519";
              description = "age stanza of the item (X25519, or scrypt for an item stored as it is).";
            };
            maxAgeDays = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.unsigned;
              default = null;
              description = "Maximum age in days of the newest source copy (spool items).";
            };
          };
        }
      );
      default = [ ];
      description = "The items of one sealed set, rendered to the ITEMS JSON file cbkp parses. Non-empty when enabled; no item may name unseal material.";
    };

    budgetBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 268435456;
      description = "BUDGET= -- bytes of ciphertext in the whole store; above it a push fails and changes nothing.";
    };

    keep = {
      daily = lib.mkOption {
        type = lib.types.ints.positive;
        default = 7;
        description = "KEEP_DAILY= -- number of newest sets kept.";
      };
      weekly = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4;
        description = "KEEP_WEEKLY= -- number of weeks whose first set is kept.";
      };
      monthly = lib.mkOption {
        type = lib.types.ints.positive;
        default = 6;
        description = "KEEP_MONTHLY= -- number of months whose first set is kept.";
      };
    };

    spool = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Create the spool user and its restricted forced-command receive door (the server half of a spool item).";
      };
      directory = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "/var/lib/offsite-spool";
        description = "SPOOL_DIR= -- directory the receive door writes sealed copies into. Required when spool.enable.";
      };
      user = lib.mkOption {
        type = lib.types.str;
        default = "offsite-spool";
        description = "System user owning the spool door.";
      };
      group = lib.mkOption {
        type = lib.types.str;
        default = cfg.spool.user;
        defaultText = lib.literalExpression "config.nixbackup.offsiteBackup.spool.user";
        description = "Group owning the spool door.";
      };
      home = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Home of the spool user; null derives it as the parent directory of spool.directory.";
      };
      authorizedKeys = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              key = lib.mkOption {
                type = lib.types.str;
                example = "ssh-ed25519 AAAAEXAMPLE example";
                description = "One authorized_keys key (type and base64, without any options prefix).";
              };
              from = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "from= pattern for this key only; null uses the shared spool.from patterns.";
              };
            };
          }
        );
        default = [ ];
        description = "Spool door keys, rendered as restrict,from=\"<from>\",command=\"<receive script>\" <key>. At least one when spool.enable.";
      };
      from = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [
          "192.0.2.10"
        ];
        description = "Address patterns of the shared from= restriction. Non-empty when spool.enable -- a door without from= is refused.";
      };
      maxBytes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 67108864;
        description = "MAX_BYTES= -- largest sealed copy the receive door accepts.";
      };
      keep = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 3;
        description = "KEEP= -- number of newest sealed copies the receive door keeps.";
      };
    };

    stateDirectory = lib.mkOption {
      type = lib.types.str;
      default = "offsite-backup";
      description = "STATE_DIR= below /var/lib (the dedup key lives here; mode 0700).";
    };

    checkStateDirectory = lib.mkOption {
      type = lib.types.str;
      default = "offsite-backup-check";
      description = "StateDirectory= of the monthly check, below /var/lib.";
    };

    pg = {
      host = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "db.example.org";
        description = "PGHOST= -- PostgreSQL host holding the sealed sets. Required when upload.";
      };
      passFile = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "/run/secrets/offsite-backup-pgpass";
        description = "File holding the one-line database password, loaded as the systemd credential pgpass (never interpolated into the unit text). Required when upload; producing the plain file is the caller's job.";
      };
    };

    push = {
      unitName = lib.mkOption {
        type = lib.types.str;
        default = "nixbackup-offsite-backup";
        description = "The push service (and its timer, when scheduled).";
      };
      afterUnits = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [
          "example-snapshot.service"
        ];
        description = "Units the push service is after/wants (event start). When non-empty the push has no timer of its own.";
      };
      schedule = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "OnCalendar= of the push timer. Exactly one of push.afterUnits and push.schedule must be set when enabled.";
      };
      runMinutes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 360;
        description = "Assumed run time for the arrival proof's limit until a run has been measured.";
      };
    };

    check = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "The monthly check unit; only when upload.";
      };
      unitName = lib.mkOption {
        type = lib.types.str;
        default = "nixbackup-offsite-backup-check";
        description = "The check service and timer.";
      };
      schedule = lib.mkOption {
        type = lib.types.str;
        default = "*-*-01 07:00:00";
        description = "OnCalendar= of the check timer.";
      };
      maxAgeDays = lib.mkOption {
        type = lib.types.ints.positive;
        default = 35;
        description = "MAX_AGE_DAYS= -- age limit of the newest set. Must exceed 2.";
      };
    };

    proof = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.upload;
        description = "Register nixbackup.backups.\"offsite-backup\" with the cbkp offsite prove arrival proof. Defaults to upload: a dry run (upload = false) has no PostgreSQL to prove against.";
      };
      boundByUnit = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "example-snapshot.service";
        description = "The event unit bounding an event-started push (with its timer's OnCalendar as the schedule). Required when proof.enable and push.schedule is null.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.cbkpPackage != null;
        message = "nixbackup.offsiteBackup.enable requires nixbackup.offsiteBackup.cbkpPackage";
      }
      {
        assertion =
          cfg.recipient != ""
          && builtins.match "age1[qpzry9x8gf2tvdw0s3jn54khce6mua7l]{58}" cfg.recipient != null;
        message = "nixbackup.offsiteBackup.recipient must be an age X25519 recipient (age1 plus 58 bech32 characters)";
      }
      {
        assertion = cfg.items != [ ];
        message = "nixbackup.offsiteBackup.enable requires at least one entry in nixbackup.offsiteBackup.items";
      }
      {
        assertion = lib.all (i: builtins.match "[a-z0-9-]+" i.name != null) cfg.items;
        message = "nixbackup.offsiteBackup.items: every item name must match [a-z0-9-]+";
      }
      {
        assertion = builtins.length (lib.unique (map (i: i.name) cfg.items)) == builtins.length cfg.items;
        message = "nixbackup.offsiteBackup.items: item names must be unique";
      }
      {
        assertion = lib.all (i: i.min < i.max) cfg.items;
        message = "nixbackup.offsiteBackup.items: every item needs min < max";
      }
      {
        assertion = lib.all (
          i:
          lib.all (v: !lib.hasInfix "unseal" (toString v)) (
            lib.flatten [
              i.path
              i.dir
              i.glob
              i.paths
              i.published
            ]
          )
        ) cfg.items;
        message = "nixbackup.offsiteBackup.items: an item names unseal material (path/dir/glob/paths/published must not contain unseal)";
      }
      {
        assertion = (cfg.push.afterUnits != [ ]) != (cfg.push.schedule != null);
        message = "nixbackup.offsiteBackup.push: set exactly one of afterUnits (event start) and schedule (timer)";
      }
      {
        assertion = !cfg.upload || (cfg.pg.host != "" && cfg.pg.passFile != "");
        message = "nixbackup.offsiteBackup.pg: upload needs pg.host and pg.passFile";
      }
      {
        assertion = !cfg.check.enable || cfg.upload;
        message = "nixbackup.offsiteBackup.check.enable needs upload";
      }
      {
        assertion = cfg.check.maxAgeDays > 2;
        message = "nixbackup.offsiteBackup.check.maxAgeDays must be greater than 2";
      }
      {
        assertion = !(cfg.proof.enable && cfg.push.schedule == null) || cfg.proof.boundByUnit != "";
        message = "nixbackup.offsiteBackup.proof: an event-started push (push.schedule == null) needs proof.boundByUnit";
      }
      {
        assertion =
          !cfg.spool.enable
          || (cfg.spool.from != [ ] && cfg.spool.authorizedKeys != [ ] && cfg.spool.directory != "");
        message = "nixbackup.offsiteBackup.spool: spool.enable needs a non-empty from, at least one authorizedKeys entry and a directory";
      }
      {
        assertion = !cfg.spool.enable || lib.all (k: k.key != "") cfg.spool.authorizedKeys;
        message = "nixbackup.offsiteBackup.spool.authorizedKeys: every key must be non-empty";
      }
      {
        assertion =
          !cfg.spool.enable || lib.all (k: k.from == null || k.from != "") cfg.spool.authorizedKeys;
        message = "nixbackup.offsiteBackup.spool.authorizedKeys: a per-key from must be non-empty when set (an empty override would render from=\"\" and match nothing)";
      }
    ];

    nixbackup.backups = lib.optionalAttrs cfg.proof.enable {
      "offsite-backup" = {
        unit = cfg.push.unitName;
        proof = proofScript;
        runMinutes = cfg.push.runMinutes;
        schedule = boundSchedule;
        boundBy = if cfg.push.schedule == null then cfg.proof.boundByUnit else null;
        proofService = {
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          environment = commonEnv // pgEnv;
          serviceConfig = {
            RuntimeDirectory = "backup-proof-offsite-backup";
            RuntimeDirectoryMode = "0700";
            # 0022, not the push unit's 0077: the proof unit's own bookkeeping writes the
            # textfile reading with this unit's umask, and the host collector reads that
            # directory as nobody; the credential and the runtime directory stay closed.
            UMask = "0022";
            LoadCredential = lib.optional cfg.upload "pgpass:${cfg.pg.passFile}";
          };
        };
      };
    };

    systemd.services.${cfg.push.unitName} = {
      description = "Last-resort off-site backup: today's sealed set to PostgreSQL (cbkp offsite push)";
      after = [ "network-online.target" ] ++ cfg.push.afterUnits;
      wants = [ "network-online.target" ] ++ cfg.push.afterUnits;
      restartIfChanged = false;
      stopIfChanged = false;
      environment =
        commonEnv
        // {
          UPLOAD = if cfg.upload then "1" else "0";
          STATE_DIR = "/var/lib/${cfg.stateDirectory}";
        }
        // pgEnv;
      serviceConfig = {
        Type = "oneshot";
        UMask = "0077";
        StateDirectory = [ cfg.stateDirectory ];
        StateDirectoryMode = "0700";
        RuntimeDirectory = cfg.push.unitName;
        RuntimeDirectoryMode = "0700";
        LoadCredential = lib.optional cfg.upload "pgpass:${cfg.pg.passFile}";
        ExecStart = "${cbkpBin} offsite push";
      };
    };

    systemd.services.${cfg.check.unitName} = lib.mkIf cfg.check.enable {
      description = "Monthly check of the last-resort off-site backup store (cbkp offsite check)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      restartIfChanged = false;
      stopIfChanged = false;
      environment =
        commonEnv
        // pgEnv
        // {
          STAMP = "/var/lib/${cfg.checkStateDirectory}/stamp";
          MAX_AGE_DAYS = toString cfg.check.maxAgeDays;
        };
      serviceConfig = {
        Type = "oneshot";
        UMask = "0077";
        StateDirectory = [ cfg.checkStateDirectory ];
        StateDirectoryMode = "0700";
        RuntimeDirectory = cfg.check.unitName;
        RuntimeDirectoryMode = "0700";
        LoadCredential = lib.optional cfg.upload "pgpass:${cfg.pg.passFile}";
        ExecStart = "${cbkpBin} offsite check";
      };
    };

    systemd.timers =
      lib.optionalAttrs (cfg.push.schedule != null) {
        ${cfg.push.unitName} = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = cfg.push.schedule;
            Persistent = true;
          };
        };
      }
      // lib.optionalAttrs cfg.check.enable {
        ${cfg.check.unitName} = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = cfg.check.schedule;
            Persistent = true;
          };
        };
      };

    users.groups = lib.optionalAttrs cfg.spool.enable {
      ${cfg.spool.group} = { };
    };

    users.users = lib.optionalAttrs cfg.spool.enable {
      ${cfg.spool.user} = {
        isSystemUser = true;
        inherit (cfg.spool) group;
        home = spoolHome;
        createHome = false;
        description = "Spool of sealed copies for the last-resort off-site backup";
        shell = "${pkgs.bash}/bin/bash";
        hashedPassword = "*";
        openssh.authorizedKeys.keys = spoolKeys;
      };
    };

    systemd.tmpfiles.rules = lib.optionals cfg.spool.enable [
      "d ${spoolHome} 0750 ${cfg.spool.user} ${cfg.spool.group} -"
      "d ${cfg.spool.directory} 0750 ${cfg.spool.user} ${cfg.spool.group} -"
    ];
  };
}
