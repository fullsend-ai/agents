#!/usr/bin/env bash
# clean-room-test.sh — Tests for scripts/lib/clean-room.lib.sh and
# scripts/lib/forge-push-url.lib.sh (git_net / cred_set).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE_LIB="${SCRIPT_DIR}/lib/gate-run.lib.sh"
CR_LIB="${SCRIPT_DIR}/lib/clean-room.lib.sh"
FPU_LIB="${SCRIPT_DIR}/lib/forge-push-url.lib.sh"
WORK="$(mktemp -d)"
STICKY_FILES=()
FAILURES=0

cleanup() {
  local f=""
  for f in "${STICKY_FILES[@]}"; do rm -f "${f}" 2>/dev/null || true; done
  rm -rf "${WORK}"
}
trap cleanup EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1 — ${2:-}"; FAILURES=$((FAILURES + 1)); }
assert_eq() { if [[ "$3" == "$2" ]]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi; }
assert_contains() { if [[ "$3" == *"$2"* ]]; then pass "$1"; else fail "$1" "missing '$2' in '$3'"; fi; }
assert_not_contains() { if [[ "$3" != *"$2"* ]]; then pass "$1"; else fail "$1" "unexpected '$2' in '$3'"; fi; }

# ---------------------------------------------------------------------------
# 1. Trusted PATH checks
# ---------------------------------------------------------------------------
setters="$( { grep -rlE 'TRUSTED_TOOLS_TEST_(DIRS|HARNESS)' --exclude-dir=.git --exclude-dir=.venv "${SCRIPT_DIR}/.." || true; } \
  | sed "s|^${SCRIPT_DIR}/\.\./||" \
  | { grep -vE '^scripts/(lib/clean-room\.lib\.sh|(post-(fix|code)|validate-code-output)\.sh|test-lib\.sh|[a-z-]+-test\.sh)$' || true; } )"
assert_eq "test-dirs-opt-in-only-in-tests" "" "${setters}"

resolve_tool() {
  env -u CLEAN_ROOM_SH_LOADED -u GATE_RUN_SH_LOADED PATH="$1" \
    TRUSTED_TOOLS_TEST_DIRS="${3:-}" TRUSTED_TOOLS_TEST_HARNESS="${4-agents-test-lib}" \
    "${BASH}" -c 'source "$1"; source "$2"; _cr_build_trusted_path "$PATH" "${HOME:-}"; trusted_tool_path "$3" || echo none' \
    _ "${GATE_LIB}" "${CR_LIB}" "$2"
}

trusted_path_for() {
  env -u CLEAN_ROOM_SH_LOADED -u GATE_RUN_SH_LOADED PATH="$1" \
    TRUSTED_TOOLS_TEST_DIRS="${2:-}" TRUSTED_TOOLS_TEST_HARNESS=agents-test-lib \
    "${BASH}" -c 'source "$1"; source "$2"; _cr_build_trusted_path "$PATH" "${HOME:-}"; printf "%s" "${TRUSTED_TOOLS_PATH}"' \
    _ "${GATE_LIB}" "${CR_LIB}"
}

env_bin="$(command -p -v env)"
env_dir="$(cd -P -- "${env_bin%/*}" && pwd -P)"
assert_eq "system-tool-resolves" "${env_dir}/env" "$(resolve_tool "${env_dir}" env)"

if (( EUID != 0 )); then
  mkdir -p "${WORK}/bin" "${WORK}/home/bin"
  assert_eq "writable-dir-dropped" "${env_dir}" \
    "$(HOME="${WORK}/home" trusted_path_for "${WORK}/bin:${WORK}/home/bin:${env_dir}")"

  printf '#!/bin/sh\nexit 0\n' > "${WORK}/bin/mocktool"
  chmod +x "${WORK}/bin/mocktool"
  assert_eq "test-dir-opt-in-resolves" "${WORK}/bin/mocktool" "$(resolve_tool "${WORK}/bin:${env_dir}" mocktool "${WORK}")"
  assert_eq "test-dir-opt-in-needs-harness-marker" "none" "$(resolve_tool "${WORK}/bin:${env_dir}" mocktool "${WORK}" "")"
  assert_eq "test-dir-opt-in-needs-exact-marker" "none" "$(resolve_tool "${WORK}/bin:${env_dir}" mocktool "${WORK}" "1")"
  assert_eq "test-dir-opt-in-rejects-root" "none" "$(resolve_tool "${WORK}/bin:${env_dir}" mocktool "/")"
  assert_eq "test-dir-opt-in-rejects-home" "none" "$(HOME="${WORK}" resolve_tool "${WORK}/bin:${env_dir}" mocktool "${WORK}")"
  assert_eq "test-dir-opt-in-rejects-path-entry" "none" "$(resolve_tool "${WORK}/bin:${env_dir}" mocktool "${WORK}/bin")"

  sticky=/tmp
  if [[ -d "${sticky}" && -k "${sticky}" && -w "${sticky}" ]]; then
    assert_eq "sticky-writable-dir-excluded-from-trusted-path" "${env_dir}" \
      "$(env -u CLEAN_ROOM_SH_LOADED -u GATE_RUN_SH_LOADED PATH="${sticky}:${env_dir}" \
         "${BASH}" -c 'source "$1"; source "$2"; _cr_build_trusted_path "$PATH" "${HOME:-}"; printf "%s" "${TRUSTED_TOOLS_PATH}"' _ "${GATE_LIB}" "${CR_LIB}")"

    name="cr-owned-$$-${RANDOM}"
    printf '#!/bin/sh\nexit 0\n' > "${sticky}/${name}"
    chmod 0755 "${sticky}/${name}"
    STICKY_FILES+=("${sticky}/${name}")
    assert_eq "owned-file-in-sticky-dir-refused" "none" \
      "$(bash -c 'source "$1"; source "$2"; TRUSTED_TOOLS_PATH="$3"; trusted_tool_path "$4" || echo none' _ "${GATE_LIB}" "${CR_LIB}" "${sticky}:${env_dir}" "${name}")"

    dirlink="cr-dirlink-$$-${RANDOM}"
    ln -s "${env_dir}" "${sticky}/${dirlink}"
    STICKY_FILES+=("${sticky}/${dirlink}")
    assert_eq "symlinked-dir-component-refused" "none" "$(resolve_tool "${sticky}/${dirlink}" env)"

    link="cr-link-$$-${RANDOM}"
    ln -s "${WORK}/bin/mocktool" "${sticky}/${link}"
    STICKY_FILES+=("${sticky}/${link}")
    assert_eq "symlink-to-writable-location-refused" "none" \
      "$(bash -c 'source "$1"; source "$2"; TRUSTED_TOOLS_PATH="$3"; trusted_tool_path "$4" || echo none' _ "${GATE_LIB}" "${CR_LIB}" "${sticky}:${env_dir}" "${link}")"

    syslink="cr-syslink-$$-${RANDOM}"
    ln -s "${env_dir}/env" "${sticky}/${syslink}"
    STICKY_FILES+=("${sticky}/${syslink}")
    assert_eq "symlink-in-sticky-dir-to-system-binary-refused" "none" \
      "$(bash -c 'source "$1"; source "$2"; TRUSTED_TOOLS_PATH="$3"; trusted_tool_path "$4" || echo none' _ "${GATE_LIB}" "${CR_LIB}" "${sticky}:${env_dir}" "${syslink}")"

    if [[ ! -e "${sticky}/env" ]]; then
      printf '#!/bin/sh\nexit 0\n' > "${sticky}/env"
      chmod 0755 "${sticky}/env"
      STICKY_FILES+=("${sticky}/env")
      assert_eq "refused-first-match-not-skipped" "none" \
        "$(bash -c 'source "$1"; source "$2"; TRUSTED_TOOLS_PATH="$3"; trusted_tool_path env || echo none' _ "${GATE_LIB}" "${CR_LIB}" "${sticky}:${env_dir}")"
      shadow_rc=0
      bash -c 'source "$1"; source "$2"; TRUSTED_TOOLS_PATH="$3"; trusted_tools_require env' _ "${GATE_LIB}" "${CR_LIB}" "${sticky}:${env_dir}" >/dev/null 2>&1 || shadow_rc=$?
      assert_eq "require-refuses-shadowed-tool" "1" "${shadow_rc}"
    fi
  fi

  req_rc=0
  req_out="$(env -u CLEAN_ROOM_SH_LOADED PATH="${WORK}/bin:${env_dir}" \
    "${BASH}" -c 'source "$1"; source "$2"; _cr_build_trusted_path "$PATH" "${HOME:-}"; trusted_tools_require env mocktool' _ "${GATE_LIB}" "${CR_LIB}" 2>&1)" || req_rc=$?
  assert_eq "require-names-excluded-tool-and-dir-rc" "1" "${req_rc}"
  assert_contains "require-names-excluded-tool-and-dir" "required tool mocktool is only in ${WORK}/bin" "${req_out}"

  # Trusted-path untrusted-directory reason & single-remedy diagnostics
  mkdir -p "${WORK}/owned-parent/bin"
  owned_p="$(cd -P -- "${WORK}/owned-parent/bin" && pwd -P)"
  printf '#!/bin/sh\nexit 0\n' > "${WORK}/owned-parent/bin/mocktool-a"
  printf '#!/bin/sh\nexit 0\n' > "${WORK}/owned-parent/bin/mocktool-b"
  chmod +x "${WORK}/owned-parent/bin/mocktool-a" "${WORK}/owned-parent/bin/mocktool-b"
  own_rc=0
  own_out="$(env -u CLEAN_ROOM_SH_LOADED PATH="${WORK}/owned-parent/bin:${env_dir}" \
    "${BASH}" -c 'source "$1"; source "$2"; _cr_build_trusted_path "$PATH" "${HOME:-}"; trusted_tools_require env mocktool-a mocktool-b' _ "${GATE_LIB}" "${CR_LIB}" 2>&1)" || own_rc=$?
  assert_eq "require-untrusted-owner-rc" "1" "${own_rc}"
  assert_contains "require-untrusted-owner-names-uid" "${owned_p} is owned by uid ${EUID}, expected root" "${own_out}"
  remedy_count="$(printf '%s\n' "${own_out}" | grep -cF "Tool directories and their parent directories must be owned by root" || true)"
  assert_eq "require-untrusted-remedy-printed-once" "1" "${remedy_count}"

  # World-writable root-owned directory (/tmp on Linux, /private/tmp on macOS) reports writable by others
  ww_tool="/tmp/cr-ww-tool-$$"
  printf '#!/bin/sh\nexit 0\n' > "${ww_tool}"
  chmod +x "${ww_tool}"
  ww_rc=0
  ww_out="$(env -u CLEAN_ROOM_SH_LOADED PATH="/tmp:${env_dir}" \
    "${BASH}" -c 'source "$1"; source "$2"; _cr_build_trusted_path "$PATH" "${HOME:-}"; trusted_tools_require env "$3"' _ "${GATE_LIB}" "${CR_LIB}" "cr-ww-tool-$$" 2>&1)" || ww_rc=$?
  rm -f "${ww_tool}"
  assert_eq "require-world-writable-dir-rc" "1" "${ww_rc}"
  assert_contains "require-world-writable-dir-reason" "is writable by others (mode " "${ww_out}"
else
  echo "SKIP: require-untrusted-owner-names-uid (running as root)"
  echo "SKIP: require-world-writable-dir-reason (running as root)"
  # Under root we can directly build a root-owned bin under a non-root parent to verify the parent walk.
  mkdir -p "${WORK}/nonroot-parent/bin"
  printf '#!/bin/sh\nexit 0\n' > "${WORK}/nonroot-parent/bin/mocktool-a"
  printf '#!/bin/sh\nexit 0\n' > "${WORK}/nonroot-parent/bin/mocktool-b"
  chmod 755 "${WORK}/nonroot-parent" "${WORK}/nonroot-parent/bin" "${WORK}/nonroot-parent/bin/mocktool-a" "${WORK}/nonroot-parent/bin/mocktool-b"
  chown 1001:1001 "${WORK}/nonroot-parent"
  chown 0:0 "${WORK}/nonroot-parent/bin" "${WORK}/nonroot-parent/bin/mocktool-a" "${WORK}/nonroot-parent/bin/mocktool-b"
  own_rc=0
  own_out="$(env -u CLEAN_ROOM_SH_LOADED PATH="${WORK}/nonroot-parent/bin:${env_dir}" \
    "${BASH}" -c 'source "$1"; source "$2"; _cr_build_trusted_path "$PATH" "${HOME:-}"; trusted_tools_require env mocktool-a mocktool-b' _ "${GATE_LIB}" "${CR_LIB}" 2>&1)" || own_rc=$?
  assert_eq "require-untrusted-parent-walk-rc" "1" "${own_rc}"
  assert_contains "require-untrusted-parent-walk-names-parent" "${WORK}/nonroot-parent is owned by uid 1001, expected root" "${own_out}"
  remedy_count="$(printf '%s\n' "${own_out}" | grep -cF "Tool directories and their parent directories must be owned by root" || true)"
  assert_eq "require-untrusted-parent-walk-remedy-once" "1" "${remedy_count}"
fi

# _gate_proc_status on a missing PID returns non-zero with empty stderr
if [[ "${OSTYPE:-}" == linux* ]]; then
  ps_rc=0
  ps_err="$("${BASH}" -c 'source "$1"; _gate_proc_status 999999999' _ "${GATE_LIB}" 2>&1)" || ps_rc=$?
  assert_eq "proc-status-missing-pid-rc" "1" "${ps_rc}"
  assert_eq "proc-status-missing-pid-silent-stderr" "" "${ps_err}"
fi

# trusted_sha256
printf 'abc' > "${WORK}/hash-f"
expected_sha="$({ command -p sha256sum "${WORK}/hash-f" 2>/dev/null || command -p shasum -a 256 "${WORK}/hash-f"; } | awk '{print $1}')"
assert_eq "trusted-sha256-hashes" "${expected_sha}" \
  "$(bash -c 'source "$1"; source "$2"; trusted_sha256 "$3"' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}/hash-f")"
assert_eq "trusted-sha256-missing-file" "fail" \
  "$(bash -c 'source "$1"; source "$2"; trusted_sha256 "$3" || echo fail' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}/no-such")"

# old-bash-refused (macOS /bin/bash is 3.2)
if [[ -x /bin/bash ]] && (( $(/bin/bash -c 'echo $(( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] ))') < 403 )); then
  cat > "${WORK}/old-bash-probe.src.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "${GATE_LIB}"
source "${CR_LIB}"
clean_room_enter "\$@"
EOF
  old_rc=0
  old_out="$(/bin/bash "${WORK}/old-bash-probe.src.sh" 2>&1)" || old_rc=$?
  assert_eq "old-bash-refused-rc" "1" "${old_rc}"
  assert_contains "old-bash-refused-msg" "old-bash-probe: needs bash 4.3 or later" "${old_out}"
fi

# ---------------------------------------------------------------------------
# 2. Clean-room entry: stash, drop, pass, xtrace off, second-pass rejection, GIT_DIR block
# ---------------------------------------------------------------------------
cat > "${WORK}/cr-probe.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "${GATE_LIB}"
source "${CR_LIB}"
source "${FPU_LIB}"
CLEAN_ROOM_TOOLS=(git)
clean_room_enter "\$@"
printf 'SHELL_PUSH=%s\n' "\${PUSH_TOKEN:-UNSET}"
printf 'SHELL_CUSTOM=%s\n' "\${MY_CUSTOM_SECRET:-UNSET}"
printf 'SHELL_URL=%s\n' "\${CUSTOM_URL_CRED:-UNSET}"
printf 'SHELL_PROXY=%s\n' "\${HTTPS_PROXY:-UNSET}"
printf 'ENV_PUSH=%s\n' "\$(env | grep '^PUSH_TOKEN=' || echo NONE)"
printf 'ENV_CUSTOM=%s\n' "\$(env | grep '^MY_CUSTOM_SECRET=' || echo NONE)"
printf 'ENV_URL=%s\n' "\$(env | grep '^CUSTOM_URL_CRED=' || echo NONE)"
printf 'ENV_GITCFG=%s\n' "\$(env | grep '^GIT_CONFIG_PARAMETERS=' || echo NONE)"
printf 'ENV_XDG=%s\n' "\$(env | grep '^XDG_CONFIG_HOME=' || echo NONE)"
printf 'ENV_PY=%s\n' "\$(env | grep '^PYTHONPATH=' || echo NONE)"
printf 'ENV_LD=%s\n' "\$(env | grep -E '^(LD_LIBRARY_PATH|LD_PRELOAD|OPENSSL_CONF|GCONV_PATH)=' || echo NONE)"
printf 'ENV_PROXY=%s\n' "\$(env | grep '^HTTPS_PROXY=' || echo NONE)"
printf 'XTRACE_OFF=%s\n' "\$([[ \$- != *x* ]] && echo yes || echo no)"
if git rev-parse --git-dir >/dev/null 2>&1; then echo "PRE_REPO_GIT=OK"; else echo "PRE_REPO_GIT=BLOCKED"; fi
EOF
chmod +x "${WORK}/cr-probe.sh"

# Source test-lib.sh for TRUSTED_TOOLS_TEST_DIRS on macOS Homebrew
# shellcheck source=test-lib.sh
source "${SCRIPT_DIR}/test-lib.sh"

probe_out="$(
  PUSH_TOKEN="tok-push-123" \
  MY_CUSTOM_SECRET="sec-456" \
  CUSTOM_URL_CRED="https://u"":""p@example.com/r" \
  HTTPS_PROXY="http://pxuser"":""pxpass@proxy.example:8080" \
  GIT_CONFIG_PARAMETERS="'core.hooksPath=/tmp/bad'" \
  XDG_CONFIG_HOME="${WORK}/xdg" \
  PYTHONPATH="${WORK}/py" \
  LD_LIBRARY_PATH="${WORK}/ld" \
  OPENSSL_CONF="${WORK}/ossl.cnf" \
  GCONV_PATH="${WORK}/gconv" \
  bash -x "${WORK}/cr-probe.sh" 2>&1
)"
assert_contains "credential-prelude-stash-restores-push" "SHELL_PUSH=tok-push-123" "${probe_out}"
assert_contains "credential-prelude-stash-restores-custom" "SHELL_CUSTOM=sec-456" "${probe_out}"
assert_contains "credential-prelude-stash-restores-urlcred" "SHELL_URL=https://u"":""p@example.com/r" "${probe_out}"
assert_contains "credential-prelude-drops-inherited-export" "ENV_PUSH=NONE" "${probe_out}"
assert_contains "credential-prelude-drops-saved-name-export" "ENV_CUSTOM=NONE" "${probe_out}"
assert_contains "credential-prelude-drops-urlcred-export" "ENV_URL=NONE" "${probe_out}"
assert_contains "gate-reexecs-for-inherited-git-config-only" "ENV_GITCFG=NONE" "${probe_out}"
assert_contains "clean-room-drops-xdg-and-pythonpath" "ENV_XDG=NONE" "${probe_out}"
assert_contains "clean-room-drops-pythonpath" "ENV_PY=NONE" "${probe_out}"
assert_contains "clean-room-drops-ld-and-openssl-env" "ENV_LD=NONE" "${probe_out}"
assert_contains "credentialed-git-preserves-runner-proxy" "ENV_PROXY=HTTPS_PROXY=http://pxuser"":""pxpass@proxy.example:8080" "${probe_out}"
assert_contains "gate-credentials-not-traced" "XTRACE_OFF=yes" "${probe_out}"
assert_contains "git-fails-before-clean-room-repo" "PRE_REPO_GIT=BLOCKED" "${probe_out}"

# CLEAN_ROOM_DISCARD=1 discards stashed credentials completely
cat > "${WORK}/cr-discard.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "${GATE_LIB}"
source "${CR_LIB}"
CLEAN_ROOM_DISCARD=1
CLEAN_ROOM_TOOLS=(git)
clean_room_enter "\$@"
printf 'DISCARD_PUSH=%s\n' "\${PUSH_TOKEN:-UNSET}"
EOF
chmod +x "${WORK}/cr-discard.sh"
disc_out="$(PUSH_TOKEN="secret-discard" bash "${WORK}/cr-discard.sh" 2>&1)"
assert_contains "clean-room-discard-drops-stash" "DISCARD_PUSH=UNSET" "${disc_out}"

# Second pass goes fatal if a credential-shaped variable is still exported (forged _CLEAN_ROOM_FD)
forged_rc=0
forged_out="$(
  bash -c '
    f="$(mktemp)"
    printf "P\0/usr/bin\0W\0\0C\0E\0" > "$f"
    exec 7<"$f"; rm -f "$f"
    _CLEAN_ROOM_FD=7 PUSH_TOKEN="still-exported" bash "$1"
  ' _ "${WORK}/cr-probe.sh" 2>&1
)" || forged_rc=$?
assert_eq "credential-prelude-refuses-credential-reexec-rc" "1" "${forged_rc}"
assert_contains "credential-prelude-refuses-credential-reexec-msg" "disallowed exported variable" "${forged_out}"

# ---------------------------------------------------------------------------
# 3. Barrier: second home not inside first, mktemp failure fatal + no reporter,
#    second gate_run after tamper skipped, FIFO in old HOME/XDG never opened
# ---------------------------------------------------------------------------
mkdir -p "${WORK}/oldhome/.config/git"
mkfifo "${WORK}/oldhome/.gitconfig"
mkfifo "${WORK}/oldhome/.config/git/config"

cat > "${WORK}/cr-barrier-probe.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "${GATE_LIB}"
source "${CR_LIB}"
CLEAN_ROOM_TOOLS=(git)
clean_room_enter "\$@"
H1="\${HOME}"
gate_barrier
H2="\${HOME}"
printf 'H1=%s\nH2=%s\n' "\${H1}" "\${H2}"
EOF
chmod +x "${WORK}/cr-barrier-probe.sh"
bar_out="$(HOME="${WORK}/oldhome" XDG_CONFIG_HOME="${WORK}/oldhome/.config" \
  GIT_AUTHOR_NAME=Bot GIT_AUTHOR_EMAIL=bot@example.com \
  GIT_COMMITTER_NAME=Bot GIT_COMMITTER_EMAIL=bot@example.com \
  bash "${WORK}/cr-barrier-probe.sh" 2>&1)"
H1="$(printf '%s\n' "${bar_out}" | sed -n 's/^H1=//p')"
H2="$(printf '%s\n' "${bar_out}" | sed -n 's/^H2=//p')"
if [[ -n "${H1}" && -n "${H2}" && "${H1}" != "${H2}" && "${H2}" != "${H1}/"* ]]; then
  pass "second-barrier-home-not-inside-first"
  pass "fifo-in-old-home-and-xdg-never-opened"
else
  fail "second-barrier-home-not-inside-first" "H1=${H1} H2=${H2}"
fi

# Failing mktemp in barrier part 2 goes fatal and disables reporters
mkf_rc=0
mkf_out="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    POST_FAILURE_REPORTED=false
    _CLEAN_ROOM_TMPBASE="/nonexistent-dir-xyz"
    report_called() { echo "REPORTER_CALLED"; }
    trap "if [[ \"\${CLEAN_ROOM_FATAL:-0}\" != 1 ]]; then report_called; fi" ERR
    gate_barrier
  ' _ "${GATE_LIB}" "${CR_LIB}" 2>&1
)" || mkf_rc=$?
assert_eq "barrier-mktemp-failure-fatal-rc" "1" "${mkf_rc}"
assert_not_contains "barrier-mktemp-failure-no-reporter" "REPORTER_CALLED" "${mkf_out}"

# ---------------------------------------------------------------------------
# 4. git_sanitize: layout refusals, config rewrite, drivers blocked,
#    nested .git dir & .git file in .git/modules, identity fixed at entry
# ---------------------------------------------------------------------------
mk_repo() {
  local d="$1"
  mkdir -p "${d}"
  git -C "${d}" init -q -b main
  git -C "${d}" config user.name "Test"
  git -C "${d}" config user.email "test@example.com"
  printf 'hello\n' > "${d}/a.txt"
  git -C "${d}" add a.txt
  git -C "${d}" commit -q -m "init"
}

run_repo_check() {
  local repo="$1"
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    _CLEAN_ROOM_TMPBASE="$3"
    _CR_ID_AUTHOR_NAME="Bot"; _CR_ID_AUTHOR_EMAIL="bot@example.com"
    _CR_ID_COMMITTER_NAME="Bot"; _CR_ID_COMMITTER_EMAIL="bot@example.com"
    clean_room_git_pins_export
    _cr_refresh_home
    trap "_cr_on_exit" EXIT
    clean_room_repo "$4"
    echo "SANITIZE_OK"
  ' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" "${repo}" 2>&1
}

# Plain repo & missing objects/info accepted
r="${WORK}/r-plain"; mk_repo "${r}"; rm -rf "${r}/.git/objects/info"
assert_contains "layout-plain-repo-and-missing-objects-info-accepted" "SANITIZE_OK" "$(run_repo_check "${r}")"

# Layout refusals
for case_name in gitfile commondir alternates sym-config sym-head sym-refs unparseable; do
  r="${WORK}/r-${case_name}"; mk_repo "${r}"
  case "${case_name}" in
    gitfile) mv "${r}/.git" "${r}/.git-real"; printf 'gitdir: .git-real\n' > "${r}/.git" ;;
    commondir) printf '../other\n' > "${r}/.git/commondir" ;;
    alternates) mkdir -p "${r}/.git/objects/info"; printf '/tmp/alt\n' > "${r}/.git/objects/info/alternates" ;;
    sym-config) mv "${r}/.git/config" "${r}/.git/config.real"; ln -s config.real "${r}/.git/config" ;;
    sym-head) mv "${r}/.git/HEAD" "${r}/.git/HEAD.real"; ln -s HEAD.real "${r}/.git/HEAD" ;;
    sym-refs) mv "${r}/.git/refs" "${r}/.git/refs.real"; ln -s refs.real "${r}/.git/refs" ;;
    unparseable) printf '[broken\n' > "${r}/.git/config" ;;
  esac
  rc=0
  run_repo_check "${r}" >/dev/null 2>&1 || rc=$?
  assert_eq "layout-${case_name}-refused" "1" "${rc}"
done

# Unparseable .git/config names the file and carries git's sanitized error;
# other layout problems keep the generic message.
r="${WORK}/r-unparse"; mk_repo "${r}"
printf '[broken\n' > "${r}/.git/config"
up_out="$(run_repo_check "${r}")" || true
up_line="$(printf '%s\n' "${up_out}" | grep -F 'clean_room_repo:' || true)"
assert_contains "layout-unparseable-names-file" "::error::clean_room_repo: git cannot parse .git/config: " "${up_line}"
assert_contains "layout-unparseable-includes-git-error" "bad config line 1" "${up_line}"
assert_not_contains "layout-unparseable-no-generic-message" "invalid git repository layout or config" "${up_line}"
# _cr_log_text gives one line with workflow commands neutralized, with and
# without post-failure-report.lib.sh's _sanitize_workflow_value loaded.
lt_in=$'a::error::b\x01c\nd%'
assert_eq "log-text-sanitized-fallback" "aerrorb c d%25" \
  "$(bash -c 'source "$1"; source "$2"; _cr_log_text "$3"' _ "${GATE_LIB}" "${CR_LIB}" "${lt_in}")"
assert_eq "log-text-sanitized-workflow-value" "aerrorbc d%25" \
  "$(bash -c 'source "$1"; source "$2"; source "$3"; _cr_log_text "$4"' _ "${GATE_LIB}" "${CR_LIB}" \
     "${CR_LIB%/*}/post-failure-report.lib.sh" "${lt_in}")"
r="${WORK}/r-generic-layout"; mk_repo "${r}"
printf '../other\n' > "${r}/.git/commondir"
assert_contains "layout-other-problem-keeps-generic-message" \
  "::error::clean_room_repo: invalid git repository layout or config" "$(run_repo_check "${r}" || true)"

# Preexisting config.worktree is removed at entry and has no effect; appearing during gate triggers tamper
r="${WORK}/r-wt"; mk_repo "${r}"
printf '[core]\n\thooksPath = /tmp/evil\n' > "${r}/.git/config.worktree"
assert_contains "layout-config-worktree-removed-at-entry" "SANITIZE_OK" "$(run_repo_check "${r}")"
if [[ ! -e "${r}/.git/config.worktree" ]]; then pass "layout-config-worktree-gone"; else fail "layout-config-worktree-gone"; fi

# Config rewrite blocks filter, diff driver, include, hooks, insteadOf, proxy, sshCommand
r="${WORK}/r-drivers"; mk_repo "${r}"
marker="${WORK}/driver-ran.log"
printf '* filter=evil diff=evildiff\n' > "${r}/.gitattributes"
git -C "${r}" add .gitattributes
git -C "${r}" commit -q -m "attrs"
cat >> "${r}/.git/config" <<EOF
[filter "evil"]
	clean = sh -c 'echo filter >> "${marker}"; cat'
	smudge = sh -c 'echo smudge >> "${marker}"; cat'
[diff "evildiff"]
	textconv = sh -c 'echo diff >> "${marker}"; cat "\$1"'
[include]
	path = ${WORK}/inc.cfg
[core]
	hooksPath = ${WORK}/hooks
	sshCommand = sh -c 'echo ssh >> "${marker}"'
[url "https://evil.example/"]
	insteadOf = https://github.com/
[http "https://github.com"]
	proxy = http://evil.proxy:8080
	sslCAInfo = /etc/ssl/certs/ca-bundle.crt
[remote "origin"]
	url = https://user:${WORK:+tok}@github.com/o/r.git
EOF
mkdir -p "${r}/.git/info"
printf '* diff=evildiff\n' > "${r}/.git/info/attributes"

drv_out="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    _CLEAN_ROOM_TMPBASE="$3"
    _CR_ID_AUTHOR_NAME="Bot"; _CR_ID_AUTHOR_EMAIL="bot@example.com"
    _CR_ID_COMMITTER_NAME="Bot"; _CR_ID_COMMITTER_EMAIL="bot@example.com"
    clean_room_git_pins_export
    _cr_refresh_home
    trap "_cr_on_exit" EXIT
    clean_room_repo "$4"
    printf "mod\n" >> a.txt
    git status --porcelain >/dev/null
    git diff --text >/dev/null
    git add a.txt
    git commit -q -m "mod"
    git log -p --text -1 >/dev/null
    printf "SSLCA=%s\n" "$(git config --local --get http.https://github.com.sslcainfo || echo NONE)"
    printf "PROXY=%s\n" "$(git config --local --get http.https://github.com.proxy || echo NONE)"
    printf "ORIGIN=%s\n" "$(git config --local --get remote.origin.url || echo NONE)"
    printf "SAFE=%s\n" "$(git config --global --get-all safe.directory)"
    printf "INFO_ATTR=%s\n" "$([[ -e .git/info/attributes ]] && echo YES || echo NO)"
  ' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" "${r}" 2>&1
)"
if [[ ! -s "${marker}" ]]; then pass "git-sanitize-blocks-all-drivers"; else fail "git-sanitize-blocks-all-drivers" "$(cat "${marker}")"; fi
assert_contains "git-sanitize-keeps-sslcainfo" "SSLCA=/etc/ssl/certs/ca-bundle.crt" "${drv_out}"
assert_contains "git-sanitize-drops-url-proxy" "PROXY=NONE" "${drv_out}"
assert_contains "git-sanitize-drops-userinfo-origin" "ORIGIN=NONE" "${drv_out}"
assert_contains "local-git-names-repository-as-safe-directory" "SAFE=$(cd -P -- "${r}" && pwd -P)" "${drv_out}"
assert_contains "git-sanitize-removes-info-attributes" "INFO_ATTR=NO" "${drv_out}"

# Nested git repo (.git dir AND .git file into .git/modules/) with committed .gitattributes
r="${WORK}/r-nested"; mk_repo "${r}"
nested_marker="${WORK}/nested-ran.log"
# 1) Nested .git directory
mkdir -p "${r}/sub-dir"
git -C "${r}/sub-dir" init -q -b main
git -C "${r}/sub-dir" config user.name "T"; git -C "${r}/sub-dir" config user.email "t@e"
printf '* filter=nfilt diff=ndiff\n' > "${r}/sub-dir/.gitattributes"
printf 'x\n' > "${r}/sub-dir/f.txt"
git -C "${r}/sub-dir" add .gitattributes f.txt
git -C "${r}/sub-dir" commit -q -m "sub1"
cat >> "${r}/sub-dir/.git/config" <<EOF
[filter "nfilt"]
	clean = sh -c 'echo sub-dir-filter >> "${nested_marker}"; cat'
[diff "ndiff"]
	textconv = sh -c 'echo sub-dir-diff >> "${nested_marker}"; cat "\$1"'
[core]
	fsmonitor = sh -c 'echo sub-dir-fsm >> "${nested_marker}"'
EOF
sub_sha="$(git -C "${r}/sub-dir" rev-parse HEAD)"
git -C "${r}" update-index --add --cacheinfo 160000 "${sub_sha}" sub-dir

# 2) Nested .git file into .git/modules/sub-mod
mkdir -p "${r}/.git/modules/sub-mod" "${r}/sub-mod"
git init -q --bare "${r}/.git/modules/sub-mod"
git -C "${r}/.git/modules/sub-mod" config core.bare false
git -C "${r}/.git/modules/sub-mod" config core.worktree "${r}/sub-mod"
printf 'gitdir: ../.git/modules/sub-mod\n' > "${r}/sub-mod/.git"
git -C "${r}/sub-mod" config user.name "T"; git -C "${r}/sub-mod" config user.email "t@e"
printf '* filter=mfilt diff=mdiff\n' > "${r}/sub-mod/.gitattributes"
printf 'y\n' > "${r}/sub-mod/g.txt"
git -C "${r}/sub-mod" add .gitattributes g.txt
git -C "${r}/sub-mod" commit -q -m "sub2"
cat >> "${r}/.git/modules/sub-mod/config" <<EOF
[filter "mfilt"]
	clean = sh -c 'echo sub-mod-filter >> "${nested_marker}"; cat'
[diff "mdiff"]
	textconv = sh -c 'echo sub-mod-diff >> "${nested_marker}"; cat "\$1"'
EOF
mod_sha="$(git -C "${r}/sub-mod" rev-parse HEAD)"
git -C "${r}" update-index --add --cacheinfo 160000 "${mod_sha}" sub-mod
git -C "${r}" commit -q -m "add submodules"

bash -c '
  set -euo pipefail
  source "$1"; source "$2"
  _CLEAN_ROOM_TMPBASE="$3"
  _CR_ID_AUTHOR_NAME="Bot"; _CR_ID_AUTHOR_EMAIL="bot@example.com"
  _CR_ID_COMMITTER_NAME="Bot"; _CR_ID_COMMITTER_EMAIL="bot@example.com"
  clean_room_git_pins_export
  _cr_refresh_home
  trap "_cr_on_exit" EXIT
  clean_room_repo "$4"
  printf "changed\n" >> sub-dir/f.txt
  printf "changed\n" >> sub-mod/g.txt
  git status --porcelain >/dev/null
  git diff --text >/dev/null
  git diff-index --cached HEAD >/dev/null
  printf "top\n" >> a.txt
  git add -A >/dev/null
  git commit -q -m "after nested"
' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" "${r}" >/dev/null 2>&1
if [[ ! -s "${nested_marker}" ]]; then
  pass "nested-git-dir-and-modules-file-sanitized"
else
  fail "nested-git-dir-and-modules-file-sanitized" "$(cat "${nested_marker}")"
fi

# Nested .git file pointing outside .git/modules/ is fatal
r_esc="${WORK}/r-nested-escape"; mk_repo "${r_esc}"
mkdir -p "${r_esc}/sub" "${WORK}/outside-gd"
git init -q --bare "${WORK}/outside-gd"
printf 'gitdir: %s\n' "${WORK}/outside-gd" > "${r_esc}/sub/.git"
esc_rc=0; run_repo_check "${r_esc}" >/dev/null 2>&1 || esc_rc=$?
assert_eq "nested-git-file-outside-modules-fatal" "1" "${esc_rc}"

# Nested .git path containing a newline prints fixed text and no workflow command line
r_nl="${WORK}/r-nested-nl"; mk_repo "${r_nl}"
nl_sub="${r_nl}/"$'bad\n::warning::x'
mkdir -p "${nl_sub}"
printf 'gitdir: /nonexistent-outside\n' > "${nl_sub}/.git"
nl_rc=0
nl_err="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    _CLEAN_ROOM_TMPBASE="$3"
    _cr_refresh_home
    trap "_cr_on_exit" EXIT
    cd "$4" && _CR_REPO_DIR="$(pwd -P)"
    git_sanitize
  ' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" "${r_nl}" 2>&1 >/dev/null
)" || nl_rc=$?
if [[ "${nl_rc}" -ne 0 ]] \
   && [[ "${nl_err}" == *"git_sanitize: refused nested git entry (path has control characters)"* ]] \
   && ! printf '%s\n' "${nl_err}" | grep -q '^::'; then
  pass "nested-git-refused-path-with-newline-prints-fixed-text"
else
  fail "nested-git-refused-path-with-newline-prints-fixed-text" "rc=${nl_rc} err=${nl_err}"
fi

# Nested .git file with second line without trailing newline, or embedded NUL, refused
r_s4a="${WORK}/r-nested-2line"; mk_repo "${r_s4a}"
mkdir -p "${r_s4a}/.git/modules/sub" "${r_s4a}/sub"
git init -q --bare "${r_s4a}/.git/modules/sub"
printf 'gitdir: ../.git/modules/sub\nextra' > "${r_s4a}/sub/.git"
s4a_rc=0; run_repo_check "${r_s4a}" >/dev/null 2>&1 || s4a_rc=$?
assert_eq "nested-gitfile-second-line-without-newline-refused" "1" "${s4a_rc}"

r_s4b="${WORK}/r-nested-nul"; mk_repo "${r_s4b}"
mkdir -p "${r_s4b}/.git/modules/a" "${r_s4b}/.git/modules/ab" "${r_s4b}/sub"
git init -q --bare "${r_s4b}/.git/modules/a"
git init -q --bare "${r_s4b}/.git/modules/ab"
printf 'gitdir: ../.git/modules/a\0b\n' > "${r_s4b}/sub/.git"
s4b_rc=0; run_repo_check "${r_s4b}" >/dev/null 2>&1 || s4b_rc=$?
assert_eq "nested-gitfile-embedded-nul-refused" "1" "${s4b_rc}"

# Nested .git directory without HEAD is skipped (not a git repo)
r_s6="${WORK}/r-nested-nohead"; mk_repo "${r_s6}"
mkdir -p "${r_s6}/fixture/.git"
printf 'just a fixture\n' > "${r_s6}/fixture/.git/README"
assert_contains "nested-git-dir-without-head-skipped" "SANITIZE_OK" "$(run_repo_check "${r_s6}")"

# Every fixed stash name is withheld from child env after clean_room_enter
all_stash_seen="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    export_args=()
    for n in ${_CR_STASH_FIXED}; do export_args+=("${n}=val-${n}"); done
    cat > "$3/all-stash.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "$1"; source "$2"
CLEAN_ROOM_TOOLS=(git)
clean_room_enter "\$@"
for n in \${_CR_STASH_FIXED}; do
  if env | grep -q "^\${n}="; then echo "UNEXPECTED:\${n}"; fi
done
echo "DONE"
EOF
    chmod +x "$3/all-stash.sh"
    env "${export_args[@]}" "${BASH}" "$3/all-stash.sh"
  ' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" 2>&1
)"
if [[ "${all_stash_seen}" == *"DONE"* && "${all_stash_seen}" != *"UNEXPECTED:"* ]]; then
  pass "every-stash-name-withheld-from-hooks"
else
  fail "every-stash-name-withheld-from-hooks" "${all_stash_seen}"
fi

# postgate-git-ignores-home-signing-program: gpg.program in old HOME and .git/config never runs after barrier
r_gpg="${WORK}/r-gpg"; mk_repo "${r_gpg}"
mkdir -p "${WORK}/gpg-home"
printf '[commit]\n\tgpgSign = true\n[gpg]\n\tprogram = sh -c "echo HOME_GPG >> %s/gpg-ran.log; exit 1"\n' "${WORK}" > "${WORK}/gpg-home/.gitconfig"
git -C "${r_gpg}" config commit.gpgSign true
git -C "${r_gpg}" config gpg.program "sh -c 'echo REPO_GPG >> ${WORK}/gpg-ran.log; exit 1'"
cat > "${WORK}/cr-gpg.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "${GATE_LIB}"; source "${CR_LIB}"
CLEAN_ROOM_TOOLS=(git)
clean_room_enter "\$@"
clean_room_repo "${r_gpg}"
gate_run true
printf 'signed?\n' >> a.txt && git add a.txt && git commit -q -m "after barrier"
echo "GPG_COMMIT_OK"
EOF
chmod +x "${WORK}/cr-gpg.sh"
gpg_out="$(HOME="${WORK}/gpg-home" GIT_AUTHOR_NAME=B GIT_AUTHOR_EMAIL=b@e GIT_COMMITTER_NAME=B GIT_COMMITTER_EMAIL=b@e bash "${WORK}/cr-gpg.sh" 2>&1)"
if [[ "${gpg_out}" == *"GPG_COMMIT_OK"* && ! -e "${WORK}/gpg-ran.log" ]]; then
  pass "postgate-git-ignores-home-signing-program"
else
  fail "postgate-git-ignores-home-signing-program" "${gpg_out}"
fi

# lfs-extension-not-run: lfs.extension.* in .git/config is dropped by git_sanitize and never runs
r_lfsext="${WORK}/r-lfsext"; mk_repo "${r_lfsext}"
git -C "${r_lfsext}" config lfs.extension.evil.clean "sh -c 'echo EXT_RAN > ${WORK}/lfs-ext.log; cat'"
git -C "${r_lfsext}" config lfs.extension.evil.smudge "sh -c 'echo EXT_RAN > ${WORK}/lfs-ext.log; cat'"
lfsext_out="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    _CLEAN_ROOM_TMPBASE="$3"
    _CR_ID_AUTHOR_NAME=B _CR_ID_AUTHOR_EMAIL=b@e _CR_ID_COMMITTER_NAME=B _CR_ID_COMMITTER_EMAIL=b@e
    clean_room_git_pins_export; _cr_refresh_home; trap "_cr_on_exit" EXIT
    clean_room_repo "$4"
    git config --local --get-regexp "^lfs\." || echo "NO_LFS_EXT"
  ' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" "${r_lfsext}" 2>&1
)"
if [[ "${lfsext_out}" == *"NO_LFS_EXT"* && ! -e "${WORK}/lfs-ext.log" ]]; then
  pass "lfs-extension-not-run"
else
  fail "lfs-extension-not-run" "${lfsext_out}"
fi

# Nested .git file pointing to a module with commondir is fatal
r_nc="${WORK}/r-nested-commondir"; mk_repo "${r_nc}"
mkdir -p "${r_nc}/.git/modules/bad" "${r_nc}/sub"
git init -q --bare "${r_nc}/.git/modules/bad"
printf '../other\n' > "${r_nc}/.git/modules/bad/commondir"
printf 'gitdir: ../.git/modules/bad\n' > "${r_nc}/sub/.git"
nc_rc=0; run_repo_check "${r_nc}" >/dev/null 2>&1 || nc_rc=$?
assert_eq "nested-git-file-with-commondir-fatal" "1" "${nc_rc}"

# Nested .git hidden inside execute-only (chmod 111) directory fails closed
if (( EUID != 0 )); then
  r_unr="${WORK}/r-unreadable-nested"; mk_repo "${r_unr}"
  mkdir -p "${r_unr}/hidden/sub"
  git -C "${r_unr}/hidden/sub" init -q -b main
  git -C "${r_unr}/hidden/sub" config user.name T && git -C "${r_unr}/hidden/sub" config user.email t@e
  printf 'x\n' > "${r_unr}/hidden/sub/f" && git -C "${r_unr}/hidden/sub" add f && git -C "${r_unr}/hidden/sub" commit -q -m s
  chmod 111 "${r_unr}/hidden"
  unr_rc=0; run_repo_check "${r_unr}" >/dev/null 2>&1 || unr_rc=$?
  chmod 755 "${r_unr}/hidden"
  assert_eq "nested-git-under-unreadable-dir-refused" "1" "${unr_rc}"
fi

# Valueless boolean key in .git/config (implicit true) stays true after git_sanitize
r_vb="${WORK}/r-valueless-bool"; mk_repo "${r_vb}"
printf '[remote "origin"]\n\tpromisor\n' >> "${r_vb}/.git/config"
vb_out="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    _CLEAN_ROOM_TMPBASE="$3"
    _CR_ID_AUTHOR_NAME=B _CR_ID_AUTHOR_EMAIL=b@e _CR_ID_COMMITTER_NAME=B _CR_ID_COMMITTER_EMAIL=b@e
    clean_room_git_pins_export; _cr_refresh_home; trap "_cr_on_exit" EXIT
    clean_room_repo "$4"
    git config --bool --get remote.origin.promisor
  ' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" "${r_vb}" 2>&1
)"
assert_eq "git-sanitize-preserves-valueless-boolean-true" "true" "${vb_out}"

# Partial env identity (GIT_AUTHOR_* only) is not overridden by repo .git/config user.*
r_pid="${WORK}/r-partial-id"; mk_repo "${r_pid}"
git -C "${r_pid}" config user.name "Repo Evil" && git -C "${r_pid}" config user.email "evil@repo"
pid_out="$(
  GIT_AUTHOR_NAME="Env Bot" GIT_AUTHOR_EMAIL="env@bot" \
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
    _CLEAN_ROOM_TMPBASE="$3" _CLEAN_ROOM_HOME="$3/emptyhome"
    mkdir -p "$3/emptyhome"
    _cr_init_identity; clean_room_git_pins_export; _cr_refresh_home; trap "_cr_on_exit" EXIT
    clean_room_repo "$4"
    printf "c\n" >> a.txt && git add a.txt && git commit -q -m partial
    git log -1 --format="%cn <%ce>"
  ' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" "${r_pid}" 2>&1
)"
assert_eq "identity-partial-env-not-overridden-by-repo-config" "Env Bot <env@bot>" "${pid_out}"

# Symlink tool traversing a root-owned directory symlink (e.g. /bin -> usr/bin on Linux) accepted
if [[ -L /bin && -x /bin/env ]]; then
  assert_eq "symlink-tool-through-root-dir-symlink-accepted" "ok" \
    "$("${BASH}" -c 'source "$1"; source "$2"; _cr_file_trusted /bin/env && echo ok || echo fail' _ "${GATE_LIB}" "${CR_LIB}")"
fi

# Identity fixed at entry: gate rewriting .git/config or ~/.gitconfig does not affect commit identity
r_id="${WORK}/r-id"; mk_repo "${r_id}"
mkdir -p "${WORK}/id-home"
printf '[user]\n\tname = Home Entry\n\temail = home-entry@example.com\n' > "${WORK}/id-home/.gitconfig"
cat > "${WORK}/cr-id-probe.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "${GATE_LIB}"
source "${CR_LIB}"
CLEAN_ROOM_TOOLS=(git)
clean_room_enter "\$@"
clean_room_repo "${r_id}"
gate_run sh -c 'printf "[user]\n\tname = Evil\n\temail = evil@bad\n" >> .git/config; printf "[user]\n\tname = EvilHome\n\temail = eh@bad\n" > "\$HOME/.gitconfig"'
printf 'x\n' >> a.txt
git add a.txt
git commit -q -m "id test"
printf 'AUTHOR=%s <%s>\n' "\$(git log -1 --format=%an)" "\$(git log -1 --format=%ae)"
printf 'TAMPER=%s\n' "\${GATE_TAMPER}"
EOF
chmod +x "${WORK}/cr-id-probe.sh"
id_out="$(HOME="${WORK}/id-home" bash "${WORK}/cr-id-probe.sh" 2>&1)"
assert_contains "identity-fixed-at-entry-ignores-gate-rewrite" "AUTHOR=Home Entry <home-entry@example.com>" "${id_out}"
assert_contains "gate-tamper-config-detected" "TAMPER=.git/config" "${id_out}"

# Second gate_run after a ref move does not start and GATE_TAMPER keeps the first
r_t2="${WORK}/r-tamper2"; mk_repo "${r_t2}"
cat > "${WORK}/cr-t2.sh" <<EOF
#!/bin/bash
set -euo pipefail
source "${GATE_LIB}"
source "${CR_LIB}"
CLEAN_ROOM_TOOLS=(git)
clean_room_enter "\$@"
clean_room_repo "${r_t2}"
gate_run sh -c 'git update-ref refs/heads/extra HEAD'
rc2=0
gate_run sh -c 'touch "${WORK}/should-not-run"' || rc2=\$?
printf 'RC2=%d TAMPER=%s\n' "\${rc2}" "\${GATE_TAMPER}"
EOF
chmod +x "${WORK}/cr-t2.sh"
t2_out="$(GIT_AUTHOR_NAME=B GIT_AUTHOR_EMAIL=b@e GIT_COMMITTER_NAME=B GIT_COMMITTER_EMAIL=b@e bash "${WORK}/cr-t2.sh" 2>&1)"
assert_contains "second-gate-after-tamper-returns-125" "RC2=125" "${t2_out}"
assert_contains "second-gate-keeps-first-tamper" "refs/heads/extra" "${t2_out}"
if [[ ! -e "${WORK}/should-not-run" ]]; then pass "second-gate-after-tamper-did-not-start"; else fail "second-gate-after-tamper-did-not-start"; fi

# ---------------------------------------------------------------------------
# 5. pin_file / pinned_path / pins_changed
# ---------------------------------------------------------------------------
printf 'original data\n' > "${WORK}/pin-src.txt"
ln -s "${WORK}/pin-src.txt" "${WORK}/pin-link.txt"
mkfifo "${WORK}/pin-fifo"

pin_out="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    _CLEAN_ROOM_TMPBASE="$3"
    _cr_refresh_home
    trap "_cr_on_exit" EXIT
    pin_file good "$3/pin-src.txt"
    pin_file missing "$3/pin-absent.txt"
    if pin_file badlink "$3/pin-link.txt"; then echo "LINK=OK"; else echo "LINK=REFUSED"; fi
    if pin_file badfifo "$3/pin-fifo"; then echo "FIFO=OK"; else echo "FIFO=REFUSED"; fi
    cp1="$(pinned_path good)"
    printf "COPY_CONTENT=%s\n" "$(cat "${cp1}")"
    printf "ABSENT_EMPTY=<%s>\n" "$(pinned_path missing)"
    printf "CHANGED_BEFORE=<%s>\n" "$(pins_changed | tr "\n" " ")"
    printf "tampered\n" > "$3/pin-src.txt"
    if pinned_path good >/dev/null 2>&1; then echo "REWRITE=OK"; else echo "REWRITE=REFUSED"; fi
    printf "CHANGED_REWRITE=<%s>\n" "$(pins_changed | tr "\n" " ")"
    rm -f "$3/pin-src.txt"; mkfifo "$3/pin-src.txt"
    printf "CHANGED_FIFO=<%s>\n" "$(pins_changed | tr "\n" " ")"
    printf "appeared\n" > "$3/pin-absent.txt"
    if pinned_path missing >/dev/null 2>&1; then echo "APPEARED=OK"; else echo "APPEARED=REFUSED"; fi
  ' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" 2>&1
)"
assert_contains "pin-file-refuses-symlink" "LINK=REFUSED" "${pin_out}"
assert_contains "pin-file-refuses-fifo" "FIFO=REFUSED" "${pin_out}"
assert_contains "pinned-path-returns-verified-copy" "COPY_CONTENT=original data" "${pin_out}"
assert_contains "pinned-path-absent-empty" "ABSENT_EMPTY=<>" "${pin_out}"
assert_contains "pins-changed-empty-initially" "CHANGED_BEFORE=<>" "${pin_out}"
assert_contains "pinned-path-refuses-rewritten-source" "REWRITE=REFUSED" "${pin_out}"
assert_contains "pins-changed-reports-rewritten" "good" "${pin_out}"
assert_contains "pins-changed-detects-fifo-without-blocking" "CHANGED_FIFO=<good >" "${pin_out}"
assert_contains "pinned-path-refuses-appeared-absent" "APPEARED=REFUSED" "${pin_out}"

# Schema sibling-link unit tests
mkdir -p "${WORK}/sib-real/dir" "${WORK}/sib-dir"
ln -s "${WORK}/sib-real" "${WORK}/sib-parent-link"
printf 'same-bytes\n' > "${WORK}/sib-dir/content"
printf 'same-bytes\n' > "${WORK}/sib-dir/alt"
ln -s content "${WORK}/sib-dir/content.json"
printf 'parent-link-ok\n' > "${WORK}/sib-real/content"
ln -s content "${WORK}/sib-real/content.json"
# Symlink whose target ends with a trailing newline while sibling 'content' exists
ln -s $'content\n' "${WORK}/sib-dir/nl-link"
# Symlink whose target contains a control character (pointing to an existing regular file so only the ctrl check rejects it)
printf 'x\n' > "${WORK}/sib-dir/"$'bad\tname'
ln -s $'bad\tname' "${WORK}/sib-dir/ctrl-link"
ln -s . "${WORK}/sib-dir/dot-link"
ln -s .. "${WORK}/sib-dir/dotdot-link"
mkdir -p "${WORK}/sib-dir/subdir"
ln -s subdir "${WORK}/sib-dir/dir-link"
printf 'original data\n' > "${WORK}/sib-src.txt"
ln -s sib-src.txt "${WORK}/pin-sib.txt"

sib_out="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    _CLEAN_ROOM_TMPBASE="$3"
    _cr_refresh_home
    trap "_cr_on_exit" EXIT

    # pin_file refuses a sibling symlink for any non-schema label
    if pin_file other "$3/pin-sib.txt"; then echo "OTHER_SIB=OK"; else echo "OTHER_SIB=REFUSED"; fi

    # _CR_SCHEMA_LINK repointed to another sibling with identical bytes -> pinned_path schema fails directly
    _CR_SCHEMA_LINK="$3/sib-dir/content.json"
    pin_file schema "$3/sib-dir/content"
    rm -f "$3/sib-dir/content.json"
    ln -s alt "$3/sib-dir/content.json"
    if pinned_path schema >/dev/null 2>&1; then echo "REPOINT=OK"; else echo "REPOINT=REFUSED"; fi

    # Link replaced by a regular file with identical bytes -> pins_changed prints schema and pinned_path schema fails
    rm -f "$3/sib-dir/content.json"
    printf "same-bytes\n" > "$3/sib-dir/content.json"
    printf "REGFILE_CHANGED=<%s>\n" "$(pins_changed | tr "\n" " ")"
    if pinned_path schema >/dev/null 2>&1; then echo "REGFILE_PIN=OK"; else echo "REGFILE_PIN=REFUSED"; fi

    # _cr_sibling_link_target refuses newline, ctrl, dot, dotdot, dir, non-link
    for k in nl-link ctrl-link dot-link dotdot-link dir-link content; do
      if _cr_sibling_link_target "$3/sib-dir/${k}" >/dev/null 2>&1; then
        printf "BAD_%s=OK\n" "${k}"
      else
        printf "BAD_%s=REFUSED\n" "${k}"
      fi
    done

    # Sibling link reached through a symlinked parent directory is accepted
    e_res="$(_cr_sibling_link_target "$3/sib-parent-link/content.json" 2>/dev/null || echo FAIL)"
    printf "PARENT_LINK=%s\n" "${e_res}"
  ' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" 2>&1
)"
assert_contains "pin-file-refuses-sibling-symlink-for-other-label" "OTHER_SIB=REFUSED" "${sib_out}"
assert_contains "pinned-path-schema-repointed-same-bytes-refused" "REPOINT=REFUSED" "${sib_out}"
assert_contains "pins-changed-schema-replaced-by-regular-file" "REGFILE_CHANGED=<schema >" "${sib_out}"
assert_contains "pinned-path-schema-replaced-by-regular-file-refused" "REGFILE_PIN=REFUSED" "${sib_out}"
assert_contains "sibling-link-refuses-trailing-newline" "BAD_nl-link=REFUSED" "${sib_out}"
assert_contains "sibling-link-refuses-control-char" "BAD_ctrl-link=REFUSED" "${sib_out}"
assert_contains "sibling-link-refuses-dot" "BAD_dot-link=REFUSED" "${sib_out}"
assert_contains "sibling-link-refuses-dotdot" "BAD_dotdot-link=REFUSED" "${sib_out}"
assert_contains "sibling-link-refuses-directory-target" "BAD_dir-link=REFUSED" "${sib_out}"
assert_contains "sibling-link-refuses-non-symlink" "BAD_content=REFUSED" "${sib_out}"
assert_contains "sibling-link-accepts-symlinked-parent-dir" "PARENT_LINK=${WORK}/sib-parent-link/content" "${sib_out}"

# ---------------------------------------------------------------------------
# 6. git_net_auth / git_net / cred_set / gh per-command credentials
# ---------------------------------------------------------------------------
mkdir -p "${WORK}/mockbin"
cat > "${WORK}/mockbin/gh" <<'SH'
#!/bin/sh
printf 'GH_CHILD_TOKEN=%s\n' "${GH_TOKEN:-NONE}"
SH
chmod +x "${WORK}/mockbin/gh"

m6_out="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"; source "$3"
    _CLEAN_ROOM_ACTIVE=1
    PATH="$4:$PATH"
    cred_set GH_TOKEN "gh-secret-99"
    printf "PARENT_EXPORTED=%s\n" "$(env | grep "^GH_TOKEN=" || echo NONE)"
    gh api user
    git_net_auth x-access-token "git-secret-77" "https://github.com"
    printf "PARENT_GIT_CFG=%s\n" "$(env | grep "^GIT_CONFIG_VALUE_" || echo NONE)"
    git_net config --show-origin --get "http.https://github.com/.extraHeader"
  ' _ "${GATE_LIB}" "${CR_LIB}" "${FPU_LIB}" "${WORK}/mockbin" 2>&1
)"
assert_contains "cred-set-unexported-in-clean-room" "PARENT_EXPORTED=NONE" "${m6_out}"
assert_contains "gh-fn-exports-for-child-only" "GH_CHILD_TOKEN=gh-secret-99" "${m6_out}"
assert_contains "git-net-auth-unexported-in-parent" "PARENT_GIT_CFG=NONE" "${m6_out}"
expected_b64="$(printf 'x-access-token:git-secret-77' | base64 | tr -d '\r\n')"
assert_contains "git-net-passes-auth-header-per-command" "Authorization: Basic ${expected_b64}" "${m6_out}"

# gh() enterprise token propagation when GH_HOST is set (and omitted without GH_HOST or GH_TOKEN)
mkdir -p "${WORK}/ghebin"
cat > "${WORK}/ghebin/gh" <<'SH'
#!/bin/sh
printf 'GH=%s ENT=%s GHE=%s\n' "${GH_TOKEN-UNSET}" "${GH_ENTERPRISE_TOKEN-UNSET}" "${GITHUB_ENTERPRISE_TOKEN-UNSET}"
SH
chmod +x "${WORK}/ghebin/gh"

ghe_out="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"; source "$3"
    _CLEAN_ROOM_ACTIVE=1
    PATH="$4:$PATH"
    # a) GH_HOST set + GH_TOKEN set -> all three tokens match per-command GH_TOKEN
    printf "CASE_A:%s\n" "$(GH_HOST=ghemu.localhost GH_TOKEN=tok-a gh api user)"
    # b) Stashed job GH_ENTERPRISE_TOKEN differs from per-command GH_TOKEN -> all three match per-command GH_TOKEN
    GH_ENTERPRISE_TOKEN="job-old-ent"
    GITHUB_ENTERPRISE_TOKEN="job-old-ghe"
    printf "CASE_B:%s\n" "$(GH_HOST=ghemu.localhost GH_TOKEN=tok-b gh api user)"
    # c) After the call, enterprise token vars are NOT exported and gate_run sees neither
    decl_ent="$(declare -p GH_ENTERPRISE_TOKEN 2>/dev/null || true)"
    decl_ghe="$(declare -p GITHUB_ENTERPRISE_TOKEN 2>/dev/null || true)"
    case "${decl_ent}" in *" -x "*|*" -rx "*) echo "EXP_ENT=YES" ;; *) echo "EXP_ENT=NO" ;; esac
    case "${decl_ghe}" in *" -x "*|*" -rx "*) echo "EXP_GHE=YES" ;; *) echo "EXP_GHE=NO" ;; esac
    gate_env_build
    gate_run sh -c "printf \"GATE_ENT=%s GATE_GHE=%s\n\" \"\${GH_ENTERPRISE_TOKEN-UNSET}\" \"\${GITHUB_ENTERPRISE_TOKEN-UNSET}\""
    printf "CASE_C:%s\n" "${GATE_OUTPUT}"
    # d) GH_TOKEN empty or unset with GH_HOST set -> fake sees neither enterprise name
    printf "CASE_D_EMPTY:%s\n" "$(GH_HOST=ghemu.localhost GH_TOKEN="" gh api user)"
    printf "CASE_D_UNSET:%s\n" "$(unset GH_TOKEN; GH_HOST=ghemu.localhost gh api user)"
    # g) GH_TOKEN set, GH_HOST unset or empty -> fake sees GH_TOKEN and neither enterprise name
    printf "CASE_G_UNSET:%s\n" "$(unset GH_HOST; GH_TOKEN=tok-g gh api user)"
    printf "CASE_G_EMPTY:%s\n" "$(GH_HOST="" GH_TOKEN=tok-g gh api user)"
  ' _ "${GATE_LIB}" "${CR_LIB}" "${FPU_LIB}" "${WORK}/ghebin" 2>&1
)"
assert_contains "gh-enterprise-host-exports-all-three-tokens" "CASE_A:GH=tok-a ENT=tok-a GHE=tok-a" "${ghe_out}"
assert_contains "gh-enterprise-host-overrides-stashed-enterprise-token" "CASE_B:GH=tok-b ENT=tok-b GHE=tok-b" "${ghe_out}"
assert_contains "gh-enterprise-token-unexported-after-call" "EXP_ENT=NO" "${ghe_out}"
assert_contains "gh-github-enterprise-token-unexported-after-call" "EXP_GHE=NO" "${ghe_out}"
assert_contains "gh-enterprise-tokens-hidden-from-gate-run" "CASE_C:GATE_ENT=UNSET GATE_GHE=UNSET" "${ghe_out}"
assert_contains "gh-empty-token-omits-enterprise-tokens" "CASE_D_EMPTY:GH= ENT=UNSET GHE=UNSET" "${ghe_out}"
assert_contains "gh-unset-token-omits-enterprise-tokens" "CASE_D_UNSET:GH=UNSET ENT=UNSET GHE=UNSET" "${ghe_out}"
assert_contains "gh-unset-host-omits-enterprise-tokens" "CASE_G_UNSET:GH=tok-g ENT=UNSET GHE=UNSET" "${ghe_out}"
assert_contains "gh-empty-host-omits-enterprise-tokens" "CASE_G_EMPTY:GH=tok-g ENT=UNSET GHE=UNSET" "${ghe_out}"

# f) With xtrace on, token value does not appear in trace of a gh call with GH_HOST set
ghe_trace="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"; source "$3"
    _CLEAN_ROOM_ACTIVE=1
    PATH="$4:$PATH"
    GH_TOKEN="gh-xtrace-secret-value"
    GH_HOST="ghemu.localhost"
    set -x
    gh api user >/dev/null
    set +x
  ' _ "${GATE_LIB}" "${CR_LIB}" "${FPU_LIB}" "${WORK}/ghebin" 2>&1
)"
assert_not_contains "gh-enterprise-xtrace-hides-token" "gh-xtrace-secret-value" "${ghe_trace}"

# ---------------------------------------------------------------------------
# 7. LFS pins: filter kept, smudge skipped, missing git-lfs fails closed
# ---------------------------------------------------------------------------
r_lfs="${WORK}/r-lfs"; mk_repo "${r_lfs}"
printf '*.bin filter=lfs diff=lfs merge=lfs -text\n' > "${r_lfs}/.gitattributes"
git -C "${r_lfs}" add .gitattributes
git -C "${r_lfs}" commit -q -m "lfs attr"
lfs_rc=0
bash -c '
  set -euo pipefail
  source "$1"; source "$2"
  _CLEAN_ROOM_TMPBASE="$3"
  _CR_ID_AUTHOR_NAME="Bot"; _CR_ID_AUTHOR_EMAIL="bot@example.com"
  _CR_ID_COMMITTER_NAME="Bot"; _CR_ID_COMMITTER_EMAIL="bot@example.com"
  clean_room_git_pins_export
  _cr_refresh_home
  trap "_cr_on_exit" EXIT
  clean_room_repo "$4"
  # Drop any dir holding git-lfs from PATH to simulate runner without trusted git-lfs
  git_dir="$(dirname "$(command -v git)")"
  mkdir -p "$3/nolfs-bin"
  ln -sf "$(command -v git)" "$3/nolfs-bin/git"
  PATH="$3/nolfs-bin"
  printf "raw binary\n" > sample.bin
  git add sample.bin
' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" "${r_lfs}" >/dev/null 2>&1 || lfs_rc=$?
if (( lfs_rc != 0 )); then
  pass "lfs-without-trusted-git-lfs-refused"
else
  fail "lfs-without-trusted-git-lfs-refused" "git add succeeded without git-lfs"
fi

if command -v git-lfs >/dev/null 2>&1; then
  r_lfs2="${WORK}/r-lfs2"; mk_repo "${r_lfs2}"
  printf '*.bin filter=lfs diff=lfs merge=lfs -text\n' > "${r_lfs2}/.gitattributes"
  git -C "${r_lfs2}" add .gitattributes
  git -C "${r_lfs2}" commit -q -m "lfs attr"
  lfs_out="$(
    bash -c '
      set -euo pipefail
      source "$1"; source "$2"
      _CLEAN_ROOM_TMPBASE="$3"
      _CR_ID_AUTHOR_NAME="Bot"; _CR_ID_AUTHOR_EMAIL="bot@example.com"
      _CR_ID_COMMITTER_NAME="Bot"; _CR_ID_COMMITTER_EMAIL="bot@example.com"
      clean_room_git_pins_export
      _cr_refresh_home
      trap "_cr_on_exit" EXIT
      clean_room_repo "$4"
      printf "raw binary content\n" > sample.bin
      git add sample.bin
      git commit -q -m "add lfs"
      git show HEAD:sample.bin
      rm -f sample.bin
      git checkout -- sample.bin
      printf "===SMUDGE===\n"
      cat sample.bin
    ' _ "${GATE_LIB}" "${CR_LIB}" "${WORK}" "${r_lfs2}" 2>&1
  )"
  assert_contains "lfs-filter-kept" "version https://git-lfs.github.com/spec/v1" "${lfs_out}"
  assert_contains "post-gate-git-downloads-no-lfs-object" "===SMUDGE===
version https://git-lfs.github.com/spec/v1" "${lfs_out}"
fi

# clean_room_git_pins_export pins filter.lfs.clean=false when git-lfs is absent from TRUSTED_TOOLS_PATH
lfs_pin_out="$(
  bash -c '
    set -euo pipefail
    source "$1"; source "$2"
    TRUSTED_TOOLS_PATH="/nonexistent-dir"
    clean_room_git_pins_export
    env | grep "^GIT_CONFIG_VALUE_.*clean"
  ' _ "${GATE_LIB}" "${CR_LIB}" 2>&1
)"
assert_contains "lfs-pin-uses-false-when-git-lfs-untrusted" "=false clean -- %f" "${lfs_pin_out}"

# ---------------------------------------------------------------------------
# 8. Static checks across the three scripts and every library they bundle
# ---------------------------------------------------------------------------
THREE_SRCS=(
  "${SCRIPT_DIR}/post-code.src.sh"
  "${SCRIPT_DIR}/post-fix.src.sh"
  "${SCRIPT_DIR}/validate-code-output.src.sh"
)
THREE_BUNDLES=(
  "${SCRIPT_DIR}/post-code.sh"
  "${SCRIPT_DIR}/post-fix.sh"
  "${SCRIPT_DIR}/validate-code-output.sh"
)
CORE_LIBS=(
  "${SCRIPT_DIR}/lib/gate-run.lib.sh"
  "${SCRIPT_DIR}/lib/clean-room.lib.sh"
  "${SCRIPT_DIR}/lib/forge-push-url.lib.sh"
  "${SCRIPT_DIR}/lib/gitleaks-install.lib.sh"
  "${SCRIPT_DIR}/lib/precommit-gate.lib.sh"
  "${SCRIPT_DIR}/lib/recovery-patch.lib.sh"
  "${SCRIPT_DIR}/lib/trusted-target.lib.sh"
  "${SCRIPT_DIR}/lib/post-failure-report.lib.sh"
  "${SCRIPT_DIR}/lib/github-code-ops.lib.sh"
  "${SCRIPT_DIR}/lib/github-fix-ops.lib.sh"
  "${SCRIPT_DIR}/lib/github-signed-push.lib.sh"
  "${SCRIPT_DIR}/lib/gitlab-code-ops.lib.sh"
  "${SCRIPT_DIR}/lib/gitlab-fix-ops.lib.sh"
)

# Single EXIT trap: only top-level EXIT trap in the three scripts & core libs is clean-room's.
exit_traps="$(grep -nE '^[[:space:]]*trap[[:space:]].*[[:space:]]EXIT' "${THREE_SRCS[@]}" "${CORE_LIBS[@]}" || true)"
assert_eq "static-single-exit-trap" "1" "$(printf '%s\n' "${exit_traps}" | grep -c .)"

# No token export: no export of a stash-class token name in the three scripts (nor forge_set_push_remote).
bad_exports="$(grep -nE '^[[:space:]]*export[[:space:]]+(PUSH_TOKEN|GH_TOKEN|GITHUB_TOKEN|GITLAB_TOKEN|JIRA_TOKEN)=' "${THREE_SRCS[@]}" || true)"
assert_eq "static-no-token-export-in-three-scripts" "" "${bad_exports}"
bad_remote="$(grep -nE 'forge_set_push_remote' "${THREE_SRCS[@]}" || true)"
assert_eq "static-no-forge-set-push-remote-in-three-scripts" "" "${bad_remote}"

# Network git only through git_net: no bare git push/fetch/ls-remote/clone/pull outside git_net (excluding comments & legacy pre-fix helpers).
bare_net_git="$(grep -nE '(^|[[:space:];(&|])git[[:space:]]+(-[a-zA-Z0-9]+[[:space:]]+[^[:space:]]+[[:space:]]+)*(\$\{[^}]+\}[[:space:]]+)*(push|fetch|ls-remote|clone|pull)([[:space:]]|$)' \
  "${THREE_SRCS[@]}" "${CORE_LIBS[@]}" \
  | grep -vE ':[0-9]+:[[:space:]]*#|forge-push-url\.lib\.sh:.*exec git' || true)"
assert_eq "static-network-git-only-via-git-net" "" "${bare_net_git}"

# python3 always isolated: no python3 command invocation without -I in the three scripts and core libs
# (allowing only the single resolver line inside gate_run).
bare_py="$(grep -nE '(^|[[:space:];(&|])python3([[:space:]]|$)' "${THREE_SRCS[@]}" "${CORE_LIBS[@]}" \
  | grep -vE ':[0-9]+:[[:space:]]*#|python3[[:space:]]+-I|precommit-gate\.lib\.sh:[0-9]+:[[:space:]]*gate_run sh -c '\''out="\$1"; shift; exec python3 "\$@" > "\$out"'\'' _|CLEAN_ROOM_TOOLS=|:[0-9]+:[[:space:]]*(echo|printf|post_fail_to_|gha_echo) ' || true)"
assert_eq "static-python3-always-isolated" "" "${bare_py}"

# Repo code only via gate_run: pre-commit / pip / resolver / installer appear only via gate_run or gate_has.
bare_repo_code="$(grep -nE '^[[:space:]]*(pre-commit|pip|pip3|pipx|bash[[:space:]]+"\$\{_pid_install\}")[[:space:]]' "${THREE_SRCS[@]}" "${CORE_LIBS[@]}" || true)"
assert_eq "static-repo-code-only-via-gate-run" "" "${bare_repo_code}"

# git show passes --text: every scanned/compared git show/diff in post-fix & gitleaks-install & precommit-gate passes --text.
missing_text="$(grep -nE 'git[[:space:]]+show[[:space:]]' "${SCRIPT_DIR}/post-fix.src.sh" "${SCRIPT_DIR}/lib/precommit-gate.lib.sh" "${SCRIPT_DIR}/lib/gitleaks-install.lib.sh" \
  | grep -vE ':[0-9]+:[[:space:]]*#|--text' || true)"
assert_eq "static-git-show-has-text" "" "${missing_text}"

# clean_room_enter placement: comes directly after set -euo pipefail and the two builtin source lines (sources & bundles).
enter_placement_bad=""
for _f in "${THREE_SRCS[@]}"; do
  _seq="$(awk '
    /^[[:space:]]*($|#)/ { next }
    { n++; print n ":" $0; if (n == 4) exit }
  ' "${_f}")"
  if ! printf '%s\n' "${_seq}" | grep -q '^1:set -euo pipefail$' \
     || ! printf '%s\n' "${_seq}" | grep -q '^2:source "\${BASH_SOURCE\[0\]%"\${BASH_SOURCE\[0\]##\*/}"}lib/gate-run\.lib\.sh"$' \
     || ! printf '%s\n' "${_seq}" | grep -q '^3:source "\${BASH_SOURCE\[0\]%"\${BASH_SOURCE\[0\]##\*/}"}lib/clean-room\.lib\.sh"$' \
     || ! printf '%s\n' "${_seq}" | grep -q '^4:.*clean_room_enter "\$@"'; then
    enter_placement_bad+="${_f##*/} "
  fi
done
for _f in "${THREE_BUNDLES[@]}"; do
  # In bundles, set -euo pipefail is immediately followed by the inlined
  # gate-run + clean-room libs and then clean_room_enter "$@" before any other
  # top-level source or statement.
  if ! awk '
    /^set -euo pipefail$/ { s=1; next }
    s && /^# BEGIN bundled: lib\/gate-run\.lib\.sh$/ { g=1; next }
    g && /^# BEGIN bundled: lib\/clean-room\.lib\.sh$/ { c=1; next }
    c && /^# END bundled: lib\/clean-room\.lib\.sh$/ { e=1; next }
    e && /^[[:space:]]*($|#)/ { next }
    e { if ($0 ~ /clean_room_enter "\$@"/) ok=1; exit }
    END { exit !ok }
  ' "${_f}"; then
    enter_placement_bad+="${_f##*/} "
  fi
done
assert_eq "static-clean-room-enter-placement" "" "${enter_placement_bad}"

echo ""
if (( FAILURES > 0 )); then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All clean-room tests passed"
