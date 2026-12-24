# SPDX-License-Identifier: MIT OR Apache-2.0
# lib.appBackupCoverage — a Nix check proving every declared piece of app state is covered by a backup plan.
#
# The caller supplies a workloads tree (the Kubernetes manifests), the plan (as a Nix value, serialized to
# JSON here), and a package providing `cbkp coverage`:
#
#   cbkp coverage --workloads <dir> --fra-dir <name> --nas-dir <name> --plan <plan.json> [--quiet]
#
# The derivation runs that check on the real workloads, then runs it again against a synthetic tree holding
# one unplanned PVC and requires it to fail, naming `fra/pvc/nobackup/data` on stderr — a coverage check that
# cannot fail on an unplanned claim proves nothing. All manifest scanning stays in the `cbkp` binary; this
# builder is pure Nix (`runCommand`, `writeText`, `writeTextDir`, `builtins.toJSON`).
#
#   passthru.plan      the plan value as passed in
#   passthru.planFile  the JSON file the check ran against
{
  pkgs,
  cbkpPackage,
  workloads,
  plan,
  fraDir ? "brh-fra-k8s",
  nasDir ? "nas-k8s",
  name ? "app-backup-coverage",
}:
let
  planFile = pkgs.writeText "${name}-plan.json" (builtins.toJSON plan);
  negativePvc = pkgs.writeText "pvc.yaml" ''
    apiVersion: v1
    kind: PersistentVolumeClaim
    metadata: { name: data, namespace: nobackup }
    spec: { accessModes: [ ReadWriteOnce ], resources: { requests: { storage: 1Gi } } }
  '';
  # Both directories are there: from cbkp 0.1.3 on a missing one fails by itself, before the unplanned claim is looked at.
  negativeTree = pkgs.runCommand "${name}-negative-tree" { } ''
    install -D -m 0444 ${negativePvc} $out/${pkgs.lib.escapeShellArg fraDir}/nobackup/pvc.yaml
    mkdir -p $out/${pkgs.lib.escapeShellArg nasDir}
  '';
in
pkgs.runCommand name
  {
    passthru = { inherit plan planFile; };
    nativeBuildInputs = [ pkgs.gnugrep ];
  }
  ''
    ${cbkpPackage}/bin/cbkp coverage --workloads ${workloads} --fra-dir ${pkgs.lib.escapeShellArg fraDir} --nas-dir ${pkgs.lib.escapeShellArg nasDir} --plan ${planFile}

    if ${cbkpPackage}/bin/cbkp coverage --workloads ${negativeTree} --fra-dir ${pkgs.lib.escapeShellArg fraDir} --nas-dir ${pkgs.lib.escapeShellArg nasDir} --plan ${planFile} --quiet 2>negative.stderr; then
      echo "the negative case (an unplanned PVC) passed" >&2
      exit 1
    fi
    if ! grep -q "fra/pvc/nobackup/data" negative.stderr; then
      echo "the negative case failed, but not by naming the unplanned PVC (fra/pvc/nobackup/data); its stderr was:" >&2
      cat negative.stderr >&2
      exit 1
    fi
    printf "ok\n" > $out
  ''
