# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/thp.nix
#
# Transparent hugepages from the level's `thp` record (levels.nix
# `thpTiers`, rationale.md [20]). Two paths, one source:
#
#   boot      boot.kernelParams (transparent_hugepage=, thp_anon=,
#             transparent_hugepage_shmem=, thp_shmem=), effective from the
#             next natural boot;
#   run time  nixram-thp.service writes the same values to sysfs on every
#             boot and again on every activation whose values changed, so a
#             switch takes effect without a reboot.
#
# nixram is the SOLE owner of THP: the assertion below refuses any other
# transparent_hugepage*/thp_* kernel parameter on the host.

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
    # `nixram.thp.defrag` replaces only the tier's defrag value; everything else stays the tier's.
    tier = activeLevel.thp // optionalAttrs (cfg.thp.defrag != null) { defrag = cfg.thp.defrag; };
    inherit (cfg.hardware) arch basePageKiB;
    kernelVersion = config.boot.kernelPackages.kernel.version;
  };

  isThpParam =
    p:
    hasPrefix "transparent_hugepage=" p
    || hasPrefix "transparent_hugepage_shmem=" p
    || hasPrefix "transparent_hugepage_tmpfs=" p
    || hasPrefix "thp_anon=" p
    || hasPrefix "thp_shmem=" p;
in
{
  options.nixram = {
    thp.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Apply the level's transparent-hugepage policy (rationale.md [20]).
        Turn it off only where the kernel is not this host's own, e.g. a
        container sharing its host's kernel.
      '';
    };

    thp.defrag = mkOption {
      type = types.nullOr (
        types.enum [
          "always"
          "defer"
          "defer+madvise"
          "madvise"
          "never"
        ]
      );
      default = null;
      example = "never";
      description = ''
        Override the tier's `defrag` (the only THP value a host may override; null keeps the
        tier's, rationale.md [20]). Run-time only (sysfs, written by nixram-thp.service on
        every activation whose values changed): defrag is not a kernel parameter. With THP
        `enabled` (and the mTHP sizes set to `always`), `defer` and `defer+madvise` wake kswapd
        and kcompactd on every failed huge-page fault; `never` makes those faults give up
        silently and fall back to base pages.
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
        The kernel's base page size (`getconf PAGESIZE` / 1024), a host fact.
        4 on x86_64 and on most aarch64 kernels; 16 on Apple Silicon (Asahi);
        64 on some aarch64 server kernels. Non-4 KiB kernels get only the
        top-level THP switches (rationale.md [20]).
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
        {
          assertion = filter isThpParam config.boot.kernelParams == rendered.kernelParams;
          message = ''
            nixram owns transparent hugepages, but this host's boot.kernelParams carry
            THP parameters nixram did not render:
              got:      ${toString (filter isThpParam config.boot.kernelParams)}
              expected: ${toString rendered.kernelParams}
            Remove the other declaration (or set nixram.thp.enable = false and own THP elsewhere).
          '';
        }
      ];

      boot.kernelParams = rendered.kernelParams;

      systemd.services.nixram-thp = {
        description = "nixram: transparent hugepage policy (tier ${rendered.tierName}, level ${activeLevelName})";
        wantedBy = [ "sysinit.target" ];
        before = [
          "sysinit.target"
          "shutdown.target"
        ];
        conflicts = [ "shutdown.target" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = thpLib.applyScript pkgs "nixram-thp-apply" rendered;
        };
      };
    })
  ];
}
