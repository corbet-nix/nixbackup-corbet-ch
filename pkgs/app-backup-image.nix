# SPDX-License-Identifier: MIT OR Apache-2.0
# The image of the FILES case of lib.appBackups (`cbkp push`, from the cbkp release): cbkp, rsync and an ssh client. No shell, no
# package manager, no credentials. The pod runs as the app's own uid; its passwd entry comes from the job (ssh refuses a uid without
# one). Imported by the nodes (no registry pull): name it corbet/app-backup:<imageTag>.
{ pkgs, name ? "corbet/app-backup" }:
pkgs.dockerTools.buildLayeredImage {
  inherit name;
  contents = [ (import ./cbkp.nix { inherit pkgs; }) pkgs.rsync pkgs.openssh ];
  extraCommands = "mkdir -m 1777 tmp";
  config = {
    Env = [ "PATH=/bin" ];
    User = "65534:65534";
  };
}
