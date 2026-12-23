#!/usr/bin/env bash
# .moon/scripts/lint-sh.sh
#
# lint-sh: shellcheck every shell script in the repository.
#
#   lint-sh.sh          check; findings fail (moon: root:lint-sh)
#   lint-sh.sh --fix    apply shellcheck's automatic fixes (root:lint-sh-fix)
#
# Which scripts:
#   tracked + untracked (not ignored)   findings fail the task
#   ignored by name (local.sh, ...)     findings are printed but never fail,
#                                       so the result matches CI
#   inside an ignored directory         skipped (node_modules, out, ...)
#   symlinks                            skipped (owned elsewhere, such as the
#                                       scripts tack links into .moon/scripts)
#   tracked but deleted on disk         skipped
#
# --fix rewrites tracked and untracked scripts only, never git-ignored ones.
# It exits 0 even when findings remain: fix mutates, the check reports.
#
# SC1091 (sourced file not followed) is excluded: without -x it fires on
# nearly every sourced helper, and delivered scripts name their sources by
# consumer path, which does not resolve inside tack.
#
# Git supplies the file lists, so .gitignore is the only skip list.
# Run from the repository root (moon: runFromWorkspaceRoot).
set -euo pipefail

fix=0
case "${1:-}" in
  "") ;;
  --fix) fix=1 ;;
  *)
    printf 'usage: lint-sh.sh [--fix]\n' >&2
    exit 2
    ;;
esac

sc_opts=(--exclude=SC1091)

git rev-parse --is-inside-work-tree > /dev/null

# keep -- read NUL-separated paths on stdin, print the regular *.sh files.
keep() {
  local f
  while IFS= read -r -d '' f; do
    case "$f" in
      *.sh) ;;
      *) continue ;;
    esac
    if [ -f "$f" ] && [ ! -L "$f" ]; then
      printf '%s\0' "$f"
    fi
  done
}

mapfile -d '' -t repo < <(git ls-files -z --cached --others --exclude-standard | keep)
# --directory reports an ignored directory as one entry instead of listing
# what is inside it.
mapfile -d '' -t local_only < <(git ls-files -z --others --ignored --exclude-standard --directory | keep)

if [ "$fix" -eq 1 ]; then
  if [ "${#repo[@]}" -gt 0 ]; then
    # -f diff exits non-zero whenever it finds anything and reports unfixable
    # findings on stderr. Both are the check's business, not the fixer's.
    patch="$(shellcheck "${sc_opts[@]}" -f diff "${repo[@]}" 2> /dev/null || true)"
    if [ -n "$patch" ]; then
      printf '%s\n' "$patch" | git apply
      printf 'lint-sh: applied shellcheck fixes\n' >&2
    fi
  fi
  exit 0
fi

if [ "${#local_only[@]}" -gt 0 ]; then
  shellcheck "${sc_opts[@]}" "${local_only[@]}" \
    || printf 'lint-sh: findings above are in git-ignored scripts (warning only)\n' >&2
fi

if [ "${#repo[@]}" -gt 0 ]; then
  shellcheck "${sc_opts[@]}" "${repo[@]}"
fi
