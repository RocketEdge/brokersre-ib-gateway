#!/usr/bin/env bash
# Qualify an image with ONE real login to an IBKR paper account, and record the result.
#
# Usage:
#   scripts/qualify-paper.sh --image <ref> --secrets-dir <dir> [--out <dir>]
#                            [--login-timeout <s>] [--twofa-wait <s>] [--keep]
#
#   --image          image reference to qualify (pin a digest for a result worth keeping)
#   --secrets-dir    directory holding the files ib-username and ib-password (UTF-8, as for
#                    the compose example); mounted read-only, never read by this script
#   --out            directory for result.json and events.jsonl (default: ./qualify-out)
#   --login-timeout  seconds to wait for the login to finish (default 300)
#   --twofa-wait     extra seconds granted once when IBKR asks for a second factor
#                    (default 600); a person approves it, this script never does
#   --keep           leave the container and both volumes in place for inspection. Without
#                    it a passed run removes the container and both volumes, and a failed run
#                    removes the container and the settings volume (it holds the Gateway's
#                    session token) but keeps the log volume <name>-logs, whose raw IBC log
#                    explains the failure, and prints how to read it and how to remove it
#
# Purpose: nothing in CI logs in, so a Gateway or IBC change that breaks the login is otherwise
# found by users. This script starts the image in the hardened reference configuration
# (read-only root, no capabilities), lets it log in to a PAPER account once, and checks what a
# desk relies on: the phase reaches logged-in, the health check agrees, the API answers its
# handshake, the relay opens, the Gateway stays logged in after the login (the container runs,
# the phase still reads logged-in, no event says the session ended), the event sequence is
# complete and gap-free, no window was left unhandled, and a stop logs out inside the grace
# period. The verdict comes from those required checks: QUALIFIED only when every one of them
# was recorded as passed and no check failed. A required check that could not run (the
# container had stopped, say) is a failure, never a silent pass.
#
# Safety rules built in (do not weaken them):
#   - exactly one login attempt per run: the container has no restart policy, a second-factor
#     timeout ends IBC, and the script never starts a second container. Wrong credentials are
#     therefore tried once, not until the account locks;
#   - the second factor is never answered, typed or bypassed: the script prints that a person
#     must approve it and waits;
#   - paper mode and the read-only API are forced; no API request is made at all (the probe is
#     the protocol handshake only), so no order can be placed, changed or cancelled;
#   - one session per username: do not run two qualifications with the same username at once;
#   - the result holds no username, password or account id. The log volume a failed run keeps
#     is not part of the result: its raw logs (ibc/ibc.log, jts/launcher.log) can hold the
#     username, the full account id (in a window title), the host name and a session id. Keep
#     it private and never paste them into an issue;
#   - every run has a name of its own (ibgw-qualify-<epoch seconds>-<random>) and refuses to
#     start when a container or volume of that name exists, so an earlier run's kept evidence
#     is never reused or removed.
#
# Exit status: 0 qualified; 1 not qualified (see result.json), or refused to start because a
# container or volume of the run's name exists (no result.json); 2 usage error.
# Needs only bash and the docker CLI on the host: JSON is built and read with the jq inside
# the image. QUALIFY_DOCKER_ARGS adds arguments to `docker run` (the offline test passes
# --network none).
set -uo pipefail

# quiet_grep <grep arguments...>: grep that says only yes or no, reading ALL of its input.
# Not `grep -q`: under pipefail a quiet grep exits at its first match, the writer in front of
# it dies of SIGPIPE (exit 141) and the pipeline is false although the text was found. In a
# check of the form "if a credential is in the log, fail; else pass" that is a false pass.
quiet_grep() { grep "$@" >/dev/null; }
# Git Bash on Windows rewrites POSIX-looking arguments into Windows paths; keep the
# container-side paths literal and convert host paths explicitly (no-op elsewhere).
export MSYS_NO_PATHCONV=1

image="" secrets_dir="" out_dir="./qualify-out" login_timeout=300 twofa_wait=600 keep=0
# usage: print the header from its first line to the line before "Purpose:", and exit 2.
usage() {
  awk 'NR == 1 { next } /^# Purpose:/ { exit } { sub(/^# ?/, ""); print }' "$0" >&2
  exit 2
}
while [ "$#" -gt 0 ]; do
  case "$1" in
    --image) image="${2:-}" ;;
    --secrets-dir) secrets_dir="${2:-}" ;;
    --out) out_dir="${2:-}" ;;
    --login-timeout) login_timeout="${2:-}" ;;
    --twofa-wait) twofa_wait="${2:-}" ;;
    --keep)
      keep=1
      shift
      continue
      ;;
    *)
      echo "qualify-paper.sh: unknown argument '$1'" >&2
      usage
      ;;
  esac
  shift 2 || usage
done
[ -n "${image}" ] && [ -n "${secrets_dir}" ] || usage
if ! [[ "${login_timeout}" =~ ^[1-9][0-9]*$ ]] || ! [[ "${twofa_wait}" =~ ^[0-9]+$ ]]; then
  echo "qualify-paper.sh: --login-timeout and --twofa-wait take whole seconds" >&2
  exit 2
fi
for f in ib-username ib-password; do
  if [ ! -s "${secrets_dir}/${f}" ]; then
    echo "qualify-paper.sh: ${secrets_dir}/${f} is missing or empty" >&2
    exit 2
  fi
done

# host_path <path>: the form of a host path that the docker CLI on this host accepts.
host_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

# not_a_mount_point <path>: succeed when <path>, a path inside the container, is neither one of
# the run's mount destinations (`mount_points`) nor a directory above one. Docker creates those
# itself, so they are no evidence that the image wrote to its read-only root.
not_a_mount_point() {
  local mount_point
  for mount_point in "${mount_points[@]}"; do
    case "${mount_point}" in "$1" | "$1"/*) return 1 ;; esac
  done
  return 0
}

mkdir -p "${out_dir}"
started_epoch="${EPOCHSECONDS:-$(date +%s)}"
# A name of its own for every run: epoch seconds and 32 random bits. Not `$$`: Git Bash's
# process ids are small counters that repeat, and a later run reused an earlier run's kept log
# volume (2026-12-05 review).
name="ibgw-qualify-${started_epoch}-$(printf '%04x%04x' "${RANDOM}" "${RANDOM}")"
started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
checks="" # newline-separated "status<TAB>name<TAB>detail"
reason=""
twofa_prompted=false
login_seconds=""
logged_in_at=""
stayed_up=0
after_login_s=0
# 1 only right before the exit with status 0: every other end keeps the evidence (cleanup).
qualified=0
settled=" (no wait for late reports: the login did not complete)"
# The checks that decide the verdict once the login completed; `info` checks never do.
required_checks="login healthcheck api_handshake relay stays_up event_sequence unknown_windows expected_events graceful_stop"
# The events a completed login must have written (log contract v2).
expected_events="container_start ibc_starting login_dialog login_completed relay_opened"
# The events that say the Gateway's session ended or waits for a person: IBC ended, the
# entrypoint holds the container for a person, the liveness watchdog found the API dead
# (api_unresponsive, from the self-healing change of ADR 0019; an image without it never
# writes the event), IBKR expired the session (session_expired from the classifier, and
# session_expired_relogin when the watchdog ends the Gateway for a new login; ADR 0020).
# A good run has none: the events are copied before the script's own stop.
# The entrypoint can hold a container after IBC ended, so "it still runs" alone is no proof
# that the Gateway stayed logged in (2026-12-05 review).
ended_events="ibc_exited needs_human api_unresponsive session_expired session_expired_relogin"
settle_phase=""
events_file="${out_dir}/events.jsonl"
# The image reports a window nobody handles only once it has stayed open for its grace period
# (UNKNOWN_WINDOW_GRACE_S, 10 s unless QUALIFY_DOCKER_ARGS sets it). The verdict on such
# windows is taken this many seconds after the login was seen: the grace period plus a margin
# for a window that opened a few seconds after the login and for the report itself.
window_margin_s=5
window_grace_s=10

# check <status> <name> <detail>: record one check (status is pass, fail or info) and print it.
# Tabs and line breaks in the name or the detail become blanks: the record holds exactly one
# check per line and the verdict is read from it, so text from the container (the handshake's
# answer, an event's message) can neither add a check nor split one.
check() {
  local check_name="${2//[$'\t\r\n']/ }" detail="${3//[$'\t\r\n']/ }"
  checks+="$1"$'\t'"${check_name}"$'\t'"${detail}"$'\n'
  printf '%-5s %s: %s\n' "${1^^}" "${check_name}" "${detail}"
}
# recorded <name>: succeed when check <name> was recorded, whatever its status.
recorded() { [[ "${checks}" == *$'\t'"$1"$'\t'* ]]; }
# passed <name>: succeed when check <name> was recorded with status pass.
passed() { [[ $'\n'"${checks}" == *$'\n'"pass"$'\t'"$1"$'\t'* ]]; }
# any_failed: succeed when any check was recorded with status fail.
any_failed() { [[ $'\n'"${checks}" == *$'\n'"fail"$'\t'* ]]; }
in_container() { docker exec "${name}" bash -c "$1"; }
phase() { in_container 'cat /var/log/ibgateway/state/phase 2>/dev/null' 2>/dev/null || true; }
running() { [ "$(docker inspect -f '{{.State.Running}}' "${name}" 2>/dev/null)" = "true" ]; }
# image_jq <jq arguments...>: the image's own jq, reading standard input (the host may have no
# jq). It runs in a throwaway container, so it works whether or not the gateway still runs.
image_jq() { docker run --rm -i --entrypoint jq "${image}" "$@"; }
# exit_facts: how the stopped container ended, for a reason or a detail: "exit code N", plus
# ", OOMKilled: out of memory" when the kernel ended it for lack of memory. It asks Docker, so
# it must run before the cleanup removes the container.
exit_facts() {
  local code oom
  code="$(docker inspect -f '{{.State.ExitCode}}' "${name}" 2>/dev/null)"
  oom="$(docker inspect -f '{{.State.OOMKilled}}' "${name}" 2>/dev/null)"
  printf 'exit code %s' "${code:-unknown}"
  if [ "${oom}" = "true" ]; then printf ', OOMKilled: out of memory'; fi
}

# shellcheck disable=SC2317,SC2329  # invoked through the EXIT trap
cleanup() {
  if [ "${keep}" -eq 1 ]; then
    echo "kept: container ${name}, volumes ${name}-settings and ${name}-logs"
    return 0
  fi
  docker rm -f "${name}" >/dev/null 2>&1 || true
  if [ "${qualified}" -eq 1 ]; then
    docker volume rm "${name}-settings" "${name}-logs" >/dev/null 2>&1 || true
    return 0
  fi
  # A run that did not qualify keeps its evidence: the raw IBC log says what the events only
  # name (2026-12-05: the log of an IBC exit right after a login went with the volume, and the
  # cause stayed unknown). The settings volume holds the Gateway's session token: it goes.
  docker volume rm "${name}-settings" >/dev/null 2>&1 || true
  if docker volume inspect "${name}-logs" >/dev/null 2>&1; then
    echo
    echo "kept for diagnosis: log volume ${name}-logs (the container and ${name}-settings, which held the session token, are removed)"
    echo "read the IBC log:  MSYS_NO_PATHCONV=1 docker run --rm --network none -v ${name}-logs:/l:ro --entrypoint cat ${image} /l/ibc/ibc.log"
    echo "its raw logs (ibc/ibc.log, jts/launcher.log) can hold the username, the full account id (in a window title), the host name and a session id: keep it private and never paste them into an issue"
    echo "remove it:         docker volume rm ${name}-logs"
  fi
}
# Refuse a name that is taken, before the trap is set: the run would mount an existing volume,
# and its cleanup would remove a container and volumes that are not its own.
for taken in "container:${name}" "volume:${name}-settings" "volume:${name}-logs"; do
  if docker "${taken%%:*}" inspect "${taken#*:}" >/dev/null 2>&1; then
    echo "qualify-paper.sh: ${taken%%:*} ${taken#*:} already exists (an earlier run's evidence?); refusing to start, nothing was started or removed" >&2
    exit 1
  fi
done
trap cleanup EXIT

echo "qualifying ${image} (paper, read-only API, one login attempt)"
# The destinations of the mounts of the `docker run` below; keep the two in step.
# root_filesystem_writes leaves these and the directories above them out, because Docker
# creates a bind mount's mount point and `docker diff` lists it (`C /run`, `A /run/secrets`).
mount_points=(/tmp /run/brokersre /home/ibgateway/Jts/settings /var/log/ibgateway /run/secrets)
# shellcheck disable=SC2086  # QUALIFY_DOCKER_ARGS is a deliberate word-split list of arguments
if ! docker run -d --name "${name}" --restart no --stop-timeout 90 \
  --read-only --cap-drop ALL --security-opt no-new-privileges:true \
  --tmpfs /tmp:size=64m --tmpfs /run/brokersre:size=16m,uid=1000,gid=1000,mode=0750 \
  -v "${name}-settings:/home/ibgateway/Jts/settings" -v "${name}-logs:/var/log/ibgateway" \
  -v "$(host_path "${secrets_dir}"):/run/secrets:ro" \
  -e TWS_USERID_FILE=/run/secrets/ib-username -e TWS_PASSWORD_FILE=/run/secrets/ib-password \
  -e TRADING_MODE=paper -e READ_ONLY_API=yes \
  -e TWOFA_TIMEOUT_ACTION=exit -e RELOGIN_AFTER_TWOFA_TIMEOUT=no -e SAMPLE_INTERVAL_S=10 \
  ${QUALIFY_DOCKER_ARGS:-} "${image}" >/dev/null; then
  reason="the container could not be started"
fi

# --- wait for the one login attempt to end, one way or the other ---------------------------
if [ -z "${reason}" ]; then
  deadline=$((SECONDS + login_timeout))
  last=""
  while true; do
    if ! running; then
      reason="the container exited before the login completed ($(exit_facts))"
      break
    fi
    now="$(phase)"
    if [ "${now}" != "${last}" ]; then
      echo "phase: ${now:-unknown}"
      last="${now}"
    fi
    case "${now}" in
      logged-in)
        login_seconds=$((${EPOCHSECONDS:-$(date +%s)} - started_epoch))
        logged_in_at="${SECONDS}"
        break
        ;;
      needs-human)
        reason="IBKR rejected the login or a person is needed (phase needs-human); one attempt was made and none will follow"
        break
        ;;
      existing-session)
        reason="another session of this username exists (phase existing-session); close it or use a dedicated username"
        break
        ;;
      2fa-pending)
        if [ "${twofa_prompted}" = false ]; then
          twofa_prompted=true
          deadline=$((deadline + twofa_wait))
          echo "SECOND FACTOR: IBKR asks for a second factor. Approve it in IBKR Mobile now."
          echo "This script does not answer it and waits up to ${twofa_wait} s more."
        fi
        ;;
    esac
    if [ "${SECONDS}" -ge "${deadline}" ]; then
      reason="the login did not complete in time (last phase: ${now:-unknown})"
      break
    fi
    sleep 2
  done
fi

# --- checks on a logged-in Gateway ------------------------------------------------------
if [ -z "${reason}" ]; then
  check pass login "phase logged-in after ${login_seconds} s"
  # A check inside a container that has stopped is recorded as such, without a reason of its
  # own: the stop is the finding, and stays_up below reports it with Docker's facts. The loop
  # ends at the first failed try on a stopped container (it used to try 30 times, 2 s apart,
  # and the stop was reported a minute late, as an unhealthy Gateway).
  healthy=0
  for _ in $(seq 1 30); do
    if in_container 'TRADING_MODE=paper /usr/local/lib/brokersre/healthcheck.sh' >/dev/null 2>&1; then
      healthy=1
      break
    fi
    running || break
    sleep 2
  done
  if [ "${healthy}" -eq 1 ]; then
    check pass healthcheck "healthy"
  elif ! running; then
    check fail healthcheck "the container stopped before the health check passed"
  else
    check fail healthcheck "not healthy within 60 s of logging in"
    reason="${reason:-the health check did not turn healthy}"
  fi
  if handshake="$(in_container '/usr/local/lib/brokersre/api-handshake.sh 127.0.0.1 4002 10' 2>&1)"; then
    check pass api_handshake "${handshake#ok: }"
  elif ! running; then
    check fail api_handshake "not run: the container stopped"
  else
    check fail api_handshake "${handshake:-no output}"
    reason="${reason:-the API did not answer its handshake}"
  fi
  if in_container 'timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/4004"' 2>/dev/null; then
    check pass relay "relay port 4004 open after login"
  elif ! running; then
    check fail relay "not run: the container stopped"
  else
    check fail relay "relay port 4004 closed although the phase is logged-in"
    reason="${reason:-the relay did not open}"
  fi
  # What a logged-in Gateway really uses: recorded as information (it sizes the host and
  # confirms that the resource sampler sees the Gateway JVM), never a reason to fail.
  # shellcheck disable=SC2016  # evaluated inside the container
  if resources="$(in_container 'for i in $(seq 1 45); do
      line="$(tail -n 1 /var/log/ibgateway/metrics/metrics.jsonl 2>/dev/null)"
      if printf "%s" "${line}" | jq -e ".phase == \"logged-in\"" >/dev/null 2>&1; then
        printf "%s" "${line}" | jq -r "\"mem_working_set_bytes=\(.mem_working_set_bytes // \"not_measured\") java_rss_bytes=\(.java_rss_bytes // \"not_measured\") java_threads=\(.java_threads // \"not_measured\") open_fds=\(.open_fds // \"not_measured\")\""
        exit 0
      fi
      sleep 1
    done
    exit 1' 2>/dev/null)"; then
    check info resources "${resources}"
  elif ! running; then
    check info resources "no resource sample: the container stopped"
  else
    check info resources "no resource sample in phase logged-in within 45 s"
  fi
  # A window that opened with the login is reported only after the image's grace period:
  # wait it out before the events are copied and the verdict on unknown windows is taken.
  # The grace period is the container's own setting, read back from it. The wait ends early
  # when the container stops: nothing can be reported after that, and the stop is a finding
  # of its own (stays_up below; 2026-12-05: IBC exited 4 s after a completed login).
  configured_grace="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${name}" 2>/dev/null \
    | sed -n 's/^UNKNOWN_WINDOW_GRACE_S=\([0-9]\{1,6\}\)$/\1/p' | tail -n 1)"
  if [ -n "${configured_grace}" ]; then window_grace_s=$((10#${configured_grace})); fi
  window_settle_s=$((window_grace_s + window_margin_s))
  while [ "$((SECONDS - logged_in_at))" -lt "${window_settle_s}" ] && running; do sleep 1; done
  after_login_s=$((SECONDS - logged_in_at))
  if running; then
    stayed_up=1
    # Running is not enough (the entrypoint holds a container after IBC ended): stays_up also
    # wants the phase still logged-in at this moment.
    settle_phase="$(phase)"
    settled=" reported within ${window_settle_s} s of the login (grace period ${window_grace_s} s: a window that opened up to ${window_margin_s} s after the login is covered)"
  else
    settled=" reported before the container stopped, about ${after_login_s} s after the login"
  fi
fi

# --- evidence that is collected in every case -------------------------------------------
# The events are copied out and judged on the host copy: `docker cp` reads a container that
# has exited too, so a gateway that stopped is judged on the same evidence as one that runs.
events_ok=0
if docker cp "${name}:/var/log/ibgateway/events/events.jsonl" "$(host_path "${out_dir}")/events.jsonl" >/dev/null 2>&1; then
  events_ok=1
fi
if [ -n "${login_seconds}" ]; then
  if [ "${stayed_up}" -eq 1 ]; then
    # Still running: the Gateway also has to be logged in, by the phase and by the events.
    lost=""
    if [ "${settle_phase}" != "logged-in" ]; then lost="phase ${settle_phase:-unknown}"; fi
    if [ "${events_ok}" -eq 1 ]; then
      # shellcheck disable=SC2016  # $ended, $names and $e are jq variables
      if ended_event="$(image_jq -r -s --arg ended "${ended_events}" '($ended | split(" ")) as $names
        | [.[] | select(.event as $e | any($names[]; . == $e))] | first // empty
        | "\(.event): \(.msg // "")"' <"${events_file}" 2>/dev/null)"; then
        if [ -n "${ended_event}" ]; then lost="${lost:+${lost}; }event ${ended_event}"; fi
      else
        lost="${lost:+${lost}; }events.jsonl could not be read"
      fi
    fi
    if [ -z "${lost}" ]; then
      check pass stays_up "still running and logged in ${after_login_s} s after the login"
    else
      check fail stays_up "the container still runs ${after_login_s} s after the login, but the Gateway did not stay logged in (${lost})"
      reason="${reason:-the Gateway did not stay logged in (${lost})}"
    fi
  else
    # Stopped: say when, on one clock (Docker's FinishedAt minus the ts of login_completed,
    # both UTC from the same kernel), not when this script noticed, and how (exit code, OOM).
    stop_facts="$(exit_facts)"
    finished_at="$(docker inspect -f '{{.State.FinishedAt}}' "${name}" 2>/dev/null)"
    last_event="unknown (events.jsonl could not be copied)"
    stopped_after=""
    if [ "${events_ok}" -eq 1 ]; then
      last_event="$(image_jq -r -s 'if length == 0 then "none" else (last | "\(.event // "?"): \(.msg // "")") end' \
        <"${events_file}" 2>/dev/null)" || last_event="unknown (events.jsonl could not be read)"
      if [[ "${finished_at}" =~ ^[0-9]{4}- ]] && [[ "${finished_at}" != 0001-* ]]; then
        # shellcheck disable=SC2016  # $finished is a jq variable
        stopped_after="$(image_jq -r -s --arg finished "${finished_at}" '
          def epoch: (sub("[.][0-9]+"; "") | fromdateiso8601)
            + ((capture("(?<f>[.][0-9]+)").f | "0" + . | tonumber) // 0);
          [.[] | select(.event == "login_completed") | .ts] | first // empty
          | ($finished | epoch) - epoch | if . < 0 then 0 else . end | . + 0.5 | floor' \
          <"${events_file}" 2>/dev/null)" || stopped_after=""
      fi
    fi
    stopped="the container was seen stopped about ${after_login_s} s after the login"
    if [[ "${stopped_after}" =~ ^[0-9]+$ ]]; then
      stopped="the container stopped about ${stopped_after} s after the login"
      settled=" reported before the container stopped, about ${stopped_after} s after the login"
    fi
    check fail stays_up "${stopped} (${stop_facts}; last event: ${last_event})"
    reason="${reason:-${stopped} (${stop_facts})}"
  fi
fi
# A login that did not complete keeps its single failure: without a copy nothing is added, and
# the expected events are not asked for (the login's own events are missing by definition).
if [ "${events_ok}" -eq 1 ]; then
  if image_jq -e -s '[.[].seq] == [range(1; length + 1)]' <"${events_file}" >/dev/null 2>&1; then
    check pass event_sequence "events are numbered 1..n without a gap"
  else
    check fail event_sequence "a gap or a missing seq in events.jsonl"
    reason="${reason:-the event sequence has a gap}"
  fi
  unknown="$(image_jq -s '[.[] | select(.event == "unknown_window")] | length' <"${events_file}" 2>/dev/null || echo "?")"
  if [ "${unknown}" = "0" ]; then check pass unknown_windows "none${settled}"; else
    check fail unknown_windows "${unknown} window(s) without a handler (titles in ibc/ibc.log on the log volume)"
    reason="${reason:-a window without a handler appeared}"
  fi
  if [ -n "${login_seconds}" ]; then
    # shellcheck disable=SC2016  # $want is a jq variable
    if missing="$(image_jq -r -s --arg want "${expected_events}" '($want | split(" ")) - [.[].event] | join(" ")' \
      <"${events_file}" 2>/dev/null)"; then
      if [ -z "${missing}" ]; then check pass expected_events "all present"; else
        check fail expected_events "missing: ${missing}"
        reason="${reason:-an expected event is missing: ${missing}}"
      fi
    else
      check fail expected_events "events.jsonl could not be read"
      reason="${reason:-the events could not be read}"
    fi
  fi
elif [ -n "${login_seconds}" ]; then
  for events_check in event_sequence unknown_windows expected_events; do
    check fail "${events_check}" "not evaluated: events.jsonl could not be copied from the container"
  done
  reason="${reason:-the events could not be copied from the container}"
fi
# `docker diff` answers for an exited container too; it fails only when there is none.
if changed_paths="$(docker diff "${name}" 2>/dev/null)"; then
  written_paths=()
  while read -r _change path; do
    if [ -n "${path:-}" ] && not_a_mount_point "${path}"; then written_paths+=("${path}"); fi
  done <<<"${changed_paths}"
  writes_detail="${#written_paths[@]} path(s) changed outside the mounts (0 expected under a read-only root)"
  if [ "${#written_paths[@]}" -gt 0 ]; then writes_detail+=": ${written_paths[*]:0:5}"; fi
  check info root_filesystem_writes "${writes_detail}"
fi

# --- graceful stop ------------------------------------------------------------------------
if running; then
  stop_start=${SECONDS}
  docker stop -t 90 "${name}" >/dev/null 2>&1 || true
  stop_seconds=$((SECONDS - stop_start))
  if docker logs "${name}" 2>&1 | quiet_grep '"event":"shutdown_complete"' && [ "${stop_seconds}" -le 75 ]; then
    check pass graceful_stop "shutdown_complete after ${stop_seconds} s"
  else
    check fail graceful_stop "no shutdown_complete event, or the stop took ${stop_seconds} s"
    if [ -z "${reason}" ]; then reason="the stop was not graceful"; fi
  fi
fi

# --- verdict --------------------------------------------------------------------------
# After a completed login, a required check that was never recorded is a failure, never a
# silent pass (2026-12-05: a container that stopped after the relay check skipped five checks
# and the run said QUALIFIED). A login that did not complete gets its one failure instead.
if [ -n "${login_seconds}" ]; then
  for required in ${required_checks}; do
    if ! recorded "${required}"; then
      if running; then not_run_why="the script did not reach it"; else not_run_why="the container was no longer running"; fi
      check fail "${required}" "not run: ${not_run_why}"
      reason="${reason:-a required check did not run: ${required}}"
    fi
  done
fi
if [ -n "${reason}" ] && [ -z "${login_seconds}" ]; then check fail login "${reason}"; fi
result="pass"
if [ -n "${reason}" ] || any_failed; then result="fail"; fi
for required in ${required_checks}; do
  if ! passed "${required}"; then result="fail"; fi
done
if [ "${result}" = "fail" ] && [ -z "${reason}" ]; then reason="a required check did not pass"; fi

# --- result ---------------------------------------------------------------------------
digest="$(docker image inspect -f '{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}' "${image}" 2>/dev/null || true)"
gateway_version="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${image}" 2>/dev/null | sed -n 's/^IB_GATEWAY_VERSION=//p')"
ibc_tag="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${image}" 2>/dev/null | sed -n 's/^IBC_RELEASE_TAG=//p')"
# The image's own jq turns the collected text into JSON, so no value needs hand-escaping.
# shellcheck disable=SC2016  # $image, $result and the rest are jq variables
if ! printf '%s' "${checks}" | image_jq -Rs \
  --arg image "${image}" --arg digest "${digest}" --arg gateway "${gateway_version}" --arg ibc "${ibc_tag}" \
  --arg started "${started}" --arg finished "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg result "${result}" --arg reason "${reason}" --arg login_seconds "${login_seconds}" \
  --argjson twofa "${twofa_prompted}" '
  {
    schema: "brokersre.qualification.v1",
    result: $result,
    reason: (if $reason == "" then null else $reason end),
    image: $image,
    image_digest: (if $digest == "" then null else $digest end),
    gateway_version: $gateway,
    ibc_release: $ibc,
    trading_mode: "paper",
    started: $started,
    finished: $finished,
    login_seconds: (if $login_seconds == "" then null else ($login_seconds | tonumber) end),
    second_factor_prompted: $twofa,
    checks: [split("\n")[] | select(length > 0) | split("\t") | {status: .[0], name: .[1], detail: .[2]}]
  }' >"${out_dir}/result.json"; then
  echo "qualify-paper.sh: could not write ${out_dir}/result.json" >&2
  exit 1
fi

echo
if [ "${result}" = "pass" ]; then
  echo "QUALIFIED: ${image} (result in ${out_dir}/result.json)"
  qualified=1
  exit 0
fi
echo "NOT QUALIFIED: ${reason} (result in ${out_dir}/result.json)"
exit 1
