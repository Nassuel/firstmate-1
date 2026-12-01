#!/bin/sh
# Test-only shim: Git Bash noacl mounts cannot chmod, so drop "-m MODE" and keep exclusive creation.
skip=0; set -- "$@" END; for a; do shift; if [ "$a" = END ]; then break; fi; if [ $skip = 1 ]; then skip=0; continue; fi; case "$a" in -m) skip=1; continue;; -m*) continue;; esac; set -- "$@" "$a"; done
exec /usr/bin/mkdir "$@"
