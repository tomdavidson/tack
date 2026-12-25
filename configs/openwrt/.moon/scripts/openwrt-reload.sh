#!/usr/bin/env bash
# .moon/scripts/openwrt-reload.sh [--no-rollback]
# Delivered by configs/openwrt. Second half of the moon `apply` task; called
# by openwrt-apply.sh after openwrt-sync.sh has copied the files.
#
# --no-rollback  reload without arming the restore timer. The same happens,
#                with a notice, when sync replaced no file (new files only):
#                there is no earlier copy to restore.
#
# Make the router apply the files that `sync` copied, with an automatic
# rollback when the router cannot be reached afterwards. Run from the
# project root (moon's default working directory).
#
#   1. Refuse unless sync has replaced files since the last confirmed reload
#      (the router-side list $OPENWRT_BACKUP_DIR/pending, written by sync).
#   2. Work out where the router will answer after the reload: find the
#      interface that owns the address we are connected to, and read that
#      interface's address from <project>/etc/config/network. Unchanged
#      address: reconnect to the same place. Changed: reconnect to the new one.
#   3. Arm a timer on the router, detached from the SSH session. When it
#      expires it copies the backed-up files back and reloads again.
#   4. Run the reload command on the router.
#   5. Open a brand-new SSH connection. Success cancels the timer and the
#      change stays. No connection before the deadline: the timer fires and
#      the router returns to the files it had before sync.
#
# The check proves SSH login works, nothing more. Files that sync created
# (rather than replaced) are not removed by a rollback. No service is
# restarted by name; the reload command decides what to reload.
#
# When the address changes, this machine needs an address in the new subnet
# before the deadline (renew the DHCP lease or reconnect the cable/WiFi).
#
# Environment:
#   OPENWRT_HOST            optional, for example root@192.168.1.1. Supplies
#                           the SSH user (default root); its address is used
#                           only when the state file is missing
#   OPENWRT_HOST_STATE      file holding the router's current address,
#                           default .openwrt-host. Written by openwrt-sync.sh,
#                           and here after a confirmed move to a new address
#   OPENWRT_SYNC_ROOT       managed folder, default etc
#   OPENWRT_BACKUP_DIR      router-side backup root, default /root/sync-backup
#   OPENWRT_RELOAD_TIMEOUT  seconds before the router rolls back, default 180
#   OPENWRT_RELOAD_CMD      command run on the router, default reload_config
set -euo pipefail

host="${OPENWRT_HOST:-}"
root="${OPENWRT_SYNC_ROOT:-etc}"
backup_root="${OPENWRT_BACKUP_DIR:-/root/sync-backup}"
timeout="${OPENWRT_RELOAD_TIMEOUT:-180}"
reload_cmd="${OPENWRT_RELOAD_CMD:-reload_config}"
pending="$backup_root/pending"

# The router's current address: the state file openwrt-sync.sh keeps. apply
# runs sync first, so the file is fresh by the time this script starts.
host_state="${OPENWRT_HOST_STATE:-.openwrt-host}"
if [[ -s $host_state ]]; then
  ssh_user="root@"
  if [[ $host == *@* ]]; then
    ssh_user="${host%@*}@"
  fi
  host="$ssh_user$(head -n 1 "$host_state")"
fi

rollback=1
for arg in "$@"; do
  case "$arg" in
    --no-rollback) rollback=0 ;;
    *)
      printf 'usage: openwrt-reload.sh [--no-rollback]\n' >&2
      exit 2
      ;;
  esac
done

if [[ -z $host ]]; then
  printf 'openwrt-reload: no router address: %s is missing and OPENWRT_HOST is not set\n' "$host_state" >&2
  exit 1
fi

if [[ ! $timeout =~ ^[0-9]+$ ]] || ((timeout < 10)); then
  printf 'openwrt-reload: OPENWRT_RELOAD_TIMEOUT must be a number of seconds, 10 or more\n' >&2
  exit 1
fi

tmp="$(mktemp -d)"

# One shared SSH connection for the steps before the reload, so a password
# is asked for once. The confirmation deliberately does not reuse it.
ssh_opts=(-o ControlMaster=auto -o "ControlPath=$tmp/ssh-%C" -o ControlPersist=60
  -o StrictHostKeyChecking=accept-new)

close_master() {
  ssh "${ssh_opts[@]}" -O exit "$host" 2>/dev/null || true
}

cleanup() {
  close_master
  rm -rf "$tmp"
}
trap cleanup EXIT

user=""
if [[ $host == *@* ]]; then
  user="${host%@*}@"
fi

# Address and port ssh really uses for this host (honours ~/.ssh/config).
ssh_cfg="$(ssh -G "$host")"
cur_addr="$(awk '$1 == "hostname" { print $2; exit }' <<<"$ssh_cfg")"
port="$(awk '$1 == "port" { print $2; exit }' <<<"$ssh_cfg")"
port="${port:-22}"

# Step 1: is there anything to roll back to?
rc=0
ssh "${ssh_opts[@]}" "$host" sh -s -- "$pending" <<'REMOTE' || rc=$?
[ -s "$1" ]
REMOTE
if [[ $rc -eq 255 ]]; then
  printf 'openwrt-reload: cannot connect to %s\n' "$host" >&2
  exit 1
elif [[ $rc -ne 0 && $rollback -eq 1 ]]; then
  rollback=0
  printf 'openwrt-reload: no file on the router was replaced, so there is nothing to restore; reloading without a rollback\n'
fi

# Without a rollback: forget the list of saved copies (the copies themselves
# stay under the backup folder), reload, done.
if [[ $rollback -eq 0 ]]; then
  rc=0
  ssh -n "${ssh_opts[@]}" "$host" "rm -f '$pending'; $reload_cmd" || rc=$?
  if [[ $rc -ne 0 ]]; then
    printf 'openwrt-reload: %s ended with status %s and no rollback is armed; check the router\n' "$reload_cmd" "$rc" >&2
    exit 1
  fi
  printf 'openwrt-reload: reloaded on %s with no rollback armed\n' "$host"
  exit 0
fi

# Step 2: which interface owns the address we are connected to?
iface="$(
  ssh "${ssh_opts[@]}" "$host" sh -s -- "$cur_addr" <<'REMOTE' || true
ip="$1"
if [ -n "${SSH_CONNECTION:-}" ]; then
  ip="$(set -- $SSH_CONNECTION; echo "$3")"
fi
for obj in $(ubus list "network.interface.*" 2>/dev/null); do
  if ubus call "$obj" status 2>/dev/null |
    jsonfilter -e '@["ipv4-address"][*].address' 2>/dev/null |
    grep -qxF "$ip"; then
    echo "${obj#network.interface.} $ip"
    break
  fi
done
REMOTE
)"

router_ip="${iface#* }"
iface="${iface%% *}"

# Addresses that interface has in the repo copy of the network config.
iface_addrs() {
  awk -v want="$1" -v q="'" '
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
    }' "$root/config/network"
}

target="$cur_addr"
if [[ -n $iface && -f $root/config/network ]]; then
  mapfile -t new_addrs < <(iface_addrs "$iface")
  if [[ ${#new_addrs[@]} -gt 0 ]]; then
    keep=0
    for a in "${new_addrs[@]}"; do
      if [[ $a == "$router_ip" ]]; then
        keep=1
      fi
    done
    if [[ $keep -eq 0 ]]; then
      target="${new_addrs[0]}"
    fi
  fi
  printf 'openwrt-reload: connected through interface %s (%s)\n' "$iface" "$router_ip"
else
  printf 'openwrt-reload: could not tell which interface this connection uses; assuming the address stays %s\n' "$cur_addr"
fi

if [[ $target == "$cur_addr" ]]; then
  printf 'openwrt-reload: the router should stay at %s\n' "$target"
else
  printf 'openwrt-reload: the router should move to %s; this machine needs an address in that subnet\n' "$target"
fi

# Step 3: arm the rollback on the router.
token="$(date +%s)-$$"
armed="$(
  ssh "${ssh_opts[@]}" "$host" sh -s -- "$pending" "$timeout" "$token" "$reload_cmd" <<'REMOTE'
pending="$1"
timeout="$2"
token="$3"
shift 3
cmd="$*"
armed="/tmp/openwrt-rollback.$token"
script="/tmp/openwrt-rollback.$token.sh"
cat >"$script" <<ROLLBACK
#!/bin/sh
sleep $timeout
rm -f "\$0"
[ -f "$armed" ] || exit 0
rm -f "$armed"
sed '1!G;h;\$!d' "$pending" | while IFS= read -r d; do
  [ -d "\$d" ] && cp -a "\$d/." /
done
rm -f "$pending"
$cmd
logger -t openwrt-sync "reload not confirmed; previous files restored"
ROLLBACK
: >"$armed"
(trap "" HUP; exec sh "$script") </dev/null >/dev/null 2>&1 &
echo armed
REMOTE
)"

if [[ $armed != armed ]]; then
  printf 'openwrt-reload: could not arm the rollback on the router; nothing was reloaded\n' >&2
  exit 1
fi
printf 'openwrt-reload: rollback armed; the router restores the previous files in %ss unless confirmed\n' "$timeout"

# Step 4: reload.
rc=0
ssh -n "${ssh_opts[@]}" "$host" "$reload_cmd" || rc=$?
if [[ $rc -eq 127 ]]; then
  ssh -n "${ssh_opts[@]}" "$host" "rm -f /tmp/openwrt-rollback.$token" || true
  printf 'openwrt-reload: %s was not found on the router; nothing was reloaded and the rollback was cancelled\n' "$reload_cmd" >&2
  exit 1
fi
close_master
sleep 3

# Step 5: confirm over a brand-new connection, before the router's timer.
confirm_opts=(-o ControlPath=none -o ConnectTimeout=5 -p "$port")
if [[ $target == "$cur_addr" ]]; then
  dest="$host"
else
  # Same router, new address: reuse the host key already known for the old one.
  confirm_opts+=(-o "HostKeyAlias=$cur_addr" -o CheckHostIP=no)
  dest="${user}${target}"
fi

deadline=$((SECONDS + timeout - timeout / 6 - 3))
result=""
waiting=0
while ((SECONDS < deadline)); do
  if timeout 3 bash -c "exec 3<>/dev/tcp/$target/$port" 2>/dev/null; then
    result="$(
      ssh "${confirm_opts[@]}" "$dest" sh -s -- "$token" "$pending" <<'REMOTE' || true
armed="/tmp/openwrt-rollback.$1"
if [ -f "$armed" ]; then
  rm -f "$armed" "$2"
  echo confirmed
else
  echo late
fi
REMOTE
    )"
    if [[ $result == confirmed || $result == late ]]; then
      break
    fi
  elif [[ $waiting -eq 0 ]]; then
    waiting=1
    printf 'openwrt-reload: waiting for %s port %s (renew this machine'"'"'s address if the subnet changed)\n' "$target" "$port"
  fi
  sleep 2
done

if [[ $result == confirmed ]]; then
  printf 'openwrt-reload: confirmed on %s; the change stays\n' "$target"
  if [[ $target != "$cur_addr" ]]; then
    printf '%s\n' "$target" >"$host_state"
    printf 'openwrt-reload: recorded %s as the router address in %s\n' "$target" "$host_state"
  fi
  exit 0
fi

printf 'openwrt-reload: not confirmed; the router restores the previous files and reloads\n' >&2
printf 'openwrt-reload: afterwards run pull, then either `git restore %s` to keep your change in the repo or commit to accept the old state\n' "$root" >&2
exit 1
