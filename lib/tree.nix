# SPDX-License-Identifier: MIT OR Apache-2.0
# tree.nix — one rule for WHERE a backup lands: mechanism first, machine second, the source's own path below.
#
#   <root>/<mechanism>/<machine>/<path of the source below its pool or anchor>
#
#   tank/backups/streams/zfs/web1/apps/db      the znapzend/syncoid mirror of web1's tank/apps/db
#   tank/backups/files/mail1/apps/data/export  a file copy a job made of mail1's /data/apps/data/export
#
# WHY THIS SHAPE. Mechanism first tells anyone who reads a path what may write there and how a restore works (a receive target is
# touched by `zfs receive` only; a file copy by its job only), so the protection can be set once, on the mechanism root: a receive
# root is readonly=on, which a `zfs receive` passes (it writes below the mounted file system) and every other writer does not.
# Machine second keeps two machines' copies of the same location apart (apps/msg/<seat> exists on more than one machine). The source's
# own path below means the destination is DERIVED, never typed: one function, and the next plan cannot invent a new spelling.
#
# Plain builtins only, so a catalog file, a module and a check can all `import` it without a nixpkgs lib.
rec {
  # The path of a dataset below its pool: "tank/apps/db" -> "apps/db". A pool itself has no such path and is refused.
  masterPath = ds:
    let m = builtins.match "[^/]+/(.+)" ds;
    in if m == null then throw "nixbackup.lib.tree: ${ds} is a pool, not a location below it" else builtins.head m;

  # The mirror of DATASET from MACHINE under ROOT, by MECHANISM (default: zfs receive).
  mirror = { root, machine, dataset, mechanism ? "streams/zfs" }: "${root}/${mechanism}/${machine}/${masterPath dataset}";

  # A file copy of PATH (relative to the machine's anchor) from MACHINE under ROOT.
  copy = { root, machine, path, mechanism ? "files" }: "${root}/${mechanism}/${machine}/${path}";

  # The violations of the rule in a dataset catalog, as a list of messages (empty = the tree is sound).
  #   root        the backup root ("tank/backups")
  #   mechanisms  attrset: <mechanism path relative to root> -> { readonly ? false; machines ? false; }
  #                 readonly: the root must declare readonly = "on" and nothing below may declare readonly = "off"
  #                 machines: the first segment below the root must be one of `machines`
  #   machines    the known machine names
  #   datasets    attrset: <dataset name> -> { properties ? { }; ... } (nixfs catalog entries; only `properties.readonly` is read)
  #   allowWritable  dataset names below a readonly root that may declare readonly = "off" (named exceptions; keep it empty)
  violations = { root, mechanisms, machines, datasets, allowWritable ? [ ] }:
    let
      names = builtins.attrNames datasets;
      below = builtins.filter (n: builtins.substring 0 (builtins.stringLength root + 1) n == "${root}/") names;
      rel = n: builtins.substring (builtins.stringLength root + 1) (-1) n;
      mechNames = builtins.attrNames mechanisms;
      isPrefixOf = p: r: r == p || builtins.substring 0 (builtins.stringLength p + 1) r == "${p}/";
      # a dataset that is a proper ancestor of a mechanism root (streams above streams/zfs) is structure, not a home of copies
      isStructure = r: builtins.any (m: m != r && isPrefixOf r m) mechNames;
      mechOf = r: builtins.filter (m: isPrefixOf m r) mechNames;
      roProp = n: ((datasets.${n}.properties or { }).readonly or null);
      perDataset = n:
        let
          r = rel n;
          ms = mechOf r;
          m = builtins.head ms;
          spec = mechanisms.${m};
          after = if r == m then "" else builtins.substring (builtins.stringLength m + 1) (-1) r;
          machine = builtins.head (builtins.match "([^/]+).*" after);
        in
        if isStructure r then [ ]
        else if ms == [ ] then [ "${n}: under no mechanism root of ${root} (${builtins.concatStringsSep ", " mechNames})" ]
        else if builtins.length ms > 1 then [ "${n}: under more than one mechanism root (${builtins.concatStringsSep ", " ms})" ]
        else
          (if (spec.readonly or false) && r == m && roProp n != "on" then [ "${n}: the root of a receive-only mechanism must declare readonly = \"on\"" ] else [ ])
          ++ (if (spec.readonly or false) && roProp n == "off" && !(builtins.elem n allowWritable) then [ "${n}: declares readonly = \"off\" below the receive-only root ${root}/${m}" ] else [ ])
          ++ (if (spec.machines or false) && after != "" && !(builtins.elem machine machines) then [ "${n}: ${machine} is no known machine (${builtins.concatStringsSep ", " machines})" ] else [ ]);
    in
    builtins.concatLists (map perDataset below);
}
