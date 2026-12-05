#!/usr/bin/env bash
# Stand-in for the docker CLI in tests/bats/ci/qualify-paper.bats: the life of ONE gateway
# container as scripts/qualify-paper.sh sees it, driven by files in ${QSTATE}. Nothing reaches
# a Docker daemon, a registry or IBKR. The test copies this file to <bin>/docker on PATH.
#
# Contract:
#   - every call is appended to ${QSTATE}/calls, one line per call (newlines become blanks);
#   - a call the qualification is not expected to make prints "stand-in docker: unexpected
#     call" on stderr and exits 99, so a new docker call in the script is a deliberate change;
#   - `run --rm -i --entrypoint jq IMAGE ARGS...` runs the real jq with ARGS on this host (the
#     script's JSON comes from the image's own jq; the test runner has jq);
#   - an operation on a container other than the one `run -d` created, or after `rm -f`, is
#     "No such container"; `exec` on a container that does not run is refused as by Docker.
#
# Files the test writes into ${QSTATE} before the run:
#   phase          what the image's phase file holds (logged-in, needs-human, ...)
#   handshake      what api-handshake.sh prints
#   events.jsonl   the container's events file (what `docker cp` copies, `docker logs` prints)
#   stop_after     optional: the step after which the container exits on its own: phase (the
#                  first read of the phase file), healthcheck, api_handshake, relay, resources
#                  or copy (the `docker cp`)
#   exit_code      optional: the exit code of that exit (default 0)
#   oom            optional: that exit was the kernel's OOM kill (`.State.OOMKilled` true)
#   finish_ts      optional: `.State.FinishedAt` of that exit; by default the `ts` of the last
#                  event (a container ends right after its last event)
#   phase_after    optional: "STEP PHASE": after STEP the phase file holds PHASE, and the
#                  container keeps running (IBC ended, the entrypoint holds the container)
#   no_copy        optional: `docker cp` fails
#   no_shutdown    optional: a stop does not log shutdown_complete
#   diff_extra     optional: more `docker diff` lines ("A /path"), after the mount points
#   preexisting    optional: one glob per line; a container or volume whose name matches one
#                  exists before the run (somebody else's: an earlier run's kept evidence)
# Files it keeps there: name (the container's name, kept after removal), exists (while the
# container exists), running (while it runs), exited_code, finished_at, shutdown_logged,
# config_env (the container's environment: the `-e` arguments of `run -d`), volumes/<volume>
# (while it exists).
set -uo pipefail

state="${QSTATE:?set QSTATE to the state directory of the stand-in}"
container_events=/var/log/ibgateway/events/events.jsonl
printf '%s\n' "${*//$'\n'/ }" >>"${state}/calls"

# unexpected: refuse a call that this stand-in does not model.
unexpected() {
  echo "stand-in docker: unexpected call: $*" >&2
  exit 99
}
# ours NAME: succeed when NAME is the container that `run -d` created and that still exists.
ours() { [ -f "${state}/exists" ] && [ "$(cat "${state}/name")" = "$1" ]; }
# require_ours NAME: as Docker does for an unknown container: exit 1 with its message.
require_ours() {
  if ! ours "$1"; then
    echo "Error response from daemon: No such container: $1" >&2
    exit 1
  fi
}
is_running() { [ -f "${state}/running" ]; }
# preexisting NAME: succeed when NAME matches a glob in ${state}/preexisting.
preexisting() {
  local glob
  [ -f "${state}/preexisting" ] || return 1
  while IFS= read -r glob; do
    # shellcheck disable=SC2053  # the line is a glob on purpose
    if [[ "$1" == ${glob} ]]; then return 0; fi
  done <"${state}/preexisting"
  return 1
}
# exit_with CODE: the container's main process ends with CODE.
exit_with() {
  rm -f "${state}/running"
  printf '%s\n' "$1" >"${state}/exited_code"
  if [ -f "${state}/finish_ts" ]; then
    cp "${state}/finish_ts" "${state}/finished_at"
  else
    jq -r -s '(last | .ts) // empty' "${state}/events.jsonl" >"${state}/finished_at"
  fi
}
# after STEP: what the test asked to happen right after STEP: the container exits on its own
# (stop_after), or its phase changes while it keeps running (phase_after).
after() {
  local step="" new_phase=""
  if is_running && [ -f "${state}/phase_after" ]; then
    read -r step new_phase <"${state}/phase_after"
    if [ "${step}" = "$1" ]; then printf '%s\n' "${new_phase}" >"${state}/phase"; fi
  fi
  if is_running && [ "$(cat "${state}/stop_after" 2>/dev/null)" = "$1" ]; then
    exit_with "$(cat "${state}/exit_code" 2>/dev/null || echo 0)"
  fi
}

case "${1:-}" in
  run)
    shift
    if [ "${1:-}" = "--rm" ] && [ "${2:-}" = "-i" ] && [ "${3:-}" = "--entrypoint" ] && [ "${4:-}" = "jq" ]; then
      shift 5 # --rm -i --entrypoint jq IMAGE
      exec jq "$@"
    fi
    [ "${1:-}" = "-d" ] || unexpected run "$@"
    if [ -f "${state}/exists" ]; then
      echo "docker: Error response from daemon: Conflict. The container name is already in use." >&2
      exit 125
    fi
    : >"${state}/config_env"
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --name)
          printf '%s\n' "$2" >"${state}/name"
          shift
          ;;
        -e)
          printf '%s\n' "$2" >>"${state}/config_env"
          shift
          ;;
        -v)
          # A source without a slash is a named volume; a host path is a bind mount.
          case "${2%%:*}" in
            */*) ;;
            *) : >"${state}/volumes/${2%%:*}" ;;
          esac
          shift
          ;;
      esac
      shift
    done
    touch "${state}/exists" "${state}/running"
    echo "0123456789ab"
    ;;
  exec)
    # docker exec NAME bash -c COMMAND
    [ "${3:-} ${4:-}" = "bash -c" ] || unexpected "$@"
    require_ours "$2"
    if ! is_running; then
      echo "Error response from daemon: container $2 is not running" >&2
      exit 1
    fi
    command="$5"
    case "${command}" in
      *state/phase*)
        cat "${state}/phase"
        after phase
        ;;
      *healthcheck.sh*) after healthcheck ;;
      *api-handshake.sh*)
        cat "${state}/handshake"
        after api_handshake
        ;;
      */dev/tcp/127.0.0.1/4004*) after relay ;;
      *metrics/metrics.jsonl*)
        echo "mem_working_set_bytes=912000000 java_rss_bytes=705000000 java_threads=83 open_fds=301"
        after resources
        ;;
      *"${container_events}"*)
        # The script before 2026-12-05 evaluated the events inside the container.
        bash -c "${command//"${container_events}"/${state}/events.jsonl}"
        ;;
      *) unexpected "$@" ;;
    esac
    ;;
  inspect)
    # docker inspect -f FORMAT NAME
    [ "$#:${2:-}" = "4:-f" ] || unexpected "$@"
    require_ours "$4"
    case "$3" in
      '{{.State.Running}}') if is_running; then echo true; else echo false; fi ;;
      '{{.State.Status}}') if is_running; then echo running; else echo exited; fi ;;
      '{{.State.ExitCode}}') if is_running; then echo 0; else cat "${state}/exited_code"; fi ;;
      '{{.State.OOMKilled}}') if ! is_running && [ -f "${state}/oom" ]; then echo true; else echo false; fi ;;
      '{{.State.FinishedAt}}') if is_running; then echo "0001-01-01T00:00:00Z"; else cat "${state}/finished_at"; fi ;;
      '{{range .Config.Env}}{{println .}}{{end}}')
        cat "${state}/config_env"
        echo
        ;;
      *) unexpected "$@" ;;
    esac
    ;;
  image)
    # docker image inspect -f FORMAT IMAGE
    [ "${2:-} ${3:-}" = "inspect -f" ] || unexpected "$@"
    case "$4" in
      *RepoDigests*) echo "example.test/gateway@sha256:$(printf 'a%.0s' {1..64})" ;;
      *Config.Env*) printf '%s\n' "IB_GATEWAY_VERSION=10.50.1j" "IBC_RELEASE_TAG=3.24.2-rocketedge.1" "" ;;
      *) unexpected "$@" ;;
    esac
    ;;
  cp)
    # docker cp NAME:PATH DEST: works on a container that has exited, as Docker's does.
    require_ours "${2%%:*}"
    if [ -f "${state}/no_copy" ] || [ "${2#*:}" != "${container_events}" ]; then
      echo "Error response from daemon: Could not find the file ${2#*:} in container ${2%%:*}" >&2
      exit 1
    fi
    cp "${state}/events.jsonl" "$3"
    after copy
    ;;
  diff)
    # What Docker reports for the hardened container: the mount point of the secrets bind mount
    # (seen in every real run), then the lines of diff_extra, if any.
    require_ours "$2"
    printf '%s\n' "C /run" "A /run/secrets"
    if [ -f "${state}/diff_extra" ]; then cat "${state}/diff_extra"; fi
    ;;
  stop)
    # docker stop -t SECONDS NAME
    require_ours "${!#}"
    if is_running; then
      exit_with 0
      if [ ! -f "${state}/no_shutdown" ]; then touch "${state}/shutdown_logged"; fi
    fi
    ;;
  logs)
    require_ours "$2"
    cat "${state}/events.jsonl"
    if [ -f "${state}/shutdown_logged" ]; then
      echo '{"ts":"2026-12-05T01:00:59.000Z","src":"entrypoint","level":"info","event":"shutdown_complete","msg":"all processes stopped","boot_id":"b0","seq":99}'
    fi
    ;;
  container)
    # docker container inspect NAME: does a container of that name exist?
    [ "${2:-}" = "inspect" ] || unexpected "$@"
    if ours "${!#}" || preexisting "${!#}"; then echo "[{}]"; else
      echo "Error: No such container: ${!#}" >&2
      exit 1
    fi
    ;;
  rm)
    # docker rm -f NAME
    [ "${2:-}" = "-f" ] || unexpected "$@"
    require_ours "$3"
    rm -f "${state}/exists" "${state}/running"
    ;;
  volume)
    case "${2:-}" in
      rm)
        shift 2
        rc=0
        for volume in "$@"; do
          if [ ! -f "${state}/volumes/${volume}" ]; then
            echo "Error response from daemon: get ${volume}: no such volume" >&2
            rc=1
          elif [ -f "${state}/exists" ] && [[ "${volume}" == "$(cat "${state}/name")-"* ]]; then
            # Docker refuses to remove a volume that a container (even a stopped one) uses.
            echo "Error response from daemon: remove ${volume}: volume is in use" >&2
            rc=1
          else
            rm -f "${state}/volumes/${volume}"
          fi
        done
        exit "${rc}"
        ;;
      inspect)
        if [ -f "${state}/volumes/${!#}" ] || preexisting "${!#}"; then echo "${!#}"; else
          echo "Error response from daemon: get ${!#}: no such volume" >&2
          exit 1
        fi
        ;;
      *) unexpected "$@" ;;
    esac
    ;;
  *) unexpected "$@" ;;
esac
