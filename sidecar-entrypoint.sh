#!/bin/bash

SYSCHECK_HOME="${SYSCHECK_HOME:-/opt/syscheck}"
SYSCHECK_INTERVAL="${SYSCHECK_INTERVAL:-600}"

case "$SYSCHECK_INTERVAL" in
    ''|*[!0-9]*)
        echo "SYSCHECK_INTERVAL must be a whole number of seconds, got: '$SYSCHECK_INTERVAL'" >&2
        exit 1
        ;;
esac

stop_loop() {
    exit 0
}

trap stop_loop TERM INT

while true ; do
    "$SYSCHECK_HOME/syscheck.sh" "$@"
    sleep "$SYSCHECK_INTERVAL" &
    wait $!
done
