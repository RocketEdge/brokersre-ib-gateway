#!/usr/bin/env bash
# Stand-in Gateway JVM for ibcstart.sh's session-expired mode (tests/container/run.sh, H4,
# ADR 0020). ibcstart.sh starts it under the name "java ibcalpha.ibc.IbcGateway", so the health
# check and the liveness watchdog take it for the Gateway. On SIGTERM it leaves an autorestart
# file one directory below the settings path ($1), as a Gateway that stops could, and ends: the
# watchdog must remove that file after the stop too. It never contacts anything.
set -u
settings="$1"
trap 'mkdir -p "${settings}/stubstopdir" && : >"${settings}/stubstopdir/autorestart"; exit 0' TERM
sleep 600 &
wait
