#!/usr/bin/env bash
# Live driver for issue #8891 item 1 (commit-message hook wrappers never return).
# Drives the real bin/fm-git-strip-ai-trailers.sh the way fm-spawn does
# (install <hooks> <worktree>, then env-file <hooks> <out> sourced into the pane
# shell) and then runs native git commit / git push against throwaway repos.
#
# Usage: drive-hook-wrappers-live.sh <strip-script> <label> <scenario...>
#   scenarios: s1 s2 s3 s4
set -u
unset CDPATH GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1 GIT_CONFIG_PARAMETERS
STRIP=$1 LABEL=$2
shift 2
BOUND=20

SCR=$(mktemp -d "${TMPDIR:-/tmp}/fm-strip-live.XXXXXX") && SCR=$(cd "$SCR" && pwd -P) || exit 1
# Isolate from the operator's real git config.
: >"$SCR/gitconfig"
export GIT_CONFIG_GLOBAL="$SCR/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --file "$SCR/gitconfig" user.name 'Lab Tester'
git config --file "$SCR/gitconfig" user.email 'lab@example.invalid'
git config --file "$SCR/gitconfig" init.defaultBranch main

say() { printf '%s\n' "$*"; }
cleanup() {
  reap
  chmod -R u+w "$SCR" 2>/dev/null
  rm -rf "$SCR"
}
reap() {
  local round=0 pids pid
  while [ "$round" -lt 50 ]; do
    pids=$(ps -ef | LC_ALL=C awk -v dir="${SCR##*/}/" 'index($0, dir) && !/awk/ { print $2 }')
    [ -n "$pids" ] || break
    while read -r pid; do kill "$pid" 2>/dev/null; done <<<"$pids"
    round=$((round + 1))
    sleep 0.1
  done
  [ "$round" -gt 0 ] && say "    (reaped leftover looping hook processes over $round round(s))"
  return 0
}
trap cleanup EXIT

new_repo() {  # <dir>
  git init -q "$1" && printf 'seed\n' >"$1/README.md" && git -C "$1" add README.md &&
    git -C "$1" commit -q -m 'chore: seed' --no-verify
}

record_hook() {  # <path> <record-file>
  cat >"$1" <<SH
#!/usr/bin/env bash
printf 'ran %s hooksPath-seen-by-repo-hook=[%s] GIT_CONFIG_COUNT=[%s]\\n' "\${0##*/}" "\$(git config --get-all core.hooksPath)" "\${GIT_CONFIG_COUNT-}" >>"$2"
exit 0
SH
  chmod 700 "$1"
}

# Runs a commit in the pane environment produced by env-file, bounded.
pane_commit() {  # <envfile> <repo> <message>
  local envfile=$1 repo=$2 msg=$3 start end rc
  printf 'x %s\n' "$msg" >>"$repo/README.md"
  git -C "$repo" add README.md
  start=$(date +%s)
  (
    . "$envfile" || exit 99
    cd "$repo" && timeout -k 2 "$BOUND" git commit -q \
      --trailer 'Co-authored-by: Cursor <cursoragent@cursor.com>' -m "$msg"
  )
  rc=$?
  end=$(date +%s)
  say "    git commit exit=$rc elapsed=$((end - start))s (bound ${BOUND}s; 124/137 = timed out)"
  [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ] && reap
  return "$rc"
}

show_msg() {  # <repo>
  say "    HEAD message:"
  git -C "$1" log -1 --format=%B | sed 's/^/      | /'
}

setup_hooks() {  # <hooks> <repo> <envfile>
  "$STRIP" install "$1" "$2" || { say "    install FAILED"; return 1; }
  "$STRIP" env-file "$1" "$3" || { say "    env-file FAILED"; return 1; }
  say "    installed hooks dir (as install records it): $(cd "$1" && pwd -P)"
  say "    same dir in native git's spelling:           $(cygpath -m "$(cd "$1" && pwd -P)")"
  say "    env-file line sourced into the pane:         $(cat "$3")"
}

s1() {
  say "== S1 [$LABEL] fleet pane: git commit in a repo with its own .git/hooks/pre-commit"
  local repo=$SCR/s1-repo hooks=$SCR/s1-hooks rec=$SCR/s1.record rc
  new_repo "$repo"
  record_hook "$repo/.git/hooks/pre-commit" "$rec"
  setup_hooks "$hooks" "$repo" "$SCR/s1.env" || return 1
  pane_commit "$SCR/s1.env" "$repo" 'fix: s1 commit under the fleet wrappers'
  rc=$?
  say "    repository pre-commit record: $(cat "$rec" 2>/dev/null || echo '<none: repository hook never ran>')"
  [ "$rc" -eq 0 ] && show_msg "$repo"
  say "    commits in repo: $(git -C "$repo" rev-list --count HEAD)"
}

s2() {
  say "== S2 [$LABEL] repository core.hooksPath names the installed dir (orig = ours check)"
  local repo=$SCR/s2-repo hooks=$SCR/s2-hooks rec=$SCR/s2.record canon spelling rc
  new_repo "$repo"
  record_hook "$repo/.git/hooks/pre-commit" "$rec"
  setup_hooks "$hooks" "$repo" "$SCR/s2.env" || return 1
  canon=$(cd "$hooks" && pwd -P)
  for spelling in "$(cygpath -m "$canon")" "$canon"; do
    rm -f "$rec"
    git -C "$repo" config core.hooksPath "$spelling"
    say "  -- repository core.hooksPath=$spelling (git resolves it to: $(cd "$repo" && git rev-parse --path-format=absolute --git-path hooks))"
    pane_commit "$SCR/s2.env" "$repo" "fix: s2 config spelling $spelling"
    rc=$?
    say "    .git/hooks/pre-commit (outside the configured dir) ran? $( [ -f "$rec" ] && echo YES || echo no)"
    [ "$rc" -eq 0 ] && show_msg "$repo"
    git -C "$repo" config --unset core.hooksPath
  done
}

s3() {
  say "== S3 [$LABEL] adversarial: hooks the repository owns elsewhere must still run"
  local repo=$SCR/s3-repo hooks=$SCR/s3-hooks other=$SCR/s3-hooks-other rec=$SCR/s3.record bare=$SCR/s3-remote.git rc envfile
  new_repo "$repo"
  mkdir -p "$other"
  record_hook "$other/pre-commit" "$rec"
  record_hook "$other/pre-push" "$rec"
  record_hook "$repo/.git/hooks/pre-commit" "$SCR/s3-default.record"
  setup_hooks "$hooks" "$repo" "$SCR/s3.env" || return 1
  say "    other repository-owned hooks dir: $other (native: $(cygpath -m "$other")); a sibling whose name extends ours"

  say "  -- a) repository core.hooksPath = native C:/ spelling of the OTHER dir"
  git -C "$repo" config core.hooksPath "$(cygpath -m "$other")"
  rm -f "$rec"
  pane_commit "$SCR/s3.env" "$repo" 'fix: s3a repository hooks elsewhere'
  rc=$?
  say "    other dir hook record: $(cat "$rec" 2>/dev/null || echo '<none: repository-owned hook was SKIPPED>')"
  [ "$rc" -eq 0 ] && show_msg "$repo"

  say "  -- b) git push: repository-owned pre-push in the OTHER dir still runs"
  git init -q --bare "$bare"
  git -C "$repo" remote add origin "$bare"
  rm -f "$rec"
  (
    . "$SCR/s3.env" || exit 99
    cd "$repo" && timeout -k 2 "$BOUND" git push -q origin HEAD:refs/heads/main
  )
  rc=$?
  say "    git push exit=$rc; pre-push record: $(cat "$rec" 2>/dev/null || echo '<none: repository pre-push was SKIPPED>')"
  git -C "$repo" config --unset core.hooksPath

  say "  -- c) pane env carries an inherited core.hooksPath entry for the OTHER dir before ours"
  envfile=$SCR/s3c.env
  printf "export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0='%s'\n" "$other" >"$envfile"
  (
    . "$envfile" && "$STRIP" env-file "$hooks" "$SCR/s3c.inner"
  ) || say "    env-file FAILED"
  cat "$SCR/s3c.inner" >>"$envfile"
  say "    pane env: $(tr '\n' ' ' <"$envfile")"
  rm -f "$rec" "$SCR/s3-default.record"
  pane_commit "$envfile" "$repo" 'fix: s3c inherited other hooksPath entry'
  rc=$?
  say "    other dir hook record: $(cat "$rec" 2>/dev/null || echo '<none: inherited entry was DROPPED>')"
  say "    default .git/hooks ran instead? $( [ -f "$SCR/s3-default.record" ] && echo YES || echo no)"
  [ "$rc" -eq 0 ] && show_msg "$repo"
}

s4() {
  say "== S4 [$LABEL] equal-string spelling: the hook receives exactly the recorded string"
  local repo=$SCR/s4-repo hooks=$SCR/s4-hooks rec=$SCR/s4.record canon rc
  new_repo "$repo"
  record_hook "$repo/.git/hooks/pre-commit" "$rec"
  setup_hooks "$hooks" "$repo" "$SCR/s4.env" || return 1
  canon=$(cd "$hooks" && pwd -P)
  say "    invoking the installed pre-commit wrapper the way git does, from the worktree, with GIT_CONFIG_VALUE_0=$canon (the recorded string, no C:/ conversion)"
  (cd "$repo" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$canon" timeout -k 2 "$BOUND" "$canon/pre-commit")
  rc=$?
  say "    wrapper exit=$rc; repository pre-commit record: $(cat "$rec" 2>/dev/null || echo '<none>')"
}

for s in "$@"; do "$s"; done
