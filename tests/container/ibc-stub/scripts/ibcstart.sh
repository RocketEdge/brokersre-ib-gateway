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
#   session-expired   as hang, but the Gateway's session tokens expire a second after the login
#                     (H4, ADR 0020): an autorestart file is left one directory below
#                     TWS_SETTINGS_PATH (as a daily restart leaves it), then IBKR's dialog is
#                     reported the way the IBC fork logs it (the real lines of 2026-12-06 plus the
#                     fork's "Gateway dialog text:" line). The stand-in JVM leaves another
#                     autorestart file when it gets SIGTERM, as a stopping Gateway could; it
#                     ignores IBC's STOP (no command server), like a Gateway behind a modal dialog.
set -u

# settings_dir: where the stand-in leaves its autorestart files (the image sets the path).
settings_dir() {
  printf '%s' "${TWS_SETTINGS_PATH:-/home/ibgateway/Jts/settings}"
}

# expiry_dialog: the lines IBC 3.24.2 and the fork print for IBKR's expiry dialog.
expiry_dialog() {
  local now
  now="$(date -u '+%Y-%m-%d %H:%M:%S:000')"
  printf '%s IBC: detected dialog entitled: IBKR Gateway; event=Opened\n' "${now}"
  printf '%s IBC: IBKR GATEWAY\n\n' "${now}"
  printf '%s IBC: Gateway dialog text: Connection to server failed: The security tokens associated with your login credentials have expired (routinely) in accordance with our security protocols. Please manually enter your username and password to access IBKR Gateway.\n' "${now}"
  printf '%s IBC: detected dialog entitled: IBKR Gateway; event=Activated\n' "${now}"
}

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
  session-expired)
    login_completed
    mkdir -p "$(settings_dir)/stubsessiondir"
    : >"$(settings_dir)/stubsessiondir/autorestart"
    sleep 1
    expiry_dialog
    jvm=""
    trap 'if [ -n "${jvm}" ]; then kill -TERM "${jvm}" 2>/dev/null; fi' TERM INT
    while :; do
      printf '%s\n' "${EPOCHSECONDS}" >>"${LOG_DIR:-/var/log/ibgateway}/stub-jvm-starts"
      # A bash under the JVM's name (stub-jvm.sh), so that it can leave a file on SIGTERM.
      (exec -a "java ibcalpha.ibc.IbcGateway" bash "$(dirname "$0")/stub-jvm.sh" "$(settings_dir)") &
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
