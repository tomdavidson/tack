#!/bin/sh
# .moon/scripts/cloud-init-install.sh <stage-dir> [--now]
# Delivered by configs/cloud-init. cloud-init-apply.sh copies this file to
# the host inside the stage folder and runs it there as root. It is not run
# on the workstation. POSIX sh, so it works before anything is installed.
#
#   1. On a Debian-family host, install the packages listed in
#      <stage-dir>/bootstrap-pkgs that are missing (cloud-init and sudo by
#      default). Other hosts must already have cloud-init.
#   2. Check user-data against the cloud-init schema. A failure stops here,
#      before any file is replaced.
#   3. Install the staged files. A file that is replaced or removed is first
#      saved under /var/lib/tack-cloud-init/backup/<UTC timestamp>/.
#      Files a previous apply installed and this one no longer has are
#      removed, only inside the seed and cloud.cfg.d folders.
#   4. Record the manifest and instance-id for the next plan.
#   5. With --now, run the cloud-init stages and compare the SSH host keys
#      before and after. Without it, cloud-init acts at the next boot.
#
# cloud-init does not undo what an earlier run applied; restoring a backup
# only restores the files.
set -eu

stage="${1:-}"
now=0
if [ "${2:-}" = "--now" ]; then
  now=1
fi

seed_dir=/var/lib/cloud/seed/nocloud
cfg_dir=/etc/cloud/cloud.cfg.d
state_dir=/var/lib/tack-cloud-init

say() {
  printf 'cloud-init-install: %s\n' "$*"
}

die() {
  printf 'cloud-init-install: %s\n' "$*" >&2
  exit 1
}

if [ "$(id -u)" -ne 0 ]; then
  die "must run as root"
fi
if [ -z "$stage" ] || [ ! -f "$stage/manifest" ] || [ ! -d "$stage/files" ]; then
  die "usage: cloud-init-install.sh <stage-dir> [--now]"
fi

# Step 1: bootstrap packages.
if command -v apt-get >/dev/null 2>&1 && command -v dpkg-query >/dev/null 2>&1; then
  missing=""
  while IFS= read -r p; do
    if [ -z "$p" ]; then
      continue
    fi
    if ! dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed"; then
      missing="$missing $p"
    fi
  done <"$stage/bootstrap-pkgs"
  if [ -n "$missing" ]; then
    say "installing:$missing"
    apt-get update
    # shellcheck disable=SC2086
    DEBIAN_FRONTEND=noninteractive apt-get install -y $missing
  fi
fi
if ! command -v cloud-init >/dev/null 2>&1; then
  die "cloud-init is not installed and this host has no apt-get; install it, then apply again"
fi

# Step 2: validate before anything is replaced.
ud="$stage/files$seed_dir/user-data"
if [ -f "$ud" ] && [ "$(head -n 1 "$ud")" = "#cloud-config" ]; then
  if ! cloud-init schema --config-file "$ud"; then
    die "user-data failed the schema check; no file was installed"
  fi
fi

# Step 3: install, keeping a copy of whatever is replaced or removed.
umask 022
backup="$state_dir/backup/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$state_dir/backup"
chmod 755 "$state_dir"
chmod 700 "$state_dir/backup"

save() {
  mkdir -p "$backup$(dirname "$1")"
  cp -p "$1" "$backup$1"
}

while read -r sum path; do
  if [ -z "$path" ]; then
    continue
  fi
  if [ -f "$path" ]; then
    if [ "$(sha256sum <"$path" | cut -d' ' -f1)" = "$sum" ]; then
      continue
    fi
    save "$path"
  fi
  mode=644
  case "$path" in
    "$seed_dir/user-data" | "$seed_dir/vendor-data") mode=600 ;;
  esac
  install -D -o root -g root -m "$mode" "$stage/files$path" "$path"
  say "installed $path"
done <"$stage/manifest"

if [ -f "$state_dir/manifest" ]; then
  while read -r _ path; do
    case "$path" in
      "$seed_dir"/* | "$cfg_dir"/*) ;;
      *) continue ;;
    esac
    if [ -f "$path" ] && ! awk -v p="$path" '$2 == p { found = 1 } END { exit !found }' "$stage/manifest"; then
      save "$path"
      rm -f "$path"
      say "removed $path"
    fi
  done <"$state_dir/manifest"
fi

# Step 4: record what is installed. Hashes and paths only, readable by the
# login user so `plan` needs no root.
install -m 644 "$stage/manifest" "$state_dir/manifest"
install -m 644 "$stage/instance-id" "$state_dir/instance-id"
instance_id="$(cat "$stage/instance-id")"

# The stage in the login user's home holds a copy of user-data; drop it.
case "$stage" in
  */tack-cloud-init/stage) rm -rf "$stage" ;;
esac

if [ "$now" -eq 0 ]; then
  say "staged $instance_id; cloud-init applies it at the next boot"
  exit 0
fi

# Step 5: run the stages now.
host_keys() {
  cat /etc/ssh/ssh_host_*_key.pub 2>/dev/null | sha256sum
}

before="$(host_keys)"
say "running the cloud-init stages for $instance_id"
rc=0
if cloud-init --help 2>&1 | grep -q -- '--all-stages'; then
  cloud-init --all-stages || rc=$?
else
  {
    cloud-init init --local &&
      cloud-init init &&
      cloud-init modules --mode=config &&
      cloud-init modules --mode=final
  } || rc=$?
fi
cloud-init status --long || true

if [ "$before" != "$(host_keys)" ]; then
  printf 'cloud-init-install: WARNING: the SSH host keys changed during this run\n' >&2
fi
if [ "$rc" -ne 0 ]; then
  die "cloud-init ended with status $rc; see /var/log/cloud-init.log and /var/log/cloud-init-output.log"
fi
say "applied $instance_id"
