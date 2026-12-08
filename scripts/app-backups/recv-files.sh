#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# recv-files.sh <name> <dir> <arrived-dir> — the forced command of one sender key of the FILES case (nixosModules.appReceiver).
# One key per app, one directory per key: whatever the client asks for, only two things run:
#   rsync --server ...   rrsync -wo <dir>: the client may write into its own directory and nowhere else, and may read nothing;
#   app-backup-done      the night's set is complete: <arrived-dir>/files-<name> gets the time (the verification's event).
# Before either, <dir> must be the mounted dataset (its marker file .app-backup-dataset, written by the layout unit): a missing
# dataset never turns into writes on the parent.
set -euo pipefail
name=$1 dir=$2 arrived=$3
cmd=${SSH_ORIGINAL_COMMAND:-}
[ -f "$dir/.app-backup-dataset" ] || { echo "app-backup receiver $name: $dir is not the mounted dataset: refused" >&2; exit 1; }
case "$cmd" in
  app-backup-done)
    [ -d "$dir/meta" ] || { echo "app-backup receiver $name: no meta/ arrived: refused" >&2; exit 1; }
    date +%s >"$arrived/.files-$name.tmp"
    mv -f "$arrived/.files-$name.tmp" "$arrived/files-$name"
    ;;
  "rsync --server "*)
    exec rrsync -wo "$dir"
    ;;
  *)
    echo "app-backup receiver $name: refused: $cmd" >&2
    exit 1
    ;;
esac
