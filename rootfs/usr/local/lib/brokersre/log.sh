#!/usr/bin/env bash
# Structured events for the container (log contract v2, schemas/log-event.v2.schema.json).
#
# Every event is one JSON object on one line:
#   {"ts": "<UTC ISO-8601>", "src": "<component>", "level": "info|warn|error",
#    "event": "<snake_case>", "msg": "<text>", "boot_id": "<16 hex>", "seq": <n>}
# and it is written twice, as the identical line: to stdout (container logging) and to
# ${LOG_DIR}/events/events.jsonl (the shared log volume), so a sidecar that mounts only the
# volume sees exactly what `docker logs` shows. `seq` counts events per `boot_id` across every
# process of the container. A gap in events.jsonl means an event that did not reach it; the
# reverse does not hold (log_event_persist says when an event leaves no gap).
# Raw IBC and Gateway output never becomes an event; it goes to files under LOG_DIR, so a
# credential echoed by a dialog cannot leak through an event.
#
# Usage: log_event <src> <level> <event> <msg...>

# json_escape STRING: print STRING escaped for use inside a JSON string value (backslash,
# double quote, and every control character below U+0020).
json_escape() {
  local s="$1" out="" ch esc
  local -i i code
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  # Rare path: any other control character is escaped one character at a time.
  if [[ "${s}" == *[$'\001'-$'\037']* ]]; then
    for ((i = 0; i < ${#s}; i++)); do
      ch="${s:i:1}"
      printf -v code '%d' "'${ch}"
      if ((code > 0 && code < 32)); then
        printf -v esc '\\u%04x' "${code}"
        out+="${esc}"
      else
        out+="${ch}"
      fi
    done
    s="${out}"
  fi
  printf '%s' "${s}"
}

# UTC timestamp with milliseconds from bash's EPOCHREALTIME (no GNU date dependency).
ts_now() {
  local now="${EPOCHREALTIME}" secs micros
  secs="${now%.*}"
  micros="${now#*.}"
  TZ=UTC printf '%(%Y-%m-%dT%H:%M:%S)T.%sZ' "${secs}" "${micros:0:3}"
}

# phase_write_now PHASE MODE DIR: the write itself; call it through phase_write only.
# Returns 0 when written, 3 when MODE held the write back (--unless-ending and the gateway is
# ending; --only-from=LIST and the phase is not one of LIST's names), 1 when the file could not
# be written (the temporary file is removed).
phase_write_now() {
  local phase="$1" mode="$2" dir="$3" current="" tmp="$3/phase.tmp.${BASHPID}"
  if [ "${mode}" = "--unless-ending" ] && [ -r "${dir}/phase" ]; then
    read -r current <"${dir}/phase" || true
    case "${current}" in
      stopping | stopped | exited) return 3 ;;
    esac
  fi
  if [[ "${mode}" == --only-from=* ]]; then
    if [ -r "${dir}/phase" ]; then read -r current <"${dir}/phase" || true; fi
    # A comma-separated list; each name is compared whole, and an empty phase never matches.
    [ -n "${current}" ] || return 3
    case ",${mode#--only-from=}," in
      *",${current},"*) ;;
      *) return 3 ;;
    esac
  fi
  # The braces put the stderr redirect in force before the file's: bash reports a redirect it
  # cannot open on the stderr in force when it tries, so "printf >tmp 2>/dev/null" was not quiet.
  if { printf '%s\n' "${phase}" >"${tmp}"; } 2>/dev/null && mv -f "${tmp}" "${dir}/phase" 2>/dev/null; then
    return 0
  fi
  rm -f "${tmp}" 2>/dev/null
  return 1
}

# phase_write PHASE [--unless-ending | --only-from=FROM[,FROM...]]: publish the gateway's
# lifecycle phase.
#
# The phase file (${LOG_DIR}/state/phase, one token and a newline) has two writers, the
# entrypoint and the IBC classifier, and readers that act on it: the health check, the relay
# gate, the sampler, the sidecar and every consumer outside the container. Contract:
#   - a reader never sees an empty or half-written file: each write goes to a temporary file
#     of its own (named after the writing process) and is renamed over the phase file;
#   - writers are serialised by a lock on ${LOG_DIR}/state/.phase.lock, so "read the current
#     phase, then write" is one step;
#   - with --unless-ending (the classifier's mode) nothing is written while the phase is
#     stopping, stopped or exited: once the entrypoint has begun to end the gateway, a late
#     line of IBC's output must not move the phase back. IBC itself logs "Login has completed:
#     exiting via ..." while it stops, and a phase that went back to logged-in would open the
#     relay again on a gateway that is going away;
#   - with --only-from=FROM (the liveness watchdog's mode, ADR 0019) the phase is written only
#     over the phase FROM: the watchdog moves logged-in to stopping in one step, so a phase IBC
#     wrote after the watchdog's last look (needs-human, a re-login) is never overwritten and
#     the trip is abandoned instead. FROM may be a comma-separated list (ADR 0020: an expired
#     session is ended from logged-in, login or restarting); each name is compared whole, so
#     `log` never matches `login`, and an empty or missing phase matches none;
#   - the phase is never lost to the lock: when the lock file cannot be opened, or the lock is
#     not obtained within 2 s, the write goes ahead without it.
# Returns 0 when written, 3 when held back by --unless-ending or --only-from, 1 when the file
# could not be written.
phase_write() {
  local phase="$1" mode="${2:-}" dir="${LOG_DIR:-/var/log/ibgateway}/state" status=0
  local lock="${LOG_DIR:-/var/log/ibgateway}/state/.phase.lock"
  mkdir -p "${dir}" 2>/dev/null || true
  if { : 9>>"${lock}"; } 2>/dev/null; then
    (
      flock -w 2 9 2>/dev/null || true
      phase_write_now "${phase}" "${mode}" "${dir}"
    ) 9>>"${lock}" || status=$?
  else
    phase_write_now "${phase}" "${mode}" "${dir}" || status=$?
  fi
  return "${status}"
}

# log_event_persist DIR BOOT BODY: under an exclusive lock, give the event the next sequence
# number of this boot, append it to DIR/events.jsonl (rotating the file by size first) and
# print the same line to stdout.
#
# Contract: returns 0 after the line was written to both places; returns 1 without printing
# when the lock or the append failed, so the caller can still print the event (without `seq`).
# Prints nothing on stderr: only JSON reaches the container's output.
# The lock makes the counter and the file order agree across processes (the entrypoint, the
# IBC classifier, the sampler and `doctor` all emit events). The timestamp is taken inside the
# lock, so sequence order is also time order.
# Seq: the next one follows the larger of the counter file (DIR/.seq, "<boot> <seq>") and the
# newest complete line of this boot among the last 8 lines of events.jsonl, else of
# events.jsonl.1 (after a rotation whose append failed or was cut short), so a counter that
# could not be written, or that was lost, emptied or garbled while the container runs, never
# restarts or repeats the count (a repeated seq made a reader replay an older line over a newer
# one, brokersre-ib-gateway PR #72). events.jsonl, when it holds such a line, wins over
# events.jsonl.1, whose lines are older. A seq is not given twice in one boot unless the
# counter is behind the file (its writes failed since the newest seq it holds, or it was lost,
# emptied or damaged) and none of those lines is a complete line of this boot: appends cut
# short or damaged lines in a row, eight with lines far below LOG_MAX_BYTES, as few as two
# when every event rotates the file,
# or both files removed. The counter is written before the line, by rename (a write cut short
# keeps the old counter; one in place would empty it first), and a failure to write it is not
# an error: the line is still appended and printed, the identical line in both places. With
# LOG_KEEP=0 a rotation deletes the file, the only other record of the newest seq, so it waits
# until the counter is written: while the counter cannot be written the file is neither deleted
# nor capped, also on a full volume.
# Gaps: a gap in the file means an event that did not reach it as a line of its own, printed
# on stdout without `seq` (its append failed or was cut short), or not at all (the writer was
# killed between the counter and the append). The reverse does not hold: while the counter
# cannot be written, the next event takes the seq of an event that missed the file, which then
# leaves no gap; a reader cannot prove from seq alone that it lost nothing.
# A last line without its newline (an append cut short, a damaged file) never swallows the next
# event: the next append starts with a newline, so a line-based reader loses only the cut line.
# Two corners of that newline: an append cut just before its own newline is completed by it,
# so that event is in the file with its seq while stdout printed it without one, and with a
# later ts; a NUL byte in the last line hides its newline from mapfile, which leaves an
# empty line in the file. The file is never cut back to its size before a failed append: a
# tailer that read the cut bytes keeps its offset, and would lose the start of the next line.
# Rotation: LOG_MAX_BYTES (default 10485760, a positive decimal of at most 18 digits without a
# leading zero) and LOG_KEEP (default 3, a decimal of at most 9 digits, a leading zero read as
# decimal); other values fall back to the defaults. A rotation here moves nothing into a
# directory (sampler.sh and rotating-append.sh still do), never overwrites a generation it
# could not move (rotating-append.sh still does) and never costs the event (sampler.sh drops
# its sample when a step fails); the other writers are a todo.
log_event_persist() {
  local dir="$1" boot="$2" body="$3" file="$1/events.jsonl"
  local seq_boot="" seq=0 newest=0 line lead="" max="${LOG_MAX_BYTES:-10485760}" keep="${LOG_KEEP:-3}" size=0 i
  local candidate recent_line counter_written=0 free
  local -a recent=()
  # The end of a complete line as this function writes it; a partial line does not match. A seq,
  # here and in the counter, is a plain decimal of at most 18 digits (no leading zero): bash
  # reads a leading zero as octal, and 19 digits can overflow its arithmetic.
  local seq_re='[1-9][0-9]{0,17}'
  local newest_re="\"boot_id\":\"([0-9a-f]{16})\",\"seq\":(${seq_re})[}]\$"
  local LC_ALL=C
  # Plain decimals that fit bash's arithmetic, else the defaults: 19 digits overflow it, and
  # it reads a leading zero as octal (08 fails on stderr, 010 is 8), so LOG_KEEP is read in
  # base 10.
  [[ "${max}" =~ ^[1-9][0-9]{0,17}$ ]] || max=10485760
  if [[ "${keep}" =~ ^[0-9]{1,9}$ ]]; then keep=$((10#${keep})); else keep=3; fi
  # A lock file that cannot be opened (a directory, no permission) makes bash report the failed
  # redirection on stderr, which is not JSON: try it silently first. A FIFO there would block
  # the open until something reads it: anything but a regular file is refused before the open.
  if [ -e "${dir}/.lock" ] && ! [ -f "${dir}/.lock" ]; then return 1; fi
  { : 9>>"${dir}/.lock"; } 2>/dev/null || return 1
  {
    flock -w 5 9 || return 1
    if [ -f "${dir}/.seq" ]; then { read -r seq_boot seq <"${dir}/.seq"; } 2>/dev/null || true; fi
    if [ "${seq_boot}" != "${boot}" ] || ! [[ "${seq}" =~ ^${seq_re}$ ]]; then seq=0; fi
    # The newest complete line of this boot among the last lines of events.jsonl, else of
    # events.jsonl.1. The last line alone is not enough: an append cut short (a full volume)
    # leaves a partial last line. mapfile, not $(...): a NUL byte in a damaged line makes a
    # command substitution warn on stderr; mapfile cuts the element at the NUL, silently.
    for candidate in "${file}" "${file}.1"; do
      recent=()
      if [ -f "${candidate}" ]; then mapfile recent < <(tail -n 8 -- "${candidate}" 2>/dev/null); fi
      # A last line without its newline (cut short or damaged) would swallow the next event:
      # the next line starts on a line of its own.
      if [ "${candidate}" == "${file}" ] && ((${#recent[@]} > 0)) && [[ "${recent[-1]}" != *$'\n' ]]; then
        lead=$'\n'
      fi
      for ((i = ${#recent[@]} - 1; i >= 0; i--)); do
        recent_line="${recent[i]%$'\n'}"
        if [[ "${recent_line}" =~ ${newest_re} ]] && [ "${BASH_REMATCH[1]}" == "${boot}" ]; then
          newest="${BASH_REMATCH[2]}"
          break 2
        fi
      done
    done
    if ((newest > seq)); then seq="${newest}"; fi
    seq=$((seq + 1))
    # Whatever a killed writer or anyone else left at the temporary path goes first: a FIFO
    # there would block the write until something reads it, and a symlink would redirect it.
    # Under the lock, so no other writer is between the removal and the rename. What cannot be
    # removed (another user's file in a sticky directory, a bind mount) is never opened: the
    # counter is then not written, as when its write fails. The test before the removal saves
    # a fork on every event.
    if [ -e "${dir}/.seq.tmp" ] || [ -L "${dir}/.seq.tmp" ]; then rm -f "${dir}/.seq.tmp" 2>/dev/null; fi
    if ! [ -e "${dir}/.seq.tmp" ] && ! [ -L "${dir}/.seq.tmp" ] \
      && printf '%s %s\n' "${boot}" "${seq}" 2>/dev/null >"${dir}/.seq.tmp" \
      && mv -fT "${dir}/.seq.tmp" "${dir}/.seq" 2>/dev/null; then
      counter_written=1
    else
      rm -f "${dir}/.seq.tmp" 2>/dev/null || true
    fi
    line="{\"ts\":\"$(ts_now)\",${body},\"boot_id\":\"${boot}\",\"seq\":${seq}}"
    if [ -f "${file}" ]; then size="$(stat -c %s "${file}" 2>/dev/null || echo 0)"; fi
    if [ "${size}" -gt 0 ] && [ $((size + ${#lead} + ${#line} + 1)) -gt "${max}" ]; then
      if [ "${keep}" -eq 0 ]; then
        # The file is then the only other record of the newest seq: delete it only once the
        # counter holds it.
        if [ "${counter_written}" -eq 1 ]; then rm -f "${file}" 2>/dev/null; fi
      else
        # The generations move up only as far as the lowest generation path that holds no
        # regular file (the oldest is deleted only when every path holds one), top first, and
        # the first move that fails stops the steps below it: a generation that stays is never
        # overwritten, and one stuck low (a bind mount: EBUSY) never lets the generations above
        # it be dropped one event at a time. The last move runs only once events.jsonl.1 is
        # gone. Every move takes -T: a directory at the destination refuses the move instead of
        # taking the generation in (the next move into it would replace that copy), and a
        # symlink there is replaced, never followed. A symlink to a regular file passes -f, so
        # it counts as a generation: it is moved, and at last deleted, as a link, and its target
        # is never touched. Whatever stops the rotation costs no
        # event, no generation beyond the oldest that a completed rotation deletes too, and no
        # line on stderr; the file then stays in place, past the cap.
        for ((free = 1; free <= keep; free++)); do
          [ -f "${file}.${free}" ] || break
        done
        if ((free > keep)); then
          rm -f "${file}.${keep}" 2>/dev/null
          free="${keep}"
        fi
        if ! [ -f "${file}.${free}" ]; then
          for ((i = free - 1; i >= 1; i--)); do
            mv -fT "${file}.${i}" "${file}.$((i + 1))" 2>/dev/null || break
          done
        fi
        if ! [ -f "${file}.1" ]; then mv -fT "${file}" "${file}.1" 2>/dev/null; fi
      fi
      if ! [ -s "${file}" ]; then lead=""; fi
    fi
    # stderr first: redirections apply left to right, and a failing `>>` reports its error
    # before a later 2>/dev/null, which put a line that is not JSON on the container's output.
    # A FIFO at events.jsonl would block the append until something reads it: anything but a
    # regular file there fails like an append, after the counter, so the event leaves a gap.
    if [ -e "${file}" ] && ! [ -f "${file}" ]; then return 1; fi
    printf '%s%s\n' "${lead}" "${line}" 2>/dev/null >>"${file}" || return 1
    printf '%s\n' "${line}"
  } 9>>"${dir}/.lock"
}

# json_object KEY VALUE [KEY VALUE ...]: print a flat JSON object whose values are strings.
# For the `data` of an event: facts a reader would otherwise have to parse out of `msg`
# (versions, a configuration fingerprint). Never pass a secret: events leave the host.
json_object() {
  local out="" sep=""
  while [ "$#" -ge 2 ]; do
    out+="${sep}\"$(json_escape "$1")\":\"$(json_escape "$2")\""
    sep=","
    shift 2
  done
  printf '{%s}' "${out}"
}

# log_event SRC LEVEL EVENT MSG...: emit one event.
#
# The stdout line is never lost: when the log volume cannot be written (not mounted, not
# writable, lock timeout) the event is printed without `seq`, and without `boot_id` when no boot
# id is known. The boot id comes from BOOT_ID (exported by the entrypoint) or, for a process
# started with `docker exec`, from ${LOG_DIR}/state/boot_id.
log_event() {
  local src="$1" level="$2" event="$3"
  shift 3
  log_event_data "${src}" "${level}" "${event}" "" "$@"
}

# log_event_data SRC LEVEL EVENT DATA MSG...: emit one event that also carries a `data` object.
#
# DATA is the text of a JSON object (build it with json_object) or empty. Text that does not
# look like an object is dropped and the event is emitted without `data`: a formatting mistake
# in optional detail must never cost the event or produce an invalid line.
log_event_data() {
  local src="$1" level="$2" event="$3" data="$4"
  shift 4
  local msg="$*" body boot="${BOOT_ID:-}" dir
  body="\"src\":\"$(json_escape "${src}")\",\"level\":\"$(json_escape "${level}")\",\"event\":\"$(json_escape "${event}")\",\"msg\":\"$(json_escape "${msg}")\""
  if [[ "${data}" == \{*\} ]]; then body+=",\"data\":${data}"; fi
  if [ -n "${LOG_DIR:-}" ]; then
    dir="${LOG_DIR}/events"
    if [ -z "${boot}" ] && [ -f "${LOG_DIR}/state/boot_id" ]; then
      # A regular file only: -r is true for a FIFO, whose read blocks until something writes.
      # Silent: a read error (no permission) is not JSON.
      { read -r boot <"${LOG_DIR}/state/boot_id"; } 2>/dev/null || true
    fi
    if [ -n "${boot}" ] && mkdir -p "${dir}" 2>/dev/null && [ -w "${dir}" ]; then
      if log_event_persist "${dir}" "${boot}" "${body}"; then return 0; fi
    fi
  fi
  printf '{"ts":"%s",%s%s}\n' "$(ts_now)" "${body}" "${boot:+,\"boot_id\":\"${boot}\"}"
}
