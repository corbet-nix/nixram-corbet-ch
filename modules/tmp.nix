# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/tmp.nix
#
# /tmp PLACEMENT and AGE-BASED CLEANUP. Both are memory-subsystem decisions:
# a tmpfs /tmp is unreclaimable RAM (only swappable, which is exactly the
# swap/zram pressure nixram exists to govern), while a disk-backed /tmp is
# just page cache -- the kernel keeps hot temp bytes in RAM by itself and
# drops them under pressure without any mover or timer.
#
# This module owns two independent knobs:
#
#   tmp.cleanup  systemd-tmpfiles age rules for /tmp and /var/tmp. This is
#                the safety net that keeps either backing from accumulating
#                stale build scratch forever. It is separate from the mount
#                because it must also run on hosts whose /tmp is mounted by
#                another mechanism (an LXC bind, for example).
#
#   tmp.disk     whether /tmp is RAM (tmpfs) or disk. With `zfsDataset` set,
#                a ZFS dataset is mounted at /tmp; with it null, /tmp is a
#                plain directory on the root filesystem. nixram does NOT
#                create the dataset -- datasets are data-first: create and
#                verify it on the pool, record it in the nixfs catalog, and
#                only then declare the mount here. The fleet's catalog
#                properties for this dataset are sync=disabled,
#                compression=lz4, atime=off, xattr=sa, no snapshots and no
#                backup (solid/system/tmp on corbet-server and the Elitebook).
#
# WHY `q` AND NOT `d`: `q` cleans an existing directory by age without
# taking ownership of its creation. That matches upstream systemd's own
# tmp.conf, so this module pins the same policy explicitly instead of
# duplicating a `d` line whose mode/owner would fight the real mount.
#
# NEVER TOUCHED HERE: the X11/ICE socket directories. They are excluded from
# the recursive /tmp cleanup with `x` rules, because age is measured from
# inode timestamps and a long-running display's sockets can be older than
# the cleanup age while still being live. systemd-private-* directories are
# excluded by upstream systemd-tmp.conf (verified with `systemd-tmpfiles
# --cat-config`), and their top-level shells are removed on each boot by its
# own `R!` rules -- not by this module.

{
  config,
  lib,
  ...
}:

with lib;

let
  cfg = config.nixram;

  # The X11/ICE directories a running display keeps under /tmp. Listed as
  # exclusions from the recursive age cleanup; see the header.
  displaySockets = [
    "/tmp/.X11-unix"
    "/tmp/.ICE-unix"
    "/tmp/.XIM-unix"
    "/tmp/.font-unix"
    "/tmp/.Test-unix"
  ];
in
{
  options.nixram.tmp = {
    cleanup = {
      enable = mkOption {
        type = types.bool;
        # Defaults to the master switch, not to `true`: importing nixram for
        # its zram/oomd surface must not silently take over /tmp cleanup on a
        # host that never enabled the module. A host that wants cleanup
        # without the rest of nixram (a container sharing its host kernel,
        # for example) sets this to true explicitly.
        default = cfg.enable;
        description = ''
          Enable age-based cleanup of `/tmp` and `/var/tmp` through
          systemd-tmpfiles. Independent of `nixram.enable` so a container that
          must not adopt host-wide sysctls can still clean its own `/tmp`.
        '';
      };

      tmpAge = mkOption {
        type = types.str;
        default = "10d";
        example = "10d";
        description = ''
          Remove entries under `/tmp` untouched for this long. systemd-tmpfiles
          age syntax (`10d`, `12h`, ...); `-` disables cleaning for the path.
          Ten days is long enough that a slow interactive build survives a
          weekend and short enough that abandoned scratch cannot sit in RAM or
          on the pool indefinitely.
        '';
      };

      varTmpAge = mkOption {
        type = types.str;
        default = "30d";
        example = "30d";
        description = ''
          Remove entries under `/var/tmp` untouched for this long. `/var/tmp`
          is the persistent-temp counterpart (survives reboots by convention),
          so it keeps a month; the same systemd-tmpfiles age syntax applies.
        '';
      };
    };

    disk = {
      enable = mkEnableOption ''
        disk-backed /tmp (never tmpfs). With `zfsDataset` unset, /tmp is a
        plain directory on the root filesystem
      '';

      zfsDataset = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "solid/system/tmp";
        description = ''
          ZFS dataset to mount at `/tmp` when `tmp.disk.enable` is true. The
          dataset MUST already exist (data before declaration) with
          `mountpoint=legacy`, `sync=disabled`, `compression=lz4`,
          `atime=off`, `xattr=sa`, execution enabled, and no snapshots or
          backup. nixram declares the mount; it does not create or tune the
          dataset -- that is the nixfs catalog's job. `null` means /tmp stays
          a plain directory on the root filesystem (the right shape on a
          non-ZFS host).
        '';
      };
    };

    tmpfsSize = mkOption {
      type = types.str;
      default = "30%";
      example = "30%";
      description = ''
        Size of the tmpfs mounted at `/tmp` when `tmp.disk.enable` is false
        (the NixOS backend only; the system-manager backend cannot mount
        tmpfs itself). Same syntax as `boot.tmp.tmpfsSize`.
      '';
    };
  };

  config = mkMerge [
    (mkIf cfg.tmp.cleanup.enable {
      systemd.tmpfiles.rules = [
        "q /tmp 1777 root root ${cfg.tmp.cleanup.tmpAge}"
        "q /var/tmp 1777 root root ${cfg.tmp.cleanup.varTmpAge}"
      ]
      ++ map (p: "x ${p}") displaySockets;
    })

    (mkIf cfg.tmp.disk.enable {
      boot.tmp.useTmpfs = false;

      # A real mount unit, not a `fileSystems`/fstab entry. Two reasons:
      #   * switch-to-configuration only stops/restarts systemd units. A new
      #     fstab entry is mounted at boot but NOT started by an activation,
      #     so turning tmpfs off would leave /tmp as an empty directory on /
      #     until the next reboot -- and hide the dataset that was just
      #     prepared. A unit changes state at activation.
      #   * the system-manager backend renders the identical unit, so one
      #     shape describes both planes.
      # `After=zfs-mount.service`: the dataset only exists once the pool is
      # imported. On corbet-server the pool is imported in the initrd, so the
      # unit is ready before local-fs; on a host whose ZFS pool is not the
      # root, zfs-mount.service is the ordering point (it is Before
      # local-fs.target on NixOS). Wants, not Requires: a host whose ZFS
      # tooling is not driven by that service must still be able to mount a
      # dataset that is already available.
      systemd.mounts = lib.optional (cfg.tmp.disk.zfsDataset != null) {
        where = "/tmp";
        what = cfg.tmp.disk.zfsDataset;
        type = "zfs";
        wantedBy = [ "local-fs.target" ];
        unitConfig = {
          Wants = "zfs-mount.service";
          After = "zfs-mount.service";
        };
      };
    })

    (mkIf (!cfg.tmp.disk.enable) {
      boot.tmp.useTmpfs = true;
      boot.tmp.tmpfsSize = mkDefault cfg.tmp.tmpfsSize;
    })
  ];
}
