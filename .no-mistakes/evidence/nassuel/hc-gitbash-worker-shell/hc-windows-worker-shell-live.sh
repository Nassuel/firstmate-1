#!/usr/bin/env bash
# Live driver for the hc Windows worker-shell change (issue #8891 item 3).
# Drives the REAL herdr-core (hc) binary on this native-Windows Git Bash host,
# only inside an isolated fm-hclab-* core session from bin/fm-hc-lab.sh, through
# the public bin/fm-backend.sh dispatcher + hc adapter that bin/fm-spawn.sh uses.
#
# Usage: hc-windows-worker-shell-live.sh <worktree-root> <base-bin-dir>
#   <base-bin-dir> is bin/ of the base commit (8bfcc883), for the before/after.
set -u
ROOT=$1
BASE_BIN=$2
FAILS=0
ok()   { printf 'PASS: %s\n' "$*"; }
bad()  { printf 'FAIL: %s\n' "$*"; FAILS=$((FAILS + 1)); }
note() { printf '\n== %s ==\n' "$*"; }

echo "host: $(uname -s)  hc: $(hc --version)  git-bash: $(cygpath -w /usr/bin/bash)"

# bin/fm-hc-lab.sh cannot provision on this host (Git Bash `mkdir -m 700`
# always fails with "cannot change permissions"), so the same isolation is
# built by hand: a unique non-default fm-hclab-* HC_SESSION (its own core and
# named pipe), scratch XDG roots, ambient HC_* markers stripped, and the
# adapter's default socket resolution (no FM_HC_SOCKET), as on a real fleet.
LAB="fm-hclab-wsh-$$-$RANDOM"
echo "lab session: $LAB"
TMPW=$(mktemp -d "${TMPDIR:-/tmp}/fm-hcwsh.XXXXXX")
teardown() {
  local rc=$?
  trap - EXIT
  note "teardown"
  env -u HC_SOCKET HC_SESSION="$LAB" "$FM_HC_BIN" server stop --json </dev/null && echo "lab core stopped" || echo "lab core stop: nonzero"
  rm -rf "$TMPW"
  exit "$rc"
}
trap teardown EXIT
FM_HC_BIN=$(command -v herdr-core || command -v hc)
export FM_HC_BIN HC_SESSION=$LAB
export XDG_STATE_HOME="$TMPW/xdg-state" XDG_CONFIG_HOME="$TMPW/xdg-config" XDG_DATA_HOME="$TMPW/xdg-data"
mkdir -p "$XDG_STATE_HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME"
unset HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE HC_SOCKET FM_HC_SOCKET
"$FM_HC_BIN" server start --json </dev/null || { bad "lab core start"; exit 1; }
"$FM_HC_BIN" server status --json </dev/null | jq -c '{pid, session: (.session // null), socket: (.socket // null)}'
export FM_HOME="$TMPW/home" FM_ROOT_OVERRIDE="$TMPW/home"
mkdir -p "$FM_HOME" "$TMPW/proj/sub"
PROJ=$(cd "$TMPW/proj" && pwd -P)
PROJ_WIN=$(cygpath -w "$PROJ")
echo "project dir: $PROJ ($PROJ_WIN)"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source hc || { bad "source head hc adapter"; exit 1; }
SES=$(fm_backend_hc_container_ensure) || { bad "container_ensure"; exit 1; }
[ "$SES" = "$LAB" ] && ok "container_ensure resolved the lab session" || bad "container_ensure gave '$SES'"

# create_with <bin-dir> <label>: create_task through the dispatcher of <bin-dir>.
create_with() {
  bash -c '. "$1/fm-backend.sh" && fm_backend_source hc && fm_backend_hc_create_task "$2" "$3" "$4"' _ "$1" "$SES" "$2" "$PROJ"
}
wait_for() { local n=$(( $1 * 5 )); shift; while [ "$n" -gt 0 ]; do "$@" && return 0; n=$((n - 1)); sleep 0.2; done; return 1; }
PROBE='echo "PROBE bash=${BASH_VERSION:-none} pwd=$PWD"'

# drive <name> <bin-dir> <label>: create a worker terminal, show what hc
# started, type the bash probe the way fm-spawn types lines, and capture.
drive() {
  local name=$1 bin=$2 label=$3 addr t json cap
  note "$name: create_task via $bin"
  addr=$(create_with "$bin" "$label") || { bad "$name create_task failed"; return 1; }
  t="$SES:$addr"
  echo "terminal: $t"
  sleep 1
  json=$(fm_backend_hc_get "$t")
  printf '%s' "$json" | jq '{argv, cwd, agent, foreground: (.foreground | if . then {name, cwd} else . end)}'
  shell_ready() { fm_backend_capture hc "$t" 40 "$label" | grep -q '[^[:space:]]'; }
  wait_for 20 shell_ready || echo "(no prompt text within 20s)"
  fm_backend_hc_send_text_line "$t" "$PROBE" "$label" || bad "$name send_text_line"
  probed() { fm_backend_capture hc "$t" 40 "$label" | grep -q 'PROBE\|is not recognized\|ObjectNotFound\|ParserError'; }
  wait_for 15 probed || true
  sleep 1
  cap=$(fm_backend_capture hc "$t" 40 "$label")
  echo "--- capture ($name, last 40 lines) ---"
  printf '%s\n' "$cap" | sed '/^[[:space:]]*$/d'
  echo "--- end capture ---"
  LAST_T=$t LAST_JSON=$json LAST_CAP=$cap
}

# Before: the base-commit adapter (hc run with no program).
drive "BEFORE (base 8bfcc883)" "$BASE_BIN" fm-wsh0
BEFORE_T=$LAST_T
before_argv=$(printf '%s' "$LAST_JSON" | jq -c '.argv')
if printf '%s\n' "$LAST_CAP" | grep -Eq '^PROBE bash=[0-9]'; then
  echo "note: base adapter's default shell evaluated the bash probe"
else
  echo "observed: base adapter's default shell did NOT evaluate the bash probe (argv $before_argv)"
fi
fm_backend_kill hc "$BEFORE_T" "fm-wsh0" >/dev/null 2>&1 || fm_backend_kill hc "$BEFORE_T" >/dev/null 2>&1 || true

# After: this change's adapter.
drive "AFTER (head)" "$ROOT/bin" fm-wsh1
AFTER_T=$LAST_T
after_argv=$(printf '%s' "$LAST_JSON" | jq -c '.argv')
want_argv=$(jq -cn --arg p "$(cygpath -w /usr/bin/bash)" '[$p, "-l"]')
[ "$after_argv" = "$want_argv" ] && ok "hc started Git Bash as a login shell: argv $after_argv" || bad "argv $after_argv, want $want_argv"
after_cwd=$(printf '%s' "$LAST_JSON" | jq -r '.cwd // empty')
echo "hc cwd: $after_cwd"
# Git Bash spells $PWD as C:/... (hc hands it a Windows cwd); compare against
# the project in that same mixed spelling, which names the identical directory.
PROJ_MIXED=$(cygpath -m "$PROJ")
if printf '%s\n' "$LAST_CAP" | grep -Eq "^PROBE bash=[0-9][^ ]* pwd=${PROJ_MIXED}\$"; then
  ok "the typed bash line ran in bash, in the project directory ($PROJ_MIXED)"
else
  bad "the typed bash probe did not print 'PROBE bash=<ver> pwd=$PROJ_MIXED'"
fi

note "AFTER: fm-spawn waits for the worker cwd to move (cd sub)"
echo "current_path before: $(fm_backend_hc_current_path "$AFTER_T" fm-wsh1)"
fm_backend_hc_send_text_line "$AFTER_T" "cd sub" fm-wsh1 || bad "send cd sub"
moved() { case "$(fm_backend_hc_current_path "$AFTER_T" fm-wsh1)" in *sub) return 0 ;; esac; return 1; }
if wait_for 10 moved; then ok "current_path followed the bash cd: $(fm_backend_hc_current_path "$AFTER_T" fm-wsh1)"; else bad "current_path did not follow cd (got $(fm_backend_hc_current_path "$AFTER_T" fm-wsh1))"; fi
fm_backend_kill hc "$AFTER_T" || bad "kill after terminal"
[ "$(fm_backend_agent_state hc "$AFTER_T")" = missing ] && ok "worker terminal closed" || bad "worker terminal still present"

note "ADVERSARIAL: Git Bash path unresolvable (cygpath shadowed to fail)"
mkdir -p "$TMPW/badbin"
printf '#!/bin/sh\nexit 1\n' > "$TMPW/badbin/cygpath"; chmod +x "$TMPW/badbin/cygpath"
n_before=$(fm_backend_hc_cli "$SES" ls --json | jq 'length')
rc=0
err=$(PATH="$TMPW/badbin:$PATH" bash -c '. "$1/fm-backend.sh" && fm_backend_source hc && fm_backend_hc_create_task "$2" fm-wsh2 "$3"' _ "$ROOT/bin" "$SES" "$PROJ" 2>&1 >/dev/null) || rc=$?
n_after=$(fm_backend_hc_cli "$SES" ls --json | jq 'length')
echo "exit=$rc stderr: $err"
echo "lab terminals before=$n_before after=$n_after"
{ [ "$rc" -ne 0 ] && [ "$n_before" = "$n_after" ] && printf '%s' "$err" | grep -q 'Git Bash'; } \
  && ok "unresolved Git Bash refuses before hc starts any terminal" || bad "unresolved Git Bash did not refuse cleanly"

note "summary"
echo "FAILURES=$FAILS"
[ "$FAILS" -eq 0 ]
