# SPDX-License-Identifier: MIT OR Apache-2.0
# nixbackup.offsiteLuks -- this machine's half of the last-resort off-site backup: seal the
# machine's LUKS headers on the machine (`cbkp offsite seal`: trimmed sparse tar plus
# MANIFEST.tsv, tagged, zstd -19, age to the one recipient, all inside the unit's tmpfs
# runtime directory) and push the ciphertext over SSH into the spool receive door deployed
# by nixbackup.offsiteBackup (`cbkp offsite receive` as the forced command). Only
# ciphertext ever leaves the machine.
#
# Away from every spool address (every SSH attempt answers 255) the unit logs one line
# and exits 0, so the next run retries; a spool refusal (any other exit code) fails the
# unit. Freshness is judged server-side by offsiteBackup's check/prove, never here, so
# this module registers no arrival proof: system-manager hosts have no
# nixbackup.backups, and a laptop that is merely away must not read as a failed backup.
#
# The module touches only systemd.services, systemd.timers and assertions, so it
# evaluates under both NixOS and system-manager (the dual-evaluable pattern of
# modules/snapper-backup.nix). It deliberately does not import modules/backups.nix,
# whose systemd.tmpfiles usage is NixOS-only. Every secret stays the caller's plumbing:
# the spool SSH key arrives either as the systemd credential `ssh-key`
# (spool.sshKeyFile) or is produced by a caller-supplied prepareKeyScript fragment
# (for example one that unseals a stored key); this module contains no unseal logic.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixbackup.offsiteLuks;
  esc = lib.escapeShellArg;
  cbkpBin = if cfg.cbkpPackage == null then "cbkp" else "${cfg.cbkpPackage}/bin/cbkp";

  renderItem =
    i:
    {
      inherit (i)
        name
        kind
        min
        max
        ;
    }
    // lib.optionalAttrs (i.published != [ ]) { inherit (i) published; };

  itemsJson = pkgs.writeText "offsite-luks-items.json" (builtins.toJSON [ (renderItem cfg.item) ]);

  tools = [
    pkgs.coreutils
    pkgs.cryptsetup
    pkgs.zstd
    pkgs.age
    pkgs.util-linux
    pkgs.gnutar
    pkgs.openssh
  ];

  unitScript = pkgs.writeShellScript "nixbackup-offsite-luks" ''
    export PATH=${lib.makeBinPath tools}
    set -u
    key=''${RUNTIME_DIRECTORY:?}/ssh-key
    ${lib.optionalString (cfg.spool.prepareKeyScript != null) ''
      if ! (${cfg.spool.prepareKeyScript}); then
        echo "nixbackup-offsite-luks: prepareKeyScript failed" >&2
        exit 1
      fi
    ''}
    ${lib.optionalString (cfg.spool.prepareKeyScript == null) ''
      if [ -z "''${CREDENTIALS_DIRECTORY:-}" ]; then
        echo "nixbackup-offsite-luks: CREDENTIALS_DIRECTORY is unset (the ssh-key credential was not loaded)" >&2
        exit 1
      fi
      if [ "$CREDENTIALS_DIRECTORY/ssh-key" != "$key" ]; then
        if ! install -m 0600 "$CREDENTIALS_DIRECTORY/ssh-key" "$key"; then
          echo "nixbackup-offsite-luks: installing the ssh-key credential into the runtime directory failed" >&2
          exit 1
        fi
      fi
    ''}
    if [ ! -s "$key" ]; then
      echo "nixbackup-offsite-luks: no spool SSH key at $key (prepareKeyScript or the credential did not provide one)" >&2
      exit 1
    fi
    if ! sealed=$(${cbkpBin} offsite seal); then
      echo "nixbackup-offsite-luks: cbkp offsite seal failed" >&2
      exit 1
    fi
    if [ -z "$sealed" ] || [ ! -f "$sealed" ]; then
      echo "nixbackup-offsite-luks: seal printed no sealed file" >&2
      exit 1
    fi
    for h in ${lib.concatStringsSep " " (map esc cfg.spool.hosts)}; do
      rc=0
      ssh -F /dev/null -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=${toString cfg.connectTimeoutSeconds} -o UserKnownHostsFile=${esc cfg.spool.knownHostsFile} -o StrictHostKeyChecking=yes -p ${toString cfg.spool.port} ${esc cfg.spool.user}"@$h" "$(basename "$sealed")" < "$sealed" || rc=$?
      case $rc in
        0) exit 0 ;;
        255) echo "$h did not answer" ;;
        *) echo "$h refused the copy (exit $rc)" >&2; exit 1 ;;
      esac
    done
    echo "no spool address answered (away?): the next run tries again"
  '';
in
{
  options.nixbackup.offsiteLuks = {
    enable = lib.mkEnableOption "daily seal of this machine's LUKS headers and SSH push to the off-site spool (cbkp offsite seal)";

    cbkpPackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "Package providing bin/cbkp (offsite seal). Required when enabled.";
    };

    recipient = lib.mkOption {
      type = lib.types.str;
      example = "age1" + "qqqqqqqqqqqqqq" + "qqqqqqqqqqqqqq" + "qqqqqqqqqqqqqq" + "qqqqqqqqqqqqqqqq";
      description = "The single age X25519 recipient of the sealed item. Must be an age recipient (age1 plus 58 bech32 characters).";
    };

    item = lib.mkOption {
      type = lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            default = "luks-headers";
            description = "Item name ([a-z0-9-]+): the name of the one sealed item.";
          };
          kind = lib.mkOption {
            type = lib.types.str;
            default = "luks";
            description = "How cbkp reads the item. The raw and spool kinds (stored as they are) are refused: seal builds and seals an item.";
          };
          min = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 16384;
            description = "Minimum ciphertext size in bytes; a smaller item fails the run. Must be below max.";
          };
          max = lib.mkOption {
            type = lib.types.ints.positive;
            default = 67108864;
            description = "Maximum ciphertext size in bytes; a larger item fails the run. Must exceed min.";
          };
          published = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Published header paths (luks items).";
          };
        };
      };
      default = { };
      description = "The one item this unit seals (cbkp offsite seal takes exactly one item).";
    };

    spool = {
      user = lib.mkOption {
        type = lib.types.str;
        default = "offsite-spool";
        description = "SSH user on the spool host (the receive door of nixbackup.offsiteBackup).";
      };

      hosts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        example = [ "192.0.2.10" ];
        description = "Spool addresses tried in order (for example LAN first, then overlay). Non-empty when enabled.";
      };

      port = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 22;
        description = "SSH port of the spool host.";
      };

      knownHostsFile = lib.mkOption {
        type = lib.types.str;
        example = "/etc/ssh/known_hosts.example";
        description = "Path to a known_hosts file pinning the spool host key(s), consumed via UserKnownHostsFile with StrictHostKeyChecking=yes. The module never learns keys.";
      };

      sshKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Plain path of the spool SSH private key, loaded as the systemd credential ssh-key. Mutually exclusive with prepareKeyScript; exactly one of the two must be set when enabled.";
      };

      prepareKeyScript = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Caller-supplied shell fragment run with RUNTIME_DIRECTORY set, expected to write RUNTIME_DIRECTORY/ssh-key (mode 0600) -- for example a fragment that unseals a stored key. This is where infra-private unsealing lives, outside this module. Mutually exclusive with sshKeyFile; exactly one of the two must be set when enabled.";
      };
    };

    stateDirectory = lib.mkOption {
      type = lib.types.str;
      default = "offsite-luks";
      description = "STATE_DIR= below /var/lib (the dedup key lives here; mode 0700).";
    };

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "daily";
      description = "OnCalendar= of the timer.";
    };

    randomizedDelaySec = lib.mkOption {
      type = lib.types.str;
      default = "1h";
      description = "RandomizedDelaySec= of the timer.";
    };

    connectTimeoutSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "SSH ConnectTimeout= per spool address.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.cbkpPackage != null;
        message = "nixbackup.offsiteLuks.enable requires nixbackup.offsiteLuks.cbkpPackage";
      }
      {
        assertion =
          cfg.recipient != ""
          && builtins.match "age1[qpzry9x8gf2tvdw0s3jn54khce6mua7l]{58}" cfg.recipient != null;
        message = "nixbackup.offsiteLuks.recipient must be an age X25519 recipient (age1 plus 58 bech32 characters)";
      }
      {
        assertion = cfg.spool.hosts != [ ];
        message = "nixbackup.offsiteLuks.enable requires at least one entry in nixbackup.offsiteLuks.spool.hosts";
      }
      {
        assertion = cfg.spool.knownHostsFile != "";
        message = "nixbackup.offsiteLuks.spool.knownHostsFile must be non-empty (the spool host key is pinned, never learned)";
      }
      {
        assertion = (cfg.spool.sshKeyFile != null) != (cfg.spool.prepareKeyScript != null);
        message = "nixbackup.offsiteLuks.spool: set exactly one of sshKeyFile (systemd credential) and prepareKeyScript (caller unseals into RUNTIME_DIRECTORY)";
      }
      {
        assertion = builtins.match "[a-z0-9-]+" cfg.item.name != null;
        message = "nixbackup.offsiteLuks.item.name must match [a-z0-9-]+";
      }
      {
        assertion = cfg.item.min < cfg.item.max;
        message = "nixbackup.offsiteLuks.item needs min < max";
      }
      {
        assertion = cfg.item.kind != "raw" && cfg.item.kind != "spool";
        message = "nixbackup.offsiteLuks.item.kind raw/spool are refused: seal builds and seals an item (stored-as-is items belong to offsiteBackup's push)";
      }
      {
        assertion =
          !lib.hasInfix "unseal" cfg.item.name && lib.all (p: !lib.hasInfix "unseal" p) cfg.item.published;
        message = "nixbackup.offsiteLuks.item: name/published must not contain unseal (this module never unseals)";
      }
    ];

    systemd.services.nixbackup-offsite-luks = {
      description = "Seal this machine's LUKS headers and push the ciphertext to the off-site spool (cbkp offsite seal)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = {
        ITEMS = "${itemsJson}";
        RECIPIENT = cfg.recipient;
        STATE_DIR = "/var/lib/${cfg.stateDirectory}";
      };
      serviceConfig = {
        Type = "oneshot";
        UMask = "0077";
        StateDirectory = [ cfg.stateDirectory ];
        StateDirectoryMode = "0700";
        RuntimeDirectory = "offsite-luks";
        RuntimeDirectoryMode = "0700";
        LoadCredential = lib.optional (cfg.spool.sshKeyFile != null) "ssh-key:${cfg.spool.sshKeyFile}";
        ExecStart = "${unitScript}";
      };
    };

    systemd.timers.nixbackup-offsite-luks = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        Persistent = true;
        RandomizedDelaySec = cfg.randomizedDelaySec;
      };
    };
  };
}
