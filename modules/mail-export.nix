# SPDX-License-Identifier: MIT OR Apache-2.0
#
# nixbackup.mailExport -- a portable, tool-neutral export of a mail server.
#
# Mail, calendars and contacts are copied out of an IMAP + CalDAV + CardDAV
# server into plain files that any program can open without the server:
#
#   <rootDir>/current/<account>/Maildir/...          mbsync (isync), a Maildir mirror
#   <rootDir>/current/<account>/calendars/<c>/*.ics  vdirsyncer, one file per event
#   <rootDir>/current/<account>/contacts/<a>/*.vcf   vdirsyncer, one file per card
#   <rootDir>/full/<YYYY-MM>/<account>/...           the monthly full copy, same layout
#   <rootDir>/state/                                 stamps and vdirsyncer status
#
# Two jobs, one script, one lock:
#   daily  pulls only what changed into `current/` (mbsync keeps its UID state
#          beside each Maildir; vdirsyncer keeps etags in state/). What happens to
#          a message the server deleted is `mirrorDeletions`:
#            false (default)  it stays in `current/` (Sync Pull New Flags, no Gone,
#                             Expunge None): the export only ever grows.
#            true             it disappears from `current/` as well (Sync Pull New
#                             Gone Flags, ExpungeSolo Near): `current/` is a mirror
#                             of the server NOW; what was deleted lives on in the
#                             snapshots of the dataset and in the monthly full copies.
#          Either way a folder the server removed is removed here once it is empty
#          (Remove Near; mbsync never removes a non-empty one), never as an error.
#          Events and cards are always mirrored: vdirsyncer cannot express keeping
#          what the server deleted, so the snapshots below are their history.
#   full   once a month downloads EVERYTHING again from scratch into a new
#          directory `full/<YYYY-MM>`. It shares no state with `current/`, so it
#          is an independent copy that also proves the whole server can still be
#          read end to end. It is built in `full/.<YYYY-MM>.partial` and renamed
#          on success, so a half copy never looks like a finished one.
#
# History is NOT this module's job. The export directory is meant to be a ZFS
# dataset whose snapshots are taken by whatever already snapshots your backups
# (znapzend, sanoid, ...); that is how a message deleted by mistake last
# Tuesday is still here. The module never snapshots and never prunes snapshots.
# It prunes monthly full copies only if `fullKeep` is set (default: unset, keep all).
#
# Credentials: ONE export identity is the intended shape (a user with the
# server's "act on behalf of another user" permission), used as `loginTemplate`,
# e.g. "@ACCOUNT@%mailexport" for Stalwart, or "@ACCOUNT@%@MASTER@" with the
# master's name read at run time from `masterUserFile`. Its password is read from
# `passwordFile` through systemd LoadCredential, so the files may be root-only and
# the job still runs as an unprivileged user. Each account is exported into its
# own tree; `imap.excludeMailboxes` keeps folders that other accounts share with
# the login out of it, so every folder is exported once, under its owner. An
# account may override the login and the password file when a server has no such
# identity (per-account app passwords).
#
# The server is only read: mbsync syncs Pull only (BODY.PEEK, so not even \Seen changes) and
# expunges and removes on the near side only; both DAV storages are `read_only`, so a local
# change is never sent to it (a deleted local file comes back one run later). The login
# needs read access only.
#
# Success is proven, not assumed: the stamp files hold a bare epoch and are
# written only after EVERY account finished clean. Point nixbackup.monitor at
# them (kind = "stampfile"). One failing account does not stop the others, but
# it keeps the stamp from advancing, so the monitor goes red. One thing is retried: an IMAP connection that was made and then lost
# (mbsync prints "Socket error: ..." or "IMAP error: unexpected EOF") is opened once more for that account, and the sync resumes from
# mbsync's own state. A refused login, a refused connection or a second drop fail the account at once and stay as loud as before.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixbackup.mailExport;

  accountType = lib.types.submodule (
    { name, ... }:
    {
      options = {
        login = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Login for this account. Null: `loginTemplate` with @ACCOUNT@
            replaced by the account name.
          '';
        };
        passwordFile = lib.mkOption {
          type = lib.types.nullOr lib.types.path;
          default = null;
          description = "Password file of this account. Null: the module's `passwordFile`.";
        };
        mail = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Mirror this account's mailboxes.";
        };
        dav = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Mirror this account's calendars and contacts.";
        };
        directory = lib.mkOption {
          type = lib.types.str;
          default = name;
          description = "Directory name below current/ and full/<month>/. Defaults to the attribute name.";
        };
      };
    }
  );

  # one shell line per account; the values are shell-escaped
  accountLines = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      name: a:
      let
        login = if a.login != null then a.login else lib.replaceStrings [ "@ACCOUNT@" ] [ name ] cfg.loginTemplate;
        pwFile = if a.passwordFile != null then a.passwordFile else cfg.passwordFile;
      in
      "export_account ${
        lib.escapeShellArgs [
          a.directory
          login
          (toString pwFile)
          (if a.mail then "1" else "0")
          (if a.dav then "1" else "0")
          # the DAV path pieces are per account name, not per login
          (lib.replaceStrings [ "@ACCOUNT@" ] [ name ] cfg.dav.calendarPath)
          (lib.replaceStrings [ "@ACCOUNT@" ] [ name ] cfg.dav.contactPath)
        ]
      }"
    ) cfg.accounts
  );

  # credentials handed to the unit: the shared file and every per-account override
  credentialFiles =
    lib.optional (cfg.passwordFile != null) "pw-shared:${toString cfg.passwordFile}"
    ++ lib.optional (cfg.masterUserFile != null) "master-user:${toString cfg.masterUserFile}"
    ++ lib.concatLists (
      lib.mapAttrsToList (
        name: a: lib.optional (a.passwordFile != null) "pw-${name}:${toString a.passwordFile}"
      ) cfg.accounts
    );

  script = pkgs.writeShellApplication {
    name = "nixbackup-mail-export";
    runtimeInputs = [
      pkgs.isync
      pkgs.vdirsyncer
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnugrep
      pkgs.util-linux # flock, mountpoint
    ];
    text = ''
      mode="''${1:?usage: nixbackup-mail-export daily|full}"
      root=${lib.escapeShellArg (toString cfg.rootDir)}
      umask 077

      ${lib.optionalString cfg.requireMountpoint ''
        # a dataset that failed to mount must not let a backup land on the root filesystem
        mountpoint -q "$root" || { echo "$root is not a mountpoint; refusing to write" >&2; exit 1; }
      ''}
      mkdir -p "$root/current" "$root/full" "$root/state"
      exec 9>"$root/state/lock"
      flock 9

      month=$(date +%Y-%m)
      case "$mode" in
        daily) dest="$root/current"; statedir="$root/state/vdirsyncer" ;;
        full)
          dest="$root/full/.$month.partial"
          statedir="$dest/.vdirsyncer-state"
          if [ -e "$root/full/$month" ]; then
            echo "full copy $month exists already; nothing to do"; exit 0
          fi
          rm -rf "$dest"
          mkdir -p "$dest"
          ;;
        *) echo "unknown mode $mode" >&2; exit 2 ;;
      esac

      work=$(mktemp -d)
      trap 'rm -rf "$work"' EXIT
      failed=""

      # One mbsync run of one account, with ONE new connection when the first one dropped. isync has no retry setting of its own (its
      # `Timeout` only bounds a single connect or read), and its exit status is 1 for every kind of failure, so the event is read from
      # what it prints: a connection that was made and then lost is "Socket error: ..." (TLS handshake, read, write, timeout) or
      # "IMAP error: unexpected EOF" / "unexpected BYE". Anything else (a refused login, a refused connection, a bad configuration, a
      # server error) fails at once: a second try cannot change it, and it is exactly what the night must report. The second run
      # resumes: mbsync keeps its sync state (and a journal) beside each Maildir, so what the first run stored is not fetched again.
      # A second drop fails the account like any other failure, loudly, through $failed.
      mbsync_account() {
        local rc=0 err="$work/mbsync.err"
        mbsync -c "$work/mbsyncrc" src 2> "$err" || rc=$?
        cat "$err" >&2
        if [ "$rc" != 0 ] && grep -Eq '^(Socket error|IMAP error: unexpected (EOF|BYE))' "$err"; then
          echo "mbsync: the connection for $1 was lost; reconnecting once (the sync resumes from its state)" >&2
          rc=0
          mbsync -c "$work/mbsyncrc" src 2> "$err" || rc=$?
          cat "$err" >&2
        fi
        return "$rc"
      }

      export_account() {
        local dir="$1" login="$2" pwfile="$3" mail="$4" dav="$5" calpath="$6" cardpath="$7"
        local out="$dest/$dir" cred
        # the credential name is what LoadCredential called the file
        cred="$CREDENTIALS_DIRECTORY/$(credname "$pwfile")"
        # @MASTER@: the impersonating user, read at run time (masterUserFile), so its name stays out of the store
        if [[ $login == *@MASTER@* ]]; then
          login=''${login//@MASTER@/$(cat "$CREDENTIALS_DIRECTORY/master-user")}
        fi
        mkdir -p "$out"

        if [ "$mail" = 1 ]; then
          mkdir -p "$out/Maildir"
          # isync ends a section at a blank line: without one, the whole file is read as the IMAPAccount section and mbsync refuses it
          cat > "$work/mbsyncrc" <<EOF
      IMAPAccount src
      Host ${cfg.imap.host}
      Port ${toString cfg.imap.port}
      User $login
      PassCmd "cat $cred"
      TLSType IMAPS
      ${lib.optionalString (cfg.imap.pipelineDepth != null) "PipelineDepth ${toString cfg.imap.pipelineDepth}"}

      IMAPStore src-remote
      Account src

      MaildirStore src-local
      Path $out/Maildir/
      Inbox $out/Maildir/INBOX
      SubFolders Verbatim

      Channel src
      Far :src-remote:
      Near :src-local:
      Patterns *${lib.concatMapStrings (p: " !\"${p}\"") cfg.imap.excludeMailboxes}
      Create Near
      Remove Near
      ${if cfg.mirrorDeletions then "ExpungeSolo Near" else "Expunge None"}
      Sync ${if cfg.mirrorDeletions then "Pull New Gone Flags" else "Pull New Flags"}
      SyncState *
      CopyArrivalDate yes
      EOF
          mbsync_account "$dir" || failed="$failed $dir(mail)"
        fi

        if [ "$dav" = 1 ]; then
          mkdir -p "$out/calendars" "$out/contacts" "$statedir/$dir"
          cat > "$work/vdirsyncer.conf" <<EOF
      [general]
      status_path = "$statedir/$dir"

      [pair cal]
      a = "cal_remote"
      b = "cal_local"
      collections = ["from a"]
      conflict_resolution = "a wins"

      [storage cal_remote]
      type = "caldav"
      read_only = true
      url = "${cfg.dav.baseUrl}$calpath"
      username = "$login"
      password.fetch = ["command", "cat", "$cred"]

      [storage cal_local]
      type = "filesystem"
      path = "$out/calendars"
      fileext = ".ics"

      [pair card]
      a = "card_remote"
      b = "card_local"
      collections = ["from a"]
      conflict_resolution = "a wins"

      [storage card_remote]
      type = "carddav"
      read_only = true
      url = "${cfg.dav.baseUrl}$cardpath"
      username = "$login"
      password.fetch = ["command", "cat", "$cred"]

      [storage card_local]
      type = "filesystem"
      path = "$out/contacts"
      fileext = ".vcf"
      EOF
          # discover lists the server's collections (a new calendar appears here), sync copies them. discover asks "Should vdirsyncer attempt to
          # create it?" for every collection that has no local directory yet (every one on the first run) and has no option to skip the question:
          # `yes` answers it. With `collections = ["from a"]` the question is only ever asked for the local side, so the answer never creates
          # anything on the server. `yes` dies of SIGPIPE when vdirsyncer exits: `2>/dev/null` drops its "Broken pipe" message and `|| true`
          # keeps that exit out of pipefail, so the status of the pipeline is vdirsyncer's own
          { { yes 2>/dev/null || true; } | vdirsyncer -c "$work/vdirsyncer.conf" discover \
              && vdirsyncer -c "$work/vdirsyncer.conf" sync </dev/null; } || failed="$failed $dir(dav)"
        fi
      }

      # maps a password file path back to the name LoadCredential gave it
      credname() {
        case "$1" in
      ${lib.concatStringsSep "\n" (
        lib.concatLists [
          (lib.optional (cfg.passwordFile != null) "      ${lib.escapeShellArg (toString cfg.passwordFile)}) echo pw-shared ;;")
          (lib.mapAttrsToList (
            name: a:
            lib.optionalString (
              a.passwordFile != null
            ) "      ${lib.escapeShellArg (toString a.passwordFile)}) echo ${lib.escapeShellArg "pw-${name}"} ;;"
          ) cfg.accounts)
        ]
      )}
          *) echo "no credential for $1" >&2; return 1 ;;
        esac
      }

      ${accountLines}

      if [ -n "$failed" ]; then
        echo "FAILED:$failed" >&2
        [ "$mode" = full ] && echo "partial copy kept at $dest for inspection" >&2
        exit 1
      fi

      if [ "$mode" = full ]; then
        rm -rf "$dest/.vdirsyncer-state"
        mv "$dest" "$root/full/$month"
        ${lib.optionalString (cfg.fullKeep != null) ''
          # keep the newest ${toString cfg.fullKeep} finished full copies (names sort chronologically)
          find "$root/full" -mindepth 1 -maxdepth 1 -type d -name '[0-9][0-9][0-9][0-9]-[0-9][0-9]' | sort | head -n -${toString cfg.fullKeep} | while read -r old; do
            rm -rf "$old"
          done
        ''}
      fi
      date +%s > "$root/state/stamp-$mode.tmp"
      mv "$root/state/stamp-$mode.tmp" "$root/state/stamp-$mode"
      chmod 0644 "$root/state/stamp-$mode"
      echo "$mode export complete"
    '';
  };

  mkService = mode: {
    description = "Portable mail export (${mode}): IMAP to Maildir, CalDAV/CardDAV to .ics/.vcf";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = [ (toString cfg.rootDir) ];
    restartIfChanged = false; # timer-driven oneshot: a switch must never start it or wait for it
    stopIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      User = cfg.user;
      Group = cfg.group;
      ExecStart = "${script}/bin/nixbackup-mail-export ${mode}";
      LoadCredential = credentialFiles;
      TimeoutStartSec = cfg.timeout;
      Nice = 19;
      IOSchedulingClass = "idle";
      CPUWeight = "idle";
      # sandbox: it reads the network and writes one directory
      ReadWritePaths = [ (toString cfg.rootDir) ];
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
      ];
      CapabilityBoundingSet = "";
    };
  };
in
{
  options.nixbackup.mailExport = {
    enable = lib.mkEnableOption "the portable mail export (mbsync + vdirsyncer)";

    rootDir = lib.mkOption {
      type = lib.types.path;
      example = "/mnt/files-backup/mail";
      description = "Directory that receives the export; normally a dedicated ZFS dataset's mountpoint.";
    };

    requireMountpoint = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Refuse to run unless rootDir is a mountpoint, so a failed mount cannot fill the root filesystem.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "mailexport";
      description = "System user the job runs as; it owns rootDir.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "mailexport";
      description = "Group of the system user.";
    };

    imap = {
      excludeMailboxes = lib.mkOption {
        type = lib.types.listOf (lib.types.strMatching "[^\"]+");
        default = [ ];
        example = [
          "Shared Folders"
          "Shared Folders/*"
        ];
        description = ''
          IMAP patterns of mailboxes NOT to mirror (`*` matches anything, `%` anything up to the next
          hierarchy delimiter). Every other mailbox the login can list is mirrored. With one tree per
          account, exclude the server's namespace of folders shared by other accounts, so that a shared
          folder is exported once, under its owner, and not again under every account it is shared with.
        '';
      };
      host = lib.mkOption {
        type = lib.types.str;
        example = "imap.example.org";
        description = "IMAP server (implicit TLS).";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 993;
        description = "IMAPS port.";
      };
      pipelineDepth = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        example = 1;
        description = ''
          mbsync `PipelineDepth`: how many IMAP commands may be in flight at once. Null keeps isync's
          default (unlimited). 1 sends the next command only after the previous one completed, for
          servers that mishandle pipelined commands.
        '';
      };
    };

    dav = {
      baseUrl = lib.mkOption {
        type = lib.types.str;
        example = "https://mail.example.org/dav/";
        description = "Base URL of the CalDAV/CardDAV service, with a trailing slash.";
      };
      calendarPath = lib.mkOption {
        type = lib.types.str;
        default = "cal/@ACCOUNT@/";
        description = "Calendar home of an account, relative to baseUrl (@ACCOUNT@ = account name).";
      };
      contactPath = lib.mkOption {
        type = lib.types.str;
        default = "card/@ACCOUNT@/";
        description = "Address book home of an account, relative to baseUrl (@ACCOUNT@ = account name).";
      };
    };

    masterUserFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/mail-export-master-user";
      description = ''
        File with the name of the master user that logs in on behalf of each account. Its content replaces
        @MASTER@ in `loginTemplate` and in per-account logins at run time (read through a systemd
        credential), e.g. `loginTemplate = "@ACCOUNT@%@MASTER@"` for a server with `account%master` logins.
      '';
    };

    loginTemplate = lib.mkOption {
      type = lib.types.str;
      default = "@ACCOUNT@";
      example = "@ACCOUNT@%mailexport";
      description = "Login string; @ACCOUNT@ becomes the account name, @MASTER@ the content of `masterUserFile`. For a server with an impersonation identity this is the account followed by the identity, e.g. \"@ACCOUNT@%@MASTER@\".";
    };

    passwordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/mail-export-password";
      description = "Password of the export identity. Read as root through a systemd credential, so it may be root-only.";
    };

    accounts = lib.mkOption {
      type = lib.types.attrsOf accountType;
      default = { };
      description = "Accounts to export, keyed by account name.";
    };

    dailyAt = lib.mkOption {
      type = lib.types.str;
      default = "01:40";
      description = "systemd OnCalendar of the incremental job. Backups are the one place where wall-clock time is the point.";
    };

    runMinutes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "The run time assumed for the arrival proofs' limits until a run has been measured.";
    };

    fullOn = lib.mkOption {
      type = lib.types.str;
      default = "*-*-01 00:30:00";
      description = "systemd OnCalendar of the monthly full copy.";
    };

    fullKeep = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "Newest full copies to keep. Null keeps every one: deleting backups is the owner's decision.";
    };

    mirrorDeletions = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        What a message the server deleted does to `current/`. False: it stays (the export only grows).
        True: it is removed too, and only what the server really expunged (mbsync `Sync Gone` with
        `ExpungeSolo Near`: a message the server merely flagged as deleted stays, with its flag), so
        `current/` mirrors the server as it is now. The history of deleted mail is then the snapshots of
        the dataset behind `rootDir` and the monthly full copies. Events and cards are mirrored either way.
      '';
    };

    timeout = lib.mkOption {
      type = lib.types.str;
      default = "12h";
      description = "TimeoutStartSec of both jobs (a first or full run reads the whole server).";
    };
  };

  imports = [ ./backups.nix ];

  config = lib.mkIf cfg.enable {
    # arrival proof: the stamp of this run (written only after every account finished clean) and, for every account, its copy:
    # daily the mirror current/<account>/Maildir, full the month's full/<YYYY-MM>/<account> (renamed into place when complete)
    nixbackup.backups = lib.genAttrs [ "mail-export-daily" "mail-export-full" ] (id:
      let mode = lib.removePrefix "mail-export-" id; in {
        unit = "nixbackup-${id}";
        runMinutes = cfg.runMinutes;
        proof = pkgs.writeShellScript "${id}-proof" ''
          set -uo pipefail
          export PATH=${lib.makeBinPath [ pkgs.coreutils ]}
          root=${lib.escapeShellArg (toString cfg.rootDir)}
          s=$root/state/stamp-${mode}
          [ -e "$s" ] && [ "$(tr -dc 0-9 < "$s")" -ge "$1" ] || { echo "mail export ${mode}: no stamp of this run" >&2; exit 1; }
          # an account's tree is its `directory` (the attribute name only by default); the daily mirror has a Maildir only where `mail` is on
          for a in ${lib.escapeShellArgs (map (a: a.directory) (lib.attrValues (if mode == "daily" then lib.filterAttrs (_: a: a.mail) cfg.accounts else cfg.accounts)))}; do
            ${if mode == "daily" then ''d=$root/current/$a/Maildir'' else ''d=$root/full/$(date -d "@$1" +%Y-%m)/$a''}
            [ -d "$d" ] || { echo "mail export ${mode}: $d is missing" >&2; exit 1; }
          done
        '';
      });


    assertions = [
      {
        assertion =
          cfg.masterUserFile != null
          || !lib.any (l: lib.hasInfix "@MASTER@" l) (
            [ cfg.loginTemplate ] ++ lib.concatMap (a: lib.optional (a.login != null) a.login) (lib.attrValues cfg.accounts)
          );
        message = "nixbackup.mailExport: a login uses @MASTER@ but masterUserFile is not set";
      }
      {
        assertion = cfg.accounts != { };
        message = "nixbackup.mailExport: no accounts configured";
      }
      {
        assertion = lib.all (a: a.passwordFile != null || cfg.passwordFile != null) (lib.attrValues cfg.accounts);
        message = "nixbackup.mailExport: every account needs a passwordFile of its own or the module's passwordFile";
      }
    ];

    users.groups.${cfg.group} = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.group;
      home = toString cfg.rootDir;
      createHome = false;
    };

    # The dataset is mounted by the storage layer; the rule only owns its root directory.
    systemd.tmpfiles.rules = [ "d ${toString cfg.rootDir} 0700 ${cfg.user} ${cfg.group} -" ];

    systemd.services.nixbackup-mail-export-daily = mkService "daily";
    systemd.services.nixbackup-mail-export-full = mkService "full";

    systemd.timers.nixbackup-mail-export-daily = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.dailyAt;
        Persistent = true;
      };
    };
    systemd.timers.nixbackup-mail-export-full = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.fullOn;
        Persistent = true;
      };
    };
  };
}
