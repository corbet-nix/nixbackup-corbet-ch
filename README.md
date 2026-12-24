# nixbackup

Backup and replication discipline for a NixOS fleet, packaged as NixOS modules,
one system-manager module, and three library functions. The modules cover ZFS
receive-destination safety, runtime bootstrap of missing replication targets,
ground-truth freshness and integrity monitoring, BTRFS push and pull
replication, verified file pulls, readable copies of S3 buckets (decrypted from
rclone crypt), per-app backups driven by one declared list, frozen zvol
streaming, a portable mail export, and (for non-NixOS hosts) snapper snapshot
push. All modules share the `nixbackup.*` option namespace.

The repository is one of a set of independent `nix*` repositories. It takes no
sibling repository as a flake input, and no sibling repository was found that
takes this one as an input; its only flake input is `nixpkgs`. See
[Integration with sibling repositories](#integration-with-sibling-repositories).

## Flake outputs

| output | contents |
|---|---|
| `nixosModules` | `destinations`, `autobootstrap`, `monitor`, `btrbkPush`, `localSnapshots`, `btrbkPull`, `filesPull`, `rcloneCopy`, `appReceiver`, `zvolPush`, `mailExport`, `s3Pull`, `offsiteBackup`, `offsiteLuks`, `backups` |
| `systemManagerModules` | `snapperBackup` (system-manager only; no `nixosModules` export), `offsiteLuks` (also a `nixosModules` export) |
| `lib` | `tree`, `appBackups`, `appBackupImage`, `appBackupCoverage` |
| `checks` | the checks listed under [Checks and tests](#checks-and-tests), for `x86_64-linux` and `aarch64-linux` |
| `formatter` | `nixfmt-rfc-style` for each supported system |

There is no `packages` output.

## Options

Every option below is declared in `modules/`. "required (no default)" means
evaluation fails when the option is omitted. `mkEnableOption` options default
to `false`.

### `nixbackup.destinations` — `modules/destinations.nix`

Enforces `canmount=noauto` and `readonly=on` (both set locally) plus an
unmounted state on backup receive-destination datasets, re-asserted by a
boot-style oneshot and a timer.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.destinations.enable` | bool | `false` | Enable the invariant enforcement service and timer. |
| `nixbackup.destinations.datasets` | list of string | `[ ]` | Receive-destination datasets to enforce; enabling with an empty list fails an assertion. |
| `nixbackup.destinations.recursive` | bool | `true` | Also enforce on every existing descendant of each listed dataset. |
| `nixbackup.destinations.interval` | string | `"1h"` | Re-assertion interval (`OnUnitActiveSec`); the first run is `OnActiveSec = "2min"`. |

### `nixbackup.autobootstrap` — `modules/autobootstrap.nix`

Discovers replication plan roots at runtime from ZFS user-properties and seeds
each missing destination dataset with one `zfs send -w | zfs receive -u`.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.autobootstrap.enable` | bool | `false` | Enable the bootstrap service and timer. |
| `nixbackup.autobootstrap.sourcePool` | string | required (no default) | Root dataset scanned recursively for plan roots. |
| `nixbackup.autobootstrap.enabledProperty` | string | `"org.nixbackup:enabled"` | Local user-property marking a plan root when its value is `on`. Only filesystems and volumes are read: a property set locally on a snapshot does not make it a root. |
| `nixbackup.autobootstrap.destinationProperty` | string | `"org.nixbackup:destination"` | User-property on a plan root holding its destination dataset. |
| `nixbackup.autobootstrap.declaredDestinations` | attrs of string | `{ }` | Declared source-to-destination map; wins over the stored property and seeds the root even when its properties are not stored yet. |
| `nixbackup.autobootstrap.excludePatterns` | list of string | `[ ]` | Dataset prefixes (exact or `prefix/*`) skipped on both sides. |
| `nixbackup.autobootstrap.interval` | string | `"1d"` | Scan interval (`OnUnitActiveSec`); first run is `OnActiveSec = "15min"`. |
| `nixbackup.autobootstrap.timeoutSec` | string | `"2h"` | `TimeoutStartSec` of the bootstrap service. |

### `nixbackup.monitor` — `modules/monitor.nix`

Evaluates configured backup targets from their artifacts on a timer and pushes
one result per target to a push-style endpoint. Enabling with no targets and no
journal checks fails an assertion.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.monitor.enable` | bool | `false` | Enable the evaluation service and timer. |
| `nixbackup.monitor.pushUrl` | string | required (no default) | Base URL of the push endpoint. |
| `nixbackup.monitor.pushUrlSuffix` | string | `""` | Path inserted after the key and before the query string. |
| `nixbackup.monitor.group` | string | `"backups"` | Prefix of the push key: `<group>_<name>`. |
| `nixbackup.monitor.tokenFile` | null or string | `null` | File holding a bearer token; null sends no Authorization header. |
| `nixbackup.monitor.interval` | string | `"6h"` | Evaluation interval (`OnUnitActiveSec`); first run is `OnActiveSec = "10min"`. |
| `nixbackup.monitor.targets` | attrs of target submodule | `{ }` | Targets to evaluate; each attribute name is one push key. |
| `nixbackup.monitor.journalChecks` | attrs of journal-check submodule | `{ }` | Units whose own journals are scanned for failure signatures. |

Each result is `POST <pushUrl>/<group>_<name><pushUrlSuffix>?success=<true|false>&error=<url-encoded text>`.

#### `nixbackup.monitor.targets.<name>`

| option | type | default | purpose |
|---|---|---|---|
| `...kind` | enum: `btrfs-received`, `btrfs-mtime`, `zfs-leaves`, `stampfile`, `zfs-dynamic` | required (no default) | How freshness is derived from the artifact. |
| `...paths` | list of string | `[ ]` | Filesystem paths or ZFS datasets to evaluate; unused for `zfs-dynamic`. |
| `...maxAgeHours` | int | `0` | Age in hours above which the target fails; for `zfs-dynamic` only a fallback when `cadence` is unset. |
| `...runtimeFile` | null or string | `null` | `stampfile` only: a file with the job's measured run time in seconds; the limit becomes `maxAgeHours` plus it, compared in seconds. |
| `...runtimeDefaultSeconds` | unsigned int | `0` | `stampfile` with `runtimeFile`: the run time assumed until the file exists. |
| `...pendingSince` | null or string | `null` | `stampfile` only: a file whose time is the target's registration; a missing stamp is pending (healthy, with the reason) until one limit has passed since then. |
| `...excludePatterns` | list of string | `[ ]` | `zfs-dynamic` only: prefixes excluded from the structural diff and freshness scan on both sides. |
| `...retainedDestinationPatterns` | list of string | `[ ]` | `zfs-dynamic` only: destination prefixes accepted as deliberately retained after their source disappeared. |
| `...enabledProperty` | string | `"org.nixbackup:enabled"` | `zfs-dynamic` only: plan-root property, kept in sync with `autobootstrap`. A snapshot is never a root. |
| `...declaredDestinations` | attrs of string | `{ }` | `zfs-dynamic` only: plan root → destination. When not empty these are the only plan roots; a stored plan that is not declared is not watched, and nothing says so. Before it is first set, see below. |
| `...destinationProperty` | string | `"org.nixbackup:destination"` | `zfs-dynamic` only: destination property, kept in sync with `autobootstrap`. |
| `...scanRoot` | string | `""` | `zfs-dynamic` only: root scanned for plan roots; required for that kind. |
| `...cadence` | null or cadence submodule | `null` | `zfs-dynamic` only: cadence-aware deadline instead of the flat `maxAgeHours`. |

Setting `declaredDestinations` (here or on `autobootstrap`) stops the search for stored plans: a plan that is stored and not declared is
neither seeded nor watched, and nobody is told. Before it is first set, compare the stored plans with the declared list once by hand, and
put the declared list as evaluated into the text of the commit that sets it.

A `zfs-dynamic` target's journal line ends with the number of source datasets it held against their destinations. Declared plans with no
dataset to look at are a finding (`looked-at-no-dataset`).

#### `nixbackup.monitor.targets.<name>.cadence` and `nixbackup.monitor.journalChecks.<name>.since`

| option | type | default | purpose |
|---|---|---|---|
| `...weekdays` | list of enum: `Mon` … `Sun` | `[ "Mon" "Tue" "Wed" "Thu" "Fri" ]` | Weekdays the job is expected to run, UTC. |
| `...atHour` | int 0–23 | required (no default) | Expected run hour, UTC. |
| `...atMinute` | int 0–59 | `0` | Expected run minute, UTC. |
| `...slackHours` | unsigned int | `2` | Hours of slack after the expected run before a missing artifact counts as stale. |

#### `nixbackup.monitor.journalChecks.<name>`

| option | type | default | purpose |
|---|---|---|---|
| `...unit` | string | required (no default) | systemd unit whose journal is scanned; its exit code is not consulted. |
| `...patterns` | list of string | required (no default) | `grep -E` alternation; any match in the window is a failure. |
| `...since` | cadence submodule | required (no default) | Cadence defining the scan window's start. |
| `...excludeDestinationsOf` | null or string | `null` | Name of a `targets` entry of kind `zfs-dynamic` whose excluded prefixes, resolved to destination paths, are filtered out. |
| `...excludeDestinations` | list of string | `[ ]` | Destination paths named literally whose matching failures are accepted. |
| `...excludeCondition` | null or string | `null` | One ERE naming the accepted failure condition; required whenever an exclusion is configured. |

### `nixbackup.btrbkPush` — `modules/btrbk-push.nix`

Renders settings for the upstream `services.btrbk` module: the push shape of
BTRFS replication, run on a host that may hold outbound credentials.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.btrbkPush.enable` | bool | `false` | Enable the btrbk instance. |
| `nixbackup.btrbkPush.targetHost` | string | required (no default) | btrbk target hostname. |
| `nixbackup.btrbkPush.targetUser` | string | `"root"` | SSH user on the target. |
| `nixbackup.btrbkPush.targetPath` | path | required (no default) | Receive directory on the target. |
| `nixbackup.btrbkPush.sshIdentityFile` | path | required (no default) | SSH private key used by the push. |
| `nixbackup.btrbkPush.subvolumes` | list of string | required (no default) | Source subvolumes, named relative to `sourceVolume`. |
| `nixbackup.btrbkPush.sourceVolume` | path | required (no default) | Parent volume and location of btrbk's `snapshot_dir`. |
| `nixbackup.btrbkPush.snapshotDir` | path | required (no default) | Where btrbk keeps local snapshots before shipping them. |
| `nixbackup.btrbkPush.snapshotPreserve` | string | required (no default) | btrbk `snapshot_preserve` on the source. |
| `nixbackup.btrbkPush.targetPreserve` | string | required (no default) | btrbk `target_preserve` on the receiver. |
| `nixbackup.btrbkPush.incremental` | enum: `yes`, `strict`, `no` | `"strict"` | btrbk `incremental` setting. |

The module always renders `send_compressed_data = "yes"`, `stream_compress = "no"`
and `target_preserve_min = "no"`, and schedules the instance hourly.

### `nixbackup.localSnapshots` — `modules/local-snapshots.nix`

Creates local, retained, read-only BTRFS snapshots for a remote puller. The
source half of the pull pair.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.localSnapshots.enable` | bool | `false` | Enable the snapshot service and timer. |
| `nixbackup.localSnapshots.source` | path | required (no default) | BTRFS subvolume to snapshot. |
| `nixbackup.localSnapshots.snapshotDir` | path | required (no default) | Snapshot directory; must be on the same BTRFS filesystem as `source`. |
| `nixbackup.localSnapshots.retain` | int | `24` | Number of snapshots kept; older ones are deleted on each run. |
| `nixbackup.localSnapshots.onCalendar` | string | `"hourly"` | systemd `OnCalendar=` for the snapshot timer. |

### `nixbackup.btrbkPull` — `modules/btrbk-pull.nix`

Reaches out to a remote `localSnapshots`, picks the newest snapshot and receives
the delta (or a full send when no shared parent survives). The receiver half.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.btrbkPull.enable` | bool | `false` | Enable the pull service and timer. |
| `nixbackup.btrbkPull.remoteHost` | string | required (no default) | Address of the node to pull from. |
| `nixbackup.btrbkPull.remoteUser` | string | `"root"` | SSH user on the remote node. |
| `nixbackup.btrbkPull.remoteSnapshotDir` | path | required (no default) | Remote snapshot directory; must match the remote's `localSnapshots.snapshotDir`. |
| `nixbackup.btrbkPull.targetPath` | path | required (no default) | Receive directory on this host; must be a real BTRFS filesystem. |
| `nixbackup.btrbkPull.sshIdentityFile` | path | required (no default) | Private key for the pull. |
| `nixbackup.btrbkPull.retainDays` | int | `14` | Delete received snapshots older than this many days; the newest is always kept. |
| `nixbackup.btrbkPull.onCalendar` | string | `"03:30"` | systemd `OnCalendar=` for the pull. |

### `nixbackup.filesPull` — `modules/files-pull.nix`

Copies a short list of files from a remote home over SSH, verifies the copy
against the remote with `sha256sum` before replacing anything, and fails the
unit on any mismatch. There is no `enable` option: the module is active when at
least one job is declared.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.filesPull.jobs` | attrs of job submodule | `{ }` | Named pulls; each becomes `nixbackup-files-pull-<name>.service` and a timer. |

Each `nixbackup.filesPull.jobs.<name>`:

| option | type | default | purpose |
|---|---|---|---|
| `...remote` | string | required (no default) | SSH destination (`user@host`). |
| `...sshOptions` | list of string | `[ ]` | Extra ssh arguments; `BatchMode=yes` and `StrictHostKeyChecking=yes` are always set. |
| `...root` | string | required (no default) | Remote directory the paths are relative to. |
| `...paths` | non-empty list of string | required (no default) | Relative files below `root`; absolute paths and `..` are rejected by an assertion. |
| `...destination` | string | required (no default) | Local directory receiving the files; it must already exist. |
| `...schedule` | string | `"weekly"` | systemd `OnCalendar=` of the pull (`Persistent = true`). |

### `nixbackup.rcloneCopy` — `modules/rclone-copy.nix`

Copies the files of an S3 bucket into a local directory, decrypted when the
bucket was written through an rclone crypt layer, so the copy opens without
rclone, the bucket or its keys. Each job is `nixbackup-rclone-copy-<name>.service`
and a timer. There is no `enable` option: the module is active when at least one
job is declared.

A run:

0. Optional, with `vfsCache` (crypt buckets only): files that an rclone mount
   of the same bucket holds complete and already uploaded in its VFS cache are
   taken from that cache instead of being downloaded again. As root (the cache
   belongs to the mount), `scripts/rclone-copy/seed.py` reads the cache's
   metadata and stages an item only when it is not dirty (no upload pending),
   every byte range is present, its remote fingerprint matches its size, and the
   copy does not hold that path yet. Each staged file is then proven against the
   bucket with `rclone cryptcheck`, which encrypts the local file with the nonce
   of the bucket's object and compares the object's MD5. It reads only the
   object's header. Only a proven file is linked into place. A file that
   differs, or whose object carries no MD5, is dropped and downloaded in step 1.
1. `rclone copy` from the bucket into `destination`. The copy only adds or
   updates: a file deleted from the bucket stays in the copy, a file changed in
   the bucket is replaced. Nothing in `destination` is ever deleted. The copy's
   report (`--combined`) names every file of the bucket with what the copy
   found: unchanged (same size and modification time), new, or replaced.
2. The proof. Every file that arrived in this run (new or replaced) is compared
   with its object in the bucket, and so is every file that an earlier failed
   run left unproven (`unproven` in the state directory, kept until proven).
   - With crypt, `rclone cryptcheck` encrypts the local file with the nonce of
     the object and compares the MD5 of the result with the object's MD5.
   - Without crypt, `rclone check` compares the MD5 of both sides.
   - An object that carries no MD5 is downloaded again and compared byte by byte
     (`rclone check --download`).

   A file that differs fails the run and stays unproven. A file the copy found
   unchanged was proven in the run in which it arrived.
3. The file and byte counts of both sides, of the files taken from the cache, and
   of the files proven and re-read go to the journal and to
   `/var/lib/nixbackup-rclone-copy/<name>/summary`.

The job lists the bucket on every run, by design. Clients upload to the bucket
directly, not through the host that runs the job, so the host does not see
what arrived. S3 stores without bucket notifications send no event to wait for.
A listing is then the only way to learn what is new. Steps 1 and 3 each list the
bucket once with `--fast-list` (one recursive listing at 1000 keys per
request): about `2 × ceil(objects / 1000)` list requests per run, and nothing
else is listed. Steps 0 and 2 add one HEAD and one ranged GET per file they
prove, and step 2 one full GET per arrived object without MD5. The
verification processes (`cryptcheck`, `check`) run at idle CPU and IO priority;
the copies run at the unit's normal priority.

The run fails, and writes `/var/lib/nixbackup-rclone-copy/<name>/failed` instead
of `verified` (both a bare epoch), when `destination` is not a mount point
(`requireMountpoint`), when rclone reports any error, when a file that arrived
differs from its object in the bucket, when a name in the bucket
cannot be decrypted (crypt `strict_names`: a wrong password or a foreign object
is an error, not a skipped file), or when the bucket lists no file while the
copy holds files (`allowEmptySource`). With `vfsCache` it also fails, and
deletes nothing, when its staging directory `<destination>/.nixbackup-seed`
holds files it did not stage, or when a copy creates that directory (the bucket
uses the name). `monitorTargets` turns `verified` into a
`stampfile` target per job.

Credentials are files holding one value each, handed to the job through
systemd `LoadCredential`, so they may be root-only. The job writes the rclone
configuration into its `RuntimeDirectory` (tmpfs, mode 0700, removed when the
unit stops) and passes it with `--config`; no value is placed in the Nix store,
the journal, the environment or a command line. History is not the module's job:
put `destination` on a dataset that your snapshot tool snapshots.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.rcloneCopy.jobs` | attrs of job submodule | `{ }` | Named copies; each becomes `nixbackup-rclone-copy-<name>.service` and a timer. |
| `nixbackup.rcloneCopy.monitorTargets` | attrs | derived (read-only) | One `stampfile` monitor target per job, named `rclone-copy-<name>`. |

Each `nixbackup.rcloneCopy.jobs.<name>`:

| option | type | default | purpose |
|---|---|---|---|
| `...remote.provider` | string | `"Other"` | rclone's s3 provider. |
| `...remote.endpoint` | null or string | `null` | S3 endpoint URL. |
| `...remote.region` | null or string | `null` | S3 region. |
| `...remote.bucket` | string | required (no default) | The bucket, optionally `bucket/prefix`. |
| `...remote.extraConfig` | attrs of string | `{ }` | More s3 remote options as rclone config keys. |
| `...crypt` | null or crypt submodule | `null` | The rclone crypt layer the bucket was written through: `filenameEncryption` (`"standard"`), `directoryNameEncryption` (`true`). Null copies the objects as they are. |
| `...credentials.accessKeyIdFile` | string | required (no default) | File holding the S3 access key id. |
| `...credentials.secretAccessKeyFile` | string | required (no default) | File holding the S3 secret access key. |
| `...credentials.cryptPasswordFile` | null or string | `null` | File holding the crypt password, plain; required with `crypt` (assertion). |
| `...credentials.cryptSaltFile` | null or string | `null` | File holding the crypt salt (rclone's `password2`), plain; required with `crypt` (assertion). |
| `...destination` | string | required (no default) | Directory receiving the files; normally a dataset's mount point. Its top directory is given to `user`:`group` with mode 0700 at every start. |
| `...requireMountpoint` | bool | `true` | Refuse to run unless `destination` is a mount point. |
| `...user` | string | required (no default) | User the job runs as; it owns the copy. The module creates no user. |
| `...group` | string | required (no default) | Group the job runs as. |
| `...schedule` | string | `"daily"` | systemd `OnCalendar=` of the run (`Persistent = true`). |
| `...vfsCache` | null or string | `null` | `--cache-dir` of an rclone mount (`--vfs-cache-mode full` or `writes`) of the same crypt remote at its root. Complete, uploaded files are taken from it after a `cryptcheck` proof (step 0). Requires `crypt` (assertion). |
| `...vfsCacheRemote` | null or string | `null` | The mounted remote's name, i.e. the mount's directory below `vfs/` and `vfsMeta/`. Null means the only directory below `vfsMeta/`; with several, nothing is taken from the cache. The mount must read this remote from a configuration file: rclone names a remote set by `RCLONE_CONFIG_<NAME>_*` variables `<name>{hash}`, and the hash changes with every freshly obscured password. |
| `...allowEmptySource` | bool | `false` | Accept a bucket that lists no file while the copy holds files. |
| `...package` | package | `pkgs.rclone` | rclone. |
| `...transfers` | null or positive int | `null` | rclone `--transfers`; null keeps rclone's default. |
| `...extraArgs` | list of string | `[ ]` | More flags for `rclone copy`. |
| `...maxAgeHours` | positive int | `26` | Freshness deadline of the job's monitor target. |

### `nixbackup.s3Pull` — `modules/s3-pull.nix`

Nightly S3-to-ZFS prefix syncs: each declared source (`<volume>` → `<bucket>/<prefix>`) is synced
with `rclone sync --size-only` from the S3 remote into the leaf dataset mount
`<mountRoot>/<bucket>/<prefix>`, under a wall-clock run budget (checked before each volume and
enforced per sync with `timeout -k 60`), with retries, an atomic `status.json` plus `kept/<volume>`
file tracking, arrival-proof registration in `nixbackup.backups`, and optional Prometheus textfile
metering. Log stats and the arrival proof are delegated to the caller-supplied `cbkp` package
(`cbkp pull-stats`, `cbkp pull-proof`); the module stores no credentials (they arrive as systemd
credentials) and hardcodes no remote, pool or secret path.

The layout unit (`<unitName>-layout.service`, enabled by default) converges only `<datasetRoot>`
and each bucket parent `<datasetRoot>/<bucket>`; it never creates a missing leaf dataset — a
missing leaf is an error, so an accidental full download from S3 never starts. The sync service
itself also refuses a volume whose leaf dataset is missing. A run restricted through the
`STORAGE_BACKUP_ONLY` environment variable (space-separated volume names) records `partial: true`
and never advances `lastSuccess`.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.s3Pull.enable` | bool | `false` | Enable the nightly sync service, timer, layout unit, and arrival proof. |
| `nixbackup.s3Pull.cbkpPackage` | null or package | `null` | Package providing `bin/cbkp` (`pull-stats` and `pull-proof`); required when enabled. |
| `nixbackup.s3Pull.rclonePackage` | package | `pkgs.rclone` | rclone. |
| `nixbackup.s3Pull.zfsPackage` | package | `config.boot.zfs.package` | ZFS tools (`zfs`). |
| `nixbackup.s3Pull.unitName` | string | `"nixbackup-s3-pull"` | Service, timer, and `nixbackup.backups` id; the layout unit is `<unitName>-layout`. |
| `nixbackup.s3Pull.datasetRoot` | string | required (no default) | ZFS dataset root below which `<datasetRoot>/<bucket>/<prefix>` datasets live; non-empty, no leading `/`. |
| `nixbackup.s3Pull.mountRoot` | string | `"/${config.nixbackup.s3Pull.datasetRoot}"` | Filesystem mount root corresponding to `datasetRoot`. |
| `nixbackup.s3Pull.sources` | attrs of string | `{ }` | `<volume>` → `<bucket>/<prefix>` remote paths to sync; non-empty when enabled. |
| `nixbackup.s3Pull.remote.name` | string | `"src"` | rclone remote name (alphanumeric). |
| `nixbackup.s3Pull.remote.provider` | string | `"Other"` | rclone S3 provider. |
| `nixbackup.s3Pull.remote.endpoint` | string | required (no default) | S3 endpoint URL. |
| `nixbackup.s3Pull.remote.region` | string | `""` | Optional S3 region. |
| `nixbackup.s3Pull.remote.extraEnv` | attrs of string | `{ }` | Extra `RCLONE_CONFIG_<UPPER>_<KEY>` values (e.g. `FORCE_PATH_STYLE = "true"`). |
| `nixbackup.s3Pull.credentials` | null or submodule | `null` | Plain one-value credential files (`accessKeyIdFile`, `secretAccessKeyFile`) via systemd `LoadCredential`. Exactly one of `credentials`/`environmentFile`. |
| `nixbackup.s3Pull.environmentFile` | null or string | `null` | Shell-sourceable env file defining the `RCLONE_CONFIG_<UPPER>_*` pair, via `LoadCredential`. |
| `nixbackup.s3Pull.stateDirectory` | string | `config.nixbackup.s3Pull.unitName` | Relative systemd `StateDirectory=` below `/var/lib/`. |
| `nixbackup.s3Pull.schedule` | string | `"*-*-* 03:40:00"` | `OnCalendar=` of the timer (`Persistent = true`). |
| `nixbackup.s3Pull.randomizedDelaySec` | string | `"10min"` | `RandomizedDelaySec=` of the timer. |
| `nixbackup.s3Pull.runBudgetSeconds` | positive int | `64800` (18 h) | Wall-clock budget; checked per volume and enforced per sync. |
| `nixbackup.s3Pull.runtimeMaxSec` | string | `"20h"` | systemd `RuntimeMaxSec=`. |
| `nixbackup.s3Pull.runMinutes` | positive int | `120` | Assumed run time for `nixbackup.backups` until measured. |
| `nixbackup.s3Pull.retries` | positive int | `4` | Total attempts per volume before recording a failure. |
| `nixbackup.s3Pull.retrySleepSeconds` | unsigned int | `300` | Sleep between failed attempts. |
| `nixbackup.s3Pull.transfers` | positive int | `8` | rclone `--transfers`. |
| `nixbackup.s3Pull.checkers` | positive int | `8` | rclone `--checkers`. |
| `nixbackup.s3Pull.extraRcloneArgs` | list of string | timeout/contimeout/retries/stats flags | Additional arguments passed to `rclone sync`. |
| `nixbackup.s3Pull.after` | list of string | `[ ]` | Extra `after` units for the sync service. |
| `nixbackup.s3Pull.requires` | list of string | `[ ]` | Extra `requires` units for the sync service. |
| `nixbackup.s3Pull.meter.enable` | bool | `false` | Write Prometheus textfile counters/gauges on each volume sync. |
| `nixbackup.s3Pull.meter.sourceLabel` | string | `"s3"` | `source` label value in the metrics and `meter.json`. |
| `nixbackup.s3Pull.meter.textfileDir` | string | `"/var/lib/node-exporter-textfile"` | Directory where the `.prom` file is written atomically. |
| `nixbackup.s3Pull.meter.fileName` | string | `"${config.nixbackup.s3Pull.unitName}.prom"` | Filename inside `textfileDir` (no `/` or `..`). |
| `nixbackup.s3Pull.layout.enable` | bool | `true` | Converge `<datasetRoot>` and bucket parents only; never create leaf datasets. |
| `nixbackup.s3Pull.layout.readmeText` | null or string | `null` | Optional README written to `<mountRoot>/README.md` by the layout unit. |

### `nixbackup.offsiteBackup` — `modules/offsite-backup.nix`

The last-resort off-site backup: one sealed set per run to PostgreSQL (`cbkp offsite push`), a
monthly check of the store (`cbkp offsite check`), its arrival proof (`cbkp offsite prove`,
registered in `nixbackup.backups`), and the optional spool receive door (`cbkp offsite receive`
behind a restricted forced SSH command). The module is parameterized with zero private values:
the caller supplies the item list, the single age recipient, the PostgreSQL host, the
budget/retention numbers, the spool directory and the spool door credentials. The `cbkp` package
is caller-supplied; the password file is loaded as the systemd credential `pgpass` and producing
the plain file stays the caller's job (no unseal unit is created here).

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.offsiteBackup.enable` | bool | `false` | Enable the push unit, the monthly check, the arrival proof and (when asked) the spool door. |
| `nixbackup.offsiteBackup.cbkpPackage` | null or package | `null` | Package providing `bin/cbkp` (`offsite push\|check\|prove\|receive`); required when enabled. |
| `nixbackup.offsiteBackup.upload` | bool | `true` | Upload the sealed set (`UPLOAD=1`); false is a dry run (`UPLOAD=0`, no `pgpass`, no `PGHOST`). |
| `nixbackup.offsiteBackup.recipient` | string | required | The single age X25519 recipient (`age1` plus 58 bech32 characters). |
| `nixbackup.offsiteBackup.items` | list of item submodule | `[ ]` | Items of one sealed set, rendered to the `ITEMS` JSON file; non-empty, unique `[a-z0-9-]+` names, `min < max`, no `unseal` in any path field. |
| `nixbackup.offsiteBackup.budgetBytes` | positive int | `268435456` | `BUDGET=` — ciphertext budget of the whole store. |
| `nixbackup.offsiteBackup.keep.daily` | positive int | `7` | `KEEP_DAILY=`. |
| `nixbackup.offsiteBackup.keep.weekly` | positive int | `4` | `KEEP_WEEKLY=`. |
| `nixbackup.offsiteBackup.keep.monthly` | positive int | `6` | `KEEP_MONTHLY=`. |
| `nixbackup.offsiteBackup.spool.enable` | bool | `false` | Create the spool user and its restricted forced-command receive door. |
| `nixbackup.offsiteBackup.spool.directory` | string | `""` | `SPOOL_DIR=`; required when `spool.enable`. |
| `nixbackup.offsiteBackup.spool.user` | string | `"offsite-spool"` | System user owning the spool door. |
| `nixbackup.offsiteBackup.spool.group` | string | `config.nixbackup.offsiteBackup.spool.user` | Group owning the spool door. |
| `nixbackup.offsiteBackup.spool.home` | null or string | `null` | Spool user home; null derives the parent of `spool.directory`. |
| `nixbackup.offsiteBackup.spool.authorizedKeys` | list of `{ key; from; }` | `[ ]` | Door keys, rendered as `restrict,from="...",command="..." <key>`; at least one when `spool.enable`. |
| `nixbackup.offsiteBackup.spool.from` | list of string | `[ ]` | Shared `from=` patterns; non-empty when `spool.enable`. |
| `nixbackup.offsiteBackup.spool.maxBytes` | positive int | `67108864` | `MAX_BYTES=` for `receive`. |
| `nixbackup.offsiteBackup.spool.keep` | unsigned int | `3` | `KEEP=` for `receive`. |
| `nixbackup.offsiteBackup.stateDirectory` | string | `"offsite-backup"` | `STATE_DIR=` below `/var/lib` (mode 0700). |
| `nixbackup.offsiteBackup.checkStateDirectory` | string | `"offsite-backup-check"` | `StateDirectory=` of the monthly check. |
| `nixbackup.offsiteBackup.pg.host` | string | `""` | `PGHOST=`; required when `upload`. |
| `nixbackup.offsiteBackup.pg.passFile` | string | `""` | One-line password file, loaded as credential `pgpass`; required when `upload`. |
| `nixbackup.offsiteBackup.push.unitName` | string | `"nixbackup-offsite-backup"` | The push service (and its timer, when scheduled). |
| `nixbackup.offsiteBackup.push.afterUnits` | list of string | `[ ]` | Event start: units the push is after/wants; no timer of its own. |
| `nixbackup.offsiteBackup.push.schedule` | null or string | `null` | `OnCalendar=` of the push timer; exactly one of `afterUnits`/`schedule`. |
| `nixbackup.offsiteBackup.push.runMinutes` | positive int | `360` | Assumed run time for the arrival proof's limit until measured. |
| `nixbackup.offsiteBackup.check.enable` | bool | `true` | The monthly check unit; only when `upload`. |
| `nixbackup.offsiteBackup.check.unitName` | string | `"nixbackup-offsite-backup-check"` | The check service and timer. |
| `nixbackup.offsiteBackup.check.schedule` | string | `"*-*-01 07:00:00"` | `OnCalendar=` of the check timer. |
| `nixbackup.offsiteBackup.check.maxAgeDays` | positive int | `35` | `MAX_AGE_DAYS=`; must exceed 2. |
| `nixbackup.offsiteBackup.proof.enable` | bool | `upload` | Register `nixbackup.backups."offsite-backup"` with the `cbkp offsite prove` proof. Defaults to `upload`: a dry run has no PostgreSQL to prove against. |
| `nixbackup.offsiteBackup.proof.boundByUnit` | string | `""` | Event unit bounding an event-started push; required when `proof.enable` and `push.schedule` is null. |

Each `nixbackup.offsiteBackup.items.<n>`:

| option | type | default | purpose |
|---|---|---|---|
| `...name` | string | required | `[a-z0-9-]+`, unique. |
| `...kind` | enum | required | `text\|dir\|file\|luks\|raw\|spool`. |
| `...min` | unsigned int | required | Minimum ciphertext size. |
| `...max` | positive int | required | Maximum ciphertext size; must exceed `min`. |
| `...path` | null or string | `null` | Single source file. |
| `...dir` | null or string | `null` | Source directory. |
| `...glob` | null or string | `null` | File glob below `dir`. |
| `...paths` | list of string | `[ ]` | Source files. |
| `...published` | list of string | `[ ]` | Published header paths. |
| `...stanza` | string | `"X25519"` | age stanza (for example `scrypt` for an item stored as it is). |
| `...maxAgeDays` | null or unsigned int | `null` | Maximum age of the newest source copy. |

### `nixbackup.offsiteLuks` — `modules/offsite-luks.nix`

Exported as both `nixosModules.offsiteLuks` and `systemManagerModules.offsiteLuks`. The
laptop half of the off-site spool push: seal this machine's LUKS headers on the machine
(`cbkp offsite seal`, in the unit's tmpfs runtime directory) and push the ciphertext over
SSH into the spool receive door of `nixbackup.offsiteBackup` above (slice 01, the server
half). Only ciphertext leaves the machine. Away from every spool address the unit logs one
line and exits 0 (the next run retries); a spool refusal fails the unit. Freshness is
judged server-side by `offsiteBackup`'s check/prove, so this module registers no arrival
proof (system-manager hosts have no `nixbackup.backups`). It touches only
`systemd.services`, `systemd.timers` and assertions, so it evaluates under both NixOS and
system-manager.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.offsiteLuks.enable` | bool | `false` | Enable the daily seal-and-push unit. |
| `nixbackup.offsiteLuks.cbkpPackage` | null or package | `null` | Package providing `bin/cbkp` (`offsite seal`); required when enabled. |
| `nixbackup.offsiteLuks.recipient` | string | required | The single age X25519 recipient (`age1` plus 58 bech32 characters). |
| `nixbackup.offsiteLuks.item.name` | string | `"luks-headers"` | `[a-z0-9-]+`; the one sealed item. |
| `nixbackup.offsiteLuks.item.kind` | string | `"luks"` | `raw`/`spool` are refused (seal rejects stored-as-is items). |
| `nixbackup.offsiteLuks.item.min` | unsigned int | `16384` | Minimum ciphertext size; must be below `max`. |
| `nixbackup.offsiteLuks.item.max` | positive int | `67108864` | Maximum ciphertext size. |
| `nixbackup.offsiteLuks.item.published` | list of string | `[ ]` | Published header paths. |
| `nixbackup.offsiteLuks.spool.user` | string | `"offsite-spool"` | SSH user on the spool host. |
| `nixbackup.offsiteLuks.spool.hosts` | list of string | required | Spool addresses tried in order; non-empty when enabled. |
| `nixbackup.offsiteLuks.spool.port` | unsigned int | `22` | SSH port of the spool host. |
| `nixbackup.offsiteLuks.spool.knownHostsFile` | string | required | known_hosts file pinning the spool host key(s); never learned. |
| `nixbackup.offsiteLuks.spool.sshKeyFile` | null or string | `null` | Plain key path, loaded as the systemd credential `ssh-key`; exactly one key source required. |
| `nixbackup.offsiteLuks.spool.prepareKeyScript` | null or string | `null` | Caller fragment writing `$RUNTIME_DIRECTORY/ssh-key` (0600) -- where unsealing lives; exactly one key source required. |
| `nixbackup.offsiteLuks.stateDirectory` | string | `"offsite-luks"` | `STATE_DIR=` below `/var/lib` (mode 0700). |
| `nixbackup.offsiteLuks.schedule` | string | `"daily"` | `OnCalendar=` of the timer. |
| `nixbackup.offsiteLuks.randomizedDelaySec` | string | `"1h"` | `RandomizedDelaySec=` of the timer. |
| `nixbackup.offsiteLuks.connectTimeoutSeconds` | positive int | `10` | SSH `ConnectTimeout=` per address. |

### `nixbackup.appReceiver` — `modules/app-receiver.nix`

The receiver side of `lib.appBackups`: datasets for bucket and file copies,
forced-command SSH doors for senders, and an idle-priority verification started
by an arrival path unit.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.appReceiver.enable` | bool | `false` | Enable the receiver's units and users. |
| `nixbackup.appReceiver.stateDir` | string | `"/var/lib/app-backups"` | Arrival stamps and verdicts. |
| `nixbackup.appReceiver.buckets` | list of attrs | `[ ]` | `lib.appBackups` `host.buckets` entries (`bucket`, `dataset`, `mount`, `seed`). |
| `nixbackup.appReceiver.files.user` | string | `"app-backup"` | Unprivileged user the file pushes write as. |
| `nixbackup.appReceiver.files.apps` | list of attrs | `[ ]` | `host.files` entries (`app`, `dataset`, `mount`). |
| `nixbackup.appReceiver.files.keys` | attrs of string | `{ }` | Public push key per file app; an app without a key gets no door. |
| `nixbackup.appReceiver.files.from` | list of string | `[ ]` | Source addresses the file keys are accepted from. |
| `nixbackup.appReceiver.streams.user` | string | `"zvol-stream"` | Unprivileged user the stream receives run as. |
| `nixbackup.appReceiver.streams.resources` | list of string | `[ ]` | `host.streams` resources. |
| `nixbackup.appReceiver.streams.prefixes` | attrs of string | `{ }` | `host.streamPrefixes`: sender to destination subtree. |
| `nixbackup.appReceiver.streams.senders` | attrs of sender submodule | `{ }` | Sender nodes, keyed like `prefixes`. |
| `nixbackup.appReceiver.verifyItems` | list of attrs | `[ ]` | `lib.appBackups` `verifyItems` entries. |
| `nixbackup.appReceiver.monitorTargets` | attrs | derived (read-only) | One `stampfile` monitor target per verified item. |
| `nixbackup.appReceiver.maxAgeHours` | int | `26` | Freshness deadline used by the derived monitor targets. |
| `nixbackup.appReceiver.receiveDestinations` | list of string | derived (read-only) | Stream destination roots, for `destinations.datasets`. |

Each `nixbackup.appReceiver.streams.senders.<name>`:

| option | type | default | purpose |
|---|---|---|---|
| `...address` | string | required (no default) | The one address the sender's key is accepted from. |
| `...key` | string | required (no default) | The sender's public key. |

### `nixbackup.backups` — `modules/backups.nix`

The arrival proof of every backup job: a backup counts only when its destination
proves that this run's data arrived. Each entry names the job's unit and a proof,
an executable run as `<proof> <epoch of the run's start>` that reads the
destination with the destination's own tools. For every entry the module adds
`backup-proof-<id>.service` (started by the job's `OnSuccess=`; it fails when the
proof fails and, on a pass, writes `/var/lib/nixbackup/proofs/<id>`) and, when
`nixbackup.monitor` is enabled, a stampfile target `proof-<id>` whose limit is
derived: the period of the job's timer plus the run time the system measured (the
longest of the last 14 passes, kept by the proof unit; `runMinutes` only until the
first pass). A new registration is pending, not red, until one limit has passed
since it became active. Registered by the modules themselves: `zvolPush` (the
round's snapshot on the receiver), `filesPull` (the destination against the sums
the run verified), `rcloneCopy` (this run's verdict and the copy's counts),
`mailExport` (this run's stamp and every account's copy), `appReceiver` (every set
that arrived before the run has a `verified` verdict; new option `arrivalSchedule`,
the senders' schedule that bounds it) and `btrbkPull` (a completed receive of this
run). `btrbkPush` has no proof yet. With `nixbackup.textfileDir` set (node_exporter's textfile directory), every
proof writes its readings there for the host's collector:
`corbet_backup_proof_last_success_timestamp_seconds`,
`corbet_backup_proof_last_failure_timestamp_seconds` and
`corbet_backup_proof_deadline_seconds` (the derived limit), labelled `backup`
and `unit`; the watcher is whatever reads them (alert rules on the receiving
side), not the local monitor. The nixbackup modules register their own jobs; the flake check
`backup-proofs` proves that every unit they create is registered, and that a
declaration without a proof, without a bounding schedule or with an underivable
calendar does not evaluate.

| option | type | default | purpose |
|---|---|---|---|
| `...unit` | string | required (no default) | The job's systemd service. |
| `...proof` | path | required (no default) | The destination-side proof of this run. |
| `...runMinutes` | positive int | required (no default) | Run time assumed until the proof unit has measured one. |
| `...schedule` | null or calendar string(s) | `null` | For a job without a timer: the schedule that bounds it. |
| `...boundBy` | null or string | `null` | For a job without a timer: the event that starts it. |
| `...every` | null or positive int | `null` | A continuous job (a sync daemon): the proof runs on its own timer every so many seconds; exit 0 in sync, 1 catching up, else a failure; the limit's run-time part is the longest measured catch-up. |
| `...proofService` | attrs | `{ }` | Merged into `backup-proof-<id>.service`: the job's own identity and credential source for a proof that needs them (the proof runs as the unit's user; the bookkeeping stays root's). |
| `...monitor` | bool | `true` | Add the `proof-<id>` row to `nixbackup.monitor`. |

### `nixbackup.zvolPush` — `modules/zvol-push.nix`

The sender side of `lib.appBackups` streams: one znapzend round per night,
with the mounted filesystem frozen around the snapshot, sending raw increments
to the receiver. Each stream gets a `zvol-push-<name>` service and timer, gated
by `ConditionPathIsMountPoint` on the stream's mountpoint.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.zvolPush.enable` | bool | `false` | Enable the per-stream units and SSH configuration. |
| `nixbackup.zvolPush.streams` | attrs of stream submodule | `{ }` | Streams by name; the name is the destination's last path element. |
| `nixbackup.zvolPush.hostAlias` | string | required (no default) | SSH `Host` alias of the receiver. |
| `nixbackup.zvolPush.hostName` | string | required (no default) | Receiver address. |
| `nixbackup.zvolPush.user` | string | required (no default) | Receiver's stream user. |
| `nixbackup.zvolPush.identityFile` | string | required (no default) | SSH identity for the receiver. |
| `nixbackup.zvolPush.knownHosts` | string | required (no default) | Receiver host-key line(s). |
| `nixbackup.zvolPush.destinationRoot` | string | required (no default) | This node's subtree on the receiver. |
| `nixbackup.zvolPush.sourcePlan` | string | required (no default) | znapzend retention on the source. |
| `nixbackup.zvolPush.destinationPlan` | string | required (no default) | znapzend retention on the receiver. |
| `nixbackup.zvolPush.onCalendar` | string | required (no default) | When the nightly round runs. |
| `nixbackup.zvolPush.runMinutes` | positive int | required (no default) | Measured duration of the longest round, for the derived deadline of the arrival proofs. |

Every stream is registered in `nixbackup.backups` as `zvol-push-<name>`: after a
successful round, `backup-proof-zvol-push-<name>` finds the round's snapshot and
asks the receiver for `<destinationRoot>/<name>@<snapshot>`.

Each `nixbackup.zvolPush.streams.<name>`:

| option | type | default | purpose |
|---|---|---|---|
| `...dataset` | string | required (no default) | Zvol or dataset to snapshot and send. |
| `...mountpoint` | string | required (no default) | Where its filesystem is mounted on the sending node. |
| `...after` | list of string | `[ ]` | Units the round runs after. |

### `nixbackup.mailExport` — `modules/mail-export.nix`

Mirrors IMAP mailboxes to Maildir with mbsync and CalDAV/CardDAV collections to
`.ics`/`.vcf` with vdirsyncer: a daily incremental job plus one independent
monthly full copy. Success is two stamp files (`state/stamp-daily`,
`state/stamp-full`) suitable for `monitor` targets of kind `stampfile`.

Every mailbox the login can list is mirrored (`Patterns *`) except those matched
by `imap.excludeMailboxes`; containers marked `\NoSelect` are skipped. Folders
other accounts share with the login are included unless excluded there: with one
account entry per account (typically a master user logging in on behalf of each),
exclude the shared namespace so every folder lands once, under its owner.
Calendar and address-book collections are those below each account's own DAV
homes (the configured home URL, not the other homes a server may list). The server is only ever read: mail
is pulled (deletions are mirrored on the local side only) and both DAV storages
are read-only, so a local change never reaches the server (a deleted local file
comes back one run later).

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.mailExport.enable` | bool | `false` | Enable the export users, services and timers. |
| `nixbackup.mailExport.rootDir` | path | required (no default) | Directory receiving the export. |
| `nixbackup.mailExport.requireMountpoint` | bool | `true` | Refuse to run unless `rootDir` is a mountpoint. |
| `nixbackup.mailExport.user` | string | `"mailexport"` | System user the jobs run as. |
| `nixbackup.mailExport.group` | string | `"mailexport"` | Group of that user. |
| `nixbackup.mailExport.imap.host` | string | required (no default) | IMAP server (implicit TLS). |
| `nixbackup.mailExport.imap.port` | port | `993` | IMAPS port. |
| `nixbackup.mailExport.imap.excludeMailboxes` | list of string | `[ ]` | IMAP patterns of mailboxes not to mirror; with one tree per account, exclude the namespace of folders other accounts share with the login, so each folder is exported once, under its owner. |
| `nixbackup.mailExport.imap.pipelineDepth` | null or positive int | `null` | mbsync `PipelineDepth`; null keeps isync's default (unlimited). `1` sends one command at a time, for servers that mishandle pipelined commands. |
| `nixbackup.mailExport.dav.baseUrl` | string | required (no default) | CalDAV/CardDAV base URL with a trailing slash. |
| `nixbackup.mailExport.dav.calendarPath` | string | `"cal/@ACCOUNT@/"` | Calendar home relative to `baseUrl`. |
| `nixbackup.mailExport.dav.contactPath` | string | `"card/@ACCOUNT@/"` | Address-book home relative to `baseUrl`. |
| `nixbackup.mailExport.loginTemplate` | string | `"@ACCOUNT@"` | Login string; `@ACCOUNT@` becomes the account name, `@MASTER@` the content of `masterUserFile` (e.g. `"@ACCOUNT@%@MASTER@"`). |
| `nixbackup.mailExport.masterUserFile` | null or path | `null` | File with the name of the user that logs in on behalf of each account; read at run time through a systemd credential. |
| `nixbackup.mailExport.passwordFile` | null or path | `null` | Shared password file, read through a systemd credential. |
| `nixbackup.mailExport.accounts` | attrs of account submodule | `{ }` | Accounts to export, keyed by account name. |
| `nixbackup.mailExport.dailyAt` | string | `"01:40"` | `OnCalendar=` of the incremental job. |
| `nixbackup.mailExport.fullOn` | string | `"*-*-01 00:30:00"` | `OnCalendar=` of the monthly full copy. |
| `nixbackup.mailExport.fullKeep` | null or positive int | `null` | Newest full copies to keep; null keeps all. |
| `nixbackup.mailExport.mirrorDeletions` | bool | `false` | `false`: a message the server deleted stays in `current/` (the export only grows). `true`: it is removed too (mbsync `Sync Gone` + `ExpungeSolo Near`; a message only flagged as deleted stays, with its flag), so `current/` mirrors the server and the dataset's snapshots and the monthly full copies are the history. Events and cards are mirrored either way. |
| `nixbackup.mailExport.timeout` | string | `"12h"` | `TimeoutStartSec` of both jobs. |

Each `nixbackup.mailExport.accounts.<name>`:

| option | type | default | purpose |
|---|---|---|---|
| `...login` | null or string | `null` | Login for this account; null uses `loginTemplate`. |
| `...passwordFile` | null or path | `null` | Per-account password file; null uses the module's `passwordFile`. |
| `...mail` | bool | `true` | Mirror this account's mailboxes. |
| `...dav` | bool | `true` | Mirror this account's calendars and contacts. |
| `...directory` | string | the attribute name | Directory name below `current/` and `full/<month>/`. |

An account needs a password file of its own or the module's `passwordFile`, and
at least one account must be declared; both are assertions.

### `nixbackup.snapperBackup` — `modules/snapper-backup.nix`

Exported only as `systemManagerModules.snapperBackup`. It renders snapper-backup
(`snbk`) configuration and SSH transport for a non-NixOS system-manager host,
and pins the package's `snapper-backup.timer` schedule through a systemd
drop-in.

| option | type | default | purpose |
|---|---|---|---|
| `nixbackup.snapperBackup.enable` | bool | `false` | Render the backup configs, SSH config, timer drop-in and reapply service. |
| `nixbackup.snapperBackup.targetHost` | string | required (no default) | SSH host or alias for the receiver. |
| `nixbackup.snapperBackup.targetUser` | string | `"root"` | SSH user on the target. |
| `nixbackup.snapperBackup.targetPathPrefix` | path | required (no default) | Base receive directory; each backup's `targetSubvolume` is appended. |
| `nixbackup.snapperBackup.sshIdentityFile` | path | required (no default) | SSH private key used by the push. |
| `nixbackup.snapperBackup.sshExtraConfig` | lines | `""` | Extra lines spliced verbatim into the generated `Host` block. |
| `nixbackup.snapperBackup.onCalendar` | string | `"hourly"` | `OnCalendar=` pinned on `snapper-backup.timer`. |
| `nixbackup.snapperBackup.targetToolBins` | attrs of path | one entry per tool (see below) | Bare tool name to path on the receiver, rendered as snbk `target-<tool>-bin`. |
| `nixbackup.snapperBackup.backups` | attrs of backup submodule | `{ }` | One entry per snapper config; the attribute name must match the snapper config name. |
| `nixbackup.snapperBackup.distro` | enum: `arch`, `cachyos` | `"arch"` | Selects the distro's snapper config-template package, if any. |
| `nixbackup.snapperBackup.archPackages` | list of string | derived (read-only) | Package names for the selected `distro`; `arch` yields `[ ]`. |

The default `targetToolBins` is `btrfs`, `cat`, `ls`, `mkdir`, `rm`, `rmdir` and
`sha256sum`, each at `/run/current-system/sw/bin/<tool>`.

Each `nixbackup.snapperBackup.backups.<name>`:

| option | type | default | purpose |
|---|---|---|---|
| `...sourcePath` | path | required (no default) | Local path this snapper config snapshots. |
| `...targetSubvolume` | string | required (no default) | Subvolume name under `targetPathPrefix` on the receiver. |

## Usage

Minimal flake wiring two modules into one NixOS host:

```nix
{
  inputs.nixbackup.url = "github:<you>/nixbackup";

  outputs = { self, nixpkgs, nixbackup }: {
    nixosConfigurations.host-a = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        nixbackup.nixosModules.destinations
        nixbackup.nixosModules.monitor
        {
          nixbackup.destinations = {
            enable = true;
            datasets = [ "tank/backups/dbs" ];
          };

          nixbackup.monitor = {
            enable = true;
            pushUrl = "https://monitor.example.org/push";
            targets.database-mirror = {
              kind = "zfs-leaves";
              paths = [ "tank/backups/dbs/postgres" ];
              maxAgeHours = 30;
            };
          };
        }
      ];
    };
  };
}
```

A system-manager host uses the module from `systemManagerModules`:

```nix
nixbackup.systemManagerModules.snapperBackup
```

A `filesPull` job:

```nix
nixbackup.filesPull.jobs.box = {
  remote = "root@192.0.2.10";
  root = "/data";
  paths = [ "system/conf/ssh/ssh_host_ed25519_key" ];
  destination = "/tank/backups/files/box";
};
```

An `rcloneCopy` job of a crypt bucket, watched by the monitor:

```nix
nixbackup.rcloneCopy.jobs.media = {
  remote = { endpoint = "https://s3.example.org"; bucket = "media"; };
  crypt = { };
  credentials = {
    accessKeyIdFile = "/run/secrets/media-copy/access-key-id";
    secretAccessKeyFile = "/run/secrets/media-copy/secret-access-key";
    cryptPasswordFile = "/run/secrets/media-copy/crypt-password";
    cryptSaltFile = "/run/secrets/media-copy/crypt-salt";
  };
  destination = "/tank/backups/files/media";
  user = "media-copy";
  group = "media";
};
nixbackup.monitor.targets = config.nixbackup.rcloneCopy.monitorTargets;
```

More complete examples are in [`examples/configuration.nix`](examples/configuration.nix)
(destinations, autobootstrap and monitor on one host) and
[`examples/host/configuration.nix`](examples/host/configuration.nix) (the
configuration every check evaluates). [`examples/app-backups.nix`](examples/app-backups.nix)
is the input to `lib.appBackups` used by `examples/host/configuration.nix`.

## Library functions

### `lib.tree` — `lib/tree.nix`

Plain-builtins helpers for the backup tree shape
`<root>/<mechanism>/<machine>/<path below the source's pool or anchor>`.

| function | purpose |
|---|---|
| `masterPath ds` | The path of a dataset below its pool (`"tank/apps/db"` to `"apps/db"`); a pool alone throws. |
| `mirror { root, machine, dataset, mechanism ? "streams/zfs" }` | Derives a mirror destination. |
| `copy { root, machine, path, mechanism ? "files" }` | Derives a file-copy destination. |
| `violations { root, mechanisms, machines, datasets, allowWritable ? [ ] }` | Returns the rule violations in a dataset catalog as a list of messages; empty means sound. |

### `lib.appBackups` — `lib/app-backups.nix`

`nixbackup.lib.appBackups { inherit lib; } { apps; site; }` turns one declared
list of apps into the generated objects and module inputs. See
[`examples/app-backups.nix`](examples/app-backups.nix) for the input shape.

| output | contents |
|---|---|
| `apps` | The normalized app list. |
| `source.files` | Generated source-side Kubernetes objects per keyed app with volumes. |
| `source.readers` | Generated gateway reader objects per slot. |
| `receiver.objects` | Generated receiver-side Kubernetes objects. |
| `secretsSync` | Secrets-sync entries. |
| `verifyItems` | Verification items. |
| `markdown` | A generated documentation table. |
| `host` | `buckets`, `files`, `streams` and `streamPrefixes` for `nixbackup.appReceiver`. |
| `senders` | Streams for the sender nodes (`nixbackup.zvolPush`). |
| `any` | Whether any app is keyed or live. |

### `lib.appBackupCoverage` — `lib/app-backup-coverage.nix`

`nixbackup.lib.appBackupCoverage { pkgs, cbkpPackage, workloads, plan, fraDir ? "brh-fra-k8s", nasDir ? "nas-k8s", name ? "app-backup-coverage" }`
builds a check proving that every piece of state declared in a workloads tree (PVCs, hostPaths, buckets, DB
clusters) is covered by the caller's backup plan or named in its `exceptions` with a reason. It serializes
`plan` to JSON (`builtins.toJSON`), runs `${cbkpPackage}/bin/cbkp coverage --workloads <dir> --fra-dir <fraDir> --nas-dir <nasDir> --plan <plan.json>`,
then runs the same command (with `--quiet`) against a synthetic tree holding one unplanned PVC and requires
it to fail, naming `fra/pvc/nobackup/data` on stderr — a coverage check that cannot fail on an unplanned
claim proves nothing. All manifest scanning stays in the `cbkp` binary. The result carries `passthru.plan`
(the plan as passed) and `passthru.planFile` (the JSON file it ran against).

### `lib.appBackupImage` — `pkgs/app-backup-image.nix`

`nixbackup.lib.appBackupImage { inherit pkgs; }` (optionally `name`) builds a
layered image containing `cbkp` (fetched from its release by version and
hash, `releases.nix`), rsync and an ssh client; the push runs `cbkp push`. The default image name is defined in
`pkgs/app-backup-image.nix`. An optional `cbkpPackage` argument supplies the `cbkp` release package to layer in
instead (defaulting to the release pinned in `releases.nix`), so a caller can use another `cbkp` build and an
offline check can build and inspect the image with a stub package.

## Checks and tests

`checks` is generated for `x86_64-linux` and `aarch64-linux`. Each check is a
derivation or an evaluation assertion; several extract generated shell from the
modules and execute it against mocks. The complete set:

| check | what it verifies |
|---|---|
| `tree-rule` | `lib.tree.mirror` and `lib.tree.copy` derive the expected paths, `masterPath` refuses a pool, and `violations` returns exactly the expected list for a fixture catalog. |
| `files-pull-verifies` | A `filesPull` job builds a timer; its script compares remote `sha256sum` output with the copy, pins `StrictHostKeyChecking=yes`, uses `set -euo pipefail`, and a `..` path fails the build. |
| `rclone-copy-behaviour` | Executes a rendered `rcloneCopy` job script against `rclone serve s3` on loopback, serving a bucket written through rclone crypt: the first run copies and decrypts every file, proves each against its object and writes `verified`; a file the bucket deleted stays, a changed file is updated and a new file arrives, each proven; a file left unproven by a failed run is proven by the next run, and a copy that differs from its object (same size and modification time, other bytes) fails the run and stays unproven; objects served without MD5 are downloaded again and compared byte by byte; no clean run logs an `ERROR`; a wrong key, a wrong crypt password, an object whose name does not decrypt, and an empty bucket over a non-empty copy each fail the run for that reason, write `failed` and leave `verified` unchanged; an empty bucket into an empty copy passes. The rclone configuration never outlives a run. |
| `rclone-copy-cache-seed` | Runs the seed step and the job of a `vfsCache` job against `rclone serve s3` and a VFS cache laid out as rclone writes it. A complete, uploaded item is proven and taken without a download. Dirty, partial and corrupted items are downloaded; the corrupted one is staged, fails `cryptcheck` and is dropped. Only the named remote directory of the cache is read; unnamed, a cache of several remotes gives nothing. A second run takes nothing. Against a server that sends no MD5, nothing is taken. A staging directory holding foreign files fails the run and loses nothing. The leftovers of an interrupted run are cleared. |
| `modules-evaluate` | All `nixosModules` plus `modules/snapper-backup.nix` evaluate together on `examples/host/configuration.nix`. |
| `interval-timers-rearm-after-activation` | The monitor, destinations and autobootstrap timers seed `OnActiveSec`, use `OnUnitActiveSec`, and carry no `OnBootSec` or `Persistent`. |
| `appbackups-zfs-door-stays-in-its-subtree` | Executes `scripts/app-backups/recv-zfs.py` against a stand-in `zfs`: in-subtree commands run, out-of-subtree and mutating commands are refused, receives are unmounted and stamped. |
| `appbackups-verify-s3` | Executes `scripts/app-backups/verify.sh`: an empty bucket listing verifies, a copy without a listed object fails, and a missing listing fails. |
| `appbackups-lib-generates` | `lib.appBackups` on `examples/app-backups.nix` generates the expected push job, rsync filters, pull, secrets entries, receiver dataset and verify item; invalid bucket/store combinations are refused. |
| `appbackup-coverage-lib` | `lib.appBackupCoverage` against a mock `cbkp` enforcing the `cbkp coverage` contract (all four flags required, plan JSON must parse and match): the positive+negative derivation succeeds, `passthru.plan`/`passthru.planFile` hold the passed plan, and custom `fraDir`/`nasDir` values reach `cbkp coverage` verbatim. |
| `app-backup-image-check` | Builds `lib.appBackupImage` offline with a stub `cbkpPackage` (no release fetch) and inspects the layered OCI image: the manifest names `corbet/app-backup:<content-hash>` (non-empty tag), the config runs as `65534:65534` with `PATH=/bin`, `/tmp` is a sticky `1777` directory (read from the layer tar, immune to sandbox umask), and `/bin/cbkp`, `/bin/rsync` and `/bin/ssh` resolve inside the extracted layers to executable files. |
| `destinations-enforce-invariants` | The generated destinations script sets `canmount=noauto` and `readonly=on`, uses `-s local` at least twice, and unmounts an already-mounted dataset. |
| `monitor-min-reduces-freshness` | Every snapshot listing is `-d 1`, freshness reduces with `-lt "$oldest"`, the push URL composes as `<base>/<key><suffix>?…`, the caller's suffix is verbatim, and cadence weekdays are one quoted argument with zero-padded hour and minute at both call sites. |
| `monitor-dynamic-classifies-destination-only-replicas` | Executes the extracted `zfs-dynamic` scan with a mock `zfs`: freshness comes only from the current source-derived leaf, an unknown destination-only replica is named, and a retained one is accepted. |
| `monitor-dynamic-survives-a-source-without-a-destination` | Executes the same scan under `set -e`: a missing destination is a `missing-on-dest`/`no-snapshot` finding and the scan continues. |
| `monitor-one-rows-abort-is-isolated` | Executes the whole monitor script with mocks: an aborted row is published as a failure, the next row still runs, the script exits 0, and an unreachable endpoint does not end it. |
| `monitor-journal-row-judges-the-last-run` | Executes the script with mocked `systemctl`/`journalctl`: a clean latest run is green, an error in the latest run is red, PID-1 lines are red, a running unit publishes nothing while clean and red on errors, and an absent invocation falls back to the cadence window. |
| `monitor-cadence-resolves-to-the-last-expected-run` | Executes the date helpers: a weekend resolves to Friday, a pre-run evaluation to the previous run, a post-run evaluation to today, and the run minute itself to today. |
| `monitor-journal-filter-suppresses-only-accepted-failures` | Checks the generated script is valid shell and executes the extracted filter `awk` against fixtures covering accepted groups, unaccepted details, truncated groups, sibling paths, PID reuse and unquoted paths. |
| `btrbkpush-passes-through-caller-policy-verbatim` | The example host's `snapshot_preserve`, `target_preserve`, `incremental`, `send_compressed_data` and `target_preserve_min` reach `services.btrbk.instances.nixbackup.settings` unchanged. |
| `localsnapshots-retain-is-wired` | The generated script retires past the caller's `retain` (48 in the example) and creates read-only snapshots (`-r`). |
| `btrbkpull-preserves-newest-and-falls-back-to-full-send` | The newest received snapshot is never a retention candidate, the script falls back to a full send without a shared parent, and it uses `--compressed-data` at least twice. |
| `btrbkpull-requires-remotehost` | Omitting `remoteHost` fails the build; supplying it succeeds. |
| `localsnapshots-requires-source-and-snapshotdir` | Omitting `source` or `snapshotDir` fails the build; supplying them succeeds. |
| `snapperbackup-requires-target-options` | Omitting `targetHost`, `targetPathPrefix` or `sshIdentityFile` fails the build; supplying them succeeds. |
| `snapperbackup-distro-gates-the-template-package` | `distro = "arch"` yields `[ ]`, `"cachyos"` yields `["cachyos-snapper-support"]`, and a typo is rejected. |
| `snapperbackup-dropin-clears-before-setting-oncalendar` | The timer drop-in contains an empty `OnCalendar=` before the declared `OnCalendar=` value, in that order. |
| `snapperbackup-json-composes-target-path` | The rendered JSON composes `target-path` as `targetPathPrefix/targetSubvolume`, sets `ssh-host`, and emits `target-<tool>-bin` keys without a doubled `-bin-bin` suffix. |
| `mail-export-first-run` | The job script's generated `mbsyncrc` (with the example's `imap.pipelineDepth`) passes the real isync parser, and its vdirsyncer discover step, fed an answer for the create prompt, creates the local collection and syncs an event from a stand-in server directory. |
| `mail-export-deletions` | Runs the job script's `mbsyncrc` through the real isync against a Maildir that plays the server: with `mirrorDeletions` an expunged message and a removed folder disappear, a message only flagged as deleted stays with its flag; by default everything stays. |
| `s3-pull-behaviour` | Executes the rendered `s3Pull` sync script against a real loopback `rclone serve s3` and a mock `zfs`, with a stub `cbkp` (`pull-stats`/`pull-proof`): a clean two-volume sync writes `status.json`, exact `kept/<volume>` counts, the `.prom` meter file, and passes the rendered arrival proof; a partial run (`STORAGE_BACKUP_ONLY`) and a missing leaf dataset fail closed without advancing `lastSuccess`; empty credentials exit 1 with an `ok:false` status; the layout/`ExecCondition` and sync-unit invariants hold, and the fail-closed option assertions (no `cbkpPackage`, empty `sources`, credential exclusivity, `..` in a source, leading `/` in `datasetRoot`) refuse evaluation. |
| `offsite-backup-behaviour` | Evaluates minimal `offsiteBackup` configurations with a stub `cbkp` (push-only, push plus spool, event-started versus timer-started) and runs the rendered receiver script against the stub: the `ITEMS` JSON round-trips the declared items with no extra keys; `upload = false` sets `UPLOAD=0` with no `pgpass` credential and no `PGHOST`; event-started pushes have no timer and name `boundBy`, timer-started pushes carry the declared `OnCalendar` and no `boundBy`; the spool door (user, `restrict,from="..."` key with the receive script, tmpfiles) exists only with `spool.enable`; and the fail-closed assertions (no `cbkpPackage`, empty/duplicate items, an item naming `unseal`, spool without `from`, both/neither push triggers, empty recipient) refuse evaluation. |
| `offsite-luks-behaviour` | Evaluates `offsiteLuks` under NixOS and under a bare system-manager-style composition (systemd units only): the service carries `UMask` 0077, the state/runtime directories, the `ssh-key` credential and the declared timer; the rendered script seals via a stub `cbkp` and pushes via a stub `ssh` in the three exit-code cases (first address 255, second answers → success; all 255 → away exit 0; refusal 1 → exit 1), with the spool host key pinned. The fail-closed assertions (no `cbkpPackage`, both/neither key sources, empty `spool.hosts`, `kind = "raw"`) refuse evaluation. |

The checks inspect or execute generated units; they do not create a ZFS pool, a
BTRFS filesystem, or a container, and do not receive a real stream. The only
server any check talks to is a local stand-in (`rclone serve s3` on loopback, a
Maildir or directory playing a mail or DAV server).

Run them with:

```sh
nix flake check
```

CI runs the same checks through `.ci/run-cached.sh`, which selects checks
through `.ci/ccid.toml` and reuses cached results. `.forgejo/workflows/ci.yml`
runs the `native,list` selection; `.forgejo/workflows/heavy.yml` runs
`all-systems` manually. The `formatter` output is `nixfmt-rfc-style`.

## Repository layout

| path | contents |
|---|---|
| `modules/` | the NixOS modules and `snapper-backup.nix` |
| `lib/` | `tree.nix` and `app-backups.nix` |
| `pkgs/` | `app-backup-image.nix` |
| `scripts/app-backups/` | receiver, pull, push and verification scripts used by `lib.appBackups` and the app modules |
| `examples/` | example configurations and the `lib.appBackups` input |
| `studies/` | background notes, including `phantom-write-footgun.md` |
| `.ci/`, `.forgejo/` | CI selection and workflows |
| `site/` | static project page |
| `checks` (flake output) | the checks described above |

## Integration with sibling repositories

This repository takes no `nix*` sibling repository as a flake input; its only
input is `nixpkgs`. No sibling `nix*` repository's `flake.nix` lists this
repository as an input. The modules are self-contained and are consumed by
including them as a flake input in the consuming configuration.

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
