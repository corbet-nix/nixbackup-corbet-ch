#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# push.sh — the FILES case of lib.appBackups (one generic script; every per-app value comes from the plan).
#
# Runs in a Kubernetes Job next to the app, with the app's volumes mounted read-only EXACTLY as the app sees them, as the app's own
# uid. For each source of the plan:
#   1. the `must` paths are checked: an empty or wrong mount never reaches the receiver (its --delete would empty the copy);
#   2. every declared SQLite database is copied with SQLite's own `.backup` (a consistent copy, never a byte copy of a live file)
#      and checked (`PRAGMA integrity_check`); the live file and its -journal/-wal/-shm are excluded from the tree copy;
#   3. the tree is pushed with rsync over ssh to a forced-command receiver (rrsync -wo: write only, one directory):
#      only new or changed files cross the line (size + mtime), changed files as rsync deltas, written in place so the receiver's
#      ZFS snapshots keep only the changed records. Owners, modes and xattrs are stored on the receiver with --fake-super
#      (the receiver runs unprivileged); user.* attributes (e.g. OpenCloud's posix metadata) travel as they are;
#   4. the consistent database copies are pushed into the same tree (excluded files are never deleted by the tree push);
#   5. the transfer statistics (--stats: the sender's file count and total size, which the receiver's verification compares) and
#      the database checks go to meta/, last; then `app-backup-done` tells the receiver that this night's set is complete.
# Exit status: 0 only when every step succeeded. rsync's 24 (a file vanished while it was read) is accepted and logged: the file is
# gone at the source too, and the verification compares against the statistics of this very transfer.
set -euo pipefail
plan=${APP_BACKUP_PLAN:?the plan file}
app=$(jq -r .app "$plan")
target=$(jq -r .target "$plan")
log() { echo "app-backup $app: $*"; }
die() { echo "app-backup $app: $*" >&2; exit 1; }
ssh_cmd="ssh -i /ssh/ssh_key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/app-backup/known_hosts -o ServerAliveInterval=30"
push() { # push <rsync args...>: rsync to the receiver, 24 accepted
  local rc=0
  rsync -e "$ssh_cmd" "$@" || rc=$?
  if [ "$rc" = 24 ]; then log "rsync: some files vanished during the transfer (24): accepted"; return 0; fi
  return "$rc"
}
stage=/stage
mkdir -p "$stage/meta" "$stage/sqlite"
: >"$stage/meta/sqlite.tsv"
n=$(jq '.sources | length' "$plan")
for i in $(seq 0 $((n - 1))); do
  src=$(jq -c ".sources[$i]" "$plan")
  root=$(jq -r .root <<<"$src")
  into=$(jq -r .into <<<"$src")
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ -e "$root/$p" ] || die "$root/$p is missing: $into is not pushed (an empty or wrong mount would empty the copy)"
  done < <(jq -r '.must[]' <<<"$src")
  jq -r '.filters[]' <<<"$src" >"$stage/meta/$into.filter"
  while IFS= read -r db; do
    [ -n "$db" ] || continue
    out="$stage/sqlite/$into/$db"
    mkdir -p "$(dirname "$out")"
    sqlite3 "file:$root/$db?mode=ro" ".backup '$out'"
    check=$(sqlite3 "$out" 'PRAGMA integrity_check')
    [ "$check" = ok ] || die "$into/$db: integrity_check of the copy says: $check"
    tables=$(sqlite3 "$out" "select count(*) from sqlite_master where type = 'table'")
    printf '%s\t%s\t%s\n' "$into/$db" "$(stat -c %s "$out")" "$tables" >>"$stage/meta/sqlite.tsv"
    log "$into/$db: consistent copy, integrity ok, $tables tables"
  done < <(jq -r '.sqlite[]' <<<"$src")
  push -aHX --numeric-ids --inplace --delete --mkpath --no-human-readable --stats -M--fake-super \
    --filter="merge $stage/meta/$into.filter" "$root/" "$target:data/$into/" >"$stage/meta/$into.stats"
  grep -E '^(Number of files|Total file size|Total transferred file size)' "$stage/meta/$into.stats" | sed "s|^|app-backup $app: $into: |"
  if [ -d "$stage/sqlite/$into" ]; then
    push -aX --numeric-ids --inplace -M--fake-super "$stage/sqlite/$into/" "$target:data/$into/"
  fi
done
push -a --delete "$stage/meta/" "$target:meta/"
$ssh_cmd "$target" app-backup-done
log done
