#!/usr/bin/env bash
# Live: real hc 0.1.22 private session fm-hclab-probe2 (scratch XDG roots, no default session touched).
R=$1 D=$2 BASE=$3
export XDG_STATE_HOME="$D/s" XDG_CONFIG_HOME="$D/c" XDG_DATA_HOME="$D/d" HC_SESSION=fm-hclab-probe2
unset HC_SOCKET HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE FM_HC_SOCKET
W=$D/work; mkdir -p "$W" "$D/home"; W=$(cd "$W" && pwd -P); export FM_HOME=$D/home FM_ROOT_OVERRIDE=$D/home
PROBE='[[ -n $BASH_VERSION ]] && printf '"'"'IS-BASH:%s:%s\n'"'"' "${BASH_VERSINFO[0]}" "$(cygpath -m "$PWD")"'
probe() ( # <adapter-root> <label> [PATH-prefix]
  . "$1/bin/fm-backend.sh"; fm_backend_source hc || exit 2
  a=$(PATH="${3:+$3:}$PATH" fm_backend_hc_create_task fm-hclab-probe2 "$2" "$W"); rc=$?
  echo "create_task rc=$rc address=$a"; [ $rc -eq 0 ] || exit 0
  echo "hc get: $(hc get "$a" --json | jq -c '{argv,cwd,agent}')"
  [ -n "$4" ] || { sleep 3; fm_backend_hc_send_text_line "fm-hclab-probe2:$a" "$PROBE" "$2" >/dev/null 2>&1; sleep 3
  echo "--- screen ---"; hc read "$a" --lines 40 | sed '/^[[:space:]]*$/d' | tail -n 6; }
  hc kill "$a" >/dev/null 2>&1; hc rm "$a" >/dev/null 2>&1
)
echo "host $(uname -s); expected cwd $(cygpath -m "$W")"
echo "=== S1 HEAD adapter on Windows ==="; probe "$R" fm-win1
echo "=== S2 BASE $BASE adapter ==="; mkdir -p "$D/base"; git -C "$R" archive "$BASE" bin | tar -x -C "$D/base"; probe "$D/base" fm-base1
echo "=== S3 cygpath fails (adversarial) ==="; mkdir -p "$D/badcyg"; printf '#!/bin/sh\nexit 1\n' > "$D/badcyg/cygpath"; chmod +x "$D/badcyg/cygpath"
echo "terminals before: $(hc ls --json | jq length)"; probe "$R" fm-nocyg "$D/badcyg" 2>&1; echo "terminals after: $(hc ls --json | jq length)"
echo "=== S4 stub uname=Linux ==="; mkdir -p "$D/lin"; printf '#!/bin/sh\necho Linux\n' > "$D/lin/uname"; chmod +x "$D/lin/uname"; probe "$R" fm-lin1 "$D/lin" noprobe
