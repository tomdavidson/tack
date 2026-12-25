#!/usr/bin/env bash
# .moon/scripts/openwrt-sync.sh <pull|plan|sync|redact|check>
# Delivered by configs/openwrt (moon: pull / plan / apply in
# openwrt-config.yml, lint-secrets in openwrt-common.yml). The moon `apply`
# task runs the `sync` mode here through openwrt-apply.sh, then reloads.
#
# Keep <project>/etc and the router's /etc in step, with rsync over SSH and
# git as the place where changes from both ends meet. Run from the project
# root (moon's default working directory).
#
#   pull    router -> repo. Refuses when etc/ has uncommitted changes, so
#           local edits are never overwritten. Review with `git diff`.
#   plan    dry run of sync, the copy step of apply: itemized list of what
#           would change. Writes
#           nothing to the router. Fails, after showing the list, when
#           apply would refuse: the router changed since the last pull, or
#           there is no record of a pull.
#   sync    repo -> router. Refuses when the router changed since the last
#           pull (LuCI, uci, apk); pull and merge first.
#   redact  local only: replace secret values in the working tree with the
#           placeholder. Use once on files copied by hand from the router.
#   check   local only: fail when a secret value is not the placeholder.
#
# The managed set is every file git tracks under <project>/etc (`git
# ls-files`). Ignored and untracked files are never pulled or pushed. A file
# is added with `git add`, and dropped with `git rm`.
# Nothing on the router is ever deleted, and the owner, group and mode of
# files already on the router are left alone. Files are compared by
# checksum. On sync, each file that gets replaced is first saved on the
# router under $OPENWRT_BACKUP_DIR/<UTC timestamp>/. No service is reloaded
# or restarted.
#
# Secrets stay on the router. OPENWRT_SECRET_OPTIONS names UCI options, as
# <path>:<option> pairs, whose values must never reach git (WiFi keys,
# WireGuard private keys). It works for any UCI file and any number of
# sections:
#   pull   replaces each such value with the placeholder before the file
#          reaches the working tree.
#   sync   reads the router's current values and puts them back into the
#          copy it pushes. A placeholder with no value on the router to
#          reuse stops the run, so the placeholder is never pushed.
# A value is matched by section name, option name and position. Unnamed
# sections are matched by their index (@type[N]), so reordering unnamed
# sections in the repo would move their secrets; name the sections instead.
# To change a secret, change it on the router (LuCI or uci), then pull.
# Real values pass through a private temp folder that is removed on exit.
#
# Drift detection: pull and sync record the router's sha256 sums in
# $OPENWRT_SYNC_STATE. sync compares the router against that record first.
# Keep the state file out of git; it describes one checkout's last contact
# with the router.
#
# Requires rsync on both ends (router: `apk add rsync`). All ssh and rsync
# calls in one run share a single SSH connection, so password login asks
# once per run; key-based login asks never.
#
# Environment:
#   OPENWRT_HOST            optional, e.g. root@192.168.1.1. Supplies the SSH
#                           user (default root) and a last-resort address;
#                           see "Where the router is" below
#   OPENWRT_HOST_STATE      file holding the router's current address,
#                           default .openwrt-host (keep it out of git)
#   OPENWRT_IFACE           interface in <root>/config/network whose address
#                           is the router's intended address, default lan
#   OPENWRT_SYNC_ROOT       managed folder, default etc
#   OPENWRT_SYNC_STATE      state file, default .openwrt-sync-state
#   OPENWRT_BACKUP_DIR      router-side backup root, default /root/sync-backup
#   OPENWRT_PULL_FORCE      set to 1 to pull over uncommitted changes
#   OPENWRT_SECRET_OPTIONS  space-separated <path>:<option> pairs; replaces
#                           the default list below
#   OPENWRT_SECRET_PLACEHOLDER  default __ROUTER_SECRET__
set -euo pipefail

mode="${1:-}"
case "$mode" in
  pull | plan | sync | redact | check) ;;
  *)
    printf 'usage: openwrt-sync.sh <pull|plan|sync|redact|check>\n' >&2
    exit 2
    ;;
esac

host="${OPENWRT_HOST:-}"
root="${OPENWRT_SYNC_ROOT:-etc}"
state="${OPENWRT_SYNC_STATE:-.openwrt-sync-state}"
backup_root="${OPENWRT_BACKUP_DIR:-/root/sync-backup}"
placeholder="${OPENWRT_SECRET_PLACEHOLDER:-__ROUTER_SECRET__}"

if [[ -n ${OPENWRT_SECRET_OPTIONS:-} ]]; then
  read -r -a specs <<<"$OPENWRT_SECRET_OPTIONS"
else
  specs=(
    "etc/config/wireless:key"
    "etc/config/wireless:key1"
    "etc/config/wireless:key2"
    "etc/config/wireless:key3"
    "etc/config/wireless:key4"
    "etc/config/wireless:sae_password"
    "etc/config/wireless:password"
    "etc/config/wireless:priv_key_pwd"
    "etc/config/wireless:auth_secret"
    "etc/config/wireless:acct_secret"
    "etc/config/wireless:dae_secret"
    "etc/config/wireless:r0kh"
    "etc/config/wireless:r1kh"
    "etc/config/network:private_key"
    "etc/config/network:preshared_key"
    "etc/config/network:password"
  )
fi

tmp="$(mktemp -d)"

# One SSH connection per run, shared by every ssh and rsync call, so a
# password is asked for at most once. The connection is closed on exit.
# accept-new: a router that moved to a new address is not in known_hosts
# under it yet. An unknown key is stored; a changed key is still refused.
ssh_opts=(-o ControlMaster=auto -o "ControlPath=$tmp/ssh-%C" -o ControlPersist=60
  -o StrictHostKeyChecking=accept-new)
export RSYNC_RSH="ssh ${ssh_opts[*]}"

cleanup() {
  if [[ -n $host ]]; then
    ssh "${ssh_opts[@]}" -O exit "$host" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# Secret option names configured for one path, space-separated.
opts_for() {
  local path="$1" spec out=""
  for spec in "${specs[@]}"; do
    if [[ ${spec%%:*} == "$path" ]]; then
      out+="${spec#*:} "
    fi
  done
  printf '%s' "$out"
}

# UCI secret handling. Variables: mode, opts, placeholder, label, mapfile.
#   redact   print the file with secret values replaced by the placeholder
#   dump     print "<id><TAB><value as written>" for each secret value
#   restore  print the file with placeholders replaced from mapfile (dump
#            output); exit 1 when a placeholder has no entry
#   check    print nothing; exit 1 when a secret value is not the placeholder
# Secret values are never written to stderr.
awk_prog="$(
  cat <<'AWK'
function unq(s) {
  if (s ~ /^'.*'$/ || s ~ /^".*"$/) {
    return substr(s, 2, length(s) - 2)
  }
  return s
}
BEGIN {
  n = split(opts, o, " ")
  for (i = 1; i <= n; i++) {
    secret[o[i]] = 1
  }
  bad = 0
}
mode == "restore" && FILENAME == mapfile {
  t = index($0, "\t")
  if (t > 0) {
    map[substr($0, 1, t - 1)] = substr($0, t + 1)
  }
  next
}
$1 == "config" {
  type = unq($2)
  name = unq($3)
  idx = count[type]++
  sect = (name == "") ? "@" type "[" idx "]" : name
  if (mode == "redact" || mode == "restore") {
    print
  }
  next
}
($1 == "option" || $1 == "list") && (unq($2) in secret) && match($0, /^[ \t]*[a-z]+[ \t]+[^ \t]+[ \t]+/) {
  prefix = substr($0, 1, RLENGTH)
  val = substr($0, RLENGTH + 1)
  opt = unq($2)
  pos = seen[sect, opt]++
  id = sect "." opt "#" pos
  if (mode == "redact") {
    print prefix "'" placeholder "'"
  } else if (mode == "dump") {
    print id "\t" val
  } else if (mode == "restore") {
    if (unq(val) != placeholder) {
      print
    } else if (id in map) {
      print prefix map[id]
    } else {
      printf "openwrt-sync: %s: no value on the router for %s\n", label, id > "/dev/stderr"
      bad = 1
    }
  } else if (mode == "check") {
    if (unq(val) != placeholder && unq(val) != "") {
      printf "openwrt-sync: %s: %s is not redacted\n", label, id > "/dev/stderr"
      bad = 1
    }
  }
  next
}
mode == "redact" || mode == "restore" {
  print
}
END {
  exit bad
}
AWK
)"

uci_secrets() {
  local awk_mode="$1" opts="$2" label="$3"
  shift 3
  awk -v mode="$awk_mode" -v opts="$opts" -v placeholder="$placeholder" \
    -v label="$label" -v mapfile="$tmp/map" "$awk_prog" "$@"
}

# Local modes: no router contact. They cover every configured path that
# exists on disk, tracked by git or not.
if [[ $mode == redact || $mode == check ]]; then
  rc=0
  while IFS= read -r f; do
    if [[ ! -f $f || -L $f ]]; then
      continue
    fi
    opts="$(opts_for "$f")"
    if [[ $mode == check ]]; then
      uci_secrets check "$opts" "$f" "$f" || rc=1
    else
      uci_secrets redact "$opts" "$f" "$f" >"$tmp/out"
      if ! cmp -s "$tmp/out" "$f"; then
        cat "$tmp/out" >"$f"
        printf 'openwrt-sync: redacted %s\n' "$f"
      fi
    fi
  done < <(printf '%s\n' "${specs[@]%%:*}" | LC_ALL=C sort -u)
  if [[ $rc -ne 0 ]]; then
    printf 'openwrt-sync: secrets found; run openwrt-sync.sh redact from the project folder\n' >&2
  fi
  exit "$rc"
fi

if [[ ! -d $root ]]; then
  printf 'openwrt-sync: no %s folder in %s\n' "$root" "$PWD" >&2
  exit 1
fi

# Where the router is. Two sources, normally the same address:
#   $host_state            current: the address the router last answered on
#   $root/config/network   intended: the address the repo gives $cfg_iface
# They differ only between editing the address in the repo and a confirmed
# apply (openwrt-reload.sh then records the new one). Tried in that order,
# then the address in OPENWRT_HOST; the first that answers is used and
# recorded, so a missing or stale state file corrects itself.
host_state="${OPENWRT_HOST_STATE:-.openwrt-host}"
cfg_iface="${OPENWRT_IFACE:-lan}"

ssh_user="root@"
if [[ $host == *@* ]]; then
  ssh_user="${host%@*}@"
fi

state_addr=""
if [[ -s $host_state ]]; then
  state_addr="$(head -n 1 "$host_state")"
fi

config_addr=""
if [[ -f $root/config/network ]]; then
  config_addr="$(
    awk -v want="$cfg_iface" -v q="'" '
      function unq(s, c) {
        c = substr(s, 1, 1)
        if (length(s) > 1 && (c == q || c == "\"")) {
          return substr(s, 2, length(s) - 2)
        }
        return s
      }
      $1 == "config" {
        on = (unq($2) == "interface" && unq($3) == want)
        next
      }
      on && ($1 == "option" || $1 == "list") && unq($2) == "ipaddr" {
        a = unq($3)
        sub(/\/.*/, "", a)
        print a
        exit
      }' "$root/config/network"
  )"
fi

candidates=()
seen=" "
for a in "$state_addr" "$config_addr" "${host#*@}"; do
  if [[ -n $a && $seen != *" $a "* ]]; then
    candidates+=("$a")
    seen+="$a "
  fi
done

if [[ ${#candidates[@]} -eq 0 ]]; then
  printf 'openwrt-sync: no router address: %s is missing, %s/config/network has no ipaddr for %s, and OPENWRT_HOST is not set\n' \
    "$host_state" "$root" "$cfg_iface" >&2
  exit 1
fi

found=""
for a in "${candidates[@]}"; do
  if ssh -n "${ssh_opts[@]}" -o ConnectTimeout=5 "$ssh_user$a" true 2>"$tmp/ssh-err"; then
    found="$a"
    break
  fi
  printf 'openwrt-sync: no answer from %s\n' "$a" >&2
done

if [[ -z $found ]]; then
  printf 'openwrt-sync: cannot reach the router (tried: %s). Last error:\n' "${candidates[*]}" >&2
  cat "$tmp/ssh-err" >&2
  exit 1
fi

host="$ssh_user$found"
if [[ $found != "$state_addr" ]]; then
  printf '%s\n' "$found" >"$host_state"
  printf 'openwrt-sync: router found at %s; recorded in %s\n' "$found" "$host_state"
fi
if [[ -n $config_addr && $found != "$config_addr" ]]; then
  printf 'openwrt-sync: note: the router is at %s; the repo gives %s the address %s, which takes effect on apply\n' \
    "$found" "$cfg_iface" "$config_addr"
fi

# Tracked files only; skip ones deleted from the working tree.
mapfile -t files < <(
  git -c core.quotePath=false ls-files -- "$root" |
    while IFS= read -r f; do
      if [[ -e $f || -L $f ]]; then
        printf '%s\n' "$f"
      fi
    done
)

if [[ ${#files[@]} -eq 0 ]]; then
  printf 'openwrt-sync: git tracks no files under %s; git add them first\n' "$root" >&2
  exit 1
fi

# sha256 of each managed file as it is on the router right now.
remote_sums() {
  printf '%s\n' "${files[@]}" | ssh "${ssh_opts[@]}" "$host" '
    cd / || exit 1
    while IFS= read -r f; do
      if [ -f "$f" ]; then
        sha256sum "$f"
      else
        printf "%s  %s\n" MISSING "$f"
      fi
    done'
}

# Print managed files whose router copy differs from the state file.
# Files with no entry in the state file are new to the repo and are skipped.
drifted() {
  local current="$1" sum path
  local -A known=()
  while read -r sum path; do
    if [[ -n $path ]]; then
      known["$path"]="$sum"
    fi
  done <"$state"
  while read -r sum path; do
    if [[ -n $path && -n ${known[$path]+set} && ${known[$path]} != "$sum" ]]; then
      printf '%s\n' "$path"
    fi
  done <<<"$current"
  return 0
}

record_state() {
  remote_sums >"$state.tmp"
  mv "$state.tmp" "$state"
}

if [[ $mode == pull ]]; then
  if [[ -z ${OPENWRT_PULL_FORCE:-} && -n "$(git status --porcelain -- "$root")" ]]; then
    printf 'openwrt-sync: %s has uncommitted changes; commit or stash them, then pull\n' "$root" >&2
    git status --short -- "$root" >&2
    exit 1
  fi

  # Fetch into a private staging folder, redact there, then copy into the
  # working tree, so real secret values never land in the repo folder.
  mkdir "$tmp/pull"
  rc=0
  printf '%s\n' "${files[@]}" |
    rsync --links --files-from=- "$host:/" "$tmp/pull/" || rc=$?
  if [[ $rc -eq 23 ]]; then
    printf 'openwrt-sync: some files were not transferred (repo-only files are expected here)\n' >&2
  elif [[ $rc -ne 0 ]]; then
    exit "$rc"
  fi

  for f in "${files[@]}"; do
    opts="$(opts_for "$f")"
    if [[ -n $opts && -f $tmp/pull/$f && ! -L $tmp/pull/$f ]]; then
      uci_secrets redact "$opts" "$f" "$tmp/pull/$f" >"$tmp/out"
      cat "$tmp/out" >"$tmp/pull/$f"
    fi
  done

  rsync --recursive --links --checksum --itemize-changes "$tmp/pull/" ./

  record_state
  printf 'openwrt-sync: pulled from %s; review with git diff, then commit\n' "$host"
  exit 0
fi

changed=""
if [[ -f $state ]]; then
  changed="$(drifted "$(remote_sums)")"
fi

if [[ $mode == sync ]]; then
  if [[ ! -f $state ]]; then
    printf 'openwrt-sync: no record of a pull (%s); run pull first\n' "$state" >&2
    exit 1
  fi
  if [[ -n $changed ]]; then
    printf 'openwrt-sync: the router changed since the last pull; pull and merge first:\n%s\n' "$changed" >&2
    exit 1
  fi
fi

# plan fails for the same reasons sync refuses, but only after the dry run,
# so the list of differences is still shown.
blocked=""
if [[ $mode == plan ]]; then
  if [[ ! -f $state ]]; then
    blocked="no record of a pull ($state); run pull first"
  elif [[ -n $changed ]]; then
    blocked="the router changed since the last pull; pull and merge first:"$'\n'"$changed"
  fi
fi

# Stage the managed files, then put the router's own secret values back in
# place of each placeholder.
mkdir "$tmp/push"
printf '%s\n' "${files[@]}" | rsync --links --files-from=- . "$tmp/push/"

for f in "${files[@]}"; do
  opts="$(opts_for "$f")"
  if [[ -z $opts || ! -f $tmp/push/$f || -L $tmp/push/$f ]]; then
    continue
  fi
  if ! grep -qF -- "$placeholder" "$tmp/push/$f"; then
    continue
  fi
  if ssh -n "${ssh_opts[@]}" "$host" "cat '/$f'" >"$tmp/remote" 2>/dev/null; then
    uci_secrets dump "$opts" "$f" "$tmp/remote" >"$tmp/map"
  else
    : >"$tmp/map"
  fi
  if ! uci_secrets restore "$opts" "$f" "$tmp/map" "$tmp/push/$f" >"$tmp/out"; then
    printf 'openwrt-sync: set the value on the router (LuCI or uci), pull, then retry\n' >&2
    exit 1
  fi
  cat "$tmp/out" >"$tmp/push/$f"
done

opts=(--links --checksum --itemize-changes --no-implied-dirs --files-from=-)
if [[ $mode == plan ]]; then
  opts+=(--dry-run)
else
  backup_dir="$backup_root/$(date -u +%Y%m%dT%H%M%SZ)"
  opts+=(--backup "--backup-dir=$backup_dir")
fi

printf '%s\n' "${files[@]}" | rsync "${opts[@]}" "$tmp/push/" "$host:/"

if [[ $mode == plan ]]; then
  printf 'openwrt-sync: plan only, nothing was written to %s\n' "$host"
  if [[ -n $blocked ]]; then
    printf 'openwrt-sync: apply would refuse: %s\n' "$blocked" >&2
    exit 1
  fi
else
  # Note the backup for openwrt-reload.sh, which restores the oldest copy of
  # each file when a reload is not confirmed.
  ssh -n "${ssh_opts[@]}" "$host" \
    "if [ -d '$backup_dir' ]; then echo '$backup_dir' >>'$backup_root/pending'; fi"
  record_state
  printf 'openwrt-sync: files copied to %s; nothing reloaded yet\n' "$host"
fi
