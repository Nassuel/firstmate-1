#!/usr/bin/env bash
# Live driver: hc worker shell on native Windows (Git Bash) against the REAL
# herdr-core binary, inside a bin/fm-hc-lab.sh private session.
# Usage: bash hc-windows-worker-shell-live.sh <repo-root> <base-commit>
set -u
ROOT=$1 BASE=$2
. "$ROOT/tests/lib.sh"
fail() { printf 'FAIL - %s\n' "$1"; FAILS=$((FAILS + 1)); }
pass() { printf 'PASS - %s\n' "$1"; }
FAILS=0
HC_BIN=$(command -v herdr-core || command -v hc)
export FM_HC_BIN=$HC_BIN
. "$ROOT/tests/hc-test-safety.sh"
echo "host: $(uname -s) | hc: $("$HC_BIN" --version) | git: $(git --version)"

TMP_ROOT=$(fm_test_tmproot fm-hc-winshell-live)
HC_TEST_SES=$("$ROOT/bin/fm-hc-lab.sh" name winshell)
WT=
cleanup_lab() {
  local rc=$?
  trap - EXIT
  [ -n "${WT:-}" ] && treehouse return --force "$WT" >/dev/null 2>&1
  hc_test_safe_teardown "$ROOT" "$HC_TEST_SES" && echo "lab teardown: ok (fleet tripwire intact)" || { echo "lab teardown: FAILED"; rc=1; }
  fm_test_cleanup
  [ "$FAILS" -eq 0 ] || rc=1
  echo "driver exit: $rc (failures: $FAILS)"
  exit "$rc"
}
trap cleanup_lab EXIT

"$ROOT/bin/fm-hc-lab.sh" provision "$HC_TEST_SES" || { fail "provision"; exit 1; }
HC_TEST_SOCK=$("$ROOT/bin/fm-hc-lab.sh" socket "$HC_TEST_SES")
hc_test_refuse_if_unsafe "$HC_TEST_SES" || { fail "lab safety contract"; exit 1; }
HC_LAB_DIR=$(hc_test_lab_dir)/$HC_TEST_SES
export HC_SESSION=$HC_TEST_SES FM_HC_SOCKET=$HC_TEST_SOCK
export XDG_STATE_HOME="$HC_LAB_DIR/env/xdg-state" XDG_CONFIG_HOME="$HC_LAB_DIR/env/xdg-config" XDG_DATA_HOME="$HC_LAB_DIR/env/xdg-data"
unset HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE HC_SOCKET HERDR_APP_HOME
echo "lab session: $HC_TEST_SES"

FM_HOME_DIR=$TMP_ROOT/home WORK_DIR=$TMP_ROOT/work
mkdir -p "$FM_HOME_DIR/state" "$WORK_DIR"
WORK_DIR=$(cd "$WORK_DIR" && pwd -P)
WORK_WIN=$(cygpath -m "$WORK_DIR")
export FM_HOME=$FM_HOME_DIR FM_ROOT_OVERRIDE=$FM_HOME_DIR

labhc() { "$ROOT/bin/fm-hc-lab.sh" run "$HC_TEST_SES" "$@"; }
term_count() { labhc ls --json 2>/dev/null | jq 'if type=="array" then length else (.terminals // []) | length end'; }
show_get() { labhc get "$1" --json | jq -c '{argv, cwd, agent}'; }
wait_for() { local t=$(( $1 * 10 )); shift; while [ "$t" -gt 0 ]; do "$@" && return 0; t=$((t-1)); sleep 0.1; done; return 1; }
# Bash-only syntax: [[ ]], BASH_VERSINFO array. PowerShell/cmd cannot print IS-BASH:<digit>.
PROBE='[[ -n $BASH_VERSION ]] && printf '"'"'IS-BASH:%s:%s\n'"'"' "${BASH_VERSINFO[0]}" "$(cygpath -m "$PWD")"'

# probe_terminal <adapter-root> <label> -> creates a task via that adapter, types PROBE, prints evidence
probe_terminal() (
  local aroot=$1 label=$2 addr t
  . "$aroot/bin/fm-backend.sh"; fm_backend_source hc || exit 2
  ses=$(fm_backend_hc_container_ensure) || exit 2
  addr=$(fm_backend_hc_create_task "$ses" "$label" "$WORK_DIR") || { echo "create_task refused"; exit 3; }
  t="$ses:$addr"
  echo "terminal: $addr"
  echo "hc get: $(show_get "$addr")"
  sleep 2
  fm_backend_hc_send_text_line "$t" "$PROBE" "$label" >/dev/null 2>&1
  got() { fm_backend_capture hc "$t" 60 "$label" | grep -E '^IS-BASH:[0-9]+:' ; }
  wait_for 12 got >/dev/null
  echo "--- captured screen (last lines) ---"
  fm_backend_capture hc "$t" 60 "$label" | sed '/^[[:space:]]*$/d' | tail -n 8
  echo "--- probe line: $(got | head -n1)"
  fm_backend_kill hc "$t" >/dev/null 2>&1
  got >/dev/null 2>&1 || true
)

echo; echo "=== S1: HEAD adapter create_task on $(uname -s) starts Git Bash login shell in the project dir ==="
S1=$(probe_terminal "$ROOT" fm-win1 2>&1); echo "$S1"
case "$S1" in *'bash.exe","-l"]'*) pass "S1 hc get argv is <git-bash>.exe -l" ;; *) fail "S1 argv is not Git Bash -l" ;; esac
case "$S1" in *"probe line: IS-BASH:"[0-9]*":$WORK_WIN"*) pass "S1 typed bash-only line ran in bash, cwd=$WORK_WIN" ;; *) fail "S1 bash probe / cwd" ;; esac

echo; echo "=== S2: BASE ($BASE) adapter create_task - the reported failure ==="
mkdir -p "$TMP_ROOT/base"
git -C "$ROOT" archive "$BASE" bin | tar -x -C "$TMP_ROOT/base"
S2=$(probe_terminal "$TMP_ROOT/base" fm-base1 2>&1); echo "$S2"
case "$S2" in *"probe line: IS-BASH:"[0-9]*) fail "S2 base unexpectedly ran bash" ;; *) pass "S2 base default shell did NOT run the bash-only line (failure reproduced)" ;; esac

echo; echo "=== S3: adversarial - cygpath cannot resolve Git Bash: refuse before any hc call ==="
mkdir -p "$TMP_ROOT/badcyg"; printf '#!/bin/sh\nexit 1\n' > "$TMP_ROOT/badcyg/cygpath"; chmod +x "$TMP_ROOT/badcyg/cygpath"
before=$(term_count)
S3=$( (. "$ROOT/bin/fm-backend.sh"; fm_backend_source hc; ses=$(fm_backend_hc_container_ensure); PATH="$TMP_ROOT/badcyg:$PATH" fm_backend_hc_create_task "$ses" fm-nocyg "$WORK_DIR"; echo "rc=$?") 2>&1)
after=$(term_count)
echo "$S3"; echo "terminals in lab before=$before after=$after"
case "$S3" in *"cannot resolve Git Bash"*"rc=1"*) pass "S3 refused with a Git Bash error" ;; *) fail "S3 did not refuse" ;; esac
[ "$before" = "$after" ] && pass "S3 no terminal was created" || fail "S3 a terminal was created"

echo; echo "=== S4: non-Windows uname (stub uname=Linux) keeps hc's default-shell argv ==="
mkdir -p "$TMP_ROOT/linuxuname"; printf '#!/bin/sh\necho Linux\n' > "$TMP_ROOT/linuxuname/uname"; chmod +x "$TMP_ROOT/linuxuname/uname"
S4=$( (. "$ROOT/bin/fm-backend.sh"; fm_backend_source hc; ses=$(fm_backend_hc_container_ensure)
  addr=$(PATH="$TMP_ROOT/linuxuname:$PATH" fm_backend_hc_create_task "$ses" fm-lin1 "$WORK_DIR") || { echo refused; exit 1; }
  echo "terminal: $addr"; echo "hc get: $(show_get "$addr")"; fm_backend_kill hc "$ses:$addr" >/dev/null 2>&1) 2>&1)
echo "$S4"
case "$S4" in *'bash.exe'*) fail "S4 non-Windows path got Git Bash" ;; *"hc get:"*) pass "S4 no program passed: hc started its own default shell" ;; *) fail "S4 create" ;; esac

echo; echo "=== S5: real bin/fm-spawn.sh spawn with config/backend=hc types into the worker shell ==="
PROJ=$TMP_ROOT/scratch-project STATE=$TMP_ROOT/state DATA=$TMP_ROOT/data CONFIG=$TMP_ROOT/config
mkdir -p "$PROJ" "$STATE" "$DATA/winsp1" "$CONFIG"
export FM_ROOT_OVERRIDE=$ROOT
git -C "$PROJ" init -q; printf '# scratch\n' > "$PROJ/README.md"; git -C "$PROJ" add README.md
git -C "$PROJ" -c user.name=T -c user.email=t@example.invalid commit -qm initial
git clone --quiet --bare "$PROJ" "$PROJ.origin.git"; git -C "$PROJ" remote add origin "file://$PROJ.origin.git"
printf '# Task\n## Captain'"'"'s intent\nProve the hc worker shell on Windows.\n\n## Firstmate spec\nSpawn via hc.\n' > "$DATA/winsp1/brief.md"
printf 'hc\n' > "$CONFIG/backend"
OUT=$(env -u TMUX -u FM_BACKEND -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH -u TERM_PROGRAM \
  FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" FM_PROJECTS_OVERRIDE="$TMP_ROOT/unused" \
  FM_SPAWN_NO_GUARD=1 "$ROOT/bin/fm-spawn.sh" winsp1 "$PROJ" "sh -c 'echo winshell-spawn-launch-ok'" --mode no-mistakes --yolo off 2>"$TMP_ROOT/s5.err")
rc=$?
echo "fm-spawn rc=$rc stdout: $OUT"; echo "--- fm-spawn stderr (tail) ---"; tail -n 6 "$TMP_ROOT/s5.err"
META=$STATE/winsp1.meta
WT=$(grep '^worktree=' "$META" 2>/dev/null | cut -d= -f2-)
WTERM=$(grep '^hc_terminal=' "$META" 2>/dev/null | cut -d= -f2-)
echo "meta: $(grep -E '^(backend|hc_session|hc_terminal|worktree)=' "$META" 2>/dev/null | tr '\n' ' ')"
[ "$rc" -eq 0 ] && case "$OUT" in *"spawned winsp1 "*) true ;; *) false ;; esac && pass "S5 fm-spawn.sh succeeded via hc" || fail "S5 fm-spawn.sh failed"
if [ -n "$WTERM" ]; then
  echo "hc get worker: $(show_get "$WTERM")"
  launched() { labhc read "$WTERM" --lines 80 2>/dev/null | grep -qx 'winshell-spawn-launch-ok'; }
  wait_for 15 launched && pass "S5 launch line typed by fm-spawn ran in the worker (output captured)" || fail "S5 launch output not seen"
  echo "--- worker screen (last lines) ---"; labhc read "$WTERM" --lines 80 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 10
  case "$(show_get "$WTERM")" in *'bash.exe","-l"]'*) pass "S5 worker terminal argv is Git Bash -l" ;; *) fail "S5 worker argv" ;; esac
fi
if [ -n "$WT" ]; then
  FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" "$ROOT/bin/fm-teardown.sh" winsp1 >/dev/null 2>&1 \
    && { echo "fm-teardown: ok"; WT=; } || echo "fm-teardown: failed (worktree returned in cleanup)"
fi
rm -f "$CONFIG/backend"
