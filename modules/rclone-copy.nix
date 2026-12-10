# SPDX-License-Identifier: MIT OR Apache-2.0
#
# nixbackup.rcloneCopy -- a readable copy of an S3 bucket (optionally behind an rclone crypt layer) on a local file system.
#
# Each job copies the bucket's files into `destination`, decrypted when `crypt` is set, so the copy opens without rclone, the
# bucket or its keys. One run per schedule (nixbackup-rclone-copy-<name>.service and its timer):
#
#   0. Optional, with `vfsCache` (crypt only): files that an rclone mount of the same bucket holds COMPLETE and UPLOADED in its VFS
#      cache are taken from there instead of being downloaded again (scripts/rclone-copy/seed.py, as root: the cache is the
#      mount's). They are staged in `<destination>/.nixbackup-seed`, and each is proven against the bucket with `rclone cryptcheck`
#      (it encrypts the local file with the nonce of the bucket's object and compares the object's MD5; it reads the object's
#      header, never its data). Only a proven file is linked to its place in the copy; a file that differs, or whose object carries
#      no MD5, is deleted from the stage and downloaded in step 1. A file already in the copy is never taken from the cache.
#   1. `rclone copy` from the bucket into `destination`. The copy only ever ADDS or UPDATES: a file deleted from the bucket stays
#      here, a file changed in the bucket is replaced here. Nothing in `destination` is ever deleted, so a clean-up of the bucket
#      never reaches the copy. Interrupted downloads go to temporary names and never appear under a file's real name. Its report
#      (--combined) names EVERY file of the bucket with what the copy found: "=" here with the same size and modification time,
#      "+" new, "*" replaced ("-": only here, kept). Any other line (an error, or a name with a line break) fails the run.
#   2. The proof: every file that arrived (new or replaced), and every file an earlier failed run left unproven
#      (`<stateDir>/unproven`, kept until proven), is compared with its object in the bucket. With crypt, `rclone cryptcheck`
#      encrypts the local file with the nonce of the object (read from its 32-byte header) and compares the result's MD5 with the
#      object's MD5; without crypt, `rclone check` compares the MD5 of both sides. An object that carries no MD5 is downloaded again
#      and compared byte by byte (`rclone check --download`). A file that differs fails the run and stays unproven. A file the
#      copy found unchanged ("=") was proven in the run it arrived in, and has the same size and modification time as its object.
#   3. The counts of both sides (files and bytes of the bucket, files and bytes of the copy, files taken from the cache, files
#      proven and files re-read in full) go to the journal and to `<stateDir>/summary`.
#
# LISTING. Steps 1 and 3 each list the bucket once, with --fast-list (one recursive listing, 1000 keys per request, instead of
# one listing per directory): about 2 x ceil(objects / 1000) list requests per run. Steps 0 and 2 add one HEAD and one ranged GET
# (the 32-byte crypt header) per file they prove, and step 2 one full GET per arrived object without MD5.
#
# PRIORITY. The verification processes (cryptcheck, check --download) run at idle CPU and IO priority (nice 19, SCHED_IDLE, IO class idle),
# like nixbackup's other verifiers; the copies (cache and download) run at the unit's normal priority.
#
# FAILS LOUD. The run fails, and writes `<stateDir>/failed` (a bare epoch) instead of `<stateDir>/verified`, when:
#   - `destination` is not a mount point (requireMountpoint): a dataset that failed to mount is never written through;
#   - rclone reports any error in the copy or the proof (rclone's exit code), or a file that arrived differs from its object;
#   - a name in the bucket cannot be decrypted (crypt `strict_names`: a wrong password or a foreign object is an error, never a
#     silently skipped file);
#   - the bucket lists no file while the copy holds files (a wrong bucket, prefix or key that still lists), unless allowEmptySource;
#   - the staging directory holds anything the job did not stage, or a copy creates it (the bucket holds the name .nixbackup-seed):
#     nothing there is deleted.
# `<stateDir>/verified` is written only after all of it held; `monitorTargets` hands it to nixbackup.monitor (kind "stampfile").
#
# CREDENTIALS. The module stores none. `credentials.*` name FILES holding one value each (the S3 key pair; the crypt password and
# salt in plain form); they may be root-only: systemd hands them to the job through LoadCredential, so the job may run as an
# unprivileged user. The job writes the rclone configuration into its RuntimeDirectory (tmpfs, mode 0700, removed by systemd when the
# unit stops, also on failure) and passes it with --config: no value is ever in the store, the journal, the environment or a command
# line. The crypt password and salt are obscured for rclone with `rclone obscure -` from stdin (rclone's obscuring is reversible: the
# file is as secret as the plain values, and lives exactly as long as the run). Producing and removing the source files is the
# caller's (e.g. a oneshot that decrypts them just before the job and an ExecStopPost that removes them).
#
# HISTORY is not this module's job. `destination` is meant to be a dataset whose snapshots are taken by whatever snapshots your
# backups (znapzend, sanoid, ...); they hold the earlier version of a file the bucket replaced. The module never snapshots or prunes.
#
# OWNERSHIP. The job runs as `user`:`group`; at every start, as root and after the mount point check, the top directory of
# `destination` is given to them with mode 0700. Files and directories are created with the job's UMask (0077).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixbackup.rcloneCopy;
  esc = lib.escapeShellArg;
  unitOf = name: "nixbackup-rclone-copy-${name}";
  stateOf = name: "/var/lib/nixbackup-rclone-copy/${name}";

  job = lib.types.submodule {
    options = {
      remote = {
        provider = lib.mkOption {
          type = lib.types.str;
          default = "Other";
          example = "Mega";
          description = "rclone's s3 provider (AWS, Cloudflare, Mega, Other, ...).";
        };
        endpoint = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "https://s3.example.org";
          description = "S3 endpoint URL; null = none.";
        };
        region = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "S3 region; null = none.";
        };
        bucket = lib.mkOption {
          type = lib.types.str;
          example = "media";
          description = "The bucket, optionally bucket/prefix.";
        };
        extraConfig = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
          example = {
            list_version = "2";
          };
          description = "More options of the s3 remote, as rclone config keys.";
        };
      };

      crypt = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.submodule {
            options = {
              filenameEncryption = lib.mkOption {
                type = lib.types.enum [
                  "standard"
                  "obfuscate"
                  "off"
                ];
                default = "standard";
                description = "rclone crypt filename_encryption, as the bucket was written.";
              };
              directoryNameEncryption = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "rclone crypt directory_name_encryption, as the bucket was written.";
              };
            };
          }
        );
        default = null;
        description = "The rclone crypt layer the bucket was written through (one encrypted object per file); null = copy the objects as they are.";
      };

      credentials = {
        accessKeyIdFile = lib.mkOption {
          type = lib.types.str;
          example = "/run/secrets/media-copy/access-key-id";
          description = "File holding the S3 access key id (read through a systemd credential; may be root-only).";
        };
        secretAccessKeyFile = lib.mkOption {
          type = lib.types.str;
          example = "/run/secrets/media-copy/secret-access-key";
          description = "File holding the S3 secret access key.";
        };
        cryptPasswordFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "/run/secrets/media-copy/crypt-password";
          description = "File holding the crypt password, plain (not obscured). Required with `crypt`.";
        };
        cryptSaltFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "/run/secrets/media-copy/crypt-salt";
          description = "File holding the crypt salt (rclone's password2), plain. Required with `crypt`.";
        };
      };

      destination = lib.mkOption {
        type = lib.types.str;
        example = "/tank/backups/files/media";
        description = "The local directory that receives the files at their paths in the bucket; normally a dataset's mount point.";
      };

      requireMountpoint = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Refuse to run unless `destination` is a mount point, so a failed mount cannot fill the parent file system.";
      };

      user = lib.mkOption {
        type = lib.types.str;
        description = "The user the job runs as; it owns the copy. The module creates no user.";
      };

      group = lib.mkOption {
        type = lib.types.str;
        description = "The group the job runs as.";
      };

      schedule = lib.mkOption {
        type = lib.types.str;
        default = "daily";
        example = "01:00";
        description = "systemd OnCalendar of the run (Persistent: a missed run is made up at the next boot).";
      };

      runMinutes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 60;
        description = "The run time assumed for the arrival proof's limit until a run has been measured.";
      };

      vfsCache = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/var/cache/rclone/media";
        description = ''
          The --cache-dir of an rclone mount (--vfs-cache-mode full or writes) of the SAME crypt remote, mounted at its root; null =
          download everything. Files the mount holds complete and uploaded are taken from its cache instead of being downloaded,
          each proven against the bucket by `rclone cryptcheck` first (see the module header). The cache must hold exactly one
          remote directory below vfsMeta/ (the mount's), unless `vfsCacheRemote` names it. Read as root. Requires `crypt`.
        '';
      };

      vfsCacheRemote = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "media";
        description = ''
          The name of the mounted remote: the mount's directory inside `vfsCache` (below vfs/ and vfsMeta/; the mount is of the
          remote's root, so its paths are the bucket's). The mount must read that remote from a configuration file: rclone names a
          remote set from RCLONE_CONFIG_<NAME>_* variables "<name>{hash}", and the hash changes whenever an obscured password does. Null = the only directory below vfsMeta/ (with several, nothing is taken
          from the cache).
        '';
      };

      allowEmptySource = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Accept a bucket that lists no file while the copy holds files. False fails such a run: it is the signature of a wrong bucket, prefix or key.";
      };

      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.rclone;
        defaultText = lib.literalExpression "pkgs.rclone";
        description = "rclone.";
      };

      transfers = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "rclone --transfers (files downloaded at a time); null keeps rclone's default.";
      };

      extraArgs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "More flags for `rclone copy`.";
      };

      maxAgeHours = lib.mkOption {
        type = lib.types.ints.positive;
        default = 26;
        description = "Freshness deadline of the verdict in `monitorTargets` (a daily run plus its duration).";
      };
    };
  };

  # the rclone remotes inside the generated configuration
  base = "source-s3";
  top = "source";

  prepare =
    name: j:
    pkgs.writeShellScript "${unitOf name}-prepare" ''
      set -u
      export PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.util-linux
        ]
      }
      dest=${esc j.destination}
      ${lib.optionalString j.requireMountpoint ''
        if ! mountpoint -q "$dest"; then
          echo "${unitOf name}: $dest is not a mount point; refusing to write" >&2
          date +%s > "$STATE_DIRECTORY/failed" && chown ${esc "${j.user}:${j.group}"} "$STATE_DIRECTORY/failed"
          exit 1
        fi
      ''}
      mkdir -p "$dest" && chown ${esc "${j.user}:${j.group}"} "$dest" && chmod 0700 "$dest"
    '';

  stageName = ".nixbackup-seed";
  seedScript = ../scripts/rclone-copy/seed.py;
  seed =
    name: j:
    pkgs.writeShellScript "${unitOf name}-seed" ''
      set -u
      export PATH=${lib.makeBinPath [ pkgs.coreutils ]}
      ${pkgs.python3}/bin/python3 -I ${seedScript} ${esc j.vfsCache} ${esc j.destination} ${esc "${j.destination}/${stageName}"} \
        "$STATE_DIRECTORY/seed-list" ${esc j.user} ${esc j.group} ${
          esc (if j.vfsCacheRemote == null then "" else j.vfsCacheRemote)
        } || {
        date +%s > "$STATE_DIRECTORY/failed" && chown ${esc "${j.user}:${j.group}"} "$STATE_DIRECTORY/failed"
        exit 1
      }
    '';

  script =
    name: j:
    pkgs.writeShellScript (unitOf name) ''
      set -uo pipefail
      export PATH=${
        lib.makeBinPath [
          j.package
          pkgs.coreutils
          pkgs.findutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.gnused
          pkgs.jq
          pkgs.util-linux
        ]
      }
      # every rclone call names a configuration (the job's file with --config; /dev/null for `rclone obscure`), so rclone never
      # searches a home directory or a configuration file of its own
      export RCLONE_CONFIG=/dev/null
      unit=${esc (unitOf name)}
      dest=${esc j.destination}
      state="$STATE_DIRECTORY"
      run="$RUNTIME_DIRECTORY"
      conf="$run/rclone.conf"
      umask 077

      ok=0
      finish() {
        rm -f "$conf"
        if [ "$ok" = 1 ]; then
          date +%s > "$state/.verified.tmp" && mv -f "$state/.verified.tmp" "$state/verified" && rm -f "$state/failed"
        else
          date +%s > "$state/failed"
          echo "$unit: FAILED; the last verified copy stays as it was" >&2
        fi
      }
      trap finish EXIT
      fail() { echo "$unit: $*" >&2; exit 1; }

      ${lib.optionalString j.requireMountpoint ''
        mountpoint -q "$dest" || fail "$dest is not a mount point; refusing to write"
      ''}
      [ -d "$dest" ] && [ -w "$dest" ] || fail "$dest is not a writable directory"

      # load <variable> <credential>: one value of a credential file into a shell variable (never an argument, never exported)
      load() {
        local f="''${CREDENTIALS_DIRECTORY:-}/$2"
        [ -s "$f" ] || fail "the credential $2 is missing or empty"
        printf -v "$1" '%s' "$(< "$f")"
        case "''${!1}" in *$'\n'*) fail "the credential $2 holds more than one line" ;; esac
      }
      load access_key_id access-key-id
      load secret_access_key secret-access-key
      ${lib.optionalString (j.crypt != null) ''
        load crypt_password crypt-password
        load crypt_salt crypt-salt
        # plain in, obscured for rclone (stdin; printf is a shell builtin)
        crypt_password=$(printf '%s\n' "$crypt_password" | rclone obscure -) && [ -n "$crypt_password" ] || fail "rclone obscure failed"
        crypt_salt=$(printf '%s\n' "$crypt_salt" | rclone obscure -) && [ -n "$crypt_salt" ] || fail "rclone obscure failed"
      ''}

      {
        printf '[%s]\n' ${base}
        printf 'type = s3\n'
        printf 'provider = %s\n' ${esc j.remote.provider}
        ${lib.optionalString (
          j.remote.endpoint != null
        ) "printf 'endpoint = %s\\n' ${esc j.remote.endpoint}"}
        ${lib.optionalString (j.remote.region != null) "printf 'region = %s\\n' ${esc j.remote.region}"}
        # a key limited to one bucket can neither HEAD nor create it
        printf 'no_check_bucket = true\n'
        ${lib.concatStrings (
          lib.mapAttrsToList (k: v: "printf '%s = %s\\n' ${esc k} ${esc v}\n") j.remote.extraConfig
        )}
        printf 'access_key_id = %s\n' "$access_key_id"
        printf 'secret_access_key = %s\n' "$secret_access_key"
        ${lib.optionalString (j.crypt != null) ''
          printf '\n[%s]\n' ${top}
          printf 'type = crypt\n'
          printf 'remote = %s\n' ${esc "${base}:${j.remote.bucket}"}
          printf 'filename_encryption = %s\n' ${esc j.crypt.filenameEncryption}
          printf 'directory_name_encryption = %s\n' ${lib.boolToString j.crypt.directoryNameEncryption}
          # a name that does not decrypt is an error, never a silently skipped file
          printf 'strict_names = true\n'
          printf 'password = %s\n' "$crypt_password"
          printf 'password2 = %s\n' "$crypt_salt"
        ''}
      } > "$conf" || fail "cannot write the rclone configuration"
      unset access_key_id secret_access_key ${
        lib.optionalString (j.crypt != null) "crypt_password crypt_salt"
      }

      src=${esc (if j.crypt == null then "${base}:${j.remote.bucket}" else "${top}:")}
      rc_() { rclone --config "$conf" --cache-dir "$run/cache" "$@"; }
      # the verifiers run at idle CPU and IO priority
      idle() { nice -n 19 chrt --idle 0 ionice -c 3 "$@"; }
      stage="$dest"/${stageName}
      seeded=0 seeded_bytes=0

      ${lib.optionalString (j.vfsCache != null) ''
        # 0. the files staged from the mount's cache (the seed step, as root): each proven against the bucket, then linked into place
        rejected=0
        if [ -s "$state/seed-list" ]; then
          one="$run/one" log="$run/cryptcheck.log" combined="$run/cryptcheck.combined"
          while IFS= read -r p; do
            [ -n "$p" ] || continue
            printf '%s\n' "$p" > "$one"
            rm -f "$log" "$combined"
            # proven = cryptcheck passed, reported the file as matching, and had a hash to match (an object without MD5 is "=" too)
            if idle rclone --config "$conf" --cache-dir "$run/cache" cryptcheck "$stage" "$src" --one-way --files-from-raw "$one" \
                 --combined "$combined" --log-file "$log" --log-level NOTICE \
               && grep -qxF "= $p" "$combined" && ! grep -q 'hashes could not be checked' "$log" \
               && mkdir -p -- "$(dirname -- "$dest/$p")" && ln -- "$stage/$p" "$dest/$p"; then
              seeded=$((seeded + 1)) seeded_bytes=$((seeded_bytes + $(stat -c %s -- "$stage/$p")))
            else
              rejected=$((rejected + 1))
              echo "$unit: not taken from the cache (not proven against the bucket, or already present): $p"
            fi
            rm -f -- "$stage/$p"
          done < "$state/seed-list"
          rm -f "$one" "$log" "$combined"
        fi
        if [ -d "$stage" ]; then
          find "$stage" -depth -type d -empty -delete
          [ ! -e "$stage" ] || fail "$stage still holds files after the proof; nothing there is deleted"
        fi
        echo "$unit: taken from the cache: $seeded files ($seeded_bytes bytes), proven against the bucket; not taken: $rejected"
      ''}

      # 1. the copy: adds and updates, never deletes; its report names every file of the bucket and what the copy found
      rm -f "$run/copy.combined"
      rc_ copy "$src" "$dest" --fast-list --combined "$run/copy.combined" --log-level INFO --stats-one-line --stats 5m \
        ${
          lib.optionalString (j.transfers != null) "--transfers ${toString j.transfers}"
        } ${lib.escapeShellArgs j.extraArgs} \
        || fail "rclone copy reported errors (exit $?)"
      ${lib.optionalString (j.vfsCache != null) ''
        [ ! -e "$stage" ] || fail "the bucket holds ${stageName}, the name this job reserves for its staging directory; rename it in the bucket"
      ''}

      # 2. the proof of what arrived: compared with its object in the bucket (see the module header)
      [ -f "$run/copy.combined" ] || fail "rclone copy wrote no report"
      if grep -qv '^[=+*-] ' "$run/copy.combined"; then
        grep -v '^[=+*-] ' "$run/copy.combined" | head -20 >&2
        fail "the copy report holds lines that are no file result (an error, or a name with a line break)"
      fi
      unproven="$state/unproven"
      # what arrived is unproven until the proof below passed, also when this run fails before it
      { [ ! -f "$unproven" ] || cat "$unproven"; sed -n 's/^[+*] //p' "$run/copy.combined"; } | LC_ALL=C sort -u > "$state/.unproven.tmp"
      mv -f "$state/.unproven.tmp" "$unproven"
      # only what the bucket still holds can be compared (a file it deleted since stays in the copy, with nothing to prove against)
      sed -n 's/^[=+*] //p' "$run/copy.combined" | LC_ALL=C sort -u > "$run/in-bucket"
      LC_ALL=C comm -12 "$unproven" "$run/in-bucket" > "$run/prove"
      proven=0 reread=0
      if [ -s "$run/prove" ]; then
        rm -f "$run/prove.combined" "$run/prove.log"
        idle rclone --config "$conf" --cache-dir "$run/cache" ${if j.crypt != null then "cryptcheck" else "check"} "$dest" "$src" --one-way \
            --files-from-raw "$run/prove" --combined "$run/prove.combined" --use-json-log --log-level DEBUG --log-file "$run/prove.log"
        rcp=$?
        if [ "$rcp" != 0 ] || [ "$(grep -c '^= ' "$run/prove.combined")" != "$(wc -l < "$run/prove")" ]; then
          grep -v '^= ' "$run/prove.combined" | head -20 >&2
          jq -r 'select(.level == "error") | "\(.object // "-"): \(.msg)"' "$run/prove.log" 2>/dev/null | head -20 >&2
          fail "the proof failed (exit $rcp): files that arrived differ from their objects in the bucket, or were not compared; they stay unproven"
        fi
        # an object without MD5 matched without a comparison: downloaded again and compared byte by byte
        jq -r 'select(.msg == "OK - could not check hash") | .object' "$run/prove.log" > "$run/reread"
        if [ -s "$run/reread" ]; then
          idle rclone --config "$conf" --cache-dir "$run/cache" check "$src" "$dest" --download --one-way --files-from-raw "$run/reread" \
              --log-level NOTICE \
            || fail "files that arrived differ from their objects in the bucket (compared byte by byte: their objects carry no MD5); they stay unproven"
          reread=$(wc -l < "$run/reread")
        fi
        proven=$(wc -l < "$run/prove")
      fi
      : > "$unproven"
      echo "$unit: proven against the bucket: $proven files that arrived ($reread of them downloaded again and compared byte by byte: no MD5)"

      # 3. the counts of both sides
      size=$(rc_ size "$src" --fast-list --json) || fail "rclone size failed"
      src_files=$(jq -r .count <<< "$size") src_bytes=$(jq -r .bytes <<< "$size")
      read -r dst_files dst_bytes < <(find "$dest" -type f -printf '%s\n' | awk '{ n++; s += $1 } END { printf "%d %d\n", n, s }')
      if [ "$src_files" = 0 ] && [ "$dst_files" != 0 ]; then
        ${
          if j.allowEmptySource then
            ''echo "$unit: the bucket lists no file; the copy keeps its $dst_files files (allowEmptySource)"''
          else
            ''fail "the bucket lists no file while the copy holds $dst_files: a wrong bucket, prefix or key? (allowEmptySource accepts it)"''
        }
      fi
      printf 'source_files=%s source_bytes=%s copy_files=%s copy_bytes=%s cache_files=%s cache_bytes=%s proven_files=%s reread_files=%s\n' \
        "$src_files" "$src_bytes" "$dst_files" "$dst_bytes" "$seeded" "$seeded_bytes" "$proven" "$reread" | tee "$state/summary"
      ok=1
      echo "$unit: copy complete and verified"
    '';
in
{
  options.nixbackup.rcloneCopy = {
    jobs = lib.mkOption {
      type = lib.types.attrsOf job;
      default = { };
      description = "Named copies; each becomes nixbackup-rclone-copy-<name>.service and its timer.";
    };

    monitorTargets = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      description = "Derived: one nixbackup.monitor stampfile target per job, `rclone-copy-<name>` (merge it into nixbackup.monitor.targets).";
      default = lib.mapAttrs' (
        name: j:
        lib.nameValuePair "rclone-copy-${name}" {
          kind = "stampfile";
          inherit (j) maxAgeHours;
          paths = [ "${stateOf name}/verified" ];
        }
      ) cfg.jobs;
    };
  };

  imports = [ ./backups.nix ];

  config = lib.mkIf (cfg.jobs != { }) {
    # arrival proof: this run's verdict is `verified` (written only after the copy was proven against the bucket) and the copy still
    # holds what the run counted, and at least as many files as the bucket listed
    nixbackup.backups = lib.mapAttrs' (name: j: lib.nameValuePair "rclone-copy-${name}" {
      unit = "nixbackup-rclone-copy-${name}";
      inherit (j) runMinutes;
      proof = pkgs.writeShellScript "rclone-copy-${name}-proof" ''
        set -uo pipefail
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.gnused ]}
        state=/var/lib/nixbackup-rclone-copy/${name}
        for f in verified summary; do
          [ -e "$state/$f" ] && [ "$(stat -c %Y "$state/$f")" -ge "$1" ] || { echo "rclone-copy ${name}: no $f of this run" >&2; exit 1; }
        done
        val() { tr ' ' '\n' < "$state/summary" | sed -n "s/^$1=//p"; }
        read -r files bytes < <(find ${lib.escapeShellArg j.destination} -type f -printf '%s\n' | awk '{ n++; s += $1 } END { printf "%d %d\n", n, s }')
        [ "$files" = "$(val copy_files)" ] && [ "$bytes" = "$(val copy_bytes)" ] \
          || { echo "rclone-copy ${name}: the copy holds $files files / $bytes bytes, the run counted $(val copy_files) / $(val copy_bytes)" >&2; exit 1; }
        [ "$files" -ge "$(val source_files)" ] || { echo "rclone-copy ${name}: the copy holds fewer files than the bucket listed" >&2; exit 1; }
      '';
    }) cfg.jobs;


    assertions = lib.concatLists (
      lib.mapAttrsToList (name: j: [
        {
          assertion =
            j.crypt == null || (j.credentials.cryptPasswordFile != null && j.credentials.cryptSaltFile != null);
          message = "nixbackup.rcloneCopy.jobs.${name}: crypt needs credentials.cryptPasswordFile and credentials.cryptSaltFile";
        }
        {
          assertion = j.vfsCache == null || j.crypt != null;
          message = "nixbackup.rcloneCopy.jobs.${name}.vfsCache needs crypt (the files of the cache are proven with rclone cryptcheck)";
        }
        {
          assertion = lib.hasPrefix "/" j.destination && j.destination != "/";
          message = "nixbackup.rcloneCopy.jobs.${name}.destination must be an absolute path below /";
        }
      ]) cfg.jobs
    );

    systemd.services = lib.mapAttrs' (
      name: j:
      lib.nameValuePair (unitOf name) {
        description = "Readable copy of the bucket ${j.remote.bucket}${
          lib.optionalString (j.crypt != null) " (decrypted)"
        } into ${j.destination} (nixbackup.rcloneCopy.${name})";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        unitConfig.RequiresMountsFor = [ j.destination ];
        # timer-driven and possibly long: a switch must never start, stop or wait for it
        restartIfChanged = false;
        stopIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          User = j.user;
          Group = j.group;
          UMask = "0077";
          StateDirectory = "nixbackup-rclone-copy/${name}";
          StateDirectoryMode = "0755";
          RuntimeDirectory = unitOf name;
          RuntimeDirectoryMode = "0700";
          LoadCredential = [
            "access-key-id:${j.credentials.accessKeyIdFile}"
            "secret-access-key:${j.credentials.secretAccessKeyFile}"
          ]
          ++ lib.optionals (j.crypt != null) [
            "crypt-password:${j.credentials.cryptPasswordFile}"
            "crypt-salt:${j.credentials.cryptSaltFile}"
          ];
          # `+`: as root, before the job: the mount point check and the owner of the top directory; then the files of the mount's
          # cache (root-only) are staged
          ExecStartPre = [ "+${prepare name j}" ] ++ lib.optional (j.vfsCache != null) "+${seed name j}";
          ExecStart = script name j;
          # sandbox: it reads the network and writes one directory
          ReadWritePaths = [ j.destination ];
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          NoNewPrivileges = true;
          ProtectKernelTunables = true;
          ProtectControlGroups = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
            "AF_NETLINK"
          ];
          CapabilityBoundingSet = "";
        };
      }
    ) cfg.jobs;

    systemd.timers = lib.mapAttrs' (
      name: j:
      lib.nameValuePair (unitOf name) {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = j.schedule;
          Persistent = true;
        };
      }
    ) cfg.jobs;
  };
}
