#!/usr/bin/env bash
# gitleaks-scan-test.sh — Tests for scripts/lib/gitleaks-scan.lib.sh.
#
# Part 1 stubs gitleaks to check the arguments and the commit-count check.
# Part 2 runs the real gitleaks (skipped when it is not installed) against
# repositories with changed git config, attributes, working-tree files and
# object stores, and checks that the scan result stays the same.
#
# Run from the repo root:
#   bash scripts/gitleaks-scan-test.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/gitleaks-install.lib.sh
source "${SCRIPT_DIR}/lib/gitleaks-install.lib.sh"
# shellcheck source=lib/gitleaks-scan.lib.sh
source "${SCRIPT_DIR}/lib/gitleaks-scan.lib.sh"

FAILURES=0
PASSES=0
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "${TEST_ROOT}"' EXIT

# Host git config (hooks, signing, templates) must not reach the fixtures.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
unset GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML

pass() { echo "PASS: $1"; PASSES=$((PASSES + 1)); }
fail() {
  echo "FAIL: $1"
  shift
  [ $# -gt 0 ] && printf '  %s\n' "$@"
  FAILURES=$((FAILURES + 1))
}

# A fresh AWS-shaped access key id; nothing that looks like a credential is
# committed to this repository.
random_key() {
  local chars=ABCDEFGHIJKLMNOPQRSTUVWXYZ234567 key=AKIA
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    key="${key}${chars:$((RANDOM % 32)):1}"
  done
  printf '%s' "${key}"
}

# new_repo — prints the path of a repository with one base commit.
new_repo() {
  local dir
  dir="$(mktemp -d "${TEST_ROOT}/repo.XXXXXX")"
  git -C "${dir}" init -q -b main
  echo base > "${dir}/README"
  git -C "${dir}" add README
  git -C "${dir}" commit -qm base
  printf '%s\n' "${dir}"
}

# commit_and_remove_secret <repo> [path] — adds a key in one commit and
# deletes it in the next, so only history holds it.
commit_and_remove_secret() {
  local dir="$1" path="${2:-cfg.txt}"
  mkdir -p "$(dirname "${dir}/${path}")"
  printf 'id=%s\n' "$(random_key)" > "${dir}/${path}"
  git -C "${dir}" add -- "${path}"
  git -C "${dir}" commit -qm "add ${path}"
  git -C "${dir}" rm -q -- "${path}"
  git -C "${dir}" commit -qm "remove ${path}"
}

# trusted_id <repo> <ref> — the scan helpers take the trusted commit as an
# object id; resolve test shorthands (HEAD~2, main) first. Empty stays empty,
# and an unresolvable name is passed through unchanged.
trusted_id() {
  if [ -n "$2" ] && ! [[ "$2" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    git -C "$1" rev-parse -q --verify "$2^{commit}" 2>/dev/null || printf '%s\n' "$2"
  else
    printf '%s\n' "$2"
  fi
}

# scan_history <repo> <trusted_ref> <log_opts> — runs the helper from the
# repository; sets SCAN_OUTPUT and SCAN_RC.
scan_history() {
  SCAN_RC=0
  SCAN_OUTPUT="$(cd "$1" && gitleaks_scan_history "$(trusted_id "$1" "$2")" "$3")" || SCAN_RC=$?
}

expect_scan_fail() {
  local name="$1" pattern="${2:-}"
  if [ "${SCAN_RC}" -eq 0 ]; then
    fail "${name}" "expected the scan to fail; output:" "${SCAN_OUTPUT}"
  elif [ -n "${pattern}" ] && ! grep -q -- "${pattern}" <<< "${SCAN_OUTPUT}"; then
    fail "${name}" "expected output matching '${pattern}'; output:" "${SCAN_OUTPUT}"
  else
    pass "${name}"
  fi
}

expect_scan_pass() {
  local name="$1"
  if [ "${SCAN_RC}" -ne 0 ]; then
    fail "${name}" "expected the scan to pass (rc=${SCAN_RC}); output:" "${SCAN_OUTPUT}"
  else
    pass "${name}"
  fi
}

# ---------------------------------------------------------------------------
# Part 1: stubbed gitleaks
# ---------------------------------------------------------------------------
STUB_BIN="${TEST_ROOT}/stub-bin"
mkdir -p "${STUB_BIN}"
cat > "${STUB_BIN}/gitleaks" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${STUB_ARGS_FILE}"
pwd > "${STUB_ARGS_FILE}.cwd"
env | grep -E '^GIT_(DIR|WORK_TREE)=' > "${STUB_ARGS_FILE}.env" || true
cat "${GIT_DIR:-/nonexistent}/objects/info/alternates" > "${STUB_ARGS_FILE}.alt" 2>/dev/null || true
if [ -n "${STUB_COUNT:-}" ]; then
  echo "10:00AM INF ${STUB_COUNT} commits scanned." >&2
fi
echo "10:00AM INF no leaks found" >&2
exit "${STUB_RC:-0}"
EOF
chmod +x "${STUB_BIN}/gitleaks"
export STUB_ARGS_FILE="${TEST_ROOT}/stub-args"

# stub_scan_raw: like stub_scan, but passes the trusted ref unresolved.
stub_scan_raw() {
  SCAN_RC=0
  SCAN_OUTPUT="$(cd "$1" && _GITLEAKS_TRUSTED_BIN="${STUB_BIN}/gitleaks" PATH="${STUB_BIN}:${PATH}" gitleaks_scan_history "$2" "$3")" || SCAN_RC=$?
}

stub_scan() {
  SCAN_RC=0
  SCAN_OUTPUT="$(cd "$1" && _GITLEAKS_TRUSTED_BIN="${STUB_BIN}/gitleaks" PATH="${STUB_BIN}:${PATH}" gitleaks_scan_history "$(trusted_id "$1" "$2")" "$3")" || SCAN_RC=$?
}

repo="$(new_repo)"
base="$(git -C "${repo}" rev-parse HEAD)"
echo one > "${repo}/one.txt"; git -C "${repo}" add one.txt; git -C "${repo}" commit -qm one
echo two > "${repo}/two.txt"; git -C "${repo}" add two.txt; git -C "${repo}" commit -qm two

STUB_COUNT=0 stub_scan "${repo}" "${base}" "${base}..HEAD"
expect_scan_fail "stub-zero-commits-scanned-fails-closed" "Secret scan incomplete: gitleaks scanned 0 commit(s), expected 2"

STUB_COUNT="" stub_scan "${repo}" "${base}" "${base}..HEAD"
expect_scan_fail "stub-missing-commit-count-fails-closed" "Secret scan incomplete: gitleaks scanned no commit(s), expected 2"

STUB_COUNT=1 stub_scan "${repo}" "${base}" "${base}..HEAD"
expect_scan_fail "stub-partial-commit-count-fails-closed" "gitleaks scanned 1 commit(s), expected 2"

STUB_COUNT=2 stub_scan "${repo}" "${base}" "${base}..HEAD"
expect_scan_pass "stub-full-commit-count-passes"

STUB_COUNT=2 STUB_RC=1 stub_scan "${repo}" "${base}" "${base}..HEAD"
if [ "${SCAN_RC}" -eq 1 ]; then pass "stub-gitleaks-exit-code-propagates"; else
  fail "stub-gitleaks-exit-code-propagates" "rc=${SCAN_RC}"; fi

# Deletion-only and empty commits add no lines: 0 scanned is correct.
git -C "${repo}" rm -q one.txt; git -C "${repo}" commit -qm "drop one"
git -C "${repo}" commit -q --allow-empty -m empty
STUB_COUNT=0 stub_scan "${repo}" "HEAD~2" "HEAD~2..HEAD"
expect_scan_pass "stub-zero-count-ok-for-range-without-added-lines"

STUB_COUNT=9 stub_scan "${repo}" "${base}" "${base}..HEAD"
args="$(cat "${STUB_ARGS_FILE}")"
log_opts="$(grep '^--log-opts=' <<< "${args}" || true)"
missing=""
for opt in --no-color --no-ext-diff --no-textconv --text --root --pretty=medium --date=default --no-show-signature; do
  grep -qE -- "(=| )${opt}( |$)" <<< "${log_opts}" || missing="${missing} ${opt}"
done
if [ -z "${missing}" ] && grep -q -- " ${base}..$(git -C "${repo}" rev-parse HEAD)\$" <<< "${log_opts}"; then
  pass "stub-log-opts-carry-fixed-git-options"
else
  fail "stub-log-opts-carry-fixed-git-options" "missing:${missing}" "${log_opts}"
fi

src="$(grep -A1 -x -- '--source' <<< "${args}" | tail -n 1)"
cfg="$(grep -A1 -x -- '--config' <<< "${args}" | tail -n 1)"
ign="$(grep -A1 -x -- '--gitleaks-ignore-path' <<< "${args}" | tail -n 1)"
cwd="$(cat "${STUB_ARGS_FILE}.cwd")"
case "${src}" in
  "${repo}"*|.|"") fail "stub-source-is-not-the-repository" "source=${src}" ;;
  *) pass "stub-source-is-not-the-repository" ;;
esac
case "${cwd}" in
  "$(cd "${repo}" && pwd -P)"*) fail "stub-cwd-is-not-the-repository" "cwd=${cwd}" ;;
  *) pass "stub-cwd-is-not-the-repository" ;;
esac
if [ -n "${cfg}" ] && [ -n "${ign}" ]; then
  pass "stub-explicit-config-and-ignore-path"
else
  fail "stub-explicit-config-and-ignore-path" "${args}"
fi
stub_git_dir="$(sed -n 's/^GIT_DIR=//p' "${STUB_ARGS_FILE}.env")"
if [ -n "${stub_git_dir}" ] \
  && [ "${stub_git_dir}" != "$(git -C "${repo}" rev-parse --absolute-git-dir)" ] \
  && [ "$(cat "${STUB_ARGS_FILE}.alt")" = "${repo}/.git/objects" ] \
  && grep -qx "GIT_WORK_TREE=${src}" "${STUB_ARGS_FILE}.env"; then
  pass "stub-git-dir-is-scratch-repository-borrowing-objects"
else
  fail "stub-git-dir-is-scratch-repository-borrowing-objects" "$(cat "${STUB_ARGS_FILE}.env")"
fi

STUB_COUNT=9 stub_scan "${repo}" "0000000000000000000000000000000000000001" "${base}..HEAD"
expect_scan_fail "stub-unresolvable-trusted-ref-fails" "cannot resolve trusted commit"

# A trusted ref that is not a full object id is refused before any lookup,
# so it cannot resolve through the downloaded repository's refs.
STUB_COUNT=2 stub_scan_raw "${repo}" "main" "${base}..HEAD"
expect_scan_fail "stub-trusted-ref-name-refused" "is not a full object id"

# In a SHA-256 repository 40 hex digits are only a prefix of a commit id,
# so they must not stand in for the trusted commit.
repo256="$(mktemp -d "${TEST_ROOT}/repo256.XXXXXX")"
if git init -q --object-format=sha256 "${repo256}" 2>/dev/null; then
  git -C "${repo256}" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base
  base256="$(git -C "${repo256}" rev-parse HEAD)"
  git -C "${repo256}" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m next
  STUB_COUNT=0 stub_scan_raw "${repo256}" "${base256:0:40}" "${base256}..HEAD"
  expect_scan_fail "stub-sha256-40-hex-trusted-ref-refused" "is not a full object id"
else
  pass "stub-sha256-40-hex-trusted-ref-refused (skipped: no sha256 support)"
fi

# gitleaks_scan_files: explicit config and ignore path, cwd not the caller's.
files_dir="$(mktemp -d "${TEST_ROOT}/files.XXXXXX")"
echo hello > "${files_dir}/a.txt"
(cd "${repo}" && _GITLEAKS_TRUSTED_BIN="${STUB_BIN}/gitleaks" PATH="${STUB_BIN}:${PATH}" gitleaks_scan_files "${files_dir}" >/dev/null 2>&1)
args="$(cat "${STUB_ARGS_FILE}")"
if grep -qx -- '--no-git' <<< "${args}" && grep -qx -- '--config' <<< "${args}" \
  && grep -qx -- '--gitleaks-ignore-path' <<< "${args}" \
  && [ "$(grep -A1 -x -- '--source' <<< "${args}" | tail -n 1)" = "${files_dir}" ] \
  && [ "$(cat "${STUB_ARGS_FILE}.cwd")" != "$(cd "${repo}" && pwd -P)" ]; then
  pass "stub-files-scan-explicit-config-and-ignore-path"
else
  fail "stub-files-scan-explicit-config-and-ignore-path" "${args}"
fi

STUB_COUNT=3 stub_scan "${repo}" "${base}" "${base}..HEAD~2"
expect_scan_fail "stub-count-above-expected-fails-closed" "gitleaks scanned 3 commit(s), expected"

# A trusted .gitleaks.toml whose stored content does not match its object id
# fails the scan.
blob_repo="$(new_repo)"
printf '[extend]\nuseDefault = true\n' > "${blob_repo}/.gitleaks.toml"
git -C "${blob_repo}" add .gitleaks.toml
git -C "${blob_repo}" commit -qm "maintainer config"
blob_base="$(git -C "${blob_repo}" rev-parse HEAD)"
blob_oid="$(git -C "${blob_repo}" rev-parse "${blob_base}:.gitleaks.toml")"
fake_oid="$(printf '[extend]\nuseDefault = true\n[allowlist]\nregexes = ["AKIA"]\n' \
  | git -C "${blob_repo}" hash-object -w --stdin)"
blob_file="${blob_repo}/.git/objects/${blob_oid:0:2}/${blob_oid:2}"
chmod u+w "${blob_file}"
cp "${blob_repo}/.git/objects/${fake_oid:0:2}/${fake_oid:2}" "${blob_file}"
STUB_COUNT=0 stub_scan "${blob_repo}" "${blob_base}" "${blob_base}..HEAD"
expect_scan_fail "stub-trusted-config-object-id-mismatch-fails" "does not match its object id"

# A subtree on the path to an `[extend] path` file whose stored content does
# not match its object id fails the scan.
sub_repo="$(new_repo)"
mkdir -p "${sub_repo}/rules"
printf '[extend]\npath = "rules/base.toml"\n' > "${sub_repo}/.gitleaks.toml"
printf '[extend]\nuseDefault = true\n' > "${sub_repo}/rules/base.toml"
git -C "${sub_repo}" add .gitleaks.toml rules/base.toml
git -C "${sub_repo}" commit -qm "maintainer rules"
sub_base="$(git -C "${sub_repo}" rev-parse HEAD)"
sub_tree="$(git -C "${sub_repo}" rev-parse "${sub_base}:rules")"
allow_blob="$(printf '[extend]\nuseDefault = true\n[allowlist]\npaths = ['"'''.*'''"']\n' \
  | git -C "${sub_repo}" hash-object -w --stdin)"
fake_tree="$(printf '100644 base.toml\0' | cat - <(printf '%s' "${allow_blob}" | xxd -r -p) \
  | git -C "${sub_repo}" hash-object -t tree -w --stdin)"
sub_file="${sub_repo}/.git/objects/${sub_tree:0:2}/${sub_tree:2}"
chmod u+w "${sub_file}"
cp "${sub_repo}/.git/objects/${fake_tree:0:2}/${fake_tree:2}" "${sub_file}"
STUB_COUNT=0 stub_scan "${sub_repo}" "${sub_base}" "${sub_base}..HEAD"
expect_scan_fail "stub-extend-subtree-object-id-mismatch-fails" "a tree on the path to rules/base.toml"

# A changed path ending in a backslash fails before gitleaks runs.
bs_repo="$(new_repo)"
bs_base="$(git -C "${bs_repo}" rev-parse HEAD)"
echo x > "${bs_repo}/name\\"
git -C "${bs_repo}" add -A; git -C "${bs_repo}" commit -qm bs
STUB_COUNT=1 stub_scan "${bs_repo}" "${bs_base}" "${bs_base}..HEAD"
expect_scan_fail "stub-backslash-path-fails-closed" "ends in a backslash"

# ---------------------------------------------------------------------------
# Part 2: real gitleaks
# ---------------------------------------------------------------------------
REAL_GITLEAKS="$(type -P gitleaks 2>/dev/null || true)"
if [ -z "${REAL_GITLEAKS}" ] && [ -x "${HOME}/.local/bin/gitleaks" ]; then
  REAL_GITLEAKS="${HOME}/.local/bin/gitleaks"
  export PATH="${HOME}/.local/bin:${PATH}"
fi

if [ -z "${REAL_GITLEAKS}" ]; then
  echo "SKIP: real-gitleaks tests — gitleaks is not on PATH or in ~/.local/bin"
else
  echo "Using $(${REAL_GITLEAKS} version 2>/dev/null) at ${REAL_GITLEAKS}"
  # Use this binary for the scans, not one gitleaks_bin would download.
  export _GITLEAKS_TRUSTED_BIN="${REAL_GITLEAKS}"

  # history_case <name> <setup command run in the repo after the commits>
  history_case() {
    local name="$1" setup="$2" dir base
    dir="$(new_repo)"
    base="$(git -C "${dir}" rev-parse HEAD)"
    commit_and_remove_secret "${dir}"
    (cd "${dir}" && eval "${setup}") >/dev/null 2>&1
    scan_history "${dir}" "${base}" "${base}..HEAD"
    expect_scan_fail "real-${name}" "leaks found: 1"
  }

  history_case "plain-history-secret-found" ':'
  history_case "found-with-color-ui-always" 'git config color.ui always'
  history_case "found-with-color-diff-always" 'git config color.diff always'
  history_case "found-with-textconv-attribute" \
    'printf "* diff=conv\n" > .git/info/attributes; git config diff.conv.textconv "sed s/AKIA/XXXX/"'
  history_case "found-with-binary-attribute" 'printf "* -diff\n" > .git/info/attributes'
  history_case "found-with-binary-driver" \
    'printf "* diff=bin\n" > .git/info/attributes; git config diff.bin.binary true'
  history_case "found-with-big-file-threshold" 'git config core.bigFileThreshold 1'
  history_case "found-with-core-worktree-attributes" \
    'git config core.worktree "$PWD"; printf "* -diff\n" > .gitattributes'
  history_case "untracked-gitleaks-toml-ignored" \
    'printf "[extend]\nuseDefault = true\n[allowlist]\npaths = [%s]\n" "'"'''.*'''"'" > .gitleaks.toml'
  history_case "untracked-gitleaksignore-ignored" \
    'for c in $(git rev-list HEAD~2..HEAD); do echo "$c:cfg.txt:aws-access-token:1"; done > .gitleaksignore'

  # GITLEAKS_CONFIG / GITLEAKS_CONFIG_TOML from the environment never apply.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  commit_and_remove_secret "${dir}"
  printf '[extend]\nuseDefault = true\n[allowlist]\npaths = ['"'''.*'''"']\n' > "${TEST_ROOT}/env.toml"
  SCAN_RC=0
  SCAN_OUTPUT="$(cd "${dir}" && GITLEAKS_CONFIG="${TEST_ROOT}/env.toml" \
    GITLEAKS_CONFIG_TOML="$(cat "${TEST_ROOT}/env.toml")" \
    gitleaks_scan_history "${base}" "${base}..HEAD")" || SCAN_RC=$?
  expect_scan_fail "real-gitleaks-config-env-vars-ignored" "leaks found: 1"

  # A merged orphan root commit is scanned with log.showRoot=false set.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  git -C "${dir}" config log.showRoot false
  git -C "${dir}" checkout -q --orphan side
  git -C "${dir}" rm -rqf .
  printf 'id=%s\n' "$(random_key)" > "${dir}/root.txt"
  git -C "${dir}" add root.txt; git -C "${dir}" commit -qm root
  git -C "${dir}" rm -q root.txt; git -C "${dir}" commit -qm "drop root"
  git -C "${dir}" checkout -q main
  git -C "${dir}" merge -q --allow-unrelated-histories -m merge side
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-orphan-root-found-with-show-root-off" "leaks found: 1"

  # Commits in the range that add or change .gitleaks.toml / .gitleaksignore
  # do not apply: rules come from the trusted base.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  printf '[extend]\nuseDefault = true\n[allowlist]\npaths = ['"'''.*'''"']\n' > "${dir}/.gitleaks.toml"
  git -C "${dir}" add .gitleaks.toml; git -C "${dir}" commit -qm "allowlist everything"
  commit_and_remove_secret "${dir}"
  for c in $(git -C "${dir}" rev-list HEAD~2..HEAD); do echo "${c}:cfg.txt:aws-access-token:1"; done \
    > "${dir}/.gitleaksignore"
  echo "cfg.txt:aws-access-token:1" >> "${dir}/.gitleaksignore"
  git -C "${dir}" add .gitleaksignore; git -C "${dir}" commit -qm "ignore it"
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-gitleaks-files-committed-in-range-do-not-apply" "leaks found: 1"

  # A .gitleaks.toml tracked on the trusted commit still applies.
  dir="$(new_repo)"
  printf '[extend]\nuseDefault = true\n[allowlist]\npaths = ['"'''^fixtures/'''"']\n' > "${dir}/.gitleaks.toml"
  git -C "${dir}" add .gitleaks.toml; git -C "${dir}" commit -qm "maintainer allowlist"
  base="$(git -C "${dir}" rev-parse HEAD)"
  commit_and_remove_secret "${dir}" fixtures/key.txt
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_pass "real-trusted-gitleaks-toml-still-applies"
  # ...and the same path outside the allowlist is still found.
  commit_and_remove_secret "${dir}" src/key.txt
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-trusted-gitleaks-toml-other-paths-scanned" "leaks found: 1"

  # A .gitleaksignore tracked on the trusted commit still applies.
  dir="$(new_repo)"
  echo "cfg.txt:aws-access-token:1" > "${dir}/.gitleaksignore"
  git -C "${dir}" add .gitleaksignore; git -C "${dir}" commit -qm "maintainer ignore"
  base="$(git -C "${dir}" rev-parse HEAD)"
  commit_and_remove_secret "${dir}"
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_pass "real-trusted-gitleaksignore-still-applies"

  # A trusted .gitleaks.toml that extends a file in the repository loads that
  # file from the trusted commit, not from the working tree.
  dir="$(new_repo)"
  mkdir -p "${dir}/rules"
  printf '[extend]\npath = "rules/base.toml"\n' > "${dir}/.gitleaks.toml"
  printf '[extend]\nuseDefault = true\n[allowlist]\npaths = ['"'''^fixtures/'''"']\n' > "${dir}/rules/base.toml"
  git -C "${dir}" add .gitleaks.toml rules/base.toml; git -C "${dir}" commit -qm "maintainer rules"
  base="$(git -C "${dir}" rev-parse HEAD)"
  commit_and_remove_secret "${dir}" fixtures/key.txt
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_pass "real-trusted-extend-path-applies"
  commit_and_remove_secret "${dir}" src/key.txt
  printf '[extend]\nuseDefault = true\n[allowlist]\npaths = ['"'''.*'''"']\n' > "${dir}/rules/base.toml"
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-extend-path-read-from-trusted-commit" "leaks found: 1"

  # A symlinked .gitleaks.toml on the trusted commit stops the scan.
  dir="$(new_repo)"
  printf '[extend]\nuseDefault = true\n' > "${dir}/rules.toml"
  ln -s rules.toml "${dir}/.gitleaks.toml"
  git -C "${dir}" add rules.toml .gitleaks.toml; git -C "${dir}" commit -qm "symlinked rules"
  base="$(git -C "${dir}" rev-parse HEAD)"
  echo change > "${dir}/README"; git -C "${dir}" commit -qam change
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-symlinked-trusted-gitleaks-toml-stops-scan" "must be a regular file"

  # Objects that git fsck flags but git still reads do not stop the scan: a
  # .gitattributes line over 2048 bytes and a tree entry with mode 100664 on
  # the trusted commit.
  dir="$(new_repo)"
  printf '%s -diff\n' "$(printf 'a%.0s' $(seq 1 3000))" > "${dir}/.gitattributes"
  git -C "${dir}" add .gitattributes; git -C "${dir}" commit -qm "long attributes line"
  readme_oid="$(git -C "${dir}" rev-parse HEAD:README)"
  odd_tree="$( { git -C "${dir}" cat-file tree "HEAD^{tree}"
    printf '100664 odd\0'; printf '%s' "${readme_oid}" | xxd -r -p; } \
    | git -C "${dir}" hash-object -t tree --literally -w --stdin)"
  base="$(git -C "${dir}" commit-tree -p HEAD -m "odd mode" "${odd_tree}")"
  git -C "${dir}" reset -q --hard "${base}"
  echo change > "${dir}/README"; git -C "${dir}" commit -qam change
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_pass "real-fsck-flagged-trusted-objects-still-scan"

  # Clean ranges pass, including with log format and date settings and for
  # ranges whose commits add no lines.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  echo hello > "${dir}/hello.txt"; git -C "${dir}" add hello.txt; git -C "${dir}" commit -qm hello
  printf 'a\0b\0c' > "${dir}/blob.bin"; git -C "${dir}" add blob.bin; git -C "${dir}" commit -qm bin
  git -C "${dir}" config format.pretty oneline
  git -C "${dir}" config log.date relative
  git -C "${dir}" config log.abbrevCommit true
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_pass "real-clean-range-passes-with-format-config"
  git -C "${dir}" rm -q hello.txt; git -C "${dir}" commit -qm drop
  git -C "${dir}" commit -q --allow-empty -m empty
  scan_history "${dir}" "HEAD~2" "HEAD~2..HEAD"
  expect_scan_pass "real-range-without-added-lines-passes"
  scan_history "${dir}" "${base}" "--first-parent ${base}..HEAD"
  expect_scan_pass "real-first-parent-range-passes"

  # Pipe scans: worktree .gitleaks.toml / .gitleaksignore do not apply,
  # the trusted .gitleaks.toml does.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  printf '[extend]\nuseDefault = true\n[allowlist]\npaths = ['"'''.*'''"']\nregexes = ['"'''.*'''"']\n' \
    > "${dir}/.gitleaks.toml"
  printf 'id=%s\n' "$(random_key)" > "${TEST_ROOT}/pipe.txt"
  SCAN_RC=0
  SCAN_OUTPUT="$(cd "${dir}" && gitleaks_scan_stdin "${base}" < "${TEST_ROOT}/pipe.txt")" || SCAN_RC=$?
  expect_scan_fail "real-pipe-untracked-gitleaks-toml-ignored" "leaks found: 1"
  git -C "${dir}" add .gitleaks.toml; git -C "${dir}" commit -qm "maintainer allowlist"
  SCAN_RC=0
  SCAN_OUTPUT="$(cd "${dir}" && gitleaks_scan_stdin "$(git rev-parse HEAD)" < "${TEST_ROOT}/pipe.txt")" || SCAN_RC=$?
  expect_scan_pass "real-pipe-trusted-gitleaks-toml-applies"

  # A file whose name ends in a backslash, next to an ordinary change in the
  # same commit, fails the scan: gitleaks cannot read that file.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  printf 'id=%s\n' "$(random_key)" > "${dir}/s\\"
  echo more >> "${dir}/README"
  git -C "${dir}" add -A; git -C "${dir}" commit -qm both
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-backslash-name-beside-other-change-fails" "ends in a backslash"

  # The same name added then deleted, plus a deletion-only commit that
  # gitleaks counts: the backslash check still fails the scan.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  printf 'a\nb\nc\n' > "${dir}/lines"; git -C "${dir}" add lines; git -C "${dir}" commit -qm lines
  base="$(git -C "${dir}" rev-parse HEAD)"
  printf 'id=%s\n' "$(random_key)" > "${dir}/k\\"
  git -C "${dir}" add -A; git -C "${dir}" commit -qm add
  git -C "${dir}" rm -q "k\\"; git -C "${dir}" commit -qm rm
  printf 'b\nc\n' > "${dir}/lines"; git -C "${dir}" commit -qam pad
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-backslash-name-with-deletion-only-commit-fails" "ends in a backslash"

  # Inline gitleaks:allow on an added line does not suppress the finding.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  printf 'id=%s # gitleaks:allow\n' "$(random_key)" > "${dir}/cfg.txt"
  git -C "${dir}" add cfg.txt; git -C "${dir}" commit -qm allow
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-inline-gitleaks-allow-ignored" "leaks found: 1"
  printf 'id=%s # gitleaks:allow\n' "$(random_key)" > "${TEST_ROOT}/allow.txt"
  SCAN_RC=0
  SCAN_OUTPUT="$(cd "${dir}" && gitleaks_scan_stdin "" < "${TEST_ROOT}/allow.txt")" || SCAN_RC=$?
  expect_scan_fail "real-pipe-inline-gitleaks-allow-ignored" "leaks found: 1"

  # An empty trusted ref uses the default rules even when the repository
  # tracks an allowlist.
  dir="$(new_repo)"
  printf '[extend]\nuseDefault = true\n[allowlist]\npaths = ['"'''.*'''"']\n' > "${dir}/.gitleaks.toml"
  git -C "${dir}" add .gitleaks.toml; git -C "${dir}" commit -qm "allowlist"
  base="$(git -C "${dir}" rev-parse HEAD)"
  commit_and_remove_secret "${dir}"
  scan_history "${dir}" "" "${base}..HEAD"
  expect_scan_fail "real-empty-trusted-ref-uses-default-rules" "leaks found: 1"

  # i18n.logOutputEncoding does not change what is scanned.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  commit_and_remove_secret "${dir}"
  git -C "${dir}" config i18n.logOutputEncoding UTF-16
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-found-with-log-output-encoding" "leaks found: 1"

  # A commit that only deletes lines is counted the way gitleaks counts it.
  dir="$(new_repo)"
  printf 'a\nb\nc\n' > "${dir}/lines"; git -C "${dir}" add lines; git -C "${dir}" commit -qm lines
  base="$(git -C "${dir}" rev-parse HEAD)"
  printf 'a\nc\n' > "${dir}/lines"; git -C "${dir}" commit -qam "drop b"
  echo new > "${dir}/new.txt"; git -C "${dir}" add new.txt; git -C "${dir}" commit -qm new
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_pass "real-deletion-only-hunk-counted"

  # A merge commit that adds a key neither parent has.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  git -C "${dir}" checkout -q -b side
  echo s > "${dir}/side.txt"; git -C "${dir}" add side.txt; git -C "${dir}" commit -qm side
  git -C "${dir}" checkout -q main
  echo m > "${dir}/main.txt"; git -C "${dir}" add main.txt; git -C "${dir}" commit -qm main
  git -C "${dir}" merge -q --no-commit side
  printf 'id=%s\n' "$(random_key)" > "${dir}/evil.txt"
  git -C "${dir}" add evil.txt; git -C "${dir}" commit -qm merge
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_pass "real-history-scan-sees-no-merge-patch"
  SCAN_RC=0
  SCAN_OUTPUT="$(cd "${dir}" && gitleaks_scan_merges "${base}" "${base}" "${base}..HEAD")" || SCAN_RC=$?
  expect_scan_fail "real-merge-scan-finds-merge-only-content" "leaks found: 1"
  # A clean merge passes.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  git -C "${dir}" checkout -q -b side
  echo s > "${dir}/side.txt"; git -C "${dir}" add side.txt; git -C "${dir}" commit -qm side
  git -C "${dir}" checkout -q main
  git -C "${dir}" merge -q --no-ff -m merge side
  SCAN_RC=0
  SCAN_OUTPUT="$(cd "${dir}" && gitleaks_scan_merges "${base}" "${base}" "${base}..HEAD")" || SCAN_RC=$?
  expect_scan_pass "real-merge-scan-clean-merge-passes"

  # A key appended to a modified file is found with diff.dstPrefix=/ set,
  # next to a new file in the same commit.
  dir="$(new_repo)"
  echo z > "${dir}/zz.txt"; git -C "${dir}" add zz.txt; git -C "${dir}" commit -qm z
  base="$(git -C "${dir}" rev-parse HEAD)"
  echo benign > "${dir}/aaa.txt"
  printf 'id=%s\n' "$(random_key)" >> "${dir}/zz.txt"
  git -C "${dir}" add -A; git -C "${dir}" commit -qm both
  git -C "${dir}" config diff.dstPrefix /
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-found-with-dst-prefix-config" "leaks found: 1"

  # The scratch repository alone keeps repository config and attributes out
  # of the scan: with the fixed git options reduced to --root, the key is
  # still found.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  echo benign > "${dir}/aaa.txt"
  commit_and_remove_secret "${dir}"
  git -C "${dir}" config diff.dstPrefix /
  git -C "${dir}" config color.ui always
  git -C "${dir}" config diff.conv.textconv "sed s/AKIA/XXXX/"
  printf 'cfg.txt diff=conv\n* -diff\n' > "${dir}/.git/info/attributes"
  SCAN_RC=0
  SCAN_OUTPUT="$(cd "${dir}" && GITLEAKS_SCAN_GIT_LOG_OPTS="--root" \
    gitleaks_scan_history "${base}" "${base}..HEAD")" || SCAN_RC=$?
  expect_scan_fail "real-repository-config-isolated-from-scan" "leaks found: 1"

  # A shallow clone and a linked worktree scan normally.
  dir="$(new_repo)"
  for n in 1 2 3; do echo "${n}" > "${dir}/f${n}.txt"; git -C "${dir}" add -A; git -C "${dir}" commit -qm "c${n}"; done
  git clone -q --depth 2 "file://${dir}" "${dir}-shallow"
  scan_history "${dir}-shallow" "HEAD~1" "HEAD~1..HEAD"
  expect_scan_pass "real-shallow-clone-scans"
  git -C "${dir}" worktree add -q -b wt "${dir}-wt"
  printf 'id=%s\n' "$(random_key)" > "${dir}-wt/cfg.txt"
  git -C "${dir}-wt" add cfg.txt; git -C "${dir}-wt" commit -qm wt
  scan_history "${dir}-wt" "main" "main..HEAD"
  expect_scan_fail "real-linked-worktree-scans" "leaks found: 1"

  # A truncated multi-pack-index makes git print errors while it exits 0;
  # the scan must fail.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  printf 'id=%s\n' "$(random_key)" > "${dir}/cfg.txt"
  git -C "${dir}" add cfg.txt; git -C "${dir}" commit -qm key
  git -C "${dir}" repack -adq
  git -C "${dir}" multi-pack-index write
  midx_file="${dir}/.git/objects/pack/multi-pack-index"
  chmod u+w "${midx_file}"
  head -c 20 "${midx_file}" > "${midx_file}.short"
  mv "${midx_file}.short" "${midx_file}"
  for attempt in 1 2 3; do
    scan_history "${dir}" "${base}" "${base}..HEAD"
    expect_scan_fail "real-truncated-multi-pack-index-fails-closed-${attempt}" "Secret scan"
  done

  # A valid multi-pack-index (and a clean range) still passes.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  echo hello > "${dir}/hello.txt"; git -C "${dir}" add hello.txt; git -C "${dir}" commit -qm hello
  git -C "${dir}" repack -adq
  git -C "${dir}" multi-pack-index write
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_pass "real-valid-multi-pack-index-passes"


  # The scratch repository's shallow file is rebuilt from the leading commit
  # id of each line (as git reads it), keeping only commits whose parents
  # are absent: with a commit inside the range listed as shallow, with or
  # without trailing text git ignores, the whole range is still scanned.
  dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
  printf 'id=%s\n' "$(random_key)" > "${dir}/secret.txt"
  git -C "${dir}" add secret.txt; git -C "${dir}" commit -qm add
  git -C "${dir}" rm -q secret.txt; git -C "${dir}" commit -qm drop
  inner="$(git -C "${dir}" rev-parse HEAD)"
  for suffix_name in none space-junk cr tab; do
    case "${suffix_name}" in
      none) suffix="" ;;
      space-junk) suffix=" junk" ;;
      cr) suffix=$'\r' ;;
      tab) suffix=$'\tx' ;;
    esac
    printf '%s%s\n' "${inner}" "${suffix}" > "${dir}/.git/shallow"
    scan_history "${dir}" "${base}" "${base}..HEAD"
    expect_scan_fail "real-shallow-inner-commit-${suffix_name}-found" "leaks found: 1"
  done
  printf 'not-a-commit\n' > "${dir}/.git/shallow"
  scan_history "${dir}" "${base}" "${base}..HEAD"
  expect_scan_fail "real-shallow-line-without-id-fails" "shallow file has a line without a commit id"
  rm -f "${dir}/.git/shallow"

  # Legitimate shallow layouts keep working: a --depth clone with an extra
  # line for a missing commit, and a depth-1 branch checkout followed by a
  # depth-1 fetch of the base it sits on (git's own file then lists a
  # commit whose parent is present).
  dir="$(new_repo)"
  for n in 1 2 3; do echo "${n}" > "${dir}/s${n}.txt"; git -C "${dir}" add -A; git -C "${dir}" commit -qm "s${n}"; done
  git clone -q --depth 2 "file://${dir}" "${dir}-sh"
  echo "0123456789abcdef0123456789abcdef01234567" >> "${dir}-sh/.git/shallow"
  scan_history "${dir}-sh" "HEAD~1" "HEAD~1..HEAD"
  expect_scan_pass "real-shallow-missing-commit-line-dropped"
  dir="$(new_repo)"
  git -C "${dir}" checkout -q -b pr
  echo p > "${dir}/p.txt"; git -C "${dir}" add p.txt; git -C "${dir}" commit -qm pr
  git -C "${dir}" checkout -q main
  git clone -q --depth 1 -b pr "file://${dir}" "${dir}-pr"
  pr_base="$(git -C "${dir}-pr" rev-parse HEAD)"
  git -C "${dir}-pr" fetch -q --depth 1 origin main
  echo fix >> "${dir}-pr/p.txt"; git -C "${dir}-pr" commit -qam fix
  scan_history "${dir}-pr" "${pr_base}" "${pr_base}..HEAD"
  expect_scan_pass "real-shallow-pr-checkout-then-base-fetch-passes"

  # The stderr allowlist matches whole notice lines only: an error line
  # that carries the notice text (for example in a path name) still fails.
  stderr_bin="${TEST_ROOT}/stderr-bin"
  mkdir -p "${stderr_bin}"
  cat > "${stderr_bin}/git" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_GIT_STDERR}" >&2
exit 0
EOF
  chmod +x "${stderr_bin}/git"
  stderr_case() {
    local name="$1" expect="$2" rc=0
    ( _GLS_WORK="$(mktemp -d "${TEST_ROOT}/gls.XXXXXX")"
      PATH="${stderr_bin}:${PATH}" _gls_git log ) || rc=$?
    if { [ "${expect}" = pass ] && [ "${rc}" -eq 0 ]; } \
      || { [ "${expect}" = fail ] && [ "${rc}" -ne 0 ]; }; then
      pass "stderr-allowlist-${name}"
    else
      fail "stderr-allowlist-${name}" "expected ${expect}, rc=${rc}"
    fi
  }
  FAKE_GIT_STDERR="warning: you may want to set your diff.renameLimit variable to at least 1234 and retry the command." \
    stderr_case exact-rename-limit-notice pass
  FAKE_GIT_STDERR="warning: exhaustive rename detection was skipped due to too many files." \
    stderr_case exact-rename-skip-notice pass
  FAKE_GIT_STDERR="error: unable to read 'you may want to set your diff.renameLimit variable'" \
    stderr_case error-carrying-notice-text fail
  FAKE_GIT_STDERR="error: x See \"git help gc\" for manual housekeeping." \
    stderr_case error-carrying-gc-text fail
  FAKE_GIT_STDERR="warning: exhaustive rename detection was skipped due to too many files. extra" \
    stderr_case notice-with-suffix fail
  export -n FAKE_GIT_STDERR 2>/dev/null || true

  # A pack entry that resolves to different content with and without the
  # multi-pack-index: the scan must read what a push would send.
  if ! command -v python3 >/dev/null 2>&1; then
    echo "SKIP: real-pack-index-* — python3 is not available to build the pack index"
  else
    # relabel_pack <repo> <blob-id-to-claim>: write a newer single-object
    # pack holding a benign blob whose index lists it under the given id.
    relabel_pack() {
      local repo="$1" claim="$2" benign pack
      benign="$(printf 'id=benign\n' | git -C "${repo}" hash-object -w --stdin)"
      pack="$(echo "${benign}" | git -C "${repo}" pack-objects -q "${repo}/.git/objects/pack/pack")"
      git -C "${repo}" prune-packed
      chmod u+w "${repo}/.git/objects/pack/pack-${pack}.idx"
      python3 -I -c '
import hashlib, struct, sys
path, new = sys.argv[1], bytes.fromhex(sys.argv[2])
d = bytearray(open(path, "rb").read())
assert d[:4] == b"\xfftOc" and struct.unpack(">I", d[1028:1032])[0] == 1
d[1032:1052] = new
for i in range(256):
    struct.pack_into(">I", d, 8 + i * 4, 1 if i >= new[0] else 0)
d[-20:] = hashlib.sha1(bytes(d[:-20])).digest()
open(path, "wb").write(bytes(d))
' "${repo}/.git/objects/pack/pack-${pack}.idx" "${claim}"
      touch -t 203001010000 "${repo}/.git/objects/pack/pack-${pack}."*
    }
    for midx_setting in default false; do
      dir="$(new_repo)"; base="$(git -C "${dir}" rev-parse HEAD)"
      printf 'id=%s\n' "$(random_key)" > "${dir}/secret.txt"
      git -C "${dir}" add secret.txt; git -C "${dir}" commit -qm s
      oid="$(git -C "${dir}" rev-parse HEAD:secret.txt)"
      # O alone in a pack covered by the multi-pack-index; the commit and
      # tree stay loose so reading them does not select O's pack first.
      echo "${oid}" | git -C "${dir}" pack-objects -q "${dir}/.git/objects/pack/pack" >/dev/null
      git -C "${dir}" multi-pack-index write
      git -C "${dir}" prune-packed
      relabel_pack "${dir}" "${oid}"
      [ "${midx_setting}" = default ] || git -C "${dir}" config core.multiPackIndex false
      pushed="$(git -C "${dir}" cat-file -p "${oid}")"
      scan_history "${dir}" "${base}" "${base}..HEAD"
      if [ "${pushed}" = "id=benign" ]; then
        expect_scan_pass "real-pack-index-midx-${midx_setting}-matches-push"
      else
        expect_scan_fail "real-pack-index-midx-${midx_setting}-matches-push" "leaks found: 1"
      fi
    done
  fi
fi

echo ""
echo "${PASSES} passed, ${FAILURES} failed"
if [ "${FAILURES}" -gt 0 ]; then
  exit 1
fi
echo "All tests passed"
