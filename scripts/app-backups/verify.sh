#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# verify.sh <items.json> <state-dir> — the verification of lib.appBackups on the receiver (nixosModules.appReceiver), started by
# the arrival of a night's set (a path unit on <state-dir>/arrived), at idle CPU and IO priority (the unit's settings).
# For every item whose arrival stamp is newer than its last verdict:
#   s3      the copy holds every object the source held unchanged before and after the sync (path and size; pull.sh lists twice) and
#           nothing that neither listing held;
#   files   per tree, the regular files and their total size equal the sender's statistics of this transfer (rsync --stats), plus
#           the consistent database copies; every database copy passes `PRAGMA integrity_check` here, read-only;
#   stream  the newest received snapshot is cloned (volmode=dev, read-only), its filesystem (probed as a filesystem: a DRBD backing volume
#           also carries DRBD metadata) is checked read-only (xfs_repair -n or
#           e2fsck -fn), the clone is destroyed.
# A pass writes <state-dir>/verified/<id> (a bare epoch: the stampfile the monitor reads); a failure writes <state-dir>/failed/<id>
# and the unit fails. Arrivals that come in while it runs are picked up by the next round of the loop (no event is lost).
set -uo pipefail
items=$1 state=$2
arrived=$state/arrived verified=$state/verified failed=$state/failed
mkdir -p "$verified" "$failed"
bad=0
newer() { [ ! -e "$2" ] || [ "$1" -nt "$2" ]; }
pass() { date +%s >"$verified/.$1.tmp" && mv -f "$verified/.$1.tmp" "$verified/$1"; rm -f "$failed/$1"; echo "verify $1: ok${2:+ ($2)}"; }
fail() { date +%s >"$failed/$1"; echo "verify $1: FAILED: $2" >&2; bad=1; }

verify_s3() { # id dir
  local id=$1 dir=$2 tmp miss extra
  # an EMPTY listing is a valid one (a bucket that holds nothing yet); only a missing listing means the pull never finished
  [ -e "$dir/.app-backup/source.tsv" ] || { fail "$id" "no source listing"; return; }
  tmp=$(mktemp -d)
  LC_ALL=C sort "$dir/.app-backup/source.tsv" >"$tmp/after"
  # the listing before the sync (pull.sh): without it (a pull of an older version) both listings are the one after
  if [ -e "$dir/.app-backup/source.before.tsv" ]; then LC_ALL=C sort "$dir/.app-backup/source.before.tsv" >"$tmp/before"; else cp "$tmp/after" "$tmp/before"; fi
  (cd "$dir" && find . -path ./.app-backup -prune -o -type f -printf '%P\t%s\n') | LC_ALL=C sort >"$tmp/have"
  # must: what the source held, unchanged, before AND after the sync (path and size); may: what either listing held. An object added,
  # removed or rewritten during the sync is in only one listing and may be present or absent; anything else missing or extra fails.
  LC_ALL=C comm -12 "$tmp/before" "$tmp/after" >"$tmp/must"
  LC_ALL=C sort -u "$tmp/before" "$tmp/after" >"$tmp/may"
  miss=$(LC_ALL=C comm -23 "$tmp/must" "$tmp/have" | wc -l)
  extra=$(LC_ALL=C comm -13 "$tmp/may" "$tmp/have" | wc -l)
  if [ "$miss" = 0 ] && [ "$extra" = 0 ]; then
    pass "$id" "$(wc -l <"$tmp/have") objects, $(LC_ALL=C comm -3 "$tmp/before" "$tmp/after" | wc -l) changed during the sync"
  else
    fail "$id" "copy and source listings differ: $miss missing or changed, $extra not in either listing"
  fi
  rm -rf "$tmp"
}

verify_files() { # id dir into...
  local id=$1 dir=$2; shift 2
  local into reg size want_reg want_size dbn dbs have_reg have_size why=
  for into in "$@"; do
    [ -f "$dir/meta/$into.stats" ] || { why+="$into: no statistics; "; continue; }
    # the receiver stores with --fake-super: a symlink, device or special file arrives as a regular file (its kind in an xattr), so
    # every non-directory entry the sender counted is one file here (opencloud's 413 symlinks failed the plain reg count, 2026-12-09)
    want_reg=$(awk '/^Number of files:/ { for (i = 1; i <= NF; i++) if ($i ~ /^[(]?(reg|link|dev|special):$/) { v = $(i + 1); gsub(/[^0-9]/, "", v); n += v } } END { print n + 0 }' "$dir/meta/$into.stats")
    want_size=$(sed -n 's/^Total file size: \([0-9]*\) bytes.*/\1/p' "$dir/meta/$into.stats")
    dbn=$(awk -F'\t' -v p="$into/" 'index($1, p) == 1 { n++ } END { print n + 0 }' "$dir/meta/sqlite.tsv" 2>/dev/null || echo 0)
    dbs=$(awk -F'\t' -v p="$into/" 'index($1, p) == 1 { s += $2 } END { print s + 0 }' "$dir/meta/sqlite.tsv" 2>/dev/null || echo 0)
    have_reg=$(find "$dir/data/$into" \( -type f -o -type l \) | wc -l)
    have_size=$(find "$dir/data/$into" \( -type f -o -type l \) -printf '%s\n' | awk '{ s += $1 } END { print s + 0 }')
    [ "$have_reg" = $((want_reg + dbn)) ] || why+="$into: $have_reg files, the sender listed $want_reg + $dbn database copies; "
    [ "$have_size" = $((want_size + dbs)) ] || why+="$into: $have_size bytes, the sender listed $want_size + $dbs; "
  done
  while IFS=$'\t' read -r db _ _; do
    [ -n "$db" ] || continue
    # immutable: the copy is read as a plain file; a WAL-mode database opened normally (even read-only) leaves -wal/-shm beside it,
    # which the next push's excludes never remove and the next count sees (cv-manager failed so, 2026-12-10)
    r=$(sqlite3 -readonly "file:$dir/data/$db?immutable=1" 'PRAGMA integrity_check' 2>&1) || true
    [ "$r" = ok ] || why+="$db: integrity_check: $r; "
  done <"$dir/meta/sqlite.tsv"
  if [ -z "$why" ]; then pass "$id"; else fail "$id" "$why"; fi
}

verify_stream() { # id dataset
  local id=$1 ds=$2 snap clone dev fstype r=0
  snap=$(zfs list -H -o name -t snapshot -s creation -d 1 "$ds" 2>/dev/null | tail -n 1)
  [ -n "$snap" ] || { fail "$id" "$ds has no snapshot"; return; }
  clone="$ds-verify"
  zfs destroy "$clone" 2>/dev/null || true
  zfs clone -o volmode=dev -o readonly=on "$snap" "$clone" || { fail "$id" "cannot clone $snap"; return; }
  dev=/dev/zvol/$clone
  udevadm settle --timeout=60 || true
  for _ in $(seq 1 30); do [ -e "$dev" ] && break; sleep 1; done
  # filesystems only (-p -u filesystem): a replicated volume's backing zvol also carries the DRBD metadata, which plain blkid reports
  # as the TYPE ("drbd", usage raid; every stream failed with "check status 99", 2026-12-10)
  fstype=$(blkid -p -u filesystem -o value -s TYPE "$dev" 2>/dev/null || true)
  case "$fstype" in
    xfs) xfs_repair -n "$dev" >/dev/null 2>&1 || r=$? ;;
    ext4 | ext3 | ext2) e2fsck -fn "$dev" >/dev/null 2>&1 || r=$? ;;
    *) r=99 ;;
  esac
  zfs destroy "$clone" || echo "verify $id: the clone $clone could not be destroyed" >&2
  if [ "$r" = 0 ]; then pass "$id" "$snap, $fstype clean"; else fail "$id" "$snap: filesystem ${fstype:-unknown} check status $r"; fi
}

while :; do
  did=0
  for row in $(jq -c '.[]' "$items"); do
    id=$(jq -r .id <<<"$row")
    kind=$(jq -r .kind <<<"$row")
    case $kind in
      s3 | files)
        stamp=$arrived/$id
        [ -e "$stamp" ] || continue
        newer "$stamp" "$verified/$id" && newer "$stamp" "$failed/$id" || continue
        did=1
        if [ "$kind" = s3 ]; then verify_s3 "$id" "$(jq -r .dir <<<"$row")"
        else mapfile -t trees < <(jq -r '.into[]' <<<"$row"); verify_files "$id" "$(jq -r .dir <<<"$row")" "${trees[@]}"; fi
        ;;
      stream)
        res=$(jq -r .resource <<<"$row")
        for sender in $(jq -r '.prefixes | keys[]' <<<"$row"); do
          stamp=$arrived/stream-$res@$sender
          [ -e "$stamp" ] || continue
          newer "$stamp" "$verified/$id" && newer "$stamp" "$failed/$id" || continue
          did=1
          verify_stream "$id" "$(jq -r --arg s "$sender" '.prefixes[$s]' <<<"$row")/$res"
        done
        ;;
    esac
  done
  [ "$did" = 1 ] || break
done
exit "$bad"
