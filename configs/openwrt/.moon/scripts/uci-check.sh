#!/usr/bin/env bash
# .moon/scripts/uci-check.sh <config-dir>
# Delivered by configs/openwrt (moon: lint-uci in openwrt-common.yml).
#
# Syntax-check every UCI file in <config-dir> with the `uci` binary from an
# OpenWrt rootfs container. The directory is mounted read-only. Parsed output
# is discarded, so secrets in the files (WiFi keys in `wireless`) are never
# printed; only parser errors and one OK/FAIL line per file appear.
#
# This proves each file parses. It does not check that the settings make
# sense; `fw4 check` on the router is still the real firewall test.
#
# Overrides:
#   CONTAINER_RUNTIME  podman (default) or docker
#   OPENWRT_IMAGE      rootfs image; the default tag follows the 25.12 branch
set -euo pipefail

config_dir="${1:?usage: uci-check.sh <config-dir>}"
runtime="${CONTAINER_RUNTIME:-podman}"
image="${OPENWRT_IMAGE:-ghcr.io/openwrt/rootfs:x86-64-openwrt-25.12}"

if [[ ! -d $config_dir ]]; then
  echo "SKIP  $config_dir does not exist"
  exit 0
fi

config_dir="$(cd -- "$config_dir" && pwd)"

if [[ -z "$(find "$config_dir" -maxdepth 1 -type f -print -quit)" ]]; then
  echo "SKIP  $config_dir has no files"
  exit 0
fi

exec "$runtime" run --rm \
  -v "$config_dir:/mnt/config:ro" \
  "$image" \
  sh -c '
    rc=0
    for f in /mnt/config/*; do
      [ -f "$f" ] || continue
      n=${f##*/}
      if uci -c /mnt/config show "$n" >/dev/null; then
        echo "OK    $n"
      else
        echo "FAIL  $n"
        rc=1
      fi
    done
    exit $rc'
