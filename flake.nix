# SPDX-License-Identifier: MIT OR Apache-2.0
{
  description = "nixbackup - ZFS backup-destination discipline as enforced, tested NixOS modules";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      lib = nixpkgs.lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: lib.genAttrs systems f;
    in
    {
      # The NixOS modules below, plus one system-manager-only module, each
      # independently toggleable, sharing one namespace (`nixbackup.*`). The
      # first three share one convention (ZFS user-properties as the runtime
      # source of truth, never a hand-maintained list); the next three are
      # the BTRFS replication pair-of-shapes (push and pull) plus the
      # local-snapshot source the pull side depends on; the seventh
      # (systemManagerModules.snapperBackup) covers the same push shape as
      # btrbkPush for a non-NixOS host with no equivalent native module. See
      # README.md for the pitch and per-module usage.
      nixosModules = {
        # nixbackup.destinations: enforce canmount=noauto + readonly=on
        # (both LOCAL) + unmounted on every backup receive-destination
        # dataset, with a boot + timer oneshot that re-asserts them.
        destinations = ./modules/destinations.nix;

        # nixbackup.autobootstrap: discover replication plans at runtime
        # from ZFS user-properties and seed any destination child that does
        # not exist yet (`zfs send -w | zfs receive -u`), closing the
        # broken-autoCreation hole most ZFS-replication tools share.
        autobootstrap = ./modules/autobootstrap.nix;

        # nixbackup.monitor: evaluate every configured backup target from
        # ground truth (never a job's own exit code) and push the verdict to
        # a configurable push-style monitoring endpoint.
        monitor = ./modules/monitor.nix;

        # nixbackup.btrbkPush: a declarative front end over the upstream
        # `services.btrbk`, for a host allowed to hold credentials reaching
        # OUTWARD toward a backup receiver. See the module's own header for
        # why this is not "nixbackup running a competing daemon".
        btrbkPush = ./modules/btrbk-push.nix;

        # nixbackup.localSnapshots: the SOURCE half of the pull-based
        # alternative to btrbkPush -- local, retained, read-only btrfs
        # snapshots a remote puller (btrbkPull, below) reaches in and picks
        # up over its OWN SSH connection.
        localSnapshots = ./modules/local-snapshots.nix;

        # nixbackup.btrbkPull: the RECEIVER half of the pull-based pair --
        # this host reaches OUT to a remote node's own localSnapshots and
        # receives the delta home. A remote holding zero inbound-writing
        # credentials, the opposite trust shape from btrbkPush.
        btrbkPull = ./modules/btrbk-pull.nix;

        # nixbackup.filesPull: copy a short list of FILES from a remote host home on a schedule, verified by sha256 against the
        # remote before anything replaces the destination -- the small state of a box with no snapshot-capable file system.
        filesPull = ./modules/files-pull.nix;

        # nixbackup.rcloneCopy: a readable copy of an S3 bucket (decrypted when it was written through rclone crypt) on a local
        # file system: only ever adds or updates, proves the copy complete against the bucket, and writes a verdict stamp.
        rcloneCopy = ./modules/rclone-copy.nix;

        # nixbackup.appReceiver: the RECEIVER of lib.appBackups (per-app backups at the level the app thinks in): the copies'
        # datasets, the forced-command doors of the senders, and the idle-priority verification started by each arrival.
        appReceiver = ./modules/app-receiver.nix;

        # nixbackup.zvolPush: the SENDER of lib.appBackups' streams: a mounted zvol, frozen for its snapshot, sent as an increment
        # (one znapzend round per night, only on the node that has it mounted).
        zvolPush = ./modules/zvol-push.nix;

        # nixbackup.backups: the arrival proof of every backup job (a proof unit per job, started on its success, and a monitor row
        # with a deadline derived from the job's timer); the modules above register their own jobs.
        backups = ./modules/backups.nix;

        # nixbackup.mailExport: a portable export of a mail server (IMAP to
        # Maildir with mbsync, CalDAV/CardDAV to .ics/.vcf with vdirsyncer):
        # daily changes plus one independent full copy per month, proven by
        # stamp files for nixbackup.monitor.
        mailExport = ./modules/mail-export.nix;

        # nixbackup.s3Pull: nightly S3-to-ZFS prefix syncs with a wall-clock budget, retries,
        # fail-closed ZFS parent layout convergence, arrival proof registration (cbkp
        # pull-proof), and optional Prometheus textfile metering (cbkp pull-stats).
        s3Pull = ./modules/s3-pull.nix;

        # nixbackup.offsiteBackup: the last-resort off-site backup -- one sealed set per run to
        # PostgreSQL (cbkp offsite push), a monthly check, its arrival proof (cbkp offsite prove),
        # and the optional spool receive door (cbkp offsite receive).
        offsiteBackup = ./modules/offsite-backup.nix;

        # nixbackup.offsiteLuks: this machine's half of the spool push -- seal this
        # machine's LUKS headers on the machine (cbkp offsite seal) and push the
        # ciphertext over SSH into offsiteBackup's spool receive door. Dual-evaluable
        # (systemd.units only), hence also a systemManagerModules export below.
        offsiteLuks = ./modules/offsite-luks.nix;
      };

      # One more module, system-manager only (see its own header for why no
      # nixosModules export -- nixpkgs' own services.snapper is the better
      # fit for a real NixOS host). Otherwise the same push shape as
      # btrbkPush, for a non-NixOS host (Arch/CachyOS today) whose only
      # snapshot-replication tool is the `snapper` package's bundled `snbk`.
      systemManagerModules = {
        snapperBackup = ./modules/snapper-backup.nix;

        # nixbackup.offsiteLuks: the laptop half of the off-site spool push
        # (cbkp offsite seal + SSH into the spool door). Same module as the
        # nixosModules export above: it touches only systemd.services,
        # systemd.timers and assertions, so it evaluates on a non-NixOS host.
        offsiteLuks = ./modules/offsite-luks.nix;
      };

      # lib.tree: the backup-tree rule (mechanism first, machine second, the source's own path below): `mirror` and `copy` derive a
      # destination, `violations` checks a dataset catalog against the rule. Plain builtins; see lib/tree.nix.
      lib = {
        tree = import ./lib/tree.nix;
        # Per-app backups from ONE declared list (lib/app-backups.nix): the Kubernetes objects of the senders and the receiver, the
        # secrets-sync entries, the receiver's and the senders' module values, a generated table. `appBackups { inherit lib; } { apps; site; }`.
        appBackups = import ./lib/app-backups.nix;
        # The released backup program itself, for a unit that runs one of its commands (pins.json pins it): `cbkp { inherit pkgs; }`.
        cbkp = import ./pkgs/cbkp.nix;
        # The image of the files pushes (cbkp from its release, rsync, ssh): `appBackupImage { inherit pkgs; }` -> a dockerTools image (imageTag = its content hash).
        appBackupImage = import ./pkgs/app-backup-image.nix;
        # A check builder wrapping `cbkp coverage` (lib/app-backup-coverage.nix): `appBackupCoverage { pkgs, cbkpPackage, workloads, plan, fraDir?, nasDir?, name? }` -> a derivation that proves the plan covers every declared PVC/hostPath/bucket/DB cluster in the workloads tree, plus a built-in negative case (an unplanned PVC must fail and be named on stderr).
        appBackupCoverage = import ./lib/app-backup-coverage.nix;
      };

      # The word "tested" in the description above is earned here. Two of these
      # do more than evaluate: they assert the specific behaviours whose absence
      # would be invisible in review and silent in production.
      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};

          # All modules composed into one system, from examples/host.
          # snapper-backup.nix is included directly (not via self.nixosModules
          # -- it's system-manager-only in the public API) purely so it gets
          # the same eval coverage as everything else; see its own header's
          # "TESTING NOTE" for why lib.nixosSystem can evaluate it at all.
          host = lib.nixosSystem {
            inherit system;
            modules = lib.attrValues self.nixosModules ++ [
              ./modules/snapper-backup.nix
              ./examples/host/configuration.nix
            ];
          };

          units = host.config.systemd.services;

          bareStubs = {
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "none";
              fsType = "tmpfs";
            };
            system.stateVersion = "25.05";
          };

          # A required option (no default -- `remoteHost`, `source`,
          # `snapshotDir`, ...) with nothing supplied is a MISSING-VALUE
          # error, not a `config.assertions` failure, and (like a type
          # constraint) is only forced deep enough to surface by reaching
          # `.drvPath`, not by a bare `seq` of the `system.build.toplevel`
          # attrset -- see the option's own consumer (the `script`
          # attribute the missing value would have to render into).
          buildFailsWith =
            modulePath: extraConfig:
            !(builtins.tryEval (
              builtins.seq (builtins.unsafeDiscardStringContext
                (lib.nixosSystem {
                  inherit system;
                  modules = [
                    modulePath
                    extraConfig
                    bareStubs
                  ];
                }).config.system.build.toplevel.drvPath
              ) true
            )).success;

          # A check over generated shell: hand the script to a derivation and
          # assert against it. Each assertion carries the reason it exists, so a
          # failure tells you what breaks rather than only what changed.
          assertScript =
            name: script: assertions:
            pkgs.runCommand "nixbackup-check-${name}"
              {
                inherit script;
                passAsFile = [ "script" ];
              }
              ''
                cp "$scriptPath" ./script.sh
                fail=0
                ${lib.concatMapStringsSep "\n" (a: ''
                  if ${a.test}; then
                    echo "ok   — ${a.name}"
                  else
                    echo "FAIL — ${a.name}" >&2
                    echo "       ${a.why}" >&2
                    fail=1
                  fi
                '') assertions}
                [ "$fail" -eq 0 ] || exit 1
                echo "all assertions held" > $out
              '';
        in
        {
          released-pins = import ./checks/pins.nix { inherit pkgs; };

          # 1. Does everything still evaluate? Catches type errors, failed
          #    assertions and option renames across all three modules at once.
          #
          #    The string context around the derivation path MUST be discarded. A
          #    store path inside a string is tracked as a build dependency, so
          #    keeping it makes this BUILD an entire NixOS system rather than
          #    evaluate one — minutes and a multi-gigabyte download versus
          #    seconds.
          # lib.tree: the derived destinations and every kind of violation, evaluated (a wrong answer fails the evaluation).
          tree-rule =
            let
              t = self.lib.tree;
              v = t.violations {
                root = "tank/backups";
                machines = [ "web1" ];
                mechanisms = {
                  "streams/zfs" = {
                    readonly = true;
                    machines = true;
                  };
                  "s3" = { };
                };
                datasets = {
                  "tank/backups" = { };
                  "tank/backups/streams" = { };
                  "tank/backups/streams/zfs" = {
                    properties.readonly = "on";
                  };
                  "tank/backups/streams/zfs/web1" = { };
                  "tank/backups/streams/zfs/web1/apps/db" = { };
                  "tank/backups/streams/zfs/web1/apps/versions" = {
                    properties.readonly = "off";
                  };
                  "tank/backups/streams/zfs/web2/apps/db" = { };
                  "tank/backups/apps" = { };
                  "tank/backups/s3/bucket" = { };
                  "tank/apps" = { };
                };
              };
              expected = [
                "tank/backups/apps: under no mechanism root of tank/backups (s3, streams/zfs)"
                "tank/backups/streams/zfs/web1/apps/versions: declares readonly = \"off\" below the receive-only root tank/backups/streams/zfs"
                "tank/backups/streams/zfs/web2/apps/db: web2 is no known machine (web1)"
              ];
            in
            assert
              t.mirror {
                root = "tank/backups";
                machine = "web1";
                dataset = "tank/apps/db";
              } == "tank/backups/streams/zfs/web1/apps/db";
            assert
              t.copy {
                root = "tank/backups";
                machine = "mail1";
                path = "apps/data/export";
              } == "tank/backups/files/mail1/apps/data/export";
            assert !(builtins.tryEval (t.masterPath "tank")).success;
            assert lib.assertMsg (v == expected) "lib.tree.violations: got ${builtins.toJSON v}";
            pkgs.writeText "nixbackup-tree-rule" "ok";

          # filesPull: the pull refuses to replace anything it has not proven equal to the remote, and it fails loud.
          files-pull-verifies =
            let
              h = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.filesPull
                  bareStubs
                  {
                    nixbackup.filesPull.jobs.box = {
                      remote = "root@box.example";
                      root = "/data";
                      paths = [
                        "system/conf/ssh/ssh_host_ed25519_key"
                        "apps/data/ledger/ledger.jsonl"
                      ];
                      destination = "/tank/backups/files/box";
                    };
                  }
                ];
              };
              svc = h.config.systemd.services.nixbackup-files-pull-box;
              script = svc.serviceConfig.ExecStart.text; # the script text (writeTextFile keeps it): no import from derivation
            in
            assert lib.assertMsg (
              h.config.systemd.timers ? nixbackup-files-pull-box
            ) "filesPull: no timer for the job";
            assert lib.assertMsg (
              lib.hasInfix "sha256sum" script && lib.hasInfix "cmp -s" script
            ) "filesPull: the script must compare the remote's sha256 with the copy";
            assert lib.assertMsg (lib.hasInfix "StrictHostKeyChecking=yes" script)
              "filesPull: the host key must be pinned, never learned";
            assert lib.assertMsg (lib.hasInfix "set -euo pipefail" script)
              "filesPull: a failed step must fail the unit";
            assert lib.assertMsg (buildFailsWith self.nixosModules.filesPull {
              nixbackup.filesPull.jobs.bad = {
                remote = "r";
                root = "/";
                paths = [ "../etc/shadow" ];
                destination = "/x";
              };
            }) "filesPull: a path with .. must be refused";
            pkgs.writeText "nixbackup-files-pull-verifies" "ok";

          # rcloneCopy, by BEHAVIOUR: the rendered job script runs against a real S3 endpoint (`rclone serve s3` on loopback, no
          # network) that serves a bucket written through rclone crypt. It must copy and decrypt everything; keep a file the bucket
          # deleted and take a file the bucket changed; and fail, writing `failed` and leaving `verified` as it was, on a wrong key, a
          # wrong crypt password, an object whose name does not decrypt, and a bucket that lists nothing while the copy holds files.
          rclone-copy-behaviour =
            let
              h = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.rcloneCopy
                  bareStubs
                  {
                    users.groups.media = { };
                    users.users.media-copy = {
                      isSystemUser = true;
                      group = "media";
                    };
                    nixbackup.rcloneCopy.jobs.media = {
                      remote = {
                        endpoint = "http://127.0.0.1:18080";
                        bucket = "media";
                      };
                      crypt = { };
                      credentials = {
                        accessKeyIdFile = "/run/secrets/media/access-key-id";
                        secretAccessKeyFile = "/run/secrets/media/secret-access-key";
                        cryptPasswordFile = "/run/secrets/media/crypt-password";
                        cryptSaltFile = "/run/secrets/media/crypt-salt";
                      };
                      destination = "/nonexistent/copy";
                      requireMountpoint = false;
                      user = "media-copy";
                      group = "media";
                    };
                  }
                ];
              };
              svc = h.config.systemd.services.nixbackup-rclone-copy-media;
              example = units.nixbackup-rclone-copy-media;
            in
            assert lib.assertMsg (
              h.config.systemd.timers ? nixbackup-rclone-copy-media
            ) "rcloneCopy: no timer for the job";
            assert lib.assertMsg (
              !svc.restartIfChanged && !svc.stopIfChanged
            ) "rcloneCopy: a switch must never restart or stop a running copy";
            assert lib.assertMsg (
              h.config.nixbackup.rcloneCopy.monitorTargets.rclone-copy-media.paths
              == [ "/var/lib/nixbackup-rclone-copy/media/verified" ]
            ) "rcloneCopy: the monitor target must read the verdict stamp";
            assert lib.assertMsg (
              lib.length svc.serviceConfig.LoadCredential == 4
            ) "rcloneCopy: the four values must arrive as systemd credentials";
            pkgs.runCommand "nixbackup-check-rclone-copy-behaviour"
              {
                nativeBuildInputs = [
                  pkgs.rclone
                  pkgs.coreutils
                  pkgs.gnused
                  pkgs.gnugrep
                  pkgs.diffutils
                  pkgs.findutils
                ];
                job = "${svc.serviceConfig.ExecStart}";
                prepare = example.serviceConfig.ExecStartPre;
              }
              ''
                export HOME=$PWD
                fail() { echo "FAIL - $*" >&2; exit 1; }
                # the example host keeps requireMountpoint: its prepare step (run as root) checks the mount point before it touches anything
                grep -q 'mountpoint -q "$dest"' "''${prepare#+}" || fail "the prepare step does not check the mount point"

                # a bucket written through rclone crypt, served over S3 on loopback (no directory cache: every listing sees the bucket as it is)
                mkdir -p plain/recordings/cam-a plain/projects/demo plain/library served/media served/empty cred state run
                head -c 3000000 /dev/urandom > plain/recordings/cam-a/take-1.mp4
                echo '{"cut": 1}' > plain/projects/demo/edit.json
                echo "a note" > "plain/library/read me.txt"
                export RCLONE_CONFIG=/dev/null RCLONE_CONFIG_SEED_TYPE=crypt RCLONE_CONFIG_SEED_REMOTE=$PWD/served/media
                RCLONE_CONFIG_SEED_PASSWORD=$(printf 'pw\n' | rclone obscure -); export RCLONE_CONFIG_SEED_PASSWORD
                RCLONE_CONFIG_SEED_PASSWORD2=$(printf 'salt\n' | rclone obscure -); export RCLONE_CONFIG_SEED_PASSWORD2
                rclone copy plain seed: -q
                [ -z "$(find served/media -name 'take-1.mp4')" ] || fail "the seed bucket is not encrypted"
                rclone serve s3 --auth-key exampleaccesskey,examplesecretkey0123456789 --addr 127.0.0.1:18080 --dir-cache-time 0s served > serve.log 2>&1 &
                for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/18080) 2>/dev/null && break; sleep 0.1; done

                printf 'exampleaccesskey\n' > cred/access-key-id; printf 'examplesecretkey0123456789\n' > cred/secret-access-key; printf 'pw\n' > cred/crypt-password; printf 'salt\n' > cred/crypt-salt
                sed "s|/nonexistent/copy|$PWD/copy|g" "$job" > job.sh
                mkdir copy
                # the job as systemd starts it: nothing of this shell's environment, only the unit's directories
                run() { [ ! -d run ] || rm -r run; mkdir run; env -i HOME="$PWD" STATE_DIRECTORY="$PWD/state" RUNTIME_DIRECTORY="$PWD/run" CREDENTIALS_DIRECTORY="$PWD/cred" ${pkgs.bash}/bin/bash "''${1:-job.sh}" > job.log 2>&1; }
                passes() { run "$@" || { cat job.log >&2; fail "the run failed"; }; [ -s state/verified ] && [ ! -e state/failed ] || fail "no verified stamp after a clean run"; [ ! -e run/rclone.conf ] || fail "the rclone configuration outlived the run"; ! grep -q ERROR job.log || { cat job.log >&2; fail "a clean run logged an ERROR"; }; [ ! -s state/unproven ] || fail "a clean run left files unproven"; }
                # fails <what the log must name> [script]: the run fails for THAT reason, writes `failed`, leaves `verified` as it was
                fails() { local why=$1; shift; cp state/verified before; if run "$@"; then cat job.log >&2; fail "the run succeeded ($why expected)"; fi; grep -qi -- "$why" job.log || { cat job.log >&2; fail "the run failed, but not for: $why"; }; [ -s state/failed ] || fail "no failed stamp"; cmp -s before state/verified || fail "a failed run moved the verified stamp"; [ ! -e run/rclone.conf ] || fail "the rclone configuration outlived the failed run"; rm -f state/failed; }

                # 1. the first run: everything, decrypted
                passes
                diff -r plain copy || fail "the copy differs from the plain tree"
                grep -q 'source_files=3 ' state/summary || { cat state/summary >&2; fail "the summary does not count the three files"; }
                grep -q 'proven against the bucket: 3 files that arrived (0 of them' job.log || { cat job.log >&2; fail "the three files that arrived were not proven"; }
                echo "ok   - the first run copies and decrypts every file, proves each against its object, and writes the verified stamp"

                # 2. the bucket deletes one file, changes another and gains a third: the copy keeps, updates and adds
                rclone deletefile "seed:library/read me.txt"
                echo '{"cut": 2, "longer": true}' > plain/projects/demo/edit.json
                echo new > plain/library/new.txt
                rclone copy plain/projects seed:projects -q; rclone copy plain/library/new.txt seed:library -q
                sleep 1; passes
                [ -f "copy/library/read me.txt" ] || fail "a file the bucket deleted was deleted from the copy"
                cmp -s plain/projects/demo/edit.json copy/projects/demo/edit.json || fail "a file the bucket changed was not updated"
                [ -f copy/library/new.txt ] || fail "a new file did not arrive"
                grep -q 'proven against the bucket: 2 files that arrived' job.log || { cat job.log >&2; fail "the changed and the new file were not proven"; }
                echo "ok   - a deletion in the bucket never reaches the copy; changes and new files do, each proven"

                # 3. a file that arrived but was not proven (an earlier run failed) is proven by the next run; one that differs fails it
                #    and stays unproven (here: same size and modification time as its object, other bytes, so the copy calls it equal)
                t=copy/recordings/cam-a/take-1.mp4; touch -r "$t" mtime-ref
                printf 'X' | dd of="$t" bs=1 seek=1000 conv=notrunc status=none; touch -r mtime-ref "$t"
                printf 'recordings/cam-a/take-1.mp4\n' > state/unproven
                fails 'proof failed'
                grep -qx 'recordings/cam-a/take-1.mp4' state/unproven || fail "a file that failed its proof is no longer unproven"
                cp plain/recordings/cam-a/take-1.mp4 "$t"; touch -r mtime-ref "$t"
                passes
                grep -q 'proven against the bucket: 1 files that arrived' job.log || { cat job.log >&2; fail "the unproven file was not proven by the next run"; }
                echo "ok   - a file left unproven by a failed run is proven by the next run; one that differs fails the run and stays unproven"

                # 4. objects without MD5 (served with no ETag hash): what arrives is downloaded again and compared byte by byte
                rclone serve s3 --auth-key exampleaccesskey,examplesecretkey0123456789 --addr 127.0.0.1:18081 --dir-cache-time 0s --etag-hash "" served > serve-nomd5.log 2>&1 &
                for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/18081) 2>/dev/null && break; sleep 0.1; done
                mkdir copy-nomd5 state-nomd5
                sed "s|$PWD/copy|$PWD/copy-nomd5|g; s|127.0.0.1:18080|127.0.0.1:18081|g" job.sh > job-nomd5.sh
                grep -q '127.0.0.1:18081' job-nomd5.sh || fail "the no-MD5 job does not point at the no-MD5 server"
                mv state state-md5; mv state-nomd5 state
                passes job-nomd5.sh
                grep -q 'proven against the bucket: 3 files that arrived (3 of them downloaded again' job.log || { cat job.log >&2; fail "objects without MD5 were not compared byte by byte"; }
                for f in recordings/cam-a/take-1.mp4 projects/demo/edit.json library/new.txt; do cmp -s "plain/$f" "copy-nomd5/$f" || fail "copy-nomd5/$f differs"; done
                mv state state-nomd5; mv state-md5 state
                echo "ok   - objects without MD5 are downloaded again and compared byte by byte"

                # 3. fails loud
                printf 'wrong\n' > cred/secret-access-key; fails 'SignatureDoesNotMatch\|InvalidAccessKeyId\|403'; printf 'examplesecretkey0123456789\n' > cred/secret-access-key
                echo "ok   - a wrong key fails the run"
                printf 'other\n' > cred/crypt-password; fails 'decrypt'; printf 'pw\n' > cred/crypt-password
                echo "ok   - a wrong crypt password fails the run (strict names), not an empty copy"
                echo plain > served/media/stray.txt; fails 'decrypt'; rm served/media/stray.txt
                echo "ok   - an object whose name does not decrypt fails the run"
                sed 's|source-s3:media|source-s3:empty|' job.sh > job-empty.sh
                fails 'lists no file' job-empty.sh
                echo "ok   - a bucket that lists nothing while the copy holds files fails the run"
                sed "s|$PWD/copy|$PWD/copy-2|g" job-empty.sh > job-empty-2.sh; mkdir copy-2
                passes job-empty-2.sh
                echo "ok   - an empty bucket into an empty copy is a clean first run"
                kill $! 2>/dev/null || true
                echo ok > $out
              '';

          # rcloneCopy with vfsCache, by BEHAVIOUR: a VFS cache laid out as rclone 1.76 writes it (vfs/<remote>/<path> data,
          # vfsMeta/<remote>/<path> JSON) beside the served crypt bucket. A complete, uploaded item is taken from the cache and NOT
          # downloaded; a dirty, a partial and a corrupted item are not taken (the corrupted one is staged, fails cryptcheck and is
          # downloaded); an object without MD5 is never taken; a staging directory holding what the job did not stage fails the run
          # and loses nothing; the leftovers of an interrupted run are cleared.
          rclone-copy-cache-seed =
            let
              h = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.rcloneCopy
                  bareStubs
                  {
                    nixbackup.rcloneCopy.jobs.media = {
                      remote = {
                        endpoint = "http://127.0.0.1:18090";
                        bucket = "media";
                      };
                      crypt = { };
                      credentials = {
                        accessKeyIdFile = "/run/secrets/media/access-key-id";
                        secretAccessKeyFile = "/run/secrets/media/secret-access-key";
                        cryptPasswordFile = "/run/secrets/media/crypt-password";
                        cryptSaltFile = "/run/secrets/media/crypt-salt";
                      };
                      destination = "/nonexistent/copy";
                      requireMountpoint = false;
                      vfsCache = "/nonexistent/cache";
                      vfsCacheRemote = "media";
                      # the build user of the check's sandbox: the seed step hands its files to the job's user and group
                      user = "nixbld";
                      group = "nixbld";
                    };
                  }
                ];
              };
              svc = h.config.systemd.services.nixbackup-rclone-copy-media;
            in
            assert lib.assertMsg (
              lib.length svc.serviceConfig.ExecStartPre == 2
            ) "rcloneCopy: vfsCache adds the seed step after the prepare step";
            pkgs.runCommand "nixbackup-check-rclone-copy-cache-seed"
              {
                nativeBuildInputs = [
                  pkgs.rclone
                  pkgs.coreutils
                  pkgs.gnused
                  pkgs.gnugrep
                  pkgs.diffutils
                  pkgs.findutils
                  pkgs.python3
                ];
                job = "${svc.serviceConfig.ExecStart}";
                seed = lib.removePrefix "+" (lib.elemAt svc.serviceConfig.ExecStartPre 1);
              }
              ''
                export HOME=$PWD
                fail() { echo "FAIL - $*" >&2; exit 1; }
                export TZ=UTC
                [ "$(id -un):$(id -gn)" = nixbld:nixbld ] || fail "the check expects the sandbox's build user nixbld:nixbld, not $(id -un):$(id -gn)"

                # the bucket: four recordings and a note, written through rclone crypt and served over S3 on loopback (twice: the
                # second server sends no MD5 ETags, like an object stored without a checksum)
                mkdir -p plain/recordings plain/notes served/media cred state run copy
                for i in 1 2 3 4; do head -c 3000000 /dev/urandom > plain/recordings/take-$i.mp4; done
                echo "a note" > plain/notes/n.txt
                export RCLONE_CONFIG=/dev/null RCLONE_CONFIG_SEED_TYPE=crypt RCLONE_CONFIG_SEED_REMOTE=$PWD/served/media
                RCLONE_CONFIG_SEED_PASSWORD=$(printf 'pw\n' | rclone obscure -); export RCLONE_CONFIG_SEED_PASSWORD
                RCLONE_CONFIG_SEED_PASSWORD2=$(printf 'salt\n' | rclone obscure -); export RCLONE_CONFIG_SEED_PASSWORD2
                rclone copy plain seed: -q
                rclone serve s3 --auth-key exampleaccesskey,examplesecretkey0123456789 --addr 127.0.0.1:18090 --dir-cache-time 0s served > serve.log 2>&1 &
                s1=$!
                rclone serve s3 --auth-key exampleaccesskey,examplesecretkey0123456789 --addr 127.0.0.1:18091 --dir-cache-time 0s --etag-hash "" served > serve-2.log 2>&1 &
                s2=$!
                for port in 18090 18091; do for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null && break; sleep 0.1; done; done
                printf 'exampleaccesskey\n' > cred/access-key-id; printf 'examplesecretkey0123456789\n' > cred/secret-access-key; printf 'pw\n' > cred/crypt-password; printf 'salt\n' > cred/crypt-salt

                # the remote objects as rclone sees them through the served bucket (size, modtime): the fingerprints of the cache
                export RCLONE_CONFIG_VIEWS3_TYPE=s3 RCLONE_CONFIG_VIEWS3_PROVIDER=Other RCLONE_CONFIG_VIEWS3_ENDPOINT=http://127.0.0.1:18090
                export RCLONE_CONFIG_VIEWS3_ACCESS_KEY_ID=exampleaccesskey RCLONE_CONFIG_VIEWS3_SECRET_ACCESS_KEY=examplesecretkey0123456789
                export RCLONE_CONFIG_VIEW_TYPE=crypt RCLONE_CONFIG_VIEW_REMOTE=views3:media RCLONE_CONFIG_VIEW_PASSWORD="$RCLONE_CONFIG_SEED_PASSWORD" RCLONE_CONFIG_VIEW_PASSWORD2="$RCLONE_CONFIG_SEED_PASSWORD2"
                rclone lsjson -R --files-only view: > remote.json

                # cache <path> <dirty> <ranges> [corrupt]: an item of the mount's cache, as rclone 1.76 writes it
                cache() {
                  python3 -I - "$PWD" "$@" <<'EOF'
                import json, os, sys, datetime, shutil
                root, rel, dirty, ranges = sys.argv[1:5]
                corrupt = len(sys.argv) > 5
                obj = {o["Path"]: o for o in json.load(open(os.path.join(root, "remote.json")))}[rel]
                t = obj["ModTime"]                      # RFC 3339 with up to nine fraction digits, as rclone prints it
                base, _, frac = t.rstrip("Z").partition(".")
                frac = frac.rstrip("0")
                go = base.replace("T", " ") + ("." + frac if frac else "") + " +0000 UTC"   # Go's time.Time.String() in UTC
                size = obj["Size"]
                rs = [{"Pos": 0, "Size": size}] if ranges == "full" else [{"Pos": 0, "Size": size // 2}]
                meta = {"ModTime": t, "ATime": t, "Size": size, "Rs": rs, "Fingerprint": f"{size},{go}", "Dirty": dirty == "dirty"}
                for top in ("vfs", "vfsMeta"):
                    os.makedirs(os.path.join(root, "cache", top, "media", os.path.dirname(rel)), exist_ok=True)
                with open(os.path.join(root, "cache", "vfsMeta", "media", rel), "w") as f:
                    json.dump(meta, f, indent="\t")
                data = os.path.join(root, "cache", "vfs", "media", rel)
                shutil.copyfile(os.path.join(root, "plain", rel), data)
                if corrupt:
                    with open(data, "r+b") as f:
                        f.seek(1000); b = f.read(1); f.seek(1000); f.write(bytes([b[0] ^ 1]))
                EOF
                }
                cache recordings/take-1.mp4 clean full
                cache recordings/take-2.mp4 dirty full
                cache recordings/take-3.mp4 clean half
                cache recordings/take-4.mp4 clean full corrupt
                # a stale directory of an earlier remote beside the mount's: only the named one (media) is read; an environment-defined remote's media{x1Y2z} is never matched
                mkdir -p 'cache/vfsMeta/media{x1Y2z}' 'cache/vfs/media{x1Y2z}'

                sed "s|/nonexistent/copy|$PWD/copy|g; s|/nonexistent/cache|$PWD/cache|g" "$job" > job.sh
                sed "s|/nonexistent/copy|$PWD/copy|g; s|/nonexistent/cache|$PWD/cache|g" "$seed" > seed.sh
                # the unit as systemd starts it: the seed step (root there), then the job, with nothing of this shell's environment
                run() {
                  [ ! -d run ] || rm -r run; mkdir run
                  env -i HOME="$PWD" STATE_DIRECTORY="$PWD/state" ${pkgs.bash}/bin/bash seed.sh > seed.log 2>&1 || return 1
                  env -i HOME="$PWD" STATE_DIRECTORY="$PWD/state" RUNTIME_DIRECTORY="$PWD/run" CREDENTIALS_DIRECTORY="$PWD/cred" ${pkgs.bash}/bin/bash "''${1:-job.sh}" > job.log 2>&1
                }
                passes() { run "$@" || { cat seed.log job.log >&2; fail "the run failed"; }; [ -s state/verified ] && [ ! -e state/failed ] || fail "no verified stamp after a clean run"; }

                # 1. take-1 comes from the cache (proven, not downloaded); take-2 (dirty), take-3 (partial) and take-4 (corrupted) are downloaded
                passes
                diff -r plain copy || fail "the copy differs from the plain tree"
                grep -q 'staged 2 files' seed.log || { cat seed.log >&2; fail "the seed step did not stage exactly the complete, uploaded items (take-1, take-4)"; }
                grep -q 'take-1.mp4: Copied' job.log && fail "take-1 was downloaded although the cache held it complete and uploaded"
                for i in 2 3 4; do grep -q "take-$i.mp4: Copied" job.log || { cat job.log >&2; fail "take-$i was not downloaded"; }; done
                grep -q 'not taken from the cache.*take-4.mp4' job.log || fail "the corrupted cache item was not rejected by the proof"
                grep -q 'cache_files=1 ' state/summary || { cat state/summary >&2; fail "the summary does not count one file from the cache"; }
                [ ! -e copy/.nixbackup-seed ] || fail "the staging directory outlived the run"
                echo "ok   - a complete, uploaded cache item is taken after its proof and not downloaded; dirty, partial and corrupted items are downloaded"

                # 1b. without vfsCacheRemote, a cache holding two remote directories gives nothing (never a guess)
                grep -q " media || {" seed.sh || fail "the seed step does not pass the remote name"
                sed "s#$PWD/copy#$PWD/copy-unnamed#g; s# media || {# \"\" || {#" seed.sh > seed-unnamed.sh; mkdir copy-unnamed
                env -i HOME="$PWD" STATE_DIRECTORY="$PWD/state" ${pkgs.bash}/bin/bash seed-unnamed.sh > seed.log 2>&1 || { cat seed.log >&2; fail "the unnamed seed step failed"; }
                grep -q 'not exactly one, and no remote is named; nothing staged' seed.log || { cat seed.log >&2; fail "an unnamed cache with two remote directories was read"; }
                rm -r copy-unnamed
                echo "ok   - without a remote name, a cache of several remotes is not read"

                # 2. the next run takes nothing: every file is already in the copy
                passes
                grep -q 'staged 0 files' seed.log || { cat seed.log >&2; fail "the seed step staged a file the copy already holds"; }
                echo "ok   - a file already in the copy is never taken from the cache"

                # 3. an object without MD5 is never taken from the cache: no proof is possible
                sed "s|$PWD/copy|$PWD/copy-nh|g; s|127.0.0.1:18090|127.0.0.1:18091|g" job.sh > job-nh.sh; sed "s|$PWD/copy|$PWD/copy-nh|g" seed.sh > seed-nh.sh; mkdir copy-nh
                cp seed.sh seed-main.sh; cp seed-nh.sh seed.sh; passes job-nh.sh; cp seed-main.sh seed.sh
                diff -r plain copy-nh || fail "the copy without MD5 differs from the plain tree"
                grep -q 'not taken from the cache.*take-1.mp4' job.log || { cat job.log >&2; fail "take-1 was taken although its object has no MD5"; }
                grep -q 'take-1.mp4: Copied' job.log || fail "take-1 was not downloaded when no proof was possible"
                echo "ok   - an object without MD5 is downloaded, never taken unproven"

                # 4. a staging directory holding a file the job did not stage (the bucket's own name): the run fails, nothing is deleted
                mkdir -p copy/.nixbackup-seed/x; echo mine > copy/.nixbackup-seed/x/keep.txt; cp state/verified before
                if run; then fail "the run passed with a foreign staging directory"; fi
                grep -q 'not ours\|no run of this job staged' seed.log || { cat seed.log >&2; fail "the refusal does not name the reason"; }
                [ "$(cat copy/.nixbackup-seed/x/keep.txt)" = mine ] || fail "a file in the staging directory was deleted"
                [ -s state/failed ] && cmp -s before state/verified || fail "the refused run did not write failed or moved verified"
                rm -r copy/.nixbackup-seed; rm -f state/failed
                echo "ok   - a staging directory the job did not fill fails the run and loses nothing"

                # 5. the leftovers of an interrupted run (paths of the last list) are cleared, and the run passes
                mkdir -p copy/.nixbackup-seed/recordings; echo half > copy/.nixbackup-seed/recordings/take-1.mp4; echo recordings/take-1.mp4 > state/seed-list
                passes
                [ ! -e copy/.nixbackup-seed ] || fail "the leftovers of an interrupted run were not cleared"
                diff -r plain copy || fail "the copy differs after clearing the leftovers"
                echo "ok   - the leftovers of an interrupted run are cleared"
                kill $s1 $s2 2>/dev/null || true
                echo ok > $out
              '';

          modules-evaluate = pkgs.writeText "nixbackup-host-drvpath" (
            builtins.unsafeDiscardStringContext host.config.system.build.toplevel.drvPath
          );

          # A monotonic interval must acquire a baseline every time its timer
          # unit is activated. OnBootSec can already be behind us when the
          # timer first appears after late target convergence or a rebuild;
          # if the service has not run in this boot, OnUnitActiveSec then has
          # no current-boot activation to follow and systemd may leave the
          # timer active(elapsed) with Trigger=n/a forever. OnActiveSec is
          # relative to the timer activation itself and therefore cannot miss
          # its first tick. Persistent is for catching up calendar timers;
          # carrying its old timestamp into this monotonic chain is neither
          # useful nor safe.
          interval-timers-rearm-after-activation =
            let
              timers = host.config.systemd.timers;
              cases = [
                {
                  name = "nixbackup-monitor";
                  first = "10min";
                  every = "6h";
                }
                {
                  name = "nixbackup-destinations";
                  first = "2min";
                  every = "1h";
                }
                {
                  name = "nixbackup-autobootstrap";
                  first = "15min";
                  every = "1d";
                }
              ];
              safe =
                c:
                let
                  t = timers.${c.name}.timerConfig;
                in
                t.OnActiveSec == c.first && t.OnUnitActiveSec == c.every && !(t ? OnBootSec) && !(t ? Persistent);
            in
            if builtins.all safe cases then
              pkgs.runCommand "nixbackup-check-interval-timers-rearm" { } "echo ok > $out"
            else
              throw "nixbackup interval timers must seed every activation with OnActiveSec and must not carry OnBootSec/Persistent state";

          # 2. The finding in studies/phantom-write-footgun.md, made executable.
          #    Mounting a receive destination causes a few bytes of mount-time
          #    metadata churn, which `zfs receive` cannot distinguish from real
          #    writes — so it refuses the next incremental. Both properties must be
          #    set LOCALLY, because a local property beats one carried in by a
          #    received stream; dropping `-s local` would look identical in review
          #    and quietly stop working.
          # The receiver's layout script (app-backups-layout), EXECUTED with stand-ins for zfs, findmnt and chown: a dataset mounted
          # twice on its mount point (findmnt prints both) is mounted; a place that also holds another file system, listed after or
          # before it (an older mount moved over it is listed first and is the visible one), or nothing, gets no marker.
          appbackups-layout-takes-only-the-dataset =
            let
              script =
                (lib.nixosSystem {
                  inherit system;
                  modules = [
                    self.nixosModules.appReceiver
                    bareStubs
                    {
                      nixbackup.appReceiver = {
                        enable = true;
                        files.apps = [
                          {
                            dataset = "tank/files/notes";
                            mount = "/@work@/notes";
                          }
                        ];
                      };
                    }
                  ];
                }).config.systemd.services.app-backups-layout.serviceConfig.ExecStart.text;
            in
            pkgs.runCommand "nixbackup-check-appbackups-layout"
              {
                inherit script;
                passAsFile = [ "script" ];
              }
              ''
                mkdir bin notes
                printf '#!/bin/sh\n[ "$1" != mount ]\n' > bin/zfs
                printf '#!/bin/sh\ncat "$MOUNTS"\n' > bin/findmnt
                printf '#!/bin/sh\nexit 0\n' > bin/chown
                chmod +x bin/*
                sed -e "s|^export PATH=.*|export PATH=$PWD/bin:$PATH|" -e "s|/@work@|$PWD|g" "$scriptPath" > layout.sh
                export MOUNTS=$PWD/mounts
                marker=notes/.app-backup-dataset
                run() { printf '%s\n' "$@" > mounts; rm -f "$marker"; bash layout.sh; }
                ok() { if run "$@" && [ -e "$marker" ]; then echo "ok   — mounted: $*"; else echo "FAIL — not taken as mounted: $*" >&2; exit 1; fi; }
                no() { if run "$@" || [ -e "$marker" ]; then echo "FAIL — taken as mounted: $*" >&2; exit 1; fi; echo "ok   — refused: $*"; }
                ok tank/files/notes
                ok tank/files/notes tank/files/notes
                no tank/files/notes tank/other
                no tank/other tank/files/notes
                no
                echo "all assertions held" > $out
              '';

          # The stream receiver's forced command (scripts/app-backups/recv-zfs.py), EXECUTED against a stand-in `zfs`: what znapzend
          # asks inside the sender's own subtree runs (and a receive is never mounted, and is stamped), everything else is refused.
          appbackups-zfs-door-stays-in-its-subtree =
            pkgs.runCommand "nixbackup-check-appbackups-zfs-door" { nativeBuildInputs = [ pkgs.python3 ]; }
              ''
                mkdir arrived bin
                printf '#!/bin/sh\necho "$@" >> calls\n' > bin/zfs && chmod +x bin/zfs
                export ZFS=$PWD/bin/zfs
                p=tank/backups/streams/node-a/drbd
                run() { SSH_ORIGINAL_COMMAND="$1" python3 -I ${./scripts/app-backups/recv-zfs.py} node-a "$p" "$PWD/arrived" 2>/dev/null; }
                ok() { run "$1" || { echo "FAIL — refused: $1" >&2; exit 1; }; echo "ok   — runs: $1"; }
                no() { if run "$1"; then echo "FAIL — ran: $1" >&2; exit 1; fi; echo "ok   — refused: $1"; }
                ok "zfs list -H -o name -t filesystem,volume tank"
                ok "zfs list -H -o name -t snapshot -s creation -d 1 $p/forgejo"
                ok "zfs recv -F $p/forgejo"
                ok "zfs destroy '$p/forgejo@2000-01-01-020000,2000-01-02-020000'"
                no "zfs recv -u -F tank/backups/streams/node-b/drbd/forgejo"
                no "zfs destroy $p/forgejo"
                no "zfs rename $p/forgejo $p/other"
                no "zfs list tank/backups"
                no "zfs list $p/x; rm -rf /"
                no "sh -c id"
                grep -q -- "^recv -u -F $p/forgejo$" calls || { echo "FAIL — a receive was not made unmounted" >&2; exit 1; }
                [ -e "arrived/stream-forgejo@node-a" ] || { echo "FAIL — a receive was not stamped" >&2; exit 1; }
                echo "all assertions held" > $out
              '';

          # The receiver's verification (scripts/app-backups/verify.sh), EXECUTED on an S3 copy: an empty bucket (an empty listing) passes,
          # a copy that lacks an object of the listing fails, a missing listing fails.
          appbackups-verify-s3 =
            pkgs.runCommand "nixbackup-check-appbackups-verify-s3"
              {
                nativeBuildInputs = [
                  pkgs.jq
                  pkgs.findutils
                  pkgs.gnused
                  pkgs.gawk
                ];
              }
              ''
                mkdir -p state/arrived empty/.app-backup full/.app-backup none/.app-backup
                : > empty/.app-backup/source.tsv
                printf 'a.txt\t1\n' > full/.app-backup/source.tsv
                printf '[{"id":"s3-empty","kind":"s3","dir":"%s/empty"},{"id":"s3-full","kind":"s3","dir":"%s/full"},{"id":"s3-none","kind":"s3","dir":"%s/none"}]' "$PWD" "$PWD" "$PWD" > items.json
                for i in empty full none; do date +%s > state/arrived/s3-$i; done
                bash ${./scripts/app-backups/verify.sh} items.json "$PWD/state" > log 2>&1 || true
                cat log
                [ -e state/verified/s3-empty ] || { echo "FAIL — an empty bucket was not verified" >&2; exit 1; }
                [ -e state/failed/s3-full ] && [ ! -e state/verified/s3-full ] || { echo "FAIL — a copy without its object passed" >&2; exit 1; }
                [ -e state/failed/s3-none ] || { echo "FAIL — a missing listing passed" >&2; exit 1; }
                echo "all assertions held" > $out
              '';

          # The S3 pull (scripts/app-backups/pull.sh), EXECUTED with a stand-in `rclone` that lists what the file `listing` holds: a source that lists nothing after
          # a run that listed something never reaches the sync; a bucket that was always empty, a first run and a filled one do.
          appbackups-pull-empty =
            pkgs.runCommand "nixbackup-check-appbackups-pull-empty" { }
              ''
                mkdir -p bin backup/.app-backup arrived
                printf '#!%s\ncase $1 in lsf) cat %s/listing ;; *) echo "$1" >> %s/calls ;; esac\n' "${pkgs.runtimeShell}" "$PWD" "$PWD" > bin/rclone
                chmod +x bin/rclone
                sed -e "s|/backup|$PWD/backup|g" -e "s|/arrived|$PWD/arrived|g" ${./scripts/app-backups/pull.sh} > pull.sh
                echo d > backup/.app-backup/dataset
                : > backup/.app-backup/ready
                run() { : > calls; PATH="$PWD/bin:$PATH" BUCKET=b DATASET=d sh pull.sh > log 2>&1; }
                synced() { grep -qx sync calls; }

                : > listing
                run && synced || { echo "FAIL — the first run of an empty bucket" >&2; cat log; exit 1; }
                run && synced || { echo "FAIL — a bucket that stays empty" >&2; cat log; exit 1; }
                printf 'a\t1\n' > listing
                run && synced || { echo "FAIL — a bucket with an object" >&2; cat log; exit 1; }
                : > listing
                for again in 1 2; do
                  if run || synced; then echo "FAIL — an emptied source was synced (run $again)" >&2; cat log; exit 1; fi
                  grep -q 'not synced' log || { echo "FAIL — the refusal does not say why" >&2; cat log; exit 1; }
                done
                echo "all assertions held" > $out
              '';

          # lib.appBackups on a small list with one app of each kind: the generated objects carry what the scripts rely on.
          appbackups-lib-generates =
            let
              g = self.lib.appBackups { inherit lib; } (import ./examples/app-backups.nix);
              cj = lib.findFirst (o: o.kind == "CronJob") null g.source.files.notes;
              plan =
                builtins.fromJSON
                  (lib.findFirst (o: o.kind == "ConfigMap") null g.source.files.notes).data."plan.json";
              filters = (builtins.head plan.sources).filters;
            in
            assert lib.assertMsg (
              cj != null && cj.spec.jobTemplate.spec.template.spec.securityContext.runAsUser == 3000
            ) "the push runs as the app's uid";
            assert lib.assertMsg (lib.elem "- /notes.db-wal" filters)
              "a live database file is excluded from the tree copy";
            assert lib.assertMsg (
              lib.elem "+ /pages/" filters && lib.last filters == "- *"
            ) "an include brings its directory and closes with - *";
            assert lib.assertMsg (lib.any (
              o: o.kind == "CronJob" && o.metadata.name == "fra-pull-photos"
            ) g.receiver.objects) "a live bucket gets its pull";
            assert lib.assertMsg (g.host.streams == [ "notes-db" ]) "a live stream reaches the receiver's view";
            assert lib.assertMsg (builtins.length g.secretsSync == 5)
              "push key, gateway readers, the receiver readers of photos, of the shared reader papers and of the store bucket are synced";
            # two buckets that share a reader: one key pair at the gateway and at the receiver, the reader's bucket list in the hook's ConfigMap,
            # both pulls read with the one secret; a reader of its own bucket only gets no list (its policy is the one of before)
            assert lib.assertMsg (
              let
                cm = lib.findFirst (
                  o: o.kind == "ConfigMap" && o.metadata.name == "gw-readers"
                ) null g.source.readers.a;
                gws = lib.findFirst (x: x.name == "gw-readers") null g.secretsSync;
                secretOf =
                  n:
                  let
                    c = lib.findFirst (o: o.kind == "CronJob" && o.metadata.name == n) null g.receiver.objects;
                  in
                  (lib.findFirst (
                    e: e.name == "RCLONE_CONFIG_SRC_ACCESS_KEY_ID"
                  ) null (builtins.head c.spec.jobTemplate.spec.template.spec.containers).env)
                  .valueFrom.secretKeyRef.name;
              in
              cm.data."papers.buckets" == "papers\npapers-history\n"
              && !(cm.data ? "photos.buckets")
              && gws.keys ? papers_KEY
              && !(gws.keys ? papers-history_KEY)
              && secretOf "fra-pull-papers" == secretOf "fra-pull-papers-history"
              &&
                builtins.length (
                  lib.filter (
                    x:
                    x.keys == {
                      access_key = "papers_access_key";
                      secret_key = "papers_secret_key";
                    }
                  ) g.secretsSync
                ) == 1
            ) "buckets that share a reader share its one key pair";
            # a store bucket: pulled straight from the store (its endpoint, the public CA), with the bucket's own key, into the store's root;
            # no gateway reader is made for it
            assert lib.assertMsg (
              let
                cjm = lib.findFirst (
                  o: o.kind == "CronJob" && o.metadata.name == "rented-pull-mail"
                ) null g.receiver.objects;
                env =
                  if cjm == null then [ ] else (builtins.head cjm.spec.jobTemplate.spec.template.spec.containers).env;
                val = n: (lib.findFirst (e: e.name == n) { value = null; } env).value;
              in
              cjm != null
              && val "SRC_CA" == "system"
              && val "RCLONE_CONFIG_SRC_ENDPOINT" == "https://s3.example.net"
              && val "RCLONE_CONFIG_SRC_REGION" == "example-1"
              && val "COMPARE" == "size"
              && val "DATASET" == "tank/backups/s3/rented/mail"
            ) "a store bucket gets a direct pull from its store";
            assert lib.assertMsg (lib.any (
              x:
              x.name == "rented-mail-reader"
              && x.source == "rented-mail.yml"
              &&
                x.keys == {
                  access_key = "access_key_id";
                  secret_key = "secret_access_key";
                }
            ) g.secretsSync) "a store bucket's reader comes from its own key file";
            assert lib.assertMsg (lib.all (
              x: !(x.keys ? mail_access_key)
            ) g.secretsSync) "no gateway reader is made for a store bucket";
            assert lib.assertMsg (lib.any (
              h: h.dataset == "tank/backups/s3/rented/mail" && h.mount == "/mnt/s3-backup/rented/mail"
            ) g.host.buckets) "the receiver makes the store bucket's dataset";
            assert lib.assertMsg (lib.any (
              v: v.id == "s3-mail" && v.dir == "/mnt/s3-backup/rented/mail"
            ) g.verifyItems) "the store bucket's copy is verified like every bucket";
            assert lib.assertMsg
              (
                let
                  refused =
                    apps:
                    !(builtins.tryEval (
                      builtins.deepSeq
                        (self.lib.appBackups { inherit lib; } {
                          inherit apps;
                          inherit ((import ./examples/app-backups.nix)) site;
                        }).apps
                        true
                    )).success;
                in
                refused {
                  x = {
                    state = "live";
                    buckets = [
                      {
                        slot = "a";
                        store = "rented";
                        bucket = "x";
                        key = {
                          file = "f";
                          id = "i";
                          secret = "s";
                        };
                      }
                    ];
                  };
                }
                && refused {
                  x = {
                    state = "live";
                    buckets = [
                      {
                        store = "rented";
                        bucket = "x";
                      }
                    ];
                  };
                }
                && refused {
                  x = {
                    state = "live";
                    buckets = [
                      {
                        store = "nowhere";
                        bucket = "x";
                        key = {
                          file = "f";
                          id = "i";
                          secret = "s";
                        };
                      }
                    ];
                  };
                }
                && refused {
                  x = {
                    state = "live";
                    buckets = [
                      {
                        store = "rented";
                        bucket = "x";
                        reader = "y";
                        key = {
                          file = "f";
                          id = "i";
                          secret = "s";
                        };
                      }
                    ];
                  };
                }
              )
              "a bucket with both slot and store, a store bucket without its key or with a shared reader, or an unknown store is refused";
            assert lib.assertMsg (!(g.source.files ? declared-app)) "a declared app generates nothing";
            pkgs.writeText "nixbackup-check-appbackups-lib" "all assertions held\n";

          # The arrival proofs (modules/backups.nix): every unit the nixbackup modules create is a registered backup job, a proof unit, or
          # named here as no backup job; and a declaration without a proof, without a bounding schedule or with an underivable calendar
          # does not evaluate (the negative cases), while a complete one does (the control).
          backup-proofs =
            let
              names = c: builtins.attrNames c.config.systemd.services;
              bare = lib.nixosSystem {
                inherit system;
                modules = [ bareStubs ];
              };
              notJobs = {
                app-backups-layout = "creates the copies' datasets and the stream parents (no data moves)";
                "app-backups-seed@" = "one-off seed of a bucket copy from local trees; its pull is the job";
                nixbackup-autobootstrap = "seeds missing znapzend destinations for the jobs that own them";
                nixbackup-destinations = "re-asserts receive-destination properties";
                nixbackup-monitor = "the monitor itself (reads the stamps)";
                nixbackup-s3-pull-layout = "converges the parent ZFS datasets of s3Pull (no data moves)";
                nixbackup-offsite-backup-check = "monthly check of the offsiteBackup store; its stamp is its verdict (no data moves)";
                nixbackup-snapper-backup-reapply = "re-applies snapper's configuration";
                nixbackup-local-snapshots = "snapshots in place on the source; the copy is btrbkPull's job";
              };
              # the existing kinds, registered in the next step of the rule (their proofs exist per module today)
              pending = {
                btrbk-nixbackup = "btrbkPush: no user in the fleet (the last one left btrfs); its proof (the target's newest received snapshot, read over ssh) comes with its next user";
              };
              unregistered =
                h:
                let
                  reg = map (e: e.unit) (lib.attrValues h.config.nixbackup.backups);
                in
                lib.filter (
                  u: !(lib.elem u reg) && !(lib.hasPrefix "backup-proof-" u) && !(notJobs ? ${u}) && !(pending ? ${u})
                ) (lib.subtractLists (names bare) (names h));
              withStray = lib.nixosSystem {
                inherit system;
                modules = lib.attrValues self.nixosModules ++ [
                  ./modules/snapper-backup.nix
                  ./examples/host/configuration.nix
                  { systemd.services.nixbackup-stray.script = "true"; }
                ];
              };
              evaluates =
                m:
                (builtins.tryEval (
                  builtins.seq (builtins.unsafeDiscardStringContext
                    (lib.nixosSystem {
                      inherit system;
                      modules = [
                        self.nixosModules.zvolPush
                        bareStubs
                        m
                      ];
                    }).config.system.build.toplevel.drvPath
                  ) true
                )).success;
              proof = pkgs.writeShellScript "proof" "true";
              job = extra: {
                systemd.services.j = {
                  script = "true";
                }
                // extra;
              };
            in
            assert
              unregistered host == [ ]
              || throw "backup-proofs: units of the nixbackup modules that are not registered in nixbackup.backups: ${toString (unregistered host)}";
            assert
              unregistered withStray == [ "nixbackup-stray" ]
              || throw "backup-proofs: an unregistered unit went unnoticed";
            assert
              host.config.systemd.services.zvol-push-notes-db.unitConfig.OnSuccess
              == [ "backup-proof-zvol-push-notes-db.service" ];
            assert host.config.nixbackup.monitor.targets.proof-zvol-push-notes-db.maxAgeHours == 24; # the period of a daily timer
            assert host.config.nixbackup.monitor.targets.proof-zvol-push-notes-db.runtimeDefaultSeconds == 300; # runMinutes until measured
            assert evaluates (
              job { startAt = "*-*-* 02:00:00 Europe/Zurich"; }
              // {
                nixbackup.backups.j = {
                  unit = "j";
                  inherit proof;
                  runMinutes = 1;
                };
              }
            );
            assert
              !evaluates (
                job { startAt = "daily"; }
                // {
                  nixbackup.backups.j = {
                    unit = "j";
                    runMinutes = 1;
                  };
                }
              );
            assert
              !evaluates (
                job { }
                // {
                  nixbackup.backups.j = {
                    unit = "j";
                    inherit proof;
                    runMinutes = 1;
                  };
                }
              );
            assert evaluates (
              job { startAt = "*-*-01 02:00:00"; }
              // {
                nixbackup.backups.j = {
                  unit = "j";
                  inherit proof;
                  runMinutes = 1;
                };
              }
            );
            assert
              !evaluates (
                job { startAt = "quarterly"; }
                // {
                  nixbackup.backups.j = {
                    unit = "j";
                    inherit proof;
                    runMinutes = 1;
                  };
                }
              );
            assert evaluates (
              job { }
              // {
                nixbackup.backups.j = {
                  unit = "j";
                  inherit proof;
                  runMinutes = 1;
                  schedule = "daily";
                  boundBy = "the arrival of a set";
                };
              }
            );
            # a continuous job: no timer of its own, the proof unit's timer every `every` seconds, no OnSuccess
            assert (
              let
                c =
                  (lib.nixosSystem {
                    inherit system;
                    modules = [
                      self.nixosModules.backups
                      bareStubs
                      (
                        job { }
                        // {
                          nixbackup.backups.j = {
                            unit = "j";
                            inherit proof;
                            runMinutes = 1;
                            every = 3600;
                          };
                        }
                      )
                    ];
                  }).config;
              in
              c.systemd.timers.backup-proof-j.timerConfig.OnUnitActiveSec == "3600"
              && !(c.systemd.services.j.unitConfig ? OnSuccess)
              && c.systemd.services.backup-proof-j.serviceConfig.SuccessExitStatus == "1"
            );
            pkgs.writeText "nixbackup-backup-proofs" "ok";

          destinations-enforce-invariants = assertScript "destinations" units.nixbackup-destinations.script [
            {
              name = "pins canmount=noauto";
              test = ''grep -q "zfs set canmount=noauto" ./script.sh'';
              why = "without it a received dataset auto-mounts on the next import";
            }
            {
              name = "pins readonly=on";
              test = ''grep -q "zfs set readonly=on" ./script.sh'';
              why = "a writable destination invites the write that breaks replication";
            }
            {
              name = "compares against the LOCAL property source";
              test = ''[ "$(grep -c -- "-s local" ./script.sh)" -ge 2 ]'';
              why = "an inherited value satisfies a naive check while losing to a received stream";
            }
            {
              name = "unmounts a destination that is already mounted";
              test = ''grep -qE "zfs unmount|umount" ./script.sh'';
              why = "canmount=noauto only prevents FUTURE mounts; an already-mounted dataset stays mounted";
            }
          ];

          # 3. Freshness must MIN-reduce across datasets. The module's own header
          #    calls this out: a recursive snapshot listing reduced with `tail -1`
          #    is a MAX, and one fresh child then keeps an entire dead subtree
          #    green. That failure is invisible — the dashboard reads healthy — so
          #    it is exactly the regression worth pinning in CI.
          monitor-min-reduces-freshness = assertScript "monitor" units.nixbackup-monitor.script [
            {
              # The `-ge 1` half is not redundant. Comparing two counts alone
              # passes when both are zero, so a rewrite that renamed the listing
              # entirely would satisfy the equality and prove nothing.
              name = "every snapshot listing is depth-limited (and there is at least one)";
              test = ''
                total=$(grep -c "zfs list -t snapshot" ./script.sh)
                scoped=$(grep "zfs list -t snapshot" ./script.sh | grep -c -- "-d 1")
                [ "$total" -ge 1 ] && [ "$total" = "$scoped" ]'';
              why = "a recursive listing turns per-dataset freshness into a pool-wide MAX";
            }
            {
              name = "reduces across datasets by taking the OLDEST";
              test = ''grep -q -- '-lt "$oldest"' ./script.sh'';
              why = "reducing by newest lets one fresh child mask a dead subtree";
            }
            {
              # The example host sets pushUrlSuffix = "/external", so this
              # pins ORDER, not just presence: key, then suffix, then the
              # query string.
              name = "composes the push URL as <base>/<key><suffix>?<query>";
              test = ''grep -q -- '"\$PUSHURL/\$key\$PUSHSUFFIX?success=' ./script.sh'';
              why = "an endpoint whose push path continues past the key (…/<key>/external) is unreachable if the key is always last, and a suffix landing after the query string would be sent as part of the error text instead";
            }
            {
              name = "carries the caller's own pushUrlSuffix through verbatim";
              test = ''grep -qE "^PUSHSUFFIX='?/external'?$" ./script.sh'';
              why = "substituting a baked-in default here would silently push every verdict at the wrong URL, which fails the same way an unreachable endpoint does -- as silence";
            }
            {
              # Both call sites: the zfs-dynamic deadline and the
              # journalCheck log-scan window.
              name = "passes the cadence weekday list as ONE quoted argument, with zero-padded HH MM";
              test = ''
                calls=$(grep -cF -- "=\$(expected_run_epoch " ./script.sh)
                wellformed=$(grep -cF -- "=\$(expected_run_epoch '1 2 3 4 5' 03 00)" ./script.sh)
                [ "$calls" -ge 2 ] && [ "$calls" = "$wellformed" ]'';
              why = "unquoted, the weekday list word-splits and the function reads dows=1 hh=2 mm=3 -- a cadence nobody configured, silently, and a target that died on Tuesday still reports green";
            }
          ];

          # 3a. Destination membership is a lifecycle signal, not freshness.
          #     A source disappearing while its replica is retained must name
          #     that exact destination as an actionable failure. Once the
          #     operator explicitly classifies a historical replica, it must
          #     neither fail membership nor drag active freshness backwards.
          monitor-dynamic-classifies-destination-only-replicas =
            pkgs.runCommand "nixbackup-check-monitor-destination-only"
              {
                script = units.nixbackup-monitor.script;
                passAsFile = [ "script" ];
              }
              ''
                cp "$scriptPath" ./script.sh
                sed -n '/ZFS_DYNAMIC_SCAN_BEGIN/,/ZFS_DYNAMIC_SCAN_END/p' ./script.sh > ./dynamic-scan.sh
                [ -s ./dynamic-scan.sh ] || {
                  echo "FAIL — could not extract the zfs-dynamic scan" >&2
                  exit 1
                }

                mkdir ./mockbin
                cat > ./mockbin/zfs <<'MOCK_ZFS'
                #!${pkgs.bash}/bin/bash
                case "$*" in
                  "get -s local -Ho name,value org.nixbackup:enabled -r -t filesystem,volume example-hot")
                    printf '%s\n' 'example-hot/data on'
                    ;;
                  "get -Ho name,value org.nixbackup:destination example-hot/data")
                    printf '%s\t%s\n' example-hot/data example-cold/backups/data
                    ;;
                  "list -H -o name -r -t filesystem,volume example-hot/data")
                    printf '%s\n' 'example-hot/data' 'example-hot/data/live'
                    ;;
                  "list -H -o name -r -t filesystem,volume example-cold/backups/data")
                    printf '%s\n' \
                      'example-cold/backups/data' \
                      'example-cold/backups/data/live' \
                      'example-cold/backups/data/orphan' \
                      'example-cold/backups/data/retained'
                    ;;
                  "list -t snapshot -H -o name,creation -p -d 1 example-cold/backups/data/live")
                    printf '%s\t%s\n' example-cold/backups/data/live@a 100 example-cold/backups/data/live@b 200
                    ;;
                  *)
                    printf 'unexpected mock zfs call: %s\n' "$*" >&2
                    exit 90
                    ;;
                esac
                MOCK_ZFS
                chmod +x ./mockbin/zfs

                export PATH="$PWD/mockbin:${
                  lib.makeBinPath [
                    pkgs.coreutils
                    pkgs.gawk
                    pkgs.gnused
                  ]
                }"
                fail=""
                oldest=""
                . ./dynamic-scan.sh

                if [ "$oldest" = 200 ]; then
                  echo "ok   — freshness comes only from the current source-derived leaf"
                else
                  echo "FAIL — active freshness was $oldest, wanted 200" >&2
                  exit 1
                fi

                want=' example-cold/backups/data/orphan(destination-only)'
                if [ "$fail" = "$want" ]; then
                  echo "ok   — unknown destination-only replica is named; retained replica is accepted"
                else
                  echo "FAIL — structural finding was '$fail', wanted '$want'" >&2
                  exit 1
                fi

                # declared plans: the pool is not searched and no property is read; a declared source that is gone is named
                sed -i 's|^\( *\)declare -A ZDECLARED=()$|\1declare -A ZDECLARED=([example-hot/data]=example-cold/backups/data [example-hot/gone]=example-cold/backups/gone)|' dynamic-scan.sh
                sed -i 's|^  "get .*|  "get "*)\n    echo "a property was read for declared plans: $*" >\&2; exit 90 ;;\n  "unused")|' mockbin/zfs
                sed -i 's|"list -H -o name -r -t filesystem,volume example-hot/data")|"list -H -o name -r -t filesystem,volume example-hot/data example-hot/gone")|' mockbin/zfs
                sed -i 's|"list -H -o name -r -t filesystem,volume example-cold/backups/data")|"list -H -o name -r -t filesystem,volume example-cold/backups/data example-cold/backups/gone")|' mockbin/zfs
                fail=""
                oldest=""
                . ./dynamic-scan.sh
                [ "$oldest" = 200 ] && [ "$fail" = ' example-cold/backups/data/orphan(destination-only) example-hot/gone(missing-source)' ] || {
                  echo "FAIL — declared plans: oldest=$oldest findings '$fail'" >&2
                  exit 1
                }
                echo "ok   — declared plans are read without a search"
                [ "$ZLOOKED" = 2 ] || { echo "FAIL — looked at $ZLOOKED datasets, wanted 2" >&2; exit 1; }

                sed -i 's|^\( *\)declare -A ZDECLARED=(.*)$|\1declare -A ZDECLARED=([example-hot/nothing]=example-cold/backups/nothing)|' dynamic-scan.sh
                fail=""
                oldest=""
                . ./dynamic-scan.sh
                case "$ZLOOKED:$fail" in
                  0:*looked-at-no-dataset*) echo "ok   — declared plans with no dataset to look at are a finding" ;;
                  *) echo "FAIL — nothing to look at: looked=$ZLOOKED findings '$fail'" >&2; exit 1 ;;
                esac

                echo "destination-only lifecycle is classified correctly" > $out
              '';

          # `zfs get -r` walks every snapshot unless a type is named (`zfs list -r` too, on a pool with listsnapshots=on):
          # minutes on a large pool, during which writers wait. No unit does that: every `zfs get` or `zfs list` with -r or -d,
          # alone or among other letters, names its types with -t. Read: the scripts of ALL units the modules add.
          # A command line that names script files (ExecStart = "bash .../x.sh %i") has those files read too.
          # Not seen: a command whose program or verb comes from a variable ($ZFS, zfs "$verb"), and a file that a script calls or sources.
          recursive-reads-do-not-walk-snapshots =
            let
              bare = lib.nixosSystem {
                inherit system;
                modules = [ bareStubs ];
              };
              scriptsOf =
                u:
                [
                  (u.script or "")
                  (u.preStart or "")
                  (u.postStart or "")
                  (u.preStop or "")
                  (u.postStop or "")
                ]
                ++ map (e: e.text or "") (
                  lib.concatMap (n: lib.toList (u.serviceConfig.${n} or [ ])) [
                    "ExecStartPre"
                    "ExecStart"
                    "ExecStartPost"
                    "ExecStop"
                  ]
                );
              # the command lines written as strings; the files they name are read in the build
              linesOf =
                u:
                lib.filter lib.isString (
                  lib.concatMap (n: lib.toList (u.serviceConfig.${n} or [ ])) [
                    "ExecStartPre"
                    "ExecStart"
                    "ExecStartPost"
                    "ExecStop"
                  ]
                );
              names = c: builtins.attrNames c.config.systemd.services;
              added = lib.subtractLists (names bare) (names host);
              # joins continued lines, then cuts every command at its first unquoted ; | & or )
              scanner = pkgs.writeText "recursive-reads.awk" ''
                { line = line $0; if (sub(/\\$/, " ", line)) next }
                line ~ /^[ \t]*#/ { line = ""; next }
                {
                  rest = line; line = ""
                  while (match(rest, /zfs[ \t]+(get|list)/)) {
                    rest = substr(rest, RSTART); quote = ""
                    for (i = 1; i <= length(rest); i++) {
                      c = substr(rest, i, 1)
                      if (quote != "") { if (c == quote) quote = "" }
                      else if (c == "\"" || c == sprintf("%c", 39)) quote = c
                      else if (c == ";" || c == "|" || c == "&" || c == ")") break
                    }
                    command = substr(rest, 1, i - 1)
                    if (command ~ /[ \t]-[A-Za-z]*[rd][A-Za-z]*($|[^A-Za-z_-])/) {
                      reads++
                      if (command !~ /[ \t]-[A-Za-z]*t[ \t]/) { bad++; print "without a type: " command }
                    }
                    rest = substr(rest, 4)
                  }
                }
                END { print "recursive reads: " reads + 0; exit (bad > 0 || reads == 0) }
              '';
            in
            pkgs.runCommand "nixbackup-check-recursive-reads"
              {
                scripts = lib.concatStringsSep "\n" (lib.concatMap (n: scriptsOf units.${n}) added);
                commandLines = lib.concatStringsSep "\n" (lib.concatMap (n: linesOf units.${n}) added);
                passAsFile = [
                  "scripts"
                  "commandLines"
                ];
                nativeBuildInputs = [ pkgs.gawk ];
              }
              ''
                # one example per spelling; the scanner must refuse each
                refused() {
                  cat > example
                  if awk -f ${scanner} example > /dev/null; then
                    echo "FAIL — not refused:" >&2; cat example >&2; exit 1
                  fi
                }
                echo 'zfs list -r tank' | refused
                echo 'zfs list -rH -o name tank' | refused
                echo 'zfs list -Hr -o name tank' | refused
                echo 'zfs list -H -d 3 tank' | refused
                printf 'zfs list -H -o name \\\n  -r tank\n' | refused
                echo 'ssh box "zfs list -r" tank' | refused
                echo 'zfs get -o "a;b" -r all tank' | refused
                echo 'zfs get -o "a|b" -r all tank' | refused
                echo 'zfs list -r -t filesystem tank; zfs list -r other' | refused
                printf '%s\n' 'zfs list -H -o name -r -t filesystem,volume tank | sort -r' \
                  'zfs list -H -o name tank | sort -rn' '[ "$(zfs get -H -o value type "$ds")" = "volume" ]' > good
                awk -f ${scanner} good

                # the text files that command lines name
                named() {
                  set -f
                  for w in $(cat "$1"); do
                    w=$(printf '%s' "$w" | sed "s/^[-+@!:]*//; s/[\"']//g")
                    case $w in /*) if [ -f "$w" ] && grep -Iq . "$w"; then cat "$w"; echo; fi ;; esac
                  done
                  set +f
                }
                echo 'zfs list -r tank' > called.sh
                echo "-/bin/sh $PWD/called.sh %i" > line
                named line > found
                if awk -f ${scanner} found > /dev/null; then echo "FAIL — a script named by a command line was not read" >&2; exit 1; fi

                named "$commandLinesPath" > called
                grep -q 'seed $b: ready' called || { echo "FAIL — the seed script of app-receiver was not read" >&2; exit 1; }
                grep -qF "$(sed -n 3p ${./scripts/app-backups/verify.sh})" called || { echo "FAIL — verify.sh of app-receiver was not read" >&2; exit 1; }

                cat "$scriptsPath" called > all
                awk -f ${scanner} all | tee $out
              '';

          # 3a2. A source leaf whose destination dataset does not exist (a dataset made since the last bootstrap run) must become a
          #      FINDING ("missing-on-dest", "no-snapshot"), never an abort: the unit script runs under `set -e` and `pipefail`, so
          #      `e=$(zfs list ... | sort | tail -1)` of a missing dataset used to end the whole monitor silently (exit 1, nothing logged),
          #      and every row after it (znapzend-zfs, znapzend-journal, zpool-scrub ...) stopped reporting for days.
          monitor-dynamic-survives-a-source-without-a-destination =
            pkgs.runCommand "nixbackup-check-monitor-missing-destination"
              {
                script = units.nixbackup-monitor.script;
                passAsFile = [ "script" ];
              }
              ''
                cp "$scriptPath" ./script.sh
                sed -n '/ZFS_DYNAMIC_SCAN_BEGIN/,/ZFS_DYNAMIC_SCAN_END/p' ./script.sh > ./dynamic-scan.sh
                [ -s ./dynamic-scan.sh ] || {
                  echo "FAIL — could not extract the zfs-dynamic scan" >&2
                  exit 1
                }

                mkdir ./mockbin
                cat > ./mockbin/zfs <<'MOCK_ZFS'
                #!${pkgs.bash}/bin/bash
                case "$*" in
                  "get -s local -Ho name,value org.nixbackup:enabled -r -t filesystem,volume example-hot")
                    printf '%s\n' 'example-hot/data on'
                    ;;
                  "get -Ho name,value org.nixbackup:destination example-hot/data")
                    printf '%s\t%s\n' example-hot/data example-cold/backups/data
                    ;;
                  "list -H -o name -r -t filesystem,volume example-hot/data")
                    printf '%s\n' 'example-hot/data' 'example-hot/data/live' 'example-hot/data/new'
                    ;;
                  "list -H -o name -r -t filesystem,volume example-cold/backups/data")
                    printf '%s\n' 'example-cold/backups/data' 'example-cold/backups/data/live'
                    ;;
                  "list -t snapshot -H -o name,creation -p -d 1 example-cold/backups/data/live")
                    printf '%s\t%s\n' example-cold/backups/data/live@a 100 example-cold/backups/data/live@b 200
                    ;;
                  *)
                    # a dataset that does not exist: zfs says so on stderr and exits 1
                    echo "cannot open '$*': dataset does not exist" >&2
                    exit 1
                    ;;
                esac
                MOCK_ZFS
                chmod +x ./mockbin/zfs

                export PATH="$PWD/mockbin:${
                  lib.makeBinPath [
                    pkgs.coreutils
                    pkgs.gawk
                  ]
                }"
                # exactly the shell options of the real unit script
                set -e
                set -uo pipefail
                fail=""
                oldest=""
                . ./dynamic-scan.sh

                case "$fail" in
                  *"example-cold/backups/data/new(missing-on-dest)"*"example-cold/backups/data/new(no-snapshot)"*)
                    echo "ok   — a source without a destination is named, the scan goes on"
                    ;;
                  *)
                    echo "FAIL — findings were '$fail'" >&2
                    exit 1
                    ;;
                esac
                [ "$oldest" = 200 ] || { echo "FAIL — freshness was '$oldest', wanted 200" >&2; exit 1; }

                echo "a missing destination is a finding, not an abort" > $out
              '';

          # 3a3. The isolation itself, EXECUTED: the whole generated unit script, with the push and the one command that can fail replaced by
          #      mocks, on two stampfile rows of which the FIRST aborts (an unguarded failing command under errexit). The abort must be
          #      published for that row ("evaluation aborted"), the SECOND row must still be evaluated and published, the script must
          #      end 0, and it must also end 0 when the push endpoint is unreachable (errexit must not reach the abort handler).
          # A proof row (nixbackup.backups) EXECUTED: a missing stamp is pending (healthy, with the reason) within one limit of the
          # registration and a failure after it; the limit is the period plus the MEASURED run time (the runtime file) and only falls
          # back to the declared value without one.
          # A proof unit EXECUTED (systemctl mocked, the state and textfile directories moved into the build): a passing proof writes
          # the time of the pass and the limit (period + declared run until measured), no failure; a failing one writes the time of
          # the failure, keeps the time of the last pass and fails the unit. The job's timestamps are real ones of a oneshot whose
          # first command is its main one (its start stamped before the run's InactiveExit): it must be proven, and a run whose main
          # process exited before the run began (ExecCondition stopped it) must be skipped.
          backup-proof-readings =
            let
              mini = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.backups
                  bareStubs
                  {
                    nixbackup.textfileDir = "/tmp/nbr-textfile";
                    systemd.services.j = {
                      script = "true";
                      startAt = "*-*-* 02:00:00";
                    };
                    nixbackup.backups.j = {
                      unit = "j";
                      runMinutes = 5;
                      proof = pkgs.writeShellScript "proof" "[ -e /tmp/nbr-ok ]";
                    };
                  }
                ];
              };
            in
            pkgs.runCommand "nixbackup-check-backup-proof-readings"
              (
                let
                  sc = mini.config.systemd.services.backup-proof-j.serviceConfig;
                in
                {
                  cond = lib.removePrefix "+" sc.ExecCondition;
                  run = sc.ExecStart;
                  post = lib.removePrefix "+" sc.ExecStopPost;
                }
              )
              ''
                mkdir -p bin /tmp/nbr-textfile /tmp/nbr-state
                # the job's properties as systemd reports them after a oneshot whose first command is its main one: the main
                # process's start is stamped at the fork, 869 us BEFORE the run's InactiveExit; it exits 10 s later. MAIN_EXIT overrides the exit
                printf '#!/bin/sh\ncase "$3" in ConditionResult) echo yes ;; InactiveExitTimestampMonotonic) echo 112188313518 ;; ExecMainStartTimestampMonotonic) echo 112188312649 ;; ExecMainExitTimestampMonotonic) echo "''${MAIN_EXIT:-112198480000}" ;; InactiveExitTimestamp) date -d "-1 minute" ;; esac\n' > bin/systemctl
                chmod +x bin/systemctl
                for x in cond run post; do sed -e 's|/var/lib/nixbackup/proofs|/tmp/nbr-state|g' -e 's|/run/nixbackup-proof-|/tmp/nbr-state/start-|g' "''${!x}" > $x.sh; done
                unit() { bash cond.sh || return 0; if bash run.sh; then SERVICE_RESULT=success bash post.sh; return 0; else SERVICE_RESULT=exit-code bash post.sh; return 1; fi; }
                export PATH="$PWD/bin:${
                  lib.makeBinPath [
                    pkgs.coreutils
                    pkgs.bash
                    pkgs.gnused
                    pkgs.gnugrep
                  ]
                }"
                f=/tmp/nbr-textfile/nixbackup-proof-j.prom
                touch /tmp/nbr-ok
                unit > out.txt 2>&1 || { echo "FAIL — a passing proof failed"; cat out.txt; exit 1; }
                if grep -q '^corbet_backup_proof_last_failure' $f; then echo "FAIL — a failure without one"; cat $f; exit 1; fi
                grep -q '^corbet_backup_proof_deadline_seconds{backup="j",unit="j"} 864[0-9][0-9]$' $f || { echo "FAIL — the limit is not period + measured run"; cat $f; exit 1; }
                last=$(sed -n 's/^corbet_backup_proof_last_success_timestamp_seconds{backup="j",unit="j"} //p' $f)
                [ -n "$last" ] || { echo "FAIL — no last success"; cat $f; exit 1; }
                rm /tmp/nbr-ok
                if unit > out.txt 2>&1; then echo "FAIL — a failing proof passed"; exit 1; fi
                grep -q '^corbet_backup_proof_last_failure_timestamp_seconds{backup="j",unit="j"} [0-9]*$' $f || { echo "FAIL — no last failure"; cat $f; exit 1; }
                grep -q "^corbet_backup_proof_last_success_timestamp_seconds{backup=\"j\",unit=\"j\"} $last$" $f || { echo "FAIL — the last pass was not kept"; cat $f; exit 1; }
                # a run that ExecCondition stopped: the main process values are the previous run's, its exit lies before this run began
                touch /tmp/nbr-ok
                if MAIN_EXIT=112100000000 bash cond.sh > out.txt 2>&1; then echo "FAIL — a run without its main process was proven"; exit 1; fi
                grep -q 'did not run its main process' out.txt || { echo "FAIL — the skip does not say why"; cat out.txt; exit 1; }
                echo "a pass writes its time and the limit; a failure writes its time and keeps the last pass; a main process stamped before the run's start is this run's; a run without one is skipped" > $out
              '';

          monitor-proof-row-pending-and-measured-limit =
            let
              mini = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.monitor
                  bareStubs
                  {
                    nixbackup.monitor = {
                      enable = true;
                      pushUrl = "https://status.invalid/api";
                      targets.proof-j = {
                        kind = "stampfile";
                        maxAgeHours = 24;
                        paths = [ "/tmp/nbp-stamp" ];
                        runtimeFile = "/tmp/nbp-runtime";
                        runtimeDefaultSeconds = 300;
                        pendingSince = "/tmp/nbp-registered";
                      };
                    };
                  }
                ];
              };
            in
            pkgs.runCommand "nixbackup-check-monitor-proof-row"
              {
                script = mini.config.systemd.services.nixbackup-monitor.script;
                passAsFile = [ "script" ];
              }
              ''
                echo 'mockcurl() { echo "$*" >> "$PUSHLOG"; return 0; }' > ./prelude.sh
                sed -e 's|curl -sf -g|mockcurl|' "$scriptPath" > ./body.sh
                cat ./prelude.sh ./body.sh > ./run.sh
                export PATH="${
                  lib.makeBinPath [
                    pkgs.coreutils
                    pkgs.gnused
                    pkgs.gnugrep
                    pkgs.gawk
                    pkgs.bash
                  ]
                }"
                export PUSHLOG=$PWD/push.log
                row() { : > push.log; bash ./run.sh > out.txt 2> err.txt || { cat err.txt; exit 1; }; cat push.log; }
                rm -f /tmp/nbp-stamp /tmp/nbp-runtime
                touch -d "-2 hours" /tmp/nbp-registered
                row | grep -q 'proof-j.*success=true.*pending' || { echo "FAIL — a fresh registration without a stamp is not pending"; cat push.log; exit 1; }
                # no run measured yet: the missing runtime file means the declared default, silently (no shell error in the log)
                if grep -q . err.txt; then echo "FAIL — the row printed an error with no runtime file yet"; cat err.txt; exit 1; fi
                grep -qF 'no stamp yet (nbp-stamp),' out.txt || { echo "FAIL — the pending row does not name the stamp cleanly"; cat out.txt; exit 1; }
                touch -d "-25 hours" /tmp/nbp-registered
                row | grep -q 'proof-j.*success=false' || { echo "FAIL — a registration older than one limit without a stamp is not red"; cat push.log; exit 1; }
                date -d "-24 hours -2 minutes" +%s > /tmp/nbp-stamp
                row | grep -q 'proof-j.*success=true' || { echo "FAIL — 24 h 2 min is within 24 h + the declared 5 min"; cat push.log; exit 1; }
                echo 60 > /tmp/nbp-runtime
                row | grep -q 'proof-j.*success=false' || { echo "FAIL — 24 h 2 min exceeds 24 h + the measured 60 s"; cat push.log; exit 1; }
                echo "pending within the first limit, red after it; the limit is the period plus the measured run" > $out
              '';

          monitor-one-rows-abort-is-isolated =
            let
              mini = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.monitor
                  bareStubs
                  {
                    nixbackup.monitor = {
                      enable = true;
                      pushUrl = "https://status.invalid/api";
                      targets = {
                        aaa-aborts = {
                          kind = "stampfile";
                          maxAgeHours = 1;
                          paths = [ "/tmp/nbm-abort" ];
                        };
                        bbb-fine = {
                          kind = "stampfile";
                          maxAgeHours = 1;
                          paths = [ "/tmp/nbm-fine" ];
                        };
                      };
                    };
                  }
                ];
              };
            in
            pkgs.runCommand "nixbackup-check-monitor-row-isolation"
              {
                script = mini.config.systemd.services.nixbackup-monitor.script;
                passAsFile = [ "script" ];
              }
              ''
                # the stamp files: the first one makes the mocked tr fail
                echo ABORT > /tmp/nbm-abort
                date +%s > /tmp/nbm-fine

                # prelude: mocks the script calls by their real names (the script puts its own tool directory first on PATH, so the
                # calls are rewritten below instead of shadowed)
                cat > ./prelude.sh <<'PRELUDE'
                mockcurl() { echo "$*" >> "$PUSHLOG"; [ "$PUSH_MODE" = down ] && return 22; return 0; }
                mocktr() { local in; in=$(cat); case "$in" in *ABORT*) return 1 ;; esac; printf '%s' "$in" | tr "$@"; }
                PRELUDE
                sed -e 's|curl -sf -g|mockcurl|' -e "s|tr -dc '0-9'|mocktr -dc '0-9'|" "$scriptPath" > ./body.sh
                cat ./prelude.sh ./body.sh > ./run.sh

                export PATH="${
                  lib.makeBinPath [
                    pkgs.coreutils
                    pkgs.gnused
                    pkgs.gnugrep
                    pkgs.gawk
                    pkgs.bash
                  ]
                }"
                export PUSHLOG=$PWD/push.log PUSH_MODE=up
                bash ./run.sh > out.txt 2> err.txt || { echo "FAIL — the script ended non-zero although a row aborted"; cat err.txt; exit 1; }
                grep -q 'aaa-aborts.*success=false.*evaluation%20aborted' push.log || { echo "FAIL — the abort of the first row was not published"; cat push.log; exit 1; }
                grep -q 'bbb-fine.*success=true' push.log || { echo "FAIL — the row after the aborted one was not published"; cat push.log; exit 1; }
                echo "ok   — an aborted row is published as such and the next row still runs"

                : > push.log
                export PUSH_MODE=down
                bash ./run.sh > out.txt 2> err.txt || { echo "FAIL — the script ended non-zero when the push endpoint is unreachable"; cat err.txt; exit 1; }
                echo "ok   — an unreachable endpoint does not end the script"

                echo "row isolation holds" > $out
              '';

          # 3a4. The journal row judges the LAST RUN of the unit, EXECUTED: the whole generated unit script with `systemctl` and `journalctl`
          #      mocked; an error in an OLDER invocation followed by a clean LATEST one is green, an error in the latest invocation is red,
          #      and a unit without any invocation falls back to the cadence window.
          monitor-journal-row-judges-the-last-run =
            let
              mini = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.monitor
                  bareStubs
                  {
                    nixbackup.monitor = {
                      enable = true;
                      pushUrl = "https://status.invalid/api";
                      journalChecks.jrow = {
                        unit = "fake.service";
                        patterns = [ "cannot send" ];
                        since = {
                          weekdays = [
                            "Mon"
                            "Tue"
                            "Wed"
                            "Thu"
                            "Fri"
                            "Sat"
                            "Sun"
                          ];
                          atHour = 1;
                          atMinute = 0;
                          slackHours = 7;
                        };
                      };
                    };
                  }
                ];
              };
            in
            pkgs.runCommand "nixbackup-check-monitor-journal-last-run"
              {
                script = mini.config.systemd.services.nixbackup-monitor.script;
                passAsFile = [ "script" ];
              }
              ''
                cat > ./prelude.sh <<'PRELUDE'
                mockcurl() { echo "$*" >> "$PUSHLOG"; return 0; }
                mocksystemctl() {
                  case "$*" in
                    *InvocationID*) [ -n "$INV_LATEST" ] && echo "$INV_LATEST" ;;
                    *ActiveState*) echo "''${UNIT_STATE:-inactive}" ;;
                  esac
                  return 0
                }
                mockjournalctl() {
                  case "$*" in
                    *_SYSTEMD_INVOCATION_ID=OLD*) echo "Oct 28 03:11:11 host-a fake[1]: cannot send tank/x" ;;
                    *_SYSTEMD_INVOCATION_ID=NEW*) echo "Oct 28 04:37:00 host-a fake[2]: done with backupset tank/x" ;;
                    *_SYSTEMD_INVOCATION_ID=BAD*) echo "Oct 28 04:37:00 host-a fake[2]: cannot send tank/y" ;;
                    *_SYSTEMD_INVOCATION_ID=KILLED*) echo "Oct 28 04:39:00 host-a fake[3]: working" ; echo "Oct 28 04:40:00 host-a systemd[1]: fake.service: Failed to start: cannot send (timeout)" ;;
                    *--since*) echo "Oct 28 03:11:11 host-a fake[1]: cannot send tank/window" ;;
                  esac
                }
                PRELUDE
                sed -e 's|curl -sf -g|mockcurl|' -e 's|systemctl show|mocksystemctl show|' -e 's|journalctl -u|mockjournalctl -u|' -e 's|journalctl --no-pager|mockjournalctl --no-pager|' "$scriptPath" > ./body.sh
                cat ./prelude.sh ./body.sh > ./run.sh
                export PATH="${
                  lib.makeBinPath [
                    pkgs.coreutils
                    pkgs.gnused
                    pkgs.gnugrep
                    pkgs.gawk
                    pkgs.bash
                  ]
                }"
                export PUSHLOG=$PWD/push.log

                run() { : > push.log; INV_LATEST="$1" bash ./run.sh > out.txt 2> err.txt || { echo "FAIL — script rc != 0"; cat err.txt; exit 1; }; }

                run NEW   # the older invocation (OLD) had an error, the latest is clean
                grep -q 'jrow.*success=true' push.log || { echo "FAIL — a clean latest run must be green"; cat push.log; exit 1; }
                echo "ok   — an error in an older run, then a clean latest run: green"

                run BAD   # the latest invocation has the error
                grep -q 'jrow.*success=false.*cannot%20send' push.log || { echo "FAIL — an error in the latest run must be red"; cat push.log; exit 1; }
                echo "ok   — an error in the latest run: red"

                # lines about the unit written by PID 1 carry only INVOCATION_ID: the mock returns them for the OR query as well
                run KILLED
                grep -q 'jrow.*success=false' push.log || { echo "FAIL — an error line of the latest run must be red"; cat push.log; exit 1; }
                echo "ok   — a killed run (PID 1 lines) is red"

                # a run still in progress: clean so far publishes nothing; errors so far are red
                : > push.log; UNIT_STATE=activating INV_LATEST=NEW bash ./run.sh > out.txt 2> err.txt || { echo "FAIL — rc"; exit 1; }
                if grep -q 'jrow' push.log; then echo "FAIL — a clean partial log of a running unit must not publish"; cat push.log; exit 1; fi
                : > push.log; UNIT_STATE=activating INV_LATEST=BAD bash ./run.sh > out.txt 2> err.txt || { echo "FAIL — rc"; exit 1; }
                grep -q 'jrow.*success=false' push.log || { echo "FAIL — errors so far of a running unit must be red"; cat push.log; exit 1; }
                echo "ok   — a running unit: clean so far publishes nothing, errors are red"

                run ""    # no invocation known: the cadence window
                grep -q 'jrow.*success=false.*cannot%20send' push.log || { echo "FAIL — without an invocation the window fallback must apply"; cat push.log; exit 1; }
                echo "ok   — no invocation: the cadence window is used"

                echo "the journal row judges the last run" > $out
              '';

          # 3b. The cadence claim from the module header, EXECUTED rather than
          #     grepped: a weekend evaluation compares against the last expected
          #     WEEKDAY run and never invents a deadline on a day the job does
          #     not run. Assertion 3's grep pins the call site's quoting; this
          #     pins what the function itself computes, so a rewrite of the
          #     date arithmetic that still looks right cannot pass.
          monitor-cadence-resolves-to-the-last-expected-run =
            pkgs.runCommand "nixbackup-check-monitor-cadence"
              {
                script = units.nixbackup-monitor.script;
                passAsFile = [ "script" ];
              }
              ''
                cp "$scriptPath" ./script.sh
                sed -n '/^day_at()/,/^}/p;/^expected_run_epoch()/,/^}/p' ./script.sh > ./helpers.sh
                . ./helpers.sh

                fail=0
                # case <label> <evaluation moment, UTC> <expected run, UTC>
                case_is() {
                  now=$(date -u -d "$2" +%s)
                  got=$(expected_run_epoch '1 2 3 4 5' 03 00)
                  want=$(date -u -d "$3" +%s)
                  if [ "$got" = "$want" ]; then
                    echo "ok   — $1"
                  else
                    echo "FAIL — $1: evaluating at $2 resolved to $(date -u -d "@$got"), wanted $3" >&2
                    fail=1
                  fi
                }

                # Sunday noon: Friday's run, not a phantom Saturday/Sunday one.
                case_is "a weekend evaluation looks back to Friday" \
                  "2015-08-02 12:00:00" "2015-07-31 03:00:00"
                # Wednesday, before today's run is due: Tuesday's, not today's.
                case_is "before the day's run is due, the previous run counts" \
                  "2015-07-29 02:00:00" "2015-07-28 03:00:00"
                # Wednesday, after it is due: today's.
                case_is "after the day's run is due, today's run counts" \
                  "2015-07-29 04:00:00" "2015-07-29 03:00:00"
                # Exactly at the run time: today's (>=, not >).
                case_is "the run minute itself already counts as today's run" \
                  "2015-07-29 03:00:00" "2015-07-29 03:00:00"

                [ "$fail" -eq 0 ] || exit 1
                echo "cadence resolves correctly" > $out
              '';

          # 3c. The journal filter's suppression rule, EXECUTED. A false green is
          #     the worst failure this module can produce -- it reports a broken
          #     backup as a working one -- so the awk is extracted from the
          #     generated script and RUN against fixtures rather than grepped for
          #     shape. A run-level summary names the SOURCE, so no substring rule
          #     can reach it; it may only be dropped when every detail line under
          #     it is an accepted destination, and never when there are none.
          monitor-journal-filter-suppresses-only-accepted-failures =
            pkgs.runCommand "nixbackup-check-monitor-journal-filter"
              {
                script = units.nixbackup-monitor.script;
                passAsFile = [ "script" ];
              }
              ''
                cp "$scriptPath" ./script.sh

                # FIRST, before anything clever: is the generated script even valid shell? The
                # awk program is embedded in a single-quoted shell word, so one apostrophe in an
                # awk COMMENT ends that word and the rest of the program is parsed as shell.
                # Extracting the awk and running it in isolation cannot see this -- the awk stays
                # perfectly valid while the script around it is broken.
                if ${pkgs.bash}/bin/bash -n ./script.sh 2>./shellerr; then
                  echo "ok   — the generated script is valid shell"
                else
                  echo "FAIL — the generated script is not valid shell" >&2
                  cat ./shellerr >&2
                  exit 1
                fi

                sed -n '/JC_FILTER_AWK_BEGIN/,/JC_FILTER_AWK_END/p' ./script.sh > ./filter.awk
                [ -s ./filter.awk ] || { echo "FAIL — could not extract the filter awk from the generated script" >&2; exit 1; }

                export JC_EXCL="pool/backups/example/placeholders"
                export JC_COND="does not exist or is offline"
                fail=0
                expect() {
                  label="$1"; want="$2"; shift 2
                  got=$(printf '%s\n' "$@" | ${pkgs.gawk}/bin/awk -f ./filter.awk | grep -c . || true)
                  if [ "$got" = "$want" ]; then
                    echo "ok   — $label"
                  else
                    echo "FAIL — $label: $got line(s) survived, wanted $want" >&2
                    fail=1
                  fi
                }

                SUM="Aug 14 05:04:55 h znapzend[999]: ERROR: suspending cleanup source dataset pool/thing because 2 send task(s) failed:"
                ACC="Aug 14 05:04:55 h znapzend[999]:  +-->   sub-destination 'pool/backups/example/placeholders/a' does not exist or is offline"
                ACC2="Aug 14 05:04:55 h znapzend[999]:  +-->   sub-destination 'pool/backups/example/placeholders/b' does not exist or is offline"
                REAL="Aug 14 05:04:55 h znapzend[999]:  +-->   sub-destination 'pool/backups/real/dbs' does not exist or is offline"

                expect "an all-accepted, fully-observed group is dropped whole" 0 "$SUM" "$ACC" "$ACC2"
                expect "one unaccepted detail keeps the summary AND that detail" 2 "$SUM" "$ACC" "$REAL"
                expect "a summary with no detail lines is never dropped" 1 "$SUM"
                expect "a standalone failure is untouched" 1 \
                  "Aug 14 05:04:55 h znapzend[777]: cannot receive incremental stream for pool/backups/real/dbs"
                # A later summary closes every open group. Being wrong here costs a summary that
                # could have been suppressed -- a false RED, the safe direction.
                expect "a later summary closes an earlier open group" 3 \
                  "Aug 14 05:04:55 h znapzend[111]: ERROR: suspending cleanup source dataset pool/a because 1 send task(s) failed:" \
                  "Aug 14 05:04:55 h znapzend[222]: ERROR: suspending cleanup source dataset pool/b because 1 send task(s) failed:" \
                  "Aug 14 05:04:55 h znapzend[111]:  +-->   sub-destination 'pool/backups/example/placeholders/a' does not exist or is offline" \
                  "Aug 14 05:04:55 h znapzend[222]:  +-->   sub-destination 'pool/backups/real/steam' does not exist or is offline"

                # ── The three false-green paths an adversarial review found. Each of these
                #    passed the destination-only, count-free version of this filter. ──

                # 1. Accepted DESTINATION, unaccepted CONDITION. This is what a deliberately
                #    absent destination looks like the day it exists and starts failing for real.
                expect "a real failure ON an excluded destination still counts" 1 \
                  "Aug 14 05:04:55 h znapzend[999]:  +-->   cannot receive into 'pool/backups/example/placeholders/a': destination has been modified"

                # 2. Sibling whose name merely starts with the excluded path.
                expect "an excluded path does not silence a longer sibling name" 1 \
                  "Aug 14 05:04:55 h znapzend[999]: cannot send to 'pool/backups/example/placeholdersync/prod': I/O error"

                # 3. journald rate-limiting / rotation / the window's own start can truncate a
                #    burst of details. Only the ones that survived were accepted -- that says
                #    nothing about the ones that did not.
                expect "fewer details than the summary claims keeps the summary" 1 "$SUM" "$ACC"

                # 4. No left edge on a substring search: an excluded "pool/..." also matches
                #    inside "bigpool/...", silencing a different pool entirely.
                expect "an excluded path inside a LONGER pool name is not excluded" 2 \
                  "Aug 14 05:04:55 h znapzend[555]: ERROR: suspending cleanup source dataset pool/vital because 1 send task(s) failed:" \
                  "Aug 14 05:04:55 h znapzend[555]:  +-->   sub-destination 'bigpool/backups/example/placeholders/vital' does not exist or is offline"

                # 5. Co-occurrence: the excluded path appears on the line, but the destination the
                #    line is ABOUT is a different, unexcluded one.
                expect "an excluded path mentioned elsewhere cannot launder another destination" 1 \
                  "Aug 14 05:04:55 h znapzend[555]: while replicating 'pool/backups/example/placeholders', sub-destination 'pool/backups/vital' does not exist or is offline"

                # 6. PID reuse. A group held open to end-of-stream adopts a detail line emitted
                #    hours later by a recycled PID; if the count lines up, it drops on it.
                expect "a group cannot adopt details across intervening output" 2 \
                  "Aug 14 05:04:55 h znapzend[868761]: ERROR: suspending cleanup source dataset pool/vital because 1 send task(s) failed:" \
                  "Aug 14 11:00:00 h znapzend[868761]: done with backupset pool/other in 3 seconds" \
                  "Aug 14 17:41:02 h znapzend[868761]:  +-->   sub-destination 'pool/backups/example/placeholders/az' does not exist or is offline"

                # 7. …nor across nothing but OTHER runs' summaries and details, where no ordinary
                #    line ever appears to close it. Exactly one line survives: the stale summary,
                #    refusing to be satisfied by a later run's detail. The interposed run is
                #    complete and fully accepted, so it is correctly dropped, and the orphaned
                #    detail is an accepted line in its own right.
                expect "a group cannot adopt details across other runs alone" 1 \
                  "Aug 14 05:04:55 h znapzend[868761]: ERROR: suspending cleanup source dataset pool/vital because 1 send task(s) failed:" \
                  "Aug 14 09:00:00 h znapzend[999111]: ERROR: suspending cleanup source dataset pool/other because 1 send task(s) failed:" \
                  "Aug 14 09:00:00 h znapzend[999111]:  +-->   sub-destination 'pool/backups/example/placeholders/a' does not exist or is offline" \
                  "Aug 14 17:41:02 h znapzend[868761]:  +-->   sub-destination 'pool/backups/example/placeholders/c' does not exist or is offline"

                # 8-10. The tokenizer can only see paths that are QUOTED and contain a slash. A
                #       second destination it cannot see must never be read as excluded.
                expect "an apostrophe in prose cannot swallow a following real path" 2 \
                  "Aug 14 05:04:55 h znapzend[868761]: ERROR: suspending cleanup source dataset pool/x because 1 send task(s) failed:" \
                  "Aug 14 05:04:55 h znapzend[868761]:  +--> sub-destination 'pool/backups/example/placeholders/a' does not exist or is offline; the pool's mirror 'pool/backups/vital' does not exist or is offline"

                expect "an UNQUOTED second destination is not read as excluded" 2 \
                  "Aug 14 05:04:55 h znapzend[868761]: ERROR: suspending cleanup source dataset pool/x because 1 send task(s) failed:" \
                  "Aug 14 05:04:55 h znapzend[868761]:  +--> sub-destination 'pool/backups/example/placeholders/a' does not exist or is offline; pool/backups/vital does not exist or is offline"

                expect "a bare pool root alongside an excluded path is not read as excluded" 2 \
                  "Aug 14 05:04:55 h znapzend[868761]: ERROR: suspending cleanup source dataset pool/x because 1 send task(s) failed:" \
                  "Aug 14 05:04:55 h znapzend[868761]:  +--> sub-destination 'pool/backups/example/placeholders/a' does not exist or is offline; 'tank' does not exist or is offline"

                [ "$fail" -eq 0 ] || exit 1
                echo "filter suppresses only accepted failures" > $out
              '';

          # 4. btrbkPush is a MECHANISM, not a policy -- it must carry the
          #    caller's own retention strings through to `services.btrbk`
          #    verbatim, never substitute a baked-in default of its own
          #    (see the README's "Deliberately out of scope").
          btrbkpush-passes-through-caller-policy-verbatim =
            let
              settings = host.config.services.btrbk.instances.nixbackup.settings;
              ok =
                settings.snapshot_preserve == "24h 7d 4w"
                && settings.target_preserve == "14d 8w 12m"
                && settings.incremental == "strict"
                && settings.send_compressed_data == "yes"
                && settings.target_preserve_min == "no";
            in
            if ok then
              pkgs.runCommand "nixbackup-check-btrbkpush" { } "echo ok > $out"
            else
              throw "nixbackup.btrbkPush: expected the example host's own snapshotPreserve/targetPreserve/incremental to reach services.btrbk.instances.nixbackup.settings unchanged, but at least one value was substituted or lost";

          # 5. localSnapshots must wire the CALLER's `retain`, not its own
          #    module default (24) -- the example host sets 48.
          localsnapshots-retain-is-wired =
            assertScript "local-snapshots" units.nixbackup-local-snapshots.script
              [
                {
                  name = "retires past the CALLER's retain count (48), not the module default (24)";
                  test = ''grep -q -- "head -n -48" ./script.sh'';
                  why = "hardcoding the module's own default here would silently ignore every caller's own nixbackup.localSnapshots.retain";
                }
                {
                  name = "snapshots are read-only (-r)";
                  test = ''grep -q -- "btrfs subvolume snapshot -r" ./script.sh'';
                  why = "a writable snapshot can itself be mutated, defeating the point of a fixed replication source";
                }
              ];

          # 6. btrbkPull: the newest RECEIVED snapshot is never a retention
          #    candidate (it is tomorrow's incremental parent), and a
          #    missing shared parent falls back to a full send rather than
          #    failing outright.
          btrbkpull-preserves-newest-and-falls-back-to-full-send =
            assertScript "btrbk-pull" units.nixbackup-btrbk-pull.script
              [
                {
                  name = "never retires the newest received snapshot";
                  test = ''grep -q -- '\[ "\$old" = "\$NEWEST" \] && continue' ./script.sh'';
                  why = "the newest received snapshot is the parent for the NEXT incremental pull; deleting it forces every future pull to a full send";
                }
                {
                  name = "falls back to a full send when no shared parent exists";
                  test = ''grep -q "FULL send" ./script.sh'';
                  why = "without an explicit fallback, a broken parent chain (e.g. the remote's own retention already expired it) would fail the pull outright instead of degrading to a full send";
                }
                {
                  name = "ships compressed extents as-is (--compressed-data)";
                  test = ''[ "$(grep -c -- "--compressed-data" ./script.sh)" -ge 2 ]'';
                  why = "decompressing and recompressing on every pull burns CPU for data that is already compressed on disk";
                }
              ];

          # 7. Required, no-default options actually fail the build when
          #    omitted -- proven in BOTH directions, not just "it evaluates
          #    when you fill in every field".
          btrbkpull-requires-remotehost =
            let
              missing = buildFailsWith self.nixosModules.btrbkPull {
                nixbackup.btrbkPull = {
                  enable = true;
                  remoteSnapshotDir = "/data/snapshots/hot";
                  targetPath = "/mnt/btrfs-backup/example";
                  sshIdentityFile = "/root/.ssh/id_example";
                };
              };
              present = buildFailsWith self.nixosModules.btrbkPull {
                nixbackup.btrbkPull = {
                  enable = true;
                  remoteHost = "203.0.113.5";
                  remoteSnapshotDir = "/data/snapshots/hot";
                  targetPath = "/mnt/btrfs-backup/example";
                  sshIdentityFile = "/root/.ssh/id_example";
                };
              };
            in
            if missing && !present then
              pkgs.runCommand "nixbackup-check-btrbkpull-required" { } "echo ok > $out"
            else
              throw "nixbackup.btrbkPull.remoteHost: expected omitting it to fail the build and supplying it to succeed, got missing=${toString missing} present=${toString present}";

          localsnapshots-requires-source-and-snapshotdir =
            let
              missing = buildFailsWith self.nixosModules.localSnapshots {
                nixbackup.localSnapshots.enable = true;
              };
              present = buildFailsWith self.nixosModules.localSnapshots {
                nixbackup.localSnapshots = {
                  enable = true;
                  source = "/data/hot";
                  snapshotDir = "/data/snapshots/hot";
                };
              };
            in
            if missing && !present then
              pkgs.runCommand "nixbackup-check-localsnapshots-required" { } "echo ok > $out"
            else
              throw "nixbackup.localSnapshots.{source,snapshotDir}: expected omitting them to fail the build and supplying them to succeed, got missing=${toString missing} present=${toString present}";

          # 8. snapperBackup: required options (no defaults) actually fail the
          #    build when omitted, same proof-in-both-directions shape as 7.
          snapperbackup-requires-target-options =
            let
              missing = buildFailsWith ./modules/snapper-backup.nix {
                nixbackup.snapperBackup.enable = true;
              };
              present = buildFailsWith ./modules/snapper-backup.nix {
                nixbackup.snapperBackup = {
                  enable = true;
                  targetHost = "backup-receiver.example.org";
                  targetPathPrefix = "/mnt/btrfs-backup/example-host";
                  sshIdentityFile = "/etc/ssh/nixbackup_snapper_ed25519";
                };
              };
            in
            if missing && !present then
              pkgs.runCommand "nixbackup-check-snapperbackup-required" { } "echo ok > $out"
            else
              throw "nixbackup.snapperBackup.{targetHost,targetPathPrefix,sshIdentityFile}: expected omitting them to fail the build and supplying them to succeed, got missing=${toString missing} present=${toString present}";

          # 8b. snapperBackup.distro: the config-template package a derivative
          #     ships is published for that derivative and for NOBODY else. Both
          #     directions are asserted, and the ABSENT one is the load-bearing
          #     half: a derivative-only name exists in no upstream Arch repo and
          #     in no AUR, and `pacman -S` aborts the ENTIRE transaction on one
          #     unknown target -- so a leak onto the default would not merely
          #     install the wrong package, it would fail every OTHER package a
          #     consuming host declared. Read WITHOUT `enable`, deliberately:
          #     `archPackages` is defined outside the module's `mkIf` so a
          #     consumer can wire it into a reconciler unconditionally.
          snapperbackup-distro-gates-the-template-package =
            let
              archPkgsFor =
                distro:
                (lib.nixosSystem {
                  inherit system;
                  modules = [
                    ./modules/snapper-backup.nix
                    { nixbackup.snapperBackup.distro = distro; }
                    bareStubs
                  ];
                }).config.nixbackup.snapperBackup.archPackages;
              onArch = archPkgsFor "arch";
              onCachyos = archPkgsFor "cachyos";
              # A typo in a free-form value would resolve to "publish nothing" and be invisible;
              # the enum is what turns it into an evaluation failure instead. Forced through
              # `archPackages` rather than `system.build.toplevel`, deliberately: nothing in a
              # bare toplevel consumes this option, so an unforced type constraint is no
              # constraint at all -- the check has to read the value it claims is protected.
              typoRejected = !(builtins.tryEval (builtins.seq (archPkgsFor "cachyOS") true)).success;
            in
            if onArch == [ ] && onCachyos == [ "cachyos-snapper-support" ] && typoRejected then
              pkgs.runCommand "nixbackup-check-snapperbackup-distro" { } "echo ok > $out"
            else
              throw "nixbackup.snapperBackup.distro: expected arch=[] and cachyos=[\"cachyos-snapper-support\"] with a typo rejected, got arch=${builtins.toJSON onArch} cachyos=${builtins.toJSON onCachyos} typoRejected=${lib.boolToString typoRejected}";

          # 9. The module's own header explains WHY the drop-in leads with an
          #    empty OnCalendar=: systemd ADDS repeated keys instead of
          #    replacing them, so without the clear-first line, a future
          #    `snapper` package default change would fire a SECOND trigger
          #    alongside this one rather than being superseded by it. Order
          #    matters here, not just presence -- this pins the order.
          snapperbackup-dropin-clears-before-setting-oncalendar =
            let
              text =
                host.config.environment.etc."systemd/system/snapper-backup.timer.d/50-declared-schedule.conf".text;
              hasOrderedClear = lib.strings.hasInfix "OnCalendar=\nOnCalendar=hourly" text;
            in
            if hasOrderedClear then
              pkgs.runCommand "nixbackup-check-snapperbackup-dropin-order" { } "echo ok > $out"
            else
              throw "nixbackup.snapperBackup: expected the timer drop-in to clear OnCalendar= before setting the declared value (in that order), got:\n${text}";

          # 10. The whole point of targetPathPrefix + per-backup targetSubvolume
          #     is that they compose into the real target-path snbk actually
          #     uses -- a rename/typo in either half must be visible here, not
          #     silently drop the join.
          snapperbackup-json-composes-target-path =
            let
              text = host.config.environment.etc."snapper/backup-configs/root.json".text;
              ok =
                lib.strings.hasInfix "\"target-path\":\"/mnt/btrfs-backup/example-host/@\"" text
                && lib.strings.hasInfix "\"ssh-host\":\"backup-receiver.example.org\"" text
                # Regression pin: targetToolBins' default keys are bare tool names
                # ("btrfs"), and this module appends the "target-"/"-bin" wrapping --
                # a mismatched convention on either side doubles the suffix
                # ("target-btrfs-bin-bin") and snbk silently never finds the key it
                # actually wants. Caught exactly this way once already.
                && lib.strings.hasInfix "\"target-btrfs-bin\":" text
                && !(lib.strings.hasInfix "-bin-bin" text);
            in
            if ok then
              pkgs.runCommand "nixbackup-check-snapperbackup-json" { } "echo ok > $out"
            else
              throw "nixbackup.snapperBackup: expected the rendered JSON's target-path to be targetPathPrefix/targetSubvolume, ssh-host to be targetHost, and target-<tool>-bin keys to have no doubled -bin-bin suffix, got:\n${text}";

          # 11. What only the real tools see, not an evaluation: isync ends a section at a blank line (without one it reads the whole
          #     generated mbsyncrc as ONE IMAPAccount section and refuses every later keyword), and vdirsyncer's discover stops at
          #     "Should vdirsyncer attempt to create it? [y/N]" for the first local collection (no tty, answer EOF = no). Here the
          #     rendered job script's own mbsyncrc, with the example host's `imap.pipelineDepth`, goes through the real isync parser
          #     (a refused file never reaches the connect), and the script's discover step is fed `yes` against a stand-in server
          #     directory with the real vdirsyncer.
          mail-export-first-run =
            let
              scriptPath = builtins.head (
                lib.splitString " " host.config.systemd.services.nixbackup-mail-export-daily.serviceConfig.ExecStart
              );
              proofDaily = host.config.nixbackup.backups.mail-export-daily.proof;
              proofFull = host.config.nixbackup.backups.mail-export-full.proof;
            in
            pkgs.runCommand "nixbackup-check-mail-export-first-run"
              {
                nativeBuildInputs = [
                  pkgs.isync
                  pkgs.vdirsyncer
                  pkgs.gawk
                  pkgs.coreutils
                ];
                inherit scriptPath proofDaily proofFull;
              }
              ''
                export HOME=$PWD
                # 1. the mbsyncrc heredoc of the script, placeholders filled
                awk '/cat > "\$work\/mbsyncrc" <<EOF/ { on = 1; next } on && /^EOF$/ { exit } on { print }' "$scriptPath" \
                  | sed -e 's|\$login|alice|; s|\$cred|/dev/null|; s|\$out|'"$PWD"'/out|' > mbsyncrc
                [ -s mbsyncrc ] || { echo "FAIL - no mbsyncrc heredoc found in $scriptPath" >&2; exit 1; }
                mkdir -p out/Maildir
                # the host is a name that cannot connect: the parse happens first, a refused file prints "keyword ... is not recognized"
                sed -i 's|^Host .*|Host 127.0.0.1|; s|^Port .*|Port 1|' mbsyncrc
                mbsync -c mbsyncrc src > mbsync.log 2>&1 || true
                if grep -q "is not recognized\|Unknown\|unknown" mbsync.log; then echo "FAIL - isync refuses the generated mbsyncrc:" >&2; cat mbsync.log >&2; exit 1; fi
                grep -q "Cannot connect\|No working address" mbsync.log || { echo "FAIL - isync did not get as far as connecting:" >&2; cat mbsync.log >&2; exit 1; }
                # the login of the example host is "@ACCOUNT@%@MASTER@": the script fills @MASTER@ from the credential at run time
                line=$(grep -F 'login=''${login//@MASTER@/' "$scriptPath") || { echo "FAIL - the script does not fill @MASTER@" >&2; exit 1; }
                mkdir -p cred; printf 'boss' > cred/master-user
                got=$(CREDENTIALS_DIRECTORY=$PWD/cred bash -c 'login="alice@example.org%@MASTER@"; '"$line"'; printf %s "$login"')
                [ "$got" = "alice@example.org%boss" ] || { echo "FAIL - @MASTER@ became '$got'" >&2; exit 1; }
                echo "ok   - @MASTER@ is filled from the master-user credential at run time"
                grep -q '^Patterns \* !"Shared Folders" !"Shared Folders/\*"$' mbsyncrc || { echo "FAIL - imap.excludeMailboxes is not in Patterns:" >&2; cat mbsyncrc >&2; exit 1; }
                grep -qx "PipelineDepth 1" mbsyncrc || { echo "FAIL - imap.pipelineDepth = 1 is not in the IMAPAccount section:" >&2; cat mbsyncrc >&2; exit 1; }
                echo "ok   - isync accepts the generated mbsyncrc, PipelineDepth included"

                # 2. the discover step of the script, and the same call against a stand-in server directory
                grep -q 'yes 2>/dev/null || true; } | vdirsyncer -c "\$work/vdirsyncer.conf" discover' "$scriptPath" \
                  || { echo "FAIL - the script's discover is not fed an answer for the create prompt" >&2; exit 1; }
                mkdir -p remote/default local status
                printf 'BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:-//x//x//EN\nBEGIN:VEVENT\nUID:a1\nDTSTAMP:20261201T000000Z\nDTSTART:20261201T100000Z\nSUMMARY:t\nEND:VEVENT\nEND:VCALENDAR\n' > remote/default/a1.ics
                cat > vdirsyncer.conf <<CONF
                [general]
                status_path = "$PWD/status"

                [pair cal]
                a = "cal_remote"
                b = "cal_local"
                collections = ["from a"]
                conflict_resolution = "a wins"

                [storage cal_remote]
                type = "filesystem"
                read_only = true
                path = "$PWD/remote"
                fileext = ".ics"

                [storage cal_local]
                type = "filesystem"
                path = "$PWD/local"
                fileext = ".ics"
                CONF
                bash -c 'set -o errexit -o nounset -o pipefail; { yes 2>/dev/null || true; } | vdirsyncer -c vdirsyncer.conf discover && vdirsyncer -c vdirsyncer.conf sync </dev/null' > vdirsyncer.log 2>&1 \
                  || { echo "FAIL - vdirsyncer discover/sync with the answered prompt:" >&2; cat vdirsyncer.log >&2; exit 1; }
                ! grep -q "Broken pipe" vdirsyncer.log || { echo "FAIL - the answering yes still reports its broken pipe:" >&2; cat vdirsyncer.log >&2; exit 1; }
                [ -s local/default/a1.ics ] || { echo "FAIL - the first run copied nothing:" >&2; cat vdirsyncer.log >&2; exit 1; }
                echo "ok   - a first discover creates the local collection and the sync copies the event"
                # 3. the export never writes the server: both remote storages of the script are read-only, and a deleted and an added local
                #    item stay local (the deleted one comes back from the server, the added one never reaches it)
                [ "$(awk '/^type = "(caldav|carddav)"$/ { getline; print }' <(awk '/cat > "\$work\/vdirsyncer.conf" <<EOF/ { on = 1; next } on && /^EOF$/ { exit } on { sub(/^ +/, ""); print }' "$scriptPath") | grep -cx 'read_only = true')" = 2 ] \
                  || { echo "FAIL - the CalDAV and CardDAV storages of the script are not both read_only" >&2; exit 1; }
                rm local/default/a1.ics; cp remote/default/a1.ics local/default/b1.ics; sed -i 's/UID:a1/UID:b1/' local/default/b1.ics
                #    (vdirsyncer skips the deletion on the read-only server and forgets the item, so the next run copies it back)
                for run in 2 3; do
                  vdirsyncer -c vdirsyncer.conf sync </dev/null > vdirsyncer$run.log 2>&1 || { echo "FAIL - sync $run:" >&2; cat vdirsyncer$run.log >&2; exit 1; }
                done
                [ -s remote/default/a1.ics ] || { echo "FAIL - a local deletion reached the server" >&2; exit 1; }
                [ -z "$(grep -rl 'UID:b1' remote)" ] || { echo "FAIL - a local addition reached the server" >&2; exit 1; }
                [ -s local/default/a1.ics ] || { echo "FAIL - the deleted local copy did not come back from the server" >&2; cat vdirsyncer3.log >&2; exit 1; }
                echo "ok   - the server is never written: local deletions and additions stay local"
                # 4. the arrival proofs find each account under its `directory` (bob -> robert) and ask for a Maildir only where `mail` is on
                r=$PWD/proofroot; now=$(date +%s); month=$(date -d "@$now" +%Y-%m)
                mkdir -p $r/state $r/current/alice/Maildir $r/current/team/Maildir $r/full/$month/alice $r/full/$month/team $r/full/$month/robert
                echo "$now" > $r/state/stamp-daily; echo "$now" > $r/state/stamp-full
                for p in daily:$proofDaily full:$proofFull; do
                  sed "s|/mnt/files-backup/mail|$r|" "''${p#*:}" > proof-''${p%%:*}; chmod +x proof-''${p%%:*}
                  ./proof-''${p%%:*} "$now" || { echo "FAIL - the ''${p%%:*} proof refuses a complete export" >&2; exit 1; }
                done
                rm -r $r/full/$month/robert
                ! ./proof-full "$now" 2>/dev/null || { echo "FAIL - the full proof accepts a missing account" >&2; exit 1; }
                echo "ok   - the arrival proofs check each account's own directory, a Maildir only where mail is mirrored"
                echo ok > $out
              '';

          # 12. What the export does with a message the server deleted (`mirrorDeletions`), by BEHAVIOUR: the rendered job script's own
          #     mbsyncrc runs through the real isync with its IMAP side replaced by a Maildir directory that plays the server (so no
          #     network): the server expunges one message, only flags another as deleted, expunges a folder's messages and then removes
          #     the folder. Mirror: the expunged message and the emptied folder are gone here, the flagged message stays with its flag.
          #     Keep (the default): everything stays, and a folder removed upstream is a warning, never a failed job. In both, a folder
          #     matched by `imap.excludeMailboxes` (another account's folder shared with the login) is never copied.
          mail-export-deletions =
            let
              variant =
                mirror:
                lib.nixosSystem {
                  inherit system;
                  modules = [
                    self.nixosModules.mailExport
                    bareStubs
                    {
                      nixbackup.mailExport = {
                        enable = true;
                        rootDir = "/mnt/files-backup/mail";
                        imap.host = "imap.example.org";
                        dav.baseUrl = "https://mail.example.org/dav/";
                        passwordFile = "/run/secrets/mail-export-password";
                        accounts.alice = { };
                        imap.excludeMailboxes = [
                          "Shared Folders"
                          "Shared Folders/*"
                        ];
                        mirrorDeletions = mirror;
                      };
                    }
                  ];
                };
              scriptOf =
                mirror:
                builtins.head (
                  lib.splitString " " (variant mirror)
                  .config.systemd.services.nixbackup-mail-export-daily.serviceConfig.ExecStart
                );
            in
            pkgs.runCommand "nixbackup-check-mail-export-deletions"
              {
                nativeBuildInputs = [
                  pkgs.isync
                  pkgs.gawk
                  pkgs.coreutils
                  pkgs.findutils
                ];
                mirrorScript = scriptOf true;
                keepScript = scriptOf false;
              }
              ''
                export HOME=$PWD
                fail() { echo "FAIL - $*" >&2; find . -type f -not -path '*/.*' | sort >&2; exit 1; }
                mkmsg() { mkdir -p "$1/cur" "$1/new" "$1/tmp"; printf 'From: a@x\nTo: b@x\nSubject: %s\nMessage-ID: <%s@x>\nDate: Mon, 1 Dec 2026 10:00:00 +0000\n\nbody\n' "$2" "$2" > "$1/cur/$2:2,S"; }
                run_case() {
                  name=$1 script=$2 mirror=$3
                  mkdir "$name"; cd "$name"
                  awk '/cat > "\$work\/mbsyncrc" <<EOF/ { on = 1; next } on && /^EOF$/ { exit } on { print }' "$script" \
                    | sed -e 's|\$out|'"$PWD"'/out|' \
                    | awk '/^(IMAPAccount|IMAPStore) / { skip = 1 } skip && /^$/ { skip = 0; next } !skip { print }' > rc1
                  [ -s rc1 ] || fail "$name: no mbsyncrc in the job script"
                  { printf 'MaildirStore src-remote\nPath %s/far/\nInbox %s/far/INBOX\nSubFolders Verbatim\n\n' "$PWD" "$PWD"; cat rc1; } > rc2
                  mkdir -p out/Maildir
                  sync() { mbsync -c rc2 src > sync.log 2>&1 || { cat sync.log >&2; fail "$name: mbsync exited non-zero"; }; }
                  mkmsg far/INBOX m1; mkmsg far/INBOX m2; mkmsg far/INBOX m3; mkmsg far/Sub s1; mkmsg far/Gone g1
                  # a folder another account shares with this login (imap.excludeMailboxes): exported under its owner, never here
                  mkmsg "far/Shared Folders/bob/INBOX" b1
                  sync
                  [ "$(find out/Maildir -path '*/cur/*' -type f | wc -l)" = 5 ] || fail "$name: the first sync did not copy exactly the five messages of the login's own folders"
                  [ ! -e "out/Maildir/Shared Folders" ] || fail "$name: an excluded shared folder was mirrored"
                  # the server: expunges m2, flags m3 as deleted without expunging it, expunges the messages of folder Gone
                  rm far/INBOX/cur/*m2*
                  f3=$(ls far/INBOX/cur/*m3*); mv "$f3" "$(echo "$f3" | sed 's/:2,.*/:2,ST/')"
                  rm far/Gone/cur/*
                  sync
                  # ... and then removes the folder Gone
                  rm -rf far/Gone
                  sync; sync
                  # near names are made by mbsync; the UID it gave the message (m1, m2, m3 -> 1, 2, 3) is what identifies one
                  has() { [ -n "$(find "$1" -maxdepth 1 -name "$2" -print -quit 2> /dev/null)" ]; }
                  inbox=out/Maildir/INBOX/cur
                  has $inbox '*,U=1:*' || fail "$name: an untouched message is gone"
                  has $inbox '*,U=3:2,*T*' || fail "$name: the message the server only flagged as deleted is gone or lost its flag"
                  has out/Maildir/Sub/cur '*,U=1:*' || fail "$name: a message of an untouched folder is gone"
                  if [ "$mirror" = 1 ]; then
                    ! has $inbox '*,U=2:*' || fail "$name: a message the server expunged is still here (mirrorDeletions)"
                    [ ! -d out/Maildir/Gone ] || fail "$name: a folder the server emptied and removed is still here (mirrorDeletions)"
                  else
                    has $inbox '*,U=2:*' || fail "$name: a message the server expunged is gone (the default keeps it)"
                    has out/Maildir/Gone/cur '*,U=1:*' || fail "$name: a message of a folder the server removed is gone (the default keeps it)"
                  fi
                  echo "ok   - $name"
                  cd ..
                }
                run_case mirror "$mirrorScript" 1
                run_case keep "$keepScript" 0
                echo ok > $out
              '';

          # s3Pull, by BEHAVIOUR: the rendered sync script runs against a real loopback
          # `rclone serve s3` and a mock zfs (list/get only, backed by a dataset list) with a stub
          # cbkp implementing pull-stats (via jq) and pull-proof. A clean run syncs both volumes,
          # writes status.json/kept/.prom and passes the arrival proof; a partial run and a
          # missing leaf dataset fail closed without advancing lastSuccess; empty credentials
          # exit 1 with an ok:false status. Negative eval assertions pin the fail-closed options.
          s3-pull-behaviour =
            let
              stubCbkp = pkgs.writeShellScriptBin "cbkp" ''
                case "''${1:-}" in
                  pull-stats)
                    file="''${2:--}"
                    jq -c 'select(.stats != null) | {bytes: (.stats.bytes // 0), seen: ((.stats.checks // 0) + (.stats.transfers // 0)), kept: (((.stats.checks // 0) + (.stats.transfers // 0)) - (.stats.deletes // 0))} | "\(.bytes) \(.seen) \(.kept)"' -r "$file" 2>/dev/null || echo "0 0 0"
                    ;;
                  pull-proof)
                    [ -n "''${STATE_DIR:-}" ] && [ -n "''${VOLUMES:-}" ] || exit 1
                    [ -n "''${1:-}" ] || exit 1
                    start=$2
                    [ -f "$STATE_DIR/status.json" ] || exit 1
                    ok=$(jq -r '.ok' "$STATE_DIR/status.json")
                    partial=$(jq -r '.partial' "$STATE_DIR/status.json")
                    last=$(jq -r '.lastSuccess // 0' "$STATE_DIR/status.json")
                    [ "$ok" = true ] && [ "$partial" = false ] && [ "$last" -ge "$start" ] || exit 1
                    for pair in $VOLUMES; do
                      vol=''${pair%%=*}; dir=''${pair#*=}
                      kept="$STATE_DIR/kept/$vol"
                      [ -f "$kept" ] || exit 1
                      [ "$(stat -c %Y "$kept")" -ge "$start" ] || exit 1
                      n=$(find "$dir" -type f 2>/dev/null | wc -l)
                      [ "$(cat "$kept")" = "$n" ] || exit 1
                    done
                    exit 0
                    ;;
                  *) exit 1 ;;
                esac
              '';
              h = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.s3Pull
                  bareStubs
                  {
                    nixbackup.s3Pull = {
                      enable = true;
                      cbkpPackage = stubCbkp;
                      datasetRoot = "tank/backups/s3/store";
                      mountRoot = "/nonexistent/mnt";
                      sources = {
                        vol-a = "bucket/vol-a";
                        vol-b = "bucket/vol-b";
                      };
                      remote = {
                        name = "store";
                        endpoint = "http://127.0.0.1:18099";
                        region = "example-1";
                        extraEnv = {
                          FORCE_PATH_STYLE = "true";
                        };
                      };
                      credentials = {
                        accessKeyIdFile = "/run/secrets/s3-pull/access-key-id";
                        secretAccessKeyFile = "/run/secrets/s3-pull/secret-access-key";
                      };
                      retrySleepSeconds = 0;
                      retries = 2;
                      meter = {
                        enable = true;
                        sourceLabel = "store";
                      };
                      stateDirectory = "nixbackup-s3-pull-test";
                    };
                  }
                ];
              };
              svc = h.config.systemd.services.nixbackup-s3-pull;
              layoutSvc = h.config.systemd.services.nixbackup-s3-pull-layout;
              validBase = {
                enable = true;
                cbkpPackage = stubCbkp;
                datasetRoot = "tank/backups/s3/store";
                sources = {
                  vol-a = "bucket/vol-a";
                };
                remote = {
                  endpoint = "https://s3.example.org";
                };
                credentials = {
                  accessKeyIdFile = "/run/secrets/s3-pull/access-key-id";
                  secretAccessKeyFile = "/run/secrets/s3-pull/secret-access-key";
                };
              };
            in
            assert lib.assertMsg (h.config.systemd.timers ? nixbackup-s3-pull) "s3Pull: no timer for the job";
            assert lib.assertMsg (
              layoutSvc.serviceConfig.ExecCondition != null
              && lib.hasInfix "systemctl is-active --quiet" layoutSvc.serviceConfig.ExecCondition
              && lib.hasInfix "'! " layoutSvc.serviceConfig.ExecCondition
            ) "s3Pull: the layout unit must skip while the sync unit is active";
            assert lib.assertMsg (
              svc.serviceConfig.Type == "exec"
              && !svc.restartIfChanged
              && !svc.stopIfChanged
              && svc.serviceConfig.Nice == 19
              && svc.serviceConfig.IOSchedulingClass == "idle"
            ) "s3Pull: the sync unit must be Type=exec, never restarted/stopped on switch, nice 19, IO idle";
            assert lib.assertMsg (
              h.config.nixbackup.backups ? nixbackup-s3-pull
            ) "s3Pull: arrival proof not registered";
            assert lib.assertMsg (buildFailsWith self.nixosModules.s3Pull {
              nixbackup.s3Pull = validBase // {
                cbkpPackage = null;
              };
            }) "s3Pull: cbkpPackage = null must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.s3Pull {
              nixbackup.s3Pull = validBase // {
                sources = { };
              };
            }) "s3Pull: empty sources must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.s3Pull {
              nixbackup.s3Pull = validBase // {
                credentials = null;
              };
            }) "s3Pull: neither credentials nor environmentFile must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.s3Pull {
              nixbackup.s3Pull = validBase // {
                environmentFile = "/run/secrets/s3-pull/env";
              };
            }) "s3Pull: both credentials and environmentFile must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.s3Pull {
              nixbackup.s3Pull = validBase // {
                sources = {
                  vol-a = "bucket/../vol-a";
                };
              };
            }) "s3Pull: a remote path with .. must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.s3Pull {
              nixbackup.s3Pull = validBase // {
                datasetRoot = "/tank/backups/s3/store";
              };
            }) "s3Pull: a leading / in datasetRoot must be refused";
            pkgs.runCommand "nixbackup-check-s3-pull-behaviour"
              {
                nativeBuildInputs = [
                  pkgs.rclone
                  pkgs.coreutils
                  pkgs.gnused
                  pkgs.gnugrep
                  pkgs.findutils
                  pkgs.jq
                ];
                job = "${svc.serviceConfig.ExecStart}";
                proof = "${h.config.nixbackup.backups.nixbackup-s3-pull.proof}";
              }
              ''
                export HOME=$PWD
                fail() { echo "FAIL - $*" >&2; exit 1; }

                # the served bucket: two prefixes, written as plain trees and uploaded with rclone
                mkdir -p plain/vol-a plain/vol-b served/bucket cred state-bin state "''${PWD}/state"
                echo "alpha one" > plain/vol-a/one.txt
                echo "alpha two" > plain/vol-a/two.txt
                echo "beta one" > plain/vol-b/one.txt
                export RCLONE_CONFIG=/dev/null
                rclone copy plain/vol-a "$PWD/served/bucket/vol-a" -q
                rclone copy plain/vol-b "$PWD/served/bucket/vol-b" -q
                rclone serve s3 --auth-key exampleaccesskey,examplesecretkey0123456789 --addr 127.0.0.1:18099 --dir-cache-time 0s served > serve.log 2>&1 &
                serve_pid=$!
                for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/18099) 2>/dev/null && break; sleep 0.1; done

                # a mock zfs: dataset existence from a list file (one per line), get returns a fixed size
                mkdir -p mockbin
                cat > mockbin/zfs <<'MOCK'
                #!${pkgs.bash}/bin/bash
                case "$1" in
                  list)
                    for ds; do :; done
                    [ -n "$MOCK_DATASETS" ] && grep -qx -- "$ds" "$MOCK_DATASETS"
                    ;;
                  get) echo 4096 ;;
                  *) exit 0 ;;
                esac
                MOCK
                chmod +x mockbin/zfs

                printf 'exampleaccesskey\n' > cred/access-key-id
                printf 'examplesecretkey0123456789\n' > cred/secret-access-key
                printf '%s\n' "tank/backups/s3/store" "tank/backups/s3/store/bucket" "tank/backups/s3/store/bucket/vol-a" "tank/backups/s3/store/bucket/vol-b" > datasets.txt

                sed -e "s|/nonexistent/mnt|$PWD/mnt|g" -e "s|/var/lib/node-exporter-textfile|$PWD/textfile|g" -e "s|${h.config.nixbackup.s3Pull.zfsPackage}|$PWD/mockbin|g" "$job" > job.sh
                sed -e "s|/var/lib/nixbackup-s3-pull-test|$PWD/state|g" -e "s|/nonexistent/mnt|$PWD/mnt|g" "$proof" > proof.sh
                chmod +x proof.sh

                run_job() {
                  env -i HOME="$PWD" PATH="$PWD/mockbin:$PATH" MOCK_DATASETS="$PWD/datasets.txt" \
                    STATE_DIRECTORY="$PWD/state" CREDENTIALS_DIRECTORY="$PWD/cred" \
                    STORAGE_BACKUP_ONLY="''${STORAGE_BACKUP_ONLY:-}" \
                    ${pkgs.bash}/bin/bash job.sh > job.log 2>&1
                }
                cp datasets.txt datasets-all.txt

                # 1. a clean sync of two volumes
                run_job || { cat job.log >&2; fail "the clean sync failed"; }
                diff -r plain/vol-a mnt/bucket/vol-a || fail "vol-a differs from the served tree"
                diff -r plain/vol-b mnt/bucket/vol-b || fail "vol-b differs from the served tree"
                jq -e '.ok == true and .partial == false and (.lastSuccess >= .started)' state/status.json >/dev/null || { cat state/status.json >&2; fail "status.json is not a clean success"; }
                [ "$(cat state/kept/vol-a)" = 2 ] || fail "kept/vol-a is not the exact file count"
                [ "$(cat state/kept/vol-b)" = 1 ] || fail "kept/vol-b is not the exact file count"
                for m in corbet_s3_pull_transferred_bytes_total corbet_s3_pull_listing_bytes_estimate_total corbet_s3_bucket_bytes; do
                  grep -q "$m" textfile/nixbackup-s3-pull.prom || { cat textfile/*.prom >&2; fail "the .prom file lacks $m"; }
                done
                start=$(jq -r .started state/status.json)
                ./proof.sh "$start" || { cat state/status.json >&2; fail "the arrival proof refused a clean run"; }
                echo "ok   - clean sync of two volumes: files, status, kept counts, meter, arrival proof"

                # 2. a partial run (one volume only) never advances lastSuccess
                before=$(jq -r .lastSuccess state/status.json)
                sleep 1
                STORAGE_BACKUP_ONLY=vol-a run_job || { cat job.log >&2; fail "the partial run failed"; }
                jq -e '.ok == false and .partial == true' state/status.json >/dev/null || { cat state/status.json >&2; fail "the partial run is not partial-false-ok"; }
                [ "$(jq -r .lastSuccess state/status.json)" = "$before" ] || fail "a partial run advanced lastSuccess"
                echo "ok   - partial run: only vol-a, partial true, lastSuccess kept"

                # 3. a missing leaf dataset for one volume fails closed, the other still syncs
                grep -v "vol-b" datasets-all.txt > datasets.txt
                rm state/status.json
                echo 1111111111 > state/status.json.seed
                jq -n '{ok:false,lastSuccess:1111111111}' > state/status.json
                STORAGE_BACKUP_ONLY= run_job && fail "a run with a missing leaf dataset succeeded"
                jq -e '.ok == false and (.buckets["store/bucket/vol-b"].error | test("dataset .* missing"))' state/status.json >/dev/null || { cat state/status.json >&2; fail "the missing-dataset failure is not recorded"; }
                [ "$(jq -r .lastSuccess state/status.json)" = 1111111111 ] || fail "a failed run advanced lastSuccess"
                diff -r plain/vol-a mnt/bucket/vol-a || fail "vol-a did not sync while vol-b's dataset was missing"
                echo "ok   - missing leaf dataset: run fails, error recorded, other volume synced, lastSuccess kept"
                cp datasets-all.txt datasets.txt

                # 4. empty credentials: exit 1 and an ok:false status
                : > cred/access-key-id
                run_job && fail "the run succeeded with empty credentials"
                jq -e '.ok == false' state/status.json >/dev/null || { cat state/status.json >&2; fail "empty credentials did not write an ok:false status"; }
                echo "ok   - empty credentials: exit 1, ok:false status"

                kill $serve_pid 2>/dev/null || true
                echo ok > $out
              '';

          # lib.appBackupCoverage, by BEHAVIOUR: a mock cbkp enforcing the `cbkp coverage` contract (all four
          # flags required, plan JSON must parse and match, exit 0 on the covered fixture tree, exit 1 naming
          # fra/pvc/nobackup/data on the negative tree when --quiet and the nobackup manifest are present).
          # The default pair proves the positive+negative derivation, passthru.plan/planFile, and that custom
          # fraDir/nasDir values reach cbkp verbatim.
          appbackup-coverage-lib =
            let
              plan = {
                pvc = [
                  "testns/data"
                ];
                exceptions = [ ];
              };
              mockCbkp = pkgs.writeShellScriptBin "cbkp" ''
                [ "''${1:-}" = coverage ] || { echo "mock cbkp: expected coverage, got ''${1:-}" >&2; exit 2; }
                shift
                workloads=""; fraDir=""; nasDir=""; planFile=""; quiet=0
                while [ $# -gt 0 ]; do
                  case "$1" in
                    --workloads) workloads="$2"; shift 2 ;;
                    --fra-dir) fraDir="$2"; shift 2 ;;
                    --nas-dir) nasDir="$2"; shift 2 ;;
                    --plan) planFile="$2"; shift 2 ;;
                    --quiet) quiet=1; shift ;;
                    *) echo "mock cbkp: unknown argument $1" >&2; exit 2 ;;
                  esac
                done
                [ -n "$workloads" ] && [ -n "$fraDir" ] && [ -n "$nasDir" ] && [ -n "$planFile" ] || { echo "mock cbkp: --workloads/--fra-dir/--nas-dir/--plan are all required" >&2; exit 2; }
                [ -f "$planFile" ] || { echo "mock cbkp: plan file $planFile missing" >&2; exit 2; }
                ${pkgs.jq}/bin/jq -e . "$planFile" >/dev/null || { echo "mock cbkp: plan is not valid JSON" >&2; exit 2; }
                # the plan the builder serialized must be the plan the caller passed (pinned in this check)
                ${pkgs.jq}/bin/jq -e --argjson want '${builtins.toJSON plan}' '. == $want' "$planFile" >/dev/null || { echo "mock cbkp: plan JSON does not match the passed plan" >&2; exit 1; }
                if [ "$quiet" -eq 1 ] && [ -f "$workloads/$fraDir/nobackup/pvc.yaml" ]; then
                  # the negative tree: name the unplanned PVC exactly as the real cbkp does
                  echo "fra/pvc/nobackup/data" >&2
                  exit 1
                fi
                [ "$quiet" -eq 0 ] || { echo "mock cbkp: --quiet only names the negative PVC here" >&2; exit 1; }
                exit 0
              '';
              workloads = pkgs.writeTextDir "testns/pvc.yaml" ''
                apiVersion: v1
                kind: PersistentVolumeClaim
                metadata: { name: data, namespace: testns }
                spec: { accessModes: [ ReadWriteOnce ], resources: { requests: { storage: 1Gi } } }
              '';
              primary = self.lib.appBackupCoverage {
                inherit pkgs plan;
                cbkpPackage = mockCbkp;
                inherit workloads;
              };
              custom = self.lib.appBackupCoverage {
                inherit pkgs plan;
                cbkpPackage = mockCbkp;
                inherit workloads;
                fraDir = "cluster-a";
                nasDir = "cluster-b";
                name = "app-backup-coverage-custom";
              };
            in
            assert lib.assertMsg (
              primary.passthru.plan == plan
            ) "appBackupCoverage: passthru.plan must equal the passed plan";
            assert lib.assertMsg (
              builtins.fromJSON (builtins.readFile primary.passthru.planFile) == plan
            ) "appBackupCoverage: passthru.planFile must hold valid JSON equal to plan";
            assert lib.assertMsg (
              custom.passthru.plan == plan
            ) "appBackupCoverage: passthru.plan must equal the passed plan (custom fraDir/nasDir)";
            pkgs.runCommand "nixbackup-check-appbackup-coverage-lib"
              {
                nativeBuildInputs = [
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.jq
                ];
                inherit primary custom;
              }
              ''
                fail() { echo "FAIL - $*" >&2; exit 1; }
                # both the default and the custom fraDir/nasDir derivations must succeed: the mock exits 2 on a
                # missing flag and 1 on a plan mismatch, and the builder additionally requires the negative case
                # to fail naming fra/pvc/nobackup/data, so a pass proves all of that wiring at once
                cat "$primary" | grep -qx ok || fail "the default appBackupCoverage derivation did not write ok"
                cat "$custom" | grep -qx ok || fail "the custom appBackupCoverage derivation did not write ok"
                jq -e --argjson want '${builtins.toJSON plan}' '. == $want' ${primary.passthru.planFile} >/dev/null || fail "passthru.planFile is not valid JSON equal to plan"
                echo "ok   - appBackupCoverage: positive+negative pass, passthru.plan/planFile hold the plan, custom fraDir/nasDir reach cbkp verbatim"
                echo ok > $out
              '';

          # lib.appBackupImage, OFFLINE: built with a stub cbkpPackage (no release fetch), then its manifest, runtime
          # config (User, PATH), the /tmp sticky directory and the /bin/cbkp, /bin/rsync and /bin/ssh entries are
          # verified inside the extracted layers. dockerTools symlinks /bin/* to /nix/store/..., so the symlink targets
          # are resolved under ./rootfs; and /tmp's 1777 is read from the layer tar entry, which the sandbox umask
          # would strip on extraction.
          app-backup-image-check =
            let
              img = self.lib.appBackupImage {
                inherit pkgs;
                cbkpPackage = pkgs.writeShellScriptBin "cbkp" "echo cbkp-stub";
              };
            in
            assert lib.assertMsg (
              img.imageName == "corbet/app-backup"
            ) "appBackupImage: the stub image must keep the default image name";
            assert lib.assertMsg (
              img.imageTag != ""
            ) "appBackupImage: the stub image must carry a non-empty content-hash tag";
            pkgs.runCommand "nixbackup-check-app-backup-image"
              {
                nativeBuildInputs = [
                  pkgs.gnutar
                  pkgs.jq
                  pkgs.coreutils
                ];
                inherit img;
              }
              ''
                fail() { echo "FAIL - $*" >&2; exit 1; }
                mkdir image rootfs
                tar -xzf "$img" -C image || fail "the image tarball does not extract"
                [ -f image/manifest.json ] || fail "the image has no manifest.json"
                configFile=$(jq -r '.[0].Config' image/manifest.json)
                [ -n "$configFile" ] && [ -f "image/$configFile" ] || fail "the manifest names no readable config"
                jq -e '.[0].RepoTags[0] | startswith("corbet/app-backup:")' image/manifest.json >/dev/null || fail "the manifest RepoTags do not name corbet/app-backup:<tag>"
                jq -e '.config.User == "65534:65534"' "image/$configFile" >/dev/null || fail "the image config User is not 65534:65534"
                jq -e '.config.Env | index("PATH=/bin")' "image/$configFile" >/dev/null || fail "the image config Env does not contain PATH=/bin"

                tmpSticky=0
                for layer in $(jq -r '.[0].Layers[]' image/manifest.json); do
                  tar --no-same-owner -xf "image/$layer" -C rootfs 2>/dev/null || fail "layer $layer does not extract"
                  if tar -tvf "image/$layer" 2>/dev/null | awk '$1 == "drwxrwxrwt" && $NF == "./tmp/" { found = 1 } END { exit !found }'; then
                    tmpSticky=1
                  fi
                done
                [ "$tmpSticky" -eq 1 ] || fail "/tmp is not a sticky 1777 directory in any layer"
                [ -d rootfs/tmp ] || fail "/tmp is missing from the extracted rootfs"

                for b in cbkp rsync ssh; do
                  [ -e "rootfs/bin/$b" ] || [ -L "rootfs/bin/$b" ] || fail "/bin/$b is missing from the image layers"
                  target=$(readlink "rootfs/bin/$b" 2>/dev/null || echo "rootfs/bin/$b")
                  case "$target" in
                    /*) resolved="rootfs$target" ;;
                    *) resolved="rootfs/bin/$target" ;;
                  esac
                  [ -x "$resolved" ] || fail "/bin/$b does not resolve inside the image to an executable file"
                done
                echo "ok   - appBackupImage (stub cbkp): manifest, User 65534:65534, PATH=/bin, /tmp 1777, and executable /bin/cbkp, /bin/rsync, /bin/ssh"
                echo ok > $out
              '';

          # offsiteBackup, by BEHAVIOUR: the ITEMS JSON round-trips, upload=false drops the
          # credential and PGHOST, event-started and timer-started pushes differ as declared,
          # the spool door exists only when asked, and the rendered receiver script runs
          # against a stub cbkp. Malformed configurations are refused at eval time.
          offsite-backup-behaviour =
            let
              stubCbkp = pkgs.writeShellScriptBin "cbkp" ''
                case "''${1:-} ''${2:-}" in
                  "offsite push") echo "stub push" ;;
                  "offsite check") echo "stub check" ;;
                  "offsite prove") echo "stub prove $3" ;;
                  "offsite receive")
                    [ "''${SPOOL_DIR:-}" = "/var/lib/offsite-spool-test" ] || { echo "SPOOL_DIR=$SPOOL_DIR" >&2; exit 1; }
                    [ "''${MAX_BYTES:-}" = "1048576" ] || { echo "MAX_BYTES=$MAX_BYTES" >&2; exit 1; }
                    [ "''${KEEP:-}" = "5" ] || { echo "KEEP=$KEEP" >&2; exit 1; }
                    cat >/dev/null
                    echo received
                    ;;
                  *) echo "stub cbkp: unexpected $*" >&2; exit 1 ;;
                esac
              '';
              recipient0 = "age1" + "qqqqqqqqqqqqqq" + "qqqqqqqqqqqqqq" + "qqqqqqqqqqqqqq" + "qqqqqqqqqqqqqqqq";
              validItems = [
                {
                  name = "recovery-guide";
                  kind = "text";
                  path = "/etc/recovery-guide.txt";
                  min = 512;
                  max = 67108864;
                }
                {
                  name = "host-keys";
                  kind = "file";
                  paths = [ "/etc/ssh/example-host_ed25519_key" ];
                  min = 256;
                  max = 65536;
                }
                {
                  name = "disk-headers";
                  kind = "luks";
                  published = [ "/var/lib/luks/example-disk.header" ];
                  min = 65536;
                  max = 67108864;
                }
                {
                  name = "master-identity";
                  kind = "raw";
                  path = "/etc/secrets/example-identity.age";
                  stanza = "scrypt";
                  min = 256;
                  max = 65536;
                }
                {
                  name = "peer-copy";
                  kind = "spool";
                  dir = "/var/lib/offsite-spool-test";
                  maxAgeDays = 14;
                  min = 16384;
                  max = 67108864;
                }
              ];
              validConfig = extra: {
                nixbackup.offsiteBackup = {
                  enable = true;
                  cbkpPackage = stubCbkp;
                  recipient = recipient0;
                  items = validItems;
                  pg = {
                    host = "db.example.org";
                    passFile = "/run/secrets/offsite-backup-pgpass";
                  };
                  push = {
                    afterUnits = [ "example-snapshot.service" ];
                  };
                  proof.boundByUnit = "example-snapshot.service";
                }
                // extra;
              };
              mk =
                extra:
                lib.nixosSystem {
                  inherit system;
                  modules = [
                    self.nixosModules.offsiteBackup
                    bareStubs
                    (validConfig extra)
                  ];
                };
              h = mk { };
              hNoUpload = mk {
                upload = false;
                check.enable = false;
              };
              hTimer = mk {
                push.afterUnits = [ ];
                push.schedule = "*-*-* 04:30:00";
              };
              # The timer-started and event-started valid configs must reach
              # toplevel.drvPath: only there do backups.nix's assertions run
              # (a bare attr access above never forced them, which is how the
              # timer-started schedule/boundBy defect slipped past). The
              # event-started config also declares the bound unit and its timer.
              hTimerOk = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.offsiteBackup
                  bareStubs
                  (validConfig {
                    push.afterUnits = [ ];
                    push.schedule = "*-*-* 04:30:00";
                  })
                ];
              };
              hEventOk = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.offsiteBackup
                  bareStubs
                  (validConfig { })
                  {
                    systemd.services.example-snapshot = { };
                    systemd.timers.example-snapshot.timerConfig.OnCalendar = "daily";
                  }
                ];
              };
              hSpool = mk {
                spool = {
                  enable = true;
                  directory = "/var/lib/offsite-spool-test";
                  from = [ "192.0.2.10" ];
                  maxBytes = 1048576;
                  keep = 5;
                  authorizedKeys = [
                    {
                      key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAEXAMPLEKEY spool@example.org";
                    }
                  ];
                };
              };
              wantItems = map (i: builtins.removeAttrs i [ ]) validItems;
              pushSvc = h.config.systemd.services.nixbackup-offsite-backup;
              pushEnv = pushSvc.environment;
              noUploadEnv = hNoUpload.config.systemd.services.nixbackup-offsite-backup.environment;
              itemsFile = pushEnv.ITEMS;
              spoolKeyLine = lib.head hSpool.config.users.users.offsite-spool.openssh.authorizedKeys.keys;
              receiveScript = lib.elemAt (lib.splitString "\"" spoolKeyLine) 3;
            in
            assert lib.assertMsg
              (builtins.seq (builtins.unsafeDiscardStringContext hTimerOk.config.system.build.toplevel.drvPath) true)
              "offsiteBackup: a valid timer-started config must evaluate toplevel.drvPath (backups.nix assertions included)";
            assert lib.assertMsg
              (builtins.seq (builtins.unsafeDiscardStringContext hEventOk.config.system.build.toplevel.drvPath) true)
              "offsiteBackup: a valid event-started config (bound timer declared) must evaluate toplevel.drvPath (backups.nix assertions included)";
            assert lib.assertMsg (builtins.fromJSON (builtins.readFile itemsFile) == wantItems)
              "offsiteBackup: the ITEMS JSON must round-trip the declared items (names/kinds/min/max/optional fields, no extra keys)";
            assert lib.assertMsg (
              pushEnv ? UPLOAD
              && pushEnv.UPLOAD == "1"
              && pushSvc.serviceConfig.LoadCredential == [ "pgpass:/run/secrets/offsite-backup-pgpass" ]
              && pushEnv ? PGHOST
              && pushEnv.PGHOST == "db.example.org"
            ) "offsiteBackup: upload=true must set UPLOAD=1, the pgpass credential and PGHOST";
            assert lib.assertMsg
              (
                noUploadEnv ? UPLOAD
                && noUploadEnv.UPLOAD == "0"
                && !(noUploadEnv ? PGHOST)
                && hNoUpload.config.systemd.services.nixbackup-offsite-backup.serviceConfig.LoadCredential == [ ]
                && !(hNoUpload.config.nixbackup.backups ? "offsite-backup")
              )
              "offsiteBackup: upload=false must set UPLOAD=0 with no PGHOST, no pgpass credential and (proof.enable defaults to upload) no arrival proof";
            assert lib.assertMsg (
              !(h.config.systemd.timers ? nixbackup-offsite-backup)
              && (h.config.nixbackup.backups ? "offsite-backup")
              && h.config.nixbackup.backups."offsite-backup".boundBy == "example-snapshot.service"
            ) "offsiteBackup: event-started push has no timer and names boundBy";
            assert lib.assertMsg
              (
                (hTimer.config.systemd.timers ? nixbackup-offsite-backup)
                && hTimer.config.systemd.timers.nixbackup-offsite-backup.timerConfig.OnCalendar == "*-*-* 04:30:00"
                && hTimer.config.nixbackup.backups."offsite-backup".boundBy == null
                && hTimer.config.nixbackup.backups."offsite-backup".schedule == null
              )
              "offsiteBackup: timer-started push has the declared timer, and the backups registration carries neither boundBy nor schedule (backups.nix reads the unit's own timer)";
            assert lib.assertMsg (
              (hSpool.config.users.users ? offsite-spool)
              && lib.hasPrefix "restrict,from=\"192.0.2.10\",command=\"" spoolKeyLine
              && (lib.elem "d /var/lib/offsite-spool-test 0750 offsite-spool offsite-spool -" (
                lib.splitString "\n" (builtins.concatStringsSep "\n" hSpool.config.systemd.tmpfiles.rules)
              ))
            ) "offsiteBackup: spool door keys, forced command and tmpfiles must be rendered";
            assert lib.assertMsg (
              !(h.config.users.users ? offsite-spool)
            ) "offsiteBackup: spool.enable=false must create no spool user";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteBackup {
              nixbackup.offsiteBackup = {
                enable = true;
                cbkpPackage = null;
                recipient = recipient0;
                items = validItems;
                pg = {
                  host = "db.example.org";
                  passFile = "/run/secrets/offsite-backup-pgpass";
                };
                push.schedule = "*-*-* 04:30:00";
              };
            }) "offsiteBackup: cbkpPackage = null must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteBackup {
              nixbackup.offsiteBackup = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = recipient0;
                items = [ ];
                pg = {
                  host = "db.example.org";
                  passFile = "/run/secrets/offsite-backup-pgpass";
                };
                push.schedule = "*-*-* 04:30:00";
              };
            }) "offsiteBackup: empty items must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteBackup {
              nixbackup.offsiteBackup = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = recipient0;
                items = validItems ++ [ (lib.head validItems) ];
                pg = {
                  host = "db.example.org";
                  passFile = "/run/secrets/offsite-backup-pgpass";
                };
                push.schedule = "*-*-* 04:30:00";
              };
            }) "offsiteBackup: duplicate item names must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteBackup {
              nixbackup.offsiteBackup = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = recipient0;
                items = [
                  {
                    name = "bad-item";
                    kind = "file";
                    path = "/etc/example-unseal-key";
                    min = 256;
                    max = 65536;
                  }
                ];
                pg = {
                  host = "db.example.org";
                  passFile = "/run/secrets/offsite-backup-pgpass";
                };
                push.schedule = "*-*-* 04:30:00";
              };
            }) "offsiteBackup: an item naming unseal material must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteBackup {
              nixbackup.offsiteBackup = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = recipient0;
                items = validItems;
                pg = {
                  host = "db.example.org";
                  passFile = "/run/secrets/offsite-backup-pgpass";
                };
                spool = {
                  enable = true;
                  directory = "/var/lib/offsite-spool-test";
                  from = [ ];
                  authorizedKeys = [
                    {
                      key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAEXAMPLEKEY spool@example.org";
                    }
                  ];
                };
                push.schedule = "*-*-* 04:30:00";
              };
            }) "offsiteBackup: spool.enable with empty from must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteBackup {
              nixbackup.offsiteBackup = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = recipient0;
                items = validItems;
                pg = {
                  host = "db.example.org";
                  passFile = "/run/secrets/offsite-backup-pgpass";
                };
                push = {
                  afterUnits = [ "example-snapshot.service" ];
                  schedule = "*-*-* 04:30:00";
                };
              };
            }) "offsiteBackup: both afterUnits and schedule must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteBackup {
              nixbackup.offsiteBackup = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = recipient0;
                items = validItems;
                pg = {
                  host = "db.example.org";
                  passFile = "/run/secrets/offsite-backup-pgpass";
                };
              };
            }) "offsiteBackup: neither afterUnits nor schedule must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteBackup {
              nixbackup.offsiteBackup = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = "";
                items = validItems;
                pg = {
                  host = "db.example.org";
                  passFile = "/run/secrets/offsite-backup-pgpass";
                };
                push.schedule = "*-*-* 04:30:00";
              };
            }) "offsiteBackup: an empty recipient must be refused";
            assert lib.assertMsg
              (buildFailsWith self.nixosModules.offsiteBackup {
                nixbackup.offsiteBackup = {
                  enable = true;
                  cbkpPackage = stubCbkp;
                  recipient = recipient0;
                  items = validItems;
                  pg = {
                    host = "db.example.org";
                    passFile = "/run/secrets/offsite-backup-pgpass";
                  };
                  spool = {
                    enable = true;
                    directory = "/var/lib/offsite-spool-test";
                    from = [ "192.0.2.10" ];
                    authorizedKeys = [
                      {
                        key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAEXAMPLEKEY spool@example.org";
                        from = "";
                      }
                    ];
                  };
                  push.schedule = "*-*-* 04:30:00";
                };
              })
              "offsiteBackup: a per-key spool.authorizedKeys from = \"\" must be refused (it would render from=\"\")";
            pkgs.runCommand "nixbackup-check-offsite-backup-behaviour"
              {
                nativeBuildInputs = [
                  pkgs.coreutils
                  pkgs.jq
                ];
                inherit receiveScript;
                inherit itemsFile;
              }
              ''
                fail() { echo "FAIL - $*" >&2; exit 1; }
                jq -e '. == [ {name:"recovery-guide",kind:"text",path:"/etc/recovery-guide.txt",min:512,max:67108864}, {name:"host-keys",kind:"file",paths:["/etc/ssh/example-host_ed25519_key"],min:256,max:65536}, {name:"disk-headers",kind:"luks",published:["/var/lib/luks/example-disk.header"],min:65536,max:67108864}, {name:"master-identity",kind:"raw",path:"/etc/secrets/example-identity.age",stanza:"scrypt",min:256,max:65536}, {name:"peer-copy",kind:"spool",dir:"/var/lib/offsite-spool-test",maxAgeDays:14,min:16384,max:67108864} ]' "$itemsFile" >/dev/null || fail "the rendered ITEMS JSON does not equal the declared items"
                printf 'ciphertext' | "$receiveScript" | grep -qx received || fail "the rendered receiver script did not run cbkp offsite receive with SPOOL_DIR/MAX_BYTES/KEEP"
                echo "ok   - offsiteBackup: ITEMS JSON round-trips, receiver script runs the stub cbkp"
                echo ok > $out
              '';

          # offsiteLuks, by BEHAVIOUR: the module evaluates under both NixOS and a bare
          # system-manager-style composition (systemd.units + assertions only), the
          # rendered unit pins UMask/state/runtime directories and the declared timer,
          # and the rendered script runs against stub cbkp + stub ssh in the three
          # cases of its exit-code contract (second address answers -> 0, every
          # address 255 -> away exit 0, a refusal -> exit 1). Malformed configurations
          # are refused at eval time.
          offsite-luks-behaviour =
            let
              stubCbkp = pkgs.writeShellScriptBin "cbkp" ''
                case "''${1:-} ''${2:-}" in
                  "offsite seal")
                    [ -n "''${RUNTIME_DIRECTORY:-}" ] || { echo "RUNTIME_DIRECTORY unset" >&2; exit 1; }
                    mkdir -p "$RUNTIME_DIRECTORY/out"
                    printf 'ciphertext' > "$RUNTIME_DIRECTORY/out/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.age"
                    echo "$RUNTIME_DIRECTORY/out/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.age"
                    ;;
                  *) echo "stub cbkp: unexpected $*" >&2; exit 1 ;;
                esac
              '';
              recipient0 = "age1" + "qqqqqqqqqqqqqq" + "qqqqqqqqqqqqqq" + "qqqqqqqqqqqqqq" + "qqqqqqqqqqqqqqqq";
              validLuks = extra: {
                nixbackup.offsiteLuks = {
                  enable = true;
                  cbkpPackage = stubCbkp;
                  recipient = recipient0;
                  spool = {
                    hosts = [
                      "192.0.2.10"
                      "192.0.2.11"
                    ];
                    user = "offsite-spool";
                    knownHostsFile = "/etc/ssh/known_hosts.example";
                    sshKeyFile = "/etc/ssh/offsite-spool-key";
                  };
                }
                // extra;
              };
              h = lib.nixosSystem {
                inherit system;
                modules = [
                  self.nixosModules.offsiteLuks
                  bareStubs
                  (validLuks { })
                ];
              };
              # Bare system-manager-style composition: only the option groups the
              # module touches are declared, so any NixOS-only option it reaches
              # for (tmpfiles, users, ...) fails this evaluation.
              barePkgs = pkgs // {
                writeText = name: _text: "/bare/${name}";
                writeShellScript = name: _text: "/bare/${name}.sh";
              };
              bareSys = lib.evalModules {
                modules = [
                  {
                    options.systemd.services = lib.mkOption {
                      type = lib.types.attrsOf lib.types.attrs;
                      default = { };
                    };
                    options.systemd.timers = lib.mkOption {
                      type = lib.types.attrsOf lib.types.attrs;
                      default = { };
                    };
                    options.assertions = lib.mkOption {
                      type = lib.types.listOf lib.types.attrs;
                      default = [ ];
                    };
                  }
                  self.systemManagerModules.offsiteLuks
                  (validLuks { })
                ];
                specialArgs = {
                  pkgs = barePkgs;
                };
              };
              svc = h.config.systemd.services.nixbackup-offsite-luks;
              script = svc.serviceConfig.ExecStart;
              prepSvc =
                (lib.nixosSystem {
                  inherit system;
                  modules = [
                    self.nixosModules.offsiteLuks
                    bareStubs
                    (validLuks {
                      spool = {
                        hosts = [
                          "192.0.2.10"
                          "192.0.2.11"
                        ];
                        user = "offsite-spool";
                        knownHostsFile = "/etc/ssh/known_hosts.example";
                        prepareKeyScript = "exit 7";
                      };
                    })
                  ];
                }).config.systemd.services.nixbackup-offsite-luks;
              prepScript = prepSvc.serviceConfig.ExecStart;
              bareSvc = bareSys.config.systemd.services.nixbackup-offsite-luks;
              bareTimer = bareSys.config.systemd.timers.nixbackup-offsite-luks;
              timer = h.config.systemd.timers.nixbackup-offsite-luks;
            in
            assert lib.assertMsg
              (
                h.config.systemd.services ? nixbackup-offsite-luks
                && h.config.systemd.timers ? nixbackup-offsite-luks
                && timer.timerConfig.OnCalendar == "daily"
                && timer.timerConfig.Persistent == true
                && timer.timerConfig.RandomizedDelaySec == "1h"
                && svc.serviceConfig.UMask == "0077"
                && svc.serviceConfig.StateDirectory == [ "offsite-luks" ]
                && svc.serviceConfig.StateDirectoryMode == "0700"
                && svc.serviceConfig.RuntimeDirectory == "offsite-luks"
                && svc.serviceConfig.RuntimeDirectoryMode == "0700"
                && svc.serviceConfig.LoadCredential == [ "ssh-key:/etc/ssh/offsite-spool-key" ]
                && svc.environment.ITEMS != ""
                && svc.environment.RECIPIENT == recipient0
                && svc.environment.STATE_DIR == "/var/lib/offsite-luks"
              )
              "offsiteLuks: the NixOS evaluation must render the service with UMask, state/runtime directories, the ssh-key credential and the declared timer";
            assert lib.assertMsg
              (
                bareSvc.serviceConfig.UMask == "0077"
                && bareTimer.timerConfig.OnCalendar == "daily"
                && bareTimer.timerConfig.RandomizedDelaySec == "1h"
              )
              "offsiteLuks: the bare system-manager-style composition must evaluate the same unit and timer (systemd.units only, no NixOS-only options)";
            assert lib.assertMsg
              (
                lib.hasInfix "offsite seal" (builtins.readFile script)
                && lib.hasInfix "CREDENTIALS_DIRECTORY" (builtins.readFile script)
                && lib.hasInfix "StrictHostKeyChecking=yes" (builtins.readFile script)
                && lib.hasInfix "UserKnownHostsFile=" (builtins.readFile script)
                && lib.hasInfix "BatchMode=yes" (builtins.readFile script)
              )
              "offsiteLuks: the rendered script must seal, take the key from the credential directory and pin the spool host key";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteLuks {
              nixbackup.offsiteLuks = {
                enable = true;
                cbkpPackage = null;
                recipient = recipient0;
                spool = {
                  hosts = [ "192.0.2.10" ];
                  knownHostsFile = "/etc/ssh/known_hosts.example";
                  sshKeyFile = "/etc/ssh/offsite-spool-key";
                };
              };
            }) "offsiteLuks: cbkpPackage = null must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteLuks {
              nixbackup.offsiteLuks = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = recipient0;
                spool = {
                  hosts = [ "192.0.2.10" ];
                  knownHostsFile = "/etc/ssh/known_hosts.example";
                  sshKeyFile = "/etc/ssh/offsite-spool-key";
                  prepareKeyScript = "true";
                };
              };
            }) "offsiteLuks: both key sources set must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteLuks {
              nixbackup.offsiteLuks = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = recipient0;
                spool = {
                  hosts = [ "192.0.2.10" ];
                  knownHostsFile = "/etc/ssh/known_hosts.example";
                };
              };
            }) "offsiteLuks: neither key source set must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteLuks {
              nixbackup.offsiteLuks = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = recipient0;
                spool = {
                  hosts = [ ];
                  knownHostsFile = "/etc/ssh/known_hosts.example";
                  sshKeyFile = "/etc/ssh/offsite-spool-key";
                };
              };
            }) "offsiteLuks: empty spool.hosts must be refused";
            assert lib.assertMsg (buildFailsWith self.nixosModules.offsiteLuks {
              nixbackup.offsiteLuks = {
                enable = true;
                cbkpPackage = stubCbkp;
                recipient = recipient0;
                item.kind = "raw";
                spool = {
                  hosts = [ "192.0.2.10" ];
                  knownHostsFile = "/etc/ssh/known_hosts.example";
                  sshKeyFile = "/etc/ssh/offsite-spool-key";
                };
              };
            }) "offsiteLuks: kind = \"raw\" must be refused (seal rejects stored-as-is items)";
            pkgs.runCommand "nixbackup-check-offsite-luks-behaviour"
              {
                nativeBuildInputs = [
                  pkgs.coreutils
                  pkgs.gnugrep
                ];
                inherit script prepScript;
                cbkpStub = stubCbkp;
              }
              ''
                fail() { echo "FAIL - $*" >&2; exit 1; }
                cp "$script" ./job.sh

                mkdir -p bin outdir cred run state
                # stub ssh: answers per SSH_CASE (host@IP), the remote command must be the sealed basename, stdin the ciphertext
                cat > bin/ssh <<'STUB_SSH'
                #!/bin/sh
                host=""
                for a in "$@"; do case "$a" in *@*) host="''${a##*@}" ;; esac; done
                case " $* " in *" ''${SEALED_NAME:-} "*) : ;; *) echo "stub ssh: remote command is not the sealed filename: $*" >&2; exit 40 ;; esac
                data=$(cat)
                [ "$data" = ciphertext ] || { echo "stub ssh: stdin is not the ciphertext" >&2; exit 40; }
                case " $SSH_CASE" in *" $host=255"*) echo "stub ssh: $host unreachable" >&2; exit 255 ;; esac
                case " $SSH_CASE" in *" $host=1"*) echo "refused" >&2; exit 1 ;; esac
                exit 0
                STUB_SSH
                chmod +x bin/ssh
                sed -i "s|${stubCbkp}/bin/cbkp|$PWD/bin/cbkp|" job.sh
                # the rendered PATH starts with the real openssh bin dir; put the stub ssh first so it wins
                stubSshBin=$(grep -oE '/nix/store/[A-Za-z0-9]+-openssh-[^": ]*/bin' job.sh | head -1)
                [ -n "$stubSshBin" ] || fail "no openssh bin dir found in the rendered PATH"
                sed -i "s|$stubSshBin|$PWD/bin|" job.sh
                cat > bin/cbkp <<'STUB_CBK'
                #!/bin/sh
                case "$1 $2" in
                  "offsite seal")
                    mkdir -p "$RUNTIME_DIRECTORY/out"
                    printf 'ciphertext' > "$RUNTIME_DIRECTORY/out/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.age"
                    echo "$RUNTIME_DIRECTORY/out/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.age"
                    ;;
                  *) echo "unexpected $*" >&2; exit 1 ;;
                esac
                STUB_CBK
                chmod +x bin/cbkp
                printf 'key\n' > cred/ssh-key
                run() {
                  rm -rf outdir run; mkdir -p run state
                  env -i HOME="$PWD" PATH="$PWD/bin:${pkgs.bash}/bin:/run/current-system/sw/bin" \
                    RUNTIME_DIRECTORY="$PWD/run" STATE_DIRECTORY="$PWD/state" CREDENTIALS_DIRECTORY="$PWD/cred" \
                    ITEMS="/nonexistent-items.json" RECIPIENT="age1placeholder" STATE_DIR="$PWD/state" \
                    SSH_CASE="$1" SEALED_NAME="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.age" \
                    ${pkgs.bash}/bin/bash ./job.sh > out.log 2>&1
                }

                # 1. first address unreachable (255), second answers -> success, transport pinned
                run "192.0.2.10=255" || { cat out.log >&2; fail "second-address push did not succeed"; }
                grep -q "192.0.2.10 did not answer" out.log || fail "the 255 case was not logged as not-answered"
                grep -q "StrictHostKeyChecking=yes" job.sh || fail "host key pinning missing from the rendered script"
                [ -f run/ssh-key ] && [ "$(stat -c %a run/ssh-key)" = "600" ] || fail "the credential key was not installed 0600 in the runtime directory"
                echo "ok   - first address 255, second answers: success, credential key installed, host key pinned"

                # 2. every address away (255) -> exit 0 (the next run retries)
                run "192.0.2.10=255 192.0.2.11=255" || { cat out.log >&2; fail "all-away must exit 0"; }
                grep -q "no spool address answered" out.log || fail "the away line was not logged"
                echo "ok   - all addresses 255: away line, exit 0"

                # 3. a refusal (1) -> exit 1, never mistaken for away
                if run "192.0.2.10=1"; then fail "a refusal must fail the unit"; fi
                grep -q "refused the copy" out.log || fail "the refusal was not named"
                echo "ok   - refusal exit 1 fails the unit"

                # 4. a missing credential key must fail, never read as away (255):
                #    with no usable key every ssh attempt would 255 and the old
                #    script logged away/exit 0, hiding a broken key setup
                rm -rf outdir run cred; mkdir -p run state
                if env -i HOME="$PWD" PATH="$PWD/bin:${pkgs.bash}/bin:/run/current-system/sw/bin" \
                    RUNTIME_DIRECTORY="$PWD/run" STATE_DIRECTORY="$PWD/state" \
                    ITEMS="/nonexistent-items.json" RECIPIENT="age1placeholder" STATE_DIR="$PWD/state" \
                    SSH_CASE="" SEALED_NAME="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.age" \
                    ${pkgs.bash}/bin/bash ./job.sh > out.log 2>&1; then
                  fail "a missing ssh-key credential must fail the unit, not exit 0 as away"
                fi
                grep -q "CREDENTIALS_DIRECTORY is unset" out.log || fail "the missing-credential failure was not named"
                echo "ok   - missing ssh-key credential fails the unit (never away)"

                # 5. a failing prepareKeyScript must fail before any seal/ssh:
                #    it writes no key, so the explicit key check (and the wrapped
                #    fragment) must stop the run, not fall through to the 255 loop
                cp "$prepScript" ./prep.sh
                sed -i "s|${stubCbkp}/bin/cbkp|$PWD/bin/cbkp|" prep.sh
                prepSshBin=$(grep -oE '/nix/store/[A-Za-z0-9]+-openssh-[^": ]*/bin' prep.sh | head -1)
                [ -n "$prepSshBin" ] || fail "no openssh bin dir found in the rendered prepare script"
                sed -i "s|$prepSshBin|$PWD/bin|" prep.sh
                rm -rf outdir run; mkdir -p run state
                if env -i HOME="$PWD" PATH="$PWD/bin:${pkgs.bash}/bin:/run/current-system/sw/bin" \
                    RUNTIME_DIRECTORY="$PWD/run" STATE_DIRECTORY="$PWD/state" \
                    ITEMS="/nonexistent-items.json" RECIPIENT="age1placeholder" STATE_DIR="$PWD/state" \
                    SSH_CASE="" SEALED_NAME="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.age" \
                    ${pkgs.bash}/bin/bash ./prep.sh > out.log 2>&1; then
                  fail "a failing prepareKeyScript must fail the unit"
                fi
                grep -q "prepareKeyScript failed" out.log || fail "the prepareKeyScript failure was not named"
                echo "ok   - failing prepareKeyScript fails the unit before sealing"

                echo "ok   - offsiteLuks: seal + pinned SSH push, three-case exit-code contract holds"
                echo ok > $out
              '';
        }
      );

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt-rfc-style);
    };
}
