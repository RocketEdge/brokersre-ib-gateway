#!/usr/bin/env bash
# Stand-in for IBC's ibcstart.sh, used by the self-healing tests of tests/container/run.sh
# (mounted read-only at IBC_PATH). It never starts a Gateway and never contacts IBKR. Its output
# goes through the image's real pipeline (rotating-append.sh, then the IBC classifier), so the
# one line it prints for a completed login moves the phase to logged-in exactly as IBC's does.
#
# STUB_MODE:
#   exit-after-login  report a completed login, then end with status 0 two seconds later: the
#                     unrequested end of 2026-12-05 (H1)
#   crash             end with status 1 at once: a start that fails every time (H2)
#   hang              report a completed login, then run a stand-in JVM as a child (its command
#                     line holds `ibcalpha.ibc`, so the health check and the watchdog take it for
#                     the Gateway; no API listens): a hung Gateway (H3). Like IBC's script when an
#                     autorestart file exists, it starts a new stand-in JVM whenever the last one
#                     ends, and SIGTERM is only passed on to the JVM; only ending this script stops
#                     that. Every stand-in JVM start appends a line to ${LOG_DIR}/stub-jvm-starts.
set -u

# login_completed: print the line IBC prints when the login has completed.
login_completed() {
  printf '%s IBC: Login has completed\n' "$(date -u '+%Y-%m-%d %H:%M:%S:000')"
}

case "${STUB_MODE:-crash}" in
  exit-after-login)
    login_completed
    sleep 2
    exit 0
    ;;
  crash)
    exit 1
    ;;
  hang)
    login_completed
    jvm=""
    # IBC's script: `trap 'kill -TERM $PID' TERM INT`, then decides on a new start.
    trap 'if [ -n "${jvm}" ]; then kill -TERM "${jvm}" 2>/dev/null; fi' TERM INT
    while :; do
      printf '%s\n' "${EPOCHSECONDS}" >>"${LOG_DIR:-/var/log/ibgateway}/stub-jvm-starts"
      bash -c 'exec -a "java ibcalpha.ibc.IbcGateway" sleep 600' &
      jvm=$!
      wait "${jvm}"
      wait "${jvm}" 2>/dev/null
      sleep 1
    done
    ;;
  *)
    echo "ibcstart stand-in: unknown STUB_MODE '${STUB_MODE}'" >&2
    exit 2
    ;;
esac
