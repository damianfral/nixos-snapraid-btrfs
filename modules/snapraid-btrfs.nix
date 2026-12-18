{
  config,
  lib,
  pkgs,
  ...
}:
with lib; let
  cfg = config.services.snapraid-btrfs;

  defaultExclude = [
    ".snapshots/"
    "snapshots/"
    "snapshots/**"
    # Lightroom
    "**/*Previews.lrdata/**"
    "*~"
    "appdata/"
    ".DS_Store" # macOS
    "/lost+found/"
    "._*" # macOS metadata
    "/media/.state/"
    "/media/torrents/"
    "/.snapshots/"
    "*.!sync"
    "*.temp"
    "Thumbs.db" # Windows
    "*.tmp"
    "/tmp/"
    "*.unrecoverable"
  ];

  defaultRunnerConfig = {
    "snapraid-btrfs" = {
      executable = "${pkgs.snapraid-btrfs}/bin/snapraid-btrfs";
      "snapper-configs" = "";
      "snapper-configs-file" = "";
      pool = "false";
      "pool-dir" = "";
      cleanup = "true";
    };
    snapper = {
      executable = "${pkgs.snapper}/bin/snapper";
    };
    snapraid = {
      executable = "${pkgs.snapraid}/bin/snapraid";
      config = "/etc/snapraid.conf";
      deletethreshold = "100";
      touch = "false";
    };
    logging = {
      file = "";
      maxsize = "5000";
    };
    email = {
      sendon = "success, error";
      short = "false";
      subject = "[SnapRAID] Status Report:";
      from = "";
      to = "";
      maxsize = "5000";
    };
    smtp = {
      host = "localhost";
      port = "25";
      ssl = "false";
      tls = "false";
      user = "";
      password = "";
    };
    scrub = {
      enabled = "false";
      plan = "12";
      "older-than" = "10";
    };
  };

  # User-provided `runner.config` is merged on top of `defaultRunnerConfig`,
  # so partial overrides (e.g. just the email section) don't wipe the defaults.
  finalRunnerConfig = lib.recursiveUpdate defaultRunnerConfig cfg.runner.config;

  runnerConfigFile = pkgs.writeTextFile {
    name = "snapraid-btrfs-runner.conf";
    text = generators.toINI {} finalRunnerConfig;
  };

  runnerPkg = pkgs.make-snapraid-btrfs-runner runnerConfigFile;

  runnerPkgNoConfig = pkgs.make-snapraid-btrfs-runner null;

  syncScript = pkgs.writeShellScript "snapraid-btrfs-sync" ''
    set -euo pipefail
    config=${lib.escapeShellArg (toString runnerConfigFile)}
    ${lib.optionalString (cfg.runner.extraConfigFile != null) ''
      config="$(mktemp /tmp/snapraid-btrfs-runner.XXXXXX.conf)"
      chmod 0600 "$config"
      cat ${lib.escapeShellArg (toString runnerConfigFile)} ${lib.escapeShellArg cfg.runner.extraConfigFile} > "$config"
    ''}
    exec ${runnerPkgNoConfig}/bin/snapraid-btrfs-runner -c "$config"
  '';

  snapperSubvolumes =
    lib.mapAttrsToList (_: c: c.SUBVOLUME)
    (lib.filterAttrs (_: c: c ? SUBVOLUME) cfg.snapperConfigs);

  mksnapshotsScript = pkgs.writeScript "snapraid-btrfs-mksnapshots" ''
    #!${pkgs.runtimeShell}
    set -e
    for sub in ${lib.escapeShellArgs snapperSubvolumes}; do
      if [ -d "$sub" ] && [ ! -e "$sub/.snapshots" ]; then
        ${pkgs.btrfs-progs}/bin/btrfs subvolume create "$sub/.snapshots"
        chmod 750 "$sub/.snapshots"
      fi
    done
  '';

  parityDirs = lib.unique (builtins.map builtins.dirOf cfg.parityFiles);

  parityNocowScript = pkgs.writeScript "snapraid-btrfs-parity-nocow" ''
    #!${pkgs.runtimeShell}
    set -e
    for dir in ${lib.escapeShellArgs parityDirs}; do
      if [ ! -d "$dir" ]; then
        echo "snapraid parity directory does not exist: $dir" >&2
        exit 1
      fi
      ${pkgs.e2fsprogs}/bin/chattr +C "$dir"
    done
  '';
in {
  options.services.snapraid-btrfs = {
    dataDisks = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = {data = "/mnt/data";};
      description = "SnapRAID data disks as an attrset of name -> mount path.";
    };

    contentFiles = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["/mnt/data/snapraid.content"];
      description = "Paths to SnapRAID content files.";
    };

    parityFiles = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["/mnt/parity/snapraid.parity"];
      description = "Paths to SnapRAID parity files.";
    };

    exclude = mkOption {
      type = types.listOf types.str;
      default = defaultExclude;
      description = "Exclusion patterns passed to SnapRAID.";
    };

    syncAt = mkOption {
      type = types.str;
      default = "22:00";
      description = "systemd calendar expression for the daily runner sync.";
    };

    snapperConfigs = mkOption {
      type = types.attrsOf types.anything;
      default = {};
      example = {
        data = {
          SUBVOLUME = "/mnt/data";
          ALLOW_GROUPS = ["wheel"];
          SYNC_ACL = true;
        };
      };
      description = "Snapper configurations to create (typically one per data disk).";
    };

    runner = {
      config = mkOption {
        type = types.attrsOf (types.attrsOf types.str);
        default = {};
        example = {
          email = {
            from = "snapraid@example.com";
            to = "you@example.com";
          };
        };
        description = ''
          Partial overrides merged on top of the generated defaults for the
          snapraid-btrfs-runner INI configuration (see upstream for all keys).
          The defaults already point the executables at the packaged binaries.

          Note: the generated config is stored in the Nix store (world-readable).
          Do not put secrets here; use `services.snapraid-btrfs.runner.extraConfigFile`
          for secret config fragments (e.g. SMTP password).
        '';
      };

      extraConfigFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/run/secrets/snapraid-btrfs-runner-extra.conf";
        description = ''
          Path to an extra INI file appended to the generated runner config at
          service start (in a private temporary file). Use this for secrets such as:

            [smtp]
            password = ...

          Values in this file override earlier values from the generated config.
        '';
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.dataDisks != {};
        message = "services.snapraid-btrfs.dataDisks must not be empty.";
      }
      {
        assertion = cfg.parityFiles != [];
        message = "services.snapraid-btrfs.parityFiles must not be empty.";
      }
      {
        assertion = lib.length cfg.contentFiles >= lib.length cfg.parityFiles + 1;
        message = "services.snapraid-btrfs.contentFiles must contain at least (parityFiles + 1) entries.";
      }
    ];

    environment.systemPackages = with pkgs; [
      snapraid-btrfs
      runnerPkg
    ];

    services.snapraid = {
      enable = true;
      sync.interval = "";
      scrub.interval = "";
      dataDisks = cfg.dataDisks;
      contentFiles = cfg.contentFiles;
      parityFiles = cfg.parityFiles;
      exclude = cfg.exclude;
    };

    services.snapper.configs = cfg.snapperConfigs;

    systemd.tmpfiles.rules = mkIf (cfg.parityFiles != []) (
      map (dir: "d ${dir} 0755 root root -") parityDirs
    );

    systemd.services.snapraid-parity-nocow = mkIf (cfg.parityFiles != []) {
      description = "Set SnapRAID parity directories to NOCOW";
      wantedBy = ["local-fs.target"];
      after = ["local-fs.target"];
      unitConfig.RequiresMountsFor = parityDirs;

      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${parityNocowScript}";
        RemainAfterExit = true;
      };
    };

    # Ensures each snapper data subvolume has a .snapshots subvolume. The
    # NixOS snapper module writes the config files but does not create the
    # .snapshots subvolume that snapraid-btrfs requires. Idempotent: it skips
    # subvolumes that are not yet mounted and those that already have one.
    systemd.services.snapraid-btrfs-mksnapshots = mkIf (cfg.snapperConfigs != {}) {
      description = "Create snapper .snapshots subvolumes for snapraid-btrfs data disks";
      wantedBy = ["multi-user.target"];
      after = ["local-fs.target"];
      before = ["snapraid-btrfs-sync.service"];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${mksnapshotsScript}";
      };
    };

    systemd.services.snapraid-btrfs-sync = {
      description = "Run the snapraid-btrfs sync with the runner";
      startAt = [cfg.syncAt];
      requires = lib.optionals (cfg.snapperConfigs != {}) ["snapraid-btrfs-mksnapshots.service"];
      after = lib.optionals (cfg.snapperConfigs != {}) ["snapraid-btrfs-mksnapshots.service"];
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        Group = "root";
        ExecStart = "${syncScript}";
        Nice = 19;
        IOSchedulingPriority = 7;
        IOSchedulingClass = "idle";
        CPUSchedulingPolicy = "batch";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        # AF_INET/AF_INET6 are allowed so the runner can send SMTP email
        # reports; AF_UNIX covers snapper/snapraid local communication.
        RestrictAddressFamilies = "AF_UNIX AF_INET AF_INET6";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = "@system-service";
        SystemCallErrorNumber = "EPERM";
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        ReadOnlyPaths =
          ["/etc/snapraid.conf" "/etc/snapper"]
          ++ lib.optional (cfg.runner.extraConfigFile != null) cfg.runner.extraConfigFile;
        ReadWritePaths =
          # sync requires access to directories containing content files
          # to remove them if they are stale, and to parity directories for
          # parity file creation/updates.
          let
            contentDirs = builtins.map builtins.dirOf cfg.contentFiles;
            parityDirs = builtins.map builtins.dirOf cfg.parityFiles;
          in
            lib.unique (
              builtins.attrValues cfg.dataDisks ++ parityDirs ++ contentDirs
            );
      };
    };
  };
}
