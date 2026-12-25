# SPDX-License-Identifier: MIT OR Apache-2.0
# cbkp from its release: one static executable, assembled, never compiled (the file is the one the release run of cbkp published,
# from the forge's package registry, readable without a login). The version, the address and the checksum are in ../pins.json.
{ pkgs }:
let
  pin = (builtins.fromJSON (builtins.readFile ../pins.json)).cbkp;
  file = "cbkp-v${pin.version}-x86_64-unknown-linux-musl";
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "cbkp";
  inherit (pin) version;
  src = import ./fetchrelease.nix {
    name = file;
    inherit (pin) url;
    hash = builtins.convertHash { hash = pin.sha256; hashAlgo = "sha256"; toHashFormat = "sri"; };
  };
  dontUnpack = true;
  dontBuild = true;
  dontFixup = true;
  installPhase = "install -Dm755 $src $out/bin/cbkp";
  meta.mainProgram = "cbkp";
}
