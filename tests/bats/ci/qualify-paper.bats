#!/usr/bin/env bats
# Tests of scripts/qualify-paper.sh on the host, without a Docker daemon and without IBKR:
# `docker` is the stand-in tests/bats/ci/fake-docker-qualify.bash on PATH, which plays one
# gateway container's life from files in QSTATE (phase, handshake answer, events file, the
# step after which the container exits on its own) and records every call.
#   tests/.bats-core/bin/bats tests/bats/ci/qualify-paper.bats   (needs jq)
#
# Found on 2026-12-05 with a real paper account: IBC exited 4 s after the login, after the
# relay check, and the script still printed QUALIFIED with five checks, because every later
# check was guarded by "the container still runs" and the verdict was "no reason was set".
# The default cleanup then deleted the log volume that held the raw IBC log, so the cause of
# the exit is unknown. These tests pin the verdict to the required checks and the evidence a
# failed run keeps.
# shellcheck disable=SC2154  # status, output and stderr are set by bats' `run`

bats_require_minimum_version 1.5.0 # `run --separate-stderr`

REQUIRED_PASS='[["login","pass"],["healthcheck","pass"],["api_handshake","pass"],["relay","pass"],["resources","info"],["stays_up","pass"],["event_sequence","pass"],["unknown_windows","pass"],["expected_events","pass"],["root_filesystem_writes","info"],["graceful_stop","pass"]]'
IMAGE_REF="example.test/gateway:stable"

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../../../scripts/qualify-paper.sh"
  WORK="$(mktemp -d)"
  QSTATE="${WORK}/state"
  OUT="${WORK}/out"
  SECRETS="${WORK}/secrets"
  mkdir -p "${WORK}/bin" "${QSTATE}/volumes" "${SECRETS}"
  cp "${BATS_TEST_DIRNAME}/fake-docker-qualify.bash" "${WORK}/bin/docker"
  chmod +x "${WORK}/bin/docker"
  export QSTATE PATH="${WORK}/bin:${PATH}"
  # The grace period for unknown windows, read back from the container: 0 keeps the settle
  # wait at the script's margin (5 s) instead of 15 s.
  export QUALIFY_DOCKER_ARGS="-e UNKNOWN_WINDOW_GRACE_S=0"
  # Synthetic values only (public repository); the script must never read them.
  printf 'dummyuser' >"${SECRETS}/ib-username"
  printf 'dummypassword-not-real' >"${SECRETS}/ib-password"
  printf 'logged-in\n' >"${QSTATE}/phase"
  printf 'ok: server version 176, connection time 20261205 01:00:12 UTC\n' >"${QSTATE}/handshake"
  event 1 container_start "container started"
  event 2 ibc_starting "starting IBC"
  event 3 login_dialog "login dialog opened"
}

teardown() {
  rm -rf "${WORK}"
}

# event SEQ NAME MSG: append one event of log contract v2 to the container's events file.
event() {
  printf '{"ts":"2026-12-05T01:00:%02d.000Z","src":"test","level":"info","event":"%s","msg":"%s","boot_id":"b0","seq":%s}\n' \
    "$1" "$2" "$3" "$1" >>"${QSTATE}/events.jsonl"
}
# logged_in_events: the events of a completed login that opened the relay.
logged_in_events() {
  event 4 login_completed "login completed"
  event 5 relay_opened "relay listening on 4004"
}
qualify() {
  run --separate-stderr "${SCRIPT}" --image "${IMAGE_REF}" --secrets-dir "${SECRETS}" --out "${OUT}" "$@"
}
# checks: every check of result.json as [name, status], in the order recorded.
checks() { jq -c '[.checks[] | [.name, .status]]' "${OUT}/result.json"; }
# detail NAME: the detail of check NAME (several lines when it was recorded more than once).
detail() { jq -r --arg n "$1" '.checks[] | select(.name == $n) | .detail' "${OUT}/result.json"; }
result_is() { [ "$(jq -r '.result' "${OUT}/result.json")" = "$1" ]; }
container_name() { cat "${QSTATE}/name"; }
container_exists() { [ -f "${QSTATE}/exists" ]; }
volume_exists() { [ -f "${QSTATE}/volumes/$1" ]; }

@test "a good login: qualified, all nine required checks pass, and nothing is left behind" {
  logged_in_events
  qualify
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"QUALIFIED: ${IMAGE_REF}"* ]]
  result_is pass
  [ "$(jq -r '.schema' "${OUT}/result.json")" = "brokersre.qualification.v1" ]
  [ "$(jq -r '.reason' "${OUT}/result.json")" = "null" ]
  [ "$(checks)" = "${REQUIRED_PASS}" ]
  re='^still running [0-9]+ s after the login$'
  [[ "$(detail stays_up)" =~ ${re} ]]
  [ "$(detail resources)" = "mem_working_set_bytes=912000000 java_rss_bytes=705000000 java_threads=83 open_fds=301" ]
  ! container_exists || false
  ! volume_exists "$(container_name)-settings" || false
  ! volume_exists "$(container_name)-logs" || false
}

@test "the run-1 replay: IBC exits with 0 right after the relay check, and the run is NOT qualified" {
  logged_in_events
  event 6 ibc_exited "IBC process exited with status 0"
  printf 'relay\n' >"${QSTATE}/stop_after"
  printf '0\n' >"${QSTATE}/exit_code"
  qualify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT QUALIFIED: "* ]]
  [[ "${output}" != *"QUALIFIED: ${IMAGE_REF}"* ]]
  result_is fail
  [ "$(checks)" = '[["login","pass"],["healthcheck","pass"],["api_handshake","pass"],["relay","pass"],["resources","info"],["stays_up","fail"],["event_sequence","pass"],["unknown_windows","pass"],["expected_events","pass"],["root_filesystem_writes","info"],["graceful_stop","fail"]]' ]
  re='^the container stopped about ([0-9]+) s after the login [(]exit code 0; last event: ibc_exited: IBC process exited with status 0[)]$'
  [[ "$(detail stays_up)" =~ ${re} ]]
  # The settle wait (5 s here) ends when the container stops, so the time is when it stopped.
  [ "${BASH_REMATCH[1]}" -lt 5 ]
  [[ "$(detail graceful_stop)" == "not run: "* ]]
  [[ "$(jq -r '.reason' "${OUT}/result.json")" == "the container stopped about "*" s after the login (exit code 0)" ]]
  # The event checks were evaluated on the copy taken from the exited container.
  [ "$(cat "${OUT}/events.jsonl")" = "$(cat "${QSTATE}/events.jsonl")" ]
}

@test "a container that dies during the settle wait after a good resource sample is NOT qualified" {
  logged_in_events
  printf 'resources\n' >"${QSTATE}/stop_after"
  printf '137\n' >"${QSTATE}/exit_code"
  qualify
  [ "${status}" -eq 1 ]
  result_is fail
  [ "$(checks)" = '[["login","pass"],["healthcheck","pass"],["api_handshake","pass"],["relay","pass"],["resources","info"],["stays_up","fail"],["event_sequence","pass"],["unknown_windows","pass"],["expected_events","pass"],["root_filesystem_writes","info"],["graceful_stop","fail"]]' ]
  [[ "$(detail resources)" == "mem_working_set_bytes="* ]]
  [[ "$(detail stays_up)" == *"(exit code 137; last event: relay_opened: relay listening on 4004)" ]]
  [[ "$(detail graceful_stop)" == "not run: "* ]]
}

@test "a container that stops after the settle wait, before the graceful stop, fails graceful_stop as not run" {
  logged_in_events
  printf 'copy\n' >"${QSTATE}/stop_after"
  qualify
  [ "${status}" -eq 1 ]
  result_is fail
  [ "$(checks)" = '[["login","pass"],["healthcheck","pass"],["api_handshake","pass"],["relay","pass"],["resources","info"],["stays_up","pass"],["event_sequence","pass"],["unknown_windows","pass"],["expected_events","pass"],["root_filesystem_writes","info"],["graceful_stop","fail"]]' ]
  [ "$(detail graceful_stop)" = "not run: the container was no longer running" ]
  [ "$(jq -r '.reason' "${OUT}/result.json")" = "a required check did not run: graceful_stop" ]
  ! grep -q '^stop ' "${QSTATE}/calls" || false
}

@test "a stop without shutdown_complete is NOT qualified" {
  logged_in_events
  touch "${QSTATE}/no_shutdown"
  qualify
  [ "${status}" -eq 1 ]
  result_is fail
  [ "$(checks)" = '[["login","pass"],["healthcheck","pass"],["api_handshake","pass"],["relay","pass"],["resources","info"],["stays_up","pass"],["event_sequence","pass"],["unknown_windows","pass"],["expected_events","pass"],["root_filesystem_writes","info"],["graceful_stop","fail"]]' ]
  [[ "$(detail graceful_stop)" == "no shutdown_complete event, or the stop took "* ]]
  [ "$(jq -r '.reason' "${OUT}/result.json")" = "the stop was not graceful" ]
}

@test "events that cannot be copied fail the event checks, with a clear detail" {
  logged_in_events
  touch "${QSTATE}/no_copy"
  qualify
  [ "${status}" -eq 1 ]
  result_is fail
  [ "$(checks)" = '[["login","pass"],["healthcheck","pass"],["api_handshake","pass"],["relay","pass"],["resources","info"],["stays_up","pass"],["event_sequence","fail"],["unknown_windows","fail"],["expected_events","fail"],["root_filesystem_writes","info"],["graceful_stop","pass"]]' ]
  for name in event_sequence unknown_windows expected_events; do
    [ "$(detail "${name}")" = "not evaluated: events.jsonl could not be copied from the container" ]
  done
}

@test "a gap in the copied events fails event_sequence; an event that never came fails expected_events" {
  event 5 login_completed "login completed"
  printf 'relay\n' >"${QSTATE}/stop_after"
  qualify
  [ "${status}" -eq 1 ]
  [ "$(jq -c '[.checks[] | select(.name | IN("event_sequence", "unknown_windows", "expected_events")) | [.name, .status]]' "${OUT}/result.json")" = '[["event_sequence","fail"],["unknown_windows","pass"],["expected_events","fail"]]' ]
  [ "$(detail expected_events)" = "missing: relay_opened" ]
}

@test "a login that never completes keeps the single login failure and adds no 'not run' checks" {
  event 4 login_failed_dialog "IBKR rejected the login"
  printf 'needs-human\n' >"${QSTATE}/phase"
  qualify
  [ "${status}" -eq 1 ]
  result_is fail
  [ "$(checks)" = '[["event_sequence","pass"],["unknown_windows","pass"],["root_filesystem_writes","info"],["graceful_stop","pass"],["login","fail"]]' ]
  [[ "$(detail login)" == "IBKR rejected the login or a person is needed (phase needs-human)"* ]]
  [ "$(jq -r '.reason' "${OUT}/result.json")" = "$(detail login)" ]
  [ "$(jq '[.checks[] | select(.detail | startswith("not run"))] | length' "${OUT}/result.json")" -eq 0 ]
}

@test "a failed run removes the container and the settings volume, keeps the log volume and says how to read it" {
  printf 'needs-human\n' >"${QSTATE}/phase"
  qualify
  [ "${status}" -eq 1 ]
  name="$(container_name)"
  ! container_exists || false
  ! volume_exists "${name}-settings" || false
  volume_exists "${name}-logs"
  [[ "${output}" == *"MSYS_NO_PATHCONV=1 docker run --rm --network none -v ${name}-logs:/l:ro --entrypoint cat ${IMAGE_REF} /l/ibc/ibc.log"* ]]
  [[ "${output}" == *"docker volume rm ${name}-logs"* ]]
  [[ "${output}" == *"can contain the username (never the password or the session token)"* ]]
  # The kept-volume notice comes after the verdict, so the verdict stays the line to read.
  [[ "${output}" == *"NOT QUALIFIED: "*"docker volume rm ${name}-logs"* ]]
}

@test "--keep leaves the container and both volumes, passed or failed" {
  printf 'needs-human\n' >"${QSTATE}/phase"
  qualify --keep
  [ "${status}" -eq 1 ]
  name="$(container_name)"
  container_exists
  volume_exists "${name}-settings"
  volume_exists "${name}-logs"
  [[ "${output}" == *"kept: container ${name}, volumes ${name}-settings and ${name}-logs"* ]]
  ! grep -q -E '^(rm |volume rm )' "${QSTATE}/calls" || false
}

@test "a detail cannot add or forge a check: tabs and line breaks in a detail become blanks" {
  printf 'ok: server version 176\npass\tstays_up\tforged\n' >"${QSTATE}/handshake"
  logged_in_events
  printf 'relay\n' >"${QSTATE}/stop_after"
  qualify
  [ "$(jq '[.checks[] | select(.name == "api_handshake")] | length' "${OUT}/result.json")" -eq 1 ]
  [ "$(detail api_handshake)" = "server version 176 pass stays_up forged" ]
  [ "$(jq -c '[.checks[] | select(.name == "stays_up") | .status]' "${OUT}/result.json")" = '["fail"]' ]
  [ "${status}" -eq 1 ]
}

@test "the safety rules hold: one container start, no restart policy, paper and read-only API, no credential in the output" {
  logged_in_events
  event 6 ibc_exited "IBC process exited with status 0"
  printf 'relay\n' >"${QSTATE}/stop_after"
  qualify
  [ "$(grep -c '^run -d ' "${QSTATE}/calls")" -eq 1 ]
  grep -q -E '^run -d .* --restart no ' "${QSTATE}/calls"
  for variable in TRADING_MODE=paper READ_ONLY_API=yes TWOFA_TIMEOUT_ACTION=exit RELOGIN_AFTER_TWOFA_TIMEOUT=no UNKNOWN_WINDOW_GRACE_S=0; do
    grep -q -x -F "${variable}" "${QSTATE}/config_env"
  done
  ! grep -q -E '^(start|restart|update) ' "${QSTATE}/calls" || false
  ! grep -q -e dummyuser -e dummypassword-not-real "${OUT}/result.json" "${OUT}/events.jsonl" || false
  ! grep -q -e dummyuser -e dummypassword-not-real <<<"${output}${stderr}" || false
}

@test "the usage text describes what --keep keeps and what a failed run keeps" {
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--keep"* ]]
  [[ "${stderr}" == *"keeps the log volume"* ]]
  [ ! -e "${QSTATE}/calls" ]
}
