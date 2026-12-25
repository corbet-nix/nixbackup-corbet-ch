#!/bin/sh
# SPDX-License-Identifier: MIT OR Apache-2.0
# pull.sh — the S3 case of lib.appBackups (one generic script; every per-bucket value comes from the environment of its CronJob).
#
# Runs on the RECEIVER (a pod with the bucket's dataset as /backup and the arrival directory as /arrived) and reads the app's bucket
# through the S3 gateway that serves it, with a READ-ONLY user of that bucket, or (a store bucket) straight from a plain S3 store with
# the bucket's own key; SRC_CA says whose CA signs the source (gateway = the mounted /ca/ca.crt, system = the public roots). Back up at the level the app thinks in: the copy is the
# app's objects as plain files, so a restore needs nothing but an S3 endpoint to copy them back to.
#   1. /backup must be the bucket's dataset (the marker .app-backup/dataset names it) and ready (a declared seed has finished);
#   2. the `must` prefixes must list something: an empty or wrong bucket never reaches the sync (it would delete the copy);
#   3. rclone sync: only objects whose size (and, unless the bucket is compared by size only, modification time) differ are fetched;
#      the source's modification times are the gateway's own (--use-server-modtime: no HEAD per object). History is the dataset's
#      snapshots, not dated folders. The gateway lists its own metadata; nothing here lists the object store behind it;
#   4. a source that lists no object where the last completed run listed some is refused before the sync;
#   5. the source is listed (path TAB size) BEFORE the sync (.app-backup/source.before.tsv) and AFTER it (.app-backup/source.tsv), then the
#      arrival stamp. A live bucket changes during a long sync (5 objects in 40 minutes in one case); the verification demands every
#      object of both listings (same path and size) and tolerates only what changed between them (see verify.sh).
set -eu
: "${BUCKET:?}" "${DATASET:?}" "${COMPARE:=modtime}"
say() { echo "app-backup s3 $BUCKET: $*"; }
die() { echo "app-backup s3 $BUCKET: $*" >&2; exit 1; }
[ "$(cat /backup/.app-backup/dataset 2>/dev/null)" = "$DATASET" ] || die "/backup is not the dataset $DATASET (not mounted?)"
[ -e /backup/.app-backup/ready ] || die "the dataset is not ready (its seed has not finished)"
conn="--retries 5 --low-level-retries 20 --timeout 120s"
case "${SRC_CA:-gateway}" in
  gateway) conn="--ca-cert /ca/ca.crt $conn" ;;
  system) ;;
  *) die "SRC_CA must be gateway or system, not $SRC_CA" ;;
esac
for p in ${MUST:-}; do
  [ "$p" = . ] && p=
  rclone lsf --max-depth 1 $conn "src:$BUCKET/$p" 2>/dev/null | head -n 1 | grep -q . \
    || die "nothing under $BUCKET/$p: not synced (an empty or wrong bucket would delete the copy)"
done
list() { rclone lsf -R --files-only --format ps --separator "$(printf '\t')" --fast-list --filter-from "/filters/$BUCKET" $conn "src:$BUCKET"; }
list >/backup/.app-backup/source.before.tsv.tmp
mv -f /backup/.app-backup/source.before.tsv.tmp /backup/.app-backup/source.before.tsv
# source.tsv is the list of the last completed run: it stays as it is here, so every later run refuses too, until objects are there again
if [ ! -s /backup/.app-backup/source.before.tsv ] && [ -s /backup/.app-backup/source.tsv ]; then
  die "the bucket lists no object and the last completed run listed some: not synced (an empty or wrong bucket would delete the copy; if it was emptied on purpose, remove .app-backup/source.tsv of the copy)"
fi
cmp=
[ "$COMPARE" = size ] && cmp=--size-only
rclone sync "src:$BUCKET" /backup $cmp --use-server-modtime --fast-list --filter '- /.app-backup/**' \
  --filter-from "/filters/$BUCKET" $conn --stats-one-line -v
list >/backup/.app-backup/source.tsv.tmp
mv -f /backup/.app-backup/source.tsv.tmp /backup/.app-backup/source.tsv
date +%s >"/arrived/.s3-$BUCKET.tmp"
mv -f "/arrived/.s3-$BUCKET.tmp" "/arrived/s3-$BUCKET"
say done
