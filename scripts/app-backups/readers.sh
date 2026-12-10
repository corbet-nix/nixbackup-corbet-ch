#!/bin/sh
# SPDX-License-Identifier: MIT OR Apache-2.0
# readers.sh — the READ-ONLY users of an S3 gateway for the S3 case of lib.appBackups (a MinIO-compatible admin API: the JuiceFS
# gateway, MinIO). For every <reader>_KEY / <reader>_SECRET pair in /readers: the user <KEY> (which must be `backup-<reader>`, so this
# hook can never touch an app's own user), the policy read-<reader> (GetObject, ListBucket, GetBucketLocation on the bucket <reader>, or
# on each bucket of /scripts/<reader>.buckets when the app's buckets share one reader) and its attachment. Never creates or changes a bucket. Idempotent: it runs after every sync of its directory.
# Environment: R_USER, R_PASS (the gateway's admin credentials), ENDPOINT, NAMESPACE, DEPLOYMENT (the gateway's Deployment: a gateway
# scaled to 0 has nothing to serve, and the hook ends instead of holding the sync).
set -eu
apk add --no-cache minio-client curl jq >/dev/null
sa=/var/run/secrets/kubernetes.io/serviceaccount
R=$(curl -s --cacert "$sa/ca.crt" -H "Authorization: Bearer $(cat "$sa/token")" \
  "https://kubernetes.default.svc/apis/apps/v1/namespaces/$NAMESPACE/deployments/$DEPLOYMENT" | jq -r '.spec.replicas // empty')
if [ "$R" = 0 ]; then echo "gateway $DEPLOYMENT is scaled to 0: nothing to do"; exit 0; fi
export MC_CONFIG_DIR=/tmp/mc
mkdir -p "$MC_CONFIG_DIR/certs/CAs"
cp /ca/ca.crt "$MC_CONFIG_DIR/certs/CAs/ca.crt"
ok=
for i in $(seq 1 30); do mcli alias set gw "$ENDPOINT" "$R_USER" "$R_PASS" >/dev/null 2>&1 && { ok=1; break; }; sleep 5; done
[ -n "$ok" ] || { echo "the gateway $ENDPOINT does not answer" >&2; exit 1; }
for f in /readers/*_KEY; do
  [ -e "$f" ] || continue
  b=$(basename "$f" _KEY)
  u=$(cat "$f")
  s=$(cat "/readers/${b}_SECRET")
  [ "$u" = "backup-$b" ] || { echo "reader of $b: the access key must be backup-$b, not $u" >&2; exit 1; }
  # the buckets this reader reads: its own name, or the list /scripts/<reader>.buckets when several buckets of one app share the reader
  bs=$b
  [ -e "/scripts/$b.buckets" ] && bs=$(grep -v '^$' "/scripts/$b.buckets")
  list=
  objs=
  for x in $bs; do list="$list${list:+,}\"arn:aws:s3:::$x\""; objs="$objs${objs:+,}\"arn:aws:s3:::$x/*\""; done
  mcli admin user add gw "$u" "$s" >/dev/null
  printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetBucketLocation","s3:ListBucket"],"Resource":[%s]},{"Effect":"Allow","Action":["s3:GetObject"],"Resource":[%s]}]}' "$list" "$objs" >"/tmp/read-$b.json"
  mcli admin policy create gw "read-$b" "/tmp/read-$b.json" >/dev/null
  # the attachment through the legacy admin call (a JuiceFS gateway answers 426 to `mcli admin policy attach`)
  code=$(curl -s -o /dev/null -w '%{http_code}' --cacert /ca/ca.crt --aws-sigv4 aws:amz:us-east-1:s3 --user "$R_USER:$R_PASS" \
    -X PUT "$ENDPOINT/minio/admin/v3/set-user-or-group-policy?userOrGroup=$u&isGroup=false&policyName=read-$b")
  [ "$code" = 200 ] || { echo "policy of $u: http $code" >&2; exit 1; }
  echo "reader $u ready (read-only on $(echo $bs))"
done
