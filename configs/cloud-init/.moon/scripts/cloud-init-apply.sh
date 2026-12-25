#!/usr/bin/env bash
# .moon/scripts/cloud-init-apply.sh <lint|plan|apply> [--now]
# Delivered by configs/cloud-init (moon: lint-cloud-init, plan and apply in
# cloud-init-config.yml).
#
# Keep a host's cloud-init NoCloud seed in step with <project>/cloud-init.
# Run from the project root (moon's default working directory).
#
#   lint   local only. user-data exists, meta-data carries no instance-id,
#          cloud.cfg.d holds only *.cfg files, and `cloud-init schema` passes
#          when cloud-init is installed on this machine.
#   plan   show what apply would change on the host. Writes nothing.
#   apply  copy the files to the host and install them as root. cloud-init
#          uses them at the next boot. With --now, run the cloud-init stages
#          right away instead of waiting for a boot.
#
# Managed files, when present under <project>/cloud-init:
#   user-data, meta-data, vendor-data, network-config
#                        -> /var/lib/cloud/seed/nocloud/
#   cloud.cfg.d/*.cfg    -> /etc/cloud/cloud.cfg.d/
#
# Extra files: CLOUD_INIT_FILES lists "repo-path:host-path" pairs, separated
# by spaces. Each repo-path is a file relative to the workspace root; apply
# installs it at host-path, owned by root, mode 644 (run scripts with sh).
# Use it for files that user-data refers to, such as a script for runcmd.
# Extra files count towards the instance-id. A pair that is later dropped
# is left on the host.
#
# instance-id is generated: <prefix>-<first 12 hex digits of a sha256 over
# the managed files>. cloud-init runs its once-per-instance modules again
# whenever the id changes, so any edit is applied again and an unchanged
# tree is not. Every entry in user-data must therefore be safe to apply
# twice. cloud-init never removes what an earlier run created.
#
# Root on the host: files go to the login user's home first (rsync, or tar
# when the host has no rsync), then one command installs them as root.
# CLOUD_INIT_BECOME picks how: none (login user is root), sudo, su, or auto
# (root login -> none; sudo present and the user is in a sudo group or
# cloud-init has written sudoers rules -> sudo; otherwise su). sudo and su
# ask for a password on the terminal.
#
# The root step is cloud-init-install.sh, copied along with the files. On a
# Debian-family host it installs missing CLOUD_INIT_BOOTSTRAP_PKGS first,
# so the first apply also bootstraps a host that has no cloud-init yet.
#
# Environment:
#   CLOUD_INIT_HOST             required for plan/apply, for example tom@ox
#   CLOUD_INIT_ROOT             managed folder, default cloud-init
#   CLOUD_INIT_FILES            extra files, see above; default none
#   CLOUD_INIT_BECOME           auto (default), none, sudo or su
#   CLOUD_INIT_BOOTSTRAP_PKGS   default "cloud-init sudo"
#   CLOUD_INIT_INSTANCE_PREFIX  default: local-hostname from meta-data, else
#                               the project folder name
set -euo pipefail

usage() {
  printf 'usage: cloud-init-apply.sh <lint|plan|apply> [--now]\n' >&2
  exit 2
}

die() {
  printf 'cloud-init-apply: %s\n' "$*" >&2
  exit 1
}

mode="${1:-}"
if [[ $# -gt 0 ]]; then
  shift
fi
now=0
case "$mode" in
  lint | plan)
    if [[ $# -ne 0 ]]; then
      usage
    fi
    ;;
  apply)
    for arg in "$@"; do
      case "$arg" in
        --now) now=1 ;;
        *) usage ;;
      esac
    done
    ;;
  *) usage ;;
esac

host="${CLOUD_INIT_HOST:-}"
root="${CLOUD_INIT_ROOT:-cloud-init}"
become="${CLOUD_INIT_BECOME:-auto}"
pkgs="${CLOUD_INIT_BOOTSTRAP_PKGS:-cloud-init sudo}"
prefix="${CLOUD_INIT_INSTANCE_PREFIX:-}"
seed_dir="/var/lib/cloud/seed/nocloud"
cfg_dir="/etc/cloud/cloud.cfg.d"
state_dir="/var/lib/tack-cloud-init"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
files="${CLOUD_INIT_FILES:-}"
# Workspace root: moon sets it; otherwise two levels above .moon/scripts.
ws="${MOON_WORKSPACE_ROOT:-$(cd "$here/../.." && pwd)}"

tmp="$(mktemp -d)"

# One SSH connection per run, shared by every ssh and rsync call, so an SSH
# password is asked for at most once. The connection is closed on exit.
ssh_opts=(-o ControlMaster=auto -o "ControlPath=$tmp/ssh-%C" -o ControlPersist=60)
export RSYNC_RSH="ssh ${ssh_opts[*]}"

cleanup() {
  if [[ -n $host ]]; then
    ssh "${ssh_opts[@]}" -O exit "$host" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

lint() {
  local rc=0 f pair src dst
  local -a pairs=()
  if [[ ! -d $root ]]; then
    die "no $root folder in $PWD"
  fi
  if [[ ! -f $root/user-data ]]; then
    printf 'cloud-init-apply: %s/user-data is missing\n' "$root" >&2
    rc=1
  elif [[ "$(head -n 1 "$root/user-data")" == "#cloud-config" ]]; then
    if command -v cloud-init >/dev/null 2>&1; then
      cloud-init schema --config-file "$root/user-data" || rc=1
    else
      printf 'cloud-init-apply: cloud-init is not installed here; the schema check runs on the host during apply\n'
    fi
  fi
  if [[ -f $root/meta-data ]] && grep -qE '^instance-id[[:space:]]*:' "$root/meta-data"; then
    printf 'cloud-init-apply: remove instance-id from %s/meta-data; apply generates it\n' "$root" >&2
    rc=1
  fi
  if [[ -d $root/cloud.cfg.d ]]; then
    while IFS= read -r f; do
      printf 'cloud-init-apply: %s is not a *.cfg file; cloud-init would ignore it\n' "$f" >&2
      rc=1
    done < <(find "$root/cloud.cfg.d" -mindepth 1 ! -name '*.cfg')
  fi
  read -r -a pairs <<<"$files"
  for pair in "${pairs[@]}"; do
    src="${pair%%:*}"
    dst="${pair#*:}"
    if [[ $pair != ?*:/?* ]]; then
      printf 'cloud-init-apply: CLOUD_INIT_FILES: %s is not repo-path:/host-path\n' "$pair" >&2
      rc=1
    elif [[ ! -f $ws/$src ]]; then
      printf 'cloud-init-apply: CLOUD_INIT_FILES: %s is not a file under %s\n' "$src" "$ws" >&2
      rc=1
    elif [[ $dst == */ || $dst == "$seed_dir"/* || $dst == "$cfg_dir"/* ]]; then
      printf 'cloud-init-apply: CLOUD_INIT_FILES: %s must be a file path outside the cloud-init folders\n' "$dst" >&2
      rc=1
    fi
  done
  return "$rc"
}

# Print "<sha256>  <absolute target path>" for each file under a staged tree.
sums() {
  local dir="$1" f
  (cd "$dir" && find . -type f -print | LC_ALL=C sort) | while IFS= read -r f; do
    printf '%s  %s\n' "$(sha256sum <"$dir/$f" | cut -d' ' -f1)" "${f#.}"
  done
}

# Build $tmp/stage: the files laid out by target path, the generated
# meta-data, a manifest, the package list and the root-side installer.
build_stage() {
  local f digest pair dst
  local -a pkg_list=() pairs=()
  stage="$tmp/stage"
  mkdir -p "$stage/files$seed_dir" "$stage/files$cfg_dir"
  for f in user-data vendor-data network-config; do
    if [[ -f $root/$f ]]; then
      cp "$root/$f" "$stage/files$seed_dir/$f"
    fi
  done
  shopt -s nullglob
  for f in "$root"/cloud.cfg.d/*.cfg; do
    cp "$f" "$stage/files$cfg_dir/"
  done
  shopt -u nullglob
  read -r -a pairs <<<"$files"
  for pair in "${pairs[@]}"; do
    dst="${pair#*:}"
    mkdir -p "$stage/files$(dirname "$dst")"
    cp "$ws/${pair%%:*}" "$stage/files$dst"
  done

  if [[ -z $prefix && -f $root/meta-data ]]; then
    prefix="$(awk -F': *' '$1 == "local-hostname" { print $2; exit }' "$root/meta-data" | tr -d "\"'")"
  fi
  prefix="${prefix:-$(basename "$PWD")}"

  digest="$(
    {
      sums "$stage/files"
      if [[ -f $root/meta-data ]]; then
        cat "$root/meta-data"
      fi
    } | sha256sum | cut -c1-12
  )"
  instance_id="$prefix-$digest"

  {
    if [[ -f $root/meta-data ]]; then
      sed -e '$a\' "$root/meta-data"
    fi
    printf 'instance-id: %s\n' "$instance_id"
  } >"$stage/files$seed_dir/meta-data"

  sums "$stage/files" >"$stage/manifest"
  printf '%s\n' "$instance_id" >"$stage/instance-id"
  read -r -a pkg_list <<<"$pkgs"
  printf '%s\n' "${pkg_list[@]}" >"$stage/bootstrap-pkgs"
  cp "$here/cloud-init-install.sh" "$stage/install.sh"
}

# Compare the staged manifest with the one the last apply left on the host.
# Sets `pending` to 1 when apply would change a file.
show_plan() {
  local sum path old_id
  local -A old=() new=()
  ssh -n "${ssh_opts[@]}" "$host" "cat $state_dir/manifest 2>/dev/null || true" >"$tmp/old-manifest"
  old_id="$(ssh -n "${ssh_opts[@]}" "$host" "cat $state_dir/instance-id 2>/dev/null || true")"
  while read -r sum path; do
    if [[ -n $path ]]; then
      old["$path"]="$sum"
    fi
  done <"$tmp/old-manifest"

  pending=0
  while read -r sum path; do
    new["$path"]="$sum"
    if [[ -z ${old[$path]+set} ]]; then
      printf '  new      %s\n' "$path"
      pending=1
    elif [[ ${old[$path]} != "$sum" ]]; then
      printf '  changed  %s\n' "$path"
      pending=1
    else
      printf '  same     %s\n' "$path"
    fi
  done <"$stage/manifest"
  for path in "${!old[@]}"; do
    if [[ -z ${new[$path]+set} ]]; then
      case "$path" in
        "$seed_dir"/* | "$cfg_dir"/*) printf '  remove   %s\n' "$path" ;;
        *) printf '  dropped  %s (left on the host)\n' "$path" ;;
      esac
      pending=1
    fi
  done

  if [[ -z $old_id ]]; then
    printf 'instance-id: %s (no earlier apply is recorded on %s)\n' "$instance_id" "$host"
  elif [[ $old_id == "$instance_id" ]]; then
    printf 'instance-id: %s (unchanged; cloud-init will not apply user-data again)\n' "$instance_id"
  else
    printf 'instance-id: %s -> %s (cloud-init applies user-data again)\n' "$old_id" "$instance_id"
  fi
}

lint
if [[ $mode == lint ]]; then
  exit 0
fi

if [[ -z $host ]]; then
  die "CLOUD_INIT_HOST is not set (for example tom@ox)"
fi

build_stage
printf 'cloud-init-apply: %s for %s\n' "$mode" "$host"
show_plan

if [[ $mode == plan ]]; then
  printf 'cloud-init-apply: plan only, nothing was written to %s\n' "$host"
  exit 0
fi

if [[ $pending -eq 0 && $now -eq 0 ]]; then
  printf 'cloud-init-apply: nothing to do\n'
  exit 0
fi

# Copy the stage into the login user's home. No root needed yet.
rhome="$(ssh -n "${ssh_opts[@]}" "$host" 'printf %s "$HOME"')"
if [[ $rhome != /* ]]; then
  die "could not read the home folder on $host"
fi
rbase="$rhome/.cache/tack-cloud-init"
rdir="$rbase/stage"
ssh -n "${ssh_opts[@]}" "$host" "rm -rf '$rdir' && mkdir -p '$rdir' && chmod 700 '$rbase'"
if ssh -n "${ssh_opts[@]}" "$host" 'command -v rsync >/dev/null 2>&1'; then
  rsync --recursive --checksum "$stage/" "$host:$rdir/"
else
  printf 'cloud-init-apply: no rsync on %s; copying with tar\n' "$host"
  tar -C "$stage" -cf - . | ssh "${ssh_opts[@]}" "$host" "tar -xf - -C '$rdir'"
fi

if [[ $become == auto ]]; then
  become="$(
    ssh -n "${ssh_opts[@]}" "$host" '
      if [ "$(id -u)" -eq 0 ]; then
        echo none
      elif command -v sudo >/dev/null 2>&1 &&
        { id -nG | tr " " "\n" | grep -qxE "sudo|wheel|admin" ||
          [ -e /etc/sudoers.d/90-cloud-init-users ]; }; then
        echo sudo
      else
        echo su
      fi'
  )"
fi

cmd="sh '$rdir/install.sh' '$rdir'"
if [[ $now -eq 1 ]]; then
  cmd+=" --now"
fi

# Install as root. The installer validates before it replaces anything.
case "$become" in
  none)
    ssh "${ssh_opts[@]}" "$host" "$cmd"
    ;;
  sudo)
    printf 'cloud-init-apply: sudo on %s (your password there)\n' "$host"
    ssh -t "${ssh_opts[@]}" "$host" "sudo $cmd"
    ;;
  su)
    printf 'cloud-init-apply: su on %s (the root password there)\n' "$host"
    ssh -t "${ssh_opts[@]}" "$host" "su - root -c \"$cmd\""
    ;;
  *)
    die "CLOUD_INIT_BECOME must be auto, none, sudo or su"
    ;;
esac

if [[ $now -eq 1 ]]; then
  # A brand-new connection: proves login still works after the run.
  if ssh -n -o ControlPath=none -o ConnectTimeout=10 "$host" true; then
    printf 'cloud-init-apply: applied on %s; SSH login still works\n' "$host"
  else
    die "applied, but a new SSH login to $host failed; check the host from its console"
  fi
else
  printf 'cloud-init-apply: staged on %s; cloud-init applies %s at the next boot\n' "$host" "$instance_id"
fi
