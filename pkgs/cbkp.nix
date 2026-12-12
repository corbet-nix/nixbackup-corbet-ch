# SPDX-License-Identifier: MIT OR Apache-2.0
# cbkp from its release: one static executable, assembled, never compiled (the file is the one the release run of cbkp published,
# its hash is in releases.nix).
{ pkgs }:
let
  r = (import ../releases.nix).cbkp;
  file = "cbkp-v${r.version}-x86_64-unknown-linux-musl";
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "cbkp";
  inherit (r) version;
  src = import ./fetchrelease.nix { name = file; url = "https://forge.corbet.ch/corbet-infra/cbkp/releases/download/v${r.version}/${file}"; inherit (r) hash; };
  dontUnpack = true;
  dontBuild = true;
  dontFixup = true;
  installPhase = "install -Dm755 $src $out/bin/cbkp";
  meta.mainProgram = "cbkp";
}
