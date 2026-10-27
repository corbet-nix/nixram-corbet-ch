# SPDX-License-Identifier: MIT OR Apache-2.0
# system-manager/thp.nix
#
# Transparent hugepages on a non-NixOS (system-manager) host, from the same
# level record and the same renderer as modules/thp.nix (lib/thp.nix,
# rationale.md [20]).
#
# Only the RUN-TIME path exists here: system-manager does not own the
# bootloader or the kernel command line, so nixram-thp.service writes the
# values on every boot (after systemd-tmpfiles-setup, so a distro tmpfiles
# THP rule -- e.g. CachyOS's cachyos-settings -- is overridden) and again on
# every activation whose values changed. `nixram.thp.rendered.kernelParams`
# is still computed, for a host that wants to put it into its own
# bootloader configuration.

{
  lib,
  pkgs,
  config,
  ...
}:

with lib;

let
  cfg = config.nixram;
  levelsData = import ../levels.nix;
  inherit (levelsData) levelNames levels;
  thpLib = import ../lib/thp.nix { inherit lib; };

  # See modules/default.nix "EVAL SAFETY".
  activeLevelName = if cfg.level != null then cfg.level else builtins.head levelNames;
  activeLevel = levels.${activeLevelName};

  rendered = thpLib.render {
    tier = activeLevel.thp;
    inherit (cfg.hardware) arch basePageKiB;
  };
  applyScript = thpLib.applyScript pkgs "nixram-thp-apply" rendered;
in
{
  options.nixram = {
    thp.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Apply the level's transparent-hugepage policy (rationale.md [20]).
        Turn it off where the kernel is not this host's own, e.g. a container
        sharing its host's kernel (its /sys is read-only there).
      '';
    };

    thp.rendered = mkOption {
      type = types.raw;
      readOnly = true;
      internal = true;
      description = "The rendered policy ({ tierName; kernelParams; writes; }), for checks.";
    };

    hardware.arch = mkOption {
      type = types.enum [
        "x86_64"
        "aarch64"
      ];
      default = pkgs.stdenv.hostPlatform.parsed.cpu.name;
      defaultText = literalExpression "pkgs.stdenv.hostPlatform.parsed.cpu.name";
      description = "CPU architecture, a host fact. Selects the THP size table.";
    };

    hardware.basePageKiB = mkOption {
      type = types.enum [
        4
        16
        64
      ];
      default = 4;
      description = ''
        The kernel's base page size (`getconf PAGESIZE` / 1024), a host fact;
        16 on Apple Silicon (Asahi). Non-4 KiB kernels get only the top-level
        THP switches (rationale.md [20]).
      '';
    };
  };

  config = mkMerge [
    { nixram.thp.rendered = rendered; }

    (mkIf (cfg.enable && cfg.thp.enable) {
      assertions = [
        {
          assertion = cfg.hardware.arch == "aarch64" || cfg.hardware.basePageKiB == 4;
          message = "nixram.hardware.basePageKiB = ${toString cfg.hardware.basePageKiB} is not an x86_64 page size (x86_64 has 4 KiB base pages).";
        }
      ];

      systemd.services.nixram-thp = {
        description = "nixram: transparent hugepage policy (tier ${rendered.tierName}, level ${activeLevelName})";
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-tmpfiles-setup.service" ];
        restartTriggers = [ applyScript ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = applyScript;
        };
      };
    })
  ];
}
