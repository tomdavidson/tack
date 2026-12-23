#!/usr/bin/env bash
# tack.sh - apply tack packages to a consumer repo
# Lives at the tack repo root.
# Usage: ./tack.sh [--dry-run] [--target DIR] [<package-path>...]
#
# Control file (single source of runtime configuration):
#   <tack>/tackrc-defaults.yml deep-merged with <consumer>/tackrc.yml.
#   The merged result is the runtime controller and the default tera context.
#   Missing consumer file is fine; missing defaults file is a hard error.
#
# Package selection (no CLI args):
#   pkgs:           list of path globs relative to $TACK_ROOT (e.g. "configs/*", "scripts")
#   overrides:      map keyed by package path. overrides.<pkg>.exclude is a
#                   list of shell-glob patterns. A package whose exclude
#                   contains "**" is subtracted from the resolved pkgs list
#                   (whole-package opt-out). Other patterns filter individual
#                   files within the package.
#   pkgs_metadata:  mapping keyed by package path; the matching subtree is
#                   exposed to tera as `.pkg` per render.
#
# Per-package context (optional):
#   <pkg>/tack.yml is an optional context file. It declares parameters
#   that cannot be derived from filename and path: render vars source,
#   concat/merge target overrides, link.unfold dirs, mode rules
#   (link vs copy) for non-content-marker files, and ignore/prune lists.
#   If omitted, every target is derived by stripping the dispatch marker
#   from the source basename and writing into the same relative path
#   under TARGET.
#
# ignore vs prune (both package-relative globs, both package contracts
# that apply under CLI selection too):
#   ignore:  per-file filter; each skipped file is logged. For a handful
#            of files (toolchains.yml, *.local.*).
#   prune:   subtrees find(1) never descends into; logged once per
#            pattern. For runtime state that exists in a dev checkout but
#            must never reach a consumer (moon's cache/, hooks/). A
#            trailing /* or /** is stripped; the rest is a find -path glob.
#
# Mode rules (link vs copy):
#   tack.yml `mode` is an ordered list of single-key entries; each value
#   is a glob string or list of globs. First match wins. Example:
#     mode:
#       - copy: ".github/**"
#       - copy: [".moon/**/*.yml", "oxlintrc.json"]
#       - link: "**"
#   Consumer tackrc.yml may prepend rules per-package via
#   overrides.<pkg>.mode using the same shape; consumer rules are
#   evaluated before package rules. Filename marker .copy. is the next
#   fallback. Default is link.
#
# Dispatch (content markers always win over mode rules):
#   *.tera.*           render via tera (target = strip_marker(src))
#   *.concat.*         append to target (default = strip_marker(src),
#                      override via tack.yml files.<src>.target; signature-dedup)
#   *.merge.json       deep-merge into target via yq (default = strip_marker(src),
#                      override via tack.yml files.<src>.target)
#   *.merge.yml|.yaml  deep-merge into target via yq (default = strip_marker(src),
#                      override via tack.yml files.<src>.target)
#   *.merge.toml       deep-merge into target via yq (default = strip_marker(src),
#                      override via tack.yml files.<src>.target)
#   *.copy.*           copy verbatim (target = strip_marker(src)); also
#                      treated as a fallback signal by resolve_mode
#   everything else    routed by resolve_mode: copy or link (default)
#
# Dependencies:
#   proto is the only hard prerequisite. yq and tera are provisioned by
#   proto from <tack>/configs/common/.prototools (never from the consumer:
#   the consumer's .prototools does not exist until tack has run).
#   TACK_SKIP_BOOTSTRAP=1, or a TACK_ROOT with no pinfile (the bats
#   fixtures), falls back to whatever yq/tera are on PATH.

set -euo pipefail

# Recursive ** in globs and dotfile matching are required for
# overrides.<pkg>.exclude patterns like "**" or ".prototools".
shopt -s globstar dotglob nullglob extglob

# Static fallback when not running from a git checkout (e.g. release tarball).
# Bump on tagged release.
TACK_VERSION_FALLBACK="1.0.0" # x-release-please-version

# Diagnostic EXIT trap: any nonzero exit (including silent set -e
# aborts that might otherwise vanish inside command substitution)
# prints status, line, and command before the shell dies. Cleans up
# any tack-err side files left by resolve_pkgs.
# _TACK_CLEANUPS holds newline-separated paths to remove on exit.
# Inner functions push paths via tack_cleanup_add instead of registering
# their own EXIT traps (which would clobber this diagnostic trap).
_TACK_CLEANUPS=""
tack_cleanup_add() {
  _TACK_CLEANUPS="${_TACK_CLEANUPS}$1
"
}
_tack_on_exit() {
  _rc=$?
  if [ "$_rc" -ne 0 ]; then
    printf '[tack] aborted: exit=%d line=%d cmd=%s\n' \
      "$_rc" "${BASH_LINENO[0]:-0}" "${BASH_COMMAND:-?}" >&2
  fi
  [ -n "${TACK_ERR_FILE:-}" ] && rm -f "$TACK_ERR_FILE"
  if [ -n "$_TACK_CLEANUPS" ]; then
    printf '%s' "$_TACK_CLEANUPS" | while IFS= read -r _p; do
      [ -n "$_p" ] && rm -rf "$_p"
    done
  fi
  return $_rc
}
trap _tack_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Shell discipline (mandatory under set -eu):
#
# 1. Never end a function, subshell, or while/for body on a bare
#    `cmd1 && cmd2` or `cmd1 || cmd2` standalone statement. If cmd1
#    fails, set -e fires and aborts the parent SILENTLY because
#    command substitution swallows the message. Use an explicit
#    `if cmd1; then cmd2; fi` instead, or terminate with `:` / a
#    `return 0`.
#
# 2. Inside `var=$(fn)`, any nonzero exit from fn aborts the parent
#    with no diagnostic. Functions called in command substitution
#    must return 0 except on conditions the caller is prepared to
#    distinguish; signal errors via stdout sentinels or a side file,
#    not via `die` (die's stderr survives but the silent set -e
#    abort happens first if any prior command in fn returned 1).
#
# 3. Conditional contexts (`if`, `while`, `||`, `&&` as the test of
#    a compound) suppress set -e for the tested command; standalone
#    statements do not. When in doubt, wrap in `if`.

TACK_ROOT="${TACK_ROOT:-$(cd "$(dirname "$0")" && pwd)}"
DRY_RUN=0
FORCE_OVERWRITE=0
TARGET="$PWD"
TACK_CONSUMER_ROOT="${TACK_CONSUMER_ROOT:-}"
MERGED_TACKRC=""
CURRENT_PKG_CTX=""

log() { printf '[tack] %s\n' "$*" >&2; }
die() {
  printf '[tack] error: %s\n' "$*" >&2
  exit 1
}

run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run]'
    for a in "$@"; do printf ' %s' "$a"; done
    printf '\n'
    return 0
  fi
  "$@"
}

require_bin() {
  command -v "$1" > /dev/null 2>&1 || die "$1 not found on PATH ($2)"
}

# ---- dependency bootstrap ------------------------------------------------
# proto is required. yq and tera are installed by proto at the versions
# pinned in tack's own configs/common/.prototools, so consumers never
# install them by hand and never pick up the wrong yq (Python yq is a
# different tool with the same name).
TACK_PINFILE_DIR="$TACK_ROOT/configs/common"
YQ=""
TERA=""

require_proto() {
  command -v proto > /dev/null 2>&1 && return 0
  printf '[tack] error: proto not found on PATH.\n' >&2
  printf '[tack] tack uses proto to provision yq and tera (pinned in configs/common/.prototools).\n' >&2
  printf '[tack] Install proto:\n' >&2
  printf '[tack]   curl -fsSL https://moonrepo.dev/install/proto.sh | bash\n' >&2
  printf '[tack] then open a new shell, or for this session:\n' >&2
  # Literal text for the user to paste; nothing should expand here.
  # shellcheck disable=SC2016
  printf '[tack]   export PATH="${PROTO_HOME:-$HOME/.proto}/bin:$PATH"\n' >&2
  printf '[tack] Docs: https://moonrepo.dev/docs/proto/install\n' >&2
  exit 1
}

# proto >= 0.63 ignores [plugins], [settings], and version pins for
# non-builtin tools in untrusted configs. configs/common/.prototools has
# all three, so without trust `proto install` silently installs nothing.
# Trust is recorded by path. Older proto has no `trust` subcommand and
# needs nothing. proto auto-trusts when CI is set.
proto_trust_pinfile() {
  [ -n "${CI:-}" ] && return 0
  if proto trust --help > /dev/null 2>&1; then
    proto trust "$TACK_PINFILE_DIR/.prototools" > /dev/null 2>&1 \
      || die "proto trust failed for $TACK_PINFILE_DIR/.prototools"
  fi
  return 0
}

# proto has no --config flag; config is discovered from cwd. Run every
# proto call from the pinfile dir with -c local so the consumer's or the
# user's other .prototools cannot change which versions tack gets.
proto_in_pinfile_dir() {
  (cd "$TACK_PINFILE_DIR" && proto -c local "$@")
}

# PATH fallback: used when TACK_SKIP_BOOTSTRAP=1 or when TACK_ROOT has no
# pinfile (bats fixture roots). type -P, not command -v: the yq/tera
# wrapper functions below would otherwise shadow the lookup.
resolve_deps_from_path() {
  YQ=$(type -P yq || true)
  TERA=$(type -P tera || true)
  [ -n "$YQ" ] || die "yq not found on PATH (install Go yq from https://github.com/mikefarah/yq, or unset TACK_SKIP_BOOTSTRAP to let proto install it)"
  [ -n "$TERA" ] || die "tera not found on PATH (install with: cargo install tera-cli, or unset TACK_SKIP_BOOTSTRAP to let proto install it)"
}

require_core_deps() {
  if [ "${TACK_SKIP_BOOTSTRAP:-0}" = "1" ]; then
    resolve_deps_from_path
    return 0
  fi
  if [ ! -f "$TACK_PINFILE_DIR/.prototools" ]; then
    log "no pinfile at $TACK_PINFILE_DIR/.prototools; using yq/tera from PATH"
    resolve_deps_from_path
    return 0
  fi
  require_proto
  YQ=$(proto_in_pinfile_dir bin yq 2> /dev/null || true)
  TERA=$(proto_in_pinfile_dir bin tera 2> /dev/null || true)
  if [ ! -x "$YQ" ] || [ ! -x "$TERA" ]; then
    proto_trust_pinfile
    # One tool per call: `proto install <tool> [version]` treats a second
    # positional as a version spec, so `proto install yq tera` fails with
    # "Failed to resolve tera to a valid supported version for yq".
    log "proto install yq, tera (from configs/common/.prototools)"
    for tool in yq tera; do
      proto_in_pinfile_dir install "$tool" > /dev/null \
        || die "proto could not install $tool; run: (cd $TACK_PINFILE_DIR && proto install $tool)"
    done
    YQ=$(proto_in_pinfile_dir bin yq) || die "proto bin yq failed"
    TERA=$(proto_in_pinfile_dir bin tera) || die "proto bin tera failed"
  fi
  [ -x "$YQ" ] || die "yq binary not executable: $YQ"
  [ -x "$TERA" ] || die "tera binary not executable: $TERA"
}

# ---- sandboxed helper execution (ADR-0008) ------------------------------
# tack.sh itself runs on the host. Everything else it executes (yq, tera,
# tack.yml `post:` command lines) runs through bwrap-run when a sandbox is
# possible, so a tampered pinfile or manifest inside a writable .tack
# cannot run code on the host. Possible means: inside a devenv shell
# (DEVENV_ROOT set; the bwrap on PATH is then the consumer's pinned
# pkgs.bubblewrap per ADR-0007, not a system copy installed for Flatpak),
# bwrap able to create a user namespace, not already inside a sandbox,
# and this checkout is the consumer's .tack (the bats fixture roots live
# in /tmp, which the sandbox hides). A fresh clone's first run is outside
# devenv and runs direct; no dependency code has executed at that point.
# Any run outside the devenv shell is likewise direct. A host whose
# kernel blocks unprivileged userns (Ubuntu 23.10+/Neon without the
# bwrap-apparmor profile) also runs direct: tack.sh must work before any
# host setup, so the sandbox is best-effort here and mandatory only in
# the devenv wrappers. TACK_SANDBOX=0 forces direct execution.
#
# BWRAP_STRICT: tack.sh never writes into TACK_ROOT, so the whole .tack
# can stay read-only for these calls; strict mode also skips the dev-root
# notice bwrap-run would otherwise print per invocation.
TACK_SBX=""
tack_sandbox_init() {
  [ "${TACK_SANDBOX:-1}" != "0" ] || return 0
  [ -z "${BWRAP_ACTIVE:-}" ] || return 0
  [ -n "${DEVENV_ROOT:-}" ] || return 0
  command -v bwrap > /dev/null 2>&1 || return 0
  bwrap_run="$TACK_ROOT/configs/devenv/bwrap-run.sh"
  [ -x "$bwrap_run" ] || return 0
  consumer_abs=$(cd "$TACK_CONSUMER_ROOT" 2> /dev/null && pwd) || return 0
  consumer_tack=$(realpath "$consumer_abs/.tack" 2> /dev/null || true)
  if [ -z "$consumer_tack" ] || [ "$consumer_tack" != "$(realpath "$TACK_ROOT")" ]; then
    return 0
  fi
  if ! bwrap --unshare-user --ro-bind / / true > /dev/null 2>&1; then
    log "bwrap cannot create a user namespace on this host; helpers run unsandboxed (see docs/bwrap.md, bwrap-apparmor install)"
    return 0
  fi
  # The sandbox /tmp is a private tmpfs: keep scratch files where the
  # sandboxed helpers can see them. mktemp -t honours TMPDIR.
  sbx_tmp=$(mktemp -d "$consumer_abs/.tack-tmp.XXXXXX")
  tack_cleanup_add "$sbx_tmp"
  export TMPDIR=$sbx_tmp
  export BWRAP_REPO_ROOT=$consumer_abs
  export BWRAP_STRICT=1
  TACK_SBX=$bwrap_run
  log "helpers (yq, tera, post) run sandboxed via bwrap-run"
}

# sbx CMD [ARGS] -- run CMD through bwrap-run when the sandbox is active,
# otherwise directly. Absolute paths are exec'd verbatim by bwrap-run;
# bare names resolve through its proto/shim/PATH chain.
sbx() {
  if [ -n "$TACK_SBX" ]; then
    "$TACK_SBX" "$@"
  else
    "$@"
  fi
}

# Shadow the bare commands so existing call sites stay untouched.
yq() { sbx "$YQ" "$@"; }
tera() { sbx "$TERA" "$@"; }
# ---- end dependency bootstrap -------------------------------------------

# ---- protected consumer paths (ADR-0008) --------------------------------
# Consumer files the host executes outside any sandbox. Only sources that
# are themselves read-only inside the sandbox (configs/devenv/**, *.nix)
# may produce them, so a writable package manifest cannot redirect its
# content there through files.<src>.target, path_prefix, or mode rules.
protected_target() {
  case "$1" in
    .envrc | devenv.nix | devenv.yaml | devenv.lock | flake.nix | flake.lock) return 0 ;;
    nix | nix/* | .git | .git/* | .tack | .tack/*) return 0 ;;
    ../* | */../* | */.. | /*) return 0 ;;
  esac
  return 1
}

pinned_source() {
  case "$1" in
    "$TACK_ROOT"/configs/devenv/*) return 0 ;;
    *.nix) return 0 ;;
  esac
  return 1
}

# guard_target SRC TARGET_REL -- die unless TARGET_REL is unprotected or
# SRC is a pinned (read-only in the sandbox) source.
guard_target() {
  g_src=$1
  g_rel=$2
  protected_target "$g_rel" || return 0
  if pinned_source "$g_src"; then
    return 0
  fi
  die "refusing to write protected consumer path '$g_rel' from ${g_src#"$TACK_ROOT"/}: only configs/devenv and *.nix sources may produce host-executed files (ADR-0008)"
}

strip_marker() {
  sm_s=$1
  for sm_m in tera copy concat merge; do
    case "$sm_s" in
      *".$sm_m."*) sm_s="${sm_s%%."$sm_m".*}.${sm_s#*."$sm_m".}" ;;
    esac
  done
  printf '%s\n' "$sm_s"
}
rel_in_pkg() { printf '%s\n' "${1#"$2"/}"; }

load_tackrc() {
  defaults="$TACK_ROOT/tackrc-defaults.yml"
  consumer="$TACK_CONSUMER_ROOT/tackrc.yml"
  [ -f "$defaults" ] || die "$defaults missing; tack repo is incomplete"
  rc_dir=$(mktemp -d -t tack-rc.XXXXXX)
  MERGED_TACKRC="$rc_dir/tackrc.yml"
  tack_cleanup_add "$rc_dir"
  if [ -f "$consumer" ]; then
    # shellcheck disable=SC2016
    yq ea '. as $i ireduce ({}; . * $i)' "$defaults" "$consumer" > "$MERGED_TACKRC"
  else
    cp "$defaults" "$MERGED_TACKRC"
  fi
}

# rc_list KEY -- newline-separated entries from a top-level list in the
# merged tackrc, or empty if the key is missing/empty.
rc_list() {
  key=$1
  yq -r ".${key}[]?" "$MERGED_TACKRC" 2> /dev/null || true
}

# pkg_excludes PKG -- newline-separated shell-glob patterns from
# overrides.<PKG>.exclude in the merged tackrc, or empty.
# Patterns are evaluated relative to the package directory.
# Supports ** for recursive match (globstar enabled at script top).
pkg_excludes() {
  pkg=$1
  yq -r ".overrides[\"$pkg\"].exclude[]?" "$MERGED_TACKRC" 2> /dev/null || true
}

# manifest_ignores MANIFEST -- newline-separated shell-glob patterns from
# the package's tack.yml `ignore:` list. Same shell-glob semantics as
# overrides.<pkg>.exclude in tackrc.yml, but declared by the package itself
# so every consumer inherits them automatically. Patterns are evaluated
# relative to the package directory and unioned with consumer excludes.
# Package ignores express the package's own contract; they apply even
# when the package is CLI-selected (consumer excludes do not).
# manifest_has_key MANIFEST KEY -- fast pre-check before spawning yq: exit 0
# only when MANIFEST is non-empty and mentions KEY.
manifest_has_key() {
  [ -s "$1" ] && grep -Fq "$2" "$1"
}

manifest_ignores() {
  manifest=$1
  manifest_has_key "$manifest" "ignore" || return 0
  # Validate shape: ignore must be a sequence (or absent/null). A scalar
  # like the common YAML mistake
  #   ignore:
  #     a.yml
  #     b.yml
  # parses as the single string "a.yml b.yml" and would silently match
  # nothing. Fail loudly so the author fixes the YAML instead of
  # wondering why excludes did not apply.
  tag=$(yq -r '.ignore | tag' "$manifest" 2> /dev/null || printf '!!null')
  case "$tag" in
    '!!seq' | '!!null') ;;
    *)
      die "$manifest: ignore must be a YAML list (sequence) of glob strings, got $tag"
      ;;
  esac
  yq -r '.ignore[]?' "$manifest" 2> /dev/null || true
}

# manifest_prune MANIFEST -- newline-separated globs from the package's
# tack.yml `prune:` list, validated as a sequence like `ignore:`.
manifest_prune() {
  manifest=$1
  manifest_has_key "$manifest" "prune" || return 0
  tag=$(yq -r '.prune | tag' "$manifest" 2> /dev/null || printf '!!null')
  case "$tag" in
    '!!seq' | '!!null') ;;
    *)
      die "$manifest: prune must be a YAML list (sequence) of glob strings, got $tag"
      ;;
  esac
  yq -r '.prune[]?' "$manifest" 2> /dev/null || true
}

# build_prune PKG_DIR PATTERNS [QUIET] -- fills the global PRUNE_ARGS array
# with find(1) clauses for PATTERNS (newline-separated prune globs). A
# trailing /* or /** names the directory itself. Globs are passed to
# find -path, so `**/node_modules` and `cache` both work. Logs each
# pattern once unless QUIET=1 (the content-marker passes stay silent;
# the link/copy pass logs).
PRUNE_ARGS=()
build_prune() {
  bp_pkg=$1
  bp_patterns=$2
  bp_quiet=${3:-0}
  PRUNE_ARGS=()
  [ -n "$bp_patterns" ] || return 0
  while IFS= read -r pat; do
    [ -n "$pat" ] || continue
    d=$pat
    case "$d" in
      */'**') d=${d%/\*\*} ;;
      */'*') d=${d%/\*} ;;
    esac
    d=${d%/}
    [ -n "$d" ] || continue
    if [ "$bp_quiet" -ne 1 ]; then
      log "prune: $pat"
    fi
    PRUNE_ARGS+=(-path "$bp_pkg/$d" -prune -o)
  done << EOF
$bp_patterns
EOF
  :
}

# glob_match PATTERN STRING -- exit 0 if STRING matches PATTERN as a shell
# glob. Centralizes the one place where we deliberately let `case` expand an
# unquoted variable as a glob: tack mode/exclude rules are trusted
# YAML-sourced patterns, not arbitrary input. Keeping a single suppression
# site here removes SC2254 from the three callers.
#
# Matching policy:
#   - PATTERN containing '/' is matched against the full STRING (relative
#     path), so 'src/debug/*.sh' targets that exact subtree.
#   - PATTERN with no '/' is matched against STRING and, if that fails,
#     against basename(STRING). This is the gitignore-style expectation
#     that '*.local.sh' should match a file with that name anywhere in
#     the package tree, since bash's `*` does not cross '/'.
glob_match() {
  pat=$1
  s=$2
  # shellcheck disable=SC2254
  case "$s" in
    $pat) return 0 ;;
  esac
  # Gitignore-style **/ semantics: '**/' means zero or more directories.
  # Bash globstar requires at least one component, so sub/**/*.yml does
  # not match sub/b.yml. Retry with **/ stripped (once, anywhere it
  # appears) to cover the zero-directory case.
  case "$pat" in
    *'**/'*)
      alt=${pat//\*\*\//}
      # shellcheck disable=SC2254
      case "$s" in
        $alt) return 0 ;;
      esac
      ;;
  esac
  case "$pat" in
    */*) return 1 ;;
  esac
  base=${s##*/}
  # shellcheck disable=SC2254
  case "$base" in
    $pat) return 0 ;;
  esac
  return 1
}

# path_excluded REL_PATH PATTERNS -- exit 0 if REL_PATH matches any
# newline-separated shell-glob in PATTERNS. Patterns are matched against
# the full package-relative path.
path_excluded() {
  rel=$1
  patterns=$2
  [ -n "$patterns" ] || return 1
  printf '%s\n' "$patterns" | while IFS= read -r pat; do
    [ -n "$pat" ] || continue
    if glob_match "$pat" "$rel"; then
      printf 'match\n'
      break
    fi
  done | grep -q match
}

# expand_glob PATTERN -- echoes matching directories under $TACK_ROOT, one
# per line. Path-shaped globs are resolved relative to $TACK_ROOT.
# Literals (no wildcards) that don't resolve to a directory return nothing.
expand_glob() {
  pat=$1
  (
    cd "$TACK_ROOT" || exit 0
    # PAT must remain unquoted so the shell performs pathname expansion
    # using globstar/dotglob/nullglob set at script top. Patterns originate
    # from the merged tackrc (trusted), not from end-user input. compgen -G
    # was tried and changed semantics enough to break literal and glob
    # resolution for nested package paths.
    # shellcheck disable=SC2086
    for entry in $pat; do
      if [ -d "$entry" ]; then
        printf '%s\n' "$entry"
      fi
    done
    :
  )
}

has_glob_chars() {
  case "$1" in
    *'*'* | *'?'* | *'['*) return 0 ;;
    *) return 1 ;;
  esac
}

# pat_match_any PATTERN LIST -- echoes lines from LIST (newline-separated)
# that case-match PATTERN. PATTERN is a shell glob (e.g. configs/*).
pat_match_any() {
  pat=$1
  list=$2
  printf '%s\n' "$list" | while IFS= read -r p; do
    [ -n "$p" ] || continue
    if glob_match "$pat" "$p"; then
      printf '%s\n' "$p"
    fi
  done
}

# in_list NEEDLE LIST -- exit 0 if NEEDLE appears as a whole line in LIST.
in_list() {
  needle=$1
  list=$2
  printf '%s\n' "$list" | grep -Fxq -- "$needle"
}

# resolve_pkgs -- echoes the final newline-separated list of package paths
# from pkgs/pkgs_exclude in the merged tackrc. Hard-errors (via die) if a
# literal pkg entry does not resolve to a directory.
resolve_pkgs() {
  raw_pkgs=$(rc_list pkgs)
  # Whole-package exclusion is expressed as overrides.<pkg>.exclude == ["**"].
  # Any package key whose exclude array contains the literal "**" is added
  # to the subtraction list. File-level patterns (anything other than "**")
  # are handled later by iterate_files / link_package, not here.
  raw_excl=$(yq -r '.overrides | to_entries[]? | select((.value.exclude // []) | contains(["**"])) | .key' "$MERGED_TACKRC" 2> /dev/null || true)

  # Loops use while-read instead of `for pat in $raw_pkgs` so the unquoted
  # patterns (`configs/*`, `configs/exp-*`) are NOT pathname-expanded against
  # the script's CWD before reaching expand_glob. expand_glob handles its own
  # cd into TACK_ROOT before letting the shell expand.

  selected=""
  missing_lit=""
  while IFS= read -r pat; do
    [ -n "$pat" ] || continue
    matches=$(expand_glob "$pat")
    if [ -z "$matches" ]; then
      if has_glob_chars "$pat"; then
        continue
      else
        missing_lit="${missing_lit}${pat}
"
        continue
      fi
    fi
    selected="${selected}${matches}
"
  done << EOF
$raw_pkgs
EOF

  if [ -n "$missing_lit" ]; then
    first=$(printf '%s' "$missing_lit" | awk 'NF{print; exit}')
    printf 'missing_literal:%s\n' "$first" > "$TACK_ERR_FILE"
    return 0
  fi

  if [ -n "$selected" ]; then
    selected=$(printf '%s' "$selected" | awk 'NF && !seen[$0]++')
  fi

  if [ -n "$raw_excl" ] && [ -n "$selected" ]; then
    excl_expanded=""
    while IFS= read -r pat; do
      [ -n "$pat" ] || continue
      m=$(pat_match_any "$pat" "$selected")
      [ -n "$m" ] && excl_expanded="${excl_expanded}${m}
"
    done << EOF
$raw_excl
EOF
    if [ -n "$excl_expanded" ]; then
      excl_expanded=$(printf '%s' "$excl_expanded" | awk 'NF && !seen[$0]++')
      filtered=""
      while IFS= read -r p; do
        [ -n "$p" ] || continue
        in_list "$p" "$excl_expanded" && continue
        filtered="${filtered}${p}
"
      done << EOF
$selected
EOF
      selected=$filtered
    fi
  fi

  if [ -n "$selected" ]; then
    printf '%s' "$selected" | awk 'NF'
  fi
  return 0
}

# pkg_metadata_ctx PKG -- writes a per-render tera context file by adding
# `.pkg = .pkgs_metadata[<pkg>] // {}` to the merged tackrc. Echoes path.
pkg_metadata_ctx() {
  pkg=$1
  ctx_dir=$(mktemp -d -t tack-pkgctx.XXXXXX)
  ctx="$ctx_dir/ctx.yml"
  yq ".pkg = (.pkgs_metadata[\"$pkg\"] // {})" "$MERGED_TACKRC" > "$ctx"
  printf '%s' "$ctx"
}

manifest_get() {
  manifest=$1
  src_rel=$2
  field=$3
  if ! manifest_has_key "$manifest" "$src_rel" || ! manifest_has_key "$manifest" "$field"; then
    printf ''
    return 0
  fi
  yq -r ".files[\"$src_rel\"].$field // \"\"" "$manifest"
}

manifest_unfold() {
  manifest=$1
  manifest_has_key "$manifest" "unfold" || return 0
  yq -r '.link.unfold[]?' "$manifest"
}

# manifest_path_prefix MANIFEST -- echoes the package's path_prefix
# (top-level scalar in tack.yml) or empty string. The prefix is
# prepended to every derived target_rel in the package and is the
# -t suffix for lnko in link mode. files.<src>.target overrides bypass
# this prefix entirely.
manifest_path_prefix() {
  manifest=$1
  if ! manifest_has_key "$manifest" "path_prefix"; then
    printf ''
    return 0
  fi
  yq -r '.path_prefix // ""' "$manifest"
}

# manifest_no_overwrite MANIFEST SRC_REL -- exit 0 if files.<src>.overwrite
# is false in MANIFEST. Used by every per-file dispatch path to short-circuit
# when target already exists, so the consumer's edits aren't overwritten
# on subsequent runs. First run still creates the target.
manifest_no_overwrite() {
  manifest=$1
  src_rel=$2
  manifest_has_key "$manifest" "$src_rel" || return 1
  manifest_has_key "$manifest" "overwrite" || return 1
  # WARNING: do NOT use `// true` here. jq's alternative operator triggers
  # when the LHS is null OR false, so `false // true` evaluates to `true`,
  # masking the very value we're trying to detect. Read the raw value and
  # match the literal string. Missing keys yield "null", which falls through.
  v=$(yq -r ".files[\"$src_rel\"].overwrite" "$manifest")
  [ "$v" = "false" ]
}

# seeded DEST MANIFEST SRC_REL -- exit 0 when DEST must be left alone: the
# manifest says files.<src>.overwrite: false, DEST exists, and DEST is a
# regular file the consumer may have edited. A symlink never counts as
# seeded: a link into the .tack package tree (from an older link-mode
# apply) holds no consumer edits, so it is replaced by a real copy.
# --overwrite disables the check entirely (re-seed, discarding edits).
seeded() {
  s_dest=$1
  s_manifest=$2
  s_rel=$3
  [ "$FORCE_OVERWRITE" -eq 0 ] || return 1
  [ -e "$s_dest" ] || return 1
  [ ! -L "$s_dest" ] || return 1
  manifest_no_overwrite "$s_manifest" "$s_rel"
}

# apply_prefix REL -- echoes REL with CURRENT_PKG_PATH_PREFIX prepended
# when set; otherwise echoes REL unchanged. Centralizes the one place
# where derived target paths get prefixed.
apply_prefix() {
  rel=$1
  if [ -n "${CURRENT_PKG_PATH_PREFIX:-}" ]; then
    printf '%s/%s' "$CURRENT_PKG_PATH_PREFIX" "$rel"
  else
    printf '%s' "$rel"
  fi
}

emit_mode_rules() {
  src=$1
  manifest_has_key "$src" "mode" || return 0
  # shellcheck disable=SC2016
  yq -r '.mode[]? | to_entries | .[0] | ((select(.value | tag == "!!str") | .key + "\t" + .value), (select(.value | tag == "!!seq") | .key as $k | .value[] | $k + "\t" + .))' "$src" 2> /dev/null || true
}

manifest_mode_rules() {
  emit_mode_rules "$1"
}

consumer_mode_rules() {
  pkg=$1
  [ -f "$MERGED_TACKRC" ] || return 0
  yq -r "(.overrides[\"$pkg\"].mode // [])[]? | to_entries | .[0] | ((select(.value | tag == \"!!str\") | .key + \"\\t\" + .value), (select(.value | tag == \"!!seq\") | .key as \$k | .value[] | \$k + \"\\t\" + .))" "$MERGED_TACKRC" 2> /dev/null || true
}

match_mode_rules() {
  rel=$1
  rules=$2
  [ -n "$rules" ] || return 0
  printf '%s\n' "$rules" | while IFS=$'\t' read -r action pat; do
    [ -n "$action" ] || continue
    [ -n "$pat" ] || continue
    if glob_match "$pat" "$rel"; then
      printf '%s\n' "$action"
      break
    fi
  done
}

resolve_mode() {
  rel=$1
  m=$(match_mode_rules "$rel" "${CURRENT_PKG_CONSUMER_MODE:-}")
  if [ -n "$m" ]; then
    printf '%s' "$m"
    return 0
  fi
  m=$(match_mode_rules "$rel" "${CURRENT_PKG_MODE:-}")
  if [ -n "$m" ]; then
    printf '%s' "$m"
    return 0
  fi
  case "$(basename "$rel")" in
    *.copy.*)
      printf 'copy'
      return 0
      ;;
  esac
  printf 'link'
}

# materialize DEST -- if DEST is a symlink (typically into the .tack
# package tree from an earlier link-mode apply), replace it with a regular
# file holding the same content. copy/render/concat must write to the
# consumer, never through a link into the package source: cp onto a
# symlink follows it ("are the same file" at best, silently overwriting
# the package file at worst), and tera --out / >> do the same.
materialize() {
  m_dest=$1
  [ -L "$m_dest" ] || return 0
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run] replace symlink %s with a regular file\n' "$m_dest"
    return 0
  fi
  if [ -f "$m_dest" ]; then
    m_tmp=$(mktemp)
    cat "$m_dest" > "$m_tmp"
    rm -f "$m_dest"
    mv "$m_tmp" "$m_dest"
  else
    rm -f "$m_dest"
  fi
}

copy_pkg_file() {
  src=$1
  pkg_dir=$2
  target=$3
  src_rel=$(rel_in_pkg "$src" "$pkg_dir")
  override=$(manifest_get "${CURRENT_PKG_MANIFEST:-}" "$src_rel" target)
  if [ -n "$override" ]; then
    target_rel=$override
  else
    base=$(basename "$src_rel")
    case "$base" in
      *.copy.*) base=$(strip_marker "$base") ;;
    esac
    dir_rel=$(dirname "$src_rel")
    if [ "$dir_rel" = "." ]; then target_rel=$base; else target_rel=$dir_rel/$base; fi
    target_rel=$(apply_prefix "$target_rel")
  fi
  dest="$target/$target_rel"
  guard_target "$src" "$target_rel"
  if seeded "$dest" "${CURRENT_PKG_MANIFEST:-}" "$src_rel"; then
    log "skip (overwrite: false): $target_rel"
    return 0
  fi
  log "copy: $src_rel -> $target_rel"
  run mkdir -p "$(dirname "$dest")"
  materialize "$dest"
  run cp "$src" "$dest"
}

# abs_dir DIR -- logical absolute path of DIR. If DIR does not exist yet
# (dry-run never creates it), return it unchanged when already absolute,
# else anchor it at $PWD.
abs_dir() {
  d=$1
  if [ -d "$d" ]; then
    (cd "$d" && pwd)
  else
    case "$d" in
      /*) printf '%s\n' "$d" ;;
      *) printf '%s/%s\n' "$PWD" "$d" ;;
    esac
  fi
}

# relpath FROM_DIR TO_PATH -- TO_PATH expressed relative to FROM_DIR. Both
# absolute, no '.'/'..' components. Pure string ops on purpose: `ln -sr`
# and `realpath --relative-to` are GNU-only.
relpath() {
  from=$1
  to=$2
  up=""
  common=$from
  while [ "$common" != "/" ] && [ "$to" != "$common" ] && [ "${to#"$common"/}" = "$to" ]; do
    common=${common%/*}
    [ -n "$common" ] || common="/"
    up="${up}../"
  done
  if [ "$to" = "$common" ]; then
    printf '%s\n' "${up%/}"
  elif [ "$common" = "/" ]; then
    printf '%s%s\n' "$up" "${to#/}"
  else
    printf '%s%s\n' "$up" "${to#"$common"/}"
  fi
}

# relative_link_target SRC DEST -- the symlink text to store at DEST so it
# points at SRC, relative to DEST's directory. Consumers commit these
# links; a relative target survives clone, CI, and moving the checkout,
# an absolute one encodes this machine's filesystem.
relative_link_target() {
  rlt_src_d=${1%/*}
  [ "$rlt_src_d" != "$1" ] || rlt_src_d="."
  rlt_dest_d=${2%/*}
  [ "$rlt_dest_d" != "$2" ] || rlt_dest_d="."
  src_dir=$(abs_dir "$rlt_src_d")
  dest_dir=$(abs_dir "$rlt_dest_d")
  relpath "$dest_dir" "$src_dir/${1##*/}"
}

apply_link_or_copy() {
  pkg_dir=$1
  target=$2
  excludes=${3:-}
  link_list=$(mktemp)
  tack_cleanup_add "$link_list"
  copy_list=$(mktemp)
  tack_cleanup_add "$copy_list"
  build_prune "$pkg_dir" "${CURRENT_PKG_PRUNE:-}"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel=${f#"$pkg_dir"/}
    case "$(basename "$rel")" in
      tack.yml) continue ;;
    esac
    case "$rel" in
      *.tera.* | *.concat.* | *.merge.*) continue ;;
    esac
    if [ -n "$excludes" ] && path_excluded "$rel" "$excludes"; then
      log "exclude: $rel"
      continue
    fi
    # overwrite: false forces copy mode for unmarked files. A symlink
    # cannot hold consumer edits, so there is nothing to preserve under
    # link; coercing to copy lets copy_pkg_file enforce the
    # skip-on-exists check uniformly. A files.<src>.target override
    # does NOT force copy: links are created per file (ln -sfn), so a
    # redirected file is simply a symlink at the overridden path. The
    # link loop below resolves the override.
    if manifest_no_overwrite "${CURRENT_PKG_MANIFEST:-}" "$rel"; then
      mode=copy
    else
      mode=$(resolve_mode "$rel")
    fi
    case "$mode" in
      copy) printf '%s\n' "$rel" >> "$copy_list" ;;
      link) printf '%s\n' "$rel" >> "$link_list" ;;
      *) die "resolve_mode unexpected value: $mode (rel=$rel)" ;;
    esac
  done < <(find "$pkg_dir" ${PRUNE_ARGS[@]+"${PRUNE_ARGS[@]}"} -type f -print)

  if [ -s "$copy_list" ]; then
    while IFS= read -r rel; do
      [ -n "$rel" ] || continue
      copy_pkg_file "$pkg_dir/$rel" "$pkg_dir" "$target"
    done < "$copy_list"
  fi

  if [ -s "$link_list" ]; then
    if [ -n "${CURRENT_PKG_PATH_PREFIX:-}" ]; then
      link_target="$target/$CURRENT_PKG_PATH_PREFIX"
      run mkdir -p "$link_target"
    else
      link_target=$target
    fi
    # Per-file ln -sfn for every link. The lnko-driven directory link
    # branch was retired because lnko refuses to relink an existing
    # symlink it created on a prior run ('symlink to different package'),
    # which broke idempotent re-apply. ln -sfn is naturally idempotent:
    # it replaces an existing symlink with the same or new target.
    # link_list is already filtered by the walker (tack.yml, *.tera.*,
    # *.concat.*, *.merge.* and excludes are excluded upstream), so we
    # don't re-filter here.
    log "link: $pkg_dir -> $link_target"
    while IFS= read -r rel; do
      [ -n "$rel" ] || continue
      src="$pkg_dir/$rel"
      # files.<src>.target is consumer-root-relative and bypasses
      # path_prefix, exactly as in copy_pkg_file and render_file.
      override=$(manifest_get "${CURRENT_PKG_MANIFEST:-}" "$rel" target)
      if [ -n "$override" ]; then
        dest_rel=$override
        dest="$target/$override"
        log "link: $rel -> $dest_rel"
      else
        dest_rel="${CURRENT_PKG_PATH_PREFIX:+$CURRENT_PKG_PATH_PREFIX/}$rel"
        dest="$link_target/$rel"
      fi
      guard_target "$src" "$dest_rel"
      run mkdir -p "$(dirname "$dest")"
      link_to=$(relative_link_target "$src" "$dest")
      if [ -L "$dest" ]; then
        # Correct link already in place: leave it (quiet, idempotent).
        # A different target (e.g. an absolute path written by an earlier
        # tack) falls through and is replaced.
        if [ "$(readlink "$dest")" = "$link_to" ]; then
          continue
        fi
      elif [ -e "$dest" ] && [ "$src" -ef "$dest" ]; then
        # dest reaches src through a symlinked parent directory (legacy
        # whole-directory link). ln would abort with 'are the same file'.
        continue
      fi
      run ln -sfn "$link_to" "$dest"
    done < "$link_list"
  fi
  rm -f "$link_list" "$copy_list"
  :
}

apply_unfold() {
  pkg_dir=$1
  manifest=$2
  target=$3
  manifest_unfold "$manifest" | while IFS= read -r d; do
    [ -n "$d" ] || continue
    log "unfold: $d"
    run mkdir -p "$target/$d"
  done
}

resolve_vars_from() {
  raw=$1
  src_rel=$2
  case "$raw" in
    tackrc.yml | @consumer/tackrc.yml) printf '%s' "$MERGED_TACKRC" ;;
    /*) printf '%s' "$raw" ;;
    \~/*) printf '%s' "$HOME/${raw#\~/}" ;;
    '@tack/'*) printf '%s' "$TACK_ROOT/${raw#@tack/}" ;;
    '@consumer/'*) printf '%s' "$TACK_CONSUMER_ROOT/${raw#@consumer/}" ;;
    *) printf '%s' "$TACK_CONSUMER_ROOT/$raw" ;;
  esac
}

render_file() {
  src=$1
  pkg_dir=$2
  manifest=$3
  target=$4
  src_rel=$(rel_in_pkg "$src" "$pkg_dir")
  # files.<src>.target, when set, is consumer-target-relative and
  # bypasses the strip_marker/dirname derivation. Same shape as the
  # concat/merge target override; extended here so render/copy can
  # also escape a package's path_prefix or rename freely.
  override=$(manifest_get "$manifest" "$src_rel" target)
  if [ -n "$override" ]; then
    target_rel=$override
  else
    target_rel=$(dirname "$src_rel")/$(strip_marker "$(basename "$src")")
    target_rel=${target_rel#./}
    target_rel=$(apply_prefix "$target_rel")
  fi
  dest="$target/$target_rel"
  guard_target "$src" "$target_rel"
  if seeded "$dest" "$manifest" "$src_rel"; then
    log "skip (overwrite: false): $target_rel"
    return 0
  fi
  vars_from=$(manifest_get "$manifest" "$src_rel" vars_from)
  post=$(manifest_get "$manifest" "$src_rel" post)
  log "render: $src_rel -> $target_rel"
  run mkdir -p "$(dirname "$dest")"
  materialize "$dest"
  if [ -n "$vars_from" ]; then
    ctx=$(resolve_vars_from "$vars_from" "$src_rel")
  else
    if [ -z "${CURRENT_PKG_CTX:-}" ]; then
      CURRENT_PKG_CTX=$(pkg_metadata_ctx "$CURRENT_PKG_NAME")
    fi
    ctx="$CURRENT_PKG_CTX"
  fi
  [ -f "$ctx" ] || [ "$DRY_RUN" -eq 1 ] || die "vars_from not found: $ctx (from $src_rel)"
  # Do NOT pass --include-path. tera-cli parses every file in that
  # directory as a candidate template, so a non-template sibling
  # containing tera-shaped syntax ({#, {%, {{) crashes the render.
  # Without --include-path tera only parses the single --template
  # file. Templates that need {% include %} or {% extends %} are not
  # currently supported; if needed later, add an opt-in tack.yml flag
  # that enables --include plus a sandboxed include dir.
  # Render into scratch, post-process there, then place (ADR-0008).
  # tera and `post` run sandboxed inside devenv, and the sandbox mounts
  # host-executed consumer files (.envrc, devenv.*, flake.*, nix/)
  # read-only, so the helpers produce content and tack.sh, which already
  # passed guard_target, does the write. Scratch lives under TMPDIR, which
  # the sandbox can see (tack_sandbox_init moves it under the consumer).
  if [ "$DRY_RUN" -eq 1 ]; then
    run tera --template "$src" "$ctx" --out "$dest"
    if [ -n "$post" ]; then
      # shellcheck disable=SC2086
      run sbx $post "$dest"
    fi
    return 0
  fi
  out=$(mktemp -t tack-render.XXXXXX)
  tack_cleanup_add "$out"
  tera --template "$src" "$ctx" --out "$out"
  if [ -n "$post" ]; then
    # `post` is a package-author command line from tack.yml
    # (e.g. "prettier --write", "shfmt -w"). Word splitting is
    # intentional so authors can pass flags. Input comes from the
    # tack repo, not the consumer or end user.
    # shellcheck disable=SC2086
    sbx $post "$out"
  fi
  # mktemp creates 0600; rendered config should be readable like any
  # other checked-in file.
  chmod 0644 "$out"
  mv "$out" "$dest"
}

copy_file() {
  src=$1
  pkg_dir=$2
  target=$3
  src_rel=$(rel_in_pkg "$src" "$pkg_dir")
  target_rel=$(dirname "$src_rel")/$(strip_marker "$(basename "$src")")
  target_rel=${target_rel#./}
  dest="$target/$target_rel"
  guard_target "$src" "$target_rel"
  log "copy: $src_rel -> $target_rel"
  run mkdir -p "$(dirname "$dest")"
  materialize "$dest"
  run cp "$src" "$dest"
}

concat_append() {
  src=$1
  dest=$2
  line1=$(grep -v -E '^[[:space:]]*(#|$)' "$src" | sed -n '1p')
  line2=$(grep -v -E '^[[:space:]]*(#|$)' "$src" | sed -n '2p')
  [ -n "$line1" ] || die "concat source has no non-comment content: $src"
  if [ -n "$line2" ] \
    && awk -v a="$line1" -v b="$line2" '
       prev == a && $0 == b { found=1; exit }
       { prev=$0 }
       END { exit !found }
     ' "$dest"; then
    log "skip: signature already present in $dest"
    return 0
  fi
  printf '\n' >> "$dest"
  cat "$src" >> "$dest"
}

concat_file() {
  src=$1
  pkg_dir=$2
  manifest=$3
  target=$4
  src_rel=$(rel_in_pkg "$src" "$pkg_dir")
  concat_target=$(manifest_get "$manifest" "$src_rel" target)
  if [ -z "$concat_target" ]; then
    # Default: strip the .concat. marker from the source basename and
    # place the result in the same relative directory as the source.
    base_default=$(strip_marker "$(basename "$src_rel")")
    dir_default=$(dirname "$src_rel")
    if [ "$dir_default" = "." ]; then
      concat_target=$base_default
    else
      concat_target=$dir_default/$base_default
    fi
    concat_target=$(apply_prefix "$concat_target")
  fi
  dest="$target/$concat_target"
  guard_target "$src" "$concat_target"
  if seeded "$dest" "$manifest" "$src_rel"; then
    log "skip (overwrite: false): $concat_target"
    return 0
  fi
  log "concat: $src_rel -> $concat_target"
  materialize "$dest"
  if [ ! -f "$dest" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
      printf '[dry-run] create %s from %s\n' "$dest" "$src"
      return 0
    fi
    # Create-on-missing: mirrors merge's empty-seed behavior so concat
    # is also a create-or-update operation. No leading newline on create
    # (concat_append's leading \n separates from an existing file's last
    # line, which doesn't apply when there is no last line).
    mkdir -p "$(dirname "$dest")"
    cat "$src" > "$dest"
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run] append %s >> %s\n' "$src" "$dest"
    return 0
  fi
  concat_append "$src" "$dest"
}

merge_file() {
  src=$1
  pkg_dir=$2
  manifest=$3
  target=$4
  src_rel=$(rel_in_pkg "$src" "$pkg_dir")
  ext=${src##*.}
  case "$ext" in
    json) fmt=json ;;
    yml | yaml) fmt=yaml ;;
    toml) fmt=toml ;;
    *)
      die "$src_rel: *.merge.$ext unsupported extension"
      ;;
  esac

  merge_target=$(manifest_get "$manifest" "$src_rel" target)
  if [ -z "$merge_target" ]; then
    base_default=$(strip_marker "$(basename "$src_rel")")
    dir_default=$(dirname "$src_rel")
    if [ "$dir_default" = "." ]; then
      merge_target=$base_default
    else
      merge_target=$dir_default/$base_default
    fi
    merge_target=$(apply_prefix "$merge_target")
  fi
  dest="$target/$merge_target"
  guard_target "$src" "$merge_target"

  if seeded "$dest" "$manifest" "$src_rel"; then
    log "skip (overwrite: false): $merge_target"
    return 0
  fi
  log "merge: $src_rel -> $merge_target"
  materialize "$dest"

  if [ "$DRY_RUN" -eq 1 ]; then
    if [ -f "$dest" ]; then
      printf '[dry-run] yq deep-merge %s into %s (%s)\n' "$src" "$dest" "$fmt"
    else
      printf '[dry-run] yq create %s from %s (%s)\n' "$dest" "$src" "$fmt"
    fi
    return 0
  fi

  yq -p "$fmt" -o "$fmt" '.' "$src" > /dev/null 2>&1 \
    || die "merge fragment is not valid $fmt: $src"

  # Missing target is treated as empty data: synthesize an empty seed
  # in the right format and merge against it. This makes merge a
  # create-or-update operation.
  if [ ! -f "$dest" ]; then
    mkdir -p "$(dirname "$dest")"
    seed=$(mktemp)
    tack_cleanup_add "$seed"
    case "$fmt" in
      json) printf '{}\n' > "$seed" ;;
      yaml) printf '{}\n' > "$seed" ;;
      toml) : > "$seed" ;;
    esac
    src_target="$seed"
  else
    yq -p "$fmt" -o "$fmt" '.' "$dest" > /dev/null 2>&1 \
      || die "merge target is not valid $fmt: $dest"
    src_target="$dest"
  fi

  tmp=$(mktemp)
  tack_cleanup_add "$tmp"
  # shellcheck disable=SC2016
  if ! yq -p "$fmt" -o "$fmt" ea '
        . as $i ireduce ({}; . *+ $i)
        | (.. | select(tag == "!!seq")) |= unique
      ' "$src_target" "$src" > "$tmp"; then
    rm -f "$tmp"
    die "yq merge failed: $src into $dest"
  fi
  mv "$tmp" "$dest"
}

iterate_files() {
  pkg_dir=$1
  pattern=$2
  handler=$3
  shift 3
  tmp=$(mktemp)
  tack_cleanup_add "$tmp"
  build_prune "$pkg_dir" "${CURRENT_PKG_PRUNE:-}" 1
  find "$pkg_dir" ${PRUNE_ARGS[@]+"${PRUNE_ARGS[@]}"} -type f -name "$pattern" -print > "$tmp"
  while IFS= read -r f; do
    if [ -n "${CURRENT_PKG_EXCLUDES:-}" ]; then
      rel=${f#"$pkg_dir"/}
      if path_excluded "$rel" "$CURRENT_PKG_EXCLUDES"; then
        log "exclude: $rel"
        continue
      fi
    fi
    "$handler" "$f" "$@"
  done < "$tmp"
  rm -f "$tmp"
  :
}

apply_package() {
  pkg=$1
  pkg_dir="$TACK_ROOT/$pkg"
  [ -d "$pkg_dir" ] || die "no such package: $pkg"
  manifest="$pkg_dir/tack.yml"
  CURRENT_PKG_MANIFEST=$manifest
  CURRENT_PKG_PATH_PREFIX=$(manifest_path_prefix "$manifest")

  # Per-package tera context is built lazily in render_file only if needed.
  CURRENT_PKG_NAME=$pkg
  CURRENT_PKG_CTX=""

  # Per-package file-level exclude patterns. Two sources are unioned:
  #   1. tack.yml `ignore:` (package-declared; always applies, including
  #      under CLI selection, because it is the package's own contract).
  #   2. tackrc.yml `overrides.<pkg>.exclude` (consumer-declared; bypassed
  #      under CLI selection per documented precedence).
  # Shell-glob semantics, evaluated against package-relative paths.
  # Whole-package opt-out (exclude: ["**"]) is handled earlier in
  # resolve_pkgs and never reaches apply_package via the pkgs path.
  pkg_ignores=$(manifest_ignores "$manifest")
  # prune: subtrees never walked (package contract; see header).
  CURRENT_PKG_PRUNE=$(manifest_prune "$manifest")
  if [ "${CLI_SELECTION:-0}" -eq 1 ]; then
    CURRENT_PKG_EXCLUDES=$pkg_ignores
  else
    consumer_excl=$(pkg_excludes "$pkg")
    CURRENT_PKG_EXCLUDES=$(printf '%s\n%s\n' "$pkg_ignores" "$consumer_excl" | awk 'NF && !seen[$0]++')
  fi

  CURRENT_PKG_MODE=$(manifest_mode_rules "$manifest" || true)
  if [ "${CLI_SELECTION:-0}" -eq 1 ]; then
    CURRENT_PKG_CONSUMER_MODE=""
  else
    CURRENT_PKG_CONSUMER_MODE=$(consumer_mode_rules "$pkg" || true)
  fi

  apply_unfold "$pkg_dir" "$manifest" "$TARGET"
  apply_link_or_copy "$pkg_dir" "$TARGET" "$CURRENT_PKG_EXCLUDES"
  iterate_files "$pkg_dir" '*.tera.*' _h_render "$pkg_dir" "$manifest" "$TARGET"
  iterate_files "$pkg_dir" '*.concat.*' _h_concat "$pkg_dir" "$manifest" "$TARGET"
  iterate_files "$pkg_dir" '*.merge.*' _h_merge "$pkg_dir" "$manifest" "$TARGET"
  CURRENT_PKG_EXCLUDES=""
  CURRENT_PKG_PRUNE=""
  CURRENT_PKG_MODE=""
  CURRENT_PKG_CONSUMER_MODE=""
  CURRENT_PKG_MANIFEST=""
  CURRENT_PKG_PATH_PREFIX=""
}

_h_render() { render_file "$1" "$2" "$3" "$4"; }
_h_concat() { concat_file "$1" "$2" "$3" "$4"; }
_h_merge() { merge_file "$1" "$2" "$3" "$4"; }

print_version() {
  if command -v git > /dev/null 2>&1 \
    && git -C "$TACK_ROOT" rev-parse --git-dir > /dev/null 2>&1; then
    desc=$(git -C "$TACK_ROOT" describe --tags --always --dirty 2> /dev/null || true)
    branch=$(git -C "$TACK_ROOT" rev-parse --abbrev-ref HEAD 2> /dev/null || true)
    if [ -n "$desc" ] && [ -n "$branch" ] && [ "$branch" != "HEAD" ]; then
      printf 'tack %s (%s)\n' "$desc" "$branch"
      return 0
    fi
    if [ -n "$desc" ]; then
      printf 'tack %s\n' "$desc"
      return 0
    fi
  fi
  printf 'tack %s\n' "$TACK_VERSION_FALLBACK"
}

usage() {
  cat << EOF
Usage: ./tack.sh [options] [--] [<package-path>...]

Options:
  --dry-run        Print actions without executing
  --overwrite      Ignore files.<src>.overwrite: false and re-seed those
                   files, discarding consumer edits to them
  --target DIR     Target directory (default: \$PWD)
  --               End of options; remaining args are package paths
  -V, --version    Print version (git describe + branch when available)
  -h, --help       Show this help

Selection precedence:
  1. If <package-path> args are given, they override pkgs and overrides
     entirely.
  2. Otherwise: resolved pkgs minus packages whose
     overrides.<pkg>.exclude contains "**". Empty selection is a hard error.

Packages are paths relative to TACK_ROOT (e.g. configs/rust, scripts).
With no package args, packages are taken from the merged tackrc:
  pkgs:           list of path globs (e.g. "configs/*", "scripts")
  overrides:      map keyed by package path; overrides.<pkg>.exclude lists
                  shell-glob patterns. exclude: ["**"] subtracts the whole
                  package; other patterns filter individual files.
  pkgs_metadata:  mapping keyed by package path; the matching subtree is
                  exposed to tera as \`.pkg\` per render.

Control file:
  <tack>/tackrc-defaults.yml deep-merged with <consumer>/tackrc.yml.
  Required: tackrc-defaults.yml. Optional: consumer tackrc.yml.

Dispatch by filename marker (always wins over mode rules):
  *.tera.*           render via tera (default target: strip marker)
  *.concat.*         append to target (default: strip marker; override in tack.yml)
  *.merge.json       deep-merge via yq (default: strip marker; override in tack.yml)
  *.merge.yml|.yaml  deep-merge via yq (default: strip marker; override in tack.yml)
  *.merge.toml       refused; use *.concat.toml instead
  *.copy.*           copy verbatim (default target: strip marker)
  (other)            routed by mode rules; default link via ln -sfn

Mode rules (link vs copy) in tack.yml:
  mode:
    - copy: ".github/**"
    - link: "**"
  Consumer override in tackrc.yml: overrides.<pkg>.mode (same shape;
  evaluated before the package's own mode list)

Environment:
  TACK_ROOT            Path to the tack repo (default: dir of tack.sh)
  TACK_CONSUMER_ROOT   Path to the consumer repo (default: --target)
  TACK_SANDBOX         0 disables running yq/tera/post through bwrap-run
                       (default: sandboxed inside a devenv shell when its
                       bwrap works and TACK_ROOT is the consumer's .tack;
                       plain execution outside devenv; ADR-0008)

Exit codes:
  0   success
  1   error (see [tack] error: ... message on stderr)
  130 interrupted (SIGINT)
  143 terminated (SIGTERM)

Requires: bash 4+ and proto on PATH. yq and tera are installed by proto
from configs/common/.prototools. TACK_SKIP_BOOTSTRAP=1 uses yq/tera from
PATH instead.
EOF
}

cli_pkgs=""
while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) DRY_RUN=1 ;;
    --overwrite) FORCE_OVERWRITE=1 ;;
    --target)
      shift
      [ $# -gt 0 ] || die "--target requires a DIR"
      TARGET=$1
      ;;
    -V | --version)
      print_version
      exit 0
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*) die "unknown option: $1" ;;
    *) cli_pkgs="$cli_pkgs $1" ;;
  esac
  shift
done

: "${TACK_CONSUMER_ROOT:=$TARGET}"

tack_sandbox_init
require_core_deps
load_tackrc

if [ -n "$cli_pkgs" ]; then
  pkgs_to_apply="$cli_pkgs"
  CLI_SELECTION=1
else
  CLI_SELECTION=0
  TACK_ERR_FILE=$(mktemp -t tack-err.XXXXXX)
  export TACK_ERR_FILE
  resolved=$(resolve_pkgs)
  if [ -s "$TACK_ERR_FILE" ]; then
    err=$(cat "$TACK_ERR_FILE")
    rm -f "$TACK_ERR_FILE"
    case "$err" in
      missing_literal:*)
        die "pkg literal does not resolve to a directory: ${err#missing_literal:}"
        ;;
      *)
        die "resolve_pkgs error: $err"
        ;;
    esac
  fi
  rm -f "$TACK_ERR_FILE"
  resolved=$(printf '%s' "$resolved" | awk 'NF' || true)
  [ -n "$resolved" ] || die "no packages selected: pass packages on CLI or set pkgs in tackrc.yml"
  pkgs_to_apply=$(printf '%s' "$resolved" | tr '\n' ' ')
fi

for p in $pkgs_to_apply; do apply_package "$p"; done
