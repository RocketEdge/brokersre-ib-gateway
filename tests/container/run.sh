#!/usr/bin/env bash
# shellcheck disable=SC2016  # single-quoted $(...) and $VAR are evaluated inside the container by in_container
# Container-level tests: run against a built image with the Docker CLI, no IBKR credentials,
# never contacting IBKR's login servers (the IBC smoke test runs with --network none).
#
# Usage: IMAGE=brokersre-ib-gateway:stable tests/container/run.sh [--only ibc-smoke|self-healing]   (the image scripts/build-image.sh built)
#   --only ibc-smoke   run the IBC smoke test alone (no network, IBC starts, the command server
#                      answers, STOP ends the Gateway tidily): the check scripts/build-image.sh
#                      and .ps1 run after a build. It needs only the Docker CLI and no host path
#                      (its secrets are in a volume), so it also runs inside a container that
#                      reaches the daemon through its socket.
#   --only self-healing  run the self-healing tests alone (ADR 0019: exit 75, restart budget,
#                      liveness watchdog), with a stand-in for IBC's start script; no Gateway
#                      starts. They bind-mount tests/container/ibc-stub from the host.
# Exit code: 0 when every test passed, 2 on a usage error. Each test prints PASS/FAIL with its
# reason.
set -uo pipefail

usage() {
  echo "usage: IMAGE=<image> $0 [--only ibc-smoke|self-healing]" >&2
  exit 2
}
only=""
case "$#:${1:-}" in
  0:) ;;
  2:--only) only="$2" ;;
  *) usage ;;
esac
case "${only}" in "" | ibc-smoke | self-healing) ;; *) usage ;; esac

# quiet_grep <grep arguments...>: grep that says only yes or no, reading ALL of its input.
# Not `grep -q`: under pipefail a quiet grep exits at its first match, the writer in front of
# it dies of SIGPIPE (exit 141) and the pipeline is false although the text was found. In a
# check of the form "if a credential is in the log, fail; else pass" that is a false pass.
quiet_grep() { grep "$@" >/dev/null; }
# Git Bash on Windows rewrites POSIX-looking arguments into Windows paths; keep docker's
# container-side paths literal and convert only host paths explicitly (no-op on Linux).
export MSYS_NO_PATHCONV=1
IMAGE="${IMAGE:?set IMAGE to the image under test}"
SMOKE_TIMEOUT="${SMOKE_TIMEOUT:-180}"
failures=0
pass() { echo "PASS  $1"; }
fail() {
  echo "FAIL  $1: $2"
  failures=$((failures + 1))
}

secrets_dir="$(mktemp -d)"
printf 'dummyuser' >"${secrets_dir}/ib-username"
printf 'dummypassword-not-real' >"${secrets_dir}/ib-password"
# Break-glass console: an obviously fake password (assembled, so no scanner takes it for a
# secret) and a wrong one. The VNC protocol uses the first eight characters.
printf '%s\n' "dummy""vnc" >"${secrets_dir}/vnc-password"
printf '%s\n' "wrong""vnc" >"${secrets_dir}/vnc-wrong-password"
# mktemp -d creates a 0700 directory; uid 1000 inside the container must be able to traverse it
# (bind mounts keep host permissions on Linux hosts such as the CI runner).
chmod 0755 "${secrets_dir}" && chmod 0644 "${secrets_dir}"/*
host_secrets="${secrets_dir}"
if command -v cygpath >/dev/null 2>&1; then host_secrets="$(cygpath -m "${secrets_dir}")"; fi
# What run_container mounts at /run/secrets: the host directory above, or (in the IBC smoke
# test) the volume ibgw-test-secrets, which a function may select with `local secrets_source=...`.
secrets_source="${host_secrets}"
# shellcheck disable=SC2317,SC2329  # invoked through the EXIT trap
cleanup() {
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker volume rm ibgw-test-settings ibgw-test-logs ibgw-test-secrets >/dev/null 2>&1 || true
  if [ -n "${qualify_decoy:-}" ]; then docker volume rm "${qualify_decoy}" >/dev/null 2>&1 || true; fi
  rm -rf "${secrets_dir}"
}
trap cleanup EXIT

# test_container run|create extra-docker-args...: the test container ibgw-test with the suite's
# secrets and paper mode, started (`docker run -d`) or only created (`docker create`, so that a
# test can put files into it first: docker cp works on a created container). run_container keeps
# `docker run -d`: tests/bats/ci/build-image.bats drives the smoke test through a docker stub that
# records that call.
test_container() {
  local -a how=(run -d)
  if [ "$1" = create ]; then how=(create); fi
  shift
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker "${how[@]}" --name ibgw-test \
    -v "${secrets_source}:/run/secrets:ro" \
    -e TWS_USERID_FILE=/run/secrets/ib-username \
    -e TWS_PASSWORD_FILE=/run/secrets/ib-password \
    -e TRADING_MODE=paper \
    "$@" "${IMAGE}" >/dev/null
}
# run_container / create_container extra-docker-args...: test_container run / create.
run_container() { test_container run "$@"; }
create_container() { test_container create "$@"; }
wait_for() { # seconds command...
  local t="$1"
  shift
  for _ in $(seq 1 "${t}"); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  return 1
}
in_container() { docker exec ibgw-test bash -c "$1"; }
port_open() { in_container "timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/$1'"; }
# gateway_jvm_running: true when a process named exactly `java` runs IBC's main class.
# Not `pgrep -f ibcalpha.ibc`: inside `bash -c` that pattern matches the very shell that runs
# it, so such a check passes whether or not the Gateway is there.
gateway_jvm_running() {
  # shellcheck disable=SC2016  # evaluated inside the container
  in_container 'for p in $(pgrep -x java); do if tr "\0" " " <"/proc/${p}/cmdline" | grep -q "ibcalpha\.ibc"; then exit 0; fi; done; exit 1'
}

# fill_secrets_volume: the suite's dummy credentials in the volume ibgw-test-secrets, written by
# the image under test (as root, readable by uid 1000). A volume and not a bind mount: the IBC
# smoke test also runs inside a container that reaches the daemon through its socket
# (scripts/build-image.ps1), and a path of that container means nothing to the daemon.
fill_secrets_volume() {
  docker volume rm ibgw-test-secrets >/dev/null 2>&1 || true
  docker run --rm --user 0:0 -v ibgw-test-secrets:/s --entrypoint bash "${IMAGE}" \
    -c "printf 'dummyuser' >/s/ib-username && printf 'dummypassword-not-real' >/s/ib-password && chmod 0755 /s && chmod 0644 /s/ib-username /s/ib-password" >/dev/null
}

# ibc_smoke: the IBC smoke test, offline and hardened as the reference compose runs: IBC and
# the Gateway JVM start, the command server listens, the health check stays honest, and SIGTERM
# ends the Gateway through IBC's STOP. Called by the full suite and by `--only ibc-smoke`.
ibc_smoke() {
  echo "== IBC smoke (offline, --network none, hardened: read-only root, no capabilities) =="
  # The reference compose runs read-only with every capability dropped, so the smoke test does
  # too: IBC and the Gateway JVM must start in exactly that configuration.
  local secrets_source=ibgw-test-secrets stop_pid
  fill_secrets_volume
  docker volume rm ibgw-test-settings >/dev/null 2>&1 || true
  run_container --network none --read-only --cap-drop ALL --security-opt no-new-privileges:true -e JAVA_HEAP_MB=1024 \
    --tmpfs /tmp --tmpfs /run/brokersre:uid=1000,gid=1000,mode=0750 -v ibgw-test-settings:/home/ibgateway/Jts/settings
  if wait_for "${SMOKE_TIMEOUT}" port_open 7462; then pass "IBC command server listening on 7462 within ${SMOKE_TIMEOUT}s"; else
    fail "ibc smoke" "7462 never listened"
    docker logs ibgw-test | tail -30
  fi
  if gateway_jvm_running; then pass "IBC/Gateway Java process running"; else fail "ibc process" "not running"; fi
  # A real login writes .hwid into the JVM's user.home; when that is the read-only image home the
  # Gateway blocks behind a dialog nobody sees. The JVM must be told a writable home.
  if in_container 'j=$(pgrep -x java | head -1); tr "\0" "\n" <"/proc/${j}/environ" | grep -q "^_JAVA_OPTIONS=-Duser.home=/home/ibgateway/Jts/settings/.java-home "'; then
    pass "Gateway JVM gets a user.home on the settings volume"
  else
    fail "java home" "_JAVA_OPTIONS missing from the JVM environment"
  fi
  # JAVA_HEAP_MB=1024 above: the Gateway reports its real maximum heap in launcher.log a few
  # seconds after start. 1,048,576 KB proves the run-time value won over the image's 768 MB.
  if wait_for 60 in_container 'grep -q "HeapUsage: Max=1,048,576KB" /home/ibgateway/Jts/settings/launcher.log'; then
    pass "JAVA_HEAP_MB sets the Gateway heap at run time (1024 MB in effect)"
  else
    fail "runtime heap" "launcher.log does not show a 1024 MB heap: $(in_container 'grep -o "HeapUsage: Max=[0-9,]*KB" /home/ibgateway/Jts/settings/launcher.log | tail -1' 2>/dev/null)"
  fi
  # The relay follows the login: before a login it must refuse connections instead of accepting
  # and dropping them.
  if port_open 4004; then fail "relay gate" "relay listens on 4004 before any login"; else pass "relay closed while the Gateway is not logged in"; fi
  if in_container 'test -d /home/ibgateway/Jts/settings/.java-home && test -w /home/ibgateway/Jts/settings/.java-home && test "$(stat -c %a /home/ibgateway/Jts/settings/.java-home)" = 700'; then
    pass "Java home exists, is writable and private (0700) under a read-only root"
  else
    fail "java home dir" "missing, not writable or not 0700"
  fi
  if in_container 'test -s /var/log/ibgateway/ibc/ibc.log'; then pass "raw IBC log captured to the volume"; else fail "ibc log" "empty"; fi
  if in_container 'TRADING_MODE=paper /usr/local/lib/brokersre/healthcheck.sh'; then fail "healthcheck" "reported healthy without a login"; else pass "healthcheck honestly unhealthy before login"; fi
  docker stop -t 90 ibgw-test >/dev/null 2>&1 &
  stop_pid=$!
  if wait_for 95 bash -c '! docker inspect -f "{{.State.Running}}" ibgw-test 2>/dev/null | grep -q true'; then pass "SIGTERM stops the container (IBC STOP path)"; else fail "shutdown" "container still running after 95 s"; fi
  wait "${stop_pid}" 2>/dev/null || true
  if docker logs ibgw-test 2>&1 | quiet_grep '"event":"shutdown_complete"'; then pass "shutdown_complete event emitted"; else
    fail "shutdown event" "missing"
    docker logs ibgw-test 2>&1 | tail -5
  fi
}

# events_match JQ-FILTER: true when the events ibgw-test printed (every start of it, oldest
# first) satisfy the filter, applied with the image's jq to the array of events.
events_match() { docker logs ibgw-test 2>&1 | docker run --rm -i --entrypoint jq "${IMAGE}" -es "$1" >/dev/null 2>&1; }
# container_ended: true once ibgw-test exists and is not running.
container_ended() { [ "$(docker inspect -f '{{.State.Running}}' ibgw-test 2>/dev/null)" = "false" ]; }
# exit_code: the exit code of ibgw-test's last run.
exit_code() { docker inspect -f '{{.State.ExitCode}}' ibgw-test 2>/dev/null; }
# logs_volume_cat PATH: print a file of the volume ibgw-test-logs (relative to the log dir),
# also when no container uses the volume.
logs_volume_cat() { docker run --rm -v ibgw-test-logs:/l --entrypoint cat "${IMAGE}" "/l/$1" 2>/dev/null; }
# event_lines NAME: the event lines named NAME, for a failure message.
event_lines() { docker logs ibgw-test 2>&1 | grep "\"event\":\"$1\"" | cut -c1-400; }

# self_healing: the bounded self-healing of ADR 0019, offline. A stand-in for IBC's start script
# (tests/container/ibc-stub, mounted as IBC_PATH) plays the three failures the image heals: IBC
# ending on its own after a login (H1: exit 75, so any restart policy starts a new login), a
# start that fails every time (H2: the restart budget holds the container for a person) and a
# hung Gateway (H3: the watchdog ends it). No Gateway starts, and --network none keeps IBKR out
# of reach even if a check went wrong. Called by the full suite and by `--only self-healing`.
self_healing() {
  echo "== self-healing (offline, --network none, a stand-in for IBC's start script; ADR 0019) =="
  local stub_dir host_stub restarts
  local -a stub
  stub_dir="$(cd "$(dirname "$0")/ibc-stub" && pwd)"
  host_stub="${stub_dir}"
  if command -v cygpath >/dev/null 2>&1; then host_stub="$(cygpath -m "${stub_dir}")"; fi
  stub=(--network none -e IBC_PATH=/opt/ibc-stub -v "${host_stub}:/opt/ibc-stub:ro" -v ibgw-test-logs:/var/log/ibgateway)

  # H1. IBC ends with status 0 two seconds after a login nobody asked to end.
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
  run_container "${stub[@]}" -e STUB_MODE=exit-after-login
  if wait_for 90 container_ended && [ "$(exit_code)" = "75" ] \
    && events_match 'map(select(.event == "ibc_exited")) | length == 1 and .[0].level == "warn"
        and .[0].data.ibc_status == "0" and .[0].data.cause == "ibc" and .[0].data.phase == "logged-in"
        and .[0].data.exit_code == "75" and (.[0].data.uptime_s | test("^[0-9]+$"))'; then
    pass "H1: IBC ending on its own after a login ends the container with 75 (ibc_exited: status, cause, phase, uptime)"
  else
    fail "H1 exit 75" "exit=$(exit_code) ibc_exited: $(event_lines ibc_exited)"
  fi
  if [ "$(logs_volume_cat state/phase)" = "exited" ]; then pass "H1: the phase is exited"; else fail "H1 phase" "phase is $(logs_volume_cat state/phase)"; fi
  if logs_volume_cat state/restart-budget | grep -Eq '^v1 start [0-9]+ [0-9a-f]{16}$' \
    && logs_volume_cat state/restart-budget | grep -Eq '^v1 end [0-9]+ [0-9a-f]{16} ibc$'; then
    pass "H1: the restart budget recorded the start and its unrequested end"
  else
    fail "H1 budget record" "$(logs_volume_cat state/restart-budget | tr '\n' '|')"
  fi

  # H2. Every start fails at once; Docker restarts it (on-failure); RESTART_BUDGET=2.
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
  run_container "${stub[@]}" -e STUB_MODE=crash -e RESTART_BUDGET=2 --restart on-failure:10
  if wait_for 120 events_match 'any(.event == "needs_human" and .data.reason == "restart_budget_exhausted")'; then
    pass "H2: after RESTART_BUDGET quick failures the next start holds (needs_human, reason restart_budget_exhausted)"
  else
    fail "H2 hold" "restarts=$(docker inspect -f '{{.RestartCount}}' ibgw-test 2>/dev/null) needs_human: $(event_lines needs_human)"
  fi
  if events_match '(map(select(.event == "needs_human" and .data.reason == "restart_budget_exhausted")) | .[0]) as $h
        | $h.level == "error" and $h.data.quick_failures == "2" and $h.data.budget == "2"
          and $h.data.window_s == "1800" and $h.data.min_uptime_s == "600"
          and (map(select(.event == "ibc_starting")) | length) == 2
          and (map(select(.event == "ibc_starting" and .boot_id == $h.boot_id)) | length) == 0'; then
    pass "H2: two starts tried IBC, the held start did not (and the event names the budget)"
  else
    fail "H2 events" "ibc_starting: $(event_lines ibc_starting | wc -l) needs_human: $(event_lines needs_human)"
  fi
  sleep 5
  restarts="$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' ibgw-test 2>/dev/null)"
  if [ "${restarts}" = "true 2" ]; then pass "H2: the held container stays up; Docker restarted it exactly twice"; else fail "H2 restarts" "running/restarts: ${restarts}"; fi
  if in_container 'test "$(cat /var/log/ibgateway/state/phase)" = needs-human && ! TRADING_MODE=paper /usr/local/lib/brokersre/healthcheck.sh >/dev/null 2>&1'; then
    pass "H2: held start: phase needs-human, unhealthy"
  else
    fail "H2 phase" "phase $(in_container 'cat /var/log/ibgateway/state/phase' 2>/dev/null)"
  fi
  if docker logs ibgw-test 2>&1 | quiet_grep -e dummyuser -e dummypassword; then fail "H2 secrecy" "a credential appears in the events"; else pass "H2: no credential in the events"; fi
  # A person restarts the container: a requested stop gives the next start a fresh budget, and
  # the same failure is then held again after two more quick failures.
  docker restart -t 30 ibgw-test >/dev/null 2>&1
  if wait_for 120 events_match '(map(.event == "needs_human" and .data.reason == "restart_budget_exhausted") | index(true)) as $h
        | $h != null and ([.[$h:][] | select(.event == "ibc_starting")] | length) >= 1'; then
    pass "H2: docker restart releases the hold (a start after the hold tries IBC again)"
  else
    fail "H2 release" "ibc_starting: $(event_lines ibc_starting | wc -l)"
  fi
  if logs_volume_cat state/restart-budget | grep -Eq '^v1 end [0-9]+ [0-9a-f]{16} requested$'; then pass "H2: the restart was recorded as a requested end"; else fail "H2 requested" "$(logs_volume_cat state/restart-budget | tr '\n' '|')"; fi
  if wait_for 120 events_match '(map(select(.event == "needs_human" and .data.reason == "restart_budget_exhausted")) | length) == 2'; then
    pass "H2: after the release the budget counts afresh and holds again"
  else
    fail "H2 second hold" "needs_human: $(event_lines needs_human | wc -l)"
  fi

  # H3. A logged-in Gateway whose API never answers; the stand-in starts a new JVM whenever the
  # last one ends (as IBC's script does with an autorestart file), so the watchdog must end the
  # script first. Short settings: probe every second, two failures, two seconds per stop step.
  local -a fast=(-e LIVENESS_GRACE_S=0 -e LIVENESS_INTERVAL_S=1 -e LIVENESS_FAILURES=2 -e LIVENESS_STOP_GRACE_S=2 -e LIVENESS_KILL_GRACE_S=2)
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
  run_container "${stub[@]}" -e STUB_MODE=hang "${fast[@]}"
  if wait_for 90 container_ended && [ "$(exit_code)" = "75" ] \
    && events_match '(map(select(.event == "api_unresponsive")) | .[0]) as $a | (map(select(.event == "ibc_exited")) | .[0]) as $x
        | (map(select(.event == "api_unresponsive")) | length) == 1 and $a.src == "healthcheck" and $a.level == "error"
          and $a.data.failures == "2" and $a.data.interval_s == "1" and $a.data.port == "4002"
          and $x.data.cause == "liveness" and $x.data.ibc_status == "137" and $x.data.exit_code == "75" and $a.seq < $x.seq'; then
    pass "H3: a hung Gateway is ended by the watchdog (api_unresponsive, then ibc_exited cause liveness, exit 75)"
  else
    fail "H3 watchdog" "exit=$(exit_code) running=$(docker inspect -f '{{.State.Running}}' ibgw-test 2>/dev/null) api_unresponsive: $(event_lines api_unresponsive) ibc_exited: $(event_lines ibc_exited)"
  fi
  if container_ended && [ "$(logs_volume_cat stub-jvm-starts | wc -l | tr -d ' ')" = "1" ]; then
    pass "H3: IBC's start script was ended first, so no new Gateway started"
  else
    fail "H3 relaunch" "the stand-in JVM started $(logs_volume_cat stub-jvm-starts | wc -l | tr -d ' ') times"
  fi
  if logs_volume_cat state/restart-budget | grep -Eq '^v1 end [0-9]+ [0-9a-f]{16} liveness$'; then pass "H3: the budget recorded the end as liveness"; else fail "H3 budget record" "$(logs_volume_cat state/restart-budget | tr '\n' '|')"; fi
  # The stand-in's API never answered, so that start was never useful: the budget records its end
  # at its own start (a life of 0 s), not at the trip, which takes minutes with the defaults and
  # would otherwise count as a healthy life (review of 2026-12-05, C1).
  if logs_volume_cat state/restart-budget | awk '$2 == "start" { s[$4] = $3 } $2 == "end" && $5 == "liveness" && s[$4] == $3 { ok = 1 } END { exit !ok }'; then
    pass "H3: a start whose API never answered is recorded as useful for 0 s"
  else
    fail "H3 useful life" "$(logs_volume_cat state/restart-budget | tr '\n' '|')"
  fi
  # Killing IBC's start script must not leave bash's plain-text job notice ("Killed") in the
  # container's output, which carries JSON events only.
  if [ -z "$(docker logs ibgw-test 2>&1 | grep -v '^{' | head -3)" ]; then
    pass "H3: the container's output is JSON events only (no shell job notice)"
  else
    fail "H3 output" "non-JSON lines: $(docker logs ibgw-test 2>&1 | grep -v '^{' | head -3 | cut -c1-200)"
  fi

  # LIVENESS_ACTION=none: the same hung Gateway is left alone (the behaviour before ADR 0019).
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
  run_container "${stub[@]}" -e STUB_MODE=hang -e LIVENESS_ACTION=none "${fast[@]}"
  if wait_for 30 in_container 'test "$(cat /var/log/ibgateway/state/phase)" = logged-in'; then sleep 10; fi
  if [ "$(docker inspect -f '{{.State.Running}}' ibgw-test 2>/dev/null)" = "true" ] \
    && in_container 'test "$(cat /var/log/ibgateway/state/phase)" = logged-in' \
    && ! docker logs ibgw-test 2>&1 | quiet_grep '"event":"api_unresponsive"'; then
    pass "H3: LIVENESS_ACTION=none leaves a hung Gateway running (no api_unresponsive)"
  else
    fail "H3 none" "running=$(docker inspect -f '{{.State.Running}}' ibgw-test 2>/dev/null) phase=$(in_container 'cat /var/log/ibgateway/state/phase' 2>/dev/null)"
  fi
  # A requested stop must not start a new Gateway (review S8): IBC's start script starts one when
  # the JVM it waits for ends while an autorestart file exists, so the shutdown ends the script
  # first. The stand-in above relaunches always, and it has no command server, so its JVM gets
  # SIGTERM. Before the fix the script forwarded TERM, started a new JVM and outlived the stop.
  local stop_s
  SECONDS=0
  docker stop -t 30 ibgw-test >/dev/null 2>&1
  stop_s="${SECONDS}"
  if [ "$(exit_code)" = "0" ] && [ "${stop_s}" -lt 25 ] && events_match 'any(.event == "shutdown_complete")' \
    && [ "$(logs_volume_cat stub-jvm-starts | wc -l | tr -d ' ')" = "1" ]; then
    pass "a requested stop ends IBC's start script first: no new Gateway, exit 0 in ${stop_s} s"
  else
    fail "stop relaunch" "exit=$(exit_code) after ${stop_s} s, JVM starts $(logs_volume_cat stub-jvm-starts | wc -l | tr -d ' '), shutdown_complete: $(event_lines shutdown_complete | wc -l)"
  fi

  # H4 (ADR 0020). IBKR expires the session a second after the login: the classifier reads the
  # IBC fork's dialog-text line, the watchdog ends IBC's script, removes the autorestart files
  # that hold the expired tokens (the one the stand-in left at the login and the one its JVM
  # leaves when it gets SIGTERM), ends the Gateway, and the container exits 75 for a new login.
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
  run_container "${stub[@]}" -e STUB_MODE=session-expired "${fast[@]}"
  if wait_for 90 container_ended && [ "$(exit_code)" = "75" ] \
    && events_match '(map(select(.event == "session_expired")) | .[0]) as $e
        | (map(select(.event == "session_expired_relogin")) | .[0]) as $r
        | (map(select(.event == "ibc_exited")) | .[0]) as $x
        | (map(select(.event == "session_expired")) | length) == 1 and $e.src == "ibc" and $e.level == "warn"
          and (map(select(.event == "session_expired_relogin")) | length) == 1
          and $r.src == "healthcheck" and $r.level == "warn"
          and $x.data.cause == "session_expired" and $x.data.exit_code == "75"
          and $e.seq < $r.seq and $r.seq < $x.seq
          and (map(select(.event == "api_unresponsive")) | length) == 0'; then
    pass "H4: an expired session is ended by the watchdog (session_expired, session_expired_relogin, ibc_exited cause session_expired, exit 75)"
  else
    fail "H4 relogin" "exit=$(exit_code) running=$(docker inspect -f '{{.State.Running}}' ibgw-test 2>/dev/null) session_expired: $(event_lines session_expired) ibc_exited: $(event_lines ibc_exited)"
  fi
  if container_ended && [ "$(logs_volume_cat stub-jvm-starts | wc -l | tr -d ' ')" = "1" ]; then
    pass "H4: IBC's start script was ended first, so no Gateway started from the expired tokens"
  else
    fail "H4 relaunch" "the stand-in JVM started $(logs_volume_cat stub-jvm-starts | wc -l | tr -d ' ') times"
  fi
  local settings_files
  settings_files="$(docker cp ibgw-test:/home/ibgateway/Jts/settings - 2>/dev/null | tar -tf - 2>/dev/null | tr '\n' ' ')"
  if [[ "${settings_files}" == *"settings/stubsessiondir/"* && "${settings_files}" == *"settings/stubstopdir/"* ]] \
    && [[ "${settings_files}" != *"/autorestart"* ]]; then
    pass "H4: both autorestart files are gone (the one of the login and the one written while the Gateway stopped)"
  else
    fail "H4 autorestart" "settings: ${settings_files}"
  fi
  if logs_volume_cat state/restart-budget | grep -Eq '^v1 end [0-9]+ [0-9a-f]{16} session_expired$'; then
    pass "H4: the budget recorded the end as session_expired"
  else
    fail "H4 budget record" "$(logs_volume_cat state/restart-budget | tr '\n' '|')"
  fi
  if [ -z "$(docker logs ibgw-test 2>&1 | grep -v '^{' | head -3)" ]; then
    pass "H4: the container's output is JSON events only"
  else
    fail "H4 output" "non-JSON lines: $(docker logs ibgw-test 2>&1 | grep -v '^{' | head -3 | cut -c1-200)"
  fi

  # H4 cap: the same expiry at every start (Docker restarts it, on-failure); with the quick-failure
  # breaker off, RESTART_BUDGET_RELOGINS=2 allows two re-logins (the second and third starts) and
  # holds the fourth start, after the third expiry, for a person.
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
  run_container "${stub[@]}" -e STUB_MODE=session-expired -e RESTART_BUDGET=0 -e RESTART_BUDGET_RELOGINS=2 \
    "${fast[@]}" --restart on-failure:10
  if wait_for 200 events_match 'any(.event == "needs_human" and .data.reason == "relogin_budget_exhausted")'; then sleep 5; fi
  restarts="$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' ibgw-test 2>/dev/null)"
  if [ "${restarts}" = "true 3" ] \
    && events_match '(map(select(.event == "needs_human" and .data.reason == "relogin_budget_exhausted")) | .[0]) as $h
        | $h.level == "error" and $h.data.relogins == "3" and $h.data.budget == "2"
          and ($h.msg | startswith("re-login budget exhausted: IBKR expired the session 3 times within 24 h, more than the 2 re-logins RESTART_BUDGET_RELOGINS allows"))
          and ($h.msg | contains("screens/*-session_expired.xwd")) and ($h.msg | contains("at the Gateway'"'"'s dialog") | not)
          and (map(select(.event == "session_expired_relogin")) | length) == 3
          and (map(select(.event == "ibc_starting" and .boot_id == $h.boot_id)) | length) == 0'; then
    pass "H4: RESTART_BUDGET_RELOGINS=2 allows two re-logins within 24 h and holds the start after the third expiry (needs_human, reason relogin_budget_exhausted)"
  else
    fail "H4 cap" "running/restarts: ${restarts}; needs_human: $(event_lines needs_human)"
  fi
  # Review Y3: TWOFA_MAX_PROMPTS is unset here, so the first start runs without a prompt cap and
  # each re-login after an expiry begins with a cap of 3, until its first completed login (review
  # F1, classify.bats); the held start renders no configuration.
  if events_match '[.[] | select(.event == "config_rendered") | .data.twofa_max_prompts] == ["0", "3", "3"]'; then
    pass "H4: a re-login after an expired session begins with a second-factor prompt cap of 3 (config_rendered twofa_max_prompts 0, 3, 3)"
  else
    fail "H4 prompt cap" "config_rendered: $(event_lines config_rendered)"
  fi

  # LIVENESS_ACTION=none switches H4 off with H3: the event and phase login still tell the
  # operator, and the Gateway is left alone.
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
  run_container "${stub[@]}" -e STUB_MODE=session-expired -e LIVENESS_ACTION=none "${fast[@]}"
  if wait_for 30 events_match 'any(.event == "session_expired")'; then sleep 5; fi
  if [ "$(docker inspect -f '{{.State.Running}}' ibgw-test 2>/dev/null)" = "true" ] \
    && in_container 'test "$(cat /var/log/ibgateway/state/phase)" = login' \
    && ! docker logs ibgw-test 2>&1 | quiet_grep '"event":"session_expired_relogin"'; then
    pass "H4: LIVENESS_ACTION=none leaves the expired Gateway running, in phase login"
  else
    fail "H4 none" "running=$(docker inspect -f '{{.State.Running}}' ibgw-test 2>/dev/null) phase=$(in_container 'cat /var/log/ibgateway/state/phase' 2>/dev/null)"
  fi

  # Review Y5: markers an earlier start left in /run/brokersre (no tmpfs there, so they survive
  # `docker restart`) neither end this start's Gateway nor explain its end. A stale
  # expired-session marker and a stale relogin trip are put into the created container; then it
  # starts, IBC logs in, and ends on its own two seconds later: an end of cause ibc (H1), not
  # session_expired, and no re-login trip.
  local stale_dir
  docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
  create_container "${stub[@]}" -e STUB_MODE=exit-after-login "${fast[@]}"
  stale_dir="$(mktemp -d)"
  printf '1000000\n' >"${stale_dir}/session-expired"
  printf '1000000\n' >"${stale_dir}/relogin-tripped"
  tar -C "${stale_dir}" -cf - session-expired relogin-tripped | docker cp - ibgw-test:/run/brokersre
  rm -rf "${stale_dir}"
  if docker cp ibgw-test:/run/brokersre - 2>/dev/null | tar -tf - 2>/dev/null | grep -c -E '^brokersre/(session-expired|relogin-tripped)$' | quiet_grep -x 2; then
    docker start ibgw-test >/dev/null
    if wait_for 90 container_ended && [ "$(exit_code)" = "75" ] \
      && events_match '(map(.event == "login_completed") | index(true)) as $l
          | (map(.event == "ibc_exited") | index(true)) as $x
          | $l != null and $x != null and $l < $x
            and .[$x].data.cause == "ibc" and .[$x].data.phase == "logged-in"
            and (map(select(.event == "session_expired_relogin" or .event == "api_unresponsive")) | length) == 0' \
      && [ "$(logs_volume_cat state/restart-budget | grep -Ec '^v1 end [0-9]+ [0-9a-f]{16} ibc$')" = "1" ] \
      && ! logs_volume_cat state/restart-budget | quiet_grep -E ' session_expired$'; then
      pass "Y5: stale markers of an earlier start neither end the new login nor explain its end (cause ibc, no re-login trip)"
    else
      fail "Y5 stale markers" "exit=$(exit_code) ibc_exited: $(event_lines ibc_exited) session_expired_relogin: $(event_lines session_expired_relogin) record: $(logs_volume_cat state/restart-budget | tr '\n' '|')"
    fi
  else
    fail "Y5 setup" "the stale markers are not in the created container"
  fi

  # L33: a preflight that fails at every start counts against the budget and, once it is
  # exhausted, holds instead of exiting into the restart policy. The held start's one child (the
  # sampler) must not inherit the credentials, which file_env exported before the preflight.
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
  run_container "${stub[@]}" -e AUTO_RESTART_TIME='9:30 PM' -e RESTART_BUDGET=2 --restart on-failure:10
  if wait_for 120 events_match 'any(.event == "needs_human" and .data.reason == "restart_budget_exhausted")'; then sleep 5; fi
  restarts="$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' ibgw-test 2>/dev/null)"
  if [ "${restarts}" = "true 2" ] \
    && events_match '(map(select(.event == "doctor_failed")) | length) == 3 and (map(select(.event == "ibc_starting")) | length) == 0' \
    && [ "$(logs_volume_cat state/restart-budget | grep -Ec '^v1 end [0-9]+ [0-9a-f]{16} preflight$')" = "2" ]; then
    pass "L33: a preflight that always fails is held after RESTART_BUDGET starts (two preflight ends recorded, no IBC)"
  else
    fail "L33 hold" "running/restarts: ${restarts}; doctor_failed: $(event_lines doctor_failed | wc -l); record: $(logs_volume_cat state/restart-budget | tr '\n' '|')"
  fi
  if in_container 'p=$(pgrep -f sampler.sh | head -1); [ -n "${p}" ] && ! tr "\0" "\n" <"/proc/${p}/environ" | grep -Eq "^(TWS_USERID|TWS_PASSWORD|VNC_SERVER_PASSWORD)="'; then
    pass "L33: the held start's sampler has no credential in its environment"
  else
    fail "L33 secrecy" "the sampler is missing or holds a credential variable"
  fi
  docker rm -f ibgw-test >/dev/null 2>&1 || true
  docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
}

# finish: print the verdict and exit 0 when no test failed, 1 otherwise.
finish() {
  echo
  if [ "${failures}" -eq 0 ]; then
    echo "ALL CONTAINER TESTS PASSED"
    exit 0
  fi
  echo "${failures} container test(s) FAILED"
  exit 1
}

if [ "${only}" = ibc-smoke ]; then
  ibc_smoke
  finish
fi
if [ "${only}" = self-healing ]; then
  self_healing
  finish
fi

echo "== structure =="
if [ "$(docker run --rm --entrypoint id "${IMAGE}" -u)" = "1000" ]; then pass "runs as uid 1000"; else fail "uid" "not 1000"; fi
if docker run --rm --entrypoint bash "${IMAGE}" -c 'command -v sudo' >/dev/null 2>&1; then fail "no sudo" "sudo present"; else pass "no sudo binary"; fi
if docker run --rm --entrypoint bash "${IMAGE}" -c 'command -v telnet || command -v ssh' >/dev/null 2>&1; then fail "no telnet/ssh" "present"; else pass "no telnet or ssh client"; fi
if docker run --rm --entrypoint test "${IMAGE}" -x /usr/bin/tini; then pass "tini present"; else fail "tini" "missing"; fi
if docker run --rm --entrypoint test "${IMAGE}" -f /usr/share/doc/ibc/LICENSE.txt; then pass "IBC GPL licence text shipped"; else fail "ibc licence" "missing"; fi
if docker run --rm --entrypoint bash "${IMAGE}" -c 'test -x "/home/ibgateway/Jts/ibgateway/${IB_GATEWAY_VERSION}/ibgateway" && test -f /opt/ibc/IBC.jar'; then pass "Gateway and IBC installed"; else fail "install" "gateway launcher or IBC.jar missing"; fi
labels=$(docker inspect "${IMAGE}" --format '{{index .Config.Labels "org.opencontainers.image.licenses"}} {{index .Config.Labels "com.rocketedge.brokersre.ibc.version"}}')
if [[ "${labels}" == MIT\ 3.* ]]; then pass "OCI labels present (${labels})"; else fail "labels" "${labels}"; fi
# The build's provenance (ADR 0018): the Gateway version, IBKR's build stamp it was checked
# against (the one the installed Gateway carries), the installer's SHA-256, and whether the
# project qualified that build.
build_labels="$(docker inspect "${IMAGE}" --format '{{index .Config.Labels "com.rocketedge.brokersre.ibkr.version"}}|{{index .Config.Labels "com.rocketedge.brokersre.ibkr.build_stamp"}}|{{index .Config.Labels "com.rocketedge.brokersre.installer.sha256"}}|{{index .Config.Labels "com.rocketedge.brokersre.qualified"}}')"
IFS='|' read -r label_version label_stamp label_sha label_qualified <<<"${build_labels}"
installed="$(docker run --rm --entrypoint bash "${IMAGE}" -c 'printf "%s|" "${IB_GATEWAY_VERSION}"; sed -n "s/.*applicationVersion=\"\([^\"]*\)\".*/\1/p" "/home/ibgateway/Jts/ibgateway/${IB_GATEWAY_VERSION}/.install4j/i4jparams.conf" | head -n 1')"
if [ "${label_version}" = "${installed%%|*}" ] && [ -n "${label_stamp}" ] && [ "${label_stamp}" = "${installed#*|}" ] \
  && [[ "${label_sha}" =~ ^[0-9a-f]{64}$ ]] && [[ "${label_qualified}" =~ ^(yes|no)$ ]]; then
  pass "build labels: version ${label_version}, stamp ${label_stamp} as installed, installer SHA-256, qualified=${label_qualified}"
else
  fail "build labels" "labels '${build_labels}', installed '${installed}'"
fi
# Where the installer's bytes came from: ibkr (IBKR's channel URL, now or for the cached copy),
# installer (a file the user gave with --installer) or override (a test server).
label_source="$(docker inspect "${IMAGE}" --format '{{index .Config.Labels "com.rocketedge.brokersre.installer.source"}}')"
if [[ "${label_source}" =~ ^(ibkr|installer|override)$ ]]; then
  pass "installer source label: ${label_source}"
else
  fail "installer source label" "com.rocketedge.brokersre.installer.source is '${label_source}'"
fi
# The OCI labels of this build, not of the Ubuntu base image: a created time in UTC, to the
# second (scripts/build-image.sh writes the commit's time or IBKR's build time of the
# installer, bake-env.sh the build time; Ubuntu's own has fractions and +00:00), from which
# commit (unknown outside a git work tree), and where its recipe is (the README's build
# section; the package page it named before is gone).
oci_labels="$(docker inspect "${IMAGE}" --format '{{index .Config.Labels "org.opencontainers.image.created"}}|{{index .Config.Labels "org.opencontainers.image.revision"}}|{{index .Config.Labels "org.opencontainers.image.url"}}')"
IFS='|' read -r label_created label_revision label_url <<<"${oci_labels}"
if [[ "${label_created}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
  && [[ "${label_revision}" =~ ^([0-9a-f]{40}|unknown)$ ]] \
  && [ "${label_url}" = "https://github.com/RocketEdge/brokersre-ib-gateway#build-the-image" ]; then
  pass "OCI labels of this build: created ${label_created}, revision ${label_revision}, url to the recipe"
else
  fail "OCI build labels" "created '${label_created}', revision '${label_revision}', url '${label_url}'"
fi
# What the image takes from rootfs/ has the same owner and mode from every build host: a
# Windows build context arrives with 0755 on every file, a WSL checkout under /mnt/c reports
# 0777 (drvfs), and a template the gateway reads must never be writable by anyone but root.
# Directories and scripts 0755, every other file 0644, all root:root.
rootfs_modes="$(docker run --rm --entrypoint bash "${IMAGE}" -c 'stat -c "%a %U:%G %n" /etc /etc/brokersre /etc/brokersre/* /usr /usr/local /usr/local/bin /usr/local/lib /usr/local/lib/brokersre /usr/local/bin/*.sh /usr/local/lib/brokersre/*.sh' 2>&1)"
rootfs_bad="$(printf '%s\n' "${rootfs_modes}" | awk '
  NF < 3 { print; next }
  $3 ~ /\.sh$/ { if ($1 != "755" || $2 != "root:root") print; next }
  $3 ~ /^\/etc\/brokersre\/./ { if ($1 != "644" || $2 != "root:root") print; next }
  { if ($1 != "755" || $2 != "root:root") print }')"
if [ "$(printf '%s\n' "${rootfs_modes}" | grep -c .)" -ge 12 ] && [ -z "${rootfs_bad}" ]; then
  pass "files from rootfs/ have fixed modes: directories and scripts 0755, templates and tables 0644, owned by root"
else
  fail "rootfs modes" "$(printf '%s' "${rootfs_bad}" | tr '\n' ';' | cut -c1-300)"
fi

echo "== render + relay without IBC (IBC_LAUNCH=no) =="
run_container -e IBC_LAUNCH=no -e SAMPLE_INTERVAL_S=2
if wait_for 30 port_open 4004; then pass "socat relay listening on 4004"; else
  fail "relay" "4004 not listening"
  docker logs ibgw-test | tail -20
fi
if in_container 'test "$(stat -c %a /run/brokersre/config.ini)" = 600 && grep -q "^IbLoginId=dummyuser$" /run/brokersre/config.ini'; then pass "config.ini rendered with mode 0600"; else fail "config" "not rendered or wrong mode"; fi
if in_container 'tr "\0" "\n" < /proc/1/environ | grep -q "TWS_PASSWORD="'; then fail "env hygiene" "TWS_PASSWORD present in PID 1 environment"; else pass "no credential in PID 1 environment"; fi
if in_container 'pgrep -x Xvfb >/dev/null && test -S /tmp/.X11-unix/X1'; then pass "Xvfb up with socket"; else fail "xvfb" "not running"; fi
if in_container 'test "$(cat /var/log/ibgateway/state/phase)" = test-mode'; then pass "phase file written to the shared log volume"; else fail "phase" "unexpected: $(in_container 'cat /var/log/ibgateway/state/phase' 2>/dev/null)"; fi
if in_container 'test -f /var/log/ibgateway/jts/.keep || true; TRADING_MODE=paper IBC_LAUNCH=no /usr/local/lib/brokersre/healthcheck.sh'; then pass "healthcheck healthy in test mode"; else fail "healthcheck" "unhealthy in test mode"; fi
# The image ships jq; the host may not (Windows), so validate with the image's jq. Slurp mode
# makes any non-JSON line a parse error and `all(...)` checks the five contract keys.
if docker logs ibgw-test 2>&1 | docker run --rm -i --entrypoint jq "${IMAGE}" -es 'all(has("ts") and has("src") and has("level") and has("event") and has("msg"))' >/dev/null 2>&1; then
  pass "every stdout line is a log-contract JSON event"
else
  fail "log contract" "non-JSON or incomplete lines on stdout"
  docker logs ibgw-test 2>&1 | head -20
fi
if in_container 'grep -rq "dummypassword-not-real" /var/log/ibgateway'; then fail "log leak" "password found under the log volume"; else pass "password absent from the log volume"; fi
# Log contract v2: the events file on the volume holds exactly the lines of the container's
# stdout, each with this start's boot id and a gap-free sequence number.
if [ "$(docker logs ibgw-test 2>&1)" = "$(in_container 'cat /var/log/ibgateway/events/events.jsonl')" ]; then
  pass "events/events.jsonl on the volume is identical to the container's stdout"
else
  fail "events file" "differs from stdout"
fi
if in_container 'b=$(cat /var/log/ibgateway/state/boot_id); [[ "${b}" =~ ^[0-9a-f]{16}$ ]] && jq -es --arg b "${b}" "all(.boot_id == \$b) and ([.[].seq] == [range(1; length + 1)])" /var/log/ibgateway/events/events.jsonl >/dev/null'; then
  pass "every event carries the boot id and the sequence 1..n without a gap"
else
  fail "boot id / seq" "missing boot id or a gap in seq"
fi
# The resource sampler reads this container's own cgroup and /proc (no Docker socket): a real
# kernel must give it plausible numbers, and the sample carries this start's boot id.
if wait_for 20 in_container 'b=$(cat /var/log/ibgateway/state/boot_id); tail -1 /var/log/ibgateway/metrics/metrics.jsonl | jq -e --arg b "${b}" ".src == \"metrics\" and .boot_id == \$b and .seq >= 1 and .phase == \"test-mode\" and .mem_working_set_bytes > 0 and .pids > 0" >/dev/null'; then
  pass "metrics/metrics.jsonl has a sample with real memory and process numbers"
else
  fail "sampler" "no valid sample: $(in_container 'tail -1 /var/log/ibgateway/metrics/metrics.jsonl 2>/dev/null | cut -c1-200')"
fi
if in_container 'p=$(pgrep -f "[s]ampler.sh" | head -1); test -n "${p}" && ! tr "\0" "\n" <"/proc/${p}/environ" | grep -q -e "^TWS_PASSWORD=" -e "^TWS_USERID="'; then
  pass "the sampler runs without any credential in its environment"
else
  fail "sampler environment" "sampler not running or a credential is in its environment"
fi
# Screenshots are opt-in: by default Xvfb keeps no framebuffer file and nothing can be saved.
if in_container 'test ! -e /run/brokersre/xvfb && ! /usr/local/lib/brokersre/screenshot.sh >/dev/null 2>&1 && test ! -e /var/log/ibgateway/screens'; then
  pass "screenshots are off by default: no framebuffer file, nothing saved"
else
  fail "screenshots default" "a framebuffer file or a screenshot exists without SCREENSHOTS=yes"
fi

echo "== screenshots (SCREENSHOTS=yes, the image's real Xvfb) =="
# The image has no screenshot tool: Xvfb keeps its framebuffer in a file and a screenshot is a
# copy of it. This proves it with the real Xvfb of the image, without IBC.
run_container -e IBC_LAUNCH=no -e SCREENSHOTS=yes
wait_for 30 port_open 4004 || true
if in_container 'test -s /run/brokersre/xvfb/Xvfb_screen0 && test "$(stat -c %a /run/brokersre/xvfb)" = 700'; then
  pass "Xvfb keeps its framebuffer in a private directory on the run tmpfs"
else
  fail "framebuffer" "no framebuffer file under /run/brokersre/xvfb"
  docker logs ibgw-test 2>&1 | tail -5
fi
if in_container '/usr/local/lib/brokersre/screenshot.sh container_test >/dev/null'; then pass "screenshot.sh takes a screenshot on request"; else fail "screenshot" "screenshot.sh failed"; fi
# An XWD file starts with its header size and the format version 7, both big-endian 32-bit;
# a 1024x768 screen at 16 bits per pixel is about 1.5 MB.
if in_container 'f="$(ls /var/log/ibgateway/screens/*-container_test.xwd | head -1)"; test "$(od -A n -t x1 -j 4 -N 4 "$f" | tr -d " ")" = 00000007 && test "$(stat -c %s "$f")" -gt 1000000 && test "$(stat -c %a "$f")" = 600'; then
  pass "the screenshot is an XWD image of the whole screen, readable by its owner only"
else
  fail "screenshot file" "$(in_container 'ls -la /var/log/ibgateway/screens 2>&1 | tail -3')"
fi
if in_container 'jq -e -s "map(select(.event == \"screenshot_saved\")) | length == 1 and (.[0].data.reason == \"container_test\") and (.[0].data.file | startswith(\"screens/\"))" /var/log/ibgateway/events/events.jsonl >/dev/null'; then
  pass "the screenshot is announced on the events file (screenshot_saved)"
else
  fail "screenshot event" "no screenshot_saved event"
fi

echo "== preflight (doctor) =="
# `doctor` as a command: the entrypoint runs it instead of the gateway and passes its exit code.
doctor_run() { # extra-docker-args... ; prints stdout, returns doctor's exit code
  docker run --rm -v "${host_secrets}:/run/secrets:ro" -e TWS_USERID_FILE=/run/secrets/ib-username \
    -e TWS_PASSWORD_FILE=/run/secrets/ib-password -e TRADING_MODE=paper "$@" "${IMAGE}" doctor --json 2>/dev/null
}
doctor_json="$(doctor_run -e AUTO_RESTART_TIME='11:45 PM' -e TIME_ZONE=America/New_York)"
doctor_rc=$?
if [ "${doctor_rc}" -eq 0 ] && printf '%s' "${doctor_json}" | docker run --rm -i --entrypoint jq "${IMAGE}" -e '.schema == "brokersre.doctor.v1" and (.result == "pass" or .result == "warn") and (.checks | length >= 10) and (.checks | all(has("name") and has("status") and has("detail") and has("fix")))' >/dev/null 2>&1; then
  pass "doctor: a sound configuration passes and prints one valid JSON document"
else
  fail "doctor ok" "exit ${doctor_rc}: $(printf '%s' "${doctor_json}" | head -c 300)"
fi
doctor_json="$(doctor_run -e AUTO_RESTART_TIME='9:30 PM')"
doctor_rc=$?
if [ "${doctor_rc}" -eq 1 ] && printf '%s' "${doctor_json}" | docker run --rm -i --entrypoint jq "${IMAGE}" -e '.result == "fail" and ([.checks[] | select(.name == "auto_restart_time" and .status == "fail")] | length == 1)' >/dev/null 2>&1; then
  pass "doctor: a restart time IBC would not apply fails the preflight (exit 1) and names the check"
else
  fail "doctor restart time" "exit ${doctor_rc}: $(printf '%s' "${doctor_json}" | head -c 300)"
fi
if printf '%s' "${doctor_json}" | quiet_grep -e 'dummyuser' -e 'dummypassword-not-real'; then fail "doctor leak" "a credential appears in doctor's output"; else pass "doctor: no credential in its output"; fi
# At container start a failed preflight stops everything before IBC, with an event that names
# the problem; a wrong restart time must not lead to a login that then runs without restarts.
run_container -e AUTO_RESTART_TIME='9:30 PM'
if wait_for 30 bash -c '! docker inspect -f "{{.State.Running}}" ibgw-test 2>/dev/null | grep -q true' \
  && [ "$(docker inspect -f '{{.State.ExitCode}}' ibgw-test)" = "1" ] \
  && docker logs ibgw-test 2>&1 | quiet_grep '"event":"doctor_failed"' \
  && ! docker logs ibgw-test 2>&1 | quiet_grep '"event":"ibc_starting"'; then
  pass "a failed preflight stops the container before IBC starts (doctor_failed, exit 1)"
else
  fail "preflight stop" "exit=$(docker inspect -f '{{.State.ExitCode}}' ibgw-test 2>/dev/null) logs: $(docker logs ibgw-test 2>&1 | tail -3 | cut -c1-300)"
fi
run_container -e IBC_LAUNCH=no -e AUTO_RESTART_TIME='9:30 PM' -e DOCTOR_STRICT=no -e JAVA_HEAP_SIZE=1024
if wait_for 30 port_open 4004 \
  && docker logs ibgw-test 2>&1 | grep '"event":"doctor_failed"' | quiet_grep '"level":"warn"' \
  && docker logs ibgw-test 2>&1 | grep '"event":"config_deprecated"' | quiet_grep 'JAVA_HEAP_SIZE'; then
  pass "DOCTOR_STRICT=no starts anyway; an ignored gnzsnz variable is reported by name (config_deprecated)"
else
  fail "preflight non-strict" "$(docker logs ibgw-test 2>&1 | tail -4 | cut -c1-300)"
fi

# A defect of the preflight itself must never stop a gateway. A stand-in doctor that ends with
# status 1 but leaves no verdict (as an aborted script would) is mounted over the real one: the
# container must start anyway and say that the preflight ended abnormally.
fake_doctor="$(mktemp -d)"
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' >"${fake_doctor}/doctor.sh"
chmod 0755 "${fake_doctor}" "${fake_doctor}/doctor.sh"
host_fake_doctor="${fake_doctor}"
if command -v cygpath >/dev/null 2>&1; then host_fake_doctor="$(cygpath -m "${fake_doctor}")"; fi
run_container -e IBC_LAUNCH=no -v "${host_fake_doctor}/doctor.sh:/usr/local/lib/brokersre/doctor.sh:ro"
if wait_for 30 port_open 4004 \
  && docker logs ibgw-test 2>&1 | grep '"event":"doctor_warning"' | quiet_grep 'ended abnormally (exit status 1)'; then
  pass "a preflight that aborts (status 1, no verdict) does not stop the start; it is reported"
else
  fail "preflight abort" "exit=$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' ibgw-test 2>/dev/null) logs: $(docker logs ibgw-test 2>&1 | tail -3 | cut -c1-300)"
fi
docker rm -f ibgw-test >/dev/null 2>&1 || true
rm -rf "${fake_doctor}"
# The real preflight leaves its verdict where the entrypoint looks for it.
run_container -e IBC_LAUNCH=no -e AUTO_RESTART_TIME='11:45 PM'
if wait_for 30 port_open 4004 && in_container 'v=$(cat /run/brokersre/doctor.result); test "${v}" = pass || test "${v}" = warn'; then
  pass "the preflight's verdict file holds pass or warn after a start that went ahead"
else
  fail "verdict file" "$(in_container 'cat /run/brokersre/doctor.result' 2>&1 | head -c 200)"
fi

echo "== read-only root filesystem =="
# A tmpfs is root-owned 0755 unless the mount says otherwise, and the gateway runs as uid 1000;
# the reference compose passes uid=1000,gid=1000 on every tmpfs and the harness does the same.
run_container -e IBC_LAUNCH=no --read-only --tmpfs /tmp --tmpfs /run/brokersre:uid=1000,gid=1000,mode=0750 --tmpfs /home/ibgateway/Jts/settings:uid=1000,gid=1000,mode=0750 -v ibgw-test-logs:/var/log/ibgateway
if wait_for 30 port_open 4004; then pass "starts read-only with uid-1000 tmpfs for /tmp, /run/brokersre and the settings dir"; else
  fail "read-only" "relay never listened"
  docker logs ibgw-test | tail -20
fi
docker rm -f ibgw-test >/dev/null 2>&1 || true
docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
# Negative: a root-owned tmpfs must fail fast with a structured event, never a bare mkdir error.
run_container -e IBC_LAUNCH=no --read-only --tmpfs /tmp --tmpfs /run/brokersre -v ibgw-test-logs:/var/log/ibgateway
if wait_for 30 bash -c '! docker inspect -f "{{.State.Running}}" ibgw-test 2>/dev/null | grep -q true' \
  && [ "$(docker inspect -f '{{.State.ExitCode}}' ibgw-test)" != "0" ] \
  && docker logs ibgw-test 2>&1 | quiet_grep '"event":"dirs_not_writable"'; then
  pass "root-owned tmpfs fails fast with a structured dirs_not_writable event"
else
  fail "read-only negative" "exit=$(docker inspect -f '{{.State.ExitCode}}' ibgw-test 2>/dev/null) logs: $(docker logs ibgw-test 2>&1 | tail -3)"
fi
docker rm -f ibgw-test >/dev/null 2>&1 || true
docker volume rm ibgw-test-logs >/dev/null 2>&1 || true

echo "== break-glass console (real x11vnc: view-only, session events, no password anywhere) =="
# The image ships x11vnc but no VNC client, so tests/container/vnc-client.sh speaks RFB 3.8 with
# VNC authentication in bash; it runs inside the container, where the console listens on
# loopback. Nothing here is automated in the product: the test plays the person.
vnc_client() { docker exec -i ibgw-test bash -s -- "$@" <"$(dirname "$0")/vnc-client.sh"; }
vnc_event_count() { docker logs ibgw-test 2>&1 | grep -c "\"event\":\"$1\""; }
vnc_event_count_is() { [ "$(vnc_event_count "$1")" = "$2" ]; }
vnc_events_match() { docker logs ibgw-test 2>&1 | docker run --rm -i --entrypoint jq "${IMAGE}" -es "$1" >/dev/null 2>&1; }
# vnc_pointer: print x11vnc's answer to "where is the X pointer" (`...pointer_pos:X,Y`). The
# console's own x11vnc takes no remote-control queries (-noremote), so a second, throwaway
# x11vnc of the test (view-only, loopback, port 5999) answers; it is started once per container.
vnc_pointer() {
  if ! in_container 'test -e /tmp/pointer-helper'; then
    docker exec -d ibgw-test x11vnc -display :1 -rfbport 5999 -localhost -nopw -viewonly -quiet
    in_container 'touch /tmp/pointer-helper'
    sleep 2
  fi
  in_container 'x11vnc -display :1 -Q pointer_pos 2>/dev/null'
}
run_container -e IBC_LAUNCH=no -e VNC_SERVER_PASSWORD_FILE=/run/secrets/vnc-password
if wait_for 30 port_open 5900 \
  && in_container 'tr "\0" "\n" <"/proc/$(pgrep -x x11vnc | head -1)/cmdline" >/tmp/x11vnc.args; grep -qx -e -viewonly /tmp/x11vnc.args && grep -qx -e -localhost /tmp/x11vnc.args && grep -qx -e -noremote /tmp/x11vnc.args' \
  && vnc_events_match 'map(select(.event == "vnc_enabled")) | length == 1 and .[0].level == "warn" and .[0].data.view_only == "yes"'; then
  pass "console: x11vnc listens on 5900, view-only by default and without remote control, and vnc_enabled says so"
else
  fail "console start" "$(docker logs ibgw-test 2>&1 | tail -3 | cut -c1-300)"
fi
if in_container 'read -r _ _ _ addr _ < <(ip -4 -o addr show scope global); addr="${addr%/*}"; test -n "${addr}" && ! timeout 2 bash -c "exec 3<>/dev/tcp/${addr}/5900" 2>/dev/null'; then
  pass "console: 5900 is closed on the container's network address (loopback only)"
else
  fail "console loopback" "5900 answers on the container's network address"
fi
# x11vnc lets any process on the display switch view-only off through its remote-control
# channel (measured with 0.9.17: `-R noviewonly`), which would also make the events wrong.
# The console runs with that channel off; the attempt below must change nothing. It is made
# before the test's own pointer helper exists, because that helper does listen on the channel.
in_container 'timeout 10 x11vnc -display :1 -R noviewonly >/dev/null 2>&1; true'
sleep 1
vnc_out="$(vnc_client --password-file /run/secrets/vnc-password --move 123 77 --hold 1 2>&1)"
vnc_rc=$?
if [ "${vnc_rc}" -eq 0 ] && wait_for 15 vnc_event_count_is vnc_client_disconnected 1 \
  && vnc_events_match 'map(select(.event == "vnc_client_connected")) as $c | map(select(.event == "vnc_client_disconnected")) as $d
      | ($c | length) == 1 and ($d | length) == 1
        and $c[0].src == "vnc" and $c[0].level == "warn" and $c[0].data.client_ip == "127.0.0.1" and $c[0].data.view_only == "yes"
        and $d[0].src == "vnc" and $d[0].level == "info" and ($d[0].data.session_s | test("^[0-9]+$"))
        and ($c[0].data.client_id | test("^0x[0-9a-f]+$")) and $c[0].data.client_id == $d[0].data.client_id'; then
  pass "console: a person who connects and leaves is two events (vnc_client_connected, vnc_client_disconnected)"
else
  fail "console session events" "client exit ${vnc_rc} (${vnc_out}); logs: $(docker logs ibgw-test 2>&1 | tail -3 | cut -c1-400)"
fi
vnc_pointer_now="$(vnc_pointer)"
if [[ "${vnc_pointer_now}" == *pointer_pos:* ]] && [[ "${vnc_pointer_now}" != *pointer_pos:123,77 ]]; then
  pass "console: view-only discards input, also after an attempt to lift it by remote control (pointer stayed at ${vnc_pointer_now#*pointer_pos:})"
else
  fail "console view-only" "pointer query says '${vnc_pointer_now}'"
fi
vnc_out="$(vnc_client --password-file /run/secrets/vnc-wrong-password --hold 0 2>&1)"
vnc_rc=$?
sleep 2
if [ "${vnc_rc}" -eq 3 ] && vnc_event_count_is vnc_client_connected 1 && vnc_event_count_is vnc_client_disconnected 1; then
  pass "console: a wrong password gets nobody in and is no session event"
else
  fail "console wrong password" "client exit ${vnc_rc} (${vnc_out}); connected events: $(vnc_event_count vnc_client_connected)"
fi
# The password: not in any argument list, not in the environment of PID 1 or x11vnc (which
# does not even keep the path of the secret file), not on disk any more, not in an event. The
# value is read inside the container, so it is not in this command either.
if in_container 'p="$(cat /run/secrets/vnc-password)"; x="$(pgrep -x x11vnc | head -1)"; test -n "${p}" && test -n "${x}" || exit 1
    for f in /proc/[0-9]*/cmdline; do if tr "\0" " " <"${f}" 2>/dev/null | grep -qF -- "${p}"; then exit 1; fi; done
    if tr "\0" "\n" </proc/1/environ | grep -q -e "^VNC_SERVER_PASSWORD=" -e "${p}"; then exit 1; fi
    if tr "\0" "\n" <"/proc/${x}/environ" | grep -q -e "^VNC_SERVER_PASSWORD" -e "${p}"; then exit 1; fi
    test ! -e /run/brokersre/vncpasswd && ! grep -rqF -- "${p}" /var/log/ibgateway /run/brokersre' \
  && ! docker logs ibgw-test 2>&1 | quiet_grep -F -- "$(cat "${secrets_dir}/vnc-password")"; then
  pass "console: the VNC password is in no argument list, environment, file or event"
else
  fail "console password hygiene" "the VNC password, its variable or its file is still visible"
fi
if docker logs ibgw-test 2>&1 | docker run --rm -i --entrypoint jq "${IMAGE}" -es 'all(has("ts") and has("src") and has("level") and has("event") and has("msg"))' >/dev/null 2>&1 \
  && [ "$(docker logs ibgw-test 2>&1)" = "$(in_container 'cat /var/log/ibgateway/events/events.jsonl')" ] \
  && in_container 'jq -es "[.[].seq] == [range(1; length + 1)]" /var/log/ibgateway/events/events.jsonl >/dev/null'; then
  pass "console: session events are on stdout and in events.jsonl alike, gap-free; x11vnc's own output is not"
else
  fail "console log contract" "stdout and events.jsonl differ, a non-event line, or a gap in seq"
fi
# VNC_VIEW_ONLY=no is the deliberate switch: the same pointer event now moves the pointer, which
# also proves that the view-only check above measures something.
run_container -e IBC_LAUNCH=no -e VNC_SERVER_PASSWORD_FILE=/run/secrets/vnc-password -e VNC_VIEW_ONLY=no
if wait_for 30 port_open 5900 && vnc_client --password-file /run/secrets/vnc-password --move 123 77 --hold 1 >/dev/null 2>&1 \
  && [[ "$(vnc_pointer)" == *pointer_pos:123,77 ]] \
  && in_container '! tr "\0" "\n" <"/proc/$(pgrep -x x11vnc | head -1)/cmdline" | grep -qx -e -viewonly' \
  && wait_for 15 vnc_events_match 'map(select(.event == "vnc_client_connected")) | length == 1 and .[0].data.view_only == "no"'; then
  pass "console: VNC_VIEW_ONLY=no lets the person's input through, and the event says input was allowed"
else
  fail "console input" "pointer: $(vnc_pointer); logs: $(docker logs ibgw-test 2>&1 | tail -2 | cut -c1-300)"
fi
# --network none: should this check ever fail, IBC would start, and no test may reach IBKR.
run_container --network none -e VNC_SERVER_PASSWORD_FILE=/run/secrets/vnc-password -e VNC_VIEW_ONLY=true
if wait_for 30 bash -c '! docker inspect -f "{{.State.Running}}" ibgw-test 2>/dev/null | grep -q true' \
  && [ "$(docker inspect -f '{{.State.ExitCode}}' ibgw-test)" = "1" ] \
  && docker logs ibgw-test 2>&1 | grep '"event":"config_invalid"' | quiet_grep 'VNC_VIEW_ONLY must be yes or no' \
  && ! docker logs ibgw-test 2>&1 | quiet_grep -e '"event":"ibc_starting"' -e '"event":"vnc_enabled"'; then
  pass "console: any other VNC_VIEW_ONLY stops the start before IBC (config_invalid, exit 1)"
else
  fail "console bad setting" "exit=$(docker inspect -f '{{.State.ExitCode}}' ibgw-test 2>/dev/null) logs: $(docker logs ibgw-test 2>&1 | tail -3 | cut -c1-300)"
fi

ibc_smoke

echo "== rejected-login latch (offline, --network none) =="
# After IBKR has rejected the credentials, a later start with the same secret files must not
# send them again: a restart policy or a reboot would repeat the login until IBKR locks the
# account. The record of a rejection is written here by hand, for exactly the secret files of
# this suite, as the classifier writes it; then the image is started as usual (IBC enabled).
latch_env=(-e TWS_USERID_FILE=/run/secrets/ib-username -e TWS_PASSWORD_FILE=/run/secrets/ib-password)
docker volume rm ibgw-test-logs >/dev/null 2>&1 || true
fingerprint="$(docker run --rm -v "${host_secrets}:/run/secrets:ro" "${latch_env[@]}" --entrypoint bash "${IMAGE}" \
  -c 'source /usr/local/lib/brokersre/log.sh; source /usr/local/lib/brokersre/login-latch.sh; credential_fingerprint' 2>/dev/null || true)"
if [[ "${fingerprint}" =~ ^files:[0-9a-f]{16}$ ]]; then pass "the image computes a fingerprint for the mounted secret files"; else fail "latch fingerprint" "got '${fingerprint}'"; fi
docker run --rm -v ibgw-test-logs:/var/log/ibgateway --entrypoint bash "${IMAGE}" \
  -c "mkdir -p /var/log/ibgateway/state && printf 'v1 %s 2026-11-11T23:23:04.155Z\n' '${fingerprint}' >/var/log/ibgateway/state/login-rejected" || true
run_container --network none -e SAMPLE_INTERVAL_S=2 -v ibgw-test-logs:/var/log/ibgateway
if wait_for 30 bash -c 'docker logs ibgw-test 2>&1 | grep -q "\"event\":\"login_rejected_latched\""'; then
  pass "a recorded rejection for unchanged secret files is announced (login_rejected_latched)"
else
  fail "latch event" "no login_rejected_latched event"
  docker logs ibgw-test 2>&1 | tail -5
fi
if in_container 'test "$(cat /var/log/ibgateway/state/phase)" = needs-human'; then pass "latched start: phase needs-human"; else fail "latch phase" "phase is $(in_container 'cat /var/log/ibgateway/state/phase' 2>/dev/null)"; fi
# Give IBC the time it would need to appear if the latch had not held, then look for it.
sleep 10
if in_container 'pgrep -x java >/dev/null'; then fail "latch holds" "a Java process runs: a login was attempted"; else pass "latched start: no IBC, no Gateway, no login"; fi
if docker logs ibgw-test 2>&1 | quiet_grep '"event":"ibc_starting"'; then fail "latch holds" "ibc_starting was emitted"; else pass "latched start: IBC was never started"; fi
if [ "$(docker inspect -f '{{.State.Running}}' ibgw-test 2>/dev/null)" = "true" ]; then pass "latched start: the container stays up (no restart loop)"; else fail "latch hold" "the container exited"; fi
if in_container 'TRADING_MODE=paper /usr/local/lib/brokersre/healthcheck.sh >/dev/null 2>&1'; then fail "latch health" "reported healthy"; else pass "latched start: unhealthy"; fi
if in_container 'test -s /var/log/ibgateway/state/login-rejected'; then pass "latched start: the record is kept"; else fail "latch record" "the record was removed"; fi
if wait_for 20 in_container 'jq -e -s "length > 0 and (.[-1].phase == \"needs-human\")" /var/log/ibgateway/metrics/metrics.jsonl'; then pass "latched start: resource samples go on (a waiting gateway is not a silent one)"; else fail "latch samples" "no sample in phase needs-human"; fi
if docker logs ibgw-test 2>&1 | quiet_grep -e dummyuser -e dummypassword; then fail "latch secrecy" "a credential appears in the events"; else pass "latched start: no credential in the events"; fi
docker stop -t 30 ibgw-test >/dev/null 2>&1 &
stop_pid=$!
if wait_for 20 bash -c '! docker inspect -f "{{.State.Running}}" ibgw-test 2>/dev/null | grep -q true'; then pass "latched start: SIGTERM stops the container at once"; else fail "latch stop" "still running after 20 s"; fi
wait "${stop_pid}" 2>/dev/null || true
# The operator corrects the credentials: rewriting a secret file gives it a new modification
# time, which releases the latch, and the next start launches IBC again.
sleep 1
printf 'dummypassword-not-real' >"${secrets_dir}/ib-password"
chmod 0644 "${secrets_dir}/ib-password"
run_container --network none -v ibgw-test-logs:/var/log/ibgateway
if wait_for 30 bash -c 'docker logs ibgw-test 2>&1 | grep -q "\"event\":\"login_latch_cleared\""'; then pass "a rewritten secret file releases the latch (login_latch_cleared)"; else
  fail "latch release" "no login_latch_cleared event"
  docker logs ibgw-test 2>&1 | tail -5
fi
if wait_for "${SMOKE_TIMEOUT}" gateway_jvm_running; then pass "after the release IBC starts again"; else fail "latch release" "IBC did not start"; fi
if in_container 'test ! -e /var/log/ibgateway/state/login-rejected'; then pass "after the release the record is gone"; else fail "latch release" "the record is still there"; fi
docker rm -f ibgw-test >/dev/null 2>&1 || true
docker volume rm ibgw-test-logs >/dev/null 2>&1 || true

self_healing

echo "== reference compose (compose/docker-compose.example.yml) =="
# The example is what users copy, so it is tested as shipped: its hardening settings are
# asserted on the rendered configuration and the stack is started from it (without IBC).
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
compose_file="${repo_root}/compose/docker-compose.example.yml"
if command -v cygpath >/dev/null 2>&1; then compose_file="$(cygpath -m "${compose_file}")"; fi
compose_ref() { IBGW_IMAGE="${IMAGE}" IBGW_SECRETS_DIR="${host_secrets}" IBC_LAUNCH=no docker compose -p ibgw-ref-test -f "${compose_file}" "$@"; }
rendered="$(compose_ref config --format json 2>/dev/null)"
compose_has() { # description jq-filter
  if printf '%s' "${rendered}" | docker run --rm -i --entrypoint jq "${IMAGE}" -e ".services[\"ib-gateway\"] | $2" >/dev/null 2>&1; then pass "compose: $1"; else fail "compose" "$1"; fi
}
compose_has "read-only root filesystem" '.read_only == true'
compose_has "every capability dropped" '.cap_drop == ["ALL"]'
compose_has "no-new-privileges" '.security_opt | index("no-new-privileges:true") != null'
compose_has "stop_grace_period of at least 90 s (the entrypoint waits 60 s for IBC to log out)" '.stop_grace_period | test("^(1m30s|[2-9]m|1m[3-5][0-9]s)")'
compose_has "open-file limit raised to 65536" '.ulimits.nofile.soft == 65536 and .ulimits.nofile.hard == 65536'
compose_has "process limit set" '.pids_limit > 0'
compose_has "container log size capped" '.logging.options["max-size"] != null and .logging.options["max-file"] != null'
compose_has "API ports published on loopback by default" '[.ports[] | .host_ip] | all(. == "127.0.0.1")'
compose_ref down -v >/dev/null 2>&1 || true
if compose_ref up -d >/dev/null 2>&1 \
  && wait_for 60 bash -c "docker inspect -f '{{.State.Health.Status}}' ibgw-ref-test-ib-gateway-1 2>/dev/null | grep -qx healthy \
    || docker exec ibgw-ref-test-ib-gateway-1 bash -c 'TRADING_MODE=paper IBC_LAUNCH=no /usr/local/lib/brokersre/healthcheck.sh'"; then
  pass "compose: the example starts as shipped (hardened, test mode) and is healthy"
else
  fail "compose up" "$(compose_ref logs 2>&1 | tail -5)"
fi
s_start=${SECONDS}
compose_ref down -v >/dev/null 2>&1 || true
if [ $((SECONDS - s_start)) -lt 60 ]; then pass "compose: down completes inside the grace period"; else fail "compose down" "took $((SECONDS - s_start)) s"; fi

echo "== qualification script (offline: the login cannot complete, the script must say so) =="
# scripts/qualify-paper.sh is what a person or the reviewer-gated workflow runs against a real
# paper account. Here it runs without a network, so no login server is contacted: it must make
# its one attempt, report "not qualified" with a valid result document, remove the container
# and the settings volume, and keep the log volume as the evidence of the failure (this suite
# then reads that volume with the command the script printed, and removes that volume only).
qualify="${repo_root}/scripts/qualify-paper.sh"
qualify_out="$(mktemp -d)"
# An earlier run's kept log volume is an operator's evidence: this run and this suite must
# leave it alone (2026-12-05 review: the suite removed every ibgw-qualify-* volume).
qualify_decoy="ibgw-qualify-earlier-run-$$-logs"
docker volume create "${qualify_decoy}" >/dev/null
if "${qualify}" --image "${IMAGE}" >/dev/null 2>&1; then fail "qualify usage" "accepted a call without --secrets-dir"; else
  if [ $? -eq 2 ]; then pass "qualify: a call without the secrets directory is a usage error"; else fail "qualify usage" "wrong exit code"; fi
fi
empty_secrets="$(mktemp -d)"
: >"${empty_secrets}/ib-username"
: >"${empty_secrets}/ib-password"
qualify_containers_before="$(docker ps -aq --filter name=ibgw-qualify- | sort)"
"${qualify}" --image "${IMAGE}" --secrets-dir "${empty_secrets}" --out "${qualify_out}" >/dev/null 2>&1
if [ $? -eq 2 ] && [ "$(docker ps -aq --filter name=ibgw-qualify- | sort)" = "${qualify_containers_before}" ]; then pass "qualify: empty secret files are refused before any container starts"; else fail "qualify secrets" "empty secrets were not refused"; fi
rm -rf "${empty_secrets}"
QUALIFY_DOCKER_ARGS="--network none" "${qualify}" --image "${IMAGE}" --secrets-dir "${secrets_dir}" --out "${qualify_out}" --login-timeout 40 >"${qualify_out}/stdout.txt" 2>&1
qualify_rc=$?
if [ "${qualify_rc}" -eq 1 ]; then pass "qualify: a login that cannot complete is 'not qualified' (exit 1)"; else
  fail "qualify exit" "exit ${qualify_rc}: $(tail -3 "${qualify_out}/stdout.txt")"
fi
if docker run --rm -i --entrypoint jq "${IMAGE}" -e '.schema == "brokersre.qualification.v1" and .result == "fail" and (.reason | type == "string" and length > 0) and .trading_mode == "paper" and .second_factor_prompted == false and .login_seconds == null and (.checks | type == "array" and length >= 1) and (.checks | all(has("status") and has("name") and has("detail")))' <"${qualify_out}/result.json" >/dev/null 2>&1; then
  pass "qualify: result.json is a complete, valid record of the failure"
else
  fail "qualify result" "$(cat "${qualify_out}/result.json" 2>/dev/null | head -c 400)"
fi
if grep -q -e 'dummyuser' -e 'dummypassword-not-real' "${qualify_out}/result.json" "${qualify_out}/stdout.txt" "${qualify_out}/events.jsonl" 2>/dev/null; then
  fail "qualify leak" "a credential appears in the qualification output"
else
  pass "qualify: no credential in the result, the output or the collected events"
fi
# The run's own names come from the script's own line, never from a listing of every
# ibgw-qualify-* volume: an operator's earlier evidence is not this run's to judge or remove.
kept_logs="$(sed -n 's/^kept for diagnosis: log volume \(ibgw-qualify-[^ ]*-logs\) .*/\1/p' "${qualify_out}/stdout.txt" | head -n 1)"
kept_run="${kept_logs%-logs}"
if [ -n "${kept_logs}" ] \
  && ! docker container inspect "${kept_run}" >/dev/null 2>&1 \
  && ! docker volume inspect "${kept_run}-settings" >/dev/null 2>&1 \
  && docker volume inspect "${kept_logs}" >/dev/null 2>&1; then
  pass "qualify: a failed run removes the container and the settings volume and keeps the log volume"
else
  fail "qualify cleanup" "expected only the log volume of the run the output names ('${kept_logs:-none named}'): $(tail -5 "${qualify_out}/stdout.txt")"
fi
if [ -n "${kept_logs}" ] \
  && quiet_grep -F "docker run --rm --network none -v ${kept_logs}:/l:ro --entrypoint cat ${IMAGE} /l/ibc/ibc.log" "${qualify_out}/stdout.txt" \
  && quiet_grep -F "docker volume rm ${kept_logs}" "${qualify_out}/stdout.txt" \
  && [ "$(docker run --rm --network none -v "${kept_logs}:/l:ro" --entrypoint cat "${IMAGE}" /l/ibc/ibc.log 2>/dev/null | wc -l)" -gt 0 ]; then
  pass "qualify: the output names the kept log volume, and its command reads the IBC log"
else
  fail "qualify evidence" "no read or remove command for '${kept_logs}', or the IBC log is empty: $(tail -5 "${qualify_out}/stdout.txt")"
fi
if [ -n "${kept_logs}" ]; then docker volume rm "${kept_logs}" >/dev/null 2>&1 || true; fi
if docker volume inspect "${qualify_decoy}" >/dev/null 2>&1; then pass "qualify: an earlier run's kept log volume is left alone"; else
  fail "qualify foreign volume" "${qualify_decoy} was removed"
fi
docker volume rm "${qualify_decoy}" >/dev/null 2>&1 || true
if [ "$(grep -c '"event":"ibc_starting"' "${qualify_out}/events.jsonl" 2>/dev/null)" = "1" ]; then
  pass "qualify: exactly one login attempt was started"
else
  fail "qualify attempts" "expected one ibc_starting event"
fi
rm -rf "${qualify_out}"

echo "== command server disabled =="
run_container --network none -e IBC_COMMAND_SERVER_PORT=0
sleep 45
if port_open 7462; then fail "command server off" "7462 is listening with port 0"; else pass "IBC_COMMAND_SERVER_PORT=0 keeps 7462 closed"; fi
if in_container 'ibc-cmd STOP; test $? -eq 2'; then pass "ibc-cmd reports the disabled server"; else fail "ibc-cmd" "unexpected exit"; fi

finish
