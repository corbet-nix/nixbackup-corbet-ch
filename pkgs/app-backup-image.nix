# SPDX-License-Identifier: MIT OR Apache-2.0
# The image of the FILES case of lib.appBackups (scripts/app-backups/push.sh): rsync, an ssh client, the sqlite3 shell (for `.backup`)
# and what the script itself needs. No package manager, no credentials. The pod runs as the app's own uid; its passwd entry comes
# from the job (ssh refuses a uid without one). Imported by the nodes (no registry pull): name it corbet/app-backup:<imageTag>.
{ pkgs, name ? "corbet/app-backup" }:
pkgs.dockerTools.buildLayeredImage {
  inherit name;
  contents = [ pkgs.rsync pkgs.openssh pkgs.sqlite pkgs.bashInteractive pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.gnused pkgs.jq ];
  extraCommands = "mkdir -m 1777 tmp";
  config = {
    Env = [ "PATH=/bin" ];
    User = "65534:65534";
  };
}
