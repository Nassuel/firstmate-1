#!/usr/bin/env bash
# Behavior tests for the generic process-to-event runner and its Lavish adapter.
#
# The source under test is a fake blocking process that returns only when its
# trigger file appears, so completion is a real process event and no test here
# depends on a discovery timer. The Lavish adapter is exercised through its own
# public commands against the currently published poll shape; no live Lavish
# server is started.
#
# Delivery is deliberately NOT asserted as at-least-once or lossless: the
# published Lavish poll clears feedback destructively before returning it, so
# the only durability under test is the runner's own - output that reached the
# runner is stored before it is announced.
set -u

# shellcheck source=tests/lib.sh
. "/c/Users/valer/.no-mistakes/worktrees/300498e985bf/01M8RBNT0F0EYF2TW4FZPADQ5C/tests/lib.sh"

ROOT=/c/Users/valer/.no-mistakes/worktrees/300498e985bf/01M8RBNT0F0EYF2TW4FZPADQ5C
TMP_ROOT=$(fm_test_tmproot fm-procevent-tests)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/lavish-state"
mkdir -p "$LAVISH_AXI_STATE_DIR"

# Lavish owns this persisted session contract. The fake CLI fixtures exercise
# its published poll and synchronous reply command boundaries without starting a server.
lavish_session() {  # <artifact> [session-url]
  perl -MJSON::PP -MCwd=realpath -MDigest::SHA=sha256_hex -MEncode=decode -e '
    my ($path, $artifact, $url) = @ARGV;
    my $real = realpath($artifact) // die "missing fixture artifact";
    my $key = substr(sha256_hex($real), 0, 16);
    my $state = { sessions => {} };
    if (-f $path) { open my $in, "<", $path or die $!; local $/; $state = decode_json(<$in>); }
    $state->{sessions}{$key} = {
      key => $key, file => decode("UTF-8", $real), status => "open", url => $url,
    };
    open my $out, ">", $path or die $!;
    print $out encode_json($state);
  ' "$LAVISH_AXI_STATE_DIR/state.json" "$1" "${2:-http://127.0.0.1:14387/session/0123456789abcdef}"
}

BLOCKER="$TMP_ROOT/blocker.sh"
cat > "$BLOCKER" <<'SH'
#!/usr/bin/env bash
# Blocks until the trigger exists, then emits its payload. Completion is the
# event; nothing here polls on a schedule. The wait is bounded so a stub that
# escapes its test cannot keep spawning processes indefinitely.
trigger=$1; shift
while [ ! -e "$trigger" ]; do
  [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ] || exit 75
  sleep 0.05
done
[ -n "${BLOCKER_STDERR:-}" ] && printf 'noise on stderr\n' >&2
[ -n "${BLOCKER_EXIT:-}" ] && exit "$BLOCKER_EXIT"
printf '%s\n' "$@"
SH
chmod +x "$BLOCKER"

# Records that the wrapped command actually started, then becomes it. A claim
# only proves its runner got as far as claiming; a test that needs the runner
# already inside its source command waits for this marker instead of a settle
# window, because a runner still short of that command retires itself when its
# registration goes away.
STARTED_BLOCKER="$TMP_ROOT/started-blocker.sh"
cat > "$STARTED_BLOCKER" <<'SH'
#!/usr/bin/env bash
printf 'started\n' > "$1"
shift
exec "$@"
SH
chmod +x "$STARTED_BLOCKER"

pe() { FM_HOME="$1" "$ROOT/bin/fm-procevent.sh" "${@:2}"; }

# Every home this suite registers a source in is tracked so teardown can stop
# its runners. A runner started by reconcile is detached and reparented, so a
# source that never completes outlives the suite unless its home is swept -
# removing the fixture directory does not stop an already-running child.
# tests/lib.sh owns that sweep and runs it from every cleanup path.
pe_register() {  # <home> <adapter> <source-id> -- <argv>...
  local home=$1 adapter=$2 id=$3
  shift 3
  fm_test_track_procevent_home "$home"
  pe "$home" register "$adapter" "$id" "$@"
}
new_home() { mkdir -p "$1/state"; }
# A worker-owned board can only be armed for a task whose endpoint metadata the
# runner can ring, so every fixture worker needs the same durable record a real
# spawn leaves behind.
new_task_endpoint() {  # <home> <task-id>
  mkdir -p "$1/state"
  printf 'window=fmtest:fm-%s\nworktree=%s/worktree-%s\nproject=fmtest\n' "$2" "$1" "$2" \
    > "$1/state/$2.meta"
}
wake_payloads() { awk -F '\t' '{print $5}' "$1/state/.wake-queue" 2>/dev/null; }

# The wake queue is a durable tab-separated record firstmate consumes:
# <epoch> <sequence> <kind> <key> <payload>. These read the rows reconcile
# publishes for a source it stranded, keyed by that source and its claim
# generation.
stranded_wake_keys() {  # <home> <source-id>
  [ -e "$1/state/.wake-queue" ] || return 0
  awk -F '\t' -v id="$2" \
    '$3 == "check" && index($4, "procevent:" id ":stranded:") == 1 { print $4 }' \
    "$1/state/.wake-queue"
}
stranded_wake_count() {  # <home> <source-id>
  stranded_wake_keys "$1" "$2" | grep -c . || true
}
stranded_wake_payloads() {  # <home> <source-id>
  [ -e "$1/state/.wake-queue" ] || return 0
  awk -F '\t' -v id="$2" \
    '$3 == "check" && index($4, "procevent:" id ":stranded:") == 1 { print $5 }' \
    "$1/state/.wake-queue"
}
# The same rows for a launch reconcile could not confirm, keyed by that source
# and the registration identity the launch ran under.
launch_failed_wake_keys() {  # <home> <source-id>
  [ -e "$1/state/.wake-queue" ] || return 0
  awk -F '\t' -v id="$2" \
    '$3 == "check" && index($4, "procevent:" id ":launch-failed:") == 1 { print $4 }' \
    "$1/state/.wake-queue"
}
launch_failed_wake_count() {  # <home> <source-id>
  launch_failed_wake_keys "$1" "$2" | grep -c . || true
}
launch_failed_wake_payloads() {  # <home> <source-id>
  [ -e "$1/state/.wake-queue" ] || return 0
  awk -F '\t' -v id="$2" \
    '$3 == "check" && index($4, "procevent:" id ":launch-failed:") == 1 { print $5 }' \
    "$1/state/.wake-queue"
}

first_result() {  # <home> <source-id>: print the first captured result, if any
  local g
  for g in "$1/state/procevent-inbox/$2".*.result; do
    [ -e "$g" ] || continue
    printf '%s\n' "$g"
    return 0
  done
  return 1
}

count_results() {  # <home> <source-id>
  local g n=0
  for g in "$1/state/procevent-inbox/$2".*.result; do
    [ -e "$g" ] && n=$((n + 1))
  done
  printf '%s\n' "$n"
}

wait_for() {  # <file> [tries]
  local f=$1 n=${2:-100}
  for _ in $(seq 1 "$n"); do [ -s "$f" ] && return 0; sleep 0.1; done
  return 1
}
# --- process-group proof follows the platform's ps --------------------------
# Git for Windows, MSYS2 and Cygwin ship a ps that rejects -o and prints a fixed
# "PID PPID PGID ..." table, where a row may open with a one-letter status. Every
# other platform keeps `ps -o pgid=`. Each stand-in ps below answers only the
# way its platform's real ps does, so a runner that asks the wrong way cannot
# prove its group. Whatever the platform, a group the runner cannot read, or one
# it does not lead, must refuse rather than be treated as proved.
PGPROBE="$TMP_ROOT/pgprobe"
PGPROBE_BIN=$(fm_fakebin "$PGPROBE")
PGPROBE_REAL_PS=$(command -v ps)
export PGPROBE_REAL_PS
fm_fake_gnu_stat "$PGPROBE_BIN"
cat > "$PGPROBE_BIN/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$PGPROBE_UNAME"
SH
cat > "$PGPROBE_BIN/ps" <<'SH'
#!/usr/bin/env bash
# PGPROBE_PS: cygwin | procps. PGPROBE_MODE: leader | stopped | other | empty |
# fail | row-but-fail. Queries for any field but the group pass through.
pid= fields= has_o=0 argv=("$@")
for arg in "$@"; do
  case $arg in -o*) has_o=1 ;; esac
done
while [ "$#" -gt 0 ]; do
  case $1 in
    -p) pid=${2-}; shift 2 ;;
    -o) fields=${2-}; shift 2 ;;
    *) shift ;;
  esac
done
case $fields in ''|pgid=) ;; *) exec "$PGPROBE_REAL_PS" "${argv[@]}" ;; esac
group=$pid
[ "$PGPROBE_MODE" = other ] && group=$((pid + 1))
if [ "$PGPROBE_PS" = cygwin ]; then
  if [ "$has_o" = 1 ]; then
    printf 'ps: unknown option -- o\n' >&2
    exit 1
  fi
  printf '      PID    PPID    PGID     WINPID   TTY         UID    STIME COMMAND\n'
  case $PGPROBE_MODE in
    empty) exit 0 ;;
    fail) exit 1 ;;
    stopped) printf 'S %8s %7s %7s %10s  ?         197609 20:26:39 /usr/bin/bash\n' "$pid" 1 "$group" 4242 ;;
    *) printf '  %8s %7s %7s %10s  ?         197609 20:26:39 /usr/bin/bash\n' "$pid" 1 "$group" 4242 ;;
  esac
  [ "$PGPROBE_MODE" = row-but-fail ] && exit 1
  exit 0
fi
if [ "$has_o" = 0 ]; then
  printf '    PID TTY          TIME CMD\n%7s ?        00:00:00 bash\n' "$pid"
  exit 0
fi
case $PGPROBE_MODE in
  empty) exit 0 ;;
  fail) printf 'error: process ID list syntax error\n' >&2; exit 1 ;;
esac
printf '%7s\n' "$group"
SH
chmod +x "$PGPROBE_BIN/uname" "$PGPROBE_BIN/ps"
HPGPROBE="$TMP_ROOT/hpgprobe"; new_home "$HPGPROBE"
fm_test_track_procevent_home "$HPGPROBE"

pgprobe() {  # <uname> <cygwin|procps> <mode> <command...>
  PGPROBE_UNAME=$1 PGPROBE_PS=$2 PGPROBE_MODE=$3 PATH="$PGPROBE_BIN:$PATH" "${@:4}"
}
# The runner's own group check, entered exactly as an isolated launch enters it:
# the process that proves its group is the one the launcher recorded.
pgprobe_isolated_start() {  # <uname> <cygwin|procps> <mode>
  # shellcheck disable=SC2016 # $$ must expand in the process that execs the runner
  pgprobe "$1" "$2" "$3" env FM_HOME="$HPGPROBE" bash -c \
    'export FM_PROCEVENT_RUNNER_GROUP=$$; exec "$0" _start pgprobe-unregistered' \
    "$ROOT/bin/fm-procevent.sh" 2>&1
}
assert_isolated_start() {  # <uname> <cygwin|procps> <mode> <proved|unreadable|not-leader>
  local out
  out=$(pgprobe_isolated_start "$1" "$2" "$3") \
    && fail "$1 $3: an unregistered source started: $out"
  case $4 in
    proved)
      assert_not_contains "$out" "process group" "$1 $3: the runner did not prove the group it leads"
      assert_contains "$out" "source is not registered: pgprobe-unregistered" \
        "$1 $3: the runner did not continue past its group proof" ;;
    unreadable)
      assert_contains "$out" "cannot inspect runner process group" \
        "$1 $3: an unreadable group was not refused" ;;
    not-leader)
      assert_contains "$out" "runner does not lead its process group" \
        "$1 $3: a group led by another process was not refused" ;;
  esac
}

for pg_uname in MINGW64_NT-10.0-26300 MSYS_NT-10.0-26300 CYGWIN_NT-10.0-26300; do
  assert_isolated_start "$pg_uname" cygwin leader proved
  assert_isolated_start "$pg_uname" cygwin stopped proved
  assert_isolated_start "$pg_uname" cygwin other not-leader
  assert_isolated_start "$pg_uname" cygwin empty unreadable
  assert_isolated_start "$pg_uname" cygwin fail unreadable
  assert_isolated_start "$pg_uname" cygwin row-but-fail unreadable
done
# The runner reads Darwin file ownership through BSD /usr/bin/stat by absolute
# path, so a Darwin uname can only be presented where that stat exists.
pg_posix_unames=Linux
if [ "$(/usr/bin/stat -f %u "$HPGPROBE" 2>/dev/null)" = "$(id -u)" ]; then
  pg_posix_unames="Linux Darwin"
else
  printf '# skip Darwin process-group cases: no BSD /usr/bin/stat on this host\n'
fi
for pg_uname in $pg_posix_unames; do
  assert_isolated_start "$pg_uname" procps leader proved
  assert_isolated_start "$pg_uname" procps other not-leader
  assert_isolated_start "$pg_uname" procps empty unreadable
  assert_isolated_start "$pg_uname" procps fail unreadable
done
pass "a runner proves its process group through its platform's ps and refuses any group it cannot prove"

# Stopping a runner proves the same group before signalling it. Each refusal
# must leave the runner and its registration in place; only a proved leader is
# stopped. The runner itself is started and stopped under the same platform so
# its recorded identity is read the same way both times.
assert_stop_proof() {  # <uname> <cygwin|procps>
  local pg_uname=$1 flavor=$2 id trigger claim leader mode out starter
  id="pgprobe-stop-$flavor"
  trigger="$PGPROBE/$id.trigger"
  pgprobe "$pg_uname" "$flavor" leader pe_register "$HPGPROBE" lavish "$id" -- \
    "$BLOCKER" "$trigger" "$id payload" >/dev/null
  pgprobe "$pg_uname" "$flavor" leader pe "$HPGPROBE" start "$id" >/dev/null 2>&1 &
  starter=$!
  claim="$FM_PROCEVENT_CLAIM_ROOT/$id.claim"
  wait_for "$claim" || fail "$pg_uname: the stop-proof runner never claimed its source"
  leader=$(sed -n '2p' "$claim")
  case "$leader" in ''|*[!0-9]*) fail "$pg_uname: could not read the runner leader: $leader" ;; esac
  for mode in other empty fail; do
    out=$(pgprobe "$pg_uname" "$flavor" "$mode" pe "$HPGPROBE" retire "$id" 2>&1) \
      && fail "$pg_uname $mode: retire reported success without proving the runner group: $out"
    assert_contains "$out" "cannot confirm runner identity; source remains registered: $id" \
      "$pg_uname $mode: retire did not refuse an unproved runner group"
    kill -0 "$leader" 2>/dev/null \
      || fail "$pg_uname $mode: retire signalled a runner group it could not prove"
    [ -e "$HPGPROBE/state/procevent/$id.source" ] \
      || fail "$pg_uname $mode: retire dropped a registration whose runner it could not prove"
  done
  pgprobe "$pg_uname" "$flavor" leader pe "$HPGPROBE" retire "$id" >/dev/null 2>&1 \
    || fail "$pg_uname: retire refused a runner group it could prove"
  for _ in $(seq 1 50); do kill -0 "$leader" 2>/dev/null || break; sleep 0.1; done
  kill -0 "$leader" 2>/dev/null && fail "$pg_uname: retire left a proved runner group running"
  wait "$starter" 2>/dev/null || true
  [ ! -e "$HPGPROBE/state/procevent/$id.source" ] \
    || fail "$pg_uname: retire kept the registration of a runner it stopped"
}
assert_stop_proof MINGW64_NT-10.0-26300 cygwin
assert_stop_proof Linux procps
pass "stopping a runner signals only a process group its platform's ps proves it leads"

printf '\nall procevent tests passed\n'
