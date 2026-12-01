#!/usr/bin/env bash
# Live reproduction of issue #8891 item 1 as a fleet pane runs it on native
# Windows Git Bash: install the wrappers, write the pane env-file, source it in
# a shell, and run a real `git commit` (native git.exe) in a repository with
# its own pre-commit hook. Every commit is bounded at 20s; a hit bound means
# the wrapper ran itself again. Usage: pane-commit-repro.sh <strip-script> <label>
set -u
STRIP=$1 LABEL=$2
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-repro-$LABEL.XXXXXX")
ROOT=$(cd "$ROOT" && pwd -P)
TAG=${ROOT##*/}
echo "# strip script: $STRIP"
echo "# git: $(command -v git) ($(git --version)); uname: $(uname -s)"

reap() {
  local round=0 pids pid
  while [ "$round" -lt 50 ]; do
    pids=$(ps -ef | LC_ALL=C awk -v dir="$TAG/" 'index($0, dir) && !/awk/ { print $2 }')
    [ -n "$pids" ] || return 0
    while read -r pid; do kill "$pid" 2>/dev/null; done <<<"$pids"
    round=$((round + 1)); sleep 0.1
  done
}

record_hook() {  # <file> <name>
  cat >"$1" <<SH
#!/usr/bin/env bash
{ echo "ran=$2"; env | grep '^GIT_CONFIG_' | sort; echo "git-path-hooks=\$(git rev-parse --git-path hooks)"; } >"$ROOT/$2.record"
SH
  chmod 755 "$1"
}

repo="$ROOT/task-worktree"
git init -q "$repo"
git -C "$repo" config user.name 'Captain'
git -C "$repo" config user.email 'captain@example.invalid'
echo seed >"$repo/README.md"; git -C "$repo" add README.md; git -C "$repo" commit -q --no-verify -m seed
record_hook "$repo/.git/hooks/pre-commit" repo-default-pre-commit

hooks="$ROOT/fleet-hooks"
"$STRIP" install "$hooks" "$repo" || { echo "FAIL install"; exit 1; }
"$STRIP" env-file "$hooks" "$ROOT/pane.env" || { echo "FAIL env-file"; exit 1; }
hooks=$(cd "$hooks" && pwd -P)
win_hooks=$(cygpath -m "$hooks")
echo "# installed hooks dir (pwd -P): $hooks"
echo "# same dir, native spelling:    $win_hooks"
echo "# pane env-file: $(cat "$ROOT/pane.env")"

# other directories the repository could own, including a name-prefix sibling
sib="${hooks}2"; mkdir -p "$sib"; record_hook "$sib/pre-commit" sibling-pre-commit
mkdir -p "$repo/.githooks"; record_hook "$repo/.githooks/pre-commit" relative-pre-commit

n=0
pane_commit() {  # <case-label> <expected-hook-record-or-none> [repo core.hooksPath]
  local label=$1 expect=$2 cfg=${3-} rc body
  n=$((n + 1))
  rm -f "$ROOT"/*.record
  if [ -n "$cfg" ]; then git -C "$repo" config core.hooksPath "$cfg"; else git -C "$repo" config --unset core.hooksPath 2>/dev/null; fi
  echo "case $n $label" >>"$repo/README.md"; git -C "$repo" add README.md
  echo
  echo "== case $n: $label${cfg:+ (repository core.hooksPath=$cfg)}"
  ( . "$ROOT/pane.env" && cd "$repo" && timeout -k 2 20 git commit -q \
      --trailer 'Co-authored-by: Cursor <cursoragent@cursor.com>' -m "fix: case $n" )
  rc=$?
  [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ] && reap
  echo "git commit exit=$rc$( { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; } && echo ' (20s bound hit: wrapper re-ran itself)')"
  for f in "$ROOT"/*.record; do [ -f "$f" ] && { echo "-- hook record ${f##*/}:"; sed 's/^/   /' "$f"; }; done
  ls "$ROOT"/*.record >/dev/null 2>&1 || echo "-- no repository hook ran"
  body=$(git -C "$repo" log -1 --format=%B)
  echo "-- HEAD subject: $(git -C "$repo" log -1 --format=%s)"
  case "$body" in *"Co-authored-by: Cursor"*) echo "-- Cursor trailer: PRESENT" ;; *) echo "-- Cursor trailer: stripped" ;; esac
  local ok=1
  [ "$rc" -eq 0 ] || ok=0
  [ "$(git -C "$repo" log -1 --format=%s)" = "fix: case $n" ] || ok=0
  if [ "$expect" = none ]; then ls "$ROOT"/*.record >/dev/null 2>&1 && ok=0; else [ -f "$ROOT/$expect.record" ] || ok=0; fi
  case "$body" in *"Co-authored-by: Cursor"*) ok=0 ;; esac
  [ "$ok" = 1 ] && echo "RESULT case $n: PASS" || echo "RESULT case $n: FAIL"
}

pane_commit "reported repro: repository's own .git/hooks/pre-commit" repo-default-pre-commit
pane_commit "repository hooksPath names a name-prefix sibling dir, native C:/ spelling" sibling-pre-commit "$(cygpath -m "$sib")"
pane_commit "repository hooksPath names a name-prefix sibling dir, POSIX spelling" sibling-pre-commit "$sib"
pane_commit "repository hooksPath is relative .githooks" relative-pre-commit ".githooks"
pane_commit "repository hooksPath names the fleet dir itself, native C:/ spelling" none "$win_hooks"
pane_commit "repository hooksPath names the fleet dir itself, POSIX spelling" none "$hooks"

git -C "$repo" config --unset core.hooksPath 2>/dev/null
reap
chmod -R u+w "$ROOT" 2>/dev/null; rm -rf "$ROOT"
echo
echo "# lab removed: $([ -e "$ROOT" ] && echo NO || echo yes)"
