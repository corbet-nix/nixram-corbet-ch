# nixram

`nixram` is a flake module family for host-memory policy. From one declared
RAM level it derives zram or zswap settings, `systemd-oomd` PSI thresholds,
the `vm.*` sysctl layer, transparent-hugepage policy, `/tmp` placement and
age-based cleanup, and an optional activation-time tenant-shedding step.
The same level table drives three module outputs: a NixOS module, a
system-manager module for non-NixOS hosts, and a Home Manager module for
per-user working sets.

The design treats zram's `disksize` as a logical capacity ceiling that does
not preallocate RAM, and keeps the kernel's `mem_limit` at zero so block
writes are never rejected with `ENOMEM` as a swap-pressure control.
`systemd-oomd` is armed on PSI stall time rather than on swap-used
percentage. Values in `levels.nix` carry sourced, directed, extrapolated,
or kernel-default tags; [docs/levels.md](docs/levels.md) presents the full
table and [docs/rationale.md](docs/rationale.md) carries the numbered
reasoning.

## Flake outputs

The flake exposes:

- `nixosModules.nixram` (also `nixosModules.default`)
- `systemManagerModules.nixram` (also `systemManagerModules.default`)
- `homeManagerModules.nixram` (also `homeManagerModules.default`)
- `apps.<system>.detect-level`
- `checks.<system>.eval-tests`, `checks.<system>.swappiness-relief-vm-test`,
  `checks.<system>.zram-drift-vm-test`,
  `checks.<system>.system-manager-eval-tests`, and
  `checks.<system>.user-memory-eval-tests`
- `formatter.<system>` (nixfmt-rfc-style)

`apps`, `checks`, and `formatter` are provided for `x86_64-linux` and
`aarch64-linux`. There are no `packages` or `lib` outputs.

## Family integration

The flake's inputs are `nixpkgs` (nixos-unstable) and `system-manager`
(numtide, with its nixpkgs input following this flake's). `system-manager`
is the only non-nixpkgs input. Among the `nix*` fleet, `nixnas` lists this
flake as an input. No other fleet repository is a flake input here; sibling
configuration is composed by the consuming host rather than declared inside
nixram.

## Quickstart

Add the flake and import the NixOS module:

```nix
{
  inputs.nixram.url = "git+https://git.corbet.ch/corbet-nix/nixram-corbet-ch.git?allRefs=1";

  # in your NixOS configuration:
  imports = [ inputs.nixram.nixosModules.nixram ];
  nixram = {
    enable = true;
    level = "4G";
  };
}
```

`nixram.level` has no default and is never detected at evaluation time. Pick
a level once on the target machine and commit the result:

```console
nix run git+https://git.corbet.ch/corbet-nix/nixram-corbet-ch.git?allRefs=1#detect-level
```

The command reads `/proc/meminfo` and prints the level anchor rounded up to
the next entry (capped at `128G`) plus a ready-to-paste
`nixram.level = "...";` line.

For a non-NixOS host using system-manager:

```nix
# in your system-manager configuration:
imports = [ inputs.nixram.systemManagerModules.nixram ];
nixram = {
  enable = true;
  level = "24G";
  mode = "zswap";
};
```

For per-user policies through Home Manager:

```nix
# in your Home Manager configuration:
imports = [ inputs.nixram.homeManagerModules.nixram ];
nixram.profileSync = {
  service.enable = true;
  browsers = [ "firefox" ];
};
```

## Options

Option names, types, and defaults below are taken from the module source.
"Level-dependent" means the default is read from `levels.nix` for the
selected level. Options whose default is `null` and whose value is computed
by the module when enabled are marked "computed".

### NixOS module (`nixosModules.nixram`)

Core and hardware facts:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.enable` | bool | `false` | Turn the NixOS module on. |
| `nixram.level` | null or enum of `256M`, `512M`, `1G`, `2G`, `4G`, `6G`, `8G`, `10G`, `12G`, `16G`, `24G`, `32G`, `64G`, `128G` | `null` | Select the RAM anchor that drives every level-derived value. Enabling without a level fails evaluation. |
| `nixram.mode` | enum `"zram"`, `"zswap"`, `"none"` | `"zram"` | Select the swap-medium layer. `zswap` requires at least one `swapDevices` entry. `zram` actively disables zswap on the kernel command line and at switch time. `none` has no swap-medium opinion. |
| `nixram.hardware.totalMiB` | null or positive int | `null` | Installed RAM in MiB, recorded as a fact. It is not used to compute any tuning value. |
| `nixram.hardware.levelBudgetMaxPercent` | null or positive int | `null` | Optional plausibility bound: fail if the selected level's anchor exceeds this percentage of `hardware.totalMiB`. Requires `hardware.totalMiB`; `null` disables the check. |
| `nixram.swappinessHint` | null or int 0-200 | `null`; computed | Computed `vm.swappiness` for the active zram level, exposed for a caller that renders its own sysctl layer. |
| `nixram.pageClusterHint` | null or int 0-31 | `null`; computed | Computed `vm.page-cluster` for a zram medium (`0`). |
| `nixram.vfsCachePressureHint` | null or unsigned int | `null`; computed | Computed `vm.vfs_cache_pressure`: `200` on the dire tiers (256M, 512M, 1G), `null` on reluctant tiers. |
| `nixram.minFreeKbytesOverride` | null or positive int | `null` | Escape hatch that sets `vm.min_free_kbytes`. No level sets it by default. |

zram:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.zram.diskSizeOverride` | null or string | `null` | Override the level's zram-generator `zram-size` expression. |
| `nixram.zram.priorityOverride` | null or int -1-32767 | `null` | Override the swap device priority (level default `100`). |
| `nixram.zram.recompressionAlgorithmOverride` | null or string | `null` | Override the idle-recompression algorithm. |
| `nixram.zram.compressionAlgorithmOverride` | null or string | `null` | Override the primary (write-path) compression algorithm. |
| `nixram.zram.legacyPercent` | null or int 1-100 | `null`; computed | Read-only percentage for nixpkgs' legacy `zramSwap.memoryPercent`: `40` at 512M and 1G, `null` elsewhere. |
| `nixram.zram.recompressionTimer.enable` | bool | Level-dependent: `false` at 256M, 512M, 1G; `true` from 2G | Ship the idle-page recompression timer. |
| `nixram.zram.recompressionTimer.onCalendar` | string | `"*:0/15"` | systemd calendar expression for timer checks. Each firing first checks CPU PSI and skips unless the box is idle. |
| `nixram.zram.driftCheck.enable` | bool | `true` | Verify that the live zram device matches its declaration on boot and switch. |
| `nixram.zram.driftCheck.device` | string | `"zram0"` | The single zram device the drift check verifies. |

In `mode = "zram"`, the drift check compares against nixram's
zram-generator settings. In `mode = "none"` with nixpkgs' legacy
`zramSwap.enable`, it compares against that module's `memoryPercent`,
`memoryMax`, and `algorithm` instead. On a device nixram owns it repairs a
stale nonzero resident limit in place; every other mismatch is reported
without recreating the device.

swappiness relief valve (`mode = "zram"` only):

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.zram.swappinessRelief.enable` | bool | Level-dependent: `false` at 256M, 512M, 1G; `true` from 2G | Ship the PSI-gated timer that raises `vm.swappiness` during sustained memory pressure. |
| `nixram.zram.swappinessRelief.reliefValue` | int 0-200 | `60` | `vm.swappiness` value used while relief is active. |
| `nixram.zram.swappinessRelief.pressureHighThreshold` | int 1-100 | `10` | Memory PSI `some` `avg10` percentage at or above which relief engages. |
| `nixram.zram.swappinessRelief.pressureLowThreshold` | int 0-100 | `1` | Memory PSI `some` `avg60` percentage below which relief disengages. |
| `nixram.zram.swappinessRelief.checkIntervalSec` | positive int | `30` | Timer check interval in seconds. |

zswap (`mode = "zswap"` only):

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.zswap.maxPoolPercent` | int 1-100 | `30` | Maximum compressed zswap pool size as a percentage of RAM. |
| `nixram.zswap.acceptThresholdPercent` | int 1-100 | `90` | Pool fill percentage to drain to before accepting pages again. |
| `nixram.zswap.shrinkerEnabled` | bool | `true` | Pass `zswap.shrinker_enabled=1` so cold pages are written back proactively. |
| `nixram.zswap.diskMedium` | enum `"ssd"`, `"hdd"` | `"ssd"` | Backing disk medium; selects `vm.page-cluster` (`2` for SSD, kernel default for HDD). |

systemd-oomd:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.oomd.enable` | bool | Level-dependent: `false` at 256M; `true` otherwise | Arm the PSI slice configuration and default `systemd.oomd.enable` to the same value. |
| `nixram.oomd.pressureDiagnostics.enable` | bool | `true` only when `mode = "zswap"` | Log a periodic memory and I/O PSI snapshot. Diagnostic only. |
| `nixram.oomd.pressureDiagnostics.onCalendar` | string | `"minutely"` | Timer cadence for the pressure snapshot. |
| `nixram.oomd.monitorSystemSlice` | bool | `false` | Also arm `system.slice` with the level's PSI values. |
| `nixram.oomd.defaultMemoryPressureLimitPercent` | null or int 1-100 | `null` | Daemon-wide `DefaultMemoryPressureLimit` in `oomd.conf`. |
| `nixram.oomd.defaultMemoryPressureDurationSec` | null or positive int | `null` | Daemon-wide `DefaultMemoryPressureDurationSec`. |
| `nixram.oomd.swapUsedLimitPercent` | null or int 1-100 | `null` | Also set systemd-oomd's global `SwapUsedLimit`. Off by default. |
| `nixram.oomd.units` | attribute set of submodules | `{ "sshd.service" = { }; }` | Per-unit memory-protection entries. Rendered independently of `oomd.enable`. |
| `nixram.oomd.sacrificialSlices` | attribute set of submodules | `{ }` | Slices deliberately left unprotected so oomd reclaims them first. Rendered independently of `oomd.enable`. |

`nixram.oomd.units.<name>` fields:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.oomd.units.<name>.memoryMin` | null or string | `null` | `MemoryMin=` hard reservation. |
| `nixram.oomd.units.<name>.memoryLow` | null or string | `null` | `MemoryLow=` soft floor. |
| `nixram.oomd.units.<name>.memoryHigh` | null or string | `null` | `MemoryHigh=` throttle threshold. |
| `nixram.oomd.units.<name>.memoryMax` | null or string | `null` | `MemoryMax=` hard wall. |
| `nixram.oomd.units.<name>.oomScoreAdjust` | null or int -1000-1000 | `-900` | Kernel OOM-killer fallback priority. |
| `nixram.oomd.units.<name>.managedOOMPreference` | null or enum `"omit"`, `"avoid"`, `"auto"` | `"omit"` | systemd-oomd kill preference. |
| `nixram.oomd.units.<name>.restartSec` | null or string | `null` | `RestartSec=` rendered with `mkDefault`, plus a `StartLimitBurst=20` / `StartLimitIntervalSec=5min` pair. |
| `nixram.oomd.units.<name>.restartSecForce` | null or string | `null` | Same restart pairing rendered with `mkForce` when an upstream module sets a competing plain `RestartSec`. |

`nixram.oomd.sacrificialSlices.<name>` fields:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.oomd.sacrificialSlices.<name>.memoryHigh` | string (required) | none | `MemoryHigh=` throttle threshold for the slice. |
| `nixram.oomd.sacrificialSlices.<name>.memoryMax` | string (required) | none | `MemoryMax=` hard wall for the slice. |
| `nixram.oomd.sacrificialSlices.<name>.pressureLimitPercent` | int 1-100 | `60` | PSI kill limit for this slice. |

The slice names `-`, `-.slice`, `user`, and `user.slice` are reserved, as
is the diagnostics unit name `nixram-pressure-diagnostics`; using them for
`oomd.sacrificialSlices` or `oomd.units` fails evaluation.

sysctls:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.sysctls.enable` | bool | `true` | Enable nixram's `vm.*` sysctl and MGLRU `min_ttl_ms` layer. |
| `nixram.sysctls.reapplyBridge.enable` | bool | `true` | Add a unit that reapplies systemd's shipped sysctl defaults, then `sysctl --system`, after `systemd-sysctl`. |

`/tmp`:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.tmp.cleanup.enable` | bool | Value of `nixram.enable` | Enable age-based `/tmp` and `/var/tmp` cleanup through systemd-tmpfiles. Can be enabled without the rest of the module. |
| `nixram.tmp.cleanup.tmpAge` | string | `"10d"` | Remove `/tmp` entries untouched for this long. |
| `nixram.tmp.cleanup.varTmpAge` | string | `"30d"` | Remove `/var/tmp` entries untouched for this long. |
| `nixram.tmp.disk.enable` | bool | `false` | Use a disk-backed `/tmp` instead of tmpfs. |
| `nixram.tmp.disk.zfsDataset` | null or string | `null` | ZFS dataset to mount at `/tmp` when `tmp.disk.enable` is true. The dataset must already exist; nixram only declares the mount. |
| `nixram.tmp.tmpfsSize` | string | `"30%"` | Size of the tmpfs at `/tmp` when `tmp.disk.enable` is false. |

The `/tmp` options are rendered independently of `nixram.enable`. With
`tmp.disk.enable = false`, importing the NixOS module sets
`boot.tmp.useTmpfs = true` and `boot.tmp.tmpfsSize`; cleanup rules appear
only when `tmp.cleanup.enable` is true. The cleanup rules exclude
`/tmp/.X11-unix`, `/tmp/.ICE-unix`, `/tmp/.XIM-unix`, `/tmp/.font-unix`,
and `/tmp/.Test-unix`.

Activation-time tenant shedding:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.leanActivation.units` | list of strings | `[ ]` | Service names stopped before a real closure swap and restarted after `settleSeconds` through a detached transient timer. Names not loaded on the host are skipped. |
| `nixram.leanActivation.settleSeconds` | positive int | `60` | Delay before the detached restart. |

The shedding script runs only when `/run/current-system` differs from
`/nix/var/nix/profiles/system`, and is independent of `nixram.enable`,
`nixram.level`, and `nixram.mode`.

Transparent hugepages:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.thp.enable` | bool | `true` | Apply the level's THP policy on the kernel command line and through the `nixram-thp` service. |
| `nixram.hardware.arch` | enum `"x86_64"`, `"aarch64"` | Host CPU name | CPU architecture fact that selects the THP size table. |
| `nixram.hardware.basePageKiB` | enum `4`, `16`, `64` | `4` | Kernel base page size in KiB. Non-4 KiB kernels get only the top-level THP switches. |
| `nixram.thp.rendered` | raw (read-only, internal) | computed | Rendered THP policy used by the checks. |

In the NixOS module, nixram is the sole owner of THP kernel parameters on
the host; any other `transparent_hugepage*` or `thp_*` parameter fails
evaluation.

### system-manager module (`systemManagerModules.nixram`)

The system-manager backend reuses `levels.nix` but exposes a subset of the
NixOS options and rejects `mode = "zram"` with an evaluation error.

Core and hardware facts:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.enable` | bool | `false` | Turn the system-manager module on. |
| `nixram.level` | null or enum `256M`, `512M`, `1G`, `2G`, `4G`, `6G`, `8G`, `10G`, `12G`, `16G`, `24G`, `32G`, `64G`, `128G` | `null` | Select the RAM anchor. Enabling without a level fails evaluation. |
| `nixram.mode` | enum `"zram"`, `"zswap"`, `"none"` | `"zswap"` | Select the swap-medium layer. `"zram"` is rejected by an assertion on this backend. |
| `nixram.sysctls.enable` | bool | `true` | Enable the rendered `/etc/sysctl.d/90-nixram.conf` and its reapply bridge. |
| `nixram.minFreeKbytesOverride` | null or positive int | `null` | Escape hatch that renders `vm.min_free_kbytes`. No level sets it by default. |
| `nixram.thp.enable` | bool | `true` | Apply the level's THP policy through run-time sysfs writes. |
| `nixram.hardware.arch` | enum `"x86_64"`, `"aarch64"` | Host CPU name | CPU architecture fact that selects the THP size table. |
| `nixram.hardware.basePageKiB` | enum `4`, `16`, `64` | `4` | Kernel base page size in KiB. |
| `nixram.thp.rendered` | raw (read-only, internal) | computed | Rendered THP policy used by the checks. |

zswap:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.zswap.maxPoolPercent` | int 1-100 | `30` | Maximum compressed zswap pool size as a percentage of RAM. |
| `nixram.zswap.acceptThresholdPercent` | int 1-100 | `90` | Pool fill percentage to drain to before accepting pages again. |
| `nixram.zswap.shrinkerEnabled` | bool | `true` | Expected value of `zswap.shrinker_enabled`. |
| `nixram.zswap.diskMedium` | enum `"ssd"`, `"hdd"` | `"ssd"` | Backing disk medium; selects `vm.page-cluster` (`2` for SSD, unset for HDD). |

In `mode = "zswap"`, a pre-activation assertion verifies that the running
kernel already has zswap enabled with the configured compressor, pool size,
accept threshold, and shrinker state. The kernel command line itself is
outside system-manager's control.

systemd-oomd:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.oomd.enable` | bool | Level-dependent: `false` at 256M; `true` otherwise | Arm the PSI slice configuration. It cannot start or stop the oomd daemon on this backend. |
| `nixram.oomd.pressureLimitPercent` | int 1-100 | `60` (active level) | PSI limit for the slices nixram arms. |
| `nixram.oomd.pressureDurationSec` | positive int | `30` (active level) | PSI duration; rendered as `3` when `mode = "zswap"`. |
| `nixram.oomd.pressureDiagnostics.enable` | bool | `true` only when `mode = "zswap"` | Log a periodic memory and I/O PSI snapshot. |
| `nixram.oomd.pressureDiagnostics.onCalendar` | string | `"minutely"` | Timer cadence for the pressure snapshot. |
| `nixram.oomd.swapUsedLimitPercent` | null or int 1-100 | `null` | Write an `oomd.conf.d` drop-in with `SwapUsedLimit`. Off by default. |
| `nixram.oomd.units` | attribute set of submodules | `{ "sshd.service" = { }; }` | Per-unit protection rendered as systemd drop-in files. |
| `nixram.oomd.sacrificialSlices` | attribute set of submodules | `{ }` | Slices deliberately left unprotected so oomd reclaims them first. |

`nixram.oomd.units.<name>` fields:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.oomd.units.<name>.memoryMin` | null or string | `null` | `MemoryMin=` hard reservation. |
| `nixram.oomd.units.<name>.memoryLow` | null or string | `null` | `MemoryLow=` soft floor. |
| `nixram.oomd.units.<name>.memoryHigh` | null or string | `null` | `MemoryHigh=` throttle threshold. |
| `nixram.oomd.units.<name>.memoryMax` | null or string | `null` | `MemoryMax=` hard wall. |
| `nixram.oomd.units.<name>.oomScoreAdjust` | null or int -1000-1000 | `-900` | Kernel OOM-killer fallback priority. |
| `nixram.oomd.units.<name>.managedOOMPreference` | null or enum `"omit"`, `"avoid"`, `"auto"` | `"omit"` | systemd-oomd kill preference. |
| `nixram.oomd.units.<name>.restartSec` | null or string | `null` | `RestartSec=` plus a `StartLimitBurst=20` / `StartLimitIntervalSec=5min` pair. |

`nixram.oomd.sacrificialSlices.<name>` fields:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.oomd.sacrificialSlices.<name>.memoryHigh` | string (required) | none | `MemoryHigh=` throttle threshold for the slice. |
| `nixram.oomd.sacrificialSlices.<name>.memoryMax` | string (required) | none | `MemoryMax=` hard wall for the slice. |
| `nixram.oomd.sacrificialSlices.<name>.pressureLimitPercent` | int 1-100 | `60` | PSI kill limit for this slice. |

The same reserved names (`-`, `-.slice`, `user`, `user.slice`) are rejected
for `oomd.sacrificialSlices` on this backend.

`/tmp`:

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.tmp.cleanup.enable` | bool | Value of `nixram.enable` | Enable age-based `/tmp` and `/var/tmp` cleanup. |
| `nixram.tmp.cleanup.tmpAge` | string | `"10d"` | Remove `/tmp` entries untouched for this long. |
| `nixram.tmp.cleanup.varTmpAge` | string | `"30d"` | Remove `/var/tmp` entries untouched for this long. |
| `nixram.tmp.disk.enable` | bool | `false` | Mount a disk-backed `/tmp`. On this backend it requires `tmp.disk.zfsDataset`. |
| `nixram.tmp.disk.zfsDataset` | null or string | `null` | ZFS dataset mounted at `/tmp`; required when `tmp.disk.enable` is true. |

User-memory package policy (imported by the system-manager module):

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.profileSync.package.enable` | bool | `false` | Publish `profile-sync-daemon` in `nixram.archPackages`. |
| `nixram.dmemcg.package.enable` | bool | `false` | Publish `dmemcg-booster` in `nixram.archPackages`. |
| `nixram.dmemcg.booster.state` | enum `"unmanaged"`, `"disabled"`, `"enabled"` | `"unmanaged"` | Desired state of the system dmemcg-booster unit. `disabled` masks it; `enabled` renders it. |
| `nixram.dmemcg.booster.command` | null or string | `null` | System daemon command, supplied by the host package backend. Required when `state = "enabled"`. |
| `nixram.archPackages` | list of strings (read-only) | computed | Package names for a host-side package reconciler. |

`state = "enabled"` also requires `package.enable = true` and a readable
`/sys/fs/cgroup/dmem.capacity`; activation is refused otherwise.
`profileSync.service.enable` and `profileSync.browsers` do not exist on this
backend; PSD's user units belong to the Home Manager module.

### Home Manager module (`homeManagerModules.nixram`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixram.profileSync.service.enable` | bool | `false` | Enable Profile Sync Daemon user services. Requires a non-empty browser list. |
| `nixram.profileSync.command` | null or string | `null` | Absolute PSD command. `null` uses `${pkgs.profile-sync-daemon}` and adds it to `home.packages`. |
| `nixram.profileSync.browsers` | list of strings | `[ ]` | Browser identifiers PSD manages. Must be explicit when the service is enabled. |
| `nixram.profileSync.resyncInterval` | string | `"1h"` | PSD resync interval in systemd time-span syntax. |
| `nixram.profileSync.backupLimit` | positive int | `5` | Number of PSD crash-recovery snapshots retained. |
| `nixram.dmemcg.booster.state` | enum `"unmanaged"`, `"disabled"`, `"enabled"` | `"unmanaged"` | Desired state of the user dmemcg-booster unit. |
| `nixram.dmemcg.booster.command` | null or string | `null` | User daemon command. Required when `state = "enabled"`. |

The Home Manager module writes `~/.config/psd/psd.conf`, `psd.service`,
`psd-resync.service`, and `psd-resync.timer` when PSD is enabled. With
`state = "disabled"` it shadows a stale vendor user unit with a false
condition; with `state = "enabled"` it renders the user unit wanted by
`graphical-session-pre.target`.

## Checks and tests

`checks.<system>` contains five outputs:

| Check | What it verifies |
| --- | --- |
| `eval-tests` | Evaluates complete NixOS configurations for all fourteen levels and a matrix of overrides, then inspects the rendered `config`: zram settings, sysctls, oomd slices, per-unit memory protection, `/tmp` rules and mounts, lean activation, drift-check script text, THP kernel parameters and sysfs writes, and the negative assertions (missing level, zram overrides outside zram mode, reserved names, invalid THP parameters, unsafe resident limits). No VM is booted. |
| `swappiness-relief-vm-test` | Boots a QEMU NixOS VM at level `2G`, confirms the zram device and baseline swappiness, drives real memory PSI, checks the transition to the relief value and back, and verifies out-of-band swappiness drift is reconciled. |
| `zram-drift-vm-test` | Boots a QEMU NixOS VM with an old nonzero resident cap, switches to a generation without it, and verifies the zram device is not recreated, the live resident limit is lifted in place, sysctls are reapplied, and a kernel-level `mem_limit` rejects writes once crossed. |
| `system-manager-eval-tests` | Evaluates real system-manager configurations through `lib.makeSystemConfig`: sysctl file contents, oomd slices and drop-ins, zswap pre-activation assertions, `/tmp` rules and ZFS mounts, run-time THP writes, user-memory package publication, and negative assertions. No VM is booted. |
| `user-memory-eval-tests` | Evaluates the Home Manager module against a minimal option stub and checks the PSD config file, user units and timer, the explicit-browser assertion, and both dmemcg-booster states. No VM is booted. |

The checks are ordinary flake outputs, so
`nix flake check` evaluates and builds them for the current system, and
`nix build .#checks.<system>.<name>` builds a single one. The two
`*-vm-test` outputs use `pkgs.testers.nixosTest` ephemeral QEMU VMs; the
other three are evaluation-time derivations.

CI selects checks through `.ci/ccid.toml` and runs them with
`.ci/run-cached.sh`:

- the `verify` job selects `native` and `list` and runs on pushes to `main`,
  pull requests, and manual dispatch (`ci.yml`);
- the `heavy` job selects `all-systems` and runs only on manual dispatch
  (`heavy.yml`).

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
