#!/usr/bin/env bats
# tests/lint-sh.bats - file selection and --fix in .moon/scripts/lint-sh.sh
#
# shellcheck is replaced by a stub. Options are ignored, except `-f diff`.
#   check mode  prints "CHECK <file>" per file; fails when a file contains BAD
#   -f diff     prints a patch turning FIXME into FIXED; fails when a file
#               contains FIXME or BAD
# These tests cover which files are linted or fixed and which findings fail
# the task, not shellcheck itself.

setup() {
  TACK_TEST_TMP="$(mktemp -d -t tack-lint-sh.XXXXXX)"
  LINT_SH="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/.moon/scripts/lint-sh.sh"
  WORK="$TACK_TEST_TMP/repo"
  STUB_BIN="$TACK_TEST_TMP/bin"
  mkdir -p "$WORK" "$STUB_BIN"

  cat > "$STUB_BIN/shellcheck" << 'EOF'
#!/usr/bin/env bash
rc=0
diff=0
files=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -f)
      if [ "${2:-}" = diff ]; then
        diff=1
      fi
      shift
      ;;
    -*) ;;
    *) files+=("$1") ;;
  esac
  shift
done
for f in "${files[@]}"; do
  if grep -q BAD "$f"; then
    rc=1
  fi
  if [ "$diff" -eq 1 ]; then
    if grep -q FIXME "$f"; then
      rc=1
      printf -- '--- a/%s\n+++ b/%s\n@@ -1,2 +1,2 @@\n #!/usr/bin/env bash\n-FIXME\n+FIXED\n' "$f" "$f"
    fi
  else
    printf 'CHECK %s\n' "$f"
  fi
done
exit "$rc"
EOF
  chmod +x "$STUB_BIN/shellcheck"

  # Keep the host's global gitignore and config out of the fixture.
  export GIT_CONFIG_GLOBAL=/dev/null
  export GIT_CONFIG_NOSYSTEM=1
  git init -q "$WORK"
  printf 'out/\nlocal.*\n' > "$WORK/.gitignore"
}

teardown() {
  rm -rf "$TACK_TEST_TMP"
}

# mk PATH [BODY] -- write a two-line script under the fixture repo.
mk() {
  mkdir -p "$WORK/$(dirname "$1")"
  printf '#!/usr/bin/env bash\n%s\n' "${2:-true}" > "$WORK/$1"
}

track() {
  git -C "$WORK" add -- "$@"
}

# run_lint [ARGS] -- run lint-sh.sh from the fixture root with the stub.
run_lint() {
  cd "$WORK" || return 1
  PATH="$STUB_BIN:$PATH" run bash "$LINT_SH" "$@"
}

checked() {
  grep -Fxq "CHECK $1" <<< "$output"
}

not_checked() {
  if grep -Fxq "CHECK $1" <<< "$output"; then
    return 1
  fi
}

@test "lint-sh: lints tracked and untracked scripts at any depth" {
  mk a.sh
  mk x/y/deep.sh
  mk .hidden/h.sh
  track a.sh x/y/deep.sh .hidden/h.sh
  mk new.sh
  run_lint
  [ "$status" -eq 0 ]
  checked a.sh
  checked x/y/deep.sh
  checked .hidden/h.sh
  checked new.sh
}

@test "lint-sh: skips ignored directories, symlinks and deleted files" {
  mk a.sh
  mk gone.sh
  ln -s a.sh "$WORK/link.sh"
  track a.sh gone.sh link.sh
  rm "$WORK/gone.sh"
  mk out/gen.sh BAD
  run_lint
  [ "$status" -eq 0 ]
  checked a.sh
  not_checked out/gen.sh
  not_checked gone.sh
  not_checked link.sh
}

@test "lint-sh: findings in git-ignored scripts only warn" {
  mk tools/run.sh
  track tools/run.sh
  mk tools/local.sh BAD
  run_lint
  [ "$status" -eq 0 ]
  checked tools/local.sh
  [[ "$output" == *"warning only"* ]]
}

@test "lint-sh: a finding in an untracked script fails" {
  mk new.sh BAD
  run_lint
  [ "$status" -ne 0 ]
  checked new.sh
}

@test "lint-sh: passes when the repository has no shell scripts" {
  run_lint
  [ "$status" -eq 0 ]
  [[ "$output" != *CHECK* ]]
}

@test "lint-sh: rejects unknown arguments" {
  run_lint --nope
  [ "$status" -eq 2 ]
}

@test "lint-sh --fix: applies fixes to tracked and untracked scripts" {
  mk a.sh FIXME
  track a.sh
  mk x/new.sh FIXME
  run_lint --fix
  [ "$status" -eq 0 ]
  grep -q FIXED "$WORK/a.sh"
  grep -q FIXED "$WORK/x/new.sh"
}

@test "lint-sh --fix: leaves git-ignored scripts alone" {
  mk tools/local.sh FIXME
  run_lint --fix
  [ "$status" -eq 0 ]
  grep -q FIXME "$WORK/tools/local.sh"
}

@test "lint-sh --fix: exits 0 when unfixable findings remain" {
  mk a.sh BAD
  run_lint --fix
  [ "$status" -eq 0 ]
  grep -q BAD "$WORK/a.sh"
}
