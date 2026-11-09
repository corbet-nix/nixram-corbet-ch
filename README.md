# nixram

A small flake module family for coherent host-memory policy. Its NixOS and
system-manager modules tune memory-pressure handling — zram or zswap,
systemd-oomd, and the `vm.*` sysctl layer — from a single declared RAM level,
instead of a dozen loosely-related knobs you have to hand-pick and hope agree
with each other. Its Home Manager module covers the user-session policies
that a system module cannot render safely.

The thesis in three sentences: zram's `disksize` is a cheap logical ceiling,
so it can be sized generously without preallocating RAM; physical residency
stays elastic because the kernel's `mem_limit` rejects block writes with
`ENOMEM` when reached and is unsafe as a swap-pressure control. systemd-oomd
is armed on PSI (pressure stall information), not on swap-used percentage,
because stall time is medium-agnostic and reports the pressure that actually
matters. Every value nixram sets is tagged sourced, directed, extrapolated,
or kernel default, so nothing here is presented as more settled than it is.

## Quickstart

```nix
{
  inputs.nixram.url = "github:corbet-nix/nixram-corbet-ch";
}
# in your nixosSystem modules:
imports = [ inputs.nixram.nixosModules.nixram ];
nixram = {
  enable = true;
  level = "4G";  # find yours: nix run github:corbet-nix/nixram-corbet-ch#detect-level
};
```

There's no default level and no eval-time auto-detection by design — see
[docs/faq.md](docs/faq.md).

## Options

`nixram.*`:

- `enable` — turn the module on.
- `level` — one of the fourteen anchor levels (`256M` … `128G`); no default,
  see [docs/faq.md](docs/faq.md).
- `mode` — `"zram"` (default), `"zswap"`, or `"none"`.
- `zram.diskSizeOverride` — escape hatch for the computed `zram-size`
  expression.
- `zram.priorityOverride` — escape hatch for the swap device priority
  (level default: 100).
- `zram.recompressionAlgorithmOverride` — escape hatch for the idle-tier
  recompression algorithm.
- `zram.compressionAlgorithmOverride` — escape hatch for the primary
  (synchronous, write-path) compression algorithm.
- `zram.recompressionTimer.enable` — toggle idle-page recompression (level
  default varies; off at 256M/512M/1G, on from 2G up).
- `zram.recompressionTimer.onCalendar` — cadence for the recompression timer
  (default `"*:0/15"`, checks every 15 minutes and only acts if CPU PSI shows
  genuine idleness; unvalidated cadence — see `experiments/README.md`).
- `zram.swappinessRelief.enable` — arm a PSI-gated relief valve that
  temporarily raises `vm.swappiness` during genuine, sustained memory
  pressure and lowers it back once pressure resolves (level default; on for
  the reluctant tiers 2G–128G, off at 256M/512M/1G which are already eager).
- `zram.swappinessRelief.reliefValue` — swappiness applied while in relief
  (default 60).
- `zram.swappinessRelief.pressureHighThreshold` — memory PSI "some" avg10 %
  at/above which relief engages (default 10).
- `zram.swappinessRelief.pressureLowThreshold` — memory PSI "some" avg60 %
  below which relief disengages (default 1; deliberately the slower signal
  so a brief lull doesn't bounce swappiness back down early).
- `zram.swappinessRelief.checkIntervalSec` — how often the relief timer
  checks memory PSI (default 30).
- `zswap.maxPoolPercent` — zswap pool ceiling as % of RAM (default 30; the
  kernel's own default is 20, raised to match this project's real
  production zswap box).
- `zswap.acceptThresholdPercent` — hysteresis band to resume accepting pages
  (default 90).
- `zswap.shrinkerEnabled` — proactive writeback of cold zswap pages (default
  true; off upstream).
- `zswap.diskMedium` — `"ssd"` (default) or `"hdd"`, drives `page-cluster`.
- `oomd.enable` — arm systemd-oomd with PSI thresholds (level default; off
  only at 256M).
- `oomd.units.<name>` — per-unit memory-pressure protection: an optional
  `memoryMin/Low/High/Max` resource ladder plus `oomScoreAdjust` (kernel
  fallback, default -900) and `managedOOMPreference` (systemd-oomd's own
  layer, default `"omit"`), with an optional `restartSec` resilience pairing.
  Default `{ "sshd.service" = {}; }` — kill-priority protection only, no
  resource ladder.
- `oomd.sacrificialSlices.<name>` — named slices deliberately given NO
  protection, so they're the FIRST thing reclaimed under pressure (a hard
  `memoryHigh`/`memoryMax` wall plus their own PSI kill limit). Empty by
  default.
- `oomd.swapUsedLimitPercent` — escape hatch: also arm systemd-oomd's global
  `SwapUsedLimit` alongside PSI. Off by default — see
  [docs/faq.md](docs/faq.md#why-arent-swapusedlimit--managedoomswap-configured-anywhere)
  for the blind-spot reasoning.
- `sysctls.enable` — escape hatch to disable the whole sysctl layer (default
  true).
- `sysctls.reapplyBridge.enable` — re-run the rendered `sysctl.d` set after
  `systemd-sysctl` (default true). This closes a real false-success where the
  systemd unit exits zero but the kernel keeps its defaults; turn it off only
  when another mechanism owns post-boot sysctl reconciliation.
- `leanActivation.units` — service names shed just before a REAL nix closure
  swap and restarted `settleSeconds` later via a detached transient timer, so
  a resident tenant can't contend with the survival core for RAM during the
  activation restart itself. Skipped silently per-unit if not loaded on this
  box. Empty by default (opt-in; independent of `level`/`mode`).
- `leanActivation.settleSeconds` — delay before the detached restart (default
  60).
- `minFreeKbytesOverride` — escape hatch only; no level sets this by default
  (see [docs/rationale.md \[6\]](docs/rationale.md#6-vmmin_free_kbytes-untouched)).
- `tmp.cleanup.enable` — age-based cleanup of `/tmp` and `/var/tmp` through
  systemd-tmpfiles (default: the value of `nixram.enable`; set explicitly on a
  host that wants cleanup without the rest of the module, such as a container
  sharing its host kernel).
- `tmp.cleanup.tmpAge` — remove `/tmp` entries untouched for this long
  (default `10d`; systemd-tmpfiles age syntax).
- `tmp.cleanup.varTmpAge` — remove `/var/tmp` entries untouched for this long
  (default `30d`).
- `tmp.disk.enable` — disk-backed `/tmp` instead of tmpfs (default false).
  With `tmp.disk.zfsDataset` unset, `/tmp` is a plain directory on the root
  filesystem; with a dataset name, that ZFS dataset is mounted at `/tmp`.
- `tmp.disk.zfsDataset` — ZFS dataset for `/tmp` (e.g. `solid/system/tmp`).
  The dataset must already exist with `mountpoint=legacy`, `sync=disabled`,
  `compression=lz4`, `atime=off`, `xattr=sa`, execution enabled, and no
  snapshots or backup. nixram declares the mount; it never creates datasets.
- `tmp.tmpfsSize` — size of the tmpfs at `/tmp` when `tmp.disk.enable` is
  false (NixOS backend only; default `30%`).

### `/tmp` placement and cleanup

A tmpfs `/tmp` is RAM: its pages can only be swapped, never dropped like page
cache, so abandoned build scratch turns into the same zram/swap pressure the
rest of this module exists to govern. `tmp.disk.enable = true` moves `/tmp`
to a dataset (or to the root filesystem), where the kernel's page cache keeps
hot temp bytes in RAM and evicts them under pressure without a mover or timer.
The age rules above are the safety net for either backing; they clean `/tmp`
after ten days and `/var/tmp` after thirty, never touch the X11/ICE socket
directories, and leave `systemd-private-*` to systemd's own upstream rules.

## User-session working sets

NixRAM also exports `homeManagerModules.nixram`. This is deliberately a
separate plane: browser profiles, user configuration files, and user systemd
units belong to the logged-in account, while a system-manager configuration
has no `systemd.user.services` surface.

The optional Profile Sync Daemon (PSD) policy keeps selected browser profiles
in RAM and synchronizes them back to storage. It requires an explicit browser
list, so a host never accidentally lets PSD adopt every supported browser it
finds. The Home Manager module uses the nixpkgs package by default; a host
whose distro package manager owns PSD supplies that binary through
`nixram.profileSync.command` instead.

The optional `dmemcg-booster` policy is narrower. It is for a foreground game
or desktop session on a kernel that exposes the device-memory cgroup
controller. It is not a replacement for general GPU sharing or a container
resource manager. The system-manager service refuses activation unless its
current cgroup root exposes `/sys/fs/cgroup/dmem.capacity`, because the
upstream daemon needs that value to calculate `dmem.low` limits. A container
may expose usage and maximum files without exposing that capacity, in which
case the daemon cannot enforce its policy.

For a system-manager host, the package backend remains the host's own
reconciler. NixRAM only publishes the required package names:

```nix
# system-manager configuration
imports = [ inputs.nixram.systemManagerModules.nixram ];

nixram = {
  profileSync.package.enable = true;
  dmemcg = {
    package.enable = true;
    booster.state = "disabled";
  };
};

# The hub's Arch backend performs the actual reconciliation.
nixarch.packages.pacman = config.nixram.archPackages;
```

```nix
# Home Manager configuration for a distro-managed PSD package.
imports = [ inputs.nixram.homeManagerModules.nixram ];

nixram.profileSync = {
  service.enable = true;
  command = "/usr/bin/profile-sync-daemon";
  browsers = [ "firefox" ];
};
```

An enabled dmem booster additionally requires its command to be supplied by
the host package backend on both planes. `state = "disabled"` is useful when
a vendor unit was enabled manually: NixRAM masks the system unit and makes a
stale user-unit enablement inert without imperatively mutating the session.

## Non-NixOS hosts (CachyOS / Arch, via system-manager)

`nixosModules.nixram` needs a real NixOS host. For a non-NixOS Linux box
(CachyOS, Arch — anything applying config with
[numtide/system-manager](https://github.com/numtide/system-manager) instead
of a NixOS rebuild), import `systemManagerModules.nixram` instead:

```nix
{
  inputs.nixram.url = "github:corbet-nix/nixram-corbet-ch";
}
# in your system-manager modules:
imports = [ inputs.nixram.systemManagerModules.nixram ];
nixram = {
  enable = true;
  level = "24G";
  mode = "zswap"; # the only mode this backend supports besides "none"
};
```

Same `nixram.*` option names and level table, rendered onto
system-manager's smaller, real option surface instead of NixOS's:

- `mode = "zram"` is **not supported** here — it needs
  `services.zram-generator`, a NixOS-specific systemd-generator integration
  system-manager doesn't have. Use the NixOS module for a zram target, or
  `mode = "zswap"` / `"none"` here.
- The `vm.*` sysctls (swappiness, watermarks, page-cluster, `vfs_cache_pressure`,
  `overcommit_memory` — the last two directed from the reference laptop's
  real production config, see [docs/rationale.md](docs/rationale.md#vfs_cache_pressure-80))
  are applied via a plain `/etc/sysctl.d/90-nixram.conf` file plus a
  re-apply bridge unit, since system-manager has no `boot.kernel.sysctl`
  abstraction — same real effect, different mechanism.
- `tmp.disk.enable` requires `tmp.disk.zfsDataset` on this backend: it renders
  a systemd `tmp.mount` for the dataset, and has no `boot.tmp` surface with
  which to create or remove a tmpfs. `tmp.cleanup` is the same on both
  backends and works here without `nixram.enable`.
- systemd-oomd's PSI slice configuration ports over almost unchanged
  (`systemd.slices` renders through the identical code NixOS itself uses);
  toggling whether the `systemd-oomd` **daemon** runs at all isn't
  manageable here, and is assumed already on via the distro's own defaults.
  `nixram.oomd.enable = false` skips just the slice-arming step
  (protected-unit `OOMScoreAdjust` still applies) — the intended way to
  adopt nixram's sysctls on a host that already has its own, differently-
  shaped oomd setup (per-app slices, a different root-slice threshold)
  without nixram's generic config landing on top of it.
- **Zswap's kernel-module parameters (`zswap.enabled`, `max_pool_percent`,
  `shrinker_enabled`) are set via the kernel command line, which
  system-manager categorically cannot touch** (it never manages the
  bootloader). This is a one-time, manual step — same "detect once, paste
  once" spirit as `nixram.level` itself — and activation actively verifies
  those values against `/sys/module/zswap/parameters/*` before proceeding,
  failing with the exact cmdline params to add (and a note about the
  CachyOS-specific udev rule that silently disables zswap whenever a zram
  device is present) if they don't match, rather than silently deploying
  sysctls on top of an inactive zswap.

See `system-manager/default.nix` for the full accounting of what ports over
unchanged versus what had to be rendered differently.

## Levels

See [docs/levels.md](docs/levels.md) for the full 14-level table with
sourced/extrapolated/kernel-default badges on every value.

## Non-goals

- No eval-time RAM auto-detection (Nix evaluation is pure and static; see
  [docs/faq.md](docs/faq.md)).
- No zram+zswap stacking (double compression, no sourced benefit).
- No `SwapUsedLimit` / `ManagedOOMSwap` anywhere (see
  [docs/faq.md](docs/faq.md)).
- No universal `min_free_kbytes` formula (none exists in any source this
  project reviewed).
- No general container or cgroup resource manager. The base policy remains
  host-level `vm.*` and swap-medium tuning; the optional dmem booster is a
  foreground user-session policy with a strict runtime capability check.

## Status

Fresh project. Values marked extrapolated (◐) are reasoned, not measured;
`experiments/README.md` tracks what still needs measuring, and results feed
back into `levels.nix` as tag upgrades over time.

## Related projects

nixram is one of several small, independently-usable open-source projects
sharing a common design system: **nixarch** (declarative Arch/CachyOS),
**nixvps** (tiny sub-1GB NixOS VPS profiles),
[nixremote](https://github.com/corbet-nix/nixremote-corbet-ch)
(cross-machine native Wayland app forwarding), and
[nixsh](https://github.com/corbet-nix/nixsh-corbet-ch) (the
safe-adoption pattern for declarative shell config, across fish, bash and zsh). nixram's own niche
is purely memory-pressure tuning — usable alongside any of them, or standalone.

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
