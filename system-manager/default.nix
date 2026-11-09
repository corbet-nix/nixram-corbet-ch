# SPDX-License-Identifier: MIT OR Apache-2.0
# system-manager/default.nix
#
# The system-manager (numtide) equivalent of modules/default.nix -- the SAME
# nixram option surface, rendered for a non-NixOS Linux host (CachyOS
# et al.) that applies its config via system-manager instead of a real NixOS
# rebuild. Reuses the exact same levels.nix as the NixOS modules; only HOW
# each value gets applied to the running system differs.
#
# WHY THIS EXISTS: the reference laptop (CachyOS) already runs a real, working zswap
# profile matching this project's own defaults, applied through a hand-written
# system-manager module (a real hand-written system-manager memory config) -- because nixram
# itself had no system-manager target to import instead. This closes that gap
# for `mode = "zswap"` (the profile that box, and this project's other
# CachyOS-family targets, actually run).
#
# WHAT SYSTEM-MANAGER CANNOT DO, CONFIRMED BY READING ITS ACTUAL SOURCE
# (numtide/system-manager, nix/modules/*.nix -- not assumed):
#
#   - `boot.kernelParams` -- there is no `boot` option surface at all.
#     system-manager never touches the bootloader; kernel command-line
#     parameters (zswap.enabled, zswap.max_pool_percent, etc.) are the host's
#     own responsibility, set once, same "detect once, paste once" spirit as
#     `nixram.level` itself. See `zswap-boot-params-check.nix` -- rather than
#     silently assume they're already correct, activation actively verifies
#     them against `/sys/module/zswap/parameters/*` and fails with the exact
#     values to set if they don't match.
#   - `boot.kernel.sysctl` -- no such option either (it is a NixOS-specific
#     abstraction over a sysctl.d file + systemd-sysctl.service, both of which
#     exist on any systemd distro). Rendered instead as a plain
#     `environment.etc."sysctl.d/*.conf"` file, which IS supported, plus a
#     bridge unit that re-triggers systemd-sysctl.service when the file
#     changes (systemd-sysctl only runs at boot otherwise) -- the exact
#     pattern the reference laptop's own hand-written memory.nix already proved out.
#   - `services.zram-generator` -- a NixOS-specific systemd-generator
#     integration, not vendored here. `mode = "zram"` is therefore NOT
#     supported under this backend at all (see the assertion below) --
#     use the NixOS module for a zram target.
#   - Toggling whether the `systemd-oomd` DAEMON runs at all
#     (`systemd.oomd.enable` in the NixOS module) -- system-manager has no
#     such option. Assumed already running via the distro's own defaults
#     (true on every CachyOS/Arch box checked so far); this backend only
#     configures the PSI thresholds it reads once armed.
#
# WHAT IT CAN DO, also confirmed directly against the source rather than
# assumed: `systemd.slices.<name>.sliceConfig` renders through the identical
# nixpkgs `systemdUtils` code NixOS itself uses -- so the oomd slice
# configuration (modules/oomd.nix's whole approach) ports over almost
# verbatim. `systemd.tmpfiles.rules` is the exact same option NixOS has (used
# here for the MGLRU min_ttl_ms rule). `environment.etc.<path>.text` +
# `replaceExisting` is how the reference laptop's memory.nix already writes sysctl.d
# files. `system-manager.preActivationAssertions.<name>.script` is a real,
# supported mechanism for a runtime check that fails activation outright --
# used here for the zswap-boot-params verification above.

{ lib, config, ... }:

with lib;

let
  cfg = config.nixram;
  levelsData = import ../levels.nix;
  inherit (levelsData) levelNames levels;

  # See modules/default.nix "EVAL SAFETY" -- the identical null-tolerance
  # pattern applies here for the identical reason.
  activeLevelName = if cfg.level != null then cfg.level else builtins.head levelNames;
  activeLevel = levels.${activeLevelName};
in
{
  imports = [
    ./sysctls.nix
    ./oomd.nix
    ./zswap-boot-params-check.nix
    ./thp.nix
    ./user-memory.nix
    ./tmp.nix
  ];

  options.nixram = {
    enable = mkEnableOption "coherent memory-pressure tuning (zswap + oomd + sysctls) for a given RAM level, on a system-manager-managed non-NixOS host";

    level = mkOption {
      type = types.nullOr (types.enum levelNames);
      default = null;
      example = "the reference laptop's real level, e.g. \"24G\" or \"32G\"";
      description = ''
        Same option, same fourteen anchor levels, same "no eval-time auto"
        stance as the NixOS module (`modules/default.nix`) -- see that
        module's option for the full reasoning. Run
        `nix run <nixram flake>#detect-level` on the target machine once and
        paste the result here, same as on a NixOS host.
      '';
    };

    mode = mkOption {
      type = types.enum [
        "zram"
        "zswap"
        "none"
      ];
      default = "zswap";
      description = ''
        Same three modes as the NixOS module, but `zram` is NOT SUPPORTED
        under system-manager (see the file header) -- selecting it is a hard
        evaluation error with a message pointing at the NixOS module instead.
        Default here is `zswap`, not `zram`: every currently-known
        system-manager target (CachyOS laptops/desktops with real disk swap)
        is a zswap box, not a zram-only server.
      '';
    };

    zswap = {
      maxPoolPercent = mkOption {
        type = types.ints.between 1 100;
        default = 30;
        description = "Same option and same default as the NixOS module's `zswap.maxPoolPercent` -- see modules/default.nix for the full reasoning (the reference laptop's real production value, raised from the kernel's own 20).";
      };

      acceptThresholdPercent = mkOption {
        type = types.ints.between 1 100;
        default = 90;
        description = "Same option as the NixOS module -- upstream default hysteresis band.";
      };

      shrinkerEnabled = mkOption {
        type = types.bool;
        default = true;
        description = "Same option as the NixOS module -- off by default upstream (kernel >=6.8), nixram turns it on.";
      };

      diskMedium = mkOption {
        type = types.enum [
          "ssd"
          "hdd"
        ];
        default = "ssd";
        description = "Same option as the NixOS module -- drives vm.page-cluster (2 for ssd, kernel default 3 for hdd).";
      };
    };

    oomd = {
      enable = mkOption {
        type = types.bool;
        default = activeLevel.oomd.enable;
        description = ''
          Same intent as the NixOS module's `oomd.enable`, with one real
          difference stated plainly: this only gates whether nixram ARMS
          the PSI slice config and protected-unit drop-ins here -- it
          cannot toggle whether the `systemd-oomd` daemon itself runs
          (system-manager has no such option; see the file header).
          Setting this to `false` is also the intended way to adopt
          nixram's sysctl layer on a host with its own existing,
          hand-tuned oomd setup (differently-shaped root/user slice
          thresholds, per-app sacrificial slices, etc.) without nixram's
          own generic slice config landing on top of it on day one.
        '';
      };

      pressureLimitPercent = mkOption {
        type = types.ints.between 1 100;
        default = activeLevel.oomd.pressureLimitPercent;
        description = "Same option as the NixOS module's `oomd.enable`-gated slice config -- see modules/default.nix.";
      };

      pressureDurationSec = mkOption {
        type = types.ints.positive;
        default = activeLevel.oomd.pressureDurationSec;
        description = "Same option as the NixOS module. Overridden to a shorter duration for `mode = \"zswap\"` the same way, and for the same reason, as the NixOS module -- see modules/oomd.nix.";
      };

      units = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              memoryMin = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Same as the NixOS module's oomd.units.<name>.memoryMin.";
              };
              memoryLow = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Same as the NixOS module's oomd.units.<name>.memoryLow.";
              };
              memoryHigh = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Same as the NixOS module's oomd.units.<name>.memoryHigh.";
              };
              memoryMax = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Same as the NixOS module's oomd.units.<name>.memoryMax.";
              };
              oomScoreAdjust = mkOption {
                type = types.nullOr (types.ints.between (-1000) 1000);
                default = -900;
                description = "Same as the NixOS module's oomd.units.<name>.oomScoreAdjust.";
              };
              managedOOMPreference = mkOption {
                type = types.nullOr (
                  types.enum [
                    "omit"
                    "avoid"
                    "auto"
                  ]
                );
                default = "omit";
                description = "Same as the NixOS module's oomd.units.<name>.managedOOMPreference.";
              };
              restartSec = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Same as the NixOS module's oomd.units.<name>.restartSec.";
              };
            };
          }
        );
        default = {
          "sshd.service" = { };
        };
        description = ''
          Same intent as the NixOS module's `oomd.units`, rendered
          differently: system-manager cannot set options on a FOREIGN unit
          (one it did not itself declare, e.g. a pacman-shipped sshd.service),
          so every field renders as a line in a `<unit>.d/` systemd drop-in
          file instead of merging into the unit's own option tree. Same net
          effect, different mechanism. Name existing services only.
        '';
      };

      sacrificialSlices = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              memoryHigh = mkOption {
                type = types.str;
                description = "Same as the NixOS module's oomd.sacrificialSlices.<name>.memoryHigh.";
              };
              memoryMax = mkOption {
                type = types.str;
                description = "Same as the NixOS module's oomd.sacrificialSlices.<name>.memoryMax.";
              };
              pressureLimitPercent = mkOption {
                type = types.ints.between 1 100;
                default = 60;
                description = "Same as the NixOS module's oomd.sacrificialSlices.<name>.pressureLimitPercent.";
              };
            };
          }
        );
        default = { };
        description = "Same option as the NixOS module's `oomd.sacrificialSlices` -- systemd.slices.<name> is a real, supported system-manager option, so this renders identically.";
      };

      swapUsedLimitPercent = mkOption {
        type = types.nullOr (types.ints.between 1 100);
        default = null;
        description = ''
          Same escape hatch as the NixOS module's `oomd.swapUsedLimitPercent`,
          rendered differently: system-manager has no `systemd.oomd.*` option
          surface at all (see the file header), so this writes an
          `oomd.conf.d/` drop-in file instead of a native option.
        '';
      };

      pressureDiagnostics.enable = mkOption {
        type = types.bool;
        default = cfg.mode == "zswap";
        description = "Same diagnostic timer as the NixOS module's `oomd.pressureDiagnostics` -- see modules/default.nix.";
      };

      pressureDiagnostics.onCalendar = mkOption {
        type = types.str;
        default = "minutely";
        description = "Same option as the NixOS module.";
      };
    };

    sysctls.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Same escape hatch as the NixOS module.";
    };

    minFreeKbytesOverride = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "Same escape hatch as the NixOS module -- no level overrides this by default.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.level != null;
        message = ''
          nixram.level must be set explicitly -- same reasoning as
          the NixOS module (nix evaluation cannot read a target machine's
          live /proc/meminfo). Run `nix run <nixram flake>#detect-level` on
          the target machine once, then paste the printed
          `nixram.level = "...";` line into this configuration.
        '';
      }
      {
        assertion = cfg.mode != "zram";
        message = ''
          nixram.mode = "zram" is not supported under the
          system-manager backend: it needs `services.zram-generator`, a
          NixOS-specific systemd-generator integration system-manager does
          not vendor (confirmed by reading its actual module list -- there is
          no zram-generator module at all). Use the NixOS module
          (`nixosModules.nixram`) for a real zram target, or `mode = "zswap"`
          / `mode = "none"` here.
        '';
      }
      {
        # Same reserved-name hazard as modules/default.nix: system-manager/oomd.nix
        # builds `systemd.slices` as a shallow Nix `//` of the sacrificial-slice
        # attrset with a hardcoded "-"/"user" literal -- a colliding name would be
        # silently discarded with no error. See modules/default.nix's matching
        # assertion for the full reasoning.
        assertion =
          !(cfg.oomd.sacrificialSlices ? "-")
          && !(cfg.oomd.sacrificialSlices ? "-.slice")
          && !(cfg.oomd.sacrificialSlices ? "user")
          && !(cfg.oomd.sacrificialSlices ? "user.slice");
        message = ''
          nixram.oomd.sacrificialSlices must not use the reserved
          names "-" / "-.slice" or "user" / "user.slice" -- those are the
          two slices this module itself already manages (the box-wide PSI
          root and user slices). A sacrificialSlices entry with either name
          would be silently discarded by an internal merge, losing its
          MemoryHigh/MemoryMax containment with no error. Pick a different
          slice name for whatever workload you're sacrificing.
        '';
      }
    ];
  };
}
