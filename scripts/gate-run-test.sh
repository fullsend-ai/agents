#!/usr/bin/env bash
# gate-run-test.sh — Tests for scripts/lib/gate-run.lib.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${SCRIPT_DIR}/lib/gate-run.lib.sh"
WORK="$(mktemp -d)"
FAILURES=0
BG_PIDS=()

cleanup() {
  local p=""
  for p in "${BG_PIDS[@]}"; do
    kill -KILL "${p}" 2>/dev/null || true
  done
  rm -rf "${WORK}"
}
trap cleanup EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1 — ${2:-}"; FAILURES=$((FAILURES + 1)); }

assert_eq() {
  if [[ "$3" == "$2" ]]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

assert_contains() {
  if [[ "$3" == *"$2"* ]]; then pass "$1"; else fail "$1" "missing '$2' in '$3'"; fi
}

assert_not_contains() {
  if [[ "$3" != *"$2"* ]]; then pass "$1"; else fail "$1" "unexpected '$2' in '$3'"; fi
}

# shellcheck source=lib/gate-run.lib.sh
source "${LIB}"

# --- survivor-check-pause-waits (portable) ---
pause_start="${EPOCHREALTIME/./}"
# shellcheck disable=SC2123 # PATH is replaced inside the subshell on purpose
( PATH="${WORK}/nonexistent"; _gate_pause ) </dev/null
pause_us=$(( ${EPOCHREALTIME/./} - pause_start ))
if (( pause_us >= 50000 )); then
  pass "survivor-check-pause-waits"
else
  fail "survivor-check-pause-waits" "paused ${pause_us} us"
fi

# --- gate_run refuses subshell / command substitution ---
sub_rc=0
sub_out="$(gate_run true 2>&1)" || sub_rc=$?
assert_eq "gate-run-refuses-subshell-rc" "1" "${sub_rc}"
assert_contains "gate-run-refuses-subshell-msg" "subshell" "${sub_out}"

# --- gate_run returns 125 without starting anything when GATE_TAMPER is set ---
tamper_marker="${WORK}/tamper-ran"
tamper_rc=0
GATE_TAMPER="refs" gate_run sh -c "touch '${tamper_marker}'" || tamper_rc=$?
assert_eq "gate-run-tamper-returns-125" "125" "${tamper_rc}"
if [[ ! -e "${tamper_marker}" ]]; then
  pass "gate-run-tamper-skips-exec"
else
  fail "gate-run-tamper-skips-exec" "command ran despite GATE_TAMPER"
fi

# --- gate_has checks GATE_ENV_PATH with builtins only ---
mkdir -p "${WORK}/gbin"
printf '#!/bin/sh\necho prefix-tool\n' > "${WORK}/gbin/my-hook-tool"
chmod +x "${WORK}/gbin/my-hook-tool"
# shellcheck disable=SC2034 # read by the sourced library
GATE_ENV_PATH="${WORK}/gbin"
if gate_has my-hook-tool && ! gate_has no-such-tool-xyz; then
  pass "gate-has-checks-gate-path"
else
  fail "gate-has-checks-gate-path"
fi

# --- gate-hook-environment-allowlisted (env allowlist, invalid name, proxies, fds) ---
env_out="$(
  env \
    "PUSH_TOKEN=tok-secret-value" \
    "CUSTOM_SECRET_VAR=hidden-val" \
    "A-TOKEN=invalid-name-secret" \
    "LANG=C.UTF-8" \
    "LC_ALL=C.UTF-8" \
    "XDG_CACHE_HOME=${WORK}/xdg-cache" \
    "GIT_AUTHOR_NAME=Bot" \
    "HTTP_PROXY=http://alice:s3cr3t@proxy.example:8080" \
    "HTTPS_PROXY=https://bob:pw@proxy.example:8443/?token=nope" \
    "PIP_INDEX_URL=https://user:pass@pypi.example/simple" \
    "PIP_EXTRA_INDEX_URL=https://user:pass@pypi.example/simple?secret=1" \
    bash -c '
      set -euo pipefail
      source "$1"
      exec 9<<<"fd9-secret-content"
      gate_env_build
      gate_run sh -c "env; if [ -e /dev/fd/9 ] || [ -e /proc/self/fd/9 ]; then echo FD9=OPEN; else echo FD9=CLOSED; fi"
      printf "===CAPTURED===\n%s\n" "${GATE_OUTPUT}"
    ' _ "${LIB}" 2>&1
)"
assert_contains "gate-hook-environment-allowlisted-lang" "LANG=C.UTF-8" "${env_out}"
assert_contains "gate-hook-environment-allowlisted-xdg" "XDG_CACHE_HOME=${WORK}/xdg-cache" "${env_out}"
assert_contains "gate-hook-environment-allowlisted-author" "GIT_AUTHOR_NAME=Bot" "${env_out}"
assert_contains "gate-hook-environment-allowlisted-proxy-stripped" "HTTP_PROXY=http://proxy.example:8080" "${env_out}"
assert_not_contains "gate-hook-environment-allowlisted-proxy-no-pass" "s3cr3t" "${env_out}"
assert_not_contains "gate-hook-environment-allowlisted-proxy-query-withheld" "HTTPS_PROXY=" "${env_out}"
assert_contains "gate-hook-environment-allowlisted-pip-stripped" "PIP_INDEX_URL=https://pypi.example/simple" "${env_out}"
assert_not_contains "gate-hook-environment-allowlisted-pip-query-withheld" "PIP_EXTRA_INDEX_URL=" "${env_out}"
assert_not_contains "gate-hook-environment-allowlisted-no-push-token-val" "tok-secret-value" "${env_out}"
assert_not_contains "gate-hook-environment-allowlisted-no-custom-val" "hidden-val" "${env_out}"
assert_not_contains "gate-hook-environment-allowlisted-no-invalid-name" "invalid-name-secret" "${env_out}"
assert_contains "gate-hook-environment-allowlisted-logs-withheld-name" "CUSTOM_SECRET_VAR" "${env_out}"
assert_contains "gate-hook-environment-allowlisted-fd9-closed" "FD9=CLOSED" "${env_out}"

# --- CLEAN_ROOM_* control vars are not passed and not listed in GATE_ENV_WITHHELD ---
cr_ctrl_out="$(
  env "CLEAN_ROOM_TOOLS=x" "SOME_JOB_VAR=y" bash -c '
    set -euo pipefail
    source "$1"
    gate_env_build
    printf "WITHHELD=<%s>\n" "${GATE_ENV_WITHHELD}"
    printf "ENV=<%s>\n" "${GATE_ENV[*]}"
  ' _ "${LIB}" 2>&1
)"
assert_contains "gate-env-withheld-includes-job-var" "SOME_JOB_VAR" "${cr_ctrl_out}"
assert_not_contains "gate-env-withheld-omits-clean-room-control-var" "CLEAN_ROOM_TOOLS" "${cr_ctrl_out}"
assert_not_contains "gate-env-omits-job-var-value" "SOME_JOB_VAR=y" "${cr_ctrl_out}"
assert_not_contains "gate-env-omits-clean-room-control-var-value" "CLEAN_ROOM_TOOLS=x" "${cr_ctrl_out}"

# --- gate-hook-needing-withheld-variable-fails ---
withheld_rc=0
env "NEEDED_BY_HOOK=yes" bash -c '
  set -euo pipefail
  source "$1"
  gate_run sh -c "test -n \"\${NEEDED_BY_HOOK:-}\""
' _ "${LIB}" >/dev/null 2>&1 || withheld_rc=$?
if (( withheld_rc != 0 )); then
  pass "gate-hook-needing-withheld-variable-fails"
else
  fail "gate-hook-needing-withheld-variable-fails" "hook unexpectedly saw withheld var"
fi

# --- GATE_PATH_PREFIX prepended per call only ---
prefix_out="$(
  bash -c '
    set -euo pipefail
    source "$1"
    GATE_PATH_PREFIX="$2" gate_run my-hook-tool
    printf "FIRST=%s\n" "${GATE_OUTPUT}"
    if gate_run my-hook-tool; then echo "SECOND=RAN"; else echo "SECOND=MISSED"; fi
  ' _ "${LIB}" "${WORK}/gbin" 2>&1
)"
assert_contains "gate-path-prefix-first-call" "FIRST=prefix-tool" "${prefix_out}"
assert_contains "gate-path-prefix-not-sticky" "SECOND=MISSED" "${prefix_out}"

# ===========================================================================
# Linux /proc + setpriv + mark containment tests
# ===========================================================================
if [[ "${OSTYPE:-}" != linux* || ! -r /proc/self/limits ]]; then
  echo "SKIP: Linux containment tests (not on Linux with /proc/self/limits)"
  echo ""
  if (( FAILURES > 0 )); then echo "${FAILURES} test(s) failed"; exit 1; fi
  echo "All portable gate-run tests passed"
  exit 0
fi

# --- hooks-run-without-new-privileges ---
nnp_out="$(
  bash -c '
    set -euo pipefail
    source "$1"
    gate_run grep "^NoNewPrivs:" /proc/self/status
    printf "%s\n" "${GATE_OUTPUT}"
  ' _ "${LIB}" 2>&1
)"
assert_contains "hooks-run-without-new-privileges" "NoNewPrivs:	1" "${nnp_out}"

# --- unmarked same-user process started before/during/after is left alone ---
sleep 300 &
UNMARKED_PID=$!
BG_PIDS+=("${UNMARKED_PID}")

bash -c '
  set -euo pipefail
  export CI=true
  source "$1"
  gate_mark_init
  gate_run true
  gate_reap
' _ "${LIB}" >/dev/null 2>&1

if kill -0 "${UNMARKED_PID}" 2>/dev/null; then
  pass "unmarked-same-user-process-left-alone"
else
  fail "unmarked-same-user-process-left-alone" "unmarked sibling PID ${UNMARKED_PID} was killed"
fi

# --- contained-group-killed ---
pidfile="${WORK}/group.pid"
bash -c '
  set -euo pipefail
  source "$1"
  gate_run sh -c "sleep 300 >/dev/null 2>&1 & echo \$! > \"$2\""
' _ "${LIB}" "${pidfile}" >/dev/null 2>&1
gpid="$(cat "${pidfile}")"
if ! kill -0 "${gpid}" 2>/dev/null; then
  pass "contained-group-killed"
else
  kill -KILL "${gpid}" 2>/dev/null || true
  fail "contained-group-killed" "PID ${gpid} survived"
fi

# --- session-leftover-stopped-before-credentialed-step ---
pidfile="${WORK}/session.pid"
bash -c '
  set -euo pipefail
  source "$1"
  gate_run python3 -c "
import os, sys, time
if os.fork() > 0:
    sys.exit(0)
os.setsid()
if os.fork() > 0:
    sys.exit(0)
with open(sys.argv[1], \"w\") as f:
    f.write(str(os.getpid()))
os.execve(\"/usr/bin/sleep\", [\"sleep\", \"300\"], {})
" "$2"
' _ "${LIB}" "${pidfile}" >/dev/null 2>&1
spid="$(cat "${pidfile}")"
if ! kill -0 "${spid}" 2>/dev/null; then
  pass "session-leftover-stopped-before-credentialed-step"
else
  kill -KILL "${spid}" 2>/dev/null || true
  fail "session-leftover-stopped-before-credentialed-step" "session leftover PID ${spid} survived"
fi

# --- subreaper-adopted-process-stopped-before-credentialed-step ---
pidfile="${WORK}/subreaper.pid"
python3 - "${LIB}" "${pidfile}" <<'PY'
import ctypes, os, subprocess, sys
libc = ctypes.CDLL("libc.so.6")
PR_SET_CHILD_SUBREAPER = 36
libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0)
r = subprocess.run(
    ["bash", "-c",
     'set -euo pipefail; source "$1"; gate_run python3 -c '
     '"import os,sys; os.fork() and sys.exit(0); open(sys.argv[1],\'w\').write(str(os.getpid())); os.execv(\'/usr/bin/sleep\',[\'sleep\',\'300\'])" "$2"',
     "_", sys.argv[1], sys.argv[2]],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
sys.exit(r.returncode)
PY
srpid="$(cat "${pidfile}")"
if ! kill -0 "${srpid}" 2>/dev/null; then
  pass "subreaper-adopted-process-stopped-before-credentialed-step"
else
  kill -KILL "${srpid}" 2>/dev/null || true
  fail "subreaper-adopted-process-stopped-before-credentialed-step" "PID ${srpid} survived"
fi

# --- thread-only-survivor + zombie-leader-with-running-thread-counts-as-running ---
pidfile="${WORK}/zleader.pid"
zstate_file="${WORK}/zleader.state"
bash -c '
  set -euo pipefail
  source "$1"
  gate_run python3 -c "
import ctypes, os, sys, threading, time
p1 = os.fork()
if p1 > 0:
    os.waitpid(p1, 0)
    # Wait until the grandchild leader is genuinely in Z state before exiting gate.
    for _ in range(100):
        if os.path.exists(sys.argv[1]) and os.path.getsize(sys.argv[1]) > 0:
            pid = open(sys.argv[1]).read().strip()
            try:
                st = open(f\"/proc/{pid}/status\").read()
                if \"State:\tZ\" in st:
                    open(sys.argv[2], \"w\").write(\"Z\")
                    break
            except OSError:
                pass
        time.sleep(0.02)
    sys.exit(0)
os.setsid()
if os.fork() > 0:
    sys.exit(0)
with open(sys.argv[1], \"w\") as f:
    f.write(str(os.getpid()))
def worker():
    time.sleep(300)
t = threading.Thread(target=worker)
t.start()
time.sleep(0.05)
libc = ctypes.CDLL(\"libc.so.6\")
sys_exit = 60 if os.uname().machine == \"x86_64\" else 93
libc.syscall(sys_exit, 0)
" "$2" "$3"
' _ "${LIB}" "${pidfile}" "${zstate_file}" >/dev/null 2>&1
zpid="$(cat "${pidfile}")"
if [[ "$(cat "${zstate_file}" 2>/dev/null || true)" == "Z" ]] && ! kill -0 "${zpid}" 2>/dev/null; then
  pass "thread-only-survivor-stopped-before-credentialed-step"
  pass "zombie-leader-with-running-thread-counts-as-running"
else
  kill -KILL "${zpid}" 2>/dev/null || true
  fail "thread-only-survivor-stopped-before-credentialed-step" "PID ${zpid} state=$(cat "${zstate_file}" 2>/dev/null || echo none)"
  fail "zombie-leader-with-running-thread-counts-as-running" "PID ${zpid} state=$(cat "${zstate_file}" 2>/dev/null || echo none)"
fi

# --- survivor-check-rescans-after-kill ---
# Marked parent forks a child right before exiting after gate_run returns; rescan catches it.
pidfile="${WORK}/rescan.pid"
bash -c '
  set -euo pipefail
  source "$1"
  gate_run python3 -c "
import os, sys, time
if os.fork() > 0:
    sys.exit(0)
os.setsid()
pid = os.fork()
if pid > 0:
    time.sleep(0.05)
    sys.exit(0)
with open(sys.argv[1], \"w\") as f:
    f.write(str(os.getpid()))
time.sleep(300)
" "$2"
' _ "${LIB}" "${pidfile}" >/dev/null 2>&1
rpid="$(cat "${pidfile}")"
if ! kill -0 "${rpid}" 2>/dev/null; then
  pass "survivor-check-rescans-after-kill"
else
  kill -KILL "${rpid}" 2>/dev/null || true
  fail "survivor-check-rescans-after-kill" "PID ${rpid} survived"
fi

# --- odd-command-name-stopped-before-credentialed-step (holding ')' and newline) ---
pidfile="${WORK}/odd.pid"
odd_log="$(
  bash -c '
    set -euo pipefail
    source "$1"
    gate_run python3 -c "
import ctypes, os, sys, time
if os.fork() > 0: sys.exit(0)
os.setsid()
if os.fork() > 0: sys.exit(0)
libc = ctypes.CDLL(\"libc.so.6\")
PR_SET_NAME = 15
libc.prctl(PR_SET_NAME, b\"odd)p\nname\x00\", 0, 0, 0)
with open(sys.argv[1], \"w\") as f: f.write(str(os.getpid()))
time.sleep(300)
" "$2"
  ' _ "${LIB}" "${pidfile}" 2>&1
)"
opid="$(cat "${pidfile}")"
if ! kill -0 "${opid}" 2>/dev/null && [[ "${odd_log}" == *"odd_p"* && "${odd_log}" != *"odd)p"* ]]; then
  pass "odd-command-name-stopped-before-credentialed-step"
else
  kill -KILL "${opid}" 2>/dev/null || true
  fail "odd-command-name-stopped-before-credentialed-step" "pid=${opid} log=${odd_log}"
fi

# --- refusal-detail-has-no-command-line & refusal-names-process-command ---
pidfile="${WORK}/unstop.pid"
unstop_out="$(
  bash -c '
    set -euo pipefail
    source "$1"
    gate_mark_init
    (
      ulimit -x "${GATE_MARK_LOCKS}"
      [[ -n "${GATE_MARK_RSS}" ]] && ulimit -m "${GATE_MARK_RSS}"
      exec python3 -c "
import ctypes, os, sys, time
libc = ctypes.CDLL(\"libc.so.6\")
libc.prctl(15, b\"myprocname\x00\", 0, 0, 0)
with open(sys.argv[1], \"w\") as f: f.write(str(os.getpid()))
time.sleep(300)
" "$2" "SUPER-SECRET-ARGV-TOKEN"
    ) &
    for _ in $(seq 1 50); do [[ -s "$2" ]] && break; sleep 0.05; done
    # Stub kill so gate_reap cannot stop the process (tests refusal path).
    kill() { return 1; }
    _gate_pause() { :; }
    rc=0
    gate_reap || rc=$?
    unset -f kill
    kill -KILL "$(cat "$2")" 2>/dev/null || true
    printf "RC=%d DETAIL=%s\n" "${rc}" "${GATE_REAP_DETAIL}"
  ' _ "${LIB}" "${pidfile}" 2>&1
)"
assert_contains "refusal-names-process-command" "myprocname" "${unstop_out}"
assert_not_contains "refusal-detail-has-no-command-line" "SUPER-SECRET-ARGV-TOKEN" "${unstop_out}"
assert_contains "refusal-returns-nonzero" "RC=1" "${unstop_out}"

# --- detached-process-after-killed-validator-stopped-before-credentialed-step ---
# Both children share this test script's PID as PPID (simulating fullsend run).
pidfile="${WORK}/killed-val.pid"
bash -c '
  set -euo pipefail
  source "$1"
  gate_mark_init
  (
    ulimit -x "${GATE_MARK_LOCKS}"
    [[ -n "${GATE_MARK_RSS}" ]] && ulimit -m "${GATE_MARK_RSS}"
    setsid sleep 300 </dev/null >/dev/null 2>&1 &
    echo $! > "$2"
  )
' _ "${LIB}" "${pidfile}" >/dev/null 2>&1
kvpid="$(cat "${pidfile}")"
if kill -0 "${kvpid}" 2>/dev/null; then
  # Now the post-script (same PPID!) runs gate_mark_init + gate_reap at entry.
  bash -c '
    set -euo pipefail
    source "$1"
    gate_mark_init
    gate_reap
  ' _ "${LIB}" >/dev/null 2>&1
  if ! kill -0 "${kvpid}" 2>/dev/null; then
    pass "detached-process-after-killed-validator-stopped-before-credentialed-step"
  else
    kill -KILL "${kvpid}" 2>/dev/null || true
    fail "detached-process-after-killed-validator-stopped-before-credentialed-step" "PID ${kvpid} survived sibling reap"
  fi
else
  fail "detached-process-after-killed-validator-stopped-before-credentialed-step" "setup process died early"
fi

# --- other-run-processes-left-alone (higher AND lower run IDs vs PPID) ---
other_pidfile="${WORK}/other-run.pid"
other_lo_pidfile="${WORK}/other-run-lo.pid"
lower_pidfile="${WORK}/lower-run.pid"
other_id=$(( ($$ % 4000000) + 17 ))
other_lo_id=$(( $$ > 20 ? $$ - 17 : 1 ))
(
  ulimit -x $((1048576 + other_id))
  ulimit -m $((1048576 + 4194304 - other_id))
  sleep 300 >/dev/null 2>&1 &
  echo $! > "${other_pidfile}"
)
(
  ulimit -x $((1048576 + other_lo_id))
  ulimit -m $((1048576 + 4194304 - other_lo_id))
  sleep 300 >/dev/null 2>&1 &
  echo $! > "${other_lo_pidfile}"
)
other_pid="$(cat "${other_pidfile}")"
other_lo_pid="$(cat "${other_lo_pidfile}")"
BG_PIDS+=("${other_pid}" "${other_lo_pid}")

bash -c '
  set -euo pipefail
  source "$1"
  gate_run sh -c "ulimit -x 1000; sleep 300 >/dev/null 2>&1 & echo \$! > \"$2\""
' _ "${LIB}" "${lower_pidfile}" >/dev/null 2>&1
lower_pid="$(cat "${lower_pidfile}")"

if kill -0 "${other_pid}" 2>/dev/null && kill -0 "${other_lo_pid}" 2>/dev/null && ! kill -0 "${lower_pid}" 2>/dev/null; then
  pass "other-run-processes-left-alone"
else
  kill -KILL "${lower_pid}" 2>/dev/null || true
  fail "other-run-processes-left-alone" "hi=$(kill -0 "${other_pid}" 2>/dev/null && echo y || echo n) lo=$(kill -0 "${other_lo_pid}" 2>/dev/null && echo y || echo n) lower=$(kill -0 "${lower_pid}" 2>/dev/null && echo y || echo n)"
fi
kill -KILL "${other_pid}" "${other_lo_pid}" 2>/dev/null || true

# Finite hard RSS limit forces shared mark + notice.
shared_out="$(
  bash -c '
    set -euo pipefail
    ulimit -m 2097152
    source "$1"
    gate_mark_init
    printf "LOCKS=%s RSS=%s\n" "${GATE_MARK_LOCKS}" "${GATE_MARK_RSS}"
  ' _ "${LIB}" 2>&1
)"
assert_contains "shared-mark-notice-on-finite-rss" "using shared mark" "${shared_out}"
assert_contains "shared-mark-clears-rss" "LOCKS=1048576 RSS=" "${shared_out}"

# --- prlimit lowering parent RSS or locks cannot let a per-run leftover escape ---
prl_pidfile="${WORK}/prl-leftover.pid"
bash -c '
  set -euo pipefail
  source "$1"
  gate_mark_init
  (
    ulimit -x "${GATE_MARK_LOCKS}"
    ulimit -m "${GATE_MARK_RSS}"
    setsid sleep 300 </dev/null >/dev/null 2>&1 &
    echo $! > "$2"
  )
' _ "${LIB}" "${prl_pidfile}" >/dev/null 2>&1
prl_pid="$(cat "${prl_pidfile}")"
if kill -0 "${prl_pid}" 2>/dev/null; then
  # Sibling script starts with finite RSS (simulating prlimit --pid $PPID --rss=1024:1024)
  bash -c '
    set -euo pipefail
    ulimit -m 1024
    source "$1"
    gate_mark_init
    gate_reap
  ' _ "${LIB}" >/dev/null 2>&1
  if ! kill -0 "${prl_pid}" 2>/dev/null; then
    pass "prlimit-lowered-parent-rss-still-reaps-per-run-leftover"
  else
    kill -KILL "${prl_pid}" 2>/dev/null || true
    fail "prlimit-lowered-parent-rss-still-reaps-per-run-leftover" "PID ${prl_pid} survived shared-mode fallback"
  fi
else
  fail "prlimit-lowered-parent-rss-still-reaps-per-run-leftover" "setup failed"
fi

# Finite hard locks limit N > 0 gives shared mark N-1 with notice; sibling at N survives.
fin_pidfile="${WORK}/fin-sib.pid"
fin_out="$(
  bash -c '
    set -euo pipefail
    ulimit -x 4096
    sleep 300 </dev/null >/dev/null 2>&1 &
    sib=$!
    echo "${sib}" > "$2"
    source "$1"
    gate_mark_init
    gate_reap
    alive=no
    if kill -0 "${sib}" 2>/dev/null; then alive=yes; fi
    kill -KILL "${sib}" 2>/dev/null || true
    printf "MARK=%s ALIVE=%s\n" "${GATE_MARK_LOCKS}" "${alive}"
  ' _ "${LIB}" "${fin_pidfile}" 2>&1
)"
assert_contains "finite-locks-limit-uses-shared-mark-value" "MARK=4095 ALIVE=yes" "${fin_out}"
assert_contains "finite-locks-limit-uses-shared-mark" "using shared mark" "${fin_out}"

# Zero hard locks limit is fatal and leaves unmarked siblings alone.
sleep 300 >/dev/null 2>&1 &
zero_sib=$!
BG_PIDS+=("${zero_sib}")
zero_rc=0
bash -c '
  set -euo pipefail
  ulimit -x 0
  source "$1"
  gate_mark_init
' _ "${LIB}" >/dev/null 2>&1 || zero_rc=$?
if [[ "${zero_rc}" -ne 0 ]] && kill -0 "${zero_sib}" 2>/dev/null; then
  pass "zero-locks-limit-fatal-leaves-unmarked-alone"
else
  fail "zero-locks-limit-fatal-leaves-unmarked-alone" "rc=${zero_rc}"
fi
kill -KILL "${zero_sib}" 2>/dev/null || true

# core-limit-cannot-be-raised-from-gate
core_out="$(
  bash -c '
    set -euo pipefail
    ulimit -c 0
    source "$1"
    gate_mark_init
    rc=0
    gate_run prlimit --pid "$$" --core=unlimited:unlimited || rc=$?
    printf "PRLIMIT_RC=%d HARD_CORE=%s\n" "${rc}" "$(ulimit -Hc)"
  ' _ "${LIB}" 2>&1
)"
if [[ "${core_out}" == *"HARD_CORE=0"* && "${core_out}" != *"PRLIMIT_RC=0"* ]]; then
  pass "core-limit-cannot-be-raised-from-gate"
else
  fail "core-limit-cannot-be-raised-from-gate" "${core_out}"
fi

# --- nondumpable-marked-process-stopped ---
pidfile="${WORK}/nondump.pid"
bash -c '
  set -euo pipefail
  source "$1"
  gate_run python3 -c "
import ctypes, os, sys, time
if os.fork() > 0: sys.exit(0)
os.setsid()
if os.fork() > 0: sys.exit(0)
libc = ctypes.CDLL(\"libc.so.6\")
PR_SET_DUMPABLE = 4
libc.prctl(PR_SET_DUMPABLE, 0, 0, 0, 0)
with open(sys.argv[1], \"w\") as f: f.write(str(os.getpid()))
time.sleep(300)
" "$2"
' _ "${LIB}" "${pidfile}" >/dev/null 2>&1
ndpid="$(cat "${pidfile}")"
if ! kill -0 "${ndpid}" 2>/dev/null; then
  pass "nondumpable-marked-process-stopped"
else
  kill -KILL "${ndpid}" 2>/dev/null || true
  fail "nondumpable-marked-process-stopped" "PID ${ndpid} survived"
fi

# --- userns-marked-process-stopped ---
if unshare --user --pid --fork true >/dev/null 2>&1; then
  pidfile="${WORK}/userns.pid"
  bash -c '
    set -euo pipefail
    source "$1"
    gate_run sh -c "unshare --user --pid --fork sleep 300 >/dev/null 2>&1 & echo \$! > \"$2\""
  ' _ "${LIB}" "${pidfile}" >/dev/null 2>&1
  unspid="$(cat "${pidfile}")"
  if ! kill -0 "${unspid}" 2>/dev/null; then
    pass "userns-marked-process-stopped"
  else
    kill -KILL "${unspid}" 2>/dev/null || true
    fail "userns-marked-process-stopped" "PID ${unspid} survived"
  fi
else
  echo "SKIP: userns-marked-process-stopped (unshare --user refused in this environment)"
fi

# --- docs/code.md lists every name in GATE_ENV_ALLOWED_NAMES ---
code_doc="${SCRIPT_DIR}/../docs/code.md"
missing_doc_vars=""
for _v in "${GATE_ENV_ALLOWED_NAMES[@]}"; do
  if ! grep -qF "\`${_v}\`" "${code_doc}"; then
    missing_doc_vars+="${_v} "
  fi
done
if [[ -z "${missing_doc_vars}" ]]; then
  pass "docs-lists-all-gate-env-allowed-names"
else
  fail "docs-lists-all-gate-env-allowed-names" "missing in docs/code.md: ${missing_doc_vars}"
fi

echo ""
if (( FAILURES > 0 )); then
  echo "${FAILURES} test(s) failed"
  exit 1
fi
echo "All gate-run tests passed"
