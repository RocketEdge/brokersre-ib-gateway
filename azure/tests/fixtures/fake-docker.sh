#!/usr/bin/env bash
# Test double for docker, installed as /usr/local/bin/docker by apply-config.test.sh. It
# answers the five things apply-config.sh asks Docker and records every call in
# FAKE_DOCKER_LOG so the test can see whether (and how) the stack was touched.
#
#   docker ps ...                          prints a container id when FAKE_GATEWAY_EXISTS=1; with
#                                          --filter status=... only when one of those states is
#                                          FAKE_GATEWAY_STATUS (default running), and then it
#                                          fails instead when FAKE_PS_FAILS=1
#   docker compose ... pull                fails when FAKE_PULL_FAILS=1
#   docker compose ... config --hash S     prints "S <hash>"; the hash covers what reaches the
#                                          gateway service: its image line of the VM overlay,
#                                          the gateway's variables of the env file and the
#                                          reference compose file of the pack next to them
#   docker compose ... config --services   prints the services of the azure profile, one a line
#                                          (FAKE_SERVICES, words, default "ib-gateway vector");
#                                          fails when FAKE_SERVICES_FAIL=1
#   docker compose ... exec -T S CMD...    first reads a line of standard input when that is a
#                                          terminal, as docker compose exec reads its input even
#                                          with -T (from a background process group that stops
#                                          the process with SIGTTIN); then runs CMD against the
#                                          gateway's log volume: the phase file holds FAKE_PHASE
#                                          (default logged-in; `absent`: there is none), any
#                                          other /var/log/ibgateway/<x> is FAKE_VOLUME/<x>. CMD
#                                          is `sh -c SCRIPT NAME PATH` (SCRIPT runs here, in sh,
#                                          so its own status comes back) or `cat PATH...` (every
#                                          file that exists is printed in order; a missing one
#                                          makes it fail with status 1 at the end, as cat does).
#                                          Before that it becomes `sleep 60` when
#                                          FAKE_EXEC_HANGS is 1 or the last argument (ignoring
#                                          SIGTERM as well when FAKE_EXEC_IGNORES_TERM=1), and
#                                          fails with status 1 (a docker error) when
#                                          FAKE_EXEC_FAILS is 1 or the last argument, or when
#                                          FAKE_GATEWAY_STATUS is not running. With
#                                          FAKE_ROTATE_AFTER_FIRST_READ=1 the first read under
#                                          events/ is followed by a rotation: the lines of
#                                          FAKE_VOLUME/events/.append, if any, are added to
#                                          events.jsonl (a line written between the read and the
#                                          rotation), events.jsonl becomes events.jsonl.1, and
#                                          events.jsonl is empty
#   docker compose ... up / down           succeeds
set -euo pipefail

printf '%s\n' "$*" >>"${FAKE_DOCKER_LOG:?}"

case "${1:-}" in
  ps)
    if [[ "$*" == *status=* ]]; then
      if [[ "${FAKE_PS_FAILS:-0}" == 1 ]]; then
        echo "Cannot connect to the Docker daemon at unix:///var/run/docker.sock" >&2
        exit 1
      fi
      # The status filters of one call are OR'd, as docker does.
      if [[ "${FAKE_GATEWAY_EXISTS:-0}" == 1 && " $* " == *" status=${FAKE_GATEWAY_STATUS:-running} "* ]]; then
        echo 0123456789ab
      fi
    elif [[ "${FAKE_GATEWAY_EXISTS:-0}" == 1 ]]; then
      echo 0123456789ab
    fi
    ;;
  compose)
    shift
    env_file=""
    overlay=""
    subcommand=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --env-file)
          env_file="$2"
          shift 2
          ;;
        --file)
          overlay="$2"
          shift 2
          ;;
        --project-name | --profile)
          shift 2
          ;;
        *)
          subcommand="$1"
          shift
          break
          ;;
      esac
    done
    case "${subcommand}" in
      config)
        if [[ " $* " == *" --services "* ]]; then
          if [[ "${FAKE_SERVICES_FAIL:-0}" == 1 ]]; then
            echo "service \"vector\" refers to undefined secret ib-username: invalid compose project" >&2
            exit 15
          fi
          read -r -a services <<<"${FAKE_SERVICES-ib-gateway vector}"
          if [[ ${#services[@]} -gt 0 ]]; then printf '%s\n' "${services[@]}"; fi
        else
          {
            grep -A 1 '^  ib-gateway:' "${overlay}"
            grep -E '^(TRADING_MODE|READ_ONLY_API|TIME_ZONE|AUTO_RESTART_TIME|IBGW_INSTANCE)=' "${env_file}"
            cat "$(dirname "${overlay}")/pack/compose/docker-compose.example.yml"
          } | sha256sum | awk '{ print "ib-gateway " $1 }'
        fi
        ;;
      pull)
        if [[ "${FAKE_PULL_FAILS:-0}" == 1 ]]; then
          echo "Error response from daemon: manifest unknown" >&2
          exit 1
        fi
        ;;
      exec)
        last="${*: -1}"
        # docker compose exec reads its standard input even with -T: from a terminal, in the
        # background process group timeout makes, that read stops the process (SIGTTIN).
        if [[ -t 0 ]]; then read -r _ || true; fi
        if [[ "${FAKE_EXEC_HANGS:-0}" == 1 || "${last}" == "${FAKE_EXEC_HANGS:-}" ]]; then
          # exec: the process that timeout signals is the sleep itself (an ignored signal stays
          # ignored across exec), as the docker CLI would be.
          if [[ "${FAKE_EXEC_IGNORES_TERM:-0}" == 1 ]]; then trap '' TERM; fi
          exec sleep 60
        fi
        if [[ "${FAKE_EXEC_FAILS:-0}" == 1 || "${last}" == "${FAKE_EXEC_FAILS:-}" ]]; then
          echo "Error response from daemon: exec failed" >&2
          exit 1
        fi
        if [[ "${FAKE_GATEWAY_STATUS:-running}" != running ]]; then
          echo "service \"ib-gateway\" is not running" >&2
          exit 1
        fi
        phase_file="$(mktemp)"
        printf '%s\n' "${FAKE_PHASE:-logged-in}" >"${phase_file}"
        # volume_path <path in the container>: the file that stands for it here.
        volume_path() {
          case "$1" in
            /var/log/ibgateway/state/phase)
              if [[ "${FAKE_PHASE:-}" == absent ]]; then
                printf '%s' /nonexistent/state/phase
              else
                printf '%s' "${phase_file}"
              fi
              ;;
            /var/log/ibgateway/*) printf '%s' "${FAKE_VOLUME:-/nonexistent}/${1#/var/log/ibgateway/}" ;;
            *) printf '%s' "$1" ;;
          esac
        }
        shift 2 # -T and the service name
        result=0
        if [[ "${1:-}" == sh && "${2:-}" == -c && $# -eq 5 ]]; then
          sh -c "$3" "$4" "$(volume_path "$5")" || result=$?
        elif [[ "${1:-}" == cat ]]; then
          shift
          for path in "$@"; do
            target="$(volume_path "${path}")"
            if [[ -f "${target}" ]]; then
              cat "${target}"
            else
              echo "cat: ${path}: No such file or directory" >&2
              result=1
            fi
          done
        else
          echo "fake-docker: unexpected exec command: $*" >&2
          result=126
        fi
        if [[ "${FAKE_ROTATE_AFTER_FIRST_READ:-0}" == 1 && "${last}" == /var/log/ibgateway/events/* &&
          ! -e "${FAKE_VOLUME}/.rotated" ]]; then
          if [[ -f "${FAKE_VOLUME}/events/.append" ]]; then
            cat "${FAKE_VOLUME}/events/.append" >>"${FAKE_VOLUME}/events/events.jsonl"
          fi
          mv -f "${FAKE_VOLUME}/events/events.jsonl" "${FAKE_VOLUME}/events/events.jsonl.1"
          : >"${FAKE_VOLUME}/events/events.jsonl"
          : >"${FAKE_VOLUME}/.rotated"
        fi
        rm -f "${phase_file}"
        exit "${result}"
        ;;
      *) ;;
    esac
    ;;
  *) ;;
esac
