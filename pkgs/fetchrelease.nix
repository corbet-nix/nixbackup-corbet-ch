# SPDX-License-Identifier: MIT OR Apache-2.0
# One file of a release on the forge, fetched by the Nix daemon itself (the builtin fetcher, like <nix/fetchurl.nix>), so the
# `netrc-file` of the daemon's configuration answers for a private repository. A public one needs no credential. Pure and
# fixed-output: the hash is checked, nothing else decides what the file is.
{ name, url, hash }:
derivation {
  inherit name url;
  urls = [ url ];
  builder = "builtin:fetchurl";
  system = "builtin";
  outputHashMode = "flat";
  outputHash = hash;
  executable = false;
  unpack = false;
  preferLocalBuild = true;
  impureEnvVars = [ "http_proxy" "https_proxy" "ftp_proxy" "all_proxy" "no_proxy" ];
}
