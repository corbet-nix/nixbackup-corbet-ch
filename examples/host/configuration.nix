# SPDX-License-Identifier: MIT OR Apache-2.0
# The smallest NixOS configuration that composes every nixbackup module, used
# by the checks of this flake.
#
# This is not a machine anyone would run, and the pool and dataset names are
# placeholders. It exists so the modules can be type-checked and so the units
# they generate can be asserted against — nothing here touches a real disk, and
# no pool, host or endpoint from any real system appears.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # the per-app backups of ../app-backups.nix (lib.appBackups): this placeholder host plays both the receiver and a sender
  appBackups = import ../../lib/app-backups.nix { inherit lib; } (import ../app-backups.nix);
  # a stand-in cbkp for the s3Pull registration below (the real binary comes from the caller's package)
  fakeCbkp = pkgs.writeShellScriptBin "cbkp" "exit 0";
in
{
  # Enforce the receive-destination invariants. See studies/phantom-write-footgun.md
  # for why an unmounted destination is not a preference but a requirement.
  nixbackup.destinations = {
    enable = true;
    datasets = [ "example-cold/backups" ];
    recursive = true;
  };

  # Discover replication plans from ZFS user-properties at runtime and seed any
  # destination child that does not exist yet.
  nixbackup.autobootstrap = {
    enable = true;
    sourcePool = "example-hot";
  };

  # A declarative front end over the upstream `services.btrbk` -- the PUSH shape
  # of btrfs replication, for a host allowed to hold outbound credentials.
  nixbackup.btrbkPush = {
    enable = true;
    targetHost = "backup-receiver.example.org";
    targetPath = "/mnt/btrbackup/example-source";
    sshIdentityFile = "/etc/ssh/nixbackup_btrbk_push_ed25519";
    sourceVolume = "/data";
    snapshotDir = "/data/snapshots";
    subvolumes = [ "data" ];
    snapshotPreserve = "24h 7d 4w";
    targetPreserve = "14d 8w 12m";
  };

  # The PULL shape's two halves -- SOURCE (localSnapshots, run on the less-
  # trusted box) and RECEIVER (btrbkPull, run on the box doing the pulling).
  # Composed on the SAME example host purely so both type-check together;
  # a real deployment runs them on two different machines (see each
  # module's own header for the trust-direction rationale).
  nixbackup.localSnapshots = {
    enable = true;
    source = "/data/hot";
    snapshotDir = "/data/snapshots/hot";
    retain = 48;
    onCalendar = "hourly";
  };

  nixbackup.btrbkPull = {
    enable = true;
    remoteHost = "203.0.113.5";
    remoteSnapshotDir = "/data/snapshots/hot";
    targetPath = "/mnt/btrfs-backup/example-node";
    sshIdentityFile = "/root/.ssh/id_nixbackup_pull";
    retainDays = 14;
    onCalendar = "03:30";
  };

  # Evaluate every target from ground truth and push the verdict out. Several
  # kinds are configured on purpose: each `kind` takes a different path through
  # the generated script, so a check over one kind proves nothing about the rest.
  nixbackup.monitor = {
    enable = true;
    # The key-in-the-MIDDLE push shape (<base>/<key>/external?...), so the
    # checks below exercise a non-default pushUrlSuffix rather than only the
    # plain <base>/<key>?... default. examples/configuration.nix shows the
    # default shape.
    pushUrl = "https://status.example.com/api/v1/endpoints";
    pushUrlSuffix = "/external";

    # the verdict of the rcloneCopy job below (rclone-copy-media), merged with the hand-written targets
    targets = config.nixbackup.rcloneCopy.monitorTargets // {
      example-leaves = {
        kind = "zfs-leaves";
        paths = [
          "example-cold/backups/host-a"
          "example-cold/backups/host-b"
        ];
        maxAgeHours = 26;
      };
      # `cadence` (not the flat maxAgeHours fallback) on purpose: it is the
      # only target option that renders shell ARGUMENTS rather than a literal,
      # and it is the one the checks below actually execute.
      example-dynamic = {
        kind = "zfs-dynamic";
        scanRoot = "example-hot";
        excludePatterns = [ "example-hot/scratch" ];
        # This replica was deliberately retained after its source retired.
        # Any other destination-only dataset remains an actionable failure.
        retainedDestinationPatterns = [ "example-cold/backups/data/retained" ];
        cadence = {
          weekdays = [
            "Mon"
            "Tue"
            "Wed"
            "Thu"
            "Fri"
          ];
          atHour = 3;
          atMinute = 0;
          slackHours = 7;
        };
      };
      example-stamp = {
        kind = "stampfile";
        paths = [ "/var/lib/example/last-verified-success" ];
        maxAgeHours = 26;
      };
    };

    # The second consumer of a cadence (its log-scan window), and the only
    # path that resolves a target's excludePatterns to destination-side
    # prefixes -- neither is reachable through `targets` alone.
    journalChecks.example-journal = {
      unit = "example-replication.service";
      patterns = [
        "cannot send"
        "cannot receive"
      ];
      since = {
        weekdays = [
          "Mon"
          "Tue"
          "Wed"
          "Thu"
          "Fri"
        ];
        atHour = 3;
        atMinute = 0;
      };
      excludeDestinationsOf = "example-dynamic";
      # Named literally because a subtree that is no longer under any declared
      # plan carries no destination property to resolve from -- the derived
      # list would silently come back empty. Both lists are unioned.
      excludeDestinations = [ "pool/backups/example/placeholders" ];
      # The ONE condition that is accepted for those destinations. Required:
      # without it the exclusion would also swallow a real failure against the
      # same path the day it stops being absent.
      excludeCondition = "does not exist or is offline";
    };
  };

  # snapper-backup: the same push shape as btrbkPush above, for a non-NixOS
  # host whose only snapshot tool is the `snapper` package's bundled `snbk`.
  # Composed here purely for eval coverage -- see modules/snapper-backup.nix's
  # own "TESTING NOTE".
  nixbackup.snapperBackup = {
    enable = true;
    targetHost = "backup-receiver.example.org";
    targetPathPrefix = "/mnt/btrfs-backup/example-host";
    sshIdentityFile = "/etc/ssh/nixbackup_snapper_ed25519";
    onCalendar = "hourly";
    backups = {
      root = {
        sourcePath = "/";
        targetSubvolume = "@";
      };
    };
  };

  nixbackup.mailExport = {
    enable = true;
    rootDir = "/mnt/files-backup/mail";
    imap.host = "imap.example.org";
    imap.pipelineDepth = 1; # one command at a time, for servers that mishandle pipelined commands
    dav.baseUrl = "https://mail.example.org/dav/";
    loginTemplate = "@ACCOUNT@%@MASTER@"; # the master user logs in on behalf of each account
    masterUserFile = "/run/secrets/mail-export-master-user";
    passwordFile = "/run/secrets/mail-export-password";
    imap.excludeMailboxes = [
      "Shared Folders"
      "Shared Folders/*"
    ]; # every folder once, under its owner
    accounts = {
      alice = { };
      team = {
        dav = false;
      };
      bob = {
        mail = false;
        directory = "robert";
      }; # calendars and contacts only, in its own folder name
    };
  };

  # ── Stubs NixOS demands of any bootable system ───────────────────────────
  # tmpfs on / could never boot a real machine, which is the point: this config
  # exists to type-check modules, not to describe hardware.
  fileSystems."/" = {
    device = "nodev";
    fsType = "tmpfs";
  };

  boot.loader.grub = {
    enable = true;
    devices = [ "nodev" ];
  };

  networking.hostName = "example-node";
  system.stateVersion = "25.05";

  # The receiver of the per-app backups: the copies' datasets, the senders' forced-command doors, idle-priority verification.
  nixbackup.appReceiver = {
    enable = true;
    arrivalSchedule = "*-*-* 02:00:00";
    buckets = appBackups.host.buckets;
    files = {
      apps = appBackups.host.files;
      keys.notes = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExampleEx";
      from = [ "192.0.2.21" ];
    };
    streams = {
      resources = appBackups.host.streams;
      prefixes = appBackups.host.streamPrefixes;
      senders = {
        node-a = {
          address = "192.0.2.21";
          key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExampleEx";
        };
        node-b = {
          address = "192.0.2.22";
          key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExampleEx";
        };
      };
    };
    verifyItems = appBackups.verifyItems;
  };

  # A sender of the streams case: the zvol of notes-db, frozen for its snapshot, sent to the receiver above.
  nixbackup.zvolPush = {
    enable = true;
    streams.notes-db = {
      dataset = "example-hot/drbd/notes-db";
      mountpoint = "/srv/notes-db";
    };
    hostAlias = "receiver-streams";
    hostName = "192.0.2.10";
    user = "zvol-stream";
    identityFile = "/etc/ssh/ssh_host_ed25519_key";
    knownHosts = "192.0.2.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExampleEx";
    destinationRoot = "tank/backups/streams/zfs/node-a/drbd";
    sourcePlan = "1weeks=>1days";
    destinationPlan = "30days=>1days,1years=>1months";
    onCalendar = "*-*-* 02:00:00";
    runMinutes = 5;
  };

  # A readable copy of an rclone-crypt bucket: decrypted into a dataset, only ever adding or updating, verified, watched.
  users.groups.media = { };
  users.users.media-copy = {
    isSystemUser = true;
    group = "media";
  };
  nixbackup.rcloneCopy.jobs.media = {
    remote = {
      provider = "Other";
      endpoint = "https://s3.example.org";
      region = "example-1";
      bucket = "media";
    };
    crypt = {
      filenameEncryption = "standard";
      directoryNameEncryption = true;
    };
    credentials = {
      accessKeyIdFile = "/run/secrets/media-copy/access-key-id";
      secretAccessKeyFile = "/run/secrets/media-copy/secret-access-key";
      cryptPasswordFile = "/run/secrets/media-copy/crypt-password";
      cryptSaltFile = "/run/secrets/media-copy/crypt-salt";
    };
    destination = "/tank/backups/files/media";
    user = "media-copy";
    group = "media";
    schedule = "01:00";
  };

  # A nightly S3 prefix sync into ZFS datasets, proven on arrival: placeholder values only.
  nixbackup.s3Pull = {
    enable = true;
    cbkpPackage = fakeCbkp;
    datasetRoot = "example-cold/backups/s3/store";
    sources = {
      vol-a = "bucket/vol-a";
    };
    remote = {
      name = "store";
      endpoint = "https://s3.example.org";
      region = "example-1";
    };
    credentials = {
      accessKeyIdFile = "/run/secrets/s3-pull/access-key-id";
      secretAccessKeyFile = "/run/secrets/s3-pull/secret-access-key";
    };
    meter = {
      enable = true;
      sourceLabel = "store";
    };
  };
}
