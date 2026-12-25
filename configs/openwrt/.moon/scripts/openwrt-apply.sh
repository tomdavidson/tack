#!/usr/bin/env bash
# .moon/scripts/openwrt-apply.sh [--no-rollback]
# Delivered by configs/openwrt (moon: apply in openwrt-config.yml).
#
# Repo -> router in one step, the way `apply` works in IaC tools:
#
#   1. Copy the tracked files to the router (openwrt-sync.sh sync: drift
#      check, secrets put back, replaced files saved on the router).
#   2. Make the router use them (openwrt-reload.sh: reload_config, then
#      confirm over a new SSH connection; the router restores the saved
#      files by itself when that confirmation does not arrive in time).
#
# --no-rollback  reload without arming the restore timer.
#
# Run from the project root (moon's default working directory). Environment
# variables are those of the two scripts above.
set -euo pipefail

for arg in "$@"; do
  case "$arg" in
    --no-rollback) ;;
    *)
      printf 'usage: openwrt-apply.sh [--no-rollback]\n' >&2
      exit 2
      ;;
  esac
done

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

bash "$here/openwrt-sync.sh" sync
bash "$here/openwrt-reload.sh" "$@"
