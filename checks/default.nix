# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/default.nix
#
# EVAL-TIME tests for the nixram NixOS module. No VM, no build: every
# test evaluates a full NixOS configuration (nixram needs the real
# NixOS option tree -- services.zram-generator, systemd.*, boot.* --
# not a bare `evalModules` over nixram's own options alone) and then
# inspects what the module RENDERS into `config`. These check the
# module's output values, never runtime behavior on a booted machine.

{
  pkgs,
  nixpkgs,
  nixramModule,
  systemManagerModule,
  systemManagerLib,
  homeModule,
}:

let
  lib = pkgs.lib;
  levelsData = import ../levels.nix;

  # Evaluate nixram (always enabled) plus whatever `extraConfig` a test
  # needs, against a minimal-but-complete NixOS configuration. Only the
  # specific attributes each test inspects get forced below -- never
  # `config.system.build.toplevel`, EXCEPT in `evalFailsBuild`, which
  # exists specifically to force it.
  evalFor =
    extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      system = "x86_64-linux";
      modules = [
        nixramModule
        { nixram.enable = true; }
        extraConfig
        {
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "none";
            fsType = "tmpfs";
          };
          system.stateVersion = "25.05";
        }
      ];
    }).config;

  # `system.build.toplevel` is where NixOS's real assertion enforcement
  # lives (`lib.asserts.checkAssertWarn` wraps it: `if <any assertion
  # failed> then throw ... else <the real derivation>`) -- reading
  # `config.assertions` itself never throws, it's a passive list. `seq`
  # (shallow, WHNF only) is enough to hit that top-level `if`/`throw`
  # without deep-forcing the entire system closure the way `deepSeq` would.
  evalFailsBuild =
    extraConfig:
    !(builtins.tryEval (builtins.seq (evalFor extraConfig).system.build.toplevel true)).success;

  # One test result. `detail` is only read when `ok == false` (in the
  # failure report below), but it's always a plain string here so
  # forcing it is never a surprise.
  check = name: ok: detail: { inherit name ok detail; };

  cfg-4G = evalFor { nixram.level = "4G"; };
  cfg-256M = evalFor { nixram.level = "256M"; };
  cfg-512M = evalFor { nixram.level = "512M"; };
  cfg-1G = evalFor { nixram.level = "1G"; };
  cfg-128G = evalFor { nixram.level = "128G"; };
  cfg-sysctl-reapply-disabled = evalFor {
    nixram.level = "512M";
    nixram.sysctls.reapplyBridge.enable = false;
  };
  cfg-mode-zswap = evalFor {
    nixram.level = "16G";
    nixram.mode = "zswap";
    swapDevices = [ { device = "/dev/disk/by-label/swap"; } ];
  };
  cfg-level-unset = evalFor { nixram.level = null; };
  # lean-activation: default (no units stated) renders no activationScript at
  # all -- the mechanism is opt-in, not something every nixram adopter pays for.
  cfg-lean-default = evalFor { };
  # One named unit, default settleSeconds (60).
  cfg-lean-units = evalFor { nixram.leanActivation.units = [ "podman-bulwark" ]; };
  # Two named units + a non-default settleSeconds, proving both are threaded
  # through independently (not one hardcoded against the other).
  cfg-lean-settle = evalFor {
    nixram.leanActivation.units = [
      "a"
      "b"
    ];
    nixram.leanActivation.settleSeconds = 30;
  };
  cfg-mode-none = evalFor {
    nixram.level = "64G";
    nixram.mode = "none";
  };
  cfg-override = evalFor {
    nixram.level = "4G";
    nixram.zram.diskSizeOverride = "ram / 4";
  };
  # Proves the mkDefault fix on "-.slice"/"user.slice" actually works: a
  # host can override just ONE slice with a plain assignment (no
  # lib.mkForce) while the other keeps nixram's own default -- exactly the
  # pattern a real host (e2-micro) needs to preserve its own
  # incident-tuned oomd config (root slice at a custom percentage, user
  # slice deliberately left unarmed) on top of nixram.
  cfg-override-user-slice = evalFor {
    nixram.level = "4G";
    systemd.slices."user".sliceConfig = { };
  };

  # THE BUG `sliceCollapseWarning` DEFENDS AGAINST: a NESTED field of "-".sliceConfig set
  # directly, rather than the whole attrset -- silently discards nixram's other two PSI fields at
  # normal priority, the same mechanism that collapsed nixaudio.fabric.peers in production. `cfg`
  # itself is UNCHANGED (fixing that would break `cfg-override-user-slice`'s own wholesale-disarm
  # case, above), so this fixture proves the module now NAMES the gap in `warnings` instead.
  cfg-nested-slice-field-collapse = evalFor {
    nixram.level = "4G";
    systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit = "80%";
  };

  # The remaining zram escape hatches -- diskSizeOverride is covered by
  # cfg-override above, these three were never exercised by any check.
  cfg-override-priority = evalFor {
    nixram.level = "4G";
    nixram.zram.priorityOverride = 50;
  };
  # A BARE algorithm on purpose. This fixture used "zstd(level=12)", which
  # proved the override wins but enshrined an undeliverable example: for a
  # recompression (prio >= 1) algorithm zram-generator writes params to
  # /sys/block/zramN/recompress, whose parser knows only
  # type/max_pages/threshold/algo/priority and silently drops "level" -- see
  # the canonical note on the 2G tier in levels.nix. Any distinct value proves
  # the override, so it should be one an operator can copy.
  cfg-override-recompression-algorithm = evalFor {
    nixram.level = "4G";
    nixram.zram.recompressionAlgorithmOverride = "lzo";
  };
  cfg-override-compression-algorithm = evalFor {
    nixram.level = "4G";
    nixram.zram.compressionAlgorithmOverride = "lzo-rle";
  };

  # For the zram-drift checks below. `mode` is pinned explicitly rather than left to the level's
  # default so the drift unit is guaranteed to exist -- a level whose default moved away from
  # "zram" would otherwise turn these checks into an eval error about a missing attribute rather
  # than the failure they are written to report.
  cfg-drift = evalFor {
    nixram.level = "64G";
    nixram.mode = "zram";
  };

  # zswap's own overrides (acceptThresholdPercent/shrinkerEnabled/diskMedium)
  # and oomd's (units/minFreeKbytesOverride/pressureDiagnostics) -- none of
  # these were ever set away from their defaults by any check.
  cfg-override-zswap = evalFor {
    nixram.level = "16G";
    nixram.mode = "zswap";
    swapDevices = [ { device = "/dev/disk/by-label/swap"; } ];
    nixram.zswap.acceptThresholdPercent = 70;
    nixram.zswap.shrinkerEnabled = false;
    nixram.zswap.diskMedium = "hdd";
  };
  cfg-override-oomd = evalFor {
    nixram.level = "4G";
    nixram.oomd.units."nixram-test-example.service" = { };
    nixram.oomd.pressureDiagnostics.enable = true;
    nixram.minFreeKbytesOverride = 65536;
  };

  # The full richer per-unit ladder (memory ladder + restart resilience) --
  # nothing exercises a non-default oomd.units entry, or sacrificialSlices,
  # or swapUsedLimitPercent, without this.
  cfg-override-oomd-ladder = evalFor {
    nixram.level = "4G";
    nixram.oomd.units."nixram-test-ladder.service" = {
      memoryMin = "24M";
      memoryLow = "40M";
      memoryHigh = "80M";
      memoryMax = "150M";
      oomScoreAdjust = -700;
      managedOOMPreference = "avoid";
      restartSec = "2s";
    };
    nixram.oomd.sacrificialSlices."nixram-test-sacrifice" = {
      memoryHigh = "256M";
      memoryMax = "320M";
      pressureLimitPercent = 60;
    };
    nixram.oomd.swapUsedLimitPercent = 90;
  };

  # The fully-degenerate case: every field explicitly opted out, including
  # the two that otherwise default non-null (oomScoreAdjust,
  # managedOOMPreference). Nothing else exercises this -- the other two
  # oomd.units fixtures either rely on the submodule's own non-null
  # defaults (cfg-override-oomd, the implicit sshd default) or set every
  # field to a non-null value (cfg-override-oomd-ladder).
  cfg-override-oomd-all-null = evalFor {
    nixram.level = "4G";
    nixram.oomd.units."nixram-test-all-null.service" = {
      oomScoreAdjust = null;
      managedOOMPreference = null;
    };
  };

  # Proves the "unconditional on oomd.enable" contract (unitEntry's own doc
  # comment) for the memory ladder / restartSec branches specifically, not
  # just the trivial score/preference-only default unit every other
  # oomd.enable=false fixture exercises.
  cfg-oomd-disabled-with-ladder-unit = evalFor {
    nixram.level = "4G";
    nixram.oomd.enable = false;
    nixram.oomd.units."nixram-test-disabled-ladder.service" = {
      memoryMin = "24M";
      restartSec = "2s";
    };
  };

  # restartSecForce's whole reason to exist: a plain (non-mkDefault)
  # RestartSec from SOME OTHER module (standing in for a real one like
  # services.pocket-id's own hardcoded RestartSec = 1) must lose to it,
  # exactly the fight restartSec's own mkDefault rendering always loses.
  cfg-override-oomd-restart-force = evalFor {
    nixram.level = "4G";
    nixram.oomd.units."nixram-test-force.service" = {
      restartSecForce = "2s";
    };
    # Stands in for an upstream module's own plain assignment -- same
    # priority class as a real service module's hardcoded RestartSec.
    systemd.services."nixram-test-force".serviceConfig.RestartSec = "1";
  };

  # --- tmp -----------------------------------------------------------------
  # /tmp is a memory decision: tmpfs pages are only swappable, while a
  # disk-backed /tmp is plain page cache. The age rules are the safety net
  # for either backing and must be independent of the mount owner.
  cfg-tmp-default = evalFor { nixram.level = "4G"; };
  cfg-tmp-disk-root = evalFor {
    nixram.level = "4G";
    nixram.tmp.disk.enable = true;
  };
  cfg-tmp-disk-dataset = evalFor {
    nixram.level = "4G";
    nixram.tmp.disk = {
      enable = true;
      zfsDataset = "solid/system/tmp";
    };
  };
  cfg-tmp-cleanup-off = evalFor {
    nixram.level = "4G";
    nixram.tmp.cleanup.enable = false;
  };
  cfg-tmp-custom-ages = evalFor {
    nixram.level = "4G";
    nixram.tmp.cleanup.tmpAge = "2d";
    nixram.tmp.cleanup.varTmpAge = "7d";
  };

  # --- level-matrix ---------------------------------------------------------
  # Every one of the 14 levels, evaluated once (mode = zram, the default) and cross-checked
  # against levels.nix's own raw table -- a copy-paste slip in any one tier (a wrong compression
  # algorithm, an unasserted systemd.oomd.enable, or a reintroduced resident cap) could otherwise ship silently in
  # whichever tier nobody happened to write a dedicated fixture for. This is the ONE place that
  # gives every level, including any added later, coverage by construction rather than by
  # remembering to add another cfg-<level>.
  cfg-by-level = builtins.listToAttrs (
    map (name: {
      inherit name;
      value = evalFor { nixram.level = name; };
    }) levelsData.levelNames
  );

  levelMatrixChecks = lib.concatMap (
    name:
    let
      lvl = levelsData.levels.${name};
      cfg = cfg-by-level.${name};
      zram0 = cfg.services.zram-generator.settings.zram0;
      expectedCompression =
        if lvl.zram.recompressionTimerEnableByDefault && lvl.zram.recompressionAlgorithm != null then
          "${lvl.zram.compressionAlgorithm} ${lvl.zram.recompressionAlgorithm} (type=idle)"
        else
          lvl.zram.compressionAlgorithm;
    in
    [
      (check "level-matrix/${name}/zram-size" (zram0.zram-size == lvl.zram.diskSizeExpr)
        "got: ${builtins.toJSON (zram0.zram-size or null)}, expected: ${lvl.zram.diskSizeExpr}"
      )

      (check "level-matrix/${name}/no-zram-resident-limit" (
        !(zram0 ? "zram-resident-limit")
      ) "unsafe resident cap rendered: ${builtins.toJSON (zram0."zram-resident-limit" or null)}")

      (check "level-matrix/${name}/compression-algorithm" (
        zram0.compression-algorithm == expectedCompression
      ) "got: ${builtins.toJSON zram0.compression-algorithm}, expected: ${expectedCompression}")

      (check "level-matrix/${name}/swap-priority" (
        zram0.swap-priority == lvl.zram.priority
      ) "got: ${builtins.toJSON zram0.swap-priority}, expected: ${builtins.toJSON lvl.zram.priority}")

      (check "level-matrix/${name}/sysctl-swappiness"
        ((cfg.boot.kernel.sysctl."vm.swappiness" or null) == lvl.swappiness)
        "got: ${
          builtins.toJSON (cfg.boot.kernel.sysctl."vm.swappiness" or null)
        }, expected: ${builtins.toJSON lvl.swappiness}"
      )

      (check "level-matrix/${name}/sysctl-watermark-scale-factor"
        ((cfg.boot.kernel.sysctl."vm.watermark_scale_factor" or null) == lvl.watermarkScaleFactor)
        "got: ${
          builtins.toJSON (cfg.boot.kernel.sysctl."vm.watermark_scale_factor" or null)
        }, expected: ${builtins.toJSON lvl.watermarkScaleFactor}"
      )

      (check "level-matrix/${name}/sysctl-watermark-boost-factor"
        ((cfg.boot.kernel.sysctl."vm.watermark_boost_factor" or null) == lvl.watermarkBoostFactor)
        "got: ${
          builtins.toJSON (cfg.boot.kernel.sysctl."vm.watermark_boost_factor" or null)
        }, expected: ${builtins.toJSON lvl.watermarkBoostFactor}"
      )

      (check "level-matrix/${name}/oomd-enable" (
        cfg.systemd.oomd.enable == lvl.oomd.enable
      ) "got: ${builtins.toJSON cfg.systemd.oomd.enable}, expected: ${builtins.toJSON lvl.oomd.enable}")

      (check "level-matrix/${name}/swappiness-hint" (
        cfg.nixram.swappinessHint == lvl.swappiness
      ) "got: ${builtins.toJSON cfg.nixram.swappinessHint}, expected: ${builtins.toJSON lvl.swappiness}")

      (check "level-matrix/${name}/recompress-timer-presence"
        ((cfg.systemd.timers ? "nixram-zram-recompress") == lvl.zram.recompressionTimerEnableByDefault)
        "timers: ${builtins.toJSON (builtins.attrNames cfg.systemd.timers)}, expected present=${builtins.toJSON lvl.zram.recompressionTimerEnableByDefault}"
      )

      (check "level-matrix/${name}/swappiness-relief-presence"
        ((cfg.systemd.timers ? "nixram-swappiness-relief") == lvl.swappinessReliefEnableByDefault)
        "timers: ${builtins.toJSON (builtins.attrNames cfg.systemd.timers)}, expected present=${builtins.toJSON lvl.swappinessReliefEnableByDefault}"
      )
    ]
    ++ lib.optional lvl.oomd.enable (
      check "level-matrix/${name}/root-slice-pressure-limit"
        (
          (cfg.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit or null)
          == "${toString lvl.oomd.pressureLimitPercent}%"
        )
        "got: ${builtins.toJSON (cfg.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit or null)}"
    )
  ) levelsData.levelNames;

  # --- transparent hugepages (rationale.md [20]) ------------------------------
  # Every tier declares every switch, with no `inherit` and only values the
  # sysfs files accept; the tier boundaries are the directed ones; and every
  # level's rendered host config (kernel parameters, sysfs writes, the
  # nixram-thp unit) carries exactly that level's values.
  thpLib = import ../lib/thp.nix { inherit lib; };
  thpAnonPolicies = [
    "always"
    "madvise"
    "never"
  ];
  thpShmemSizePolicies = [
    "always"
    "within_size"
    "advise"
    "never"
  ];
  thpExpectedTier =
    name:
    if
      lib.elem name [
        "256M"
        "512M"
        "1G"
        "2G"
      ]
    then
      "tiny"
    else if
      lib.elem name [
        "4G"
        "6G"
      ]
    then
      "mid"
    else
      "big";
  thpTierChecks = lib.concatMap (
    t:
    let
      tier = levelsData.thpTiers.${t};
      values = [
        tier.enabled
        tier.defrag
        tier.shmemEnabled
      ]
      ++ builtins.attrValues tier.anon
      ++ builtins.attrValues tier.shmem;
    in
    [
      (check "thp/${t}/declares-every-switch" (
        lib.sort lib.lessThan (builtins.attrNames tier) == lib.sort lib.lessThan (thpLib.topLevelSwitches ++ [ "tier" "anon" "shmem" ])
        && lib.sort lib.lessThan (builtins.attrNames tier.anon) == lib.sort lib.lessThan thpLib.anonSizes
        && lib.sort lib.lessThan (builtins.attrNames tier.shmem) == lib.sort lib.lessThan thpLib.shmemSizes
        && builtins.length thpLib.anonSizes == 8
        && builtins.length thpLib.shmemSizes == 9
      ) "switches: ${builtins.toJSON (builtins.attrNames tier)}")
      (check "thp/${t}/no-inherit" (!(lib.elem "inherit" values)) "a switch is left to `inherit`")
      (check "thp/${t}/valid-values" (
        lib.elem tier.enabled thpAnonPolicies
        && lib.elem tier.defrag [
          "always"
          "defer"
          "defer+madvise"
          "madvise"
          "never"
        ]
        && lib.elem tier.shmemEnabled [
          "always"
          "within_size"
          "advise"
          "never"
        ]
        && lib.elem tier.shrinkUnderused [
          0
          1
        ]
        && lib.all (v: lib.elem v thpAnonPolicies) (builtins.attrValues tier.anon)
        && lib.all (v: lib.elem v thpShmemSizePolicies) (builtins.attrValues tier.shmem)
      ) "a value the sysfs file would refuse")
      (check "thp/${t}/pmd-size-matches-top-level" (tier.anon."2048kB" == tier.enabled)
        "2048kB and the top-level enabled disagree"
      )
    ]
  ) (builtins.attrNames levelsData.thpTiers);

  thpLevelChecks = lib.concatMap (
    name:
    let
      lvl = levelsData.levels.${name};
      cfg = cfg-by-level.${name};
      r = cfg.nixram.thp.rendered;
      writeOf = path: map (w: w.value) (builtins.filter (w: w.path == path) r.writes);
      anonParam =
        k:
        builtins.filter (
          p: lib.hasPrefix "thp_anon=" p && lib.elem (lib.removeSuffix "kB" k + "K") (lib.splitString "," (builtins.head (lib.splitString ":" (lib.removePrefix "thp_anon=" p))))
        ) cfg.boot.kernelParams;
      unit = cfg.systemd.services.nixram-thp or null;
    in
    [
      (check "thp-level/${name}/tier" (lvl.thp.tier == thpExpectedTier name)
        "got: ${lvl.thp.tier}, expected: ${thpExpectedTier name}"
      )
      (check "thp-level/${name}/kernel-params" (
        lib.elem "transparent_hugepage=${lvl.thp.enabled}" cfg.boot.kernelParams
        && lib.elem "transparent_hugepage_shmem=${lvl.thp.shmemEnabled}" cfg.boot.kernelParams
        && lib.all (
          k: anonParam k != [ ] && lib.hasSuffix ":${lvl.thp.anon.${k}}" (builtins.head (anonParam k))
        ) thpLib.anonSizes
      ) "got: ${toString cfg.boot.kernelParams}")
      (check "thp-level/${name}/sysfs-writes" (
        builtins.length r.writes == 21
        && writeOf "${thpLib.sysfs}/enabled" == [ lvl.thp.enabled ]
        && writeOf "${thpLib.sysfs}/defrag" == [ lvl.thp.defrag ]
        && writeOf "${thpLib.sysfs}/shmem_enabled" == [ lvl.thp.shmemEnabled ]
        && writeOf "${thpLib.sysfs}/shrink_underused" == [ (toString lvl.thp.shrinkUnderused) ]
        && lib.all (k: writeOf "${thpLib.sysfs}/hugepages-${k}/enabled" == [ lvl.thp.anon.${k} ]) thpLib.anonSizes
        && lib.all (
          k: writeOf "${thpLib.sysfs}/hugepages-${k}/shmem_enabled" == [ lvl.thp.shmem.${k} ]
        ) thpLib.shmemSizes
      ) "writes: ${builtins.toJSON r.writes}")
      (check "thp-level/${name}/unit" (
        unit != null
        && lib.elem "sysinit.target" unit.wantedBy
        && lib.hasInfix "nixram-thp-apply" (toString unit.serviceConfig.ExecStart)
      ) "nixram-thp.service missing or not wanted by sysinit.target")
    ]
  ) levelsData.levelNames;

  cfg-thp-off = evalFor {
    nixram.level = "8G";
    nixram.thp.enable = false;
  };
  cfg-thp-asahi = evalFor {
    nixram.level = "16G";
    nixram.hardware.arch = "aarch64";
    nixram.hardware.basePageKiB = 16;
  };
  cfg-thp-6-12 = evalFor {
    nixram.level = "1G";
    boot.kernelPackages = pkgs.linuxPackages_6_12;
  };
  cfg-thp-aarch64-4k = evalFor {
    nixram.level = "16G";
    nixram.hardware.arch = "aarch64";
  };
  thpIsParam = p: lib.hasPrefix "transparent_hugepage" p || lib.hasPrefix "thp_" p;

  thpChecks = thpTierChecks ++ thpLevelChecks ++ [
    (check "thp/8G-exact-kernel-params" (
      lib.filter thpIsParam cfg-by-level."8G".boot.kernelParams == [
        "transparent_hugepage=madvise"
        "thp_anon=16K,32K,64K,128K,256K:always"
        "thp_anon=512K,1024K:never"
        "thp_anon=2048K:madvise"
        "transparent_hugepage_shmem=advise"
        "thp_shmem=8K,16K,32K,64K,128K,256K,512K,1024K:never"
        "thp_shmem=2048K:advise"
      ]
    ) "got: ${toString cfg-by-level."8G".boot.kernelParams}")
    (check "thp/4G-exact-anon-params" (
      lib.filter (lib.hasPrefix "thp_anon=") cfg-by-level."4G".boot.kernelParams == [
        "thp_anon=16K,32K,64K:always"
        "thp_anon=128K,256K,512K,1024K:never"
        "thp_anon=2048K:madvise"
      ]
    ) "got: ${toString cfg-by-level."4G".boot.kernelParams}")
    (check "thp/1G-everything-never" (
      lib.filter thpIsParam cfg-by-level."1G".boot.kernelParams == [
        "transparent_hugepage=never"
        "thp_anon=16K,32K,64K,128K,256K,512K,1024K,2048K:never"
        "transparent_hugepage_shmem=never"
        "thp_shmem=8K,16K,32K,64K,128K,256K,512K,1024K,2048K:never"
      ]
    ) "got: ${toString cfg-by-level."1G".boot.kernelParams}")
    (check "thp/6.12-kernel-gets-only-what-it-parses" (
      lib.filter thpIsParam cfg-thp-6-12.boot.kernelParams == [ "transparent_hugepage=never" ]
    ) "got: ${toString cfg-thp-6-12.boot.kernelParams}")
    (check "thp/disabled-renders-nothing" (
      lib.filter thpIsParam cfg-thp-off.boot.kernelParams == [ ]
      && !(cfg-thp-off.systemd.services ? nixram-thp)
    ) "thp.enable = false still rendered THP")
    (check "thp/sole-owner-refuses-a-foreign-param" (evalFailsBuild {
      nixram.level = "8G";
      boot.kernelParams = [ "transparent_hugepage=always" ];
    }) "a second THP declaration was accepted")
    (check "thp/x86_64-refuses-16k-pages" (evalFailsBuild {
      nixram.level = "8G";
      nixram.hardware.basePageKiB = 16;
    }) "x86_64 with 16 KiB pages was accepted")
    (check "thp/aarch64-4k-same-table" (
      cfg-thp-aarch64-4k.nixram.thp.rendered.writes == cfg-by-level."16G".nixram.thp.rendered.writes
    ) "aarch64 with 4 KiB pages must use the same table as x86_64")
    (check "thp/non-4k-top-level-only" (
      builtins.length cfg-thp-asahi.nixram.thp.rendered.writes == 4
      && lib.filter thpIsParam cfg-thp-asahi.boot.kernelParams == [
        "transparent_hugepage=madvise"
        "transparent_hugepage_shmem=advise"
      ]
    ) "a 16 KiB-page kernel got per-size switches: ${toString cfg-thp-asahi.boot.kernelParams}")
  ];

  results = [
    # --- level-4G-defaults ------------------------------------------------
    (check "level-4G-defaults/zram-generator-actually-enabled"
      (cfg-4G.services.zram-generator.enable == true)
      "got: ${builtins.toJSON cfg-4G.services.zram-generator.enable}: settings alone are inert -- upstream gates its whole config on this flag, see modules/zram.nix"
    )

    (check "level-4G-defaults/zram0-settings" (
      cfg-4G.services.zram-generator.settings.zram0 == {
        zram-size = "ram * 75 / 100";
        compression-algorithm = "lz4 zstd (type=idle)";
        swap-priority = 100;
      }
    ) "got: ${builtins.toJSON cfg-4G.services.zram-generator.settings.zram0}")

    (check "level-4G-defaults/sysctl-swappiness" (
      cfg-4G.boot.kernel.sysctl."vm.swappiness" == 10
    ) "got: ${builtins.toJSON (cfg-4G.boot.kernel.sysctl."vm.swappiness" or null)}")

    (check "level-4G-defaults/sysctl-page-cluster" (
      cfg-4G.boot.kernel.sysctl."vm.page-cluster" == 0
    ) "got: ${builtins.toJSON (cfg-4G.boot.kernel.sysctl."vm.page-cluster" or null)}")

    (check "level-4G-defaults/sysctl-watermark-scale-factor" (
      cfg-4G.boot.kernel.sysctl."vm.watermark_scale_factor" == 150
    ) "got: ${builtins.toJSON (cfg-4G.boot.kernel.sysctl."vm.watermark_scale_factor" or null)}")

    (check "level-4G-defaults/sysctl-watermark-boost-factor" (
      cfg-4G.boot.kernel.sysctl."vm.watermark_boost_factor" == 0
    ) "got: ${builtins.toJSON (cfg-4G.boot.kernel.sysctl."vm.watermark_boost_factor" or null)}")

    (check "level-4G-defaults/no-min-free-kbytes" (!(cfg-4G.boot.kernel.sysctl ? "vm.min_free_kbytes"))
      "vm.min_free_kbytes unexpectedly present: ${
        builtins.toJSON (cfg-4G.boot.kernel.sysctl."vm.min_free_kbytes" or null)
      }"
    )

    (check "level-4G-defaults/no-vfs-cache-pressure-on-reluctant-tier"
      (!(cfg-4G.boot.kernel.sysctl ? "vm.vfs_cache_pressure"))
      "vm.vfs_cache_pressure unexpectedly present on a reluctant tier: ${
        builtins.toJSON (cfg-4G.boot.kernel.sysctl."vm.vfs_cache_pressure" or null)
      }"
    )

    (check "level-4G-defaults/overcommit-memory-on-reluctant-tier" (
      cfg-4G.boot.kernel.sysctl."vm.overcommit_memory" == 1
    ) "got: ${builtins.toJSON (cfg-4G.boot.kernel.sysctl."vm.overcommit_memory" or null)}")

    (check "level-4G-defaults/root-slice-pressure-limit"
      (cfg-4G.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit == "60%")
      "got: ${
        builtins.toJSON (cfg-4G.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit or null)
      }"
    )

    (check "level-4G-defaults/root-slice-pressure-duration"
      (cfg-4G.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureDurationSec == "30s")
      "got: ${
        builtins.toJSON (cfg-4G.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureDurationSec or null)
      }"
    )

    (check "level-4G-defaults/user-slice-pressure-limit"
      (cfg-4G.systemd.slices."user".sliceConfig.ManagedOOMMemoryPressureLimit == "60%")
      "got: ${
        builtins.toJSON (cfg-4G.systemd.slices."user".sliceConfig.ManagedOOMMemoryPressureLimit or null)
      }"
    )

    (check "level-4G-defaults/user-slice-pressure-duration"
      (cfg-4G.systemd.slices."user".sliceConfig.ManagedOOMMemoryPressureDurationSec == "30s")
      "got: ${
        builtins.toJSON (
          cfg-4G.systemd.slices."user".sliceConfig.ManagedOOMMemoryPressureDurationSec or null
        )
      }"
    )

    (check "level-4G-defaults/sshd-oom-score-adjust" (
      cfg-4G.systemd.services.sshd.serviceConfig.OOMScoreAdjust == -900
    ) "got: ${builtins.toJSON (cfg-4G.systemd.services.sshd.serviceConfig.OOMScoreAdjust or null)}")

    (check "level-4G-defaults/sshd-managed-oom-preference"
      (cfg-4G.systemd.services.sshd.serviceConfig.ManagedOOMPreference == "omit")
      "got: ${builtins.toJSON (cfg-4G.systemd.services.sshd.serviceConfig.ManagedOOMPreference or null)}"
    )

    (check "level-4G-defaults/oomd-enable" (
      cfg-4G.systemd.oomd.enable == true
    ) "got: ${builtins.toJSON cfg-4G.systemd.oomd.enable}")

    # Exact match, not hasInfix: this asserted `min_ttl_ms` AND `1000` as two
    # separate substrings, so it would have passed on any rule mentioning the
    # knob and any 1000 anywhere in the line. The value is now 0 (rationale.md
    # [7]), and "0" as a loose infix would match almost anything, so pin the
    # whole rule.
    (check "level-4G-defaults/tmpfiles-min-ttl-ms" (lib.any (
      r: r == "w /sys/kernel/mm/lru_gen/min_ttl_ms - - - - 0"
    ) cfg-4G.systemd.tmpfiles.rules) "rules: ${builtins.toJSON cfg-4G.systemd.tmpfiles.rules}")

    (check "level-4G-defaults/recompress-timer-exists" (
      cfg-4G.systemd.timers ? "nixram-zram-recompress"
    ) "systemd.timers keys: ${builtins.toJSON (builtins.attrNames cfg-4G.systemd.timers)}")

    (check "level-4G-defaults/recompress-timer-oncalendar"
      ((cfg-4G.systemd.timers.nixram-zram-recompress.timerConfig.OnCalendar or null) == "*:0/15")
      "got: ${
        builtins.toJSON (cfg-4G.systemd.timers.nixram-zram-recompress.timerConfig.OnCalendar or null)
      }"
    )

    (check "level-4G-defaults/swappiness-relief-enabled-on-reluctant-tier" (
      cfg-4G.systemd.timers ? "nixram-swappiness-relief"
    ) "systemd.timers keys: ${builtins.toJSON (builtins.attrNames cfg-4G.systemd.timers)}")

    (check "level-4G-defaults/swappiness-relief-interval"
      ((cfg-4G.systemd.timers.nixram-swappiness-relief.timerConfig.OnUnitActiveSec or null) == "30s")
      "got: ${
        builtins.toJSON (cfg-4G.systemd.timers.nixram-swappiness-relief.timerConfig.OnUnitActiveSec or null)
      }"
    )

    (check "level-4G-defaults/swappiness-relief-service-exists" (
      cfg-4G.systemd.services ? "nixram-swappiness-relief"
    ) "systemd.services keys: ${builtins.toJSON (builtins.attrNames cfg-4G.systemd.services)}")

    # --- level-256M ---------------------------------------------------------
    (check "level-256M/compression-algorithm-zstd-alone" (
      cfg-256M.services.zram-generator.settings.zram0.compression-algorithm == "zstd(level=3)"
    ) "got: ${builtins.toJSON cfg-256M.services.zram-generator.settings.zram0.compression-algorithm}")

    (check "level-256M/oomd-disabled" (
      cfg-256M.systemd.oomd.enable == false
    ) "got: ${builtins.toJSON cfg-256M.systemd.oomd.enable}")

    (check "level-256M/root-slice-empty" (cfg-256M.systemd.slices."-".sliceConfig == { })
      "got: ${builtins.toJSON cfg-256M.systemd.slices."-".sliceConfig}"
    )

    (check "level-256M/recompress-timer-absent" (
      !(cfg-256M.systemd.timers ? "nixram-zram-recompress")
    ) "systemd.timers keys: ${builtins.toJSON (builtins.attrNames cfg-256M.systemd.timers)}")

    (check "level-256M/sysctl-swappiness-eager" (
      cfg-256M.boot.kernel.sysctl."vm.swappiness" == 120
    ) "got: ${builtins.toJSON (cfg-256M.boot.kernel.sysctl."vm.swappiness" or null)}")

    (check "level-256M/swappiness-relief-absent-on-dire-tier" (
      !(cfg-256M.systemd.timers ? "nixram-swappiness-relief")
    ) "systemd.timers keys: ${builtins.toJSON (builtins.attrNames cfg-256M.systemd.timers)}")

    (check "level-256M/watermark-scale-factor" (
      cfg-256M.boot.kernel.sysctl."vm.watermark_scale_factor" == 200
    ) "got: ${builtins.toJSON (cfg-256M.boot.kernel.sysctl."vm.watermark_scale_factor" or null)}")

    (check "level-256M/vfs-cache-pressure-on-dire-tier" (
      cfg-256M.boot.kernel.sysctl."vm.vfs_cache_pressure" == 200
    ) "got: ${builtins.toJSON (cfg-256M.boot.kernel.sysctl."vm.vfs_cache_pressure" or null)}")

    (check "sysctls/reapply-bridge-enabled-by-default" (
      cfg-512M.systemd.services ? "nixram-sysctl-reapply"
    ) "the default config omitted the bridge that closes systemd-sysctl false-success")

    (check "sysctls/reapply-bridge-explicit-opt-out" (
      !(cfg-sysctl-reapply-disabled.systemd.services ? "nixram-sysctl-reapply")
    ) "the explicit reapplyBridge.enable=false escape hatch did not remove the service")

    (check "level-256M/no-overcommit-memory-on-dire-tier"
      (!(cfg-256M.boot.kernel.sysctl ? "vm.overcommit_memory"))
      "vm.overcommit_memory unexpectedly present on a dire tier: ${
        builtins.toJSON (cfg-256M.boot.kernel.sysctl."vm.overcommit_memory" or null)
      }"
    )

    (check "level-256M/sshd-still-protected" (
      cfg-256M.systemd.services.sshd.serviceConfig.OOMScoreAdjust == -900
    ) "got: ${builtins.toJSON (cfg-256M.systemd.services.sshd.serviceConfig.OOMScoreAdjust or null)}")

    # --- level-1G --------------------------------------------------------
    # Unified with 256M/512M's eager swappiness (rationale.md [3]) --
    # compute-boundedness, not headroom, decides architecture (row 4), and
    # 1G shares 256M/512M's "light usage, RAM-desperate" workload profile.
    (check "level-1G/compression-algorithm-zstd-alone" (
      cfg-1G.services.zram-generator.settings.zram0.compression-algorithm == "zstd(level=3)"
    ) "got: ${builtins.toJSON cfg-1G.services.zram-generator.settings.zram0.compression-algorithm}")

    (check "level-1G/sysctl-swappiness-eager" (
      cfg-1G.boot.kernel.sysctl."vm.swappiness" == 120
    ) "got: ${builtins.toJSON (cfg-1G.boot.kernel.sysctl."vm.swappiness" or null)}")

    (check "level-1G/recompress-timer-absent" (
      !(cfg-1G.systemd.timers ? "nixram-zram-recompress")
    ) "systemd.timers keys: ${builtins.toJSON (builtins.attrNames cfg-1G.systemd.timers)}")

    # --- legacy-zram-percent-hint ---------------------------------------------
    # nixram.zram.legacyPercent's own lookup: currently defined only for the two
    # two levels a real host has actually been run at (both are mode="none"
    # hosts still on nixpkgs' legacy zramSwap module), absent
    # (null) everywhere else -- ship absence over a guessed number.
    (check "legacy-zram-percent-hint/1G" (
      cfg-1G.nixram.zram.legacyPercent == 40
    ) "got: ${builtins.toJSON cfg-1G.nixram.zram.legacyPercent}")

    (check "legacy-zram-percent-hint/512M" (
      cfg-512M.nixram.zram.legacyPercent == 40
    ) "got: ${builtins.toJSON cfg-512M.nixram.zram.legacyPercent}")

    (check "legacy-zram-percent-hint/absent-at-4G" (
      cfg-4G.nixram.zram.legacyPercent == null
    ) "got: ${builtins.toJSON cfg-4G.nixram.zram.legacyPercent}")

    # --- swappiness-hint-under-mode-none ---------------------------------
    # The whole reason swappinessHint/zram.legacyPercent exist: mode="none"
    # renders NO swappiness sysctl at all (mode-none/no-swappiness below),
    # but the hint must still carry the real number through unaffected.
    (check "swappiness-hint-under-mode-none/hint-still-present" (
      cfg-mode-none.nixram.swappinessHint == levelsData.levels."64G".swappiness
    ) "got: ${builtins.toJSON cfg-mode-none.nixram.swappinessHint}")

    # --- level-128G -----------------------------------------------------------
    (check "level-128G/no-resident-limit" (
      !(cfg-128G.services.zram-generator.settings.zram0 ? "zram-resident-limit")
    ) "zram0: ${builtins.toJSON cfg-128G.services.zram-generator.settings.zram0}")

    (check "level-128G/zram-size" (
      cfg-128G.services.zram-generator.settings.zram0.zram-size == "ram * 75 / 100"
    ) "got: ${builtins.toJSON cfg-128G.services.zram-generator.settings.zram0.zram-size}")

    (check "level-128G/watermark-scale-factor" (
      cfg-128G.boot.kernel.sysctl."vm.watermark_scale_factor" == 100
    ) "got: ${builtins.toJSON (cfg-128G.boot.kernel.sysctl."vm.watermark_scale_factor" or null)}")

    # --- mode XOR is ENFORCED, not just documented -------------------------
    # The option text has always called zram and zswap "mutually exclusive",
    # but that was enforced only by not CONFIGURING both. On a kernel built
    # with CONFIG_ZSWAP_DEFAULT_ON=y, zswap is armed before userspace exists,
    # so mode="zram" produced exactly the forbidden combination -- and with
    # zram as the only swap device, zswap's writeback target is RAM itself.
    (check "mode-zram/disables-zswap-on-cmdline" (lib.elem "zswap.enabled=0" cfg-4G.boot.kernelParams)
      "kernelParams: ${builtins.toJSON cfg-4G.boot.kernelParams}"
    )

    (check "mode-zram/runtime-disable-unit-exists" (
      cfg-4G.systemd.services ? "nixram-zswap-disable"
    ) "services: ${builtins.toJSON (builtins.attrNames cfg-4G.systemd.services)}")

    (check "mode-zram/runtime-disable-uses-only-shell-builtins"
      # No cat/awk/sed: a unit's PATH does not include coreutils for free.
      (
        !(lib.any (b: lib.hasInfix b cfg-4G.systemd.services."nixram-zswap-disable".script) [
          "cat "
          "awk "
          "sed "
          "grep "
        ])
      )
      "script: ${cfg-4G.systemd.services."nixram-zswap-disable".script}"
    )

    (check "mode-zram/runtime-disable-tolerates-absent-sysfs" (lib.hasInfix "CONFIG_ZSWAP=n"
      cfg-4G.systemd.services."nixram-zswap-disable".script
    ) "script: ${cfg-4G.systemd.services."nixram-zswap-disable".script}")

    # ORDERING-CYCLE GUARD (2026-07-29 incident). Ordering this unit before
    # systemd-zram-setup@zram0.service places it in the EARLY BOOT chain, but a
    # service's default dependencies also add an implicit After=basic.target --
    # and basic.target comes after sysinit.target, which that same chain feeds.
    # The result is a cycle, and systemd resolves cycles by DELETING a job of its
    # choosing. On a real host it deleted suid-sgid-wrappers.service: /run/wrappers
    # was never populated, PAM's unix_chkpwd helper did not exist, and every
    # authentication path failed at once -- ssh AND console. The machine booted
    # fine and served k3s and NFS while being impossible to log into, and nothing
    # in the failure named nixram. Never let this default come back.
    (check "mode-zram/runtime-disable-breaks-default-deps"
      ((cfg-4G.systemd.services."nixram-zswap-disable".unitConfig.DefaultDependencies or true) == false)
      "unitConfig: ${builtins.toJSON (cfg-4G.systemd.services."nixram-zswap-disable".unitConfig or { })}"
    )

    # DefaultDependencies=false also drops the implicit shutdown ordering, which
    # must then be supplied by hand or the unit is not stopped cleanly.
    (check "mode-zram/runtime-disable-keeps-shutdown-ordering"
      (
        lib.elem "shutdown.target" (cfg-4G.systemd.services."nixram-zswap-disable".before or [ ])
        && lib.elem "shutdown.target" (cfg-4G.systemd.services."nixram-zswap-disable".conflicts or [ ])
      )
      "before: ${
        builtins.toJSON (cfg-4G.systemd.services."nixram-zswap-disable".before or [ ])
      } conflicts: ${builtins.toJSON (cfg-4G.systemd.services."nixram-zswap-disable".conflicts or [ ])}"
    )

    # The unit must still be pulled in by a normal target so it ALSO runs at
    # `switch` time on an already-booted host -- the gap it exists to close.
    # Fixing the cycle by making it wantedBy the zram-setup unit instead would
    # fix boot and silently lose that.
    (check "mode-zram/runtime-disable-still-runs-at-switch" (lib.elem "multi-user.target" (
      cfg-4G.systemd.services."nixram-zswap-disable".wantedBy or [ ]
    )) "wantedBy: ${builtins.toJSON (cfg-4G.systemd.services."nixram-zswap-disable".wantedBy or [ ])}")

    (check "mode-zram/activation-lifts-stale-resident-cap"
      (lib.hasInfix "printf '0' > \"$dev/mem_limit\"" cfg-4G.system.activationScripts.nixramZramUnlimit.text)
      "activation: ${cfg-4G.system.activationScripts.nixramZramUnlimit.text}"
    )

    # nixpkgs deliberately keeps this generated template alive across a
    # switch: restarting it performs swapoff -> reset -> setup -> swapon.
    # The in-place mem_limit repair depends on that safety contract.
    (check "mode-zram/generated-setup-never-restarts-on-switch" (
      (cfg-4G.systemd.services."systemd-zram-setup@".restartIfChanged or true) == false
    ) "systemd-zram-setup@.restartIfChanged must remain false")

    # mode="none" must NOT touch zswap either way -- it means "no swap-medium
    # opinion", and two real hosts run mode="none" precisely to adopt
    # only the oomd layer. Silently disabling their zswap would be a
    # surprise change well outside what they opted into.
    (check "mode-none/does-not-touch-zswap" (
      !(lib.any (p: lib.hasPrefix "zswap." p) cfg-mode-none.boot.kernelParams)
      && !(cfg-mode-none.systemd.services ? "nixram-zswap-disable")
    ) "kernelParams: ${builtins.toJSON cfg-mode-none.boot.kernelParams}")

    (check "mode-zswap/does-not-disable-itself" (
      !(lib.elem "zswap.enabled=0" cfg-mode-zswap.boot.kernelParams)
      && !(cfg-mode-zswap.systemd.services ? "nixram-zswap-disable")
    ) "kernelParams: ${builtins.toJSON cfg-mode-zswap.boot.kernelParams}")

    # --- mode-zswap ------------------------------------------------------
    # Values here match the reference laptop's real production deployment, not the
    # untested upstream/Pop!_OS defaults -- rationale.md [5], [10].
    (check "mode-zswap/kernel-params" (lib.all (p: lib.elem p cfg-mode-zswap.boot.kernelParams) [
      "zswap.enabled=1"
      "zswap.compressor=zstd"
      "zswap.zpool=zsmalloc"
      "zswap.max_pool_percent=30"
      "zswap.accept_threshold_percent=90"
      "zswap.shrinker_enabled=1"
    ]) "kernelParams: ${builtins.toJSON cfg-mode-zswap.boot.kernelParams}")

    (check "mode-zswap/sysctl-swappiness" (
      cfg-mode-zswap.boot.kernel.sysctl."vm.swappiness" == 25
    ) "got: ${builtins.toJSON (cfg-mode-zswap.boot.kernel.sysctl."vm.swappiness" or null)}")

    (check "mode-zswap/sysctl-page-cluster" (
      cfg-mode-zswap.boot.kernel.sysctl."vm.page-cluster" == 2
    ) "got: ${builtins.toJSON (cfg-mode-zswap.boot.kernel.sysctl."vm.page-cluster" or null)}")

    (check "mode-zswap/sysctl-watermark-scale-factor" (
      cfg-mode-zswap.boot.kernel.sysctl."vm.watermark_scale_factor" == 50
    ) "got: ${builtins.toJSON (cfg-mode-zswap.boot.kernel.sysctl."vm.watermark_scale_factor" or null)}")

    (check "mode-zswap/sysctl-vfs-cache-pressure" (
      cfg-mode-zswap.boot.kernel.sysctl."vm.vfs_cache_pressure" == 80
    ) "got: ${builtins.toJSON (cfg-mode-zswap.boot.kernel.sysctl."vm.vfs_cache_pressure" or null)}")

    (check "mode-zswap/sysctl-overcommit-memory" (
      cfg-mode-zswap.boot.kernel.sysctl."vm.overcommit_memory" == 1
    ) "got: ${builtins.toJSON (cfg-mode-zswap.boot.kernel.sysctl."vm.overcommit_memory" or null)}")

    (check "mode-zswap/no-admin-reserve-kbytes"
      (!(cfg-mode-zswap.boot.kernel.sysctl ? "vm.admin_reserve_kbytes"))
      "vm.admin_reserve_kbytes unexpectedly present: ${
        builtins.toJSON (cfg-mode-zswap.boot.kernel.sysctl."vm.admin_reserve_kbytes" or null)
      }"
    )

    (check "mode-zswap/no-user-reserve-kbytes"
      (!(cfg-mode-zswap.boot.kernel.sysctl ? "vm.user_reserve_kbytes"))
      "vm.user_reserve_kbytes unexpectedly present: ${
        builtins.toJSON (cfg-mode-zswap.boot.kernel.sysctl."vm.user_reserve_kbytes" or null)
      }"
    )

    (check "mode-zswap/oomd-pressure-duration"
      (cfg-mode-zswap.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureDurationSec == "3s")
      "got: ${
        builtins.toJSON (
          cfg-mode-zswap.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureDurationSec or null
        )
      }"
    )

    (check "mode-zswap/oomd-pressure-limit-unchanged"
      (cfg-mode-zswap.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit == "60%")
      "got: ${
        builtins.toJSON (
          cfg-mode-zswap.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit or null
        )
      }"
    )

    (check "mode-zswap/no-zram0" (!(cfg-mode-zswap.services.zram-generator.settings ? "zram0"))
      "settings keys: ${builtins.toJSON (builtins.attrNames cfg-mode-zswap.services.zram-generator.settings)}"
    )

    # --- level-unset-assertion -----------------------------------------
    (check "level-unset-assertion/assertion-present"
      (lib.any (
        a: a.assertion == false && lib.hasInfix "detect-level" a.message
      ) cfg-level-unset.assertions)
      "assertions: ${
        builtins.toJSON (map (a: { inherit (a) assertion message; }) cfg-level-unset.assertions)
      }"
    )

    # A populated `assertions` list on its own proves nothing -- NixOS's
    # real enforcement runs when `system.build.toplevel` is forced, not on
    # a bare read of `config.assertions` (a passive list). This proves the
    # documented "hard evaluation error" contract by actually forcing that
    # path, the same way a real `nixos-rebuild`/`nix build .#nixosConfigurations.<host>`
    # would.
    (check "level-unset-assertion/toplevel-build-actually-fails" (evalFailsBuild {
      nixram.level = null;
    }) "expected forcing system.build.toplevel to fail for level=null, but it succeeded")

    # --- assertions: cross-field consistency ---------------------------------
    (check "recompression-timer-requires-algorithm/eval-fails"
      (evalFailsBuild {
        nixram.level = "256M";
        nixram.zram.recompressionTimer.enable = true;
      })
      "expected forcing system.build.toplevel to fail (256M has recompressionAlgorithm=null) but it succeeded"
    )

    (check "zram-override-wrong-mode/eval-fails"
      (evalFailsBuild {
        nixram.level = "16G";
        nixram.mode = "zswap";
        swapDevices = [ { device = "/dev/disk/by-label/swap"; } ];
        nixram.zram.diskSizeOverride = "ram / 4";
      })
      "expected forcing system.build.toplevel to fail (zram override set while mode=zswap) but it succeeded"
    )

    (check "zram-resident-limit/eval-refuses-nonzero-cap" (evalFailsBuild {
      nixram.level = "4G";
      services.zram-generator.settings.zram0.zram-resident-limit = "ram / 8";
    }) "expected forcing system.build.toplevel to fail for a nonzero zram mem_limit, but it succeeded")

    (check "zram-resident-limit/explicit-zero-is-safe" (
      !evalFailsBuild {
        nixram.level = "4G";
        services.zram-generator.settings.zram0.zram-resident-limit = "0";
      }
    ) "an explicit unlimited mem_limit should remain valid")

    # --- reserved-name collisions ----------------------------------------
    # A `sacrificialSlices` name colliding with a reserved slice name is a hard eval-time
    # failure: a plain `//` merge in modules/oomd.nix would otherwise silently discard the
    # operator's whole config for that slice, with no error at all.
    (check "sacrificial-slice-reserved-name-dash/eval-fails"
      (evalFailsBuild {
        nixram.level = "4G";
        nixram.oomd.sacrificialSlices."-" = {
          memoryHigh = "1G";
          memoryMax = "2G";
        };
      })
      "expected forcing system.build.toplevel to fail (sacrificialSlices named \"-\" collides with the root slice) but it succeeded"
    )

    (check "sacrificial-slice-reserved-name-user/eval-fails"
      (evalFailsBuild {
        nixram.level = "4G";
        nixram.oomd.sacrificialSlices."user" = {
          memoryHigh = "1G";
          memoryMax = "2G";
        };
      })
      "expected forcing system.build.toplevel to fail (sacrificialSlices named \"user\" collides with the user slice) but it succeeded"
    )

    (check "sacrificial-slice-reserved-name-user-slice-suffix/eval-fails"
      (evalFailsBuild {
        nixram.level = "4G";
        nixram.oomd.sacrificialSlices."user.slice" = {
          memoryHigh = "1G";
          memoryMax = "2G";
        };
      })
      "expected forcing system.build.toplevel to fail (sacrificialSlices named \"user.slice\" normalizes to the reserved \"user\" key) but it succeeded"
    )

    (check "oomd-unit-reserved-name-diagnostics/eval-fails"
      (evalFailsBuild {
        nixram.level = "4G";
        nixram.oomd.units."nixram-pressure-diagnostics" = {
          memoryMax = "200M";
        };
      })
      "expected forcing system.build.toplevel to fail (oomd.units named \"nixram-pressure-diagnostics\" collides with nixram's own diagnostics service) but it succeeded"
    )

    # --- mode-none -------------------------------------------------------
    (check "mode-none/no-zram0" (!(cfg-mode-none.services.zram-generator.settings ? "zram0"))
      "settings keys: ${builtins.toJSON (builtins.attrNames cfg-mode-none.services.zram-generator.settings)}"
    )

    (check "mode-none/no-swappiness" (!(cfg-mode-none.boot.kernel.sysctl ? "vm.swappiness"))
      "got: ${builtins.toJSON (cfg-mode-none.boot.kernel.sysctl."vm.swappiness" or null)}"
    )

    (check "mode-none/no-page-cluster" (
      !(cfg-mode-none.boot.kernel.sysctl ? "vm.page-cluster")
    ) "got: ${builtins.toJSON (cfg-mode-none.boot.kernel.sysctl."vm.page-cluster" or null)}")

    (check "mode-none/watermark-scale-factor-still-present" (
      cfg-mode-none.boot.kernel.sysctl."vm.watermark_scale_factor" == 100
    ) "got: ${builtins.toJSON (cfg-mode-none.boot.kernel.sysctl."vm.watermark_scale_factor" or null)}")

    (check "mode-none/oomd-still-enabled" (
      cfg-mode-none.systemd.oomd.enable == true
    ) "got: ${builtins.toJSON cfg-mode-none.systemd.oomd.enable}")

    # --- override-wins -----------------------------------------------------
    (check "override-wins/disk-size-override" (
      cfg-override.services.zram-generator.settings.zram0.zram-size == "ram / 4"
    ) "got: ${builtins.toJSON cfg-override.services.zram-generator.settings.zram0.zram-size}")

    (check "override-wins/user-slice-plain-override-no-mkforce-needed" (
      cfg-override-user-slice.systemd.slices."user".sliceConfig == { }
    ) "got: ${builtins.toJSON cfg-override-user-slice.systemd.slices."user".sliceConfig}")

    (check "override-wins/root-slice-keeps-nixram-default-when-only-user-overridden"
      (cfg-override-user-slice.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit == "60%")
      "got: ${
        builtins.toJSON (
          cfg-override-user-slice.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit or null
        )
      }"
    )

    (check "override-wins/wholesale-disarm-raises-no-collapse-warning" (
      cfg-override-user-slice.warnings == [ ]
    ) "got: ${builtins.toJSON cfg-override-user-slice.warnings}")

    (check "nested-slice-field-collapse/other-psi-fields-silently-dropped" (
      cfg-nested-slice-field-collapse.systemd.slices."-".sliceConfig == {
        ManagedOOMMemoryPressureLimit = "80%";
      }
    ) "got: ${builtins.toJSON cfg-nested-slice-field-collapse.systemd.slices."-".sliceConfig}")

    (check "nested-slice-field-collapse/is-no-longer-silent" (
      let
        w = cfg-nested-slice-field-collapse.warnings;
      in
      builtins.length w == 1
      && lib.hasInfix "ManagedOOMMemoryPressure" (builtins.head w)
      && lib.hasInfix "ManagedOOMMemoryPressureDurationSec" (builtins.head w)
    ) "got: ${builtins.toJSON cfg-nested-slice-field-collapse.warnings}")

    (check "override-wins/priority-override"
      (cfg-override-priority.services.zram-generator.settings.zram0.swap-priority == 50)
      "got: ${builtins.toJSON cfg-override-priority.services.zram-generator.settings.zram0.swap-priority}"
    )

    (check "override-wins/recompression-algorithm-override"
      (
        cfg-override-recompression-algorithm.services.zram-generator.settings.zram0.compression-algorithm
        == "lz4 lzo (type=idle)"
      )
      "got: ${builtins.toJSON cfg-override-recompression-algorithm.services.zram-generator.settings.zram0.compression-algorithm}"
    )

    (check "override-wins/compression-algorithm-override"
      (
        cfg-override-compression-algorithm.services.zram-generator.settings.zram0.compression-algorithm
        == "lzo-rle zstd (type=idle)"
      )
      "got: ${builtins.toJSON cfg-override-compression-algorithm.services.zram-generator.settings.zram0.compression-algorithm}"
    )

    (check "override-wins/zswap-accept-threshold-percent"
      (lib.elem "zswap.accept_threshold_percent=70" cfg-override-zswap.boot.kernelParams)
      "kernelParams: ${builtins.toJSON cfg-override-zswap.boot.kernelParams}"
    )

    (check "override-wins/zswap-shrinker-disabled" (
      !(lib.any (p: lib.hasPrefix "zswap.shrinker_enabled" p) cfg-override-zswap.boot.kernelParams)
    ) "kernelParams: ${builtins.toJSON cfg-override-zswap.boot.kernelParams}")

    (check "override-wins/zswap-disk-medium-hdd-no-page-cluster" (
      !(cfg-override-zswap.boot.kernel.sysctl ? "vm.page-cluster")
    ) "got: ${builtins.toJSON (cfg-override-zswap.boot.kernel.sysctl."vm.page-cluster" or null)}")

    (check "override-wins/oomd-protected-units-override"
      (cfg-override-oomd.systemd.services."nixram-test-example".serviceConfig.OOMScoreAdjust == -900)
      "got: ${
        builtins.toJSON (
          cfg-override-oomd.systemd.services."nixram-test-example".serviceConfig.OOMScoreAdjust or null
        )
      }"
    )

    (check "override-wins/oomd-min-free-kbytes-override" (
      cfg-override-oomd.boot.kernel.sysctl."vm.min_free_kbytes" == 65536
    ) "got: ${builtins.toJSON (cfg-override-oomd.boot.kernel.sysctl."vm.min_free_kbytes" or null)}")

    (check "override-wins/oomd-pressure-diagnostics-enable-override" (
      cfg-override-oomd.systemd.timers ? "nixram-pressure-diagnostics"
    ) "systemd.timers keys: ${builtins.toJSON (builtins.attrNames cfg-override-oomd.systemd.timers)}")

    # --- oomd-ladder (the full per-unit memory ladder + restart resilience) --
    (check "oomd-ladder/unit-memory-min"
      (cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.MemoryMin == "24M")
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.MemoryMin or null
        )
      }"
    )

    (check "oomd-ladder/unit-memory-max"
      (cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.MemoryMax == "150M")
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.MemoryMax or null
        )
      }"
    )

    (check "oomd-ladder/unit-memory-low"
      (cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.MemoryLow == "40M")
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.MemoryLow or null
        )
      }"
    )

    (check "oomd-ladder/unit-memory-high"
      (cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.MemoryHigh == "80M")
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.MemoryHigh or null
        )
      }"
    )

    (check "oomd-ladder/unit-oom-score-adjust-override"
      (
        cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.OOMScoreAdjust == -700
      )
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.OOMScoreAdjust or null
        )
      }"
    )

    (check "oomd-ladder/unit-managed-oom-preference-override"
      (
        cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.ManagedOOMPreference
        == "avoid"
      )
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.ManagedOOMPreference
            or null
        )
      }"
    )

    (check "oomd-ladder/unit-restart-sec"
      (cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.RestartSec == "2s")
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".serviceConfig.RestartSec or null
        )
      }"
    )

    (check "oomd-ladder/unit-start-limit-burst"
      (cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".unitConfig.StartLimitBurst == 20)
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".unitConfig.StartLimitBurst or null
        )
      }"
    )

    (check "oomd-ladder/unit-start-limit-interval-sec"
      (
        cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".unitConfig.StartLimitIntervalSec
        == "5min"
      )
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.services."nixram-test-ladder".unitConfig.StartLimitIntervalSec
            or null
        )
      }"
    )

    # --- oomd-ladder/restart-sec-force ------------------------------------
    (check "oomd-ladder/restart-sec-force-wins-over-a-plain-competing-value"
      (
        cfg-override-oomd-restart-force.systemd.services."nixram-test-force".serviceConfig.RestartSec
        == "2s"
      )
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-restart-force.systemd.services."nixram-test-force".serviceConfig.RestartSec
            or null
        )
      } -- restartSecForce must beat a plain-priority competing RestartSec, exactly the fight restartSec's own mkDefault always loses"
    )

    (check "oomd-ladder/restart-sec-force-still-pairs-start-limit-burst"
      (
        cfg-override-oomd-restart-force.systemd.services."nixram-test-force".unitConfig.StartLimitBurst
        == 20
      )
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-restart-force.systemd.services."nixram-test-force".unitConfig.StartLimitBurst
            or null
        )
      }"
    )

    (check "oomd-ladder/sacrificial-slice-memory-max"
      (cfg-override-oomd-ladder.systemd.slices."nixram-test-sacrifice".sliceConfig.MemoryMax == "320M")
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.slices."nixram-test-sacrifice".sliceConfig.MemoryMax or null
        )
      }"
    )

    (check "oomd-ladder/sacrificial-slice-memory-high"
      (cfg-override-oomd-ladder.systemd.slices."nixram-test-sacrifice".sliceConfig.MemoryHigh == "256M")
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.slices."nixram-test-sacrifice".sliceConfig.MemoryHigh or null
        )
      }"
    )

    (check "oomd-ladder/sacrificial-slice-pressure-limit"
      (
        cfg-override-oomd-ladder.systemd.slices."nixram-test-sacrifice".sliceConfig.ManagedOOMMemoryPressureLimit
        == "60%"
      )
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.slices."nixram-test-sacrifice".sliceConfig.ManagedOOMMemoryPressureLimit
            or null
        )
      }"
    )

    (check "oomd-ladder/sacrificial-slice-no-kill-priority-weighting"
      (!(cfg-override-oomd-ladder.systemd.slices."nixram-test-sacrifice".sliceConfig ? "OOMScoreAdjust"))
      "got: ${
        builtins.toJSON cfg-override-oomd-ladder.systemd.slices."nixram-test-sacrifice".sliceConfig
      }"
    )

    (check "oomd-ladder/root-slice-unaffected-by-sacrificial-slice"
      (cfg-override-oomd-ladder.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit == "60%")
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureLimit or null
        )
      }"
    )

    # The check above alone can't actually discriminate "root slice kept its
    # own pressureSliceConfig" from "root slice got clobbered by a same-named
    # sacrificial slice" -- both this ladder fixture's sacrificial slice AND
    # every level hardcode pressureLimitPercent=60, so both possible outcomes
    # read "60%". ManagedOOMMemoryPressureDurationSec is a field
    # sacrificialSliceEntry NEVER sets at all, so its presence (and value)
    # actually distinguishes the two: a merge collision would make it vanish.
    (check "oomd-ladder/root-slice-keeps-its-own-duration-field"
      (
        cfg-override-oomd-ladder.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureDurationSec == "30s"
      )
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-ladder.systemd.slices."-".sliceConfig.ManagedOOMMemoryPressureDurationSec or null
        )
      }"
    )

    (check "oomd-ladder/swap-used-limit-off-by-default" (
      !(cfg-4G.systemd.oomd.settings.OOM or { } ? "SwapUsedLimit")
    ) "got: ${builtins.toJSON (cfg-4G.systemd.oomd.settings.OOM.SwapUsedLimit or null)}")

    (check "oomd-ladder/swap-used-limit-opt-in"
      (cfg-override-oomd-ladder.systemd.oomd.settings.OOM.SwapUsedLimit == "90%")
      "got: ${builtins.toJSON (cfg-override-oomd-ladder.systemd.oomd.settings.OOM.SwapUsedLimit or null)}"
    )

    # --- oomd-unit-all-null (fully-degenerate case) -------------------------
    (check "oomd-unit-all-null/empty-service-config"
      (cfg-override-oomd-all-null.systemd.services."nixram-test-all-null".serviceConfig == { })
      "got: ${
        builtins.toJSON cfg-override-oomd-all-null.systemd.services."nixram-test-all-null".serviceConfig
      }"
    )

    (check "oomd-unit-all-null/no-start-limit-config"
      (
        !(cfg-override-oomd-all-null.systemd.services."nixram-test-all-null".unitConfig ? "StartLimitBurst")
      )
      "got: ${
        builtins.toJSON (
          cfg-override-oomd-all-null.systemd.services."nixram-test-all-null".unitConfig or null
        )
      }"
    )

    # --- oomd-disabled-with-ladder-unit --------------------------------------
    (check "oomd-disabled/ladder-fields-still-unconditional-memory-min"
      (
        cfg-oomd-disabled-with-ladder-unit.systemd.services."nixram-test-disabled-ladder".serviceConfig.MemoryMin
        == "24M"
      )
      "got: ${
        builtins.toJSON (
          cfg-oomd-disabled-with-ladder-unit.systemd.services."nixram-test-disabled-ladder".serviceConfig.MemoryMin
            or null
        )
      }"
    )

    (check "oomd-disabled/ladder-fields-still-unconditional-restart-sec"
      (
        cfg-oomd-disabled-with-ladder-unit.systemd.services."nixram-test-disabled-ladder".serviceConfig.RestartSec
        == "2s"
      )
      "got: ${
        builtins.toJSON (
          cfg-oomd-disabled-with-ladder-unit.systemd.services."nixram-test-disabled-ladder".serviceConfig.RestartSec
            or null
        )
      }"
    )

    (check "oomd-disabled/ladder-fields-still-unconditional-start-limit"
      (
        cfg-oomd-disabled-with-ladder-unit.systemd.services."nixram-test-disabled-ladder".unitConfig.StartLimitIntervalSec
        == "5min"
      )
      "got: ${
        builtins.toJSON (
          cfg-oomd-disabled-with-ladder-unit.systemd.services."nixram-test-disabled-ladder".unitConfig.StartLimitIntervalSec
            or null
        )
      }"
    )

    (check "oomd-disabled/root-slice-not-armed" (
      cfg-oomd-disabled-with-ladder-unit.systemd.slices."-".sliceConfig == { }
    ) "got: ${builtins.toJSON cfg-oomd-disabled-with-ladder-unit.systemd.slices."-".sliceConfig}")

    # --- zram-drift: the checker's own dependencies --------------------------
    # The drift unit declares no `path`, so it gets systemd's default: coreutils, findutils,
    # gnugrep, gnused, systemd, util-linux -- and NOT gawk. A version of this script parsed
    # mm_stat and the declared algorithm with `awk`; on a real host both calls died with
    # "awk: command not found", the parsed values came back empty, and the unit reported
    # RESIDENT LIMIT NOT APPLIED and ALGORITHM MISMATCH against a device that matched the
    # declaration to the byte.
    #
    # This is the failure mode a checker must never have: unable to run, yet indistinguishable
    # from having run and found drift. A false positive can push an operator toward swapping off a
    # live device and cause a memory-pressure incident. Hence a test on the
    # rendered text, not just on behaviour.
    #
    # A blunt substring test on purpose: it cannot tell a call from a comment, so the rendered
    # script may not so much as MENTION the tool. That is the useful strictness here -- the
    # alternative is a pattern that tries to recognise invocations and quietly stops matching the
    # day someone writes `| awk ...` in a shape it did not anticipate. The history belongs in the
    # Nix-level comments (which do not render into the script), not in the script's own text.
    (check "zram-drift/script-calls-no-awk" (
      !(lib.hasInfix "awk" cfg-drift.systemd.services.nixram-zram-drift.script)
    ) "the rendered drift script still references awk, which is absent from the unit's PATH")

    # The declared primary algorithm is a build-time constant. It belongs in the script already
    # resolved -- recomputing it at runtime is what put a text-processing tool on this path.
    (check "zram-drift/primary-algorithm-resolved-at-eval"
      (lib.hasInfix "want=${lib.escapeShellArg (lib.head (lib.splitString "(" (lib.head (lib.splitString " " cfg-drift.services.zram-generator.settings.zram0.compression-algorithm))))}" cfg-drift.systemd.services.nixram-zram-drift.script)
      "declared: ${builtins.toJSON cfg-drift.services.zram-generator.settings.zram0.compression-algorithm}"
    )

    # `$(cat ...)` on recomp_algorithm warns "ignored null byte in input" every run: the kernel
    # NUL-pads the attribute. Reading the first line with a builtin is silent.
    (check "zram-drift/recomp-algorithm-read-without-command-substitution"
      (!(lib.hasInfix "recomp=$(cat" cfg-drift.systemd.services.nixram-zram-drift.script))
      "recomp_algorithm is still read via command substitution, which warns on the kernel's NUL padding"
    )

    # Any nonzero resident limit is an artificial block-write failure boundary.
    # The runtime checker must name and safely remove stale state from the old generation.
    (check "zram-drift/nonzero-resident-limit-is-repaired"
      (lib.hasInfix "UNSAFE RESIDENT LIMIT APPLIED" cfg-drift.systemd.services.nixram-zram-drift.script)
      "the drift checker does not detect a nonzero resident limit"
    )

    (check "zram-drift/repair-writes-unlimited"
      (lib.hasInfix "printf '0' > \"$dev/mem_limit\"" cfg-drift.systemd.services.nixram-zram-drift.script)
      "the drift checker does not lift stale mem_limit in place"
    )

    # Never hand an operator a copy-paste swapoff command in the failure path. On the small hosts
    # this module exists to protect, paging the active device back into RAM can itself trigger OOM.
    (check "zram-drift/no-unsafe-swapoff-recipe" (
      !(lib.hasInfix "swapoff /dev/" cfg-drift.systemd.services.nixram-zram-drift.script)
    ) "the drift checker still prints an unsafe one-line swapoff recipe")

    # ── lean-activation: activation-time tenant shedding, independent of level/mode ──────────
    (check "lean-activation/default-renders-no-script"
      (!(cfg-lean-default.system.activationScripts ? nixramLeanActivation))
      "nixram.leanActivation.units defaults to [ ], which must render NO activationScripts entry at all -- an unconditional no-op mechanism is not opt-in"
    )

    (check "lean-activation/units-rendered-in-loop"
      (lib.hasInfix "for tenant in podman-bulwark.service; do" cfg-lean-units.system.activationScripts.nixramLeanActivation.text)
      "the stated unit (with .service appended) is missing from the rendered shed loop"
    )

    (check "lean-activation/existence-guard-present"
      (lib.hasInfix ''systemctl cat "$tenant"'' cfg-lean-units.system.activationScripts.nixramLeanActivation.text)
      "the rendered script is missing the per-tenant existence guard -- a host that shares this list without carrying every named unit would fail a detached restart of a unit that was never loaded"
    )

    (check "lean-activation/real-swap-only-guard-present"
      (
        lib.hasInfix "/run/current-system" cfg-lean-units.system.activationScripts.nixramLeanActivation.text
        && lib.hasInfix "/nix/var/nix/profiles/system" cfg-lean-units.system.activationScripts.nixramLeanActivation.text
      )
      "the rendered script is missing the real-closure-swap guard -- without it a plain reload/boot would bounce the shed units"
    )

    (check "lean-activation/default-settle-seconds-60"
      (lib.hasInfix "--on-active=60s" cfg-lean-units.system.activationScripts.nixramLeanActivation.text)
      "settleSeconds defaults to 60 but the rendered restart timer does not say --on-active=60s"
    )

    (check "lean-activation/settle-seconds-overridable" (
      lib.hasInfix "--on-active=30s" cfg-lean-settle.system.activationScripts.nixramLeanActivation.text
      && !(lib.hasInfix "--on-active=60s" cfg-lean-settle.system.activationScripts.nixramLeanActivation.text)
    ) "settleSeconds = 30 must fully replace the default 60s timer, not add alongside it")

    (check "lean-activation/multiple-units-independent"
      (lib.hasInfix "for tenant in a.service b.service; do" cfg-lean-settle.system.activationScripts.nixramLeanActivation.text)
      "both stated units (a, b) must appear in the rendered loop, in the stated order"
    )

    # --- tmp ---------------------------------------------------------------
    (check "tmp/default-cleanup-rules"
      (
        lib.elem "q /tmp 1777 root root 10d" cfg-tmp-default.systemd.tmpfiles.rules
        && lib.elem "q /var/tmp 1777 root root 30d" cfg-tmp-default.systemd.tmpfiles.rules
      )
      "rules: ${builtins.toJSON cfg-tmp-default.systemd.tmpfiles.rules}"
    )

    (check "tmp/display-socket-dirs-excluded"
      (lib.all (p: lib.elem "x ${p}" cfg-tmp-default.systemd.tmpfiles.rules) [
        "/tmp/.X11-unix"
        "/tmp/.ICE-unix"
        "/tmp/.XIM-unix"
        "/tmp/.font-unix"
        "/tmp/.Test-unix"
      ])
      "rules: ${builtins.toJSON cfg-tmp-default.systemd.tmpfiles.rules}"
    )

    (check "tmp/custom-ages-rendered"
      (
        lib.elem "q /tmp 1777 root root 2d" cfg-tmp-custom-ages.systemd.tmpfiles.rules
        && lib.elem "q /var/tmp 1777 root root 7d" cfg-tmp-custom-ages.systemd.tmpfiles.rules
      )
      "rules: ${builtins.toJSON cfg-tmp-custom-ages.systemd.tmpfiles.rules}"
    )

    (check "tmp/cleanup-can-be-disabled"
      (!(lib.any (r: lib.hasPrefix "q /tmp " r) cfg-tmp-cleanup-off.systemd.tmpfiles.rules))
      "rules: ${builtins.toJSON cfg-tmp-cleanup-off.systemd.tmpfiles.rules}"
    )

    (check "tmp/default-tmpfs-still-ram"
      (cfg-tmp-default.boot.tmp.useTmpfs && cfg-tmp-default.boot.tmp.tmpfsSize == "30%")
      "useTmpfs=${builtins.toJSON cfg-tmp-default.boot.tmp.useTmpfs} size=${builtins.toJSON cfg-tmp-default.boot.tmp.tmpfsSize}"
    )

    (check "tmp/disk-root-disables-tmpfs"
      (
        cfg-tmp-disk-root.boot.tmp.useTmpfs == false
        && !(cfg-tmp-disk-root.fileSystems ? "/tmp")
      )
      "useTmpfs=${builtins.toJSON cfg-tmp-disk-root.boot.tmp.useTmpfs} fileSystems=/tmp=${builtins.toJSON (cfg-tmp-disk-root.fileSystems."/tmp" or null)}"
    )

    (check "tmp/disk-dataset-mount-unit"
      (
        let
          m = lib.findFirst (x: x.where == "/tmp") null cfg-tmp-disk-dataset.systemd.mounts;
        in
        cfg-tmp-disk-dataset.boot.tmp.useTmpfs == false
        && m != null
        && m.what == "solid/system/tmp"
        && m.type == "zfs"
        && lib.elem "local-fs.target" m.wantedBy
        && m.unitConfig.After == "zfs-mount.service"
        && !(cfg-tmp-disk-dataset.fileSystems ? "/tmp")
      )
      "mounts: ${builtins.toJSON cfg-tmp-disk-dataset.systemd.mounts}"
    )
  ]
  ++ levelMatrixChecks
  ++ thpChecks;

  failed = builtins.filter (r: !r.ok) results;

  report = lib.concatMapStringsSep "\n" (r: "  - ${r.name}: ${r.detail}") failed;

in
if failed != [ ] then
  throw ''
    nixram eval-tests FAILED (${toString (builtins.length failed)}/${toString (builtins.length results)}):
    ${report}
  ''
else
  {
    # Constructing this derivation depends on `passedCount`, which forces
    # `results` (and therefore every `check` assertion above) even if
    # nothing else in `nix flake check` ever reads the attribute -- so the
    # tests really do run, not just get defined.
    eval-tests =
      pkgs.runCommand "nixram-eval-tests" { passedCount = toString (builtins.length results); }
        ''
          echo "all $passedCount nixram eval tests passed"
          touch $out
        '';

    # A REAL runtime test (ephemeral QEMU, nothing persists) -- eval-tests
    # above only confirm config RENDERING; this is the one exercising actual
    # kernel/systemd behavior. See checks/swappiness-relief-vm-test.nix.
    swappiness-relief-vm-test = import ./swappiness-relief-vm-test.nix {
      inherit pkgs nixpkgs nixramModule;
    };

    # Live zram/mm_stat and generation-switch coverage for the no-cap contract.
    zram-drift-vm-test = import ./zram-drift-vm-test.nix {
      inherit pkgs nixramModule;
    };

    # Eval-time tests for the system-manager (non-NixOS) backend -- same
    # rendering-only scope as eval-tests above, via system-manager's own real
    # `lib.makeSystemConfig`. See system-manager/default.nix.
    system-manager-eval-tests = import ./system-manager-eval-tests.nix {
      inherit pkgs systemManagerModule systemManagerLib;
    };

    user-memory-eval-tests = import ./user-memory-eval-tests.nix {
      inherit pkgs nixpkgs homeModule;
    };
  }
