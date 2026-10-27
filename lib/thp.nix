# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/thp.nix
#
# The one renderer of the transparent-hugepage policy, shared by the NixOS
# module (modules/thp.nix), the system-manager backend
# (system-manager/thp.nix) and the checks. It decides nothing: the values
# come from levels.nix (`thpTiers`, `thpGranules`), and this file only turns
# one tier plus the host's architecture facts into
#
#   kernelParams  the boot-time form (applied at the next natural boot), and
#   writes        the run-time form: an ordered list of { path; value; } for
#                 /sys/kernel/mm/transparent_hugepage, applied without a reboot
#                 by `applyScript` (only paths that exist are written).
#
# Kernel parameters (verified against mm/huge_memory.c and mm/shmem.c):
#   transparent_hugepage=        top-level anon `enabled` (all kernels)
#   thp_anon=<sizes>:<policy>    per-size anon, Linux >= 6.13
#   transparent_hugepage_shmem=  top-level `shmem_enabled`, Linux >= 6.14
#   thp_shmem=<sizes>:<policy>   per-size shmem, Linux >= 6.14
# Each thp_anon=/thp_shmem= handler starts from the values the previous
# occurrence left, so one occurrence per policy is rendered instead of one
# `;`-separated string (a `;` is a command separator in a GRUB script).
# A parameter the booted kernel predates is not rendered when the kernel
# version is known (NixOS); the run-time path still sets everything there. defrag and shrink_underused have no
# boot parameter and are run-time only.
{ lib }:

let
  levelsData = import ../levels.nix;
  sysfs = "/sys/kernel/mm/transparent_hugepage";

  # "2048kB" -> "2048K" (memparse form for the kernel command line).
  paramSize = key: lib.removeSuffix "kB" key + "K";
  sizeKiB = key: lib.toInt (lib.removeSuffix "kB" key);
  sortedKeys = attrs: lib.sort (a: b: sizeKiB a < sizeKiB b) (builtins.attrNames attrs);

  # One `<name>=<s1>,<s2>:<policy>` per distinct policy, in size order.
  perSizeParams =
    name: attrs:
    let
      keys = sortedKeys attrs;
      policies = lib.unique (map (k: attrs.${k}) keys);
    in
    map (
      policy:
      "${name}=${
        lib.concatMapStringsSep "," paramSize (builtins.filter (k: attrs.${k} == policy) keys)
      }:${policy}"
    ) policies;
in
rec {
  inherit sysfs;
  inherit (levelsData) thpTiers thpGranules;

  # Every switch a tier must declare; the checks hold every tier to it.
  topLevelSwitches = [
    "enabled"
    "defrag"
    "shmemEnabled"
    "shrinkUnderused"
  ];
  anonSizes = sortedKeys levelsData.thpTiers.big.anon;
  shmemSizes = sortedKeys levelsData.thpTiers.big.shmem;

  # tier: one record of levels.nix `thpTiers`; arch: "x86_64" | "aarch64";
  # basePageKiB: 4 | 16 | 64.
  render =
    {
      tier,
      arch,
      basePageKiB,
      # The booted kernel's version where the backend knows it (NixOS); a
      # parameter the kernel predates is not rendered (it would be handed to
      # init as an unknown argument). null renders every parameter.
      kernelVersion ? null,
    }:
    let
      granule = levelsData.thpGranules.${toString basePageKiB};
      perSize = granule.perSize;
      atLeast = v: kernelVersion == null || lib.versionAtLeast kernelVersion v;
    in
    {
      inherit perSize;
      tierName = tier.tier;

      kernelParams = [
        "transparent_hugepage=${tier.enabled}"
      ]
      ++ lib.optionals (perSize && atLeast "6.13") (perSizeParams "thp_anon" tier.anon)
      ++ lib.optionals (atLeast "6.14") [ "transparent_hugepage_shmem=${tier.shmemEnabled}" ]
      ++ lib.optionals (perSize && atLeast "6.14") (perSizeParams "thp_shmem" tier.shmem);

      writes = [
        {
          path = "${sysfs}/enabled";
          value = tier.enabled;
        }
        {
          path = "${sysfs}/defrag";
          value = tier.defrag;
        }
        {
          path = "${sysfs}/shmem_enabled";
          value = tier.shmemEnabled;
        }
        {
          path = "${sysfs}/shrink_underused";
          value = toString tier.shrinkUnderused;
        }
      ]
      ++ lib.optionals perSize (
        map (k: {
          path = "${sysfs}/hugepages-${k}/enabled";
          value = tier.anon.${k};
        }) (sortedKeys tier.anon)
        ++ map (k: {
          path = "${sysfs}/hugepages-${k}/shmem_enabled";
          value = tier.shmem.${k};
        }) (sortedKeys tier.shmem)
      );
    };

  # The run-time applier: writes each path that exists, reads it back
  # (the bracketed choice, or the plain value), and fails on a write error or
  # a read-back mismatch. A path this kernel lacks is skipped with a log line
  # (a kernel before per-size mTHP, or a size the architecture does not have).
  applyScript =
    pkgs: name: rendered:
    pkgs.writeShellScript name ''
      set -u
      fail=0
      apply() {
        local path=$1 want=$2 got
        if [ ! -e "$path" ]; then
          echo "nixram-thp: $path absent on this kernel, skipped"
          return 0
        fi
        if ! printf '%s' "$want" > "$path"; then
          echo "nixram-thp: writing '$want' to $path failed" >&2
          fail=1
          return 0
        fi
        got=$(< "$path")
        case "$got" in
          *\[*\]*) got=''${got#*\[}; got=''${got%%\]*} ;;
        esac
        if [ "$got" != "$want" ]; then
          echo "nixram-thp: $path reads '$got', expected '$want'" >&2
          fail=1
        fi
      }
      ${lib.concatMapStringsSep "\n" (
        w: "apply ${lib.escapeShellArg w.path} ${lib.escapeShellArg w.value}"
      ) rendered.writes}
      if [ "$fail" -eq 0 ]; then
        echo "nixram-thp: tier ${rendered.tierName} applied"
      fi
      exit "$fail"
    '';
}
