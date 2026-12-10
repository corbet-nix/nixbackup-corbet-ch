# SPDX-License-Identifier: MIT OR Apache-2.0
# backups.nix — the arrival proof of every backup job (nixbackup.backups): a backup counts as done only when its DESTINATION proves
# that THIS run's data arrived.
#
# A job's own exit code is no such proof: znapzend exits 0 when it skips a destination it cannot send to, a copy tool exits 0 when
# it copied the wrong thing. So every backup job is declared here with a proof, a script that reads the destination with the
# destination's own tools and checks the run's own artifact (the snapshot it took, the object listing it wrote, the checksum set):
#
#   nixbackup.backups.<id> = { unit; proof; runMinutes; [ schedule; boundBy; ] [ monitor; ] }
#
# For every entry this module generates:
#   backup-proof-<id>.service   started by the job's OnSuccess= (oneshot and Type=exec jobs alike; ExecStartPost would run at the start
#                               of an exec job). It runs `<proof> <epoch of the run's start>` and FAILS when the proof fails; on a
#                               pass it writes the bare epoch /var/lib/nixbackup/proofs/<id>. A run skipped by a Condition*= or an
#                               ExecCondition= proves nothing and writes nothing (the stamp ages, which is the truth).
#   monitor target proof-<id>   a stampfile row of nixbackup.monitor (when it is enabled) whose limit is DERIVED: the period of the
#                               job's timer (or of the schedule that bounds an event-started job) plus the run time the system
#                               MEASURED (the longest of the last 14 passes, from the run's start to its proof, kept by the proof unit
#                               in /var/lib/nixbackup/proofs/.<id>.runtime; the declared `runMinutes` only until the first pass).
#                               A failed job (no OnSuccess), a failed proof and a dead timer all age the stamp. A new registration
#                               is PENDING, not red, until one limit has passed since it became active (the creation time of
#                               /var/lib/nixbackup/proofs/.<id>.registered, made once by tmpfiles).
#
# Registration is enforced by evaluation: `proof` has no default, a job without a timer must name what bounds it, and a timer whose
# calendar has no derivable period is refused. The nixbackup modules register their own job units; the flake check `backup-proofs`
# proves that every unit they create is registered (or named as not a backup job).
{ config, lib, pkgs, ... }:

let
  cfg = config.nixbackup.backups;
  cfg' = config.nixbackup;
  stateDir = "/var/lib/nixbackup/proofs";

  weekdays = [ "Mon" "Tue" "Wed" "Thu" "Fri" "Sat" "Sun" ];
  # the days a weekday expression names: "Mon..Fri", "Sat,Sun", "Mon"
  daysOf = expr: lib.unique (lib.concatMap
    (part:
      let r = lib.splitString ".." part; idx = d: lib.lists.findFirstIndex (x: x == d) (throw "nixbackup.backups: unknown weekday ${d}") weekdays; in
      if builtins.length r == 2 then lib.range (idx (builtins.elemAt r 0)) (idx (builtins.elemAt r 1)) else [ (idx part) ])
    (lib.splitString "," expr));
  # the longest gap, in days, between the runs of a weekly day set
  maxGapDays = days:
    let s = lib.sort lib.lessThan days; n = builtins.length s; in
    lib.foldl' lib.max 0 (lib.imap0 (i: d: (if i + 1 < n then builtins.elemAt s (i + 1) else builtins.head s + 7) - d) s);
  # The period of one OnCalendar expression, in hours: the shorthands, `[<weekdays>] *-*-* HH:MM[:SS] [<zone>]` and `*-*-* *:MM[:SS]`.
  # Anything else is refused: a deadline is never guessed.
  periodOf = id: cal:
    let
      words = lib.filter (w: w != "") (lib.splitString " " cal);
      # a trailing time zone (Europe/Zurich, UTC) does not change the period
      noZone = if builtins.length words > 1 && builtins.match "[A-Za-z_]+(/[A-Za-z_]+)*" (lib.last words) != null
        && builtins.match "(Mon|Tue|Wed|Thu|Fri|Sat|Sun).*" (lib.last words) == null then lib.init words else words;
      hasDays = noZone != [ ] && builtins.match "(Mon|Tue|Wed|Thu|Fri|Sat|Sun)[.,A-Za-z]*" (builtins.head noZone) != null;
      days = if hasDays then daysOf (builtins.head noZone) else lib.range 0 6;
      rest = if hasDays then builtins.tail noZone else noZone;
      expr = lib.concatStringsSep " " rest;
      bad = throw "nixbackup.backups.${id}: cannot derive a period from the calendar \"${cal}\" (supported: hourly, daily, weekly, monthly, [<weekdays>] [*-*-*] HH:MM[:SS] [<zone>], *-*-* *:MM[:SS], *-*-DD HH:MM[:SS])";
    in
    if expr == "hourly" || builtins.match "\\*-\\*-\\* \\*:[0-9]{2}(:[0-9]{2})?" expr != null then 1
    else if expr == "daily" || builtins.match "(\\*-\\*-\\* )?[0-9]{1,2}:[0-9]{2}(:[0-9]{2})?" expr != null then 24 * maxGapDays days
    else if expr == "weekly" then 168
    # once a month: the longest month
    else if expr == "monthly" || builtins.match "\\*-\\*-[0-9]{2} [0-9]{1,2}:[0-9]{2}(:[0-9]{2})?" expr != null then 31 * 24
    else bad;

  timerOf = name: e: config.systemd.timers.${e.unit} or null;
  calendarsOf = name: e:
    let
      t = timerOf name e;
      c = if e.schedule != null then e.schedule else if t == null then null else t.timerConfig.OnCalendar or null;
    in
    if c == null then [ ] else lib.toList c;
  # a continuous job (a sync daemon) is proven every `every` seconds by a timer of the proof unit; any other job by its runs
  periodSeconds = name: e: if e.every != null then e.every else periodHours name e * 3600;
  periodHours = name: e:
    let ps = map (periodOf name) (calendarsOf name e); in
    if ps == [ ] then throw "nixbackup.backups.${name}: the unit ${e.unit} has no timer with an OnCalendar; name the schedule that bounds it (`schedule`, `boundBy`)"
    else lib.foldl' lib.max 0 ps;

  # The readings of a proof (node_exporter textfile series, when `nixbackup.textfileDir` is set): the observability box compares them
  # (corbet_backup_proof_*, one family; the alert rules are derived from the registry by the host's flake). Written by every proof that
  # ran: the time of the last pass and of the last failure (each kept until the next of its kind; a failure counts while it is newer
  # than the last pass, also across hosts when a job moves between them) and the limit (the period plus the measured run).
  readings = name: e: ''
    readings() { # readings <pass|fail>
      local f=${cfg'.textfileDir}/nixbackup-proof-${name}.prom l=${stateDir}/.${name}.lastfail last fail rt
      [ "$1" = fail ] && date +%s >"$l"
      last=$(cat ${stateDir}/${name} 2>/dev/null | tr -dc 0-9)
      fail=$(cat "$l" 2>/dev/null | tr -dc 0-9)
      rt=$(cat ${stateDir}/.${name}.runtime 2>/dev/null | tr -dc 0-9)
      {
        echo "# TYPE corbet_backup_proof_deadline_seconds gauge"
        echo "corbet_backup_proof_deadline_seconds{backup=\"${name}\",unit=\"${e.unit}\"} $(( ${toString (periodSeconds name e)} + ''${rt:-${toString (e.runMinutes * 60)}} ))"
        if [ -n "$last" ]; then
          echo "# TYPE corbet_backup_proof_last_success_timestamp_seconds gauge"
          echo "corbet_backup_proof_last_success_timestamp_seconds{backup=\"${name}\",unit=\"${e.unit}\"} $last"
        fi
        if [ -n "$fail" ]; then
          echo "# TYPE corbet_backup_proof_last_failure_timestamp_seconds gauge"
          echo "corbet_backup_proof_last_failure_timestamp_seconds{backup=\"${name}\",unit=\"${e.unit}\"} $fail"
        fi
      } >"$f.tmp" && mv -f "$f.tmp" "$f"
    }
  '';

  # The proof unit in three steps, so that the proof itself may run as the JOB's identity (proofService: its User or DynamicUser, its
  # LoadCredential) while the bookkeeping stays root's ("+" commands):
  #   ExecCondition  + which run is to be proven: the job's last start, written to /run/nixbackup-proof-<id>.start; a run that was skipped
  #                    by a condition, or did not reach its main process (ExecCondition: its main process did not exit after the run began),
  #                    proves nothing: the proof unit is skipped too
  #   ExecStart        `<proof> <start>` with the unit's identity
  #   ExecStopPost   + a pass: the stamp, the measured run, the readings; a failure: the readings of a failure
  startFile = name: "/run/nixbackup-proof-${name}.start";
  proofCond = name: e: pkgs.writeShellScript "backup-proof-${name}-condition" ''
    set -uo pipefail
    u=${lib.escapeShellArg e.unit}
    show() { systemctl show -P "$1" "$u"; }
    rm -f ${startFile name}
    ${lib.optionalString (e.every != null) ''date +%s > ${startFile name}; exit 0  # continuous: every round is proven as of now''}
    if [ "$(show ConditionResult)" = no ]; then echo "backup-proof ${name}: $u was skipped by its condition: nothing to prove"; exit 1; fi
    # this run's main process EXITED after this run began; a run that ExecCondition stopped leaves the previous run's ExecMain* values, which
    # all lie before it. Not the main process's START: systemd stamps it at the fork, BEFORE it records the unit's InactiveExit, so for a
    # unit whose first command is its main one the start reads a fraction of a millisecond earlier than the run (2026-12-10: every such
    # proof was skipped as "nothing to prove")
    started=$(show InactiveExitTimestampMonotonic); ended=$(show ExecMainExitTimestampMonotonic)
    if [ "''${ended:-0}" -lt "''${started:-0}" ]; then echo "backup-proof ${name}: $u did not run its main process (ExecCondition): nothing to prove"; exit 1; fi
    start=$(date -d "$(show InactiveExitTimestamp)" +%s) || { echo "backup-proof ${name}: no start time of $u" >&2; exit 1; }
    echo "$start" > ${startFile name}
  '';
  proofRun = name: e: pkgs.writeShellScript "backup-proof-${name}-run" ''
    start=$(cat ${startFile name})
    ${e.proof} "$start"; rc=$?
    ${if e.every == null then ''[ "$rc" = 0 ] || { echo "backup-proof ${name}: FAILED: the destination does not hold the run of ${e.unit} started at $(date -u -d "@$start" +%FT%TZ)" >&2; exit 1; }''
      else ''[ "$rc" -le 1 ] || echo "backup-proof ${name}: FAILED: the destination's state could not be read (status $rc)" >&2; exit "$rc"''}
  '';
  proofPost = name: e: pkgs.writeShellScript "backup-proof-${name}-post" ''
    set -uo pipefail
    ${if cfg'.textfileDir != null then readings name e else "readings() { :; }"}
    [ -e ${startFile name} ] || exit 0  # skipped: nothing was proven or refuted
    start=$(cat ${startFile name}); rm -f ${startFile name}
    if [ "''${SERVICE_RESULT:-}" != success ]; then readings fail; exit 0; fi
    now=$(date +%s)
    ${if e.every == null then ''
    # the measured run (start to proof), the last 14 kept; the longest is the run-time part of the limit
    { tail -n 13 ${stateDir}/.${name}.runs 2>/dev/null; echo $(( now - start )); } >${stateDir}/.${name}.runs.tmp && mv -f ${stateDir}/.${name}.runs.tmp ${stateDir}/.${name}.runs
    '' else ''
    # continuous: exit 1 = still catching up (since the first such round); in sync again = one catch-up measured, the last 14 kept
    if [ "''${EXIT_STATUS:-0}" = 1 ]; then [ -e ${stateDir}/.${name}.since ] || echo "$now" > ${stateDir}/.${name}.since; echo "backup-proof ${name}: catching up"; exit 0; fi
    if [ -e ${stateDir}/.${name}.since ]; then
      { tail -n 13 ${stateDir}/.${name}.runs 2>/dev/null; echo $(( now - $(cat ${stateDir}/.${name}.since) )); } >${stateDir}/.${name}.runs.tmp && mv -f ${stateDir}/.${name}.runs.tmp ${stateDir}/.${name}.runs
      rm -f ${stateDir}/.${name}.since
    fi
    ''}
    [ -s ${stateDir}/.${name}.runs ] && sort -n ${stateDir}/.${name}.runs | tail -n 1 >${stateDir}/.${name}.runtime.tmp && mv -f ${stateDir}/.${name}.runtime.tmp ${stateDir}/.${name}.runtime
    echo "$now" >${stateDir}/.${name}.tmp && mv -f ${stateDir}/.${name}.tmp ${stateDir}/${name}
    readings pass
    echo "backup-proof ${name}: the run of ${e.unit} started at $(date -u -d "@$start" +%FT%TZ) arrived"
  '';
in
{
  # the derived rows go into nixbackup.monitor's targets (inert unless the host enables the monitor)
  imports = [ ./monitor.nix ];

  options.nixbackup.proofLimits = lib.mkOption {
    type = lib.types.attrsOf lib.types.attrs;
    readOnly = true;
    description = "Derived, per entry of nixbackup.backups: { unit; periodSeconds; runSeconds; } (the schedule's period and the declared run time, the limit before a run was measured), for the receiving side's rules.";
    default = lib.mapAttrs (name: e: { inherit (e) unit; periodSeconds = periodSeconds name e; runSeconds = e.runMinutes * 60; }) cfg;
  };

  options.nixbackup.textfileDir = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    example = "/var/lib/node-exporter-textfile";
    description = ''
      node_exporter's textfile directory: every proof of nixbackup.backups writes its readings there
      (corbet_backup_proof_last_success_timestamp_seconds, corbet_backup_proof_last_failure_timestamp_seconds,
      corbet_backup_proof_deadline_seconds; labels backup and unit), for the host's
      collector. Null: no readings.
    '';
  };

  options.nixbackup.backups = lib.mkOption {
    default = { };
    description = "Every backup job with its arrival proof (see modules/backups.nix). The nixbackup modules register their own jobs here.";
    type = lib.types.attrsOf (lib.types.submodule {
      options = {
        unit = lib.mkOption { type = lib.types.str; description = "The job's systemd service (without .service)."; };
        proof = lib.mkOption {
          type = lib.types.path;
          description = ''
            An executable run as `<proof> <epoch of the run's start>` after every successful run: exit 0 if and only if the DESTINATION holds
            THIS run's data (the run's snapshot, listing or checksum set, read with the destination's own tools), never "something recent".
          '';
        };
        runMinutes = lib.mkOption {
          type = lib.types.ints.positive;
          description = "The duration of one run as measured once (from the job's journal): the run-time part of the monitor's limit until the proof unit has measured a run itself.";
        };
        schedule = lib.mkOption {
          type = lib.types.nullOr (lib.types.either lib.types.str (lib.types.listOf lib.types.str));
          default = null;
          description = "OnCalendar of what bounds a job WITHOUT a timer of its own (an event-started job); `boundBy` says which event. Null: the job's own timer.";
        };
        boundBy = lib.mkOption { type = lib.types.nullOr lib.types.str; default = null; description = "The event that starts a job without a timer (with `schedule`)."; };
        every = lib.mkOption {
          type = lib.types.nullOr lib.types.ints.positive;
          default = null;
          description = ''
            For a CONTINUOUS job (a sync daemon, no runs to follow): the proof unit runs on its own timer every this many seconds (derive it
            from the interval the job itself declares). Its proof exits 0 when the destination is in sync (a pass, its time recorded), 1 when
            it is not yet (catching up: neither pass nor failure), anything else on an error (a failure). The run-time part of the limit is
            then the longest measured catch-up (out of sync until in sync again), `runMinutes` until one was measured.
          '';
        };
        proofService = lib.mkOption {
          type = lib.types.attrs;
          default = { };
          example = lib.literalExpression ''{ requires = [ "job-unseal.service" ]; after = [ "job-unseal.service" ]; serviceConfig = { DynamicUser = true; LoadCredential = [ "pgpass:/run/secrets/job-db" ]; }; environment = { PGHOST = "db.example"; }; }'';
          description = ''
            Merged into backup-proof-<id>.service: for a proof that reads its destination with the JOB's own identity, the job's user
            and the job's own credential source (its LoadCredential, its unseal unit), never a copy and never a new credential.
          '';
        };
        monitor = lib.mkOption { type = lib.types.bool; default = true; description = "Add the stampfile row proof-<id> to nixbackup.monitor (when that is enabled on this host)."; };
      };
    });
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg != { }) {
      assertions = lib.concatLists (lib.mapAttrsToList
        (name: e: [
          { assertion = config.systemd.services ? ${e.unit}; message = "nixbackup.backups.${name}: the unit ${e.unit} does not exist"; }
          { assertion = (e.schedule == null) == (e.boundBy == null); message = "nixbackup.backups.${name}: `schedule` and `boundBy` go together (the schedule that bounds an event-started job, and its event)"; }
          { assertion = e.every != null || e.schedule != null || timerOf name e != null; message = "nixbackup.backups.${name}: the unit ${e.unit} has no timer; name the schedule and the event that bound it (`schedule`, `boundBy`)"; }
          # forces the derivation on every host, monitored or not: an underivable calendar fails here, not first on the monitoring host
          { assertion = e.every != null || (e.schedule == null && timerOf name e == null) || periodHours name e > 0; message = "nixbackup.backups.${name}: no period"; }
        ])
        cfg);
      # `f` creates each registration marker once: its time is when the registration became active (the clock of "pending")
      systemd.tmpfiles.rules = [ "d ${stateDir} 0755 root root -" ] ++ map (name: "f ${stateDir}/.${name}.registered 0644 root root -") (lib.attrNames cfg);
      systemd.services = lib.mkMerge (lib.mapAttrsToList
        (name: e: {
          ${e.unit}.unitConfig.OnSuccess = lib.mkIf (e.every == null) [ "backup-proof-${name}.service" ];
          "backup-proof-${name}" = lib.recursiveUpdate {
            description = "Arrival proof of ${e.unit}: its destination holds this run";
            path = [ pkgs.coreutils pkgs.systemd ];
            serviceConfig = { Type = "oneshot"; ExecCondition = "+${proofCond name e}"; ExecStart = proofRun name e; ExecStopPost = "+${proofPost name e}"; }
              // lib.optionalAttrs (e.every != null) { SuccessExitStatus = "1"; };
          } e.proofService;
        })
        cfg);
      # a continuous job's proof runs on its own timer
      systemd.timers = lib.mapAttrs' (name: e: lib.nameValuePair "backup-proof-${name}" {
        wantedBy = [ "timers.target" ];
        timerConfig = { OnBootSec = toString e.every; OnUnitActiveSec = toString e.every; };
      }) (lib.filterAttrs (_: e: e.every != null) cfg);
      nixbackup.monitor.targets = lib.mkIf config.nixbackup.monitor.enable (lib.mapAttrs'
        (name: e: lib.nameValuePair "proof-${name}" {
          kind = "stampfile";
          paths = [ "${stateDir}/${name}" ];
          maxAgeHours = (periodSeconds name e + 3599) / 3600;
          runtimeFile = "${stateDir}/.${name}.runtime";
          runtimeDefaultSeconds = e.runMinutes * 60;
          pendingSince = "${stateDir}/.${name}.registered";
        })
        (lib.filterAttrs (_: e: e.monitor) cfg));
    })
  ];
}
