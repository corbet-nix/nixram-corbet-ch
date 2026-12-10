# SPDX-License-Identifier: MIT OR Apache-2.0
# system-manager/tmp.nix
#
# The system-manager (numtide) half of modules/tmp.nix: the same
# `nixram.tmp.*` cleanup policy, plus a disk-backed /tmp where this backend
# can actually own the mount.
#
# WHAT THIS BACKEND CAN AND CANNOT DO, checked against system-manager's own
# option surface rather than assumed:
#
#   - `systemd.tmpfiles.rules` exists and renders into
#     /etc/tmpfiles.d/00-system-manager.conf, exactly like the NixOS option.
#     Age cleanup therefore works on a distro-managed host.
#   - `systemd.mounts` exists (nix/modules/systemd.nix, the same nixpkgs
#     systemdUtils types NixOS uses). A ZFS dataset can therefore be mounted
#     at /tmp, and the unit is a real `tmp.mount` in /etc/systemd/system,
#     which has higher precedence than the distro's fstab-generated unit --
#     that is how a hand-written tmpfs fstab line is displaced
#     without editing /etc/fstab.
#   - There is no `boot.tmp` surface at all: system-manager cannot create a
#     tmpfs mount itself, and cannot stop a distro from mounting one. That is
#     why `tmp.disk.enable` REQUIRES `zfsDataset` on this backend (assertion
#     below). A distro whose /tmp is already a directory on the root
#     filesystem needs no mount declaration at all; an LXC container whose /tmp is
#     mounted by liblxc is out of this module's mount ownership.
#
# ORDERING: the ZFS dataset only exists after zfs-mount.service has imported
# the pool, and on a distro-managed host the pool is typically not the root filesystem. The unit
# therefore Requires/After zfs-mount.service (the same contract the existing
# fstab binds use via x-systemd.requires), and stays wanted by local-fs.target
# so it mounts before the services that RequiresMountsFor=/tmp.

{
  config,
  lib,
  ...
}:

with lib;

let
  cfg = config.nixram;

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
        default = cfg.enable;
        description = ''
          Enable age-based cleanup of `/tmp` and `/var/tmp` through
          systemd-tmpfiles. Defaults to `nixram.enable`; a container using
          nixram only for its package policy can enable cleanup without
          adopting host-wide sysctls.
        '';
      };

      tmpAge = mkOption {
        type = types.str;
        default = "10d";
        example = "10d";
        description = ''
          Remove entries under `/tmp` untouched for this long
          (systemd-tmpfiles age syntax). Ten days: a slow weekend build
          survives, abandoned scratch does not.
        '';
      };

      varTmpAge = mkOption {
        type = types.str;
        default = "30d";
        example = "30d";
        description = ''
          Remove entries under `/var/tmp` untouched for this long.
        '';
      };
    };

    disk = {
      enable = mkEnableOption "disk-backed /tmp on a ZFS dataset (system-manager backend)";

      zfsDataset = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "tank/system/tmp";
        description = ''
          ZFS dataset to mount at `/tmp`. Required when `tmp.disk.enable` is
          true on this backend. The dataset must already exist with
          `mountpoint=legacy`, `sync=disabled`, `compression=lz4`,
          `atime=off`, `xattr=sa`, execution enabled, and no snapshots or
          backup.
        '';
      };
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

    (mkIf (cfg.tmp.disk.enable && cfg.tmp.disk.zfsDataset != null) {
      systemd.mounts = [
        {
          where = "/tmp";
          what = cfg.tmp.disk.zfsDataset;
          type = "zfs";
          wantedBy = [ "local-fs.target" ];
          unitConfig = {
            Requires = "zfs-mount.service";
            After = "zfs-mount.service";
          };
        }
      ];
    })

    {
      assertions = [
        {
          assertion = !(cfg.tmp.disk.enable && cfg.tmp.disk.zfsDataset == null);
          message = ''
            nixram.tmp.disk.enable = true needs nixram.tmp.disk.zfsDataset on the
            system-manager backend: system-manager cannot create a tmpfs mount of
            its own, so the only disk-backed /tmp it can declare is a ZFS dataset
            mount. A distro whose /tmp is already a plain directory on the root
            filesystem needs no declaration; a container whose /tmp is mounted by
            liblxc is owned by the container config.
          '';
        }
      ];
    }
  ];
}
