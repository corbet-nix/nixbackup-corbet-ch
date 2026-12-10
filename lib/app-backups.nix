# SPDX-License-Identifier: MIT OR Apache-2.0
# lib.appBackups — per-app backups AT THE LEVEL THE APP THINKS IN, generated from ONE declared list.
#
# An app's data is backed up in the form the app itself uses, so that a restore never needs the storage layer the app happens to run
# on (a FUSE filesystem, an object store's chunk format, a replicated block device):
#
#   kind     the app thinks in     copy on the receiver                         how it gets there
#   buckets  S3 objects            one dataset per bucket, the objects as files  the RECEIVER pulls (rclone; a read-only gateway user per bucket,
#                                                                                  or the bucket's own key for a bucket in a plain S3 store)
#   volumes  files on a volume     one dataset per app, the trees as files       a Job next to the app pushes (rsync over ssh, forced command)
#   streams  a block device        the ZFS stream of its backing zvol            the SENDER node pushes increments (znapzend, nixosModules.zvolPush)
#
# Databases are not handled here (dumps and point-in-time archives have their own path); caches are not backed up at all.
# Only new or changed data crosses the line in every case; the history is the receiver's ZFS snapshots, never dated copies.
#
# Usage: `nixbackup.lib.appBackups { inherit lib; } { apps = ...; site = ...; }` -> the views below. Every per-app or per-site value is
# the caller's; nothing here knows a host name, an address or a key.
#
# apps.<name> (the name is the app's Kubernetes namespace):
#   state     "declared" (nothing is generated) | "keyed" (only the credentials' objects exist) | "live" (everything)
#   uid, gid  the app's own numeric owner (volumes only: the push Job runs as the app)
#   db, restore, note   text for the generated documentation and annotations
#   buckets   [ { slot | store; bucket; key ? { file; id; secret; }; reader ? <name>; include ? [ ]; exclude ? [ ]; must ? [ ]; compare ? "modtime" | "size";
#               seed ? { <prefix> = <local dir>; }; } ]
#             must = object prefixes that must list something ("" = the bucket root); compare = "size" for buckets whose objects never
#             change in place (content-addressed); seed = local trees that already hold the same objects (copied once, locally, before the
#             first pull, so the first pull fetches only what they lack)
#             slot  = the bucket is served by the slot's S3 gateway (site.source.gateway): a read-only gateway user per bucket is made there;
#                     reader = the name of that user's key when several buckets of one app share ONE reader (default: the bucket's own name):
#                     the user backup-<reader> reads every bucket that names it, with one key pair (<reader>_access_key / <reader>_secret_key)
#             store = the bucket lives in a plain S3 store with no gateway of ours in front (site.stores.<store>: a rented object store), read
#                     directly with the bucket's own key: `key` names the source file and its two fields for the secrets sync (only names,
#                     never a value). Its copy lands under the store's own root (rule B: the store is the machine level of the tree).
#   volumes   [ { claim; slot; into; include ? [ ]; exclude ? [ ]; sqlite ? [ ]; must ? [ ]; } ]   paths relative to the claim's root
#   streams   [ <resource> ]   the zvols the sender nodes stream (nixosModules.zvolPush runs on the node that holds the resource mounted)
#
# site: see the attribute accesses below; the caller's infra file documents each value. site.stores (optional) = { <store> = { endpoint; region;
#   pathStyle ? true; root; mount; }; }: plain S3 stores whose buckets are pulled directly; root/mount are the receiver's dataset and mount roots.
{ lib }:
{ apps, site }:
let
  inherit (lib) attrNames concatMap concatStringsSep filter listToAttrs mapAttrsToList optional optionals unique;

  states = [ "declared" "keyed" "live" ];
  norm = name: a:
    assert lib.assertMsg (lib.elem (a.state or "declared") states) "appBackups.${name}: state must be one of ${toString states}";
    a // {
      inherit name;
      state = a.state or "declared";
      buckets = map
        (b:
          let
            b0 = { slot = null; store = null; key = null; reader = null; include = [ ]; exclude = [ ]; must = [ ]; compare = "modtime"; seed = { }; } // b;
            b' = b0 // { reader = if b0.reader == null then b0.bucket else b0.reader; };
          in
          assert lib.assertMsg (b0.store == null || b0.reader == null) "appBackups.${name}.${b0.bucket}: reader is for gateway buckets; a store bucket is read with its own key";
          assert lib.assertMsg ((b'.slot == null) != (b'.store == null)) "appBackups.${name}.${b'.bucket}: a bucket names exactly one of slot (a gateway) or store";
          assert lib.assertMsg (b'.store == null || (site.stores or { }) ? ${b'.store}) "appBackups.${name}.${b'.bucket}: store ${toString b'.store} is not in site.stores";
          assert lib.assertMsg (b'.store == null || b'.key != null) "appBackups.${name}.${b'.bucket}: a store bucket needs its key = { file; id; secret; }";
          b')
        (a.buckets or [ ]);
      volumes = map (v: { include = [ ]; exclude = [ ]; sqlite = [ ]; must = [ ]; } // v) (a.volumes or [ ]);
      streams = a.streams or [ ];
      db = a.db or "";
      restore = a.restore or "";
    };
  all = mapAttrsToList norm apps;
  keyed = filter (a: a.state != "declared") all;
  live = filter (a: a.state == "live") all;
  bucketsOf = xs: concatMap (a: map (b: b // { app = a.name; appState = a.state; }) a.buckets) xs;

  labels = part: { "app.kubernetes.io/name" = part; "app.kubernetes.io/part-of" = "app-backups"; };
  secure = { allowPrivilegeEscalation = false; readOnlyRootFilesystem = true; capabilities.drop = [ "ALL" ]; };
  requests = { requests = { cpu = "10m"; memory = "64Mi"; }; };
  script = f: builtins.readFile (../scripts/app-backups + "/${f}");
  json = builtins.toJSON;

  externalSecret = { namespace, name, data }: {
    apiVersion = "external-secrets.io/v1";
    kind = "ExternalSecret";
    metadata = { inherit name namespace; labels = labels "app-backup"; };
    spec = {
      refreshInterval = "24h"; # a safety net only: a changed key arrives through the secrets sync's own event
      secretStoreRef = { kind = "ClusterSecretStore"; name = site.secrets.store; };
      target = { inherit name; creationPolicy = "Owner"; };
      # the secrets sync writes each Secret field under its own name at <namespace>/<name> (`data` maps field -> key of the source file, for the sync)
      data = mapAttrsToList (k: _: { secretKey = k; remoteRef = { key = "${namespace}/${name}"; property = k; }; }) data;
    };
  };

  # ---- volumes: the push Job next to the app ------------------------------------------------------------------------------------------
  rsyncFilters = v:
    let
      dbx = concatMap (db: map (x: "- /${db}${x}") [ "" "-journal" "-wal" "-shm" ]) v.sqlite;
      inc = map (p: "+ ${p}") v.include;
      # an include of /a/b/** (or /a/b/file) needs its directories included too, or rsync never descends into them:
      # /a/ and /a/b/ for the first, /a/ for the second
      parents = unique (concatMap
        (p:
          let
            parts = filter (x: x != "" && x != "**") (lib.splitString "/" p);
            dirs = if lib.hasSuffix "/**" p then builtins.length parts else builtins.length parts - 1;
          in
          lib.genList (i: "+ /${concatStringsSep "/" (lib.take (i + 1) parts)}/") (lib.max 0 dirs))
        v.include);
    in
    map (p: "- ${p}") v.exclude ++ dbx ++ parents ++ inc ++ optional (v.include != [ ]) "- *";
  pushPlan = a: {
    app = a.name;
    target = site.source.receiverTarget;
    sources = map (v: { root = "/claims/${v.claim}"; inherit (v) into sqlite must; filters = rsyncFilters v; }) a.volumes;
  };
  slotsOfVolumes = a: unique (map (v: v.slot) a.volumes);
  claimNames = a: unique (map (v: v.claim) a.volumes);
  pushName = "app-backup";
  pushSecret = "app-backup-push";

  filesObjects = a:
    let
      s = slotsOfVolumes a;
      ns = a.name;
      es = externalSecret { namespace = ns; name = pushSecret; data = { ssh_key = a.name; }; };
      cm = {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = { name = pushName; namespace = ns; labels = labels pushName; };
        data = {
          "push.sh" = script "push.sh";
          "plan.json" = json (pushPlan a);
          "known_hosts" = site.source.knownHosts + "\n";
          # ssh refuses a uid without a passwd entry; the image's own file knows only root and nobody
          "passwd" = "root:x:0:0:root:/root:/bin/false\napp-backup:x:${toString a.uid}:${toString a.gid}:app backup:/tmp:/bin/false\n";
        };
      };
      cj = {
        apiVersion = "batch/v1";
        kind = "CronJob";
        metadata = {
          name = pushName;
          namespace = ns;
          labels = labels pushName;
          annotations."corbet.ch/what" = "Nightly files backup of ${a.name} (nixbackup lib.appBackups, volumes) to ${site.source.receiverTarget}. Database: ${a.db}. Restore: ${a.restore}";
        };
        spec = {
          schedule = site.schedule;
          timeZone = site.timeZone;
          concurrencyPolicy = "Forbid";
          successfulJobsHistoryLimit = 1;
          failedJobsHistoryLimit = 1;
          jobTemplate.spec = {
            backoffLimit = 2;
            ttlSecondsAfterFinished = 3600;
            template = {
              metadata.labels = labels pushName;
              spec = {
                restartPolicy = "OnFailure";
                automountServiceAccountToken = false;
                enableServiceLinks = false;
                securityContext = { runAsNonRoot = true; runAsUser = a.uid; runAsGroup = a.gid; seccompProfile.type = "RuntimeDefault"; };
                containers = [{
                  name = "push";
                  image = site.source.image;
                  imagePullPolicy = "Never";
                  command = [ "bash" "/scripts/push.sh" ];
                  env = [ { name = "APP_BACKUP_PLAN"; value = "/scripts/plan.json"; } { name = "HOME"; value = "/tmp"; } ];
                  securityContext = secure;
                  resources = requests;
                  volumeMounts = map (c: { name = "claim-${c}"; mountPath = "/claims/${c}"; readOnly = true; }) (claimNames a) ++ [
                    { name = "tmp"; mountPath = "/tmp"; }
                    { name = "stage"; mountPath = "/stage"; }
                    { name = "scripts"; mountPath = "/scripts"; readOnly = true; }
                    { name = "scripts"; mountPath = "/etc/passwd"; subPath = "passwd"; readOnly = true; }
                    { name = "scripts"; mountPath = "/etc/app-backup/known_hosts"; subPath = "known_hosts"; readOnly = true; }
                    { name = "ssh"; mountPath = "/ssh"; readOnly = true; }
                  ];
                }];
                volumes = map (c: { name = "claim-${c}"; persistentVolumeClaim = { claimName = c; readOnly = true; }; }) (claimNames a) ++ [
                  { name = "tmp"; emptyDir = { }; }
                  { name = "stage"; emptyDir = { }; }
                  { name = "scripts"; configMap.name = pushName; }
                  # 0444: the file is root's, so ssh's own-file permission rule does not apply, and the app's uid can read it
                  { name = "ssh"; secret = { secretName = pushSecret; defaultMode = 292; }; }
                ];
              } // lib.optionalAttrs (s != [ ]) {
                affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms =
                  [{ matchExpressions = [{ key = site.source.slotKey; operator = "In"; values = s; }]; }];
              };
            };
          };
        };
      };
    in
    assert lib.assertMsg (builtins.length s <= 1) "appBackups.${a.name}: the volumes of one app must share one slot";
    assert lib.assertMsg (a ? uid && a ? gid) "appBackups.${a.name}: volumes need the app's uid and gid";
    if a.state == "live" then [ es cm cj ] else [ es ];

  # ---- buckets: the read-only users at the source gateway, the pull at the receiver ---------------------------------------------------
  readersSecret = "gw-readers";
  readerKeys = b: { "${b.reader}_KEY" = "${b.reader}_access_key"; "${b.reader}_SECRET" = "${b.reader}_secret_key"; };
  # the buckets of a reader that reads more than its own name (file <reader>.buckets of the hook's ConfigMap, one bucket per line; a reader whose only
  # bucket is its name has no file, readers.sh reads that bucket); a reader is a user of one slot's gateway
  readerBuckets = bs:
    let shared = filter (b: b.reader != b.bucket) bs; in
    listToAttrs (map (rd: { name = "${rd}.buckets"; value = concatStringsSep "" (map (b: "${b.bucket}\n") (filter (b: b.reader == rd) bs)); })
      (unique (map (b: b.reader) shared)));
  readersObjects = slot: bs:
    let
      g = site.source.gateway slot;
      n = "gw-readers";
    in
    [
      (externalSecret { namespace = g.namespace; name = readersSecret; data = lib.foldl' (acc: b: acc // readerKeys b) { } bs; })
      { apiVersion = "v1"; kind = "ServiceAccount"; metadata = { name = "${n}-hook"; namespace = g.namespace; }; }
      {
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "Role";
        metadata = { name = "${n}-hook"; namespace = g.namespace; };
        rules = [{ apiGroups = [ "apps" ]; resources = [ "deployments" ]; resourceNames = [ g.deployment ]; verbs = [ "get" ]; }];
      }
      {
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "RoleBinding";
        metadata = { name = "${n}-hook"; namespace = g.namespace; };
        roleRef = { apiGroup = "rbac.authorization.k8s.io"; kind = "Role"; name = "${n}-hook"; };
        subjects = [{ kind = "ServiceAccount"; name = "${n}-hook"; namespace = g.namespace; }];
      }
      {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = { name = n; namespace = g.namespace; labels = labels n; };
        data = { "readers.sh" = script "readers.sh"; } // readerBuckets bs;
      }
      {
        apiVersion = "batch/v1";
        kind = "Job";
        metadata = {
          name = n;
          namespace = g.namespace;
          labels = labels n;
          annotations = g.hookAnnotations;
        };
        spec = {
          backoffLimit = 4;
          template = {
            metadata.labels = g.hookPodLabels;
            spec = {
              serviceAccountName = "${n}-hook";
              restartPolicy = "OnFailure";
              nodeSelector = { "${site.source.slotKey}" = slot; };
              containers = [{
                name = "readers";
                image = site.source.hookImage;
                command = [ "sh" "/scripts/readers.sh" ];
                env = [
                  { name = "R_USER"; valueFrom.secretKeyRef = { name = g.adminSecret; key = g.adminUserKey; }; }
                  { name = "R_PASS"; valueFrom.secretKeyRef = { name = g.adminSecret; key = g.adminPassKey; }; }
                  { name = "ENDPOINT"; value = g.endpoint; }
                  { name = "NAMESPACE"; value = g.namespace; }
                  { name = "DEPLOYMENT"; value = g.deployment; }
                ];
                resources.requests = { cpu = "10m"; memory = "32Mi"; };
                volumeMounts = [
                  { name = "scripts"; mountPath = "/scripts"; readOnly = true; }
                  { name = "ca"; mountPath = "/ca"; readOnly = true; }
                  { name = "readers"; mountPath = "/readers"; readOnly = true; }
                ];
              }];
              volumes = [
                { name = "scripts"; configMap.name = n; }
                { name = "ca"; configMap = { name = g.caConfigMap; items = [{ key = "ca.crt"; path = "ca.crt"; }]; }; }
                { name = "readers"; secret.secretName = readersSecret; }
              ];
            };
          };
        };
      }
    ];
  keyedBuckets = bucketsOf keyed;
  liveBuckets = bucketsOf live;
  # the buckets behind a slot gateway (their read-only users are made at the gateway) and the buckets of a plain store (read with their own key)
  viaGateway = filter (b: b.store == null);
  keyedGatewayBuckets = viaGateway keyedBuckets;
  slotsWith = bs: unique (map (b: b.slot) bs);
  storeOf = b: site.stores.${b.store};
  # where a bucket's objects come from: the endpoint, its region, path style, and whose CA signs its certificate (gateway = ours, system = public)
  sourceOf = b:
    if b.store == null then { endpoint = (site.source.gateway b.slot).endpoint; region = "us-east-1"; pathStyle = true; ca = "gateway"; where = "slot ${b.slot}"; }
    else { inherit (storeOf b) endpoint region; pathStyle = (storeOf b).pathStyle or true; ca = "system"; where = "store ${b.store}"; };
  readerKeysOf = b:
    if b.store == null then { source = site.secrets.readers; keys = { access_key = "${b.reader}_access_key"; secret_key = "${b.reader}_secret_key"; }; }
    else { source = b.key.file; keys = { access_key = b.key.id; secret_key = b.key.secret; }; };

  r = site.receiver;
  pullName = b: if b.store == null then "fra-pull-${b.bucket}" else "${b.store}-pull-${b.bucket}";
  readerSecretOf = b: if b.store == null then "${r.secretPrefix}${b.reader}-reader" else "${b.store}-${b.bucket}-reader";
  s3Dataset = b: "${if b.store == null then r.s3.root else (storeOf b).root}/${b.bucket}";
  s3Mount = b: "${if b.store == null then r.s3.mount else (storeOf b).mount}/${b.bucket}";
  pullFilters = b: concatStringsSep "\n" (map (p: "- ${p}") b.exclude ++ map (p: "+ ${p}") b.include ++ optional (b.include != [ ]) "- **") + "\n";
  receiverObjects =
    let
      es = unique (map (b: externalSecret { namespace = r.namespace; name = readerSecretOf b; data = (readerKeysOf b).keys; }) keyedBuckets);
      cm = {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = { name = r.pull.name; namespace = r.namespace; labels = labels r.pull.name; };
        data = { "pull.sh" = script "pull.sh"; "ca.crt" = r.pull.caPem; } // listToAttrs (map (b: { name = "filter-${b.bucket}"; value = pullFilters b; }) liveBuckets);
      };
      cj = b: {
        apiVersion = "batch/v1";
        kind = "CronJob";
        metadata = {
          name = pullName b;
          namespace = r.namespace;
          labels = labels r.pull.name;
          annotations."corbet.ch/what" = "Nightly pull of the S3 objects of ${b.app} (bucket ${b.bucket}, ${(sourceOf b).where}) into ${s3Dataset b} (nixbackup lib.appBackups, buckets).";
        };
        spec = {
          schedule = site.schedule;
          timeZone = site.timeZone;
          concurrencyPolicy = "Forbid";
          successfulJobsHistoryLimit = 1;
          failedJobsHistoryLimit = 1;
          jobTemplate.spec = {
            backoffLimit = 2;
            ttlSecondsAfterFinished = 3600;
            template = {
              metadata.labels = labels r.pull.name;
              spec = {
                restartPolicy = "OnFailure";
                automountServiceAccountToken = false;
                enableServiceLinks = false;
                nodeSelector."kubernetes.io/hostname" = r.node;
                # root without any capability: the copy's dataset belongs to root (0700) and is reached through a hostPath
                securityContext = { runAsUser = 0; runAsGroup = 0; seccompProfile.type = "RuntimeDefault"; };
                containers = [{
                  name = "pull";
                  image = r.pull.image;
                  command = [ "sh" "/scripts/pull.sh" ];
                  env = [
                    { name = "BUCKET"; value = b.bucket; }
                    { name = "DATASET"; value = s3Dataset b; }
                    { name = "COMPARE"; value = b.compare; }
                    { name = "MUST"; value = concatStringsSep " " (map (p: if p == "" then "." else p) b.must); }
                    { name = "HOME"; value = "/tmp"; }
                    { name = "RCLONE_CONFIG"; value = "/tmp/rclone.conf"; }
                    { name = "RCLONE_CONFIG_SRC_TYPE"; value = "s3"; }
                    { name = "RCLONE_CONFIG_SRC_PROVIDER"; value = "Other"; }
                    { name = "SRC_CA"; value = (sourceOf b).ca; }
                    { name = "RCLONE_CONFIG_SRC_ENDPOINT"; value = (sourceOf b).endpoint; }
                    { name = "RCLONE_CONFIG_SRC_REGION"; value = (sourceOf b).region; }
                    { name = "RCLONE_CONFIG_SRC_FORCE_PATH_STYLE"; value = lib.boolToString (sourceOf b).pathStyle; }
                    { name = "RCLONE_CONFIG_SRC_ACCESS_KEY_ID"; valueFrom.secretKeyRef = { name = readerSecretOf b; key = "access_key"; }; }
                    { name = "RCLONE_CONFIG_SRC_SECRET_ACCESS_KEY"; valueFrom.secretKeyRef = { name = readerSecretOf b; key = "secret_key"; }; }
                  ];
                  securityContext = secure;
                  resources = requests;
                  volumeMounts = [
                    { name = "backup"; mountPath = "/backup"; }
                    { name = "arrived"; mountPath = "/arrived"; }
                    { name = "tmp"; mountPath = "/tmp"; }
                    { name = "scripts"; mountPath = "/scripts"; readOnly = true; }
                    { name = "scripts"; mountPath = "/ca/ca.crt"; subPath = "ca.crt"; readOnly = true; }
                    { name = "scripts"; mountPath = "/filters/${b.bucket}"; subPath = "filter-${b.bucket}"; readOnly = true; }
                  ];
                }];
                volumes = [
                  { name = "backup"; hostPath = { path = s3Mount b; type = "Directory"; }; }
                  { name = "arrived"; hostPath = { path = "${r.stateDir}/arrived"; type = "Directory"; }; }
                  { name = "tmp"; emptyDir = { }; }
                  { name = "scripts"; configMap.name = r.pull.name; }
                ];
              };
            };
          };
        };
      };
    in
    es ++ optionals (liveBuckets != [ ]) ([ cm ] ++ map cj liveBuckets);

  # ---- streams ------------------------------------------------------------------------------------------------------------------------
  liveStreams = unique (concatMap (a: a.streams) live);
  streamPrefix = sender: "${r.streams.root}/${sender}/${r.streams.sub}";

  # ---- the secrets sync (one direction: the secrets repository -> the runtime store) ------------------------------------------------------
  secretsSync =
    map (a: { cluster = site.source.cluster; namespace = a.name; name = pushSecret; source = site.secrets.push; keys = { ssh_key = a.name; }; })
      (filter (a: a.volumes != [ ]) keyed)
    ++ map (slot: { cluster = site.source.cluster; namespace = (site.source.gateway slot).namespace; name = readersSecret; source = site.secrets.readers; keys = lib.foldl' (acc: b: acc // readerKeys b) { } (filter (b: b.slot == slot) keyedGatewayBuckets); })
      (slotsWith keyedGatewayBuckets)
    ++ unique (map (b: { cluster = r.cluster; namespace = r.namespace; name = readerSecretOf b; inherit (readerKeysOf b) source keys; })
      keyedBuckets);

  liveFilesApps = filter (a: a.volumes != [ ]) live;
  verifyItems =
    map (b: { id = "s3-${b.bucket}"; kind = "s3"; dir = s3Mount b; }) liveBuckets
    ++ map (a: { id = "files-${a.name}"; kind = "files"; dir = "${r.files.mount}/${a.name}"; into = map (v: v.into) a.volumes; }) liveFilesApps
    ++ map (res: { id = "stream-${res}"; kind = "stream"; resource = res; prefixes = listToAttrs (map (s: { name = s; value = streamPrefix s; }) site.streams.senders); }) liveStreams;

  cell = s: lib.replaceStrings [ "|" "\n" ] [ "/" " " ] s;
  markdown =
    let
      row = a: "| ${a.name} | ${a.state} | ${concatStringsSep "<br>" (map (b: "s3 `${b.bucket}` (${(sourceOf b).where}) -> `${s3Dataset b}`") a.buckets
        ++ map (v: "files `${v.claim}` -> `${r.files.root}/${a.name}/data/${v.into}`") a.volumes
        ++ map (s: "stream `${s}` -> `${r.streams.root}/<node>/${r.streams.sub}/${s}`") a.streams)} | ${cell a.db} | ${cell a.restore} |";
    in
    concatStringsSep "\n" ([
      "# App backups"
      ""
      "GENERATED from the declared list by nixbackup's lib.appBackups; do not edit. Back up at the level the app thinks in: S3 objects as objects, files as"
      "files, block devices as ZFS streams. States: declared (nothing exists), keyed (credentials only), live (running and verified)."
      ""
      "| App | State | What goes where | Database | Restore |"
      "|---|---|---|---|---|"
    ] ++ map row all) + "\n";
in
{
  apps = all;
  source = {
    files = listToAttrs (map (a: { name = a.name; value = filesObjects a; }) (filter (a: a.volumes != [ ]) keyed));
    readers = listToAttrs (map (slot: { name = slot; value = readersObjects slot (filter (b: b.slot == slot) keyedGatewayBuckets); }) (slotsWith keyedGatewayBuckets));
  };
  receiver = { objects = receiverObjects; };
  inherit secretsSync verifyItems markdown;
  # what nixosModules.appReceiver needs (live only)
  host = {
    buckets = map (b: { inherit (b) bucket seed; dataset = s3Dataset b; mount = s3Mount b; }) liveBuckets;
    files = map (a: { app = a.name; dataset = "${r.files.root}/${a.name}"; mount = "${r.files.mount}/${a.name}"; }) liveFilesApps;
    streams = liveStreams;
    streamPrefixes = listToAttrs (map (s: { name = s; value = streamPrefix s; }) site.streams.senders);
  };
  # what nixosModules.zvolPush needs on a sender node (live only)
  senders = liveStreams;
  # every app with an object at all (keyed or live), for the caller's checks
  any = keyed != [ ];
}
