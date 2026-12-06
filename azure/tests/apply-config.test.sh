#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034  # expect() takes its condition single-quoted and evaluates it later; the variables it names look unused
# Tests of azure/vm/apply-config.sh, run by azure/tests/run.sh as root inside an Ubuntu
# container: the real script with real jq, base64, tar and sha256sum; only the three
# boundaries are replaced: curl (the instance metadata service), docker and git
# (fixtures/fake-curl.sh, fake-docker.sh, fake-git.sh).
#
# Usage:  apply-config.test.sh <directory of azure/vm> <directory of the fixtures>
# Exit:   0 when every test passed. Each test prints PASS/FAIL with its reason.
set -uo pipefail

vm_dir="$1"
fixtures="$2"
failures=0
pass() { echo "PASS  $1"; }
fail() {
  echo "FAIL  $1: $2"
  failures=$((failures + 1))
}

export DEBIAN_FRONTEND=noninteractive
if ! command -v jq >/dev/null 2>&1; then
  if ! { apt-get update && apt-get install --yes --no-install-recommends jq; } >/dev/null 2>&1; then
    echo "FAIL  install jq in the test container: apt-get failed"
    exit 1
  fi
fi
install -m 0755 "${fixtures}/fake-curl.sh" /usr/local/bin/curl
install -m 0755 "${fixtures}/fake-docker.sh" /usr/local/bin/docker
install -m 0755 "${fixtures}/fake-git.sh" /usr/local/bin/git

export IBGW_ROOT=/tmp/ibgw
export FAKE_PACKS=/tmp/packs FAKE_GIT_STATE=/tmp/git-state FAKE_DOCKER_LOG=/tmp/docker.log
export FAKE_CURL_LOG=/tmp/curl.log FAKE_SCENARIO=ok FAKE_USERDATA_FILE=/tmp/userdata.json
export INSTALL_LOG=/tmp/install.log
commit_one=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
commit_two=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
commit_three=cccccccccccccccccccccccccccccccccccccccc
gateway_one="ghcr.io/rocketedge/brokersre-ib-gateway@sha256:$(printf '1%.0s' {1..64})"
gateway_two="ghcr.io/rocketedge/brokersre-ib-gateway@sha256:$(printf '2%.0s' {1..64})"
gateway_three="ghcr.io/rocketedge/brokersre-ib-gateway@sha256:$(printf '5%.0s' {1..64})"
vector_one="timberio/vector:0.61.0-alpine@sha256:$(printf '3%.0s' {1..64})"
vector_two="timberio/vector:0.62.0-alpine@sha256:$(printf '4%.0s' {1..64})"

# make_pack <commit> <text of the reference compose file>: one commit of the "remote".
make_pack() {
  mkdir -p "${FAKE_PACKS}/$1/compose" "${FAKE_PACKS}/$1/azure/vector" "${FAKE_PACKS}/$1/azure/vm"
  printf '%s\n' "$2" >"${FAKE_PACKS}/$1/compose/docker-compose.example.yml"
  printf 'services: {}\n' >"${FAKE_PACKS}/$1/compose/docker-compose.azure.yml"
  printf 'data_dir: /var/tmp/vector\n' >"${FAKE_PACKS}/$1/azure/vector/vector.yaml"
  # Stands in for install.sh of that commit: records that its files were installed.
  printf '#!/usr/bin/env bash\necho "install %s $*" >>"${INSTALL_LOG}"\n' "$1" >"${FAKE_PACKS}/$1/azure/vm/install.sh"
  chmod 0755 "${FAKE_PACKS}/$1/azure/vm/install.sh"
}
make_pack "${commit_one}" 'services: {ib-gateway: {image: placeholder}}'
make_pack "${commit_two}" 'services: {ib-gateway: {image: placeholder}}'
make_pack "${commit_three}" 'services: {ib-gateway: {image: placeholder, stop_grace_period: 90s}}'

# user_data <jq filter>: write the VM's userData, the base document changed by the filter.
user_data() {
  jq --null-input --arg gateway "${gateway_one}" --arg vector "${vector_one}" --arg commit "${commit_one}" '{
    schemaVersion: 1, gatewayImage: $gateway, vectorImage: $vector,
    packRepository: "https://github.com/RocketEdge/brokersre-ib-gateway.git", packCommit: $commit,
    instanceLabel: "paper-1", hostLabel: "ibgw-vm", shipRawLogs: false, tradingMode: "paper",
    readOnlyApi: "yes", timeZone: "America/New_York", autoRestartTime: "11:45 PM",
    dcrLogsEndpoint: "https://ibgw-dcr-abcd.eastus-1.ingest.monitor.azure.com",
    dcrImmutableId: "dcr-00000000000000000000000000000000", keyVaultName: "kv-ibgw-test"
  } | '"$1" >"${FAKE_USERDATA_FILE}"
}

output=""
status=0
# apply <arguments...>: run the script, keep its output and exit status, start a fresh call log.
apply() {
  : >"${FAKE_DOCKER_LOG}"
  output="$(bash "${vm_dir}/apply-config.sh" "$@" 2>&1)"
  status=$?
}
# expect <name> <condition as a string for [[ ]]>
expect() {
  if eval "[[ $2 ]]"; then pass "$1"; else fail "$1" "condition not met: $2 (status ${status}, output: ${output})"; fi
}
stack_started() { grep -q ' up ' "${FAKE_DOCKER_LOG}"; }
# way_out_lines: how many output lines are exactly the way out, the command and nothing after it.
way_out_lines() { grep -cxF 'apply-config:   /usr/local/sbin/ibgw-compose.sh stop ib-gateway' <<<"${output}" || true; }
# up_call: the docker compose up call of the last run from `up` on (empty when there was none).
up_call() { grep ' up ' "${FAKE_DOCKER_LOG}" | sed 's/.* up /up /' || true; }
# start_command_lines: how many output lines are exactly the command that starts the gateway.
start_command_lines() { grep -cxF 'apply-config:   /usr/local/sbin/ibgw-compose.sh up --detach ib-gateway' <<<"${output}" || true; }
overlay="${IBGW_ROOT}/docker-compose.vm.yml"

# The gateway's log volume as fake-docker.sh serves it (docs/log-contract.md): state/boot_id and
# the events file with its newest rotated generation.
export FAKE_VOLUME=/tmp/volume
boot_now=0123456789abcdef
boot_before=fedcba9876543210
# The image's writer counts seq 1, 2, 3 ... per container start (boot_id), and events.jsonl keeps
# the lines of earlier starts (log.sh); the volume's counters, per boot id.
declare -A event_seqs=()
# volume <boot id>: an empty log volume of the container start <boot id>.
volume() {
  rm -rf "${FAKE_VOLUME}"
  mkdir -p "${FAKE_VOLUME}/state" "${FAKE_VOLUME}/events"
  printf '%s\n' "$1" >"${FAKE_VOLUME}/state/boot_id"
  event_seqs=()
}
# events <file under events/> <boot id> <event...>: append one event line per name, stamped
# EVENT_TS (default: now, in the contract's format), with the next seq of <boot id>.
events() {
  local file="${FAKE_VOLUME}/events/$1" boot="$2" name ts
  shift 2
  ts="${EVENT_TS:-$(date -u +%Y-%m-%dT%H:%M:%S.000Z)}"
  for name in "$@"; do
    event_seqs[${boot}]=$((${event_seqs[${boot}]:-0} + 1))
    printf '{"ts":"%s","src":"ibc","level":"warn","event":"%s","msg":"%s","boot_id":"%s","seq":%d}\n' \
      "${ts}" "${name}" "${name}" "${boot}" "${event_seqs[${boot}]}" >>"${file}"
  done
}

user_data '.'
apply --initial
expect "first boot: the configuration is rendered and the pack checked out, the stack is not touched" \
  '${status} -eq 0 && "$(cat "${FAKE_GIT_STATE}/head")" == "${commit_one}" && -s "${IBGW_ROOT}/.env" && -s "${overlay}"'
expect "first boot: docker compose up is left to the stack unit" '! -s "${FAKE_DOCKER_LOG}" || "$(grep -c " up " "${FAKE_DOCKER_LOG}")" == 0'
expect "the env file carries the settings, no secret" \
  '"$(sort "${IBGW_ROOT}/.env" | grep -v "^#" | tr "\n" " ")" == "AUTO_RESTART_TIME=11:45 PM DCR_IMMUTABLE_ID=dcr-00000000000000000000000000000000 DCR_LOGS_ENDPOINT=https://ibgw-dcr-abcd.eastus-1.ingest.monitor.azure.com HOST_LABEL=ibgw-vm IBGW_INSTANCE=paper-1 IBGW_REDACT_USERNAME_FILE= READ_ONLY_API=yes SHIP_RAW_LOGS=no TIME_ZONE=America/New_York TRADING_MODE=paper "'
expect "the overlay pins both images by digest and points the secrets at tmpfs" \
  '"$(grep -c "${gateway_one}" "${overlay}")" == 1 && "$(grep -c "${vector_one}" "${overlay}")" == 1 && "$(grep -c "/run/ibgateway-secrets/ib-" "${overlay}")" == 2'
# The reference compose never pulls the gateway image (pull_policy never: a locally built tag,
# ADR 0018); the VM must pull the digest its userData names, from the operator's registry.
expect "the overlay lets the VM pull the gateway image its userData names (pull_policy missing)" \
  '"$(grep -c "^    pull_policy: missing$" "${overlay}")" == 1 && "$(grep -A 2 "^  ib-gateway:$" "${overlay}" | grep -c "pull_policy: missing")" == 1'
expect "the Key Vault name is kept for fetch-secrets.sh" '"$(jq -r .keyVaultName "${IBGW_ROOT}/config.json")" == "kv-ibgw-test"'
expect "the scripts of the checked-out commit are installed" '"$(cat "${INSTALL_LOG}")" == "install ${commit_one} files"'

export FAKE_GATEWAY_EXISTS=1
apply
expect "nothing changed: nothing is applied" '${status} -eq 0 && "${output}" == *"nothing to apply"*'
expect "nothing changed: the stack is not touched" '"$(grep -c " up " "${FAKE_DOCKER_LOG}")" == 0'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true'
apply
expect "a change that only concerns the shipper is applied without asking" '${status} -eq 0 && "$(grep -c " up " "${FAKE_DOCKER_LOG}")" == 1'
expect "the raw-log switch reaches the env file" '"$(grep -c "^IBGW_REDACT_USERNAME_FILE=/run/secrets/ib-username$" "${IBGW_ROOT}/.env")" == 1 && "$(grep -c "${vector_two}" "${overlay}")" == 1'
expect "a shipper-only change does not announce a gateway restart" '"${output}" != *"IBKR login"*'
expect "a shipper-only change brings up the other services only, and the running gateway is not touched" \
  '"$(up_call)" == "up --detach --remove-orphans --no-deps vector" && "${output}" == *"was not touched."* && "${output}" != *"not running"*'
services_line="$(grep " config --services" "${FAKE_DOCKER_LOG}" || true)"
expect "the services come from the staged configuration, so a service it adds is started too (review 5)" \
  '"$(grep -c " config --services" "${FAKE_DOCKER_LOG}")" == 1 && "${services_line}" == *"--env-file ${IBGW_ROOT}/staging/.env "*'

# docker compose up would start a stopped gateway container (the way out of a prompt nobody
# approves) and create a missing one: a new login with a second-factor prompt (review 4).
user_data '.vectorImage = "'"${vector_two}"'"'
FAKE_GATEWAY_STATUS=exited apply
expect "a shipper-only change leaves a stopped gateway container out of up" \
  '${status} -eq 0 && "$(up_call)" == "up --detach --remove-orphans --no-deps vector" && "$(grep -c "^IBGW_REDACT_USERNAME_FILE=$" "${IBGW_ROOT}/.env")" == 1'
expect "and says the gateway is not running, with the command that starts it" \
  '"${output}" == *"it is not running (stopped, or never"* && "$(start_command_lines)" == 1 && "${output}" != *"was re-created"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true'
FAKE_GATEWAY_EXISTS=0 apply
expect "a shipper-only change does not create a missing gateway container" \
  '${status} -eq 0 && "$(up_call)" == "up --detach --remove-orphans --no-deps vector" && "$(start_command_lines)" == 1 && "${output}" != *"--restart-gateway does not start it"*'

user_data '.vectorImage = "'"${vector_two}"'"'
FAKE_GATEWAY_STATUS=exited apply --restart-gateway
expect "--restart-gateway with a shipper-only change leaves a stopped gateway stopped, and says so" \
  '${status} -eq 0 && "$(up_call)" == "up --detach --remove-orphans --no-deps vector" && "${output}" == *"--restart-gateway does not start it: this change does not re-create the gateway."* && "$(start_command_lines)" == 1'
user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true'
apply

user_data '.vectorImage = "'"${vector_two}"'"'
FAKE_SERVICES_FAIL=1 apply
expect "services that cannot be listed: exit 1 before anything is installed or started" \
  '${status} -eq 1 && -z "$(up_call)" && "$(grep -c "^IBGW_REDACT_USERNAME_FILE=/run/secrets/ib-username$" "${IBGW_ROOT}/.env")" == 1 && "${output}" == *"nothing was changed"*'
FAKE_SERVICES="ib-gateway" apply
expect "no service besides the gateway: exit 1, never a bare up --no-deps (it would start them all)" \
  '${status} -eq 1 && -z "$(up_call)" && "$(grep -c "^IBGW_REDACT_USERNAME_FILE=/run/secrets/ib-username$" "${IBGW_ROOT}/.env")" == 1 && "${output}" == *"nothing was changed"*'
apply
expect "and the change is applied by the next run (nothing was installed)" \
  '${status} -eq 0 && "$(up_call)" == "up --detach --remove-orphans --no-deps vector" && "$(grep -c "^IBGW_REDACT_USERNAME_FILE=$" "${IBGW_ROOT}/.env")" == 1'
user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true'
apply

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'"'
apply
expect "a change that re-creates the gateway stops and says so" '${status} -eq 3 && "${output}" == *"new IBKR login"* && "${output}" == *"--restart-gateway"*'
expect "and changes nothing" '"$(grep -c "${gateway_one}" "${overlay}")" == 1 && "$(grep -c " up " "${FAKE_DOCKER_LOG}")" == 0'

export FAKE_PHASE=2fa-pending
apply --restart-gateway
expect "even with --restart-gateway it refuses while a second factor is pending, and names the way out" \
  '${status} -eq 4 && "${output}" == *"2fa-pending"* && "${output}" == *"nobody will approve"* && "${output}" == *"stop the gateway container"* && "$(way_out_lines)" == 1'
expect "and changes nothing then either" '"$(grep -c "${gateway_one}" "${overlay}")" == 1 && "$(grep -c " up " "${FAKE_DOCKER_LOG}")" == 0'

# Between two prompts of an unanswered second factor the phase reads `login` for a few seconds
# (docs/log-contract.md, "The phase is a snapshot"): the events decide whether one is open.
export FAKE_PHASE=login
volume "${boot_now}"
events events.jsonl "${boot_now}" ibc_starting twofa_initiated twofa_timeout
apply --restart-gateway
expect "it refuses while the events show a prompt with no completed login after it, whatever the phase" \
  '${status} -eq 4 && "${output}" == *"second-factor prompt is outstanding"* && "$(grep -c "${gateway_one}" "${overlay}")" == 1 && "$(grep -c " up " "${FAKE_DOCKER_LOG}")" == 0'
expect "and it names the way out of a prompt that repeats (IBC asks again until someone approves)" \
  '"${output}" == *"nobody will approve"* && "$(way_out_lines)" == 1'

volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated login_completed twofa_initiated twofa_timeout
apply --restart-gateway
expect "a prompt after an earlier completed login of the same start is outstanding" '${status} -eq 4'

volume "${boot_now}"
events events.jsonl.1 "${boot_now}" ibc_starting twofa_initiated
events events.jsonl "${boot_now}" twofa_timeout
apply --restart-gateway
expect "a prompt in the rotated generation (events.jsonl.1) counts" '${status} -eq 4'

volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_dialog
printf 'not json\n{"ts":"2026-12-06T01:02:04.000Z","src":"ibc","event":"login_compl' >>"${FAKE_VOLUME}/events/events.jsonl"
apply --restart-gateway
expect "a line that is not JSON and a partial last line are skipped; twofa_dialog is a prompt" '${status} -eq 4'

volume "${boot_now}"
events events.jsonl.1 "${boot_now}" twofa_initiated twofa_timeout twofa_initiated
events events.jsonl "${boot_now}" login_completed
apply --restart-gateway
expect "a login completed after the prompts (read after the rotated generation): applied" \
  '${status} -eq 0 && "$(grep -c "${gateway_two}" "${overlay}")" == 1 && "$(grep -c " up " "${FAKE_DOCKER_LOG}")" == 1 && "${output}" != *"phase alone"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true'
volume "${boot_now}"
events events.jsonl "${boot_before}" twofa_initiated twofa_timeout
events events.jsonl "${boot_now}" ibc_starting
apply --restart-gateway
expect "a prompt of an earlier container start does not count" '${status} -eq 0 && "$(grep -c "${gateway_one}" "${overlay}")" == 1'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'"'
export FAKE_PHASE=needs-human
volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated needs_human ibc_exited needs_human
apply --restart-gateway
expect "a prompt the session ended after (the second-factor cap stopped IBC) does not count" \
  '${status} -eq 0 && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true'
export FAKE_PHASE=logged-in
rm -rf "${FAKE_VOLUME}"
apply --restart-gateway
expect "events that cannot be read leave the decision to the phase, and it says so" \
  '${status} -eq 0 && "$(grep -c "${gateway_one}" "${overlay}")" == 1 && "${output}" == *"phase alone"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'"'
volume "${boot_now}"
events events.jsonl "${boot_before}" ibc_starting twofa_initiated
apply --restart-gateway
expect "no event of the current container start: the phase alone decides" '${status} -eq 0 && "${output}" == *"phase alone"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true'
volume "not-a-boot-id"
events events.jsonl "not-a-boot-id" twofa_initiated
apply --restart-gateway
expect "a boot id that is not 16 hex characters: the phase alone decides" '${status} -eq 0 && "${output}" == *"phase alone"*'

# A prompt nobody can approve any more: the newest is older than 15 minutes, nothing after it
# (IBKR unreachable on the re-login, for example). Refusing would block every restart.
user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'"'
# The newest prompt decides, not the first: a repeating prompt keeps the newest one fresh.
volume "${boot_now}"
EVENT_TS="$(date -u -d '-20 minutes' +%Y-%m-%dT%H:%M:%S.000Z)" events events.jsonl "${boot_now}" twofa_initiated twofa_timeout
EVENT_TS="$(date -u -d '-4 minutes' +%Y-%m-%dT%H:%M:%S.000Z)" events events.jsonl "${boot_now}" twofa_initiated
apply --restart-gateway
expect "a prompt 4 minutes old after one 20 minutes old refuses: the newest prompt decides" \
  '${status} -eq 4 && "${output}" == *"second-factor prompt is outstanding"* && "$(grep -c "${gateway_one}" "${overlay}")" == 1'

volume "${boot_now}"
EVENT_TS="$(date -u -d '-14 minutes' +%Y-%m-%dT%H:%M:%S.000Z)" events events.jsonl "${boot_now}" twofa_initiated twofa_timeout
apply --restart-gateway
expect "a prompt 14 minutes old still refuses: the window is 15 minutes" \
  '${status} -eq 4 && "$(grep -c "${gateway_one}" "${overlay}")" == 1'

volume "${boot_now}"
EVENT_TS="$(date -u -d '-20 minutes' +%Y-%m-%dT%H:%M:%S.000Z)" events events.jsonl "${boot_now}" twofa_initiated twofa_timeout
apply --restart-gateway
expect "a prompt older than 15 minutes with nothing after it does not block, and it says so" \
  '${status} -eq 0 && "$(grep -c "${gateway_two}" "${overlay}")" == 1 && "${output}" == *"older than 15 minutes"*'

# A third image, so that the next test still has a gateway change to make.
user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_three}"'"'
volume "${boot_now}"
apply --restart-gateway
expect "a container start with a boot id but no events file at all: the phase alone decides" \
  '${status} -eq 0 && "$(grep -c "${gateway_three}" "${overlay}")" == 1 && "${output}" == *"phase alone"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true'
volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated twofa_timeout login_failed_dialog login_latch_set
apply --restart-gateway
expect "IBKR rejecting the login after a prompt closes it (IBC does not retry)" '${status} -eq 0 && "$(grep -c "${gateway_one}" "${overlay}")" == 1'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'"'
volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated shutdown_requested
apply --restart-gateway
expect "a stop requested after a prompt closes it" '${status} -eq 0 && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true'
volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated
printf '"x"\n1\n[]\n' >>"${FAKE_VOLUME}/events/events.jsonl"
apply --restart-gateway
expect "JSON lines that are not objects after a prompt are skipped" '${status} -eq 4 && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

volume "${boot_now}"
EVENT_TS="not a time" events events.jsonl "${boot_now}" twofa_initiated
apply --restart-gateway
expect "a prompt whose time cannot be read counts as fresh (an open prompt, not unreadable events)" \
  '${status} -eq 4 && "${output}" == *"second-factor prompt is outstanding"*'

export FAKE_EXEC_FAILS=1
apply --restart-gateway
expect "a running gateway whose phase cannot be read is not restarted, and the way out is named" \
  '${status} -eq 4 && "${output}" == *"its phase could not be read: the read failed or took longer than 30 s"* && "$(way_out_lines)" == 1 && "$(grep -c "${gateway_two}" "${overlay}")" == 1'
export FAKE_EXEC_FAILS=0

FAKE_PHASE=absent apply --restart-gateway
expect "a running gateway without a phase file is not restarted, and the message says the file is missing" \
  '${status} -eq 4 && "${output}" == *"its phase could not be read: the file state/phase is missing"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

# The bounds pin both limits: the read's (IBGW_READ_TIMEOUT_S, 1 s here) and the 5 s to SIGKILL.
started=${SECONDS}
FAKE_EXEC_HANGS=1 IBGW_READ_TIMEOUT_S=1 apply --restart-gateway
expect "a read that hangs is cut after IBGW_READ_TIMEOUT_S and the restart refused" \
  '${status} -eq 4 && $((SECONDS - started)) -lt 6 && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

started=${SECONDS}
FAKE_EXEC_HANGS=1 FAKE_EXEC_IGNORES_TERM=1 IBGW_READ_TIMEOUT_S=1 apply --restart-gateway
expect "a read that ignores SIGTERM is killed 5 s later and the restart refused" \
  '${status} -eq 4 && $((SECONDS - started)) -ge 5 && $((SECONDS - started)) -lt 11 && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

# From a terminal (sudo in an SSH session): docker compose exec reads its standard input, which
# stopped the background process group of timeout with SIGTTIN, and the uutils timeout of
# Ubuntu 26.04 with it, for good (review 3). script gives the run a terminal; the outer timeout
# only ends the test if that ever comes back.
pty_apply() {
  : >"${FAKE_DOCKER_LOG}"
  output="$(timeout --signal=KILL 30 script --quiet --return --command "bash ${vm_dir}/apply-config.sh $*" /dev/null 2>&1)"
  status=$?
}
volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated
started=${SECONDS}
pty_apply --restart-gateway
expect "from a terminal the reads still answer: an open prompt is found and the restart refused" \
  '${status} -eq 4 && $((SECONDS - started)) -lt 10 && "${output}" == *"second-factor prompt is outstanding"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'
started=${SECONDS}
FAKE_EXEC_HANGS=1 IBGW_READ_TIMEOUT_S=1 pty_apply --restart-gateway
expect "from a terminal a read that hangs is still cut after IBGW_READ_TIMEOUT_S" \
  '${status} -eq 4 && $((SECONDS - started)) -lt 6 && "${output}" == *"could not be read"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated login_completed
FAKE_EXEC_HANGS=/var/log/ibgateway/events/events.jsonl.1 IBGW_READ_TIMEOUT_S=1 apply --restart-gateway
expect "a read of the events that hangs refuses the restart (the rotated generation may hold a prompt)" \
  '${status} -eq 4 && "${output}" == *"its events could not be read"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

FAKE_EXEC_HANGS=/var/log/ibgateway/events/events.jsonl.1 FAKE_EXEC_IGNORES_TERM=1 IBGW_READ_TIMEOUT_S=1 apply --restart-gateway
expect "and so does one that had to be killed (status 137)" \
  '${status} -eq 4 && "${output}" == *"its events could not be read"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

# Every read behind the events verdict refuses when it fails (not missing: a docker error) or
# hangs, so a broken read can never stand for "no prompt".
for path in state/boot_id events/events.jsonl events/events.jsonl.1; do
  volume "${boot_now}"
  events events.jsonl.1 "${boot_now}" ibc_starting
  events events.jsonl "${boot_now}" twofa_initiated login_completed
  FAKE_EXEC_FAILS="/var/log/ibgateway/${path}" apply --restart-gateway
  expect "a failed read of ${path} refuses the restart" \
    '${status} -eq 4 && "${output}" == *"its events could not be read"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'
  FAKE_EXEC_HANGS="/var/log/ibgateway/${path}" IBGW_READ_TIMEOUT_S=1 apply --restart-gateway
  expect "a read of ${path} that hangs refuses the restart" \
    '${status} -eq 4 && "${output}" == *"its events could not be read"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'
done

# The image rotates under its own lock: events.jsonl moves to events.jsonl.1 and the next line
# creates it again, so for a moment only events.jsonl.1 exists.
volume "${boot_now}"
events events.jsonl.1 "${boot_now}" twofa_initiated login_completed
apply --restart-gateway
expect "events.jsonl missing while events.jsonl.1 exists (a rotation under way) refuses the restart" \
  '${status} -eq 4 && "${output}" == *"its events could not be read"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

volume "${boot_now}"
events events.jsonl.1 "${boot_now}" ibc_starting
events events.jsonl "${boot_now}" twofa_initiated
FAKE_ROTATE_AFTER_FIRST_READ=1 apply --restart-gateway
expect "a rotation between the two reads loses no prompt (events.jsonl is read before events.jsonl.1)" \
  '${status} -eq 4 && "${output}" == *"second-factor prompt is outstanding"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

# A prompt written after the first read and rotated before the second: the rotated copy holds
# it, and the older copy of events.jsonl read first replays the completed login before it.
volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated login_completed
events .append "${boot_now}" twofa_initiated
FAKE_ROTATE_AFTER_FIRST_READ=1 apply --restart-gateway
expect "a repeated line (identical to a line already taken) never closes a newer prompt" \
  '${status} -eq 4 && "${output}" == *"second-factor prompt is outstanding"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

# The writer starts seq at 1 again when its counter file is empty or unreadable, and reuses one
# when the counter write fails (log.sh): a seq already taken, with another ts, is a newer line
# (review 4 of PR #72).
two_minutes_ago="$(date -u -d '-2 minutes' +%Y-%m-%dT%H:%M:%S.000Z)"
volume "${boot_now}"
EVENT_TS="${two_minutes_ago}" events events.jsonl "${boot_now}" twofa_initiated login_completed
event_seqs[${boot_now}]=0
events events.jsonl "${boot_now}" twofa_initiated
apply --restart-gateway
expect "a prompt after the writer's seq started again at 1 is outstanding" \
  '${status} -eq 4 && "${output}" == *"second-factor prompt is outstanding"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

volume "${boot_now}"
EVENT_TS="${two_minutes_ago}" events events.jsonl "${boot_now}" twofa_initiated login_completed
event_seqs[${boot_now}]=1
events events.jsonl "${boot_now}" twofa_initiated
apply --restart-gateway
expect "a prompt that reused the seq of the completed login is outstanding" \
  '${status} -eq 4 && "${output}" == *"second-factor prompt is outstanding"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

# A failing counter write makes every later line reuse one seq (log.sh), and a rotation between
# the two reads then puts a copy of the older lines after the newer prompt (review 5).
volume "${boot_now}"
EVENT_TS="${two_minutes_ago}" events events.jsonl "${boot_now}" twofa_initiated
event_seqs[${boot_now}]=0
EVENT_TS="$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%S.000Z)" events events.jsonl "${boot_now}" login_completed
event_seqs[${boot_now}]=0
events .append "${boot_now}" twofa_initiated
FAKE_ROTATE_AFTER_FIRST_READ=1 apply --restart-gateway
expect "one seq on every line and a rotation between the reads: the newer prompt is outstanding" \
  '${status} -eq 4 && "${output}" == *"second-factor prompt is outstanding"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

# Lines of an earlier container start with higher seq, and the same ts, never hide a prompt of
# the current start: every line names its start, so it never repeats a line of another one.
same_second="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
volume "${boot_now}"
EVENT_TS="${same_second}" events events.jsonl "${boot_before}" twofa_initiated login_completed shutdown_requested ibc_exited
EVENT_TS="${same_second}" events events.jsonl "${boot_now}" twofa_initiated
apply --restart-gateway
expect "an earlier start's lines with higher seq never hide a prompt of the current start" \
  '${status} -eq 4 && "${output}" == *"second-factor prompt is outstanding"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

# jq that fails for the events verdict only (the call with --argjson fresh).
mkdir -p /tmp/failing-jq
printf '#!/usr/bin/env bash\nif [[ " $* " == *" --argjson fresh "* ]]; then exit 5; fi\nexec %s "$@"\n' "$(command -v jq)" >/tmp/failing-jq/jq
chmod 0755 /tmp/failing-jq/jq
volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated login_completed
PATH="/tmp/failing-jq:${PATH}" apply --restart-gateway
expect "jq failing on the events refuses the restart" \
  '${status} -eq 4 && "${output}" == *"its events could not be read"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

# A container that is not running but not stopped either: paused keeps whatever it showed,
# restarting comes back with a new login. docker compose exec fails on both.
for state in paused restarting removing; do
  FAKE_GATEWAY_STATUS="${state}" apply --restart-gateway
  expect "a gateway container that is ${state} is not re-created" \
    '${status} -eq 4 && "${output}" == *"its phase could not be read"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'
done

FAKE_GATEWAY_STATUS=exited FAKE_PS_FAILS=1 apply --restart-gateway
expect "a docker ps that fails counts as a running gateway: the restart is refused" \
  '${status} -eq 4 && "${output}" == *"its phase could not be read"* && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

for limit in 0 30s -1 007x; do
  IBGW_READ_TIMEOUT_S="${limit}" apply --restart-gateway
  expect "IBGW_READ_TIMEOUT_S='${limit}' is refused before anything is read or changed" \
    '${status} -eq 64 && "${output}" == *"IBGW_READ_TIMEOUT_S"* && ! -s "${FAKE_DOCKER_LOG}" && "$(grep -c "${gateway_two}" "${overlay}")" == 1'
done

volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated login_completed
FAKE_PULL_FAILS=1 apply --restart-gateway
expect "a gateway image that cannot be pulled fails before any check and changes nothing" \
  '${status} -eq 5 && "${output}" == *"could not be pulled"* && "$(grep -c " exec " "${FAKE_DOCKER_LOG}")" == 0 && "$(grep -c "${gateway_two}" "${overlay}")" == 1'

FAKE_GATEWAY_STATUS=exited apply --restart-gateway
expect "a gateway container that is not running is re-created, and it says why" \
  '${status} -eq 0 && "$(grep -c "${gateway_one}" "${overlay}")" == 1 && "${output}" == *"not running"* && "$(up_call)" == "up --detach --remove-orphans" && "${output}" == *"was re-created"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'"'
volume "${boot_now}"
events events.jsonl "${boot_now}" twofa_initiated login_completed
apply --restart-gateway
expect "the new images are pulled before the gateway is read, so up only re-creates" \
  '"$(grep -n " pull " "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)" -lt "$(grep -n " exec " "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)"'
pull_line="$(grep " pull " "${FAKE_DOCKER_LOG}")"
expect "one pull, of every image of the staged configuration that the VM does not have yet" \
  '"$(grep -c " pull " "${FAKE_DOCKER_LOG}")" == 1 && "${pull_line}" == *"--env-file ${IBGW_ROOT}/staging/.env "* && "${pull_line}" == *" pull --quiet --policy missing" && "${pull_line}" == *"--profile azure pull"*'
expect "with --restart-gateway and no pending second factor the gateway change is applied" \
  '${status} -eq 0 && "$(grep -c "${gateway_two}" "${overlay}")" == 1 && "$(grep -c " up " "${FAKE_DOCKER_LOG}")" == 1 && "${output}" == *"new IBKR login"* && "$(up_call)" == "up --detach --remove-orphans"'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "ghcr.io/rocketedge/brokersre-ib-gateway:stable"'
apply --restart-gateway
expect "an image that is not pinned by digest is refused and names the field" '${status} -eq 2 && "${output}" == *"gatewayImage"*'
expect "and the running configuration stays" '"$(grep -c "${gateway_two}" "${overlay}")" == 1 && "$(grep -c " up " "${FAKE_DOCKER_LOG}")" == 0'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'" | .instanceLabel = "U1234567"'
apply --restart-gateway
expect "an instance label that looks like an account id is refused" '${status} -eq 2 && "${output}" == *"instanceLabel"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'" | .instanceLabel = "deskDU1234567"'
apply --restart-gateway
expect "an instance label with an account id glued to a word is refused (the redaction would change it)" '${status} -eq 2 && "${output}" == *"instanceLabel"*'

# The shape of a real paper account (2026-11-16): DU, one more letter, six digits.
user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'" | .instanceLabel = "DUR123456"'
apply --restart-gateway
expect "an instance label that is a paper account id with a third letter is refused" '${status} -eq 2 && "${output}" == *"instanceLabel"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'" | .hostLabel = "desk_dur123456"'
apply --restart-gateway
expect "a host label that contains such an id in lower case is refused" '${status} -eq 2 && "${output}" == *"hostLabel"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'" | .instanceLabel = "deskDUAB1234567"'
apply --restart-gateway
expect "an instance label with such an id glued to a word is refused" '${status} -eq 2 && "${output}" == *"instanceLabel"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'" | .hostLabel = "I1234567"'
apply --restart-gateway
expect "a host label with the prefix I is refused" '${status} -eq 2 && "${output}" == *"hostLabel"*'

# vm.bicep makes the host label <namePrefix>-vm, so a namePrefix such as ib10001 gives a label
# that is refused; the message says what the shape is and that the prefix decides it, and it
# never repeats the value.
user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'" | .hostLabel = "ib10001-vm" | .instanceLabel = "gw-UAT10001"'
apply --restart-gateway
expect "an id-shaped label is refused with the shape and the namePrefix named, never the value" \
  '${status} -eq 2 && "${output}" == *"instanceLabel"*"an optional D, then U, F or I, up to two more letters, then 5 to 9 digits"* && "${output}" == *"hostLabel"*"namePrefix"* && "${output}" != *"10001"*'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'" | .packCommit = "'"${commit_two}"'"'
apply
expect "a new pack commit that leaves the gateway definition alone is applied without asking" \
  '${status} -eq 0 && "$(cat "${FAKE_GIT_STATE}/head")" == "${commit_two}" && "$(tail -n 1 "${INSTALL_LOG}")" == "install ${commit_two} files"'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'" | .packCommit = "'"${commit_three}"'"'
apply
expect "a new pack commit that changes the gateway definition needs --restart-gateway" \
  '${status} -eq 3 && "$(cat "${FAKE_GIT_STATE}/head")" == "${commit_two}"'
apply --restart-gateway
expect "and is applied with it" '${status} -eq 0 && "$(cat "${FAKE_GIT_STATE}/head")" == "${commit_three}"'

user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_two}"'" | .packCommit = "dddddddddddddddddddddddddddddddddddddddd"'
apply --restart-gateway
expect "a commit the repository does not have fails and leaves the checkout alone" '${status} -eq 5 && "$(cat "${FAKE_GIT_STATE}/head")" == "${commit_three}"'

export FAKE_GATEWAY_EXISTS=0
user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_one}"'" | .packCommit = "'"${commit_three}"'"'
apply
expect "without a gateway container there is nothing to restart: the change is applied" '${status} -eq 0 && "$(grep -c "${gateway_one}" "${overlay}")" == 1'

# Labels the redaction leaves alone stay valid: a first letter other than D, U, F or I, a
# third further letter after the prefix.
user_data '.vectorImage = "'"${vector_two}"'" | .shipRawLogs = true | .gatewayImage = "'"${gateway_one}"'" | .packCommit = "'"${commit_three}"'" | .instanceLabel = "XYZ123456" | .hostLabel = "DUABC123456"'
apply
expect "labels that only resemble an account id are accepted (XYZ123456, DUABC123456)" \
  '${status} -eq 0 && "$(grep -c "^IBGW_INSTANCE=XYZ123456$" "${IBGW_ROOT}/.env")" == 1 && "$(grep -c "^HOST_LABEL=DUABC123456$" "${IBGW_ROOT}/.env")" == 1'

FAKE_SCENARIO=no-identity apply
expect "an unreachable metadata service fails without touching anything" '${status} -eq 5 && "$(grep -c "${gateway_one}" "${overlay}")" == 1'

if [[ ${failures} -gt 0 ]]; then
  echo "${failures} test(s) failed"
  exit 1
fi
