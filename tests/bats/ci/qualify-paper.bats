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
# failed run keeps. The review of that fix added: a container that IBC left but the entrypoint
# holds (phase needs-human) is not "up"; the stop time is Docker's, not when the script noticed;
# every run has a name of its own and never reuses or removes an earlier run's volumes.
# shellcheck disable=SC2154,SC2030,SC2031  # status, output and stderr are set by bats' `run`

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
  re='^still running and logged in [0-9]+ s after the login$'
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
  # A settle wait of 25 s: it must end as soon as the container is gone, not run out.
  QUALIFY_DOCKER_ARGS="-e UNKNOWN_WINDOW_GRACE_S=20"
  started_at="${SECONDS}"
  qualify
  [ "$((SECONDS - started_at))" -lt 15 ]
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT QUALIFIED: "* ]]
  [[ "${output}" != *"QUALIFIED: ${IMAGE_REF}"* ]]
  result_is fail
  [ "$(checks)" = '[["login","pass"],["healthcheck","pass"],["api_handshake","pass"],["relay","pass"],["resources","info"],["stays_up","fail"],["event_sequence","pass"],["unknown_windows","pass"],["expected_events","pass"],["root_filesystem_writes","info"],["graceful_stop","fail"]]' ]
  # The time is Docker's .State.FinishedAt (the stand-in: the ts of the last event, 01:00:06)
  # minus the ts of login_completed (01:00:04), not the moment the script noticed the stop.
  [ "$(detail stays_up)" = "the container stopped about 2 s after the login (exit code 0; last event: ibc_exited: IBC process exited with status 0)" ]
  [ "$(detail unknown_windows)" = "none reported before the container stopped, about 2 s after the login" ]
  [[ "$(detail graceful_stop)" == "not run: "* ]]
  [ "$(jq -r '.reason' "${OUT}/result.json")" = "the container stopped about 2 s after the login (exit code 0)" ]
  # The event checks were evaluated on the copy taken from the exited container.
  [ "$(cat "${OUT}/events.jsonl")" = "$(cat "${QSTATE}/events.jsonl")" ]
}

@test "a container that dies during the settle wait after a good resource sample is NOT qualified, and an OOM kill is named" {
  logged_in_events
  printf 'resources\n' >"${QSTATE}/stop_after"
  printf '137\n' >"${QSTATE}/exit_code"
  touch "${QSTATE}/oom"
  qualify
  [ "${status}" -eq 1 ]
  result_is fail
  [ "$(checks)" = '[["login","pass"],["healthcheck","pass"],["api_handshake","pass"],["relay","pass"],["resources","info"],["stays_up","fail"],["event_sequence","pass"],["unknown_windows","pass"],["expected_events","pass"],["root_filesystem_writes","info"],["graceful_stop","fail"]]' ]
  [[ "$(detail resources)" == "mem_working_set_bytes="* ]]
  [ "$(detail stays_up)" = "the container stopped about 1 s after the login (exit code 137, OOMKilled: out of memory; last event: relay_opened: relay listening on 4004)" ]
  [ "$(jq -r '.reason' "${OUT}/result.json")" = "the container stopped about 1 s after the login (exit code 137, OOMKilled: out of memory)" ]
  [[ "$(detail graceful_stop)" == "not run: "* ]]
}

@test "a container that stops right after the login was seen: no 60 s health-check wait, the checks say why, the time is Docker's" {
  logged_in_events
  printf 'phase\n' >"${QSTATE}/stop_after"
  printf '1\n' >"${QSTATE}/exit_code"
  printf '2026-12-05T01:00:07.200000000Z\n' >"${QSTATE}/finish_ts"
  started_at="${SECONDS}"
  qualify
  # The health check loop (30 tries, 2 s apart) ends at the first try on a stopped container.
  [ "$((SECONDS - started_at))" -lt 20 ]
  [ "${status}" -eq 1 ]
  result_is fail
  [ "$(checks)" = '[["login","pass"],["healthcheck","fail"],["api_handshake","fail"],["relay","fail"],["resources","info"],["stays_up","fail"],["event_sequence","pass"],["unknown_windows","pass"],["expected_events","pass"],["root_filesystem_writes","info"],["graceful_stop","fail"]]' ]
  [ "$(detail healthcheck)" = "the container stopped before the health check passed" ]
  [ "$(detail api_handshake)" = "not run: the container stopped" ]
  [ "$(detail relay)" = "not run: the container stopped" ]
  [ "$(detail resources)" = "no resource sample: the container stopped" ]
  # FinishedAt 01:00:07.2 minus login_completed 01:00:04.0, rounded.
  [ "$(detail stays_up)" = "the container stopped about 3 s after the login (exit code 1; last event: relay_opened: relay listening on 4004)" ]
  [ "$(jq -r '.reason' "${OUT}/result.json")" = "the container stopped about 3 s after the login (exit code 1)" ]
}

@test "a container that stopped and whose events cannot be copied: the time is when the script saw it, and says so" {
  logged_in_events
  printf 'relay\n' >"${QSTATE}/stop_after"
  touch "${QSTATE}/no_copy"
  qualify
  [ "${status}" -eq 1 ]
  re='^the container was seen stopped about [0-9]+ s after the login [(]exit code 0; last event: unknown [(]events.jsonl could not be copied[)][)]$'
  [[ "$(detail stays_up)" =~ ${re} ]]
}

@test "a container killed for lack of memory before the login completed says so" {
  printf 'login\n' >"${QSTATE}/phase"
  printf 'phase\n' >"${QSTATE}/stop_after"
  printf '137\n' >"${QSTATE}/exit_code"
  touch "${QSTATE}/oom"
  qualify
  [ "${status}" -eq 1 ]
  [ "$(detail login)" = "the container exited before the login completed (exit code 137, OOMKilled: out of memory)" ]
}

@test "IBC ends after the login and the entrypoint holds the container in needs-human: NOT qualified" {
  # The review's reproduction: the container keeps running, so "it still runs" alone passed.
  logged_in_events
  event 6 ibc_exited "IBC process exited with status 0"
  event 7 needs_human "a person is needed"
  printf 'relay needs-human\n' >"${QSTATE}/phase_after"
  qualify
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"QUALIFIED: ${IMAGE_REF}"* ]]
  result_is fail
  [ "$(checks)" = '[["login","pass"],["healthcheck","pass"],["api_handshake","pass"],["relay","pass"],["resources","info"],["stays_up","fail"],["event_sequence","pass"],["unknown_windows","pass"],["expected_events","pass"],["root_filesystem_writes","info"],["graceful_stop","pass"]]' ]
  re='^the container still runs [0-9]+ s after the login, but the Gateway did not stay logged in [(]phase needs-human; event ibc_exited: IBC process exited with status 0[)]$'
  [[ "$(detail stays_up)" =~ ${re} ]]
  [ "$(jq -r '.reason' "${OUT}/result.json")" = "the Gateway did not stay logged in (phase needs-human; event ibc_exited: IBC process exited with status 0)" ]
}

# ended_event_fails EVENT MSG: the container runs and the phase still reads logged-in, but the
# copied events hold EVENT, which says the session ended or needs a person: stays_up fails.
ended_event_fails() {
  logged_in_events
  event 6 "$1" "$2"
  qualify
  [ "${status}" -eq 1 ]
  result_is fail
  [ "$(jq -c '[.checks[] | select(.name == "stays_up") | .status]' "${OUT}/result.json")" = '["fail"]' ]
  [[ "$(detail stays_up)" == *", but the Gateway did not stay logged in (event $1: $2)" ]]
}

@test "an ibc_exited event fails stays_up although the container runs and the phase reads logged-in" {
  ended_event_fails ibc_exited "IBC process exited with status 0"
}

@test "a needs_human event fails stays_up although the container runs and the phase reads logged-in" {
  ended_event_fails needs_human "a person is needed"
}

@test "an api_unresponsive event fails stays_up although the container runs and the phase reads logged-in" {
  ended_event_fails api_unresponsive "the API did not answer 3 handshakes in a row"
}

@test "a session_expired event fails stays_up although the container runs and the phase reads logged-in" {
  # ADR 0020: IBKR expired the session; with LIVENESS_ACTION=none it is the only event.
  ended_event_fails session_expired "session_expired"
}

@test "a session_expired_relogin event fails stays_up although the container runs and the phase reads logged-in" {
  ended_event_fails session_expired_relogin "IBKR expired the Gateway's session"
}

@test "each run has a name of its own: epoch seconds and a random part, not the process id" {
  printf 'needs-human\n' >"${QSTATE}/phase"
  before="$(date +%s)"
  qualify
  after="$(date +%s)"
  re='^ibgw-qualify-([0-9]+)-[0-9a-f]{8}$'
  [[ "$(container_name)" =~ ${re} ]]
  [ "${BASH_REMATCH[1]}" -ge "${before}" ]
  [ "${BASH_REMATCH[1]}" -le "${after}" ]
}

# refuses_to_start GLOB WHAT: a container or volume matching GLOB exists before the run (an
# earlier run's kept evidence): the script exits 1 before it starts or removes anything.
refuses_to_start() {
  logged_in_events
  printf '%s\n' "$1" >"${QSTATE}/preexisting"
  qualify
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"$2 ibgw-qualify-"*" already exists"* ]]
  ! grep -q -E '^(run -d|rm |volume rm |stop |exec )' "${QSTATE}/calls" || false
  [ ! -e "${OUT}/result.json" ]
}

@test "refuses to start, and removes nothing, when a log volume of its name exists" {
  refuses_to_start 'ibgw-qualify-*-logs' volume
}

@test "refuses to start, and removes nothing, when a settings volume of its name exists" {
  refuses_to_start 'ibgw-qualify-*-settings' volume
}

@test "refuses to start, and removes nothing, when a container of its name exists" {
  # A name that ends in a hex digit is the container's; the volumes end in -logs, -settings.
  refuses_to_start 'ibgw-qualify-*[0-9a-f]' container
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
  # What the raw logs on that volume can hold (the real IBC log has the full account id in a
  # window title, the host name and a session id; tests/fixtures/ibc-real-paper-login.log).
  [[ "${output}" == *"its raw logs (ibc/ibc.log, jts/launcher.log) can hold the username, the full account id (in a window title), the host name and a session id"* ]]
  [[ "${output}" == *"keep it private and never paste them into an issue"* ]]
  [[ "${output}" != *"never the password or the session token"* ]]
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

@test "root_filesystem_writes does not count Docker's mount points as writes" {
  # Under --read-only, `docker diff` still lists the mount point Docker creates for the secrets
  # bind mount (`C /run`, `A /run/secrets`, seen in every real run). Counted as writes, they made
  # the information check say "2 path(s) changed ... (0 expected)" on every good login.
  logged_in_events
  qualify
  [ "${status}" -eq 0 ]
  [ "$(detail root_filesystem_writes)" = "0 path(s) changed outside the mounts (0 expected under a read-only root)" ]
}

@test "root_filesystem_writes counts and names a path that is not a mount point" {
  logged_in_events
  printf '%s\n' "C /etc" "A /etc/stray" >"${QSTATE}/diff_extra"
  qualify
  [ "${status}" -eq 0 ]
  [ "$(detail root_filesystem_writes)" = "2 path(s) changed outside the mounts (0 expected under a read-only root): /etc /etc/stray" ]
}
