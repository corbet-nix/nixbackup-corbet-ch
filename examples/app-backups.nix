# SPDX-License-Identifier: MIT OR Apache-2.0
# A small, generic list for lib.appBackups (used by the check appbackups-lib-generates): one app of each kind and one that is only declared.
{
  apps = {
    notes = {
      state = "live"; uid = 3000; gid = 3000;
      db = "SQLite notes.db on the volume (consistent copy by the job)";
      restore = "rsync the copy back into the volume with the app at 0 replicas";
      volumes = [{ claim = "data"; slot = "a"; into = "data"; include = [ "/pages/**" "/notes.db" ]; sqlite = [ "notes.db" ]; must = [ "notes.db" ]; }];
      streams = [ "notes-db" ];
    };
    photos = {
      state = "live";
      buckets = [{ slot = "a"; bucket = "photos"; exclude = [ "/thumbs/**" ]; must = [ "originals/" ]; }];
    };
    # two gateway buckets of one app read by ONE read-only user (backup-papers, one key pair) instead of one user per bucket
    papers = {
      state = "live";
      buckets = [
        { slot = "a"; bucket = "papers"; }
        { slot = "a"; bucket = "papers-history"; reader = "papers"; compare = "size"; }
      ];
    };
    # a bucket in a plain rented S3 store (no gateway of ours): read with the bucket's own key, its copy under the store's root
    mailstore = {
      state = "live";
      buckets = [{ store = "rented"; bucket = "mail"; key = { file = "rented-mail.yml"; id = "access_key_id"; secret = "secret_access_key"; }; compare = "size"; must = [ "objects/" ]; }];
    };
    declared-app = {
      volumes = [{ claim = "data"; slot = "a"; into = "data"; }];
      uid = 1; gid = 1;
    };
  };
  site = {
    schedule = "0 2 * * *";
    timeZone = "Etc/UTC";
    secrets = { store = "openbao"; push = "app-backup-push.yml"; readers = "gateway-readers.yml"; };
    source = {
      cluster = "source-cluster";
      receiverTarget = "app-backup@192.0.2.10";
      knownHosts = "192.0.2.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExampleEx";
      image = "example/app-backup:0";
      hookImage = "docker.io/library/alpine:3.22";
      slotKey = "example.org/slot";
      gateway = slot: {
        namespace = "gw-${slot}"; deployment = "gw"; endpoint = "https://gw.gw-${slot}.svc:5443";
        adminSecret = "gw"; adminUserKey = "ROOT_USER"; adminPassKey = "ROOT_PASSWORD"; caConfigMap = "ca-bundle";
        hookAnnotations = { }; hookPodLabels = { app = "gw-gate"; };
      };
    };
    receiver = {
      cluster = "receiver-cluster"; namespace = "s3"; node = "receiver"; secretPrefix = "src-"; stateDir = "/var/lib/app-backups";
      pull = { name = "src-pull"; image = "rclone/rclone:1.76"; caPem = "-----BEGIN CERTIFICATE-----\n...\n-----END CERTIFICATE-----\n"; };
      s3 = { root = "tank/backups/s3/src"; mount = "/mnt/s3-backup/src"; };
      files = { root = "tank/backups/files/src"; mount = "/mnt/files-backup/src"; };
      streams = { root = "tank/backups/streams/zfs"; sub = "drbd"; };
    };
    streams.senders = [ "node-a" "node-b" ];
    stores.rented = { endpoint = "https://s3.example.net"; region = "example-1"; root = "tank/backups/s3/rented"; mount = "/mnt/s3-backup/rented"; };
  };
}
