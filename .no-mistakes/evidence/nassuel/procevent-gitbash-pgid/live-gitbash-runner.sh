#!/usr/bin/env bash
# Live driver: real Git Bash ps and uname, disposable lab FM_HOME and claim root.
# usage: live-gitbash-runner.sh <tree-with-bin> <label>
set -u
TREE=$1 LABEL=$2
WT=/c/Users/valer/.no-mistakes/worktrees/300498e985bf/01M8RBNT0F0EYF2TW4FZPADQ5C
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$WT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
export FM_PROCEVENT_CLAIM_ROOT="$LAB/claims"
export LAVISH_AXI_STATE_DIR="$LAB/lavish-state"
mkdir -p "$LAVISH_AXI_STATE_DIR"
LEADERS=()
cleanup() {
  for l in "${LEADERS[@]}"; do kill -CONT -- "-$l" 2>/dev/null; kill -KILL -- "-$l" 2>/dev/null; done
  for id in live-board live-retire live-stopped; do pe retire "$id" >/dev/null 2>&1; done
  rm -rf "$LAB"
}
trap cleanup EXIT
pe() { FM_HOME="$LAB" "$TREE/bin/fm-procevent.sh" "$@"; }
cat > "$LAB/blocker.sh" <<'SH'
#!/usr/bin/env bash
trigger=$1; shift
while [ ! -e "$trigger" ]; do [ "$SECONDS" -lt 120 ] || exit 75; sleep 0.05; done
printf '%s\n' "$@"
SH
chmod +x "$LAB/blocker.sh"
wait_file() { local n; for n in $(seq 1 "${2:-100}"); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; }
start_source() {  # <id> -> sets LEADER or empty
  local id=$1
  pe register lavish "$id" -- "$LAB/blocker.sh" "$LAB/$id.trigger" "$id payload" >/dev/null
  pe start "$id" > "$LAB/$id.start.out" 2>&1 &
  LEADER=
  if wait_file "$FM_PROCEVENT_CLAIM_ROOT/$id.claim" 100; then
    LEADER=$(sed -n 2p "$FM_PROCEVENT_CLAIM_ROOT/$id.claim"); LEADERS+=("$LEADER")
  fi
}

echo "### [$LABEL] host"
echo "uname -s: $(uname -s)"; echo "\$ ps -o pgid= -p \$\$"; ps -o pgid= -p $$ 2>&1; echo "(exit $?)"
echo "tree: $TREE"

echo; echo "### [$LABEL] S1 board listener starts: register + start a source on real Git Bash"
start_source live-board
if [ -n "$LEADER" ]; then
  echo "claimed: runner leader pid=$LEADER"
  echo "\$ ps -p $LEADER   (real Git Bash table; PGID column must equal PID)"; ps -p "$LEADER"
  pe list
  : > "$LAB/live-board.trigger"
  if wait_file "$LAB/state/.wake-queue" 100; then
    echo "wake published after source completed:"; cat "$LAB/state/.wake-queue"; echo "S1 RESULT: PASS"
  else echo "S1 RESULT: FAIL (no wake published)"; fi
else
  sleep 2; echo "no claim within 10s; start output:"; cat "$LAB/live-board.start.out"; echo "S1 RESULT: FAIL (runner never claimed its source)"
fi

echo; echo "### [$LABEL] S2 retire proves the runner group with real ps and stops it"
start_source live-retire
if [ -n "$LEADER" ]; then
  echo "claimed: runner leader pid=$LEADER"; ps -p "$LEADER"
  out=$(pe retire live-retire 2>&1); rc=$?
  echo "\$ fm-procevent.sh retire live-retire -> exit $rc: $out"
  for _ in $(seq 1 50); do kill -0 "$LEADER" 2>/dev/null || break; sleep 0.1; done
  alive=no; kill -0 "$LEADER" 2>/dev/null && alive=yes
  reg=absent; [ -e "$LAB/state/procevent/live-retire.source" ] && reg=present
  echo "runner leader alive after retire: $alive; registration: $reg"
  [ "$rc" = 0 ] && [ "$alive" = no ] && [ "$reg" = absent ] && echo "S2 RESULT: PASS" || echo "S2 RESULT: FAIL"
else
  sleep 2; cat "$LAB/live-retire.start.out"; echo "S2 RESULT: FAIL (no runner to retire)"
fi

echo; echo "### [$LABEL] S3 adversarial: retire a SIGSTOPped runner group (ps row opens with status S)"
start_source live-stopped
if [ -n "$LEADER" ]; then
  echo "claimed: runner leader pid=$LEADER"
  # Stop the group only while it does not hold its claim lock; a stopped lock
  # holder blocks retire before any group proof (separate, pre-existing wait).
  sleep 1
  for _ in $(seq 1 40); do
    kill -STOP -- "-$LEADER"; sleep 0.1
    [ -e "$FM_PROCEVENT_CLAIM_ROOT/live-stopped.lock" ] || break
    kill -CONT -- "-$LEADER"; sleep 0.07
  done
  echo "\$ ps -p $LEADER  (after kill -STOP of the group)"; ps -p "$LEADER"
  out=$(FM_HOME="$LAB" timeout 20 "$TREE/bin/fm-procevent.sh" retire live-stopped 2>&1); rc=$?
  echo "\$ fm-procevent.sh retire live-stopped -> exit $rc: $out"
  for _ in $(seq 1 50); do kill -0 "$LEADER" 2>/dev/null || break; sleep 0.1; done
  alive=no; kill -0 "$LEADER" 2>/dev/null && alive=yes
  reg=absent; [ -e "$LAB/state/procevent/live-stopped.source" ] && reg=present
  echo "runner leader alive after retire: $alive; registration: $reg"
  [ "$rc" = 0 ] && [ "$alive" = no ] && [ "$reg" = absent ] && echo "S3 RESULT: PASS" || echo "S3 RESULT: FAIL"
else
  sleep 2; cat "$LAB/live-stopped.start.out"; echo "S3 RESULT: FAIL (no runner)"
fi

echo; echo "### [$LABEL] S4 adversarial: runner exec'd by a process that does NOT lead its group"
# shellcheck disable=SC2016
out=$(FM_HOME="$LAB" bash -c 'export FM_PROCEVENT_RUNNER_GROUP=$$; exec "$0" _start never-registered' "$TREE/bin/fm-procevent.sh" 2>&1); rc=$?
echo "exit $rc: $out"
case $out in *"runner does not lead its process group"*) [ "$rc" != 0 ] && echo "S4 RESULT: PASS" || echo "S4 RESULT: FAIL" ;; *) echo "S4 RESULT: FAIL" ;; esac

echo; echo "### [$LABEL] S5 control: runner exec'd by a real session leader (POSIX::setsid) proves its group"
out=$(FM_HOME="$LAB" perl -MPOSIX -e 'POSIX::setsid() > 0 or die "setsid: $!"; $ENV{FM_PROCEVENT_RUNNER_GROUP} = $$; exec @ARGV or die' "$TREE/bin/fm-procevent.sh" _start never-registered 2>&1); rc=$?
echo "exit $rc: $out"
case $out in *"process group"*) echo "S5 RESULT: FAIL (group proof refused a real leader)" ;;
  *"source is not registered: never-registered"*) echo "S5 RESULT: PASS (group proved; runner continued to its registration check)" ;;
  *) echo "S5 RESULT: FAIL" ;; esac
pe retire live-board >/dev/null 2>&1
for j in $(jobs -p); do
  for _ in $(seq 1 50); do kill -0 "$j" 2>/dev/null || break; sleep 0.1; done
  kill "$j" 2>/dev/null
done
wait 2>/dev/null
echo "### [$LABEL] done"
